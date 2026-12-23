package dev.nathan.rex.watch

import dev.nathan.rex.transport.ConnectionPhase
import dev.nathan.rex.transport.ConnectionStatus

/** Who is waiting on the user and who is busy, by session name. Muted sessions are left out. */
data class AgentTally(
    val waiting: List<String> = emptyList(),
    val working: List<String> = emptyList(),
    /** The last busy agent finished a moment ago and nothing is waiting. */
    val justFinished: Boolean = false,
)

/**
 * The always-there watch notification. A non-null [chip] asks Android 16 to promote it to a Live
 * Update, with the chip as the text beside the icon in the status bar.
 */
data class WatchStatus(val title: String, val text: String, val chip: String?)

private const val IDLE_TITLE = "Rex prompt watch"
private const val NAMES_SHOWN = 3

/** Waiting beats working beats done; an idle or unreachable watch asks for no chip. */
fun watchStatus(connection: ConnectionStatus, tally: AgentTally, liveChip: Boolean): WatchStatus {
    val host = connection.hostName.ifBlank { "the bridge" }

    val status =
        when {
            connection.urlMissing ->
                WatchStatus(IDLE_TITLE, "Set a bridge URL in Rex settings", chip = null)

            connection.phase == ConnectionPhase.AUTH_ERROR ->
                WatchStatus(IDLE_TITLE, "$host refused this phone", chip = null)

            connection.phase == ConnectionPhase.UNREACHABLE ->
                WatchStatus(IDLE_TITLE, "Can't reach $host. Is Tailscale on?", chip = null)

            connection.phase != ConnectionPhase.CONNECTED ->
                WatchStatus(IDLE_TITLE, "Connecting to $host…", chip = null)

            tally.waiting.isNotEmpty() -> {
                val count = tally.waiting.size
                val title =
                    if (count == 1) "1 agent waiting on you" else "$count agents waiting on you"

                WatchStatus(title, names(tally.waiting), chip = "$count wait")
            }

            tally.working.isNotEmpty() -> {
                val count = tally.working.size
                val title = if (count == 1) "1 agent working" else "$count agents working"

                WatchStatus(title, names(tally.working), chip = "$count busy")
            }

            tally.justFinished -> WatchStatus("All agents done", "Watching $host", chip = "Done")

            else -> WatchStatus(IDLE_TITLE, "Watching $host", chip = null)
        }

    return if (liveChip) status else status.copy(chip = null)
}

private fun names(all: List<String>): String {
    val shown = all.take(NAMES_SHOWN).joinToString(", ")
    val more = all.size - NAMES_SHOWN

    return if (more > 0) "$shown, +$more" else shown
}
