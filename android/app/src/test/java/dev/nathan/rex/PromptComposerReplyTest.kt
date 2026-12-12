package dev.nathan.rex

import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptKind
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PromptOptionStyle
import dev.nathan.rex.state.canDismiss
import dev.nathan.rex.state.composerReplyHint
import dev.nathan.rex.state.customReplyOption
import dev.nathan.rex.state.takesComposerReply
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2026-12-11, Pixel 10 Pro XL, typing into the card's own "explain custom reply" line: "there is no
 * voice button to go to that box", "the custom reply line at the bottom should just be in the
 * message agent line", and "I need a way to exit out of it if I don't have the key thing visible".
 * The message box is now the reply line, and a question card carries Dismiss.
 */
class PromptComposerReplyTest {
    private fun option(id: String, style: PromptOptionStyle = PromptOptionStyle.DEFAULT) =
        PromptOption(optionId = id, label = id, shortLabel = id, style = style)

    private fun prompt(
        kind: PromptKind,
        allowCustomText: Boolean = true,
        options: List<PromptOption> = listOf(option("a"), option("b")),
    ) =
        PromptCard(
            promptId = "p1",
            blockId = "herdr:t1",
            kind = kind,
            allowCustomText = allowCustomText,
            options = options,
        )

    @Test
    fun messageBoxAnswersAQuestionThatTakesFreeText() {
        assertTrue(prompt(PromptKind.QUESTION).takesComposerReply())
    }

    @Test
    fun messageBoxStaysAMessageWithoutAPromptOrAFreeTextRow() {
        val none: PromptCard? = null

        assertFalse(none.takesComposerReply())
        assertFalse(prompt(PromptKind.QUESTION, allowCustomText = false).takesComposerReply())
        assertFalse(prompt(PromptKind.QUESTION, options = emptyList()).takesComposerReply())
    }

    @Test
    fun aPermissionReplyRidesOnTheRefusal() {
        val options =
            listOf(
                option("yes", PromptOptionStyle.PRIMARY),
                option("always"),
                option("no", PromptOptionStyle.DANGER),
            )

        assertEquals(
            "no",
            prompt(PromptKind.PERMISSION, options = options).customReplyOption()?.optionId,
        )
    }

    @Test
    fun aQuestionReplyNamesTheFirstOption() {
        assertEquals("a", prompt(PromptKind.QUESTION).customReplyOption()?.optionId)
        assertNull(prompt(PromptKind.QUESTION, options = emptyList()).customReplyOption())
    }

    @Test
    fun thePlaceholderSaysWhatSendWillDo() {
        assertEquals("Type your own answer…", prompt(PromptKind.QUESTION).composerReplyHint())
        assertEquals(
            "Say no and tell the agent what to do…",
            prompt(PromptKind.PERMISSION).composerReplyHint(),
        )
    }

    @Test
    fun onlyAQuestionCanBeDismissed() {
        assertTrue(prompt(PromptKind.QUESTION).canDismiss())
        assertFalse(prompt(PromptKind.PERMISSION).canDismiss())
        assertFalse(prompt(PromptKind.AUTH).canDismiss())
    }
}
