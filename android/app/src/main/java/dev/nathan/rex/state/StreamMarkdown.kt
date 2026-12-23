package dev.nathan.rex.state

/** One block of a chat message, in reading order. */
sealed interface MdBlock {
    data class Paragraph(val text: String) : MdBlock

    data class Heading(val level: Int, val text: String) : MdBlock

    data class ItemList(val items: List<MdListItem>) : MdBlock

    data class CodeFence(val lang: String, val code: String) : MdBlock

    data class Quote(val text: String) : MdBlock

    data class Table(val header: List<String>, val rows: List<List<String>>) : MdBlock

    data object Rule : MdBlock
}

/** A list row. [number] is the item's own marker ("3.") for a numbered list, null for a bullet. */
data class MdListItem(val depth: Int, val number: String?, val text: String)

/** A run of inline text and the styles that apply to all of it. */
data class MdSpan(
    val text: String,
    val bold: Boolean = false,
    val italic: Boolean = false,
    val code: Boolean = false,
    val strike: Boolean = false,
    val link: String? = null,
)

/**
 * The Markdown an agent actually writes in a chat turn, and no more: paragraphs, headings, lists,
 * fenced code, quotes, pipe tables and rules, with bold, italic, code, strike and links inline.
 *
 * It never fails: text it does not understand stays as written, and a turn cut off mid-stream (an
 * open fence, half a table) still parses.
 */
object StreamMarkdown {
    private const val MAX_LIST_DEPTH = 4

    private val FENCE = Regex("""^\s*(```+|~~~+)\s*(.*)$""")
    private val HEADING = Regex("""^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$""")
    private val RULE = Regex("""^\s{0,3}([-*_])(\s*\1){2,}\s*$""")
    private val BULLET = Regex("""^(\s*)[-*+•]\s+(.*)$""")
    private val NUMBERED = Regex("""^(\s*)(\d{1,3})[.)]\s+(.*)$""")
    private val TASK = Regex("""^\[([ xX])]\s+(.*)$""")
    private val QUOTE = Regex("""^\s{0,3}>\s?(.*)$""")
    private val TABLE_RULE = Regex("""^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$""")
    private val BARE_URL = Regex("""https?://[^\s<>()\[\]`"']+[^\s<>()\[\]`"'.,;:!?]""")

    fun parseBlocks(raw: String): List<MdBlock> {
        val lines = raw.replace("\r\n", "\n").split('\n')
        val blocks = ArrayList<MdBlock>()

        val paragraph = ArrayList<String>()
        val quote = ArrayList<String>()
        val items = ArrayList<MdListItem>()

        fun flushParagraph() {
            if (paragraph.isNotEmpty()) {
                blocks += MdBlock.Paragraph(paragraph.joinToString("\n"))
                paragraph.clear()
            }
        }

        fun flushQuote() {
            if (quote.isNotEmpty()) {
                blocks += MdBlock.Quote(quote.joinToString("\n").trim('\n'))
                quote.clear()
            }
        }

        fun flushList() {
            if (items.isNotEmpty()) {
                blocks += MdBlock.ItemList(items.toList())
                items.clear()
            }
        }

        fun flushAll() {
            flushParagraph()
            flushQuote()
            flushList()
        }

        var index = 0

        while (index < lines.size) {
            val line = lines[index]
            val fence = FENCE.matchEntire(line)

            if (fence != null) {
                flushAll()

                val marker = fence.groupValues[1]
                val code = ArrayList<String>()
                index++

                while (index < lines.size && !closesFence(lines[index], marker)) {
                    code += lines[index]
                    index++
                }

                blocks += MdBlock.CodeFence(fence.groupValues[2].trim(), dedent(code))

                // Past the closing fence, or past the end when the turn was cut off inside it.
                index++
                continue
            }

            if (line.isBlank()) {
                flushParagraph()
                flushQuote()

                // A list survives a blank line: the next line decides whether it goes on.
                index++
                continue
            }

            val heading = HEADING.matchEntire(line)
            val bullet = BULLET.matchEntire(line)
            val numbered = NUMBERED.matchEntire(line)
            val quoted = QUOTE.matchEntire(line)

            when {
                heading != null -> {
                    flushAll()
                    blocks += MdBlock.Heading(heading.groupValues[1].length, heading.groupValues[2])
                }

                RULE.matches(line) -> {
                    flushAll()
                    blocks += MdBlock.Rule
                }

                bullet != null -> {
                    flushParagraph()
                    flushQuote()
                    items += listItem(bullet.groupValues[1], null, bullet.groupValues[2])
                }

                numbered != null -> {
                    flushParagraph()
                    flushQuote()

                    val number = numbered.groupValues[2] + "."

                    items += listItem(numbered.groupValues[1], number, numbered.groupValues[3])
                }

                // An indented line under a list item is more of that item.
                items.isNotEmpty() && paragraph.isEmpty() && line.startsWith("  ") -> {
                    val last = items.removeAt(items.lastIndex)

                    items += last.copy(text = last.text + "\n" + line.trim())
                }

                quoted != null -> {
                    flushParagraph()
                    flushList()
                    quote += quoted.groupValues[1]
                }

                startsTable(lines, index) -> {
                    flushAll()

                    val header = tableCells(line)
                    val rows = ArrayList<List<String>>()
                    index += 2

                    while (index < lines.size && lines[index].contains('|')) {
                        rows += tableCells(lines[index])
                        index++
                    }

                    blocks += MdBlock.Table(header, rows)
                    continue
                }

                else -> {
                    flushQuote()
                    flushList()
                    paragraph += line.trimEnd()
                }
            }

            index++
        }

        flushAll()

        return blocks
    }

