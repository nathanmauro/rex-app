package dev.nathan.rex.watch

import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.state.customReplyOption
import dev.nathan.rex.transport.TransportEvent

/**
 * Which prompts are waiting, which notifications are up, and what a tap on one means.
 *
 * No Android in here: the service feeds it bridge events and taps, and posts what [sync] returns.
 * Single-threaded, like the service that owns it.
 */
class PromptWatchBoard {
    sealed interface Tap {
        /** The prompt the notification showed is gone or repainted. */
        data object Stale : Tap

        data object Ignored : Tap

        /** State changed; the notification needs a fresh [sync]. */
        data object Rerender : Tap

        data class Send(
            val prompt: PromptCard,
            val option: PromptOption,
            val confirmed: Boolean,
            val customText: String? = null,
        ) : Tap
    }

    /** [alert] makes a sound and a heads-up; [loud] is the channel the notification lives on. */
    data class Posting(val notice: PromptNotice, val alert: Boolean, val loud: Boolean)

    data class Sync(val post: List<Posting>, val cancel: List<String>)

    private val blocks = LinkedHashMap<String, BlockSummary>()
    private val posted = HashMap<String, PromptNotice>()
    private val loudBlocks = HashSet<String>()

    // Per block: the topic already announced, and the topic the user swiped away.
    private val announcedTopic = HashMap<String, String>()
    private val swipedTopic = HashMap<String, String>()

    // Per block: when it was first seen blocked with no card to answer from.
    private val cardlessSinceMs = HashMap<String, Long>()

    /** When the next cardless wait outlives its grace and a [sync] is due; null when none is. */
    var cardlessDueAtMs: Long? = null
        private set

    // Per prompt key.
    private val answered = HashSet<String>()
    private val sending = HashSet<String>()
    private val pendingConfirm = HashMap<String, String>()
    private val notes = HashMap<String, String>()

    /** False until the first snapshot: a tap before then cannot be judged stale yet. */
    var hasRoster: Boolean = false
        private set

    val waitingCount: Int
        get() = posted.size

    private var wasActive = false

    /** When the "all done" moment ends; 0 when there is none. */
    var doneUntilMs: Long = 0
        private set

    /**
     * Who is waiting and who is busy right now. It also notices the moment the last busy agent
     * finishes, which the status shows as done for [DONE_LINGER_MS].
     */
    fun tally(nowMs: Long): AgentTally {
        val live = blocks.values.filterNot { it.muted }
        val waiting = live.filter { it.state == BlockState.BLOCKED }.map(::nameOf)
        val working = live.filter { it.state == BlockState.WORKING }.map(::nameOf)
        val active = waiting.isNotEmpty() || working.isNotEmpty()

        if (active) {
            wasActive = true
            doneUntilMs = 0
        } else if (wasActive) {
            wasActive = false
            doneUntilMs = nowMs + DONE_LINGER_MS
        }

        return AgentTally(waiting, working, justFinished = !active && nowMs < doneUntilMs)
    }

    private fun nameOf(block: BlockSummary): String =
        block.title.ifBlank { block.windowLabel }.ifBlank { block.sessionLabel }.trim()

    fun isPosted(blockId: String): Boolean = blockId in posted

    /** Returns true when the roster changed and a [sync] is due. */
    fun apply(event: TransportEvent): Boolean =
        when (event) {
            is TransportEvent.Snapshot -> {
                blocks.clear()
                event.state.blocks.forEach { blocks[it.blockId] = it }
                hasRoster = true
                true
            }

            is TransportEvent.BlockUpsert -> {
                blocks[event.block.blockId] = event.block
                true
            }

            is TransportEvent.BlockRemoved -> blocks.remove(event.blockId) != null

            is TransportEvent.MetaUpdated -> {
                val old = blocks[event.blockId]

                if (old == null) {
                    false
                } else {
                    blocks[event.blockId] = old.withMeta(event.meta)
                    true
                }
            }

            else -> false
        }

    /**
     * What to post and cancel so the shade matches the roster. A prompt that arrives while Rex is
     * on screen is posted quietly: the app is already showing it.
     *
     * A session blocked with no card gets a plain notice once it has waited [CARDLESS_GRACE_MS]:
     * the bridge reports the block a beat before it has read the card.
     */
    fun sync(appVisible: Boolean, nowMs: Long = 0): Sync {
        forgetWhatIsGone()
        trackCardlessWaits(nowMs)

        val desired = LinkedHashMap<String, PromptNotice>()

        for (block in blocks.values) {
            val prompt = block.prompt

            if (prompt == null && !isCardlessDue(block.blockId, nowMs)) {
                continue
            }

            val topic =
                prompt?.let(PromptNoticePlanner::topicOf) ?: PromptNoticePlanner.CARDLESS_TOPIC

            if (swipedTopic[block.blockId] != topic) {
                swipedTopic.remove(block.blockId)
            }

            val answeredAlready = prompt != null && prompt.watchKey() in answered
            val hidden = block.muted || answeredAlready || block.blockId in swipedTopic

            if (hidden) {
                continue
            }

            desired[block.blockId] =
                if (prompt == null) {
                    PromptNoticePlanner.planCardless(block)
                } else {
                    planCard(block, prompt)
                }
        }

        val post = ArrayList<Posting>()

        for ((blockId, notice) in desired) {
            if (posted[blockId] == notice) {
                continue
            }

            val known = announcedTopic[blockId]

            // A card that stops parsing mid-wait is the same wait, and so is its return.
            val isNews =
                if (notice.topic == PromptNoticePlanner.CARDLESS_TOPIC) {
                    known == null
                } else {
                    known != notice.topic
                }

            val alert = !appVisible && isNews

            if (isNews) {
                announcedTopic[blockId] = notice.topic
            }

            posted[blockId] = notice

            if (alert) {
                loudBlocks += blockId
            }

            post += Posting(notice, alert = alert, loud = blockId in loudBlocks)
        }

        val cancel = posted.keys.filter { it !in desired }

        for (blockId in cancel) {
            posted.remove(blockId)
            loudBlocks.remove(blockId)
        }

        return Sync(post, cancel)
    }

