package dev.nathan.rex.watch

import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PromptOptionStyle
import dev.nathan.rex.state.composerReplyHint
import dev.nathan.rex.state.customReplyOption
import dev.nathan.rex.state.takesComposerReply

/** One button on a prompt notification. */
sealed interface NoticeAction {
    data class Answer(val optionId: String, val label: String) : NoticeAction

    data class Confirm(val optionId: String, val label: String) : NoticeAction

    data object CancelConfirm : NoticeAction

    /** Inline reply: the typed or dictated text answers the prompt. */
    data class Reply(val hint: String) : NoticeAction
}

/**
 * What one waiting prompt looks like as a notification. Plain data, so equal notices are the same
 * notification and nothing is re-posted for a screen repaint.
 */
data class PromptNotice(
    val blockId: String,
    val promptKey: String,
    /** What is being asked, whatever the screen fingerprint: a new topic is worth a sound. */
    val topic: String,
    val title: String,
    /** The small line beside the app name: what kind of ask this is, e.g. "Bash command". */
    val header: String,
    val text: String,
    val detail: String,
    val actions: List<NoticeAction>,
    /** No card to answer from: a tap should land on the terminal, where the menu is. */
    val opensTerminal: Boolean = false,
)

/** `promptId|fingerprint`: an answer names both, so a repainted prompt is a different key. */
fun PromptCard.watchKey(): String = "$promptId|$fingerprint"

/** The bridge marks a multi-select picker by a checkbox glyph at the front of each toggle. */
fun PromptCard.isMultiSelect(): Boolean = options.any {
    it.label.startsWith(BOX_UNCHECKED) || it.label.startsWith(BOX_CHECKED)
}

private const val BOX_UNCHECKED = "☐ "
private const val BOX_CHECKED = "☑ "

object PromptNoticePlanner {
    /** Android shows three buttons on a notification and silently drops the rest. */
    const val MAX_ACTIONS = 3

    private const val HIDDEN_LABEL_CHARS = 40

    /** A wait the bridge could not read as a card, e.g. a folder-trust menu. */
    const val CARDLESS_TOPIC = "waiting"
    const val CARDLESS_KEY = "waiting"

    private const val CARDLESS_TEXT = "Waiting on you in the terminal"

    fun topicOf(prompt: PromptCard): String =
        listOf(prompt.kind.wire, prompt.title, prompt.question, prompt.commandPreview.orEmpty())
            .joinToString("\n")

    fun plan(
        block: BlockSummary,
        prompt: PromptCard,
        pendingConfirmOptionId: String? = null,
        note: String? = null,
    ): PromptNotice {
        val confirming = prompt.options.firstOrNull { it.optionId == pendingConfirmOptionId }
        val question = prompt.question.ifBlank { prompt.title }.ifBlank { prompt.kind.label }

        val actions =
            when {
                confirming != null -> confirmActions(confirming)
                prompt.isMultiSelect() -> emptyList()
                else -> answerActions(prompt)
            }

        val hidden = hiddenOptions(prompt, actions)

        val headline =
            when {
                note != null -> note
                confirming != null -> "${confirming.label}?"
                else -> question
            }

        val detail = buildList {
            add(headline)

            if (headline != question) {
                add(question)
            }

            prompt.commandPreview?.takeIf { it.isNotBlank() }?.let(::add)

            when {
                confirming != null -> Unit
                prompt.isMultiSelect() -> add("Pick several: open Rex.")
                hidden.isNotEmpty() -> add("Also in Rex: ${hidden.joinToString(" · ")}")
            }
        }

        return PromptNotice(
            blockId = block.blockId,
            promptKey = prompt.watchKey(),
            topic = topicOf(prompt),
            title = titleFor(block),
            header = prompt.title.ifBlank { prompt.kind.label },
            text = headline,
            detail = detail.joinToString("\n"),
            actions = actions,
        )
    }

    /**
     * A session that is blocked with nothing parsed to answer from. It cannot carry buttons, so it
     * says who is waiting and opens the terminal.
     */
    fun planCardless(block: BlockSummary): PromptNotice {
        val lastWords = block.lastWords.trim()

        return PromptNotice(
            blockId = block.blockId,
            promptKey = CARDLESS_KEY,
            topic = CARDLESS_TOPIC,
            title = titleFor(block),
            header = block.blockedKind?.label ?: "Waiting",
            text = CARDLESS_TEXT,
            detail = listOf(CARDLESS_TEXT, lastWords).filter { it.isNotEmpty() }.joinToString("\n"),
            actions = emptyList(),
            opensTerminal = true,
        )
    }

    /** The space and the session's name, the way the session screen heads itself. */
    private fun titleFor(block: BlockSummary): String {
        val name = block.title.ifBlank { block.windowLabel }

        return listOf(block.sessionLabel, name)
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .distinct()
            .joinToString(" · ")
            .ifBlank { "Rex" }
    }

    private fun confirmActions(option: PromptOption): List<NoticeAction> =
        listOf(
            NoticeAction.Confirm(option.optionId, option.confirmLabel ?: "Confirm"),
            NoticeAction.CancelConfirm,
        )

    /**
     * The reply field takes a slot when the prompt has one. The options that remain go to the first
     * answer and the refusal before anything else, so "Yes" and "No" both survive the cut.
     */
    private fun answerActions(prompt: PromptCard): List<NoticeAction> {
        val reply =
            if (prompt.takesComposerReply() && prompt.customReplyOption() != null) {
                NoticeAction.Reply(prompt.composerReplyHint())
            } else {
                null
            }

        val slots = if (reply == null) MAX_ACTIONS else MAX_ACTIONS - 1
        val first = prompt.options.firstOrNull { it.style == PromptOptionStyle.PRIMARY }
        val refusal = prompt.options.lastOrNull { it.style == PromptOptionStyle.DANGER }
        val ranked = (listOfNotNull(first, refusal) + prompt.options).distinct()
        val kept = ranked.take(slots).toSet()

        val answers =
            prompt.options
                .filter { it in kept }
                .map { NoticeAction.Answer(it.optionId, it.shortLabel.ifBlank { it.label }) }

        return answers + listOfNotNull(reply)
    }

    /** The options that did not get a button, named so the cut is not a mystery. */
    private fun hiddenOptions(prompt: PromptCard, actions: List<NoticeAction>): List<String> {
        val shown = actions.filterIsInstance<NoticeAction.Answer>().mapTo(HashSet()) { it.optionId }

        return prompt.options
            .filter { it.optionId !in shown }
            .map { option ->
                if (option.label.length > HIDDEN_LABEL_CHARS) {
                    option.label.take(HIDDEN_LABEL_CHARS).trimEnd() + "…"
                } else {
                    option.label
                }
            }
    }
}
