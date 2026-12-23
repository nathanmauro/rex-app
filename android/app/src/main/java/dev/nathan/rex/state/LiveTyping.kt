package dev.nathan.rex.state

import android.view.KeyEvent
import dev.nathan.rex.transport.NamedKey

/**
 * Typing straight into the terminal: what the soft keyboard does to its own text, turned into the
 * bytes that make the terminal's line say the same thing.
 *
 * Nathan, 2026-12-11, of the official Herdr app: "it's typing right into the terminal, and you can
 * even see the autocomplete and everything". A keyboard with suggestions on does not only append:
 * it rewrites the word being composed, and autocorrect replaces one already typed. The terminal
 * only understands "delete the last character" and "type this", so every change is replayed as
 * backspaces to the point where the texts part, then the new tail.
 */
class LiveTypingBuffer {
    // Deletes count code points, not grapheme clusters: a combining accent or a ZWJ emoji takes one
    // backspace per code point here, while some line editors (zsh with COMBINING_CHARS) delete the
    // whole cluster at once and over-delete. Terminals disagree, so no general fix exists.

    /** What the terminal has been sent of the keyboard's current text. */
    private var sent = ""

    val isEmpty: Boolean
        get() = sent.isEmpty()

    /** The bytes that turn what was sent into [text]. Empty when nothing changed. */
    fun sync(text: String): String {
        val keep = sharedPrefixLength(sent, text)
        val dropped = sent.substring(keep)
        val added = text.substring(keep)

        sent = text

        val backspaces = BACKSPACE.repeat(dropped.codePointCount(0, dropped.length))

        return backspaces + LiveTyping.encodeText(added)
    }

    /** The terminal's line moved on without the keyboard: Enter, an arrow, a chord. */
    fun reset() {
        sent = ""
    }

    private fun sharedPrefixLength(a: String, b: String): Int {
        var index = 0
        val limit = minOf(a.length, b.length)

        while (index < limit && a[index] == b[index]) {
            index++
        }

        // Never split a surrogate pair: the terminal deletes whole characters.
        if (index > 0 && index < a.length && a[index - 1].isHighSurrogate()) {
            index--
        }

        return index
    }

    private companion object {
        const val BACKSPACE = "\u007F"
    }
}

object LiveTyping {
    /** The keyboard's text never grows past this before it is forgotten between words. */
    const val MAX_HELD_CHARS = 400

    /** The bridge refuses raw terminal input larger than this, counted in UTF-8 bytes. */
    const val MAX_RAW_INPUT_BYTES = 4096

    /** A terminal's Enter is a carriage return, whatever line ending the keyboard typed. */
    fun encodeText(text: String): String = text.replace("\r\n", "\r").replace('\n', '\r')

    /** The keyboard typed Enter and nothing else. */
    fun isLoneNewline(text: CharSequence): Boolean = text == "\n" || text == "\r" || text == "\r\n"

    /**
     * An insertion carrying a line break along with other text is a paste, not typing: replayed as
     * typed, every line break would press Enter and run that line.
     */
    fun isPaste(text: CharSequence): Boolean =
        !isLoneNewline(text) && text.any { it == '\n' || it == '\r' }

    /**
     * The bytes for pasted text, which never press Enter. With bracketed paste on (mode 2004) the
     * terminal is told it is a paste and keeps the line breaks; with it off they become spaces.
     */
    fun encodePaste(text: String, bracketed: Boolean): String {
        val lines = text.replace("\r\n", "\n").replace('\r', '\n')

        if (!bracketed) {
            return lines.trimEnd('\n').replace('\n', ' ')
        }

        // A paste that carries its own end marker would let the rest run as typed input. Taking
        // one out can join the text around it into another, so repeat until none is left.
        var body = lines

        while (body.contains(PASTE_END)) {
            body = body.replace(PASTE_END, "")
        }

        return PASTE_START + body.replace('\n', '\r') + PASTE_END
    }

    /**
     * What to send after a bracketed paste was cut off with [piecesSent] of its pieces delivered:
     * the end marker, or the terminal reads every later key as pasted text. Null when the paste
     * never opened.
     */
    fun closeForCutPaste(data: String, piecesSent: Int): String? =
        if (piecesSent > 0 && data.startsWith(PASTE_START)) PASTE_END else null

    /**
     * [data] cut into pieces the bridge accepts, in order. Cuts fall between code points, so no
     * piece carries half a character.
     */
    fun splitForRawInput(data: String, maxBytes: Int = MAX_RAW_INPUT_BYTES): List<String> {
        require(maxBytes >= 4) { "A piece must hold at least one character" }

        if (data.isEmpty()) {
            return emptyList()
        }

        val pieces = ArrayList<String>()
        var start = 0
        var index = 0
        var bytes = 0

        while (index < data.length) {
            val codePoint = Character.codePointAt(data, index)
            val width = utf8Width(codePoint)

            if (bytes + width > maxBytes) {
                pieces += data.substring(start, index)
                start = index
                bytes = 0
            }

            bytes += width
            index += Character.charCount(codePoint)
        }

        pieces += data.substring(start)

        return pieces
    }

