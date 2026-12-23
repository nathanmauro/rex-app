package dev.nathan.rex.vt.legacy

// Frozen copy of the pre-ring-buffer VtEngine (rex-app 13041a4), kept only as the golden
// oracle for VtEngineParityTest. Do not modify: parity is measured against this behavior.

import dev.nathan.rex.vt.VtColor
import dev.nathan.rex.vt.VtSpan
import dev.nathan.rex.vt.VtStyle
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharsetDecoder
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets

data class LegacyVtLine(val id: Long, val spans: List<VtSpan>, val isSoftWrapped: Boolean = false) {
    val plainText: String
        get() = buildString { spans.forEach { append(it.text) } }
}

data class LegacyVtSnapshot(
    val lines: List<LegacyVtLine>,
    val cols: Int,
    val rows: Int,
    val cursorX: Int,
    val cursorY: Int,
    val cursorVisible: Boolean,
    val altScreen: Boolean,
    val mode2004: Boolean,
    val resetToken: Long,
    val version: Long,
)

class LegacyVtEngine(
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

    private data class MutableCell(
        var ch: Char = ' ',
        var style: VtStyle = VtStyle.DEFAULT,
    )

    private class MutableLine(val id: Long, var isSoftWrapped: Boolean = false) {
        val cells = ArrayList<MutableCell>(64)
        var dirty = true
        var cached: LegacyVtLine =
            LegacyVtLine(id = id, spans = emptyList(), isSoftWrapped = isSoftWrapped)

        fun put(col: Int, ch: Char, style: VtStyle) {
            while (cells.size < col) {
                cells.add(MutableCell(' ', VtStyle.DEFAULT))
            }
            if (col == cells.size) {
                cells.add(MutableCell(ch, style))
            } else {
                val cell = cells[col]
                cell.ch = ch
                cell.style = style
            }
            dirty = true
        }

        fun eraseFrom(col: Int) {
            if (col <= 0) {
                if (cells.isNotEmpty()) {
                    cells.clear()
                    dirty = true
                }
            } else if (col < cells.size) {
                cells.subList(col, cells.size).clear()
                dirty = true
            }
        }

        fun eraseTo(col: Int, style: VtStyle) {
            val end = (col + 1).coerceAtMost(cells.size)
            for (i in 0 until end) {
                cells[i].ch = ' '
                cells[i].style = style
            }
            if (end > 0) {
                dirty = true
            }
        }

        fun deleteChars(col: Int, count: Int) {
            if (col >= cells.size || count <= 0) return
            val end = (col + count).coerceAtMost(cells.size)
            cells.subList(col, end).clear()
            dirty = true
        }

        fun insertChars(col: Int, count: Int, style: VtStyle) {
            if (count <= 0) return
            val clamped = col.coerceIn(0, cells.size)
            repeat(count) { cells.add(clamped, MutableCell(' ', style)) }
            dirty = true
        }

        fun eraseChars(col: Int, count: Int, style: VtStyle) {
            val end = (col + count).coerceAtMost(cells.size)
            for (i in col.coerceAtLeast(0) until end) {
                cells[i].ch = ' '
                cells[i].style = style
            }
            if (end > col) {
                dirty = true
            }
        }

        fun freeze(): LegacyVtLine {
            if (!dirty) {
                return cached
            }
            if (cells.isEmpty()) {
                cached = LegacyVtLine(id = id, spans = emptyList(), isSoftWrapped = isSoftWrapped)
                dirty = false
                return cached
            }
            val spans = ArrayList<VtSpan>(8)
            val sb = StringBuilder(cells.size)
            var runStyle = cells[0].style
            for (cell in cells) {
                if (cell.style == runStyle) {
                    sb.append(cell.ch)
                } else {
                    if (sb.isNotEmpty()) {
                        spans.add(VtSpan(sb.toString(), runStyle))
                        sb.setLength(0)
                    }
                    runStyle = cell.style
                    sb.append(cell.ch)
                }
            }
            if (sb.isNotEmpty()) {
                spans.add(VtSpan(sb.toString(), runStyle))
            }
            cached = LegacyVtLine(id = id, spans = spans, isSoftWrapped = isSoftWrapped)
            dirty = false
            return cached
        }
    }

    private val lock = Any()
    private val utf8Decoder: CharsetDecoder =
        StandardCharsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPLACE)
            .onUnmappableCharacter(CodingErrorAction.REPLACE)
    private var pendingBytes = ByteArray(0)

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

    private var currentStyle = VtStyle.DEFAULT
    private var parseState = ParseState.GROUND
    private val csiBuffer = StringBuilder(32)
    private val lines = ArrayList<MutableLine>(256).apply { add(MutableLine(nextLineId++)) }

    private var mainSavedLines: ArrayList<MutableLine>? = null
    private var mainSavedCursorX = 0
    private var mainSavedCursorRow = 0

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
    ): LegacyVtSnapshot =
        synchronized(lock) {
            this.cols = cols.coerceAtLeast(20)
            this.rows = rows.coerceAtLeast(5)
            this.mode2004 = mode2004
            this.altScreen = altScreen
            this.cursorVisible = cursorVisible
            pendingBytes = ByteArray(0)
            utf8Decoder.reset()
            currentStyle = VtStyle.DEFAULT
            parseState = ParseState.GROUND
            csiBuffer.setLength(0)
            mainSavedLines = null
            lines.clear()
            lines.add(MutableLine(nextLineId++))
            cursorX = 0
            cursorRow = 0
            resetToken++
            version++
            buildSnapshotLocked()
        }

    fun updateMeta(
        cols: Int? = null,
        rows: Int? = null,
        mode2004: Boolean? = null,
        altScreen: Boolean? = null,
        cursorVisible: Boolean? = null,
    ): LegacyVtSnapshot =
        synchronized(lock) {
            cols?.let { this.cols = it.coerceAtLeast(20) }
            rows?.let { this.rows = it.coerceAtLeast(5) }
            mode2004?.let { this.mode2004 = it }
            altScreen?.let { this.altScreen = it }
            cursorVisible?.let { this.cursorVisible = it }
            version++
            buildSnapshotLocked()
        }

    fun feed(
        bytes: ByteArray,
        offset: Int = 0,
        length: Int = bytes.size - offset,
    ): LegacyVtSnapshot =
        synchronized(lock) {
            if (length <= 0) {
                return buildSnapshotLocked()
            }
            val input =
                if (pendingBytes.isEmpty()) {
                    ByteBuffer.wrap(bytes, offset, length)
                } else {
                    val combined = ByteArray(pendingBytes.size + length)
                    System.arraycopy(pendingBytes, 0, combined, 0, pendingBytes.size)
                    System.arraycopy(bytes, offset, combined, pendingBytes.size, length)
                    pendingBytes = ByteArray(0)
                    ByteBuffer.wrap(combined)
                }

            val out = CharBuffer.allocate(input.remaining() + 8)
            utf8Decoder.decode(input, out, false)
            if (input.hasRemaining()) {
                val tail = ByteArray(input.remaining())
                input.get(tail)
                pendingBytes = tail
            }
            out.flip()
            processCharsLocked(out)
            version++
            buildSnapshotLocked()
        }

    fun feed(text: String): LegacyVtSnapshot =
        synchronized(lock) {
            if (text.isEmpty()) {
                return buildSnapshotLocked()
            }
            processCharsLocked(text)
            version++
            buildSnapshotLocked()
        }

    fun snapshot(): LegacyVtSnapshot = synchronized(lock) { buildSnapshotLocked() }

    private fun buildSnapshotLocked(): LegacyVtSnapshot {
        val frozen = ArrayList<LegacyVtLine>(lines.size)
        for (line in lines) {
            frozen.add(line.freeze())
        }
        return LegacyVtSnapshot(
            lines = frozen,
            cols = cols,
            rows = rows,
            cursorX = cursorX,
            cursorY = cursorRow,
            cursorVisible = cursorVisible,
            altScreen = altScreen,
            mode2004 = mode2004,
            resetToken = resetToken,
            version = version,
        )
    }

    private fun processCharsLocked(seq: CharSequence) {
        val len = seq.length
        for (i in 0 until len) {
            val ch = seq[i]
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
                        if (ch == '\\') {
                            ParseState.GROUND
                        } else if (ch == '\u001B') {
                            ParseState.OSC_ESC
                        } else {
                            ParseState.OSC_STRING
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
    }

    private fun handleGround(ch: Char) {
        when (ch) {
            '\u001B' -> parseState = ParseState.ESCAPE
            '\n',
            '\u000B',
            '\u000C' -> {
                cursorRow++
                cursorX = 0
                ensureRow(cursorRow)
                trimScrollbackIfNeeded()
            }
            '\r' -> cursorX = 0
            '\b' -> cursorX = (cursorX - 1).coerceAtLeast(0)
            '\t' -> {
                val nextStop = ((cursorX / 8) + 1) * 8
                val line = ensureRow(cursorRow)
                while (cursorX < nextStop) {
                    line.put(cursorX, ' ', currentStyle)
                    cursorX++
                }
            }
            '\u0000',
            '\u0007',
            '\u000E',
            '\u000F' -> Unit
            else -> {
                if (ch.code < 0x20 || ch.code == 0x7F) {
                    return
                }
                // Keep logical lines unwrapped (no forced hard wrap) so Compose wraps cleanly to
                // phone width and copy/selection never inserts spurious line breaks.
                val line = ensureRow(cursorRow)
                line.put(cursorX, ch, currentStyle)
                cursorX++
            }
        }
    }

    private fun handleEscape(ch: Char) {
        when (ch) {
            '[' -> {
                csiBuffer.setLength(0)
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
                cursorRow = savedCursorRow.coerceIn(0, (lines.size - 1).coerceAtLeast(0))
                parseState = ParseState.GROUND
            }
            'c' -> {
                currentStyle = VtStyle.DEFAULT
                lines.clear()
                lines.add(MutableLine(nextLineId++))
                cursorX = 0
                cursorRow = 0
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
                cursorRow++
                cursorX = 0
                ensureRow(cursorRow)
                trimScrollbackIfNeeded()
                parseState = ParseState.GROUND
            }
            else -> parseState = ParseState.GROUND
        }
    }

    private fun handleCsi(ch: Char) {
        val code = ch.code
        if (code in 0x40..0x7E) {
            dispatchCsi(csiBuffer.toString(), ch)
            csiBuffer.setLength(0)
            parseState = ParseState.GROUND
        } else if (code == 0x1B) {
            csiBuffer.setLength(0)
            parseState = ParseState.ESCAPE
        } else if (code == 0x18 || code == 0x1A) {
            csiBuffer.setLength(0)
            parseState = ParseState.GROUND
        } else if (csiBuffer.length < 128) {
            csiBuffer.append(ch)
        }
    }

    private fun viewportTop(): Int = (lines.size - rows).coerceAtLeast(0)

    private fun dispatchCsi(rawParams: String, finalChar: Char) {
        val isPrivate = rawParams.startsWith("?")
        val clean =
            if (isPrivate || rawParams.startsWith(">") || rawParams.startsWith("!")) {
                rawParams.substring(1)
            } else {
                rawParams
            }

        if (isPrivate) {
            handlePrivateMode(clean, finalChar)
            return
        }

        when (finalChar) {
            'm' -> applySgr(clean)
            'A' -> {
                val n = firstParam(clean, 1).coerceAtLeast(1)
                cursorRow = (cursorRow - n).coerceAtLeast(viewportTop())
            }
            'B',
            'e' -> {
                val n = firstParam(clean, 1).coerceAtLeast(1)
                cursorRow += n
                ensureRow(cursorRow)
                trimScrollbackIfNeeded()
            }
            'C',
            'a' -> {
                val n = firstParam(clean, 1).coerceAtLeast(1)
                cursorX = (cursorX + n).coerceAtMost(MAX_COL)
            }
            'D' -> {
                val n = firstParam(clean, 1).coerceAtLeast(1)
                cursorX = (cursorX - n).coerceAtLeast(0)
            }
            'E' -> {
                val n = firstParam(clean, 1).coerceAtLeast(1)
                cursorRow += n
                cursorX = 0
                ensureRow(cursorRow)
                trimScrollbackIfNeeded()
            }
            'F' -> {
                val n = firstParam(clean, 1).coerceAtLeast(1)
                cursorRow = (cursorRow - n).coerceAtLeast(viewportTop())
                cursorX = 0
            }
            'G',
            '`' -> {
                val col = firstParam(clean, 1).coerceAtLeast(1) - 1
                cursorX = col.coerceAtMost(MAX_COL)
            }
            'd' -> {
                val row = firstParam(clean, 1).coerceAtLeast(1) - 1
                cursorRow = viewportTop() + row.coerceAtMost(rows - 1)
                ensureRow(cursorRow)
            }
            'H',
            'f' -> {
                val parts = clean.split(';')
                val row1 = parts.getOrNull(0)?.toIntOrNull()?.coerceAtLeast(1) ?: 1
                val col1 = parts.getOrNull(1)?.toIntOrNull()?.coerceAtLeast(1) ?: 1
                cursorRow = viewportTop() + (row1 - 1).coerceAtMost(rows - 1)
                cursorX = (col1 - 1).coerceAtMost(MAX_COL)
                ensureRow(cursorRow)
            }
            'J' -> handleEraseDisplay(firstParam(clean, 0))
            'K' -> handleEraseLine(firstParam(clean, 0))
            'P' -> ensureRow(cursorRow).deleteChars(cursorX, firstParam(clean, 1).coerceAtLeast(1))
            '@' ->
                ensureRow(cursorRow)
                    .insertChars(cursorX, firstParam(clean, 1).coerceAtLeast(1), currentStyle)
            'X' ->
                ensureRow(cursorRow)
                    .eraseChars(cursorX, firstParam(clean, 1).coerceAtLeast(1), currentStyle)
            'L' -> {
                val n = firstParam(clean, 1).coerceIn(1, rows)
                repeat(n) {
                    lines.add(cursorRow.coerceIn(0, lines.size), MutableLine(nextLineId++))
                }
                trimScrollbackIfNeeded()
            }
            'M' -> {
                val n = firstParam(clean, 1).coerceIn(1, rows)
                val end = (cursorRow + n).coerceAtMost(lines.size)
                if (cursorRow < end) {
                    lines.subList(cursorRow, end).clear()
                    if (lines.isEmpty()) {
                        lines.add(MutableLine(nextLineId++))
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
                cursorRow = savedCursorRow.coerceIn(0, (lines.size - 1).coerceAtLeast(0))
            }
            else -> Unit
        }
    }

    private fun handlePrivateMode(clean: String, finalChar: Char) {
        val enable =
            when (finalChar) {
                'h' -> true
                'l' -> false
                else -> return
            }
        val modes = clean.split(';').mapNotNull { it.toIntOrNull() }
        for (mode in modes) {
            when (mode) {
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
            mainSavedLines = ArrayList(lines)
            mainSavedCursorX = cursorX
            mainSavedCursorRow = cursorRow
            lines.clear()
            lines.add(MutableLine(nextLineId++))
            cursorX = 0
            cursorRow = 0
        } else {
            val saved = mainSavedLines
            mainSavedLines = null
            if (saved != null && saved.isNotEmpty()) {
                lines.clear()
                lines.addAll(saved)
                cursorX = mainSavedCursorX
                cursorRow = mainSavedCursorRow.coerceIn(0, lines.size - 1)
            }
        }
    }

    private fun handleEraseDisplay(mode: Int) {
        when (mode) {
            0 -> {
                ensureRow(cursorRow).eraseFrom(cursorX)
                if (cursorRow + 1 < lines.size) {
                    lines.subList(cursorRow + 1, lines.size).clear()
                }
            }
            1 -> {
                val top = viewportTop()
                for (r in top until cursorRow.coerceAtMost(lines.size)) {
                    lines[r].eraseFrom(0)
                }
                ensureRow(cursorRow).eraseTo(cursorX, currentStyle)
            }
            2,
            3 -> {
                lines.clear()
                lines.add(MutableLine(nextLineId++))
                cursorX = 0
                cursorRow = 0
            }
        }
    }

    private fun handleEraseLine(mode: Int) {
        val line = ensureRow(cursorRow)
        when (mode) {
            0 -> line.eraseFrom(cursorX)
            1 -> line.eraseTo(cursorX, currentStyle)
            2 -> line.eraseFrom(0)
        }
    }

    private fun applySgr(clean: String) {
        if (clean.isEmpty()) {
            currentStyle = VtStyle.DEFAULT
            return
        }
        // Normalize colon-delimited ISO-8613-6 subparameters (e.g. 38:2::r:g:b) alongside ';'.
        val rawTokens = clean.split(';')
        val params = IntArray(rawTokens.size * 6)
        var count = 0
        for (token in rawTokens) {
            if (token.contains(':')) {
                val subs = token.split(':')
                val head = subs.getOrNull(0)?.toIntOrNull() ?: 0
                val kind = subs.getOrNull(1)?.toIntOrNull()
                if ((head == 38 || head == 48) && kind == 2) {
                    // Support both 38:2:r:g:b and 38:2:<colorspace>:r:g:b.
                    val offset = if (subs.size >= 6) 3 else 2
                    params[count++] = head
                    params[count++] = 2
                    params[count++] = subs.getOrNull(offset)?.toIntOrNull() ?: 0
                    params[count++] = subs.getOrNull(offset + 1)?.toIntOrNull() ?: 0
                    params[count++] = subs.getOrNull(offset + 2)?.toIntOrNull() ?: 0
                } else if ((head == 38 || head == 48) && kind == 5) {
                    params[count++] = head
                    params[count++] = 5
                    params[count++] = subs.getOrNull(2)?.toIntOrNull() ?: 0
                } else {
                    params[count++] = head
                }
            } else {
                params[count++] = if (token.isEmpty()) 0 else (token.toIntOrNull() ?: 0)
            }
        }

        var style = currentStyle
        var i = 0
        while (i < count) {
            when (val p = params[i]) {
                0 -> style = VtStyle.DEFAULT
                1 -> style = style.copy(bold = true)
                2 -> style = style.copy(dim = true)
                3 -> style = style.copy(italic = true)
                4 -> style = style.copy(underline = true)
                7 -> style = style.copy(inverse = true)
                9 -> style = style.copy(strikethrough = true)
                21,
                22 -> style = style.copy(bold = false, dim = false)
                23 -> style = style.copy(italic = false)
                24 -> style = style.copy(underline = false)
                27 -> style = style.copy(inverse = false)
                29 -> style = style.copy(strikethrough = false)
                in 30..37 -> style = style.copy(fg = VtColor.Indexed(p - 30))
                38 -> {
                    val mode = if (i + 1 < count) params[i + 1] else -1
                    if (mode == 5 && i + 2 < count) {
                        style = style.copy(fg = VtColor.Indexed(params[i + 2].coerceIn(0, 255)))
                        i += 2
                    } else if (mode == 2 && i + 4 < count) {
                        style =
                            style.copy(
                                fg =
                                    VtColor.TrueColor(
                                        r = params[i + 2].coerceIn(0, 255),
                                        g = params[i + 3].coerceIn(0, 255),
                                        b = params[i + 4].coerceIn(0, 255),
                                    ),
                            )
                        i += 4
                    }
                }
                39 -> style = style.copy(fg = VtColor.Default)
                in 40..47 -> style = style.copy(bg = VtColor.Indexed(p - 40))
                48 -> {
                    val mode = if (i + 1 < count) params[i + 1] else -1
                    if (mode == 5 && i + 2 < count) {
                        style = style.copy(bg = VtColor.Indexed(params[i + 2].coerceIn(0, 255)))
                        i += 2
                    } else if (mode == 2 && i + 4 < count) {
                        style =
                            style.copy(
                                bg =
                                    VtColor.TrueColor(
                                        r = params[i + 2].coerceIn(0, 255),
                                        g = params[i + 3].coerceIn(0, 255),
                                        b = params[i + 4].coerceIn(0, 255),
                                    ),
                            )
                        i += 4
                    }
                }
                49 -> style = style.copy(bg = VtColor.Default)
                in 90..97 -> style = style.copy(fg = VtColor.Indexed(p - 90 + 8))
                in 100..107 -> style = style.copy(bg = VtColor.Indexed(p - 100 + 8))
            }
            i++
        }
        currentStyle = style
    }

    private fun firstParam(clean: String, default: Int): Int {
        if (clean.isEmpty()) return default
        val semi = clean.indexOf(';')
        val token = if (semi >= 0) clean.substring(0, semi) else clean
        return token.toIntOrNull() ?: default
    }

    private fun ensureRow(row: Int): MutableLine {
        while (lines.size <= row) {
            lines.add(MutableLine(nextLineId++))
        }
        return lines[row]
    }

    private fun trimScrollbackIfNeeded() {
        val overflow = lines.size - maxLines
        if (overflow > 0) {
            lines.subList(0, overflow).clear()
            cursorRow = (cursorRow - overflow).coerceAtLeast(0)
        }
    }

    companion object {
        const val DEFAULT_MAX_LINES = 10_000
        private const val MAX_COL = 4_096
    }
}