    private fun closesFence(line: String, marker: String): Boolean {
        val trimmed = line.trim()

        return trimmed.startsWith(marker) && trimmed.all { it == marker[0] }
    }

    /** A fence inside a list item is indented with it; the code should not be. */
    private fun dedent(code: List<String>): String {
        val indent = code.filter { it.isNotBlank() }.minOfOrNull { it.indentWidth() } ?: 0

        return code.joinToString("\n") { it.drop(indent.coerceAtMost(it.length)) }.trimEnd()
    }

    private fun String.indentWidth(): Int = length - trimStart().length

    private fun listItem(indent: String, number: String?, text: String): MdListItem {
        val width = indent.count { it == ' ' } + 4 * indent.count { it == '\t' }
        val depth = (width / 2).coerceAtMost(MAX_LIST_DEPTH)
        val task = TASK.matchEntire(text)

        if (task == null) {
            return MdListItem(depth, number, text)
        }

        val box = if (task.groupValues[1] == " ") "☐" else "☑"

        return MdListItem(depth, number, box + " " + task.groupValues[2])
    }

    private fun startsTable(lines: List<String>, index: Int): Boolean {
        val next = lines.getOrNull(index + 1) ?: return false

        return lines[index].contains('|') && next.contains('-') && TABLE_RULE.matches(next)
    }

    private fun tableCells(line: String): List<String> {
        val cells = ArrayList<String>()
        val cell = StringBuilder()
        var inCode = false
        var index = 0

        while (index < line.length) {
            val ch = line[index]

            when {
                ch == '\\' && line.getOrNull(index + 1) == '|' -> {
                    cell.append('|')
                    index++
                }

                ch == '`' -> {
                    inCode = !inCode
                    cell.append(ch)
                }

                ch == '|' && !inCode -> {
                    cells += cell.toString().trim()
                    cell.setLength(0)
                }

                else -> cell.append(ch)
            }

            index++
        }

        cells += cell.toString().trim()

        // The pipes that open and close a row leave an empty cell at each end.
        val first = if (line.trimStart().startsWith("|")) 1 else 0
        val last = if (line.trimEnd().endsWith("|") && cells.size > first) 1 else 0

        return cells.subList(first, cells.size - last)
    }

    fun parseInline(text: String): List<MdSpan> {
        val spans = ArrayList<MdSpan>()

        parseInlineInto(text, MdSpan(""), spans)

        return merge(spans)
    }