    // A lone surrogate is sent as U+FFFD, which takes three bytes like the rest of its range.
    private fun utf8Width(codePoint: Int): Int =
        when {
            codePoint < 0x80 -> 1
            codePoint < 0x800 -> 2
            codePoint < 0x10000 -> 3
            else -> 4
        }

    /**
     * The bytes for a key event from a hardware keyboard, or from a soft keyboard that sends keys
     * instead of text (Enter and Backspace on an empty field). Null for keys a terminal has no use
     * for, which stay with the system.
     *
     * [unicodeChar] is the character the key types with Ctrl and Alt ignored, 0 when it types none.
     */
    fun encodeKey(
        keyCode: Int,
        unicodeChar: Int,
        ctrl: Boolean,
        alt: Boolean,
        shift: Boolean,
    ): String? {
        val named =
            when (keyCode) {
                KeyEvent.KEYCODE_ENTER,
                KeyEvent.KEYCODE_NUMPAD_ENTER -> NamedKey.ENTER.vtSequence

                KeyEvent.KEYCODE_DEL -> NamedKey.BACKSPACE.vtSequence
                KeyEvent.KEYCODE_FORWARD_DEL -> "$ESC[3~"
                KeyEvent.KEYCODE_ESCAPE -> NamedKey.ESCAPE.vtSequence

                KeyEvent.KEYCODE_TAB ->
                    if (shift) NamedKey.SHIFT_TAB.vtSequence else NamedKey.TAB.vtSequence

                KeyEvent.KEYCODE_DPAD_UP -> NamedKey.UP.vtSequence
                KeyEvent.KEYCODE_DPAD_DOWN -> NamedKey.DOWN.vtSequence
                KeyEvent.KEYCODE_DPAD_LEFT -> NamedKey.LEFT.vtSequence
                KeyEvent.KEYCODE_DPAD_RIGHT -> NamedKey.RIGHT.vtSequence
                KeyEvent.KEYCODE_MOVE_HOME -> NamedKey.HOME.vtSequence
                KeyEvent.KEYCODE_MOVE_END -> NamedKey.END.vtSequence
                KeyEvent.KEYCODE_PAGE_UP -> NamedKey.PAGEUP.vtSequence
                KeyEvent.KEYCODE_PAGE_DOWN -> NamedKey.PAGEDOWN.vtSequence
                else -> null
            }

        if (named != null) {
            return if (alt) ESC + named else named
        }

        if (unicodeChar <= 0) {
            return null
        }

        val typed = String(Character.toChars(unicodeChar))

        if (!ctrl && !alt) {
            return typed
        }

        if (typed.length != 1) {
            return null
        }

        return when (val stroke = encodeTypedChar(typed[0], ctrl, alt)) {
            is KeyStroke.Raw -> stroke.data
            is KeyStroke.Named -> stroke.key.vtSequence
            null -> null
        }
    }

    /** True when [bytes] is anything but plain typed text: the line is no longer the keyboard's. */
    fun movesTheLine(bytes: String): Boolean = bytes.any { it < ' ' || it == '\u007F' }

    private const val ESC = "\u001B"
    private const val PASTE_START = "$ESC[200~"
    private const val PASTE_END = "$ESC[201~"
}

/**
 * Keeps the terminal's line and the keyboard's record of it from drifting apart when typed bytes
 * may not have arrived (a failed send, a dropped connection).
 *
 * Every queued send is stamped with the current epoch. A failure moves the epoch on, so sends
 * queued behind it are dropped rather than applied to a line that no longer matches, and refuses
 * new ones until the keyboard has forgotten its text. Nothing is ever replayed.
 */
class LiveTypingGate {
    private var epoch = 0
    private var awaitingReset = false
    private var sentSinceReset = false

    /** The stamp for a send about to be queued; null drops it: the keyboard has not caught up. */
    fun admit(): Int? = if (awaitingReset) null else epoch

    /** False for a send queued before a failure: it was measured against a line now unknown. */
    fun isCurrent(stamp: Int): Boolean = stamp == epoch

    fun noteSent() {
        sentSinceReset = true
    }

    /** A send failed. True when this is news, the first failure since the keyboard last reset. */
    fun fail(): Boolean {
        if (awaitingReset) {
            return false
        }

        epoch++
        awaitingReset = true
        sentSinceReset = false

        return true
    }

    /** The connection changed. True when typed text was at risk and the keyboard must forget. */
    fun connectionChanged(): Boolean = sentSinceReset && fail()

    /** The keyboard forgot its text, so what it sends next is measured from an empty line. */
    fun reset() {
        awaitingReset = false
        sentSinceReset = false
    }
}

/**
 * Tells the Terminal tab's keyboard for [blockId] to forget what it typed, then type [thenType] (an
 * uploaded file's path) from the empty line that leaves.
 */
data class LiveTypingEvent(val blockId: String, val thenType: String? = null)
