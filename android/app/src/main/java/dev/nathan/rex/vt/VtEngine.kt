package dev.nathan.rex.vt

import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharsetDecoder
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets

/**
 * Zero-WebView incremental ANSI VT parser over a ring of frozen lines.
 *
 * Storage: scrollback is an `ArrayDeque<VtLine>` of frozen immutable lines (O(1) eviction, cap
 * [DEFAULT_MAX_LINES]); only the trailing live rows are mutable, stored as parallel `IntArray` code
 * points and `LongArray` packed styles ([VtStyleBits]) with no per-cell objects. Rows are pooled,
 * and `freeze()` re-encodes a row only when it was mutated.
 *
 * Semantics match the legacy engine kept in `src/test` as the golden oracle: logical lines stay
 * unwrapped (the UI wraps them to phone width), 16/256/24-bit SGR, CR overwrite, CSI cursor and
 * erase, insert/delete, DEC private modes (?25, ?2004, ?47/?1047/?1049 alt screen) and clean
 * stripping of OSC/DCS/APC/PM/SOS across chunk boundaries. On top of that it is wide-char aware
 * (CJK and emoji take two cells), keeps combining marks on their base cell, and ignores
 * `CSI >`/`CSI <`/`CSI =` and intermediate-byte sequences instead of misreading them as SGR or
 * cursor restore (kitty keyboard `CSI > 1 u`, modifyOtherKeys `CSI > 4;2 m`).
 *
 * Thread confinement: mutation is meant to run on the single `rex-vt` worker (see [VtSession]); an
 * uncontended lock keeps direct test use safe.
 */
