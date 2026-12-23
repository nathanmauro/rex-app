package dev.nathan.rex.state

import dev.nathan.rex.transport.NamedKey
import kotlin.math.abs

/** How a modifier on the key bar is held: off, for the next key only, or until tapped again. */
enum class ModifierHold {
    OFF,
    ONCE,
    LOCKED;

    val active: Boolean
        get() = this != OFF

    /** A tap arms the modifier for one key; a tap while armed or locked releases it. */
    fun afterTap(): ModifierHold = if (this == OFF) ONCE else OFF

    /** A long press locks the modifier; a long press while locked releases it. */
    fun afterLongPress(): ModifierHold = if (this == LOCKED) OFF else LOCKED

    /** A one-shot modifier is spent by the key it modified; a locked one stays. */
    fun afterKey(): ModifierHold = if (this == ONCE) OFF else this
}

/** What one press resolves to: an allowlisted named key, or raw VT bytes for everything else. */
sealed interface KeyStroke {
    data class Named(val key: NamedKey) : KeyStroke

    data class Raw(val data: String) : KeyStroke
}

/** Every key the bar can show. Ctrl, Alt and the d-pad are controls, not strokes of their own. */
enum class BarKey(val label: String, val spoken: String) {
    ESC("esc", "Escape"),
    CTRL("ctrl", "Control"),
    ALT("alt", "Alt"),
    TAB("tab", "Tab"),
    SHIFT_TAB("⇧tab", "Shift Tab"),
    DPAD("arrows", "Arrow pad"),
    ENTER("↵", "Enter"),
    BACKSPACE("⌫", "Backspace"),
    DELETE("del", "Delete"),
    UP("↑", "Up"),
    DOWN("↓", "Down"),
    LEFT("←", "Left"),
    RIGHT("→", "Right"),
    HOME("home", "Home"),
    END("end", "End"),
    PAGE_UP("pgup", "Page up"),
    PAGE_DOWN("pgdn", "Page down"),
    CTRL_C("^C", "Control C"),
    CTRL_D("^D", "Control D"),
    CTRL_Z("^Z", "Control Z"),
    CTRL_L("^L", "Control L"),
    CTRL_R("^R", "Control R"),
    CTRL_O("^O", "Control O"),
}

/** Six keys to a page, the first page matching the official Herdr phone bar. */
val KEY_BAR_PAGES: List<List<BarKey>> =
    listOf(
        listOf(
            BarKey.ESC,
            BarKey.CTRL,
            BarKey.ALT,
            BarKey.TAB,
            BarKey.SHIFT_TAB,
            BarKey.DPAD,
        ),
        listOf(
            BarKey.CTRL_C,
            BarKey.CTRL_D,
            BarKey.CTRL_Z,
            BarKey.CTRL_L,
            BarKey.CTRL_R,
            BarKey.CTRL_O,
        ),
        listOf(
            BarKey.HOME,
            BarKey.END,
            BarKey.PAGE_UP,
            BarKey.PAGE_DOWN,
            BarKey.BACKSPACE,
            BarKey.DELETE,
        ),
    )

private const val ESC = "\u001B"

/** xterm's modifier parameter: 1 + alt (2) + ctrl (4). Shift is its own key on the bar. */
private fun modifierParam(ctrl: Boolean, alt: Boolean): Int {
    val altBit = if (alt) 2 else 0
    val ctrlBit = if (ctrl) 4 else 0

    return 1 + altBit + ctrlBit
}

/** A cursor key (`CSI 1;m X`) or an editing key (`CSI n;m ~`) carrying a modifier. */
private fun modifiedCsi(
    plain: NamedKey?,
    plainRaw: String,
    body: String,
    final: Char,
    ctrl: Boolean,
    alt: Boolean,
): KeyStroke {
    if (!ctrl && !alt) {
        return if (plain != null) KeyStroke.Named(plain) else KeyStroke.Raw(plainRaw)
    }

    return KeyStroke.Raw("$ESC[$body;${modifierParam(ctrl, alt)}$final")
}

private fun ctrlLetter(letter: Char, named: NamedKey?, alt: Boolean): KeyStroke {
    val byte = (letter.code and 0x1F).toChar()

    return when {
        alt -> KeyStroke.Raw("$ESC$byte")
        named != null -> KeyStroke.Named(named)
        else -> KeyStroke.Raw(byte.toString())
    }
}

/** Alt is the escape prefix the shell and the agents read as Meta. */
private fun altPrefixed(named: NamedKey, alt: Boolean): KeyStroke =
    if (alt) KeyStroke.Raw(ESC + named.vtSequence) else KeyStroke.Named(named)

