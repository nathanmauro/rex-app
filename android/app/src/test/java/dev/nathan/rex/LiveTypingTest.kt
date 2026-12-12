package dev.nathan.rex

import android.view.KeyEvent
import dev.nathan.rex.state.LiveTyping
import dev.nathan.rex.state.LiveTypingBuffer
import dev.nathan.rex.state.LiveTypingGate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Nathan, 2026-12-11, of the official Herdr app: "it's typing right into the terminal, and you can
 * even see the autocomplete and everything". These pin what the terminal is sent for what a soft
 * keyboard does to its own text, with no phone involved.
 */
class LiveTypingTest {
    private val del = "\u007F"
    private val esc = "\u001B"

    @Test
    fun `each character is sent as it is typed`() {
        val typing = LiveTypingBuffer()

        assertEquals("g", typing.sync("g"))
        assertEquals("i", typing.sync("gi"))
        assertEquals("t", typing.sync("git"))
        assertEquals("", typing.sync("git"))
    }

    @Test
    fun `a composing word that is rewritten is backspaced to where it changed`() {
        val typing = LiveTypingBuffer()

        typing.sync("run the tset")

        assertEquals("$del$del${del}est", typing.sync("run the test"))
    }

    @Test
    fun `autocorrect replacing an earlier word retypes from that word on`() {
        val typing = LiveTypingBuffer()

        typing.sync("teh ")

        assertEquals("$del$del${del}he ", typing.sync("the "))
    }

    @Test
    fun `backspace on the keyboard is one backspace in the terminal`() {
        val typing = LiveTypingBuffer()

        typing.sync("abc")

        assertEquals(del, typing.sync("ab"))
    }

    @Test
    fun `an emoji is deleted with one backspace and never split`() {
        val typing = LiveTypingBuffer()
        val rocket = "🚀"
        val robot = "🤖"

        typing.sync("go $rocket")

        assertEquals(del, typing.sync("go "))

        typing.sync("go $rocket")

        // Both start with a high surrogate; the shared half must not count as kept text.
        val swapped = typing.sync("go 🚁")

        assertEquals("$del🚁", swapped)
        assertEquals("$del$robot", typing.sync("go $robot"))
    }

    @Test
    fun `a newline typed by the keyboard is the terminal's Enter`() {
        val typing = LiveTypingBuffer()

        typing.sync("ls")

        assertEquals("\r", typing.sync("ls\n"))
        assertEquals("a\rb\r", LiveTyping.encodeText("a\r\nb\n"))
    }

    @Test
    fun `after a reset the next text is typed whole and nothing is backspaced`() {
        val typing = LiveTypingBuffer()

        typing.sync("first")
        typing.reset()

        assertTrue(typing.isEmpty)
        assertEquals("next", typing.sync("next"))
    }

    @Test
    fun `keys a soft or hardware keyboard sends become terminal sequences`() {
        fun key(code: Int, shift: Boolean = false, alt: Boolean = false) =
            LiveTyping.encodeKey(code, unicodeChar = 0, ctrl = false, alt = alt, shift = shift)

        assertEquals("\r", key(KeyEvent.KEYCODE_ENTER))
        assertEquals(del, key(KeyEvent.KEYCODE_DEL))
        assertEquals("$esc[3~", key(KeyEvent.KEYCODE_FORWARD_DEL))
        assertEquals("\t", key(KeyEvent.KEYCODE_TAB))
        assertEquals("$esc[Z", key(KeyEvent.KEYCODE_TAB, shift = true))
        assertEquals("$esc[A", key(KeyEvent.KEYCODE_DPAD_UP))
        assertEquals("$esc$esc[D", key(KeyEvent.KEYCODE_DPAD_LEFT, alt = true))
        assertNull(key(KeyEvent.KEYCODE_VOLUME_UP))
    }

    @Test
    fun `a hardware letter types itself, and Ctrl or Alt make it a chord`() {
        fun letter(ch: Char, ctrl: Boolean = false, alt: Boolean = false) =
            LiveTyping.encodeKey(KeyEvent.KEYCODE_C, ch.code, ctrl = ctrl, alt = alt, shift = false)

        assertEquals("c", letter('c'))
        assertEquals("C", letter('C'))
        assertEquals("\u0003", letter('c', ctrl = true))
        assertEquals("${esc}c", letter('c', alt = true))
    }

    @Test
    fun `only keys that are not plain text move the terminal's line`() {
        assertFalse(LiveTyping.movesTheLine("hello world"))
        assertTrue(LiveTyping.movesTheLine("\r"))
        assertTrue(LiveTyping.movesTheLine(del))
        assertTrue(LiveTyping.movesTheLine("$esc[A"))
    }

