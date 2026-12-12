package dev.nathan.rex.ui.detail

import android.content.Context
import android.os.IBinder
import android.text.Editable
import android.text.InputType
import android.text.Selection
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import dev.nathan.rex.state.LiveTyping
import dev.nathan.rex.state.LiveTypingBuffer

/**
 * The terminal's keyboard: a view with nothing to draw that owns the soft keyboard while the
 * Terminal tab is typed into, and hands every keystroke on as terminal bytes.
 *
 * Compose's own text fields keep the text; a terminal has to send it as it is typed, so this talks
 * to the keyboard directly.
 */
class TerminalKeyboardView(context: Context) : View(context) {
    /** Bytes for the terminal, in the order they were typed. */
    var onBytes: (String) -> Unit = {}

    /** Text pasted by the keyboard, with its line breaks; never typed as Enter. */
    var onPaste: (String) -> Unit = {}

    /** Called with true when the keyboard starts feeding this view, false when it stops. */
    var onActiveChanged: (Boolean) -> Unit = {}

    /**
     * With suggestions the keyboard offers words, glide typing and voice; without, it sends plain
     * keys, which is what shell commands want.
     */
    var suggestions: Boolean = true
        set(value) {
            if (field != value) {
                field = value
                restartInput()
            }
        }

    private val typing = LiveTypingBuffer()

    /** The only connection allowed to send: a replaced one may still flush its old text. */
    private var connection: Connection? = null

    /** Set once the view is left behind (its session closed); it sends nothing after. */
    private var retired = false

    private val inputMethods: InputMethodManager
        get() = context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager

    init {
        isFocusable = true
        isFocusableInTouchMode = true
    }

    override fun onCheckIsTextEditor(): Boolean = !retired

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? {
        if (retired) {
            return null
        }

        val variation =
            if (suggestions) {
                InputType.TYPE_TEXT_FLAG_AUTO_CORRECT
            } else {
                InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or
                    InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            }

        outAttrs.inputType =
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or variation

        outAttrs.imeOptions =
            EditorInfo.IME_ACTION_NONE or
                EditorInfo.IME_FLAG_NO_EXTRACT_UI or
                EditorInfo.IME_FLAG_NO_FULLSCREEN

        outAttrs.initialSelStart = 0
        outAttrs.initialSelEnd = 0

        typing.reset()

        // Replace before returning: closing the old one flushes, and it must find itself stale.
        return Connection().also { connection = it }
    }

    override fun onFocusChanged(
        gainFocus: Boolean,
        direction: Int,
        previouslyFocusedRect: android.graphics.Rect?,
    ) {
        super.onFocusChanged(gainFocus, direction, previouslyFocusedRect)
        onActiveChanged(gainFocus)
    }

    fun showKeyboard() {
        if (retired) {
            return
        }

        requestFocus()
        inputMethods.showSoftInput(this, 0)
    }

    /** [token] stands in for this view's own once it has left the window. */
    fun hideKeyboard(token: IBinder? = windowToken) {
        inputMethods.hideSoftInputFromWindow(token, 0)
        clearFocus()
    }

    /** The view's session is gone: drop the connection and send nothing more. */
    fun retire() {
        retired = true
        connection = null
        typing.reset()
        onBytes = {}
        onPaste = {}
        onActiveChanged = {}
    }

    /**
     * Something other than the keyboard changed the terminal's line (a key bar key, a paste, a
     * dictated phrase, a send that failed), so what the keyboard thinks it typed no longer matches.
     */
    fun forgetTypedText() {
        if (typing.isEmpty && connection?.holdsText != true) {
            return
        }

        restartInput()
    }