    private fun parseInlineInto(text: String, style: MdSpan, out: MutableList<MdSpan>) {
        val plain = StringBuilder()

        fun flushPlain() {
            if (plain.isNotEmpty()) {
                emitPlain(plain.toString(), style, out)
                plain.setLength(0)
            }
        }

        var index = 0

        while (index < text.length) {
            val ch = text[index]

            if (ch == '\\' && index + 1 < text.length && text[index + 1] in ESCAPABLE) {
                plain.append(text[index + 1])
                index += 2
                continue
            }

            if (ch == '`') {
                val ticks = text.runLength(index, '`')
                val close = closingTicks(text, index + ticks, ticks)

                if (close >= 0) {
                    val code = codeText(text.substring(index + ticks, close))

                    flushPlain()
                    out += style.copy(text = code, code = true)
                    index = close + ticks
                    continue
                }

                // No closing fence: the backticks are just text.
                plain.append(text, index, index + ticks)
                index += ticks
                continue
            }

            if (ch == '[' && style.link == null) {
                val link = linkAt(text, index)

                if (link != null) {
                    flushPlain()
                    parseInlineInto(link.label, style.copy(link = link.url), out)
                    index = link.end
                    continue
                }
            }

            val delimiter = delimiterAt(text, index)

            if (delimiter != null) {
                val close = closingDelimiter(text, index, delimiter)

                if (close > 0) {
                    flushPlain()

                    val inner = text.substring(index + delimiter.length, close)
                    val innerStyle =
                        when (delimiter) {
                            "**",
                            "__" -> style.copy(bold = true)
                            "~~" -> style.copy(strike = true)
                            else -> style.copy(italic = true)
                        }

                    parseInlineInto(inner, innerStyle, out)
                    index = close + delimiter.length
                    continue
                }

                // Nothing closes it, so all of it is text: half a "**" must not open an italic.
                plain.append(text, index, index + delimiter.length)
                index += delimiter.length
                continue
            }

            plain.append(ch)
            index++
        }

        flushPlain()
    }

    /** Plain text, with any bare web address in it turned into a link. */
    private fun emitPlain(text: String, style: MdSpan, out: MutableList<MdSpan>) {
        if (style.link != null || !text.contains("://")) {
            out += style.copy(text = text)
            return
        }

        var from = 0

        for (match in BARE_URL.findAll(text)) {
            if (match.range.first > from) {
                out += style.copy(text = text.substring(from, match.range.first))
            }

            out += style.copy(text = match.value, link = match.value)
            from = match.range.last + 1
        }

        if (from < text.length) {
            out += style.copy(text = text.substring(from))
        }
    }

    private fun String.runLength(from: Int, ch: Char): Int {
        var end = from

        while (end < length && this[end] == ch) {
            end++
        }

        return end - from
    }

    /** Where the run of exactly [ticks] backticks that closes a code span starts, or -1. */
    private fun closingTicks(text: String, from: Int, ticks: Int): Int {
        var at = from

        while (at < text.length) {
            val close = text.indexOf('`', at)

            if (close < 0) {
                return -1
            }

            val run = text.runLength(close, '`')

            if (run == ticks) {
                return close
            }

            at = close + run
        }

        return -1
    }

    /** Code that itself holds a backtick is written with a space inside each fence. */
    private fun codeText(raw: String): String =
        if (raw.length > 2 && raw.startsWith(" ") && raw.endsWith(" ") && raw.isNotBlank()) {
            raw.substring(1, raw.length - 1)
        } else {
            raw
        }

    private class Link(val label: String, val url: String, val end: Int)

    private fun linkAt(text: String, start: Int): Link? {
        val labelEnd = text.indexOf("](", start + 1)

        if (labelEnd < 0 || text.substring(start + 1, labelEnd).contains('\n')) {
            return null
        }

        val urlEnd = text.indexOf(')', labelEnd + 2)

        if (urlEnd < 0) {
            return null
        }

        val url = text.substring(labelEnd + 2, urlEnd).trim().substringBefore(' ')

        if (url.isEmpty()) {
            return null
        }

        return Link(text.substring(start + 1, labelEnd), url, urlEnd + 1)
    }

    private fun delimiterAt(text: String, index: Int): String? {
        val delimiter =
            when {
                text.startsWith("**", index) -> "**"
                text.startsWith("__", index) -> "__"
                text.startsWith("~~", index) -> "~~"
                text[index] == '*' -> "*"
                text[index] == '_' -> "_"
                else -> return null
            }

        val after = text.getOrNull(index + delimiter.length)

        // An opener hugs the text it opens: "2 * 3" and "a ** b" are not emphasis.
        if (after == null || after.isWhitespace()) {
            return null
        }

        // An underscore inside a word is a name: snake_case, not emphasis.
        if (delimiter[0] == '_' && text.getOrNull(index - 1)?.isLetterOrDigit() == true) {
            return null
        }

        return delimiter
    }