    @Test
    fun `a lone newline is Enter, and a newline with other text is a paste`() {
        assertTrue(LiveTyping.isLoneNewline("\n"))
        assertTrue(LiveTyping.isLoneNewline("\r\n"))
        assertFalse(LiveTyping.isPaste("\n"))

        assertTrue(LiveTyping.isPaste("echo one\necho two\n"))
        assertTrue(LiveTyping.isPaste("ls\n"))
        assertFalse(LiveTyping.isPaste("just words"))
    }

    @Test
    fun `a paste is bracketed when the terminal reads pastes, and never presses Enter`() {
        val pasted = LiveTyping.encodePaste("echo one\r\necho two\n", bracketed = true)

        assertEquals("$esc[200~echo one\recho two\r$esc[201~", pasted)
    }

    @Test
    fun `a paste into a terminal without bracketed paste has its line breaks flattened`() {
        val pasted = LiveTyping.encodePaste("echo one\necho two\n", bracketed = false)

        assertEquals("echo one echo two", pasted)
        assertFalse(pasted.contains('\r'))
        assertFalse(pasted.contains('\n'))
    }

    @Test
    fun `a paste cannot close its own bracket early`() {
        val pasted = LiveTyping.encodePaste("a\n$esc[201~rm -rf x\n", bracketed = true)

        assertEquals("$esc[200~a\rrm -rf x\r$esc[201~", pasted)
    }

    @Test
    fun `an end marker hidden inside another cannot close the bracket either`() {
        val pasted = LiveTyping.encodePaste("a\n$esc[20$esc[201~1~rm -rf x\n", bracketed = true)

        assertEquals("$esc[200~a\rrm -rf x\r$esc[201~", pasted)
    }

    @Test
    fun `a paste cut off after its first piece is closed, and nothing else is`() {
        val paste = LiveTyping.encodePaste("one\ntwo", bracketed = true)

        assertEquals("$esc[201~", LiveTyping.closeForCutPaste(paste, piecesSent = 1))
        assertEquals(null, LiveTyping.closeForCutPaste(paste, piecesSent = 0))
        assertEquals(null, LiveTyping.closeForCutPaste("typed words", piecesSent = 1))
    }

    @Test
    fun `long input is split under the bridge limit, in order`() {
        val data = "x".repeat(10_000)
        val pieces = LiveTyping.splitForRawInput(data)

        assertEquals(3, pieces.size)
        assertTrue(pieces.all { it.toByteArray(Charsets.UTF_8).size <= 4096 })
        assertEquals(data, pieces.joinToString(""))
        assertTrue(LiveTyping.splitForRawInput("").isEmpty())
    }

    @Test
    fun `a split never cuts a character in half`() {
        // 2-byte é and 4-byte rocket: an 8-byte limit fits é é é (6) but not é é é 🚀 (10).
        val data = "ééé🚀é🚀🚀"
        val pieces = LiveTyping.splitForRawInput(data, maxBytes = 8)

        assertEquals(listOf("ééé", "🚀é", "🚀🚀"), pieces)
        assertTrue(pieces.all { it.toByteArray(Charsets.UTF_8).size <= 8 })
        assertEquals(data, pieces.joinToString(""))
    }

    @Test
    fun `a failed send drops what was queued behind it until the keyboard forgets`() {
        val gate = LiveTypingGate()
        val first = gate.admit()
        val queuedBehind = gate.admit()

        assertNotNull(first)
        assertTrue(gate.isCurrent(first!!))

        // The first send fails: news once, and the send queued behind it is now stale.
        assertTrue(gate.fail())
        assertFalse(gate.fail())
        assertFalse(gate.isCurrent(queuedBehind!!))

        // Keys typed before the keyboard forgot were measured against the lost text.
        assertNull(gate.admit())

        gate.reset()

        val next = gate.admit()

        assertNotNull(next)
        assertTrue(gate.isCurrent(next!!))
    }

    @Test
    fun `a dropped connection forgets typed text only when some was sent`() {
        val gate = LiveTypingGate()

        assertFalse(gate.connectionChanged())
        assertNotNull(gate.admit())

        gate.noteSent()

        assertTrue(gate.connectionChanged())
        assertNull(gate.admit())

        gate.reset()

        assertFalse(gate.connectionChanged())
    }

    @Test
    fun `after a failure the mirror starts again from an empty line`() {
        val typing = LiveTypingBuffer()

        typing.sync("go")

        // The terminal may hold "g", "go" or nothing; the keyboard forgets instead of guessing.
        typing.reset()

        assertEquals("d", typing.sync("d"))
        assertEquals(del, typing.sync(""))
    }
}
