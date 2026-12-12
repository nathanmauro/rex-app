package dev.nathan.rex.state

import androidx.compose.runtime.Immutable
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptKind
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PromptOptionStyle

/**
 * Pure state machine backing fixed-height in-place prompt confirmation swaps and the 300 ms Claude
 * Code key-drop arming guard (Invariant 6).
 *
 * Confirmation replaces only the active bar (`52dp` inline) or row (`48dp` docked) in-place — zero
 * vertical expansion, zero thumb shift!
 */
@Immutable
data class PromptConfirmState(
    val firstSeenMsByPrompt: Map<String, Long> = emptyMap(),
    val pendingConfirmByPrompt: Map<String, String> = emptyMap(),
    val submittingPromptIds: Set<String> = emptySet(),
) {
    sealed interface Decision {
        data object IgnoredUnarmed : Decision

        data object IgnoredBusy : Decision

        data class ShowInlineConfirm(val next: PromptConfirmState, val optionId: String) : Decision

        data class Submit(
            val next: PromptConfirmState,
            val option: PromptOption,
            val confirmed: Boolean,
        ) : Decision
    }

    fun noteSeen(prompt: PromptCard, nowMs: Long): PromptConfirmState {
        val key = promptKey(prompt)
        if (key in firstSeenMsByPrompt) {
            return this
        }
        return copy(firstSeenMsByPrompt = firstSeenMsByPrompt + (key to nowMs))
    }

    fun remainingArmMs(prompt: PromptCard, nowMs: Long): Long {
        val seenAt = firstSeenMsByPrompt[promptKey(prompt)] ?: return prompt.armDelayMs.toLong()
        return (prompt.armDelayMs.toLong() - (nowMs - seenAt)).coerceAtLeast(0L)
    }

    fun isArmed(prompt: PromptCard, nowMs: Long): Boolean = remainingArmMs(prompt, nowMs) == 0L

    fun pendingOptionId(prompt: PromptCard): String? = pendingConfirmByPrompt[promptKey(prompt)]

    fun isSubmitting(prompt: PromptCard): Boolean = promptKey(prompt) in submittingPromptIds

    fun onOptionTapped(prompt: PromptCard, option: PromptOption, nowMs: Long): Decision {
        val key = promptKey(prompt)
        if (key in submittingPromptIds) {
            return Decision.IgnoredBusy
        }
        if (!isArmed(prompt, nowMs)) {
            return Decision.IgnoredUnarmed
        }
        if (option.requiresConfirm) {
            return Decision.ShowInlineConfirm(
                next =
                    copy(
                        pendingConfirmByPrompt = pendingConfirmByPrompt + (key to option.optionId),
                    ),
                optionId = option.optionId,
            )
        }
        return Decision.Submit(
            next =
                copy(
                    pendingConfirmByPrompt = pendingConfirmByPrompt - key,
                    submittingPromptIds = submittingPromptIds + key,
                ),
            option = option,
            confirmed = false,
        )
    }

    fun onConfirmTapped(prompt: PromptCard, nowMs: Long): Decision {
        val key = promptKey(prompt)
        if (key in submittingPromptIds) {
            return Decision.IgnoredBusy
        }
        if (!isArmed(prompt, nowMs)) {
            return Decision.IgnoredUnarmed
        }
        val optionId = pendingConfirmByPrompt[key] ?: return Decision.IgnoredBusy
        val option =
            prompt.options.firstOrNull { it.optionId == optionId } ?: return Decision.IgnoredBusy
        return Decision.Submit(
            next =
                copy(
                    pendingConfirmByPrompt = pendingConfirmByPrompt - key,
                    submittingPromptIds = submittingPromptIds + key,
                ),
            option = option,
            confirmed = true,
        )
    }

    fun onCancelConfirm(prompt: PromptCard): PromptConfirmState {
        val key = promptKey(prompt)
        return copy(pendingConfirmByPrompt = pendingConfirmByPrompt - key)
    }

    fun onSubmitFinished(prompt: PromptCard): PromptConfirmState {
        val key = promptKey(prompt)
        return copy(submittingPromptIds = submittingPromptIds - key)
    }

    /** Unique key combining promptId + screen fingerprint so stale confirmations auto-clear. */
    fun promptKey(prompt: PromptCard): String = "${prompt.promptId}|${prompt.fingerprint}"
}

/**
 * True when the composer's Send answers this prompt. A blocked pane refuses a plain message, so the
 * message box is the reply line: one place to type, dictate and attach.
 */
fun PromptCard?.takesComposerReply(): Boolean =
    this != null && allowCustomText && options.isNotEmpty()

/**
 * The option a typed reply rides on. A question's reply goes to the picker's free-text row
 * whichever option is named. A permission prompt's follows its refusal ("No, and tell Claude what
 * to do"): the last danger option, else the first.
 */
fun PromptCard.customReplyOption(): PromptOption? =
    options.lastOrNull { it.style == PromptOptionStyle.DANGER } ?: options.firstOrNull()

/** What the empty message box says while its Send would answer this prompt. */
fun PromptCard.composerReplyHint(): String =
    when (kind) {
        PromptKind.QUESTION -> "Type your own answer…"
        PromptKind.PERMISSION -> "Say no and tell the agent what to do…"
        PromptKind.AUTH -> "Reply to the prompt…"
    }

/**
 * Escape cancels a question picker outright. Permission and auth prompts carry their own refusal
 * option, and Escape there would also interrupt the agent.
 */
fun PromptCard.canDismiss(): Boolean = kind == PromptKind.QUESTION
