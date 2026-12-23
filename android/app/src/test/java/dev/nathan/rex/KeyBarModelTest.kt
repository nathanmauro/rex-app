package dev.nathan.rex

import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.state.BarKey
import dev.nathan.rex.state.KEY_BAR_PAGES
import dev.nathan.rex.state.KeyStroke
import dev.nathan.rex.state.ModifierHold
import dev.nathan.rex.state.dpadDirection
import dev.nathan.rex.state.encodeBarKey
import dev.nathan.rex.state.encodeTypedChar
import dev.nathan.rex.transport.NamedKey
import dev.nathan.rex.ui.detail.heldModifiersLabel
import dev.nathan.rex.ui.detail.keyBarShown
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2026-12-11, Nathan with a screenshot of the official Herdr phone app's key bar (esc ctrl alt tab
 * ⇧tab, a d-pad, three pages): "we need keyboard navigation now". Rex had one row of keys on the
 * Terminal tab only, with no Alt and no Shift+Tab. The bytes here were checked live against `hc
 * keys` on hc 0.1.23.
 */
class KeyBarModelTest {
    private val esc = "\u001B"

    @Test
    fun firstPageMatchesTheOfficialBar() {
        val expected =
            listOf(
                BarKey.ESC,
                BarKey.CTRL,
                BarKey.ALT,
                BarKey.TAB,
                BarKey.SHIFT_TAB,
                BarKey.DPAD,
            )

        assertEquals(expected, KEY_BAR_PAGES.first())
    }

    @Test
    fun everyPageHoldsSixKeysSoWidthsNeverShift() {
        assertTrue(KEY_BAR_PAGES.all { it.size == 6 })
    }

    @Test
    fun plainKeysStayOnTheVerifiedNamedPath() {
        assertEquals(KeyStroke.Named(NamedKey.ESCAPE), encodeBarKey(BarKey.ESC, false, false))
        assertEquals(
            KeyStroke.Named(NamedKey.SHIFT_TAB),
            encodeBarKey(BarKey.SHIFT_TAB, false, false),
        )
        assertEquals(KeyStroke.Named(NamedKey.UP), encodeBarKey(BarKey.UP, false, false))
        assertEquals(
            KeyStroke.Named(NamedKey.PAGEDOWN),
            encodeBarKey(BarKey.PAGE_DOWN, false, false),
        )
        assertEquals(KeyStroke.Named(NamedKey.CTRL_C), encodeBarKey(BarKey.CTRL_C, false, false))
    }

    @Test
    fun controlsSendNothingThemselves() {
        assertNull(encodeBarKey(BarKey.CTRL, false, false))
        assertNull(encodeBarKey(BarKey.ALT, true, false))
        assertNull(encodeBarKey(BarKey.DPAD, false, true))
    }

    @Test
    fun modifiersOnArrowsUseTheXtermParameter() {
        assertEquals(KeyStroke.Raw("$esc[1;5A"), encodeBarKey(BarKey.UP, ctrl = true, alt = false))
        assertEquals(
            KeyStroke.Raw("$esc[1;3D"),
            encodeBarKey(BarKey.LEFT, ctrl = false, alt = true),
        )
        assertEquals(
            KeyStroke.Raw("$esc[1;7C"),
            encodeBarKey(BarKey.RIGHT, ctrl = true, alt = true),
        )
        assertEquals(
            KeyStroke.Raw("$esc[1;5H"),
            encodeBarKey(BarKey.HOME, ctrl = true, alt = false),
        )
        assertEquals(
            KeyStroke.Raw("$esc[5;3~"),
            encodeBarKey(BarKey.PAGE_UP, ctrl = false, alt = true),
        )
        assertEquals(KeyStroke.Raw("$esc[3~"), encodeBarKey(BarKey.DELETE, false, false))
        assertEquals(
            KeyStroke.Raw("$esc[3;5~"),
            encodeBarKey(BarKey.DELETE, ctrl = true, alt = false),
        )
    }

