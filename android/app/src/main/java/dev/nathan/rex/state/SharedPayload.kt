package dev.nathan.rex.state

import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.compose.runtime.Immutable

/** What another app handed to Rex through the share sheet, waiting for a session to land in. */
@Immutable
data class SharedPayload(val text: String = "", val uris: List<String> = emptyList()) {
    /** One line for the picker's header: the start of the text, the number of files, or both. */
    fun summary(): String {
        val files =
            when (uris.size) {
                0 -> null
                1 -> "1 file"
                else -> "${uris.size} files"
            }

        val line = text.lineSequence().firstOrNull { it.isNotBlank() }?.trim()

        return listOfNotNull(line, files).joinToString(" · ")
    }
}

object SharedPayloads {
    /**
     * A browser shares a page as its title in the subject and its link in the text; both are
     * worth giving an agent. Returns null when there is nothing to share.
     */
    fun compose(subject: String?, text: String?, uris: List<String>): SharedPayload? {
        val body = text?.trim().orEmpty()
        val title = subject?.trim().orEmpty().takeIf { it.isNotEmpty() && it !in body }
        val combined = listOfNotNull(title, body.takeIf { it.isNotEmpty() }).joinToString("\n")
        val files = uris.filter { it.isNotBlank() }.distinct()

        if (combined.isEmpty() && files.isEmpty()) {
            return null
        }

        return SharedPayload(text = combined, uris = files)
    }

    /** Shared text joins what is already typed on its own line; nothing typed is lost. */
    fun appendToDraft(draft: String, shared: String): String =
        when {
            shared.isEmpty() -> draft
            draft.isBlank() -> shared
            else -> "${draft.trimEnd()}\n$shared"
        }

    /** Reads a share-sheet intent. Any other intent, or one reopened from Recents, is null. */
    fun fromIntent(intent: Intent?): SharedPayload? {
        val action = intent?.action

        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) {
            return null
        }

        // Reopening Rex from Recents hands the old share back; it was already delivered.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) {
            return null
        }

        return compose(
            subject = intent.getStringExtra(Intent.EXTRA_SUBJECT),
            text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString(),
            uris = streamsOf(intent).map { it.toString() },
        )
    }

    private fun streamsOf(intent: Intent): List<Uri> {
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            val many =
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION") intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }

            return many.orEmpty()
        }

        val one =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION") intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }

        return listOfNotNull(one)
    }
}