/**
 * The stroke a bar key sends with the held modifiers, or null for the controls that send nothing
 * themselves. Keys with no modifier stay on the named-key path, which the bridge verifies.
 */
fun encodeBarKey(key: BarKey, ctrl: Boolean, alt: Boolean): KeyStroke? =
    when (key) {
        BarKey.CTRL,
        BarKey.ALT,
        BarKey.DPAD -> null

        BarKey.ESC -> altPrefixed(NamedKey.ESCAPE, alt)
        BarKey.TAB -> altPrefixed(NamedKey.TAB, alt)
        BarKey.SHIFT_TAB -> altPrefixed(NamedKey.SHIFT_TAB, alt)
        BarKey.BACKSPACE -> altPrefixed(NamedKey.BACKSPACE, alt)

        // Alt+Enter is the newline chord in Claude Code.
        BarKey.ENTER -> altPrefixed(NamedKey.ENTER, alt)

        BarKey.UP -> modifiedCsi(NamedKey.UP, "", "1", 'A', ctrl, alt)
        BarKey.DOWN -> modifiedCsi(NamedKey.DOWN, "", "1", 'B', ctrl, alt)
        BarKey.RIGHT -> modifiedCsi(NamedKey.RIGHT, "", "1", 'C', ctrl, alt)
        BarKey.LEFT -> modifiedCsi(NamedKey.LEFT, "", "1", 'D', ctrl, alt)
        BarKey.HOME -> modifiedCsi(NamedKey.HOME, "", "1", 'H', ctrl, alt)
        BarKey.END -> modifiedCsi(NamedKey.END, "", "1", 'F', ctrl, alt)
        BarKey.PAGE_UP -> modifiedCsi(NamedKey.PAGEUP, "", "5", '~', ctrl, alt)
        BarKey.PAGE_DOWN -> modifiedCsi(NamedKey.PAGEDOWN, "", "6", '~', ctrl, alt)
        BarKey.DELETE -> modifiedCsi(null, "$ESC[3~", "3", '~', ctrl, alt)

        BarKey.CTRL_C -> ctrlLetter('c', NamedKey.CTRL_C, alt)
        BarKey.CTRL_D -> ctrlLetter('d', NamedKey.CTRL_D, alt)
        BarKey.CTRL_Z -> ctrlLetter('z', NamedKey.CTRL_Z, alt)
        BarKey.CTRL_L -> ctrlLetter('l', NamedKey.CTRL_L, alt)
        BarKey.CTRL_R -> ctrlLetter('r', NamedKey.CTRL_R, alt)
        BarKey.CTRL_O -> ctrlLetter('o', null, alt)
    }

/**
 * Characters Ctrl turns into a control byte: letters plus `@ [ \ ] ^ _`, and `/` and `-` as `_`.
 */
private fun controlByteFor(ch: Char): Char? {
    val folded =
        when (ch) {
            '/',
            '-' -> '_'
            ' ' -> '@'
            else -> ch.uppercaseChar()
        }

    return if (folded in '@'..'_') (folded.code and 0x1F).toChar() else null
}

/**
 * A character typed on the soft keyboard while Ctrl or Alt is held: Ctrl folds it to its control
 * byte, Alt prefixes escape. Null when no modifier applies and the character belongs to the draft.
 */
fun encodeTypedChar(ch: Char, ctrl: Boolean, alt: Boolean): KeyStroke? {
    if (!ctrl && !alt) {
        return null
    }

    if (!ctrl) {
        return KeyStroke.Raw("$ESC$ch")
    }

    val byte = controlByteFor(ch) ?: return null

    if (alt) {
        return KeyStroke.Raw("$ESC$byte")
    }

    val named = NamedKey.ctrlForChar(ch)

    return if (named != null) KeyStroke.Named(named) else KeyStroke.Raw(byte.toString())
}

/**
 * The arrow a drag on the d-pad points at, or null inside the dead zone. The larger axis wins, so a
 * slightly diagonal thumb still gives one clean direction. Screen y grows downward.
 */
fun dpadDirection(dx: Float, dy: Float, deadZone: Float): BarKey? {
    if (abs(dx) < deadZone && abs(dy) < deadZone) {
        return null
    }

    return if (abs(dx) >= abs(dy)) {
        if (dx > 0) BarKey.RIGHT else BarKey.LEFT
    } else {
        if (dy > 0) BarKey.DOWN else BarKey.UP
    }
}