    @Test
    fun altIsTheEscapePrefix() {
        // Alt+Enter is how a newline is typed into Claude Code.
        assertEquals(KeyStroke.Raw("$esc\r"), encodeBarKey(BarKey.ENTER, ctrl = false, alt = true))
        assertEquals(
            KeyStroke.Raw("$esc\u007F"),
            encodeBarKey(BarKey.BACKSPACE, ctrl = false, alt = true),
        )
        assertEquals(
            KeyStroke.Raw("$esc\u0003"),
            encodeBarKey(BarKey.CTRL_C, ctrl = false, alt = true),
        )
        assertEquals(KeyStroke.Raw("${esc}b"), encodeTypedChar('b', ctrl = false, alt = true))
    }

    @Test
    fun ctrlOnATypedLetterIsItsControlByte() {
        assertEquals(
            KeyStroke.Named(NamedKey.CTRL_R),
            encodeTypedChar('r', ctrl = true, alt = false),
        )
        assertEquals(KeyStroke.Raw("\u000F"), encodeTypedChar('o', ctrl = true, alt = false))
        assertEquals(KeyStroke.Raw("\u000F"), encodeTypedChar('O', ctrl = true, alt = false))
        assertEquals(KeyStroke.Raw("\u001F"), encodeTypedChar('/', ctrl = true, alt = false))
        assertEquals(KeyStroke.Raw("$esc\u0018"), encodeTypedChar('x', ctrl = true, alt = true))
        assertEquals(KeyStroke.Raw("\u000F"), encodeBarKey(BarKey.CTRL_O, false, false))
    }

    @Test
    fun typedTextWithoutAModifierBelongsToTheDraft() {
        assertNull(encodeTypedChar('a', ctrl = false, alt = false))
        // Ctrl has no control byte for a digit; it stays text and Ctrl stays armed.
        assertNull(encodeTypedChar('5', ctrl = true, alt = false))
    }

    @Test
    fun tapArmsOnceLongPressLocksAndOnlyOnceIsSpent() {
        assertEquals(ModifierHold.ONCE, ModifierHold.OFF.afterTap())
        assertEquals(ModifierHold.OFF, ModifierHold.ONCE.afterTap())
        assertEquals(ModifierHold.OFF, ModifierHold.LOCKED.afterTap())

        assertEquals(ModifierHold.LOCKED, ModifierHold.OFF.afterLongPress())
        assertEquals(ModifierHold.LOCKED, ModifierHold.ONCE.afterLongPress())
        assertEquals(ModifierHold.OFF, ModifierHold.LOCKED.afterLongPress())

        assertEquals(ModifierHold.OFF, ModifierHold.ONCE.afterKey())
        assertEquals(ModifierHold.LOCKED, ModifierHold.LOCKED.afterKey())
        assertEquals(ModifierHold.OFF, ModifierHold.OFF.afterKey())
    }

    @Test
    fun dpadPicksTheLargerAxisOutsideTheDeadZone() {
        assertNull(dpadDirection(dx = 6f, dy = -9f, deadZone = 10f))
        assertEquals(BarKey.UP, dpadDirection(dx = 6f, dy = -30f, deadZone = 10f))
        assertEquals(BarKey.DOWN, dpadDirection(dx = -12f, dy = 30f, deadZone = 10f))
        assertEquals(BarKey.LEFT, dpadDirection(dx = -40f, dy = 30f, deadZone = 10f))
        assertEquals(BarKey.RIGHT, dpadDirection(dx = 40f, dy = -39f, deadZone = 10f))
    }

    @Test
    fun barShowsOnStreamAndTerminalButNotInspect() {
        assertTrue(keyBarShown(DetailTab.STREAM, expanded = true))
        assertTrue(keyBarShown(DetailTab.TERMINAL, expanded = true))
        assertFalse(keyBarShown(DetailTab.INSPECT, expanded = true))
        assertFalse(keyBarShown(DetailTab.STREAM, expanded = false))
    }

    @Test
    fun composerNamesTheModifiersWaitingForAKey() {
        assertNull(heldModifiersLabel(ModifierHold.OFF, ModifierHold.OFF))
        assertEquals("Ctrl", heldModifiersLabel(ModifierHold.ONCE, ModifierHold.OFF))
        assertEquals("Alt", heldModifiersLabel(ModifierHold.OFF, ModifierHold.LOCKED))
        assertEquals("Ctrl+Alt", heldModifiersLabel(ModifierHold.LOCKED, ModifierHold.ONCE))
    }
}