    private fun restartInput() {
        typing.reset()
        connection?.clear()

        if (!retired) {
            inputMethods.restartInput(this)
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean =
        sendKey(event) || super.onKeyDown(keyCode, event)

    private fun sendKey(event: KeyEvent): Boolean {
        if (retired) {
            return false
        }

        val current = connection

        // Backspace sent as a key while the keyboard still holds text: it comes off that text,
        // which sends the terminal its backspace and keeps the two in step.
        if (event.keyCode == KeyEvent.KEYCODE_DEL && current?.deleteLastHeld() == true) {
            return true
        }

        val withoutChords =
            event.metaState and (KeyEvent.META_CTRL_MASK or KeyEvent.META_ALT_MASK).inv()

        val bytes =
            LiveTyping.encodeKey(
                keyCode = event.keyCode,
                unicodeChar = event.getUnicodeChar(withoutChords),
                ctrl = event.isCtrlPressed,
                alt = event.isAltPressed,
                shift = event.isShiftPressed,
            ) ?: return false

        if (!LiveTyping.movesTheLine(bytes)) {
            // A printable key joins the keyboard's text, so a later correction counts it.
            if (current != null) {
                current.typeKey(bytes)
            } else {
                onBytes(bytes)
            }

            return true
        }

        // Text an open batch still holds goes out before the key that moves the line on.
        current?.flushNow()
        forgetTypedText()
        onBytes(bytes)

        return true
    }

    private fun reportSelection(text: Editable) {
        val end = Selection.getSelectionEnd(text)
        val composingStart = BaseInputConnection.getComposingSpanStart(text)
        val composingEnd = BaseInputConnection.getComposingSpanEnd(text)

        inputMethods.updateSelection(this, end, end, composingStart, composingEnd)
    }

    private inner class Connection : BaseInputConnection(this, true) {
        private var batchDepth = 0

        private val isCurrent: Boolean
            get() = connection === this && !retired

        val holdsText: Boolean
            get() = editable?.isNotEmpty() == true

        fun clear() {
            editable?.clear()
        }

        /**
         * Takes the last character off the held text directly. The framework's own delete works
         * outside the composing region and would take the character before the word instead.
         */
        fun deleteLastHeld(): Boolean {
            val text = editable

            if (!isCurrent || text == null || text.isEmpty()) {
                return false
            }

            val end = text.length
            val start = end - Character.charCount(Character.codePointBefore(text, end))

            text.delete(start, end)
            Selection.setSelection(text, text.length)
            flushNow()
            reportSelection(text)

            return true
        }

        /** A printable key from a hardware keyboard, typed at the end of the held text. */
        fun typeKey(typed: String) {
            val text = editable

            if (!isCurrent || text == null) {
                return
            }

            super.finishComposingText()
            text.append(typed)
            Selection.setSelection(text, text.length)
            flushNow()
            reportSelection(text)
        }

        fun flushNow() {
            flush(force = true)
        }

        override fun beginBatchEdit(): Boolean {
            batchDepth++
            return true
        }

        override fun endBatchEdit(): Boolean {
            batchDepth = (batchDepth - 1).coerceAtLeast(0)
            flush()
            return batchDepth > 0
        }

        override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
            if (!isCurrent) {
                return false
            }

            val committed = text ?: ""

            if (LiveTyping.isLoneNewline(committed)) {
                pressEnter()
                return true
            }

            if (LiveTyping.isPaste(committed)) {
                paste(committed.toString())
                return true
            }

            return super.commitText(text, newCursorPosition).also { flush() }
        }

        override fun setComposingText(text: CharSequence?, newCursorPosition: Int): Boolean =
            super.setComposingText(text, newCursorPosition).also { flush() }

        override fun finishComposingText(): Boolean = super.finishComposingText().also { flush() }

        override fun setComposingRegion(start: Int, end: Int): Boolean =
            super.setComposingRegion(start, end).also { flush() }

        override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
            // A keyboard may ask to delete more than it typed here: the rest is the terminal's.
            val held = editable?.length ?: 0
            val beyond = (beforeLength - held).coerceAtLeast(0)
            val deleted = super.deleteSurroundingText(beforeLength, afterLength)

            sendBeyondHeld(beyond)

            return deleted
        }

        override fun deleteSurroundingTextInCodePoints(
            beforeLength: Int,
            afterLength: Int,
        ): Boolean {
            val held = editable?.let { Character.codePointCount(it, 0, it.length) } ?: 0
            val beyond = (beforeLength - held).coerceAtLeast(0)
            val deleted = super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)

            sendBeyondHeld(beyond)

            return deleted
        }