    /** Where the delimiter that closes the one at [open] starts, or -1. */
    private fun closingDelimiter(text: String, open: Int, delimiter: String): Int {
        val paired = pairedClose(text, open, delimiter)

        if (paired >= 0) {
            return paired
        }

        // An inner marker that never closes is text ("**pass *args here**", "*2**10 is 1024*").
        return wholeRunClose(text, open, delimiter)
    }

    /**
     * Reads each run of the mark whole and pairs the other emphasis written with the same mark, so
     * the "***" that ends "*this **too***" closes the bold first and the italic with what is left.
     */
    private fun pairedClose(text: String, open: Int, delimiter: String): Int {
        val mark = delimiter[0]
        val width = delimiter.length
        val innerWidth = 3 - width
        val contentStart = open + width

        var innerOpen = false

        for (run in markRuns(text, contentStart, mark)) {
            var left = run.length

            if (run.start > contentStart && canClose(text, run, mark)) {
                if (innerOpen && holds(left, innerWidth)) {
                    innerOpen = false
                    left -= innerWidth
                }

                if (!innerOpen && holds(left, width)) {
                    return run.end - left
                }
            }

            if (!innerOpen && holds(left, innerWidth) && canOpen(text, run, mark)) {
                innerOpen = true
            }
        }

        return -1
    }

    /** The first run that is exactly the delimiter and can close it, whatever sits between. */
    private fun wholeRunClose(text: String, open: Int, delimiter: String): Int {
        val mark = delimiter[0]
        val contentStart = open + delimiter.length

        for (run in markRuns(text, contentStart, mark)) {
            val isWhole = run.length == delimiter.length

            if (isWhole && run.start > contentStart && canClose(text, run, mark)) {
                return run.start
            }
        }

        return -1
    }

    /** Whether a run of [count] marks has a delimiter of [width] in it: "***" holds one of each. */
    private fun holds(count: Int, width: Int): Boolean =
        if (width == 1) {
            count % 2 == 1
        } else {
            count >= 2
        }

    private class MarkRun(val start: Int, val end: Int) {
        val length: Int
            get() = end - start
    }

    /** Each run of [mark] from [from] on. A mark that is escaped or inside code is not one. */
    private fun markRuns(text: String, from: Int, mark: Char): Sequence<MarkRun> = sequence {
        var index = from

        while (index < text.length) {
            val ch = text[index]

            when {
                ch == '\\' && index + 1 < text.length && text[index + 1] in ESCAPABLE -> index += 2

                ch == '`' -> index = pastCode(text, index)

                ch == mark -> {
                    val end = index + text.runLength(index, mark)

                    yield(MarkRun(index, end))
                    index = end
                }

                else -> index++
            }
        }
    }

    /** Just past the code span that opens at [index], or past its backticks if it never closes. */
    private fun pastCode(text: String, index: Int): Int {
        val ticks = text.runLength(index, '`')
        val close = closingTicks(text, index + ticks, ticks)

        return if (close >= 0) close + ticks else index + ticks
    }

    /** A closer hugs the text it closes, and an underscore must also end its word. */
    private fun canClose(text: String, run: MarkRun, mark: Char): Boolean {
        val before = text[run.start - 1]
        val after = text.getOrNull(run.end)
        val endsWord = mark != '_' || after?.isLetterOrDigit() != true

        return !before.isWhitespace() && endsWord
    }

    /** An opener hugs the text it opens, and an underscore must also start its word. */
    private fun canOpen(text: String, run: MarkRun, mark: Char): Boolean {
        val before = text[run.start - 1]
        val after = text.getOrNull(run.end)
        val startsWord = mark != '_' || !before.isLetterOrDigit()

        return after != null && !after.isWhitespace() && startsWord
    }

    private fun merge(spans: List<MdSpan>): List<MdSpan> {
        val merged = ArrayList<MdSpan>()

        for (span in spans) {
            val last = merged.lastOrNull()

            if (
                last != null &&
                    !last.code &&
                    !span.code &&
                    last.copy(text = "") == span.copy(text = "")
            ) {
                merged[merged.lastIndex] = last.copy(text = last.text + span.text)
            } else if (span.text.isNotEmpty()) {
                merged += span
            }
        }

        return merged
    }

    private const val ESCAPABLE = "\\`*_{}[]()#+-.!|~>"
}