    fun onAnswerTapped(blockId: String, promptKey: String, optionId: String): Tap {
        val prompt = livePrompt(blockId, promptKey) ?: return Tap.Stale
        val option = prompt.options.firstOrNull { it.optionId == optionId } ?: return Tap.Stale

        if (promptKey in sending) {
            return Tap.Ignored
        }

        if (option.requiresConfirm) {
            pendingConfirm[promptKey] = optionId
            return Tap.Rerender
        }

        sending += promptKey
        return Tap.Send(prompt, option, confirmed = false)
    }

    fun onConfirmTapped(blockId: String, promptKey: String): Tap {
        val prompt = livePrompt(blockId, promptKey) ?: return Tap.Stale
        val optionId = pendingConfirm[promptKey] ?: return Tap.Rerender
        val option = prompt.options.firstOrNull { it.optionId == optionId } ?: return Tap.Stale

        if (promptKey in sending) {
            return Tap.Ignored
        }

        pendingConfirm.remove(promptKey)
        sending += promptKey
        return Tap.Send(prompt, option, confirmed = true)
    }

    fun onCancelConfirm(promptKey: String): Tap {
        pendingConfirm.remove(promptKey)
        return Tap.Rerender
    }

    /** The inline reply rides on the option a typed answer belongs to, as the composer's does. */
    fun onReply(blockId: String, promptKey: String, text: String): Tap {
        val prompt = livePrompt(blockId, promptKey) ?: return Tap.Stale
        val option = prompt.customReplyOption() ?: return Tap.Stale
        val reply = text.trim()

        if (reply.isEmpty()) {
            return Tap.Rerender
        }

        if (promptKey in sending) {
            return Tap.Ignored
        }

        sending += promptKey
        return Tap.Send(prompt, option, confirmed = true, customText = reply)
    }

    fun onAnswerSent(prompt: PromptCard) {
        val key = prompt.watchKey()

        sending.remove(key)
        pendingConfirm.remove(key)
        notes.remove(key)
        answered += key

        // The same question asked again after an answer is a new ask.
        announcedTopic.remove(prompt.blockId)
    }

    fun onAnswerFailed(prompt: PromptCard, option: PromptOption, code: String?, message: String?) {
        val key = prompt.watchKey()

        sending.remove(key)

        when (code) {
            "confirm_required" -> pendingConfirm[key] = option.optionId
            "prompt_changed",
            "prompt_unarmed" -> notes[key] = "That prompt changed before the answer landed."
            else -> notes[key] = message?.takeIf { it.isNotBlank() } ?: "The answer did not send."
        }
    }

    /** Swiped away: stay quiet about this question until the block asks something else. */
    fun onSwipedAway(blockId: String, promptKey: String) {
        val notice = posted[blockId]?.takeIf { it.promptKey == promptKey } ?: return

        swipedTopic[blockId] = notice.topic
        posted.remove(blockId)
        loudBlocks.remove(blockId)
    }

    /** Makes the next [sync] post this block again, e.g. to clear an inline reply's spinner. */
    fun forceRepost(blockId: String) {
        posted.remove(blockId)
    }

    companion object {
        const val DONE_LINGER_MS = 60_000L

        /** The bridge reads a card within a second or two of the block; longer means none. */
        const val CARDLESS_GRACE_MS = 4_000L
    }

    private fun livePrompt(blockId: String, promptKey: String): PromptCard? =
        blocks[blockId]?.prompt?.takeIf { it.watchKey() == promptKey }

    private fun planCard(block: BlockSummary, prompt: PromptCard): PromptNotice {
        val key = prompt.watchKey()

        return PromptNoticePlanner.plan(block, prompt, pendingConfirm[key], notes[key])
    }

    private fun isCardlessDue(blockId: String, nowMs: Long): Boolean {
        val since = cardlessSinceMs[blockId] ?: return false

        return nowMs - since >= CARDLESS_GRACE_MS
    }

    private fun trackCardlessWaits(nowMs: Long) {
        val cardless =
            blocks.values
                .filter { it.state == BlockState.BLOCKED && it.prompt == null && !it.muted }
                .mapTo(HashSet()) { it.blockId }

        cardlessSinceMs.keys.retainAll(cardless)

        for (blockId in cardless) {
            cardlessSinceMs.putIfAbsent(blockId, nowMs)
        }

        cardlessDueAtMs =
            cardlessSinceMs.values.map { it + CARDLESS_GRACE_MS }.filter { it > nowMs }.minOrNull()
    }

    private fun forgetWhatIsGone() {
        val waiting = blocks.values.filter { it.prompt != null || it.state == BlockState.BLOCKED }
        val blockIds = waiting.mapTo(HashSet()) { it.blockId }
        val keys = waiting.mapNotNullTo(HashSet()) { it.prompt?.watchKey() }

        announcedTopic.keys.retainAll(blockIds)
        swipedTopic.keys.retainAll(blockIds)

        answered.retainAll(keys)
        sending.retainAll(keys)
        pendingConfirm.keys.retainAll(keys)
        notes.keys.retainAll(keys)
    }
}