        override fun performEditorAction(actionCode: Int): Boolean {
            if (isCurrent) {
                pressEnter()
            }

            return true
        }

        override fun sendKeyEvent(event: KeyEvent): Boolean {
            if (isCurrent && event.action == KeyEvent.ACTION_DOWN) {
                sendKey(event)
            }

            return true
        }

        private fun sendBeyondHeld(beyond: Int) {
            if (!isCurrent) {
                return
            }

            flushNow()

            if (beyond > 0) {
                onBytes(BACKSPACE.repeat(beyond))
            }
        }

        /**
         * Enter keeps the word being composed: it is what the line shows. Whatever an open batch
         * changed goes out first, so Enter never arrives without it.
         */
        private fun pressEnter() {
            super.finishComposingText()
            flushNow()
            restartInput()
            onBytes(ENTER)
        }

        private fun paste(text: String) {
            super.finishComposingText()
            flushNow()
            restartInput()
            onPaste(text)
        }

        /** Sends whatever changed, then lets go of text that is finished with. */
        private fun flush(force: Boolean = false) {
            if (!isCurrent || (batchDepth > 0 && !force)) {
                return
            }

            val text = editable?.toString().orEmpty()
            val lineBreak = text.indexOfFirst { it == '\n' || it == '\r' }

            if (lineBreak >= 0) {
                // A line break that reached the text some other way (dictation, an odd keyboard)
                // follows the same rule as a committed one: alone it is Enter, else a paste.
                send(typing.sync(text.substring(0, lineBreak)))

                val rest = text.substring(lineBreak)

                restartInput()

                if (LiveTyping.isLoneNewline(rest)) {
                    onBytes(ENTER)
                } else {
                    onPaste(rest)
                }

                return
            }

            send(typing.sync(text))

            val composing = editable?.let { getComposingSpanStart(it) >= 0 } == true

            if (text.length > LiveTyping.MAX_HELD_CHARS && !composing) {
                restartInput()
            }
        }

        private fun send(bytes: String) {
            if (bytes.isNotEmpty()) {
                onBytes(bytes)
            }
        }
    }

    private companion object {
        const val BACKSPACE = "\u007F"
        const val ENTER = "\r"
    }
}

/** Lets the Terminal tab raise, drop and resync its keyboard without holding the view. */
class TerminalKeyboardController {
    internal var view: TerminalKeyboardView? = null

    fun show() {
        view?.showKeyboard()
    }

    fun hide() {
        view?.hideKeyboard()
    }

    fun forgetTypedText() {
        view?.forgetTypedText()
    }
}

/**
 * Hosts the [TerminalKeyboardView] for one session. It draws nothing; give it a place in the layout
 * to live. A new [blockId] gets a new view, so one session's typing never lands in another's.
 */
@Composable
fun TerminalKeyboardHost(
    blockId: String,
    controller: TerminalKeyboardController,
    suggestions: Boolean,
    onBytes: (blockId: String, bytes: String) -> Unit,
    onPaste: (blockId: String, text: String) -> Unit,
    onActiveChanged: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val window = LocalView.current
    val sendBytes by rememberUpdatedState(onBytes)
    val sendPaste by rememberUpdatedState(onPaste)
    val reportActive by rememberUpdatedState(onActiveChanged)

    val view =
        remember(context, blockId) {
            TerminalKeyboardView(context).apply {
                // The block is fixed here, not read later: a late callback still names its own.
                this.onBytes = { bytes -> sendBytes(blockId, bytes) }
                this.onPaste = { text -> sendPaste(blockId, text) }
                this.onActiveChanged = { active -> reportActive(active) }
            }
        }

    DisposableEffect(view, controller) {
        controller.view = view

        onDispose {
            // Leaving the tab detaches the view first, and a detached view cannot ask.
            view.hideKeyboard(window.windowToken)
            view.retire()

            if (controller.view === view) {
                controller.view = null
            }
        }
    }

    AndroidView(
        factory = { view },
        update = { it.suggestions = suggestions },
        modifier = modifier.size(1.dp),
    )
}