class VtEngine(
    private val maxLines: Int = DEFAULT_MAX_LINES,
    initialCols: Int = 120,
    initialRows: Int = 40,
) {
    private enum class ParseState {
        GROUND,
        ESCAPE,
        ESCAPE_INTERMEDIATE,
        CSI_ENTRY,
        OSC_STRING,
        OSC_ESC,
        STRING_IGNORE,
        STRING_IGNORE_ESC,
    }

    private val lock = Any()
    private val utf8Decoder: CharsetDecoder =
        StandardCharsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPLACE)
            .onUnmappableCharacter(CodingErrorAction.REPLACE)
    private var pendingUtf8 = ByteArray(0)
    private var charBuf: CharBuffer = CharBuffer.allocate(8 * 1024)
    private var pendingHigh = -1

    private var nextLineId = 1L
    private var resetToken = 0L
    private var version = 0L

    private var cols = initialCols.coerceAtLeast(20)
    private var rows = initialRows.coerceAtLeast(5)
    private var cursorX = 0
    private var cursorRow = 0
    private var savedCursorX = 0
    private var savedCursorRow = 0
    private var cursorVisible = true
    private var altScreen = false
    private var mode2004 = true

    private var currentStyle = VtStyleBits.DEFAULT
    private var parseState = ParseState.GROUND

    private val csiChars = CharArray(CSI_MAX)
    private var csiLen = 0
    private var csiOverflow = false

    // Flattened CSI parameters: token t owns vals[tokStart[t] until tokStart[t] + tokLen[t]].
    private val tokStart = IntArray(MAX_TOKENS)
    private val tokLen = IntArray(MAX_TOKENS)
    private val vals = IntArray(MAX_VALS)
    private var tokCount = 0
    private val sgr = IntArray(MAX_TOKENS * 5)

    private val rowPool = ArrayList<Row>(ROW_POOL_MAX)
    private var frozen = ArrayDeque<VtLine>(512)
    private var active = ArrayDeque<Row>(64).apply { addLast(obtainRow()) }

    private var mainSavedFrozen: ArrayDeque<VtLine>? = null
    private var mainSavedActive: ArrayDeque<Row>? = null
    private var mainSavedCursorX = 0
    private var mainSavedCursorRow = 0

    private val total: Int
        get() = frozen.size + active.size

    /** Number of logical lines currently held (scrollback plus live rows). */
    val totalLines: Int
        get() = synchronized(lock) { total }

    /**
     * Programmatic reset used on `terminal_ready { reset: true }`. Increments `resetToken` so the
     * UI knows a buffer reset occurred and MUST suppress `isUserScrolling` mutations (Invariant 8).
     */
    fun reset(
        cols: Int = this.cols,
        rows: Int = this.rows,
        mode2004: Boolean = this.mode2004,
        altScreen: Boolean = false,
        cursorVisible: Boolean = true,
    ): VtSnapshot =
        synchronized(lock) {
            resetLocked(cols, rows, mode2004, altScreen, cursorVisible)
            buildSnapshotLocked(Int.MAX_VALUE)
        }

    fun resetNoSnapshot(
        cols: Int = this.cols,
        rows: Int = this.rows,
        mode2004: Boolean = this.mode2004,
        altScreen: Boolean = false,
        cursorVisible: Boolean = true,
    ) {
        synchronized(lock) { resetLocked(cols, rows, mode2004, altScreen, cursorVisible) }
    }

    fun updateMeta(
        cols: Int? = null,
        rows: Int? = null,
        mode2004: Boolean? = null,
        altScreen: Boolean? = null,
        cursorVisible: Boolean? = null,
    ): VtSnapshot =
        synchronized(lock) {
            updateMetaLocked(cols, rows, mode2004, altScreen, cursorVisible)
            buildSnapshotLocked(Int.MAX_VALUE)
        }

    fun updateMetaNoSnapshot(
        cols: Int? = null,
        rows: Int? = null,
        mode2004: Boolean? = null,
        altScreen: Boolean? = null,
        cursorVisible: Boolean? = null,
    ) {
        synchronized(lock) { updateMetaLocked(cols, rows, mode2004, altScreen, cursorVisible) }
    }

    fun feed(bytes: ByteArray, offset: Int = 0, length: Int = bytes.size - offset): VtSnapshot =
        synchronized(lock) {
            if (length > 0) {
                feedBytesLocked(bytes, offset, length)
                version++
            }
            buildSnapshotLocked(Int.MAX_VALUE)
        }

    fun feed(text: String): VtSnapshot =
        synchronized(lock) {
            if (text.isNotEmpty()) {
                feedTextLocked(text)
                version++
            }
            buildSnapshotLocked(Int.MAX_VALUE)
        }

    /** Hot-path feed for the `rex-vt` worker: parses without building a snapshot. */
    fun feedNoSnapshot(bytes: ByteArray, offset: Int = 0, length: Int = bytes.size - offset) {
        if (length <= 0) {
            return
        }
        synchronized(lock) {
            feedBytesLocked(bytes, offset, length)
            version++
        }
    }

    fun feedNoSnapshot(text: String) {
        if (text.isEmpty()) {
            return
        }
        synchronized(lock) {
            feedTextLocked(text)
            version++
        }
    }

    /** Full snapshot (bounded by the ring cap) or the trailing [maxLines] window. */
    fun snapshot(maxLines: Int = Int.MAX_VALUE): VtSnapshot =
        synchronized(lock) { buildSnapshotLocked(maxLines.coerceAtLeast(1)) }

    private fun resetLocked(
        cols: Int,
        rows: Int,
        mode2004: Boolean,
        altScreen: Boolean,
        cursorVisible: Boolean,
    ) {
        this.cols = cols.coerceAtLeast(20)
        this.rows = rows.coerceAtLeast(5)
        this.mode2004 = mode2004
        this.altScreen = altScreen
        this.cursorVisible = cursorVisible
        pendingUtf8 = ByteArray(0)
        pendingHigh = -1
        utf8Decoder.reset()
        if (charBuf.capacity() > 64 * 1024) {
            charBuf = CharBuffer.allocate(8 * 1024)
        }
        savedCursorX = 0
        savedCursorRow = 0
        currentStyle = VtStyleBits.DEFAULT
        parseState = ParseState.GROUND
        csiLen = 0
        csiOverflow = false
        mainSavedFrozen = null
        mainSavedActive = null
        clearAllLines()
        resetToken++
        version++
    }

    private fun updateMetaLocked(
        cols: Int?,
        rows: Int?,
        mode2004: Boolean?,
        altScreen: Boolean?,
        cursorVisible: Boolean?,
    ) {
        cols?.let { this.cols = it.coerceAtLeast(20) }
        rows?.let { this.rows = it.coerceAtLeast(5) }
        mode2004?.let { this.mode2004 = it }
        altScreen?.let { this.altScreen = it }
        cursorVisible?.let { this.cursorVisible = it }
        version++
    }

    private fun feedBytesLocked(bytes: ByteArray, offset: Int, length: Int) {
        val input =
            if (pendingUtf8.isEmpty()) {
                ByteBuffer.wrap(bytes, offset, length)
            } else {
                val combined = ByteArray(pendingUtf8.size + length)
                System.arraycopy(pendingUtf8, 0, combined, 0, pendingUtf8.size)
                System.arraycopy(bytes, offset, combined, pendingUtf8.size, length)
                pendingUtf8 = ByteArray(0)
                ByteBuffer.wrap(combined)
            }

        val needed = input.remaining() + 8
        if (charBuf.capacity() < needed) {
            charBuf = CharBuffer.allocate(Integer.highestOneBit(needed) shl 1)
        }
        val out = charBuf
        out.clear()
        utf8Decoder.decode(input, out, false)
        if (input.hasRemaining()) {
            val tail = ByteArray(input.remaining())
            input.get(tail)
            pendingUtf8 = tail
        }
        val arr = out.array()
        val base = out.arrayOffset()
        val end = base + out.position()
        for (i in base until end) {
            step(arr[i])
        }
        compactActive()
    }

    private fun feedTextLocked(text: String) {
        for (i in text.indices) {
            step(text[i])
        }
        compactActive()
    }

    private fun buildSnapshotLocked(maxWindow: Int): VtSnapshot {
        val t = total
        val start = if (maxWindow >= t) 0 else t - maxWindow
        val out = ArrayList<VtLine>(t - start)
        val fs = frozen.size
        for (i in start until t) {
            out.add(if (i < fs) frozen[i] else active[i - fs].freeze())
        }
        val relCursor = cursorRow - start
        return VtSnapshot(
            lines = out,
            cols = cols,
            rows = rows,
            cursorX = cursorX,
            cursorY = if (relCursor in out.indices) relCursor else -1,
            cursorVisible = cursorVisible,
            altScreen = altScreen,
            mode2004 = mode2004,
            resetToken = resetToken,
            version = version,
            totalLines = t,
            windowStart = start,
        )
    }

    private fun step(ch: Char) {
        when (parseState) {
            ParseState.GROUND -> handleGround(ch)
            ParseState.ESCAPE -> handleEscape(ch)
            ParseState.ESCAPE_INTERMEDIATE -> {
                if (ch.code in 0x30..0x7E) {
                    parseState = ParseState.GROUND
                }
            }
            ParseState.CSI_ENTRY -> handleCsi(ch)
            ParseState.OSC_STRING -> {
                when (ch) {
                    '\u0007' -> parseState = ParseState.GROUND
                    '\u001B' -> parseState = ParseState.OSC_ESC
                    else -> Unit
                }
            }
            ParseState.OSC_ESC -> {
                parseState =
                    when (ch) {
                        '\\' -> ParseState.GROUND
                        '\u001B' -> ParseState.OSC_ESC
                        else -> ParseState.OSC_STRING
                    }
            }
            ParseState.STRING_IGNORE -> {
                if (ch == '\u001B') {
                    parseState = ParseState.STRING_IGNORE_ESC
                }
            }
            ParseState.STRING_IGNORE_ESC -> {
                parseState =
                    when (ch) {
                        '\\' -> ParseState.GROUND
                        '\u001B' -> ParseState.STRING_IGNORE_ESC
                        else -> ParseState.STRING_IGNORE
                    }
            }
        }
    }

    private fun handleGround(ch: Char) {
        val code = ch.code
        if (code in 0x20..0x7E && pendingHigh < 0) {
            printCodePoint(code, 1)
            return
        }
        if (pendingHigh >= 0) {
            val high = pendingHigh
            pendingHigh = -1
            if (Character.isLowSurrogate(ch)) {
                val cp = Character.toCodePoint(high.toChar(), ch)
                printCodePoint(cp, VtWidth.of(cp))
                return
            }
            // Orphan high surrogate: keep it as its own cell, like the legacy engine did.
            printCodePoint(high, 1)
        }
        when (ch) {
            '\u001B' -> parseState = ParseState.ESCAPE
            '\n',
            '\u000B',
            '\u000C' -> lineFeed()
            '\r' -> cursorX = 0
            '\b' -> cursorX = (cursorX - 1).coerceAtLeast(0)
            '\t' -> {
                val nextStop = ((cursorX / 8) + 1) * 8
                val row = ensureRow(cursorRow)
                while (cursorX < nextStop) {
                    row.write(cursorX, SPACE, currentStyle, 1)
                    cursorX++
                }
            }
            '\u0000',
            '\u0007',
            '\u000E',
            '\u000F' -> Unit
            else -> {
                if (code < 0x20 || code == 0x7F) {
                    return
                }
                if (Character.isHighSurrogate(ch)) {
                    pendingHigh = code
                    return
                }
                printCodePoint(code, VtWidth.of(code))
            }
        }
    }

    private fun printCodePoint(cp: Int, width: Int) {
        if (width == 0) {
            attachCombining(cp)
            return
        }
        if (cursorX + width > MAX_COL) {
            // Pathological single line (minified JSON): continue on a soft-wrapped row.
            lineFeed()
            ensureRow(cursorRow).markSoftWrapped()
        }
        val row = ensureRow(cursorRow)
        row.write(cursorX, cp, currentStyle, width)
        cursorX += width
    }

    private fun attachCombining(mark: Int) {
        if (cursorRow >= total) {
            return
        }
        val row = rowAt(cursorRow)
        var col = cursorX - 1
        if (col > 0 && col < row.size && VtStyleBits.has(row.styles[col], VtStyleBits.WIDE_TRAIL)) {
            col--
        }
        row.addCombining(col, mark)
    }

    private fun lineFeed() {
        cursorRow++
        cursorX = 0
        ensureRow(cursorRow)
        trimScrollbackIfNeeded()
        if (active.size > rows + ACTIVE_COMPACT_THRESHOLD) {
            compactActive()
        }
    }

    private fun handleEscape(ch: Char) {
        when (ch) {
            '[' -> {
                csiLen = 0
                csiOverflow = false
                parseState = ParseState.CSI_ENTRY
            }
            ']' -> parseState = ParseState.OSC_STRING
            'P',
            '_',
            '^',
            'X' -> parseState = ParseState.STRING_IGNORE
            '7' -> {
                savedCursorX = cursorX
                savedCursorRow = cursorRow
                parseState = ParseState.GROUND
            }
            '8' -> {
                cursorX = savedCursorX
                cursorRow = savedCursorRow.coerceIn(0, (total - 1).coerceAtLeast(0))
                parseState = ParseState.GROUND
            }
            'c' -> {
                currentStyle = VtStyleBits.DEFAULT
                clearAllLines()
                parseState = ParseState.GROUND
            }
            '(',
            ')',
            '*',
            '+',
            '#',
            ' ' -> parseState = ParseState.ESCAPE_INTERMEDIATE
            'M' -> {
                cursorRow = (cursorRow - 1).coerceAtLeast(viewportTop())
                parseState = ParseState.GROUND
            }
            'E' -> {
                lineFeed()
                parseState = ParseState.GROUND
            }
            else -> parseState = ParseState.GROUND
        }
    }

    private fun handleCsi(ch: Char) {
        val code = ch.code
        if (code in 0x40..0x7E) {
            if (!csiOverflow) {
                dispatchCsi(ch)
            }
            csiLen = 0
            parseState = ParseState.GROUND
        } else if (code == 0x1B) {
            csiLen = 0
            parseState = ParseState.ESCAPE
        } else if (code == 0x18 || code == 0x1A) {
            csiLen = 0
            parseState = ParseState.GROUND
        } else if (csiLen < CSI_MAX) {
            csiChars[csiLen++] = ch
        } else {
            csiOverflow = true
        }
    }

    private fun viewportTop(): Int = (total - rows).coerceAtLeast(0)

    /** Splits the CSI buffer (after [from]) into tokens and ':'-subparameters, no allocation. */
    private fun parseParams(from: Int) {
        tokCount = 0
        var valCount = 0
        if (from >= csiLen) {
            return
        }
        tokStart[0] = 0
        tokLen[0] = 1
        vals[0] = EMPTY
        tokCount = 1
        valCount = 1
        for (i in from until csiLen) {
            val c = csiChars[i]
            when {
                c in '0'..'9' -> {
                    val idx = valCount - 1
                    val cur = vals[idx]
                    vals[idx] =
                        when {
                            cur == INVALID -> INVALID
                            cur == EMPTY -> c - '0'
                            cur > 99_999_999 -> INVALID
                            else -> cur * 10 + (c - '0')
                        }
                }
                c == ';' -> {
                    if (tokCount >= MAX_TOKENS || valCount >= MAX_VALS) {
                        return
                    }
                    tokStart[tokCount] = valCount
                    tokLen[tokCount] = 1
                    vals[valCount] = EMPTY
                    tokCount++
                    valCount++
                }
                c == ':' -> {
                    if (valCount >= MAX_VALS) {
                        return
                    }
                    tokLen[tokCount - 1]++
                    vals[valCount] = EMPTY
                    valCount++
                }
                else -> vals[valCount - 1] = INVALID
            }
        }
    }

    /** Legacy `firstParam`: first token's value, or [default] when empty/invalid/sub-param'd. */
    private fun param(index: Int, default: Int): Int {
        if (index >= tokCount || tokLen[index] != 1) {
            return default
        }
        val v = vals[tokStart[index]]
        return if (v < 0) default else v
    }

    private fun dispatchCsi(finalChar: Char) {
        if (csiLen > 0) {
            val lead = csiChars[0]
            if (lead == '>' || lead == '<' || lead == '=' || lead == '!') {
                return
            }
        }
        for (i in 0 until csiLen) {
            if (csiChars[i].code in 0x20..0x2F) {
                // Intermediate bytes (DECSCUSR `CSI 2 SP q`, DECRQM `CSI ? 1 $ p`): not ours.
                return
            }
        }
        val isPrivate = csiLen > 0 && csiChars[0] == '?'
        parseParams(if (isPrivate) 1 else 0)

        if (isPrivate) {
            handlePrivateMode(finalChar)
            return
        }

        when (finalChar) {
            'm' -> applySgr()
            'A' -> {
                val n = param(0, 1).coerceAtLeast(1)
                cursorRow = (cursorRow - n).coerceAtLeast(viewportTop())
            }
            'B',
            'e' -> {
                val n = param(0, 1).coerceAtLeast(1).coerceAtMost(MAX_ROW_JUMP)
                cursorRow += n
                ensureRow(cursorRow)
                trimScrollbackIfNeeded()
            }
            'C',
            'a' -> {
                val n = param(0, 1).coerceAtLeast(1)
                cursorX = (cursorX + n).coerceAtMost(MAX_COL)
            }
            'D' -> {
                val n = param(0, 1).coerceAtLeast(1)
                cursorX = (cursorX - n).coerceAtLeast(0)
            }
            'E' -> {
                val n = param(0, 1).coerceAtLeast(1).coerceAtMost(MAX_ROW_JUMP)
                cursorRow += n
                cursorX = 0
                ensureRow(cursorRow)
                trimScrollbackIfNeeded()
            }
            'F' -> {
                val n = param(0, 1).coerceAtLeast(1)
                cursorRow = (cursorRow - n).coerceAtLeast(viewportTop())
                cursorX = 0
            }
            'G',
            '`' -> {
                val col = param(0, 1).coerceAtLeast(1) - 1
                cursorX = col.coerceAtMost(MAX_COL)
            }
            'd' -> {
                val row = param(0, 1).coerceAtLeast(1) - 1
                cursorRow = viewportTop() + row.coerceAtMost(rows - 1)
                ensureRow(cursorRow)
            }
            'H',
            'f' -> {
                val row1 = param(0, 1).coerceAtLeast(1)
                val col1 = param(1, 1).coerceAtLeast(1)
                cursorRow = viewportTop() + (row1 - 1).coerceAtMost(rows - 1)
                cursorX = (col1 - 1).coerceAtMost(MAX_COL)
                ensureRow(cursorRow)
            }
            'J' -> handleEraseDisplay(param(0, 0))
            'K' -> handleEraseLine(param(0, 0))
            'P' -> ensureRow(cursorRow).deleteChars(cursorX, param(0, 1).coerceAtLeast(1))
            '@' ->
                ensureRow(cursorRow)
                    .insertChars(
                        cursorX,
                        param(0, 1).coerceAtLeast(1).coerceAtMost(MAX_COL),
                        currentStyle,
                    )
            'X' ->
                ensureRow(cursorRow).eraseChars(cursorX, param(0, 1).coerceAtLeast(1), currentStyle)
            'L' -> {
                val n = param(0, 1).coerceIn(1, rows)
                val at = cursorRow.coerceIn(0, total)
                if (at < frozen.size) {
                    rowAt(at)
                }
                repeat(n) { active.add(at - frozen.size, obtainRow()) }
                trimScrollbackIfNeeded()
            }
            'M' -> {
                val n = param(0, 1).coerceIn(1, rows)
                val end = (cursorRow + n).coerceAtMost(total)
                if (cursorRow < end) {
                    rowAt(cursorRow)
                    val local = cursorRow - frozen.size
                    repeat(end - cursorRow) { releaseRow(active.removeAt(local)) }
                    if (total == 0) {
                        active.addLast(obtainRow())
                        cursorRow = 0
                    }
                }
            }
            's' -> {
                savedCursorX = cursorX
                savedCursorRow = cursorRow
            }
            'u' -> {
                cursorX = savedCursorX
                cursorRow = savedCursorRow.coerceIn(0, (total - 1).coerceAtLeast(0))
            }
            else -> Unit
        }
    }

    private fun handlePrivateMode(finalChar: Char) {
        val enable =
            when (finalChar) {
                'h' -> true
                'l' -> false
                else -> return
            }
        for (t in 0 until tokCount) {
            if (tokLen[t] != 1) {
                continue
            }
            when (vals[tokStart[t]]) {
                25 -> cursorVisible = enable
                2004 -> mode2004 = enable
                47,
                1047,
                1049 -> switchAltScreen(enable)
            }
        }
    }

    private fun switchAltScreen(enable: Boolean) {
        if (enable == altScreen) {
            return
        }
        altScreen = enable
        if (enable) {
            mainSavedFrozen = frozen
            mainSavedActive = active
            mainSavedCursorX = cursorX
            mainSavedCursorRow = cursorRow
            frozen = ArrayDeque(64)
            active = ArrayDeque<Row>(64).apply { addLast(obtainRow()) }
            cursorX = 0
            cursorRow = 0
        } else {
            val savedFrozen = mainSavedFrozen
            val savedActive = mainSavedActive
            mainSavedFrozen = null
            mainSavedActive = null
            if (savedFrozen != null && savedActive != null) {
                active.forEach(::releaseRow)
                frozen = savedFrozen
                active = savedActive
                cursorX = mainSavedCursorX
                cursorRow = mainSavedCursorRow.coerceIn(0, (total - 1).coerceAtLeast(0))
            }
        }
    }

    private fun handleEraseDisplay(mode: Int) {
        when (mode) {
            0 -> {
                ensureRow(cursorRow).eraseFrom(cursorX)
                while (total > cursorRow + 1) {
                    releaseRow(active.removeLast())
                }
            }
            1 -> {
                val top = viewportTop()
                for (r in top until cursorRow.coerceAtMost(total)) {
                    rowAt(r).eraseFrom(0)
                }
                ensureRow(cursorRow).eraseTo(cursorX, currentStyle)
            }
            2,
            3 -> clearAllLines()
        }
    }

    private fun handleEraseLine(mode: Int) {
        val row = ensureRow(cursorRow)
        when (mode) {
            0 -> row.eraseFrom(cursorX)
            1 -> row.eraseTo(cursorX, currentStyle)
            2 -> row.eraseFrom(0)
        }
    }

    private fun applySgr() {
        if (tokCount == 0) {
            currentStyle = VtStyleBits.DEFAULT
            return
        }
        // Normalize colon-delimited ISO-8613-6 subparameters (e.g. 38:2::r:g:b) alongside ';'.
        var count = 0
        for (t in 0 until tokCount) {
            val start = tokStart[t]
            val len = tokLen[t]
            if (len > 1) {
                val head = sub(start, len, 0)
                val kind = vals[start + 1]
                if ((head == 38 || head == 48) && kind == 2) {
                    // Support both 38:2:r:g:b and 38:2:<colorspace>:r:g:b.
                    val offset = if (len >= 6) 3 else 2
                    sgr[count++] = head
                    sgr[count++] = 2
                    sgr[count++] = sub(start, len, offset)
                    sgr[count++] = sub(start, len, offset + 1)
                    sgr[count++] = sub(start, len, offset + 2)
                } else if ((head == 38 || head == 48) && kind == 5) {
                    sgr[count++] = head
                    sgr[count++] = 5
                    sgr[count++] = sub(start, len, 2)
                } else {
                    sgr[count++] = head
                }
            } else {
                sgr[count++] = vals[start].coerceAtLeast(0)
            }
        }

        var style = currentStyle
        var i = 0
        while (i < count) {
            when (val p = sgr[i]) {
                0 -> style = VtStyleBits.DEFAULT
                1 -> style = style or VtStyleBits.BOLD
                2 -> style = style or VtStyleBits.DIM
                3 -> style = style or VtStyleBits.ITALIC
                4 -> style = style or VtStyleBits.UNDERLINE
                7 -> style = style or VtStyleBits.INVERSE
                9 -> style = style or VtStyleBits.STRIKE
                21,
                22 -> style = style and (VtStyleBits.BOLD or VtStyleBits.DIM).inv()
                23 -> style = style and VtStyleBits.ITALIC.inv()
                24 -> style = style and VtStyleBits.UNDERLINE.inv()
                27 -> style = style and VtStyleBits.INVERSE.inv()
                29 -> style = style and VtStyleBits.STRIKE.inv()
                in 30..37 -> style = VtStyleBits.withFg(style, VtStyleBits.MODE_INDEXED, p - 30)
                38 -> {
                    val mode = if (i + 1 < count) sgr[i + 1] else -1
                    if (mode == 5 && i + 2 < count) {
                        val idx = sgr[i + 2].coerceIn(0, 255)
                        style = VtStyleBits.withFg(style, VtStyleBits.MODE_INDEXED, idx)
                        i += 2
                    } else if (mode == 2 && i + 4 < count) {
                        val rgb = VtStyleBits.rgb(sgr[i + 2], sgr[i + 3], sgr[i + 4])
                        style = VtStyleBits.withFg(style, VtStyleBits.MODE_TRUE, rgb)
                        i += 4
                    }
                }
                39 -> style = VtStyleBits.withFg(style, VtStyleBits.MODE_DEFAULT, 0)
                in 40..47 -> style = VtStyleBits.withBg(style, VtStyleBits.MODE_INDEXED, p - 40)
                48 -> {
                    val mode = if (i + 1 < count) sgr[i + 1] else -1
                    if (mode == 5 && i + 2 < count) {
                        val idx = sgr[i + 2].coerceIn(0, 255)
                        style = VtStyleBits.withBg(style, VtStyleBits.MODE_INDEXED, idx)
                        i += 2
                    } else if (mode == 2 && i + 4 < count) {
                        val rgb = VtStyleBits.rgb(sgr[i + 2], sgr[i + 3], sgr[i + 4])
                        style = VtStyleBits.withBg(style, VtStyleBits.MODE_TRUE, rgb)
                        i += 4
                    }
                }
                49 -> style = VtStyleBits.withBg(style, VtStyleBits.MODE_DEFAULT, 0)
                in 90..97 -> style = VtStyleBits.withFg(style, VtStyleBits.MODE_INDEXED, p - 90 + 8)
                in 100..107 ->
                    style = VtStyleBits.withBg(style, VtStyleBits.MODE_INDEXED, p - 100 + 8)
            }
            i++
        }
        currentStyle = style
    }

    private fun sub(start: Int, len: Int, index: Int): Int =
        if (index < len) vals[start + index].coerceAtLeast(0) else 0

    // Storage.

    private fun obtainRow(): Row {
        val id = nextLineId++
        val pooled = if (rowPool.isEmpty()) null else rowPool.removeAt(rowPool.size - 1)
        return pooled?.also { it.recycle(id) } ?: Row(id)
    }

    private fun releaseRow(row: Row) {
        if (rowPool.size < ROW_POOL_MAX && row.capacity <= ROW_POOL_MAX_CAPACITY) {
            rowPool.add(row)
        }
    }

    /** Mutable access to logical line [index], thawing frozen lines back into rows if needed. */
    private fun rowAt(index: Int): Row {
        while (index < frozen.size) {
            val line = frozen.removeLast()
            val row = obtainRow()
            row.thaw(line)
            active.addFirst(row)
        }
        return active[index - frozen.size]
    }

    private fun ensureRow(row: Int): Row {
        while (total <= row) {
            active.addLast(obtainRow())
        }
        return rowAt(row)
    }

    private fun clearAllLines() {
        frozen.clear()
        active.forEach(::releaseRow)
        active.clear()
        active.addLast(obtainRow())
        cursorX = 0
        cursorRow = 0
    }

    private fun trimScrollbackIfNeeded() {
        val overflow = total - maxLines
        if (overflow > 0) {
            repeat(overflow) {
                if (frozen.isNotEmpty()) {
                    frozen.removeFirst()
                } else {
                    releaseRow(active.removeFirst())
                }
            }
            cursorRow = (cursorRow - overflow).coerceAtLeast(0)
        }
    }

    /** Freezes live rows that scrolled above the viewport into the immutable ring. */
    private fun compactActive() {
        val keep = rows + ACTIVE_SLACK
        while (active.size > keep) {
            val row = active.removeFirst()
            frozen.addLast(row.freeze())
            releaseRow(row)
        }
    }

    private class Row(var id: Long) {
        var cps = IntArray(INITIAL_CAPACITY)
        var styles = LongArray(INITIAL_CAPACITY)
        var size = 0
        private var combining: HashMap<Int, String>? = null
        private var isSoftWrapped = false
        private var dirty = true
        private var cached: VtLine? = null

        val capacity: Int
            get() = cps.size

        fun recycle(newId: Long) {
            id = newId
            size = 0
            combining = null
            isSoftWrapped = false
            dirty = true
            cached = null
        }

        fun markSoftWrapped() {
            if (!isSoftWrapped) {
                isSoftWrapped = true
                dirty = true
            }
        }

        fun thaw(line: VtLine) {
            id = line.id
            val n = line.cellCount
            ensureCapacity(n)
            System.arraycopy(line.cps, 0, cps, 0, n)
            for (run in 0 until line.runCount) {
                val style = line.runStyle(run)
                for (i in line.runStart(run) until line.runEnd(run)) {
                    styles[i] = style
                }
            }
            for (i in 0 until n) {
                if (cps[i] == VtLine.WIDE_TRAIL_CP) {
                    styles[i] = styles[i] or VtStyleBits.WIDE_TRAIL
                    if (i > 0) {
                        styles[i - 1] = styles[i - 1] or VtStyleBits.WIDE_LEAD
                    }
                }
            }
            size = n
            combining = line.combining?.let { HashMap(it) }
            isSoftWrapped = line.isSoftWrapped
            cached = line
            dirty = false
        }

        private fun ensureCapacity(n: Int) {
            if (n <= cps.size) {
                return
            }
            var cap = cps.size.coerceAtLeast(INITIAL_CAPACITY)
            while (cap < n) {
                cap *= 2
            }
            cps = cps.copyOf(cap)
            styles = styles.copyOf(cap)
        }

        private fun padTo(col: Int) {
            if (size >= col) {
                return
            }
            ensureCapacity(col)
            for (i in size until col) {
                cps[i] = SPACE
                styles[i] = VtStyleBits.DEFAULT
            }
            size = col
        }

        private fun setCell(col: Int, cp: Int, style: Long) {
            if (col >= size) {
                padTo(col)
                ensureCapacity(col + 1)
                size = col + 1
            }
            cps[col] = cp
            styles[col] = style
        }

        private fun blank(col: Int, clearFlag: Long) {
            cps[col] = SPACE
            styles[col] = styles[col] and clearFlag.inv()
        }

        /** Overwriting either half of a wide glyph blanks the other half. */
        private fun breakWideAt(col: Int) {
            if (col < 0 || col >= size) {
                return
            }
            val s = styles[col]
            if (VtStyleBits.has(s, VtStyleBits.WIDE_TRAIL)) {
                if (col > 0) {
                    blank(col - 1, VtStyleBits.WIDE_LEAD)
                }
                blank(col, VtStyleBits.WIDE_TRAIL)
            } else if (VtStyleBits.has(s, VtStyleBits.WIDE_LEAD)) {
                if (col + 1 < size) {
                    blank(col + 1, VtStyleBits.WIDE_TRAIL)
                }
                blank(col, VtStyleBits.WIDE_LEAD)
            }
        }

        fun write(col: Int, cp: Int, style: Long, width: Int) {
            breakWideAt(col)
            if (width == 2) {
                breakWideAt(col + 1)
                setCell(col, cp, style or VtStyleBits.WIDE_LEAD)
                setCell(col + 1, VtLine.WIDE_TRAIL_CP, style or VtStyleBits.WIDE_TRAIL)
            } else {
                setCell(col, cp, style)
            }
            combining?.let { map ->
                map.remove(col)
                if (width == 2) {
                    map.remove(col + 1)
                }
            }
            dirty = true
        }

        fun addCombining(col: Int, mark: Int) {
            if (col < 0 || col >= size) {
                return
            }
            val map = combining ?: HashMap<Int, String>(4).also { combining = it }
            val prev = map[col].orEmpty()
            if (prev.length < MAX_COMBINING_CHARS) {
                map[col] = prev + String(Character.toChars(mark))
                dirty = true
            }
        }

        fun eraseFrom(col: Int) {
            if (col <= 0) {
                if (size > 0) {
                    size = 0
                    combining = null
                    dirty = true
                }
            } else if (col < size) {
                if (VtStyleBits.has(styles[col], VtStyleBits.WIDE_TRAIL)) {
                    blank(col - 1, VtStyleBits.WIDE_LEAD)
                }
                size = col
                combining?.keys?.removeAll { it >= col }
                dirty = true
            }
        }

        fun eraseTo(col: Int, style: Long) {
            val end = (col + 1).coerceAtMost(size)
            if (end <= 0) {
                return
            }
            if (end < size && VtStyleBits.has(styles[end], VtStyleBits.WIDE_TRAIL)) {
                blank(end, VtStyleBits.WIDE_TRAIL)
            }
            for (i in 0 until end) {
                cps[i] = SPACE
                styles[i] = style
            }
            combining?.keys?.removeAll { it < end }
            dirty = true
        }

        fun deleteChars(col: Int, count: Int) {
            if (col >= size || count <= 0) {
                return
            }
            val end = (col + count).coerceAtMost(size)
            if (col > 0 && VtStyleBits.has(styles[col], VtStyleBits.WIDE_TRAIL)) {
                blank(col - 1, VtStyleBits.WIDE_LEAD)
            }
            if (end < size && VtStyleBits.has(styles[end], VtStyleBits.WIDE_TRAIL)) {
                blank(end, VtStyleBits.WIDE_TRAIL)
            }
            val removed = end - col
            System.arraycopy(cps, end, cps, col, size - end)
            System.arraycopy(styles, end, styles, col, size - end)
            size -= removed
            shiftCombining(col, end, -removed)
            dirty = true
        }

        fun insertChars(col: Int, count: Int, style: Long) {
            if (count <= 0) {
                return
            }
            val at = col.coerceIn(0, size)
            if (at < size && VtStyleBits.has(styles[at], VtStyleBits.WIDE_TRAIL)) {
                breakWideAt(at)
            }
            ensureCapacity(size + count)
            System.arraycopy(cps, at, cps, at + count, size - at)
            System.arraycopy(styles, at, styles, at + count, size - at)
            for (i in at until at + count) {
                cps[i] = SPACE
                styles[i] = style
            }
            size += count
            shiftCombining(at, at, count)
            dirty = true
        }

        fun eraseChars(col: Int, count: Int, style: Long) {
            val start = col.coerceAtLeast(0)
            val end = (col + count).coerceAtMost(size)
            if (end <= col) {
                return
            }
            if (
                start > 0 && start < size && VtStyleBits.has(styles[start], VtStyleBits.WIDE_TRAIL)
            ) {
                blank(start - 1, VtStyleBits.WIDE_LEAD)
            }
            if (end < size && VtStyleBits.has(styles[end], VtStyleBits.WIDE_TRAIL)) {
                blank(end, VtStyleBits.WIDE_TRAIL)
            }
            for (i in start until end) {
                cps[i] = SPACE
                styles[i] = style
            }
            combining?.keys?.removeAll { it in start until end }
            dirty = true
        }

        /** Drops marks in [dropFrom, dropTo) and moves marks at or after [dropTo] by [delta]. */
        private fun shiftCombining(dropFrom: Int, dropTo: Int, delta: Int) {
            val map = combining ?: return
            if (map.isEmpty()) {
                return
            }
            val next = HashMap<Int, String>(map.size)
            for ((col, marks) in map) {
                when {
                    col < dropFrom -> next[col] = marks
                    col < dropTo -> Unit
                    else -> next[col + delta] = marks
                }
            }
            combining = next
        }

        fun freeze(): VtLine {
            val existing = cached
            if (!dirty && existing != null) {
                return existing
            }
            val line = if (size == 0) VtLine.empty(id, isSoftWrapped) else build()
            cached = line
            dirty = false
            return line
        }

        private fun build(): VtLine {
            val n = size
            val marks = combining?.takeIf { it.isNotEmpty() }
            var ascii = marks == null
            var runs = 1
            var prev = styles[0] and VtStyleBits.STYLE_MASK
            for (i in 0 until n) {
                val s = styles[i] and VtStyleBits.STYLE_MASK
                if (s != prev) {
                    runs++
                    prev = s
                }
                val cp = cps[i]
                if (cp < 0x20 || cp > 0x7E) {
                    ascii = false
                }
            }
            val runStarts = IntArray(runs)
            val runStyles = LongArray(runs)
            var run = 0
            prev = styles[0] and VtStyleBits.STYLE_MASK
            runStyles[0] = prev
            for (i in 1 until n) {
                val s = styles[i] and VtStyleBits.STYLE_MASK
                if (s != prev) {
                    run++
                    runStarts[run] = i
                    runStyles[run] = s
                    prev = s
                }
            }
            return VtLine(
                id = id,
                cps = cps.copyOf(n),
                cellCount = n,
                runStarts = runStarts,
                runStyles = runStyles,
                combining = marks?.let { HashMap(it) },
                isSoftWrapped = isSoftWrapped,
                asciiOnly = ascii,
            )
        }
    }

    companion object {
        const val DEFAULT_MAX_LINES = 4_000
        const val MAX_COL = 4_096

        private const val SPACE = 0x20
        private const val CSI_MAX = 128
        private const val MAX_TOKENS = 64
        private const val MAX_VALS = 160
        private const val EMPTY = -1
        private const val INVALID = -2
        private const val MAX_ROW_JUMP = 10_000
        private const val INITIAL_CAPACITY = 64
        private const val ACTIVE_SLACK = 16
        private const val ACTIVE_COMPACT_THRESHOLD = 64
        private const val ROW_POOL_MAX = 96
        private const val ROW_POOL_MAX_CAPACITY = 512
        private const val MAX_COMBINING_CHARS = 16
    }
}
