package dev.nathan.rex.state

import dev.nathan.rex.model.BlockActivity
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.TranscriptTurn

/** The Stream's small decisions about what a turn or a working agent should say. */
object StreamStatus {
    /** Changes whenever the stream grows, so a list that follows the newest text knows to move. */
    fun growthKey(
        turnCount: Int,
        newest: TranscriptTurn?,
        working: Boolean,
        verb: String?,
    ): Int =
        listOf(
                turnCount,
                newest?.turnId,
                newest?.text?.length,
                newest?.tools?.size,
                newest?.thinking?.length,
                working,
                verb,
            )
            .hashCode()

    /**
     * The message that closes a reply: the user speaks next, or nothing follows and the agent has
     * stopped. Only that one carries the reply's actions, not every message along the way.
     */
    fun endsReply(turns: List<TranscriptTurn>, index: Int, working: Boolean): Boolean {
        val turn = turns[index]

        if (turn.role != "assistant" || turn.streaming) {
            return false
        }

        val next = turns.getOrNull(index + 1)

        return if (next == null) !working else next.role == "user"
    }

    /**
     * A session opened before its agent wrote anything has no transcript to subscribe to. True on
     * the roster update where one first shows up, which is the moment to subscribe again.
     */
    fun transcriptAppeared(before: BlockSummary?, now: BlockSummary?): Boolean =
        before?.hasTranscript == false && now?.hasTranscript == true

    /** What a user turn says, and which terminal sent it when a person did not type it. */
    data class Sent(val from: String?, val text: String)

    /**
     * `hc send` wraps what it pastes as `<hc from="t3h4">…</hc>`. The bubble shows the words and
     * names the sender, not the markup. A message cut at the size cap has lost its closing tag.
     */
    fun sent(text: String): Sent {
        val match = HC_WRAPPER.matchEntire(text.trim()) ?: return Sent(null, text)
        val (from, words) = match.destructured

        return Sent(from.trim().ifEmpty { null }, words.trim())
    }

    private val HC_WRAPPER =
        Regex("<hc from=\"([^\"]*)\">(.*?)(?:</hc>)?", RegexOption.DOT_MATCHES_ALL)

    /** The message has begun but holds nothing to read yet: the model is still thinking. */
    fun isThinkingNow(turn: TranscriptTurn): Boolean =
        turn.streaming && turn.text.isBlank() && turn.tools.isEmpty()

    fun thinkingLabel(turn: TranscriptTurn): String {
        if (isThinkingNow(turn)) {
            return "Thinking…"
        }

        val ms = turn.thinkingMs ?: return "Thought"

        return if (ms < 1_000) "Thought briefly" else "Thought for " + formatElapsed(ms)
    }

    /** The agent's own word for its work, or a plain one when the bridge could not read it. */
    fun activityVerb(activity: BlockActivity?): String {
        val verb = activity?.verb?.trim()?.trimEnd('…', '.', ' ').orEmpty()

        return verb.ifEmpty { "Working" } + "…"
    }

    /** How long it has been at it, then whatever else it reports. */
    fun activityDetail(activity: BlockActivity?, nowMs: Long): String {
        val elapsed = activity?.sinceMs?.let { formatElapsed((nowMs - it).coerceAtLeast(0)) }
        val detail = activity?.detail?.trim()?.ifEmpty { null }

        return listOfNotNull(elapsed, detail).joinToString(" · ")
    }

    fun formatElapsed(ms: Long): String {
        val total = ms / 1_000
        val hours = total / 3_600
        val minutes = total % 3_600 / 60
        val seconds = total % 60

        return when {
            hours > 0 -> "${hours}h ${minutes}m"
            minutes > 0 -> "${minutes}m ${seconds}s"
            else -> "${seconds}s"
        }
    }
}
