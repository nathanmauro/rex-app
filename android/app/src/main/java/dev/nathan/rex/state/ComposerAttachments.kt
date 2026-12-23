package dev.nathan.rex.state

import androidx.compose.runtime.Immutable
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.transport.ConnectionStatus
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter
import java.util.Locale

enum class AttachmentPhase {
    QUEUED,
    UPLOADING,
    DONE,
    FAILED,
}

/** Where an uploaded file's path goes, decided when the upload starts. */
enum class AttachmentTarget {
    /** The session's draft, never sent on its own. Share-sheet uploads always land here. */
    DRAFT,

    /** Typed into the terminal, unsent: the paperclip on the Terminal tab's typing dock. */
    TERMINAL,
}

/** One composer chip. Lives in the ViewModel so uploads survive rotation and leaving the screen. */
@Immutable
data class ComposerAttachment(
    val id: String,
    val blockId: String,
    /** Content URI string, kept so a failed upload can be retried. */
    val uri: String,
    val displayName: String,
    val mimeType: String,
    val sizeBytes: Long?,
    val phase: AttachmentPhase = AttachmentPhase.QUEUED,
    val bytesSent: Long = 0L,
    /** Absolute path on the terminal's machine, set once the bridge accepts the file. */
    val remotePath: String? = null,
    val error: String? = null,
    val retryable: Boolean = true,
    val target: AttachmentTarget = AttachmentTarget.DRAFT,
) {
    /** 0..1 while the size is known; null renders an indeterminate indicator. */
    val progress: Float?
        get() {
            val total = sizeBytes?.takeIf { it > 0L } ?: return null
            return (bytesSent.toFloat() / total.toFloat()).coerceIn(0f, 1f)
        }

    val isActive: Boolean
        get() = phase == AttachmentPhase.QUEUED || phase == AttachmentPhase.UPLOADING
}

/** Pure helpers behind the composer's attach flow; JVM-tested. */
object ComposerAttachments {
    const val MAX_PHOTO_PICKS = 10

    private val FALLBACK_STAMP = DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss", Locale.US)

    // Characters a shell or agent prompt would split on. iOS escapes the same set:
    // `shared/wire-vectors/draft-path-token.json` holds the cases both must pass.
    private const val ESCAPED_CHARS = " \t\\'\"()&;\$`|<>*?!"

    /**
     * The paperclip shows only where an upload can land: the bridge advertising `block-files` (or
     * demo), on a block that is still live for input.
     */
    fun canAttach(
        transportMode: TransportMode,
        connection: ConnectionStatus,
        block: BlockSummary,
    ): Boolean {
        val transportReady =
            when (transportMode) {
                TransportMode.DEMO -> true
                TransportMode.BRIDGE -> connection.blockFiles
                TransportMode.DIRECT -> false
            }
        // Herdr marks a pane that is no longer live with `supportsGuestTyping = false`.
        val acceptsInput = block.supportsGuestTyping != false
        return transportReady && acceptsInput
    }

    /**
     * The text that stands for [path] in a draft: the path with a backslash before each character a
     * shell would split on, the way a terminal escapes a dragged-in file, so the agent still reads
     * one path.
     */
    fun draftToken(path: String): String {
        val token = StringBuilder(path.length)
        for (char in path) {
            if (char in ESCAPED_CHARS) {
                token.append('\\')
            }
            token.append(char)
        }
        return token.toString()
    }

    /**
     * Appends [path] plus a trailing space, adding a separating space when the draft does not
     * already end in whitespace. Callers pass a [draftToken], not the raw path.
     */
    fun appendPath(draft: String, path: String): String {
        val needsSeparator = draft.isNotEmpty() && !draft.last().isWhitespace()
        val separator = if (needsSeparator) " " else ""
        return "$draft$separator$path "
    }

    /**
     * Removes the first whole-token occurrence of [path] and one adjoining space. Returns the draft
     * unchanged when the path was edited away or only appears inside a longer token.
     */
    fun removePath(draft: String, path: String): String {
        if (path.isEmpty()) {
            return draft
        }

        val start = findToken(draft, path) ?: return draft
        val end = start + path.length

        val hasTrailingSpace = end < draft.length && draft[end] == ' '
        val hasLeadingSpace = start > 0 && draft[start - 1] == ' '
        return when {
            hasTrailingSpace -> draft.removeRange(start, end + 1)
            hasLeadingSpace -> draft.removeRange(start - 1, end)
            else -> draft.removeRange(start, end)
        }
    }

    private fun findToken(draft: String, path: String): Int? {
        var from = 0
        while (true) {
            val index = draft.indexOf(path, from)
            if (index < 0) {
                return null
            }

            val end = index + path.length
            val boundedBefore = index == 0 || draft[index - 1].isWhitespace()
            val boundedAfter = end == draft.length || draft[end].isWhitespace()
            if (boundedBefore && boundedAfter) {
                return index
            }
            from = index + 1
        }
    }

    /**
     * Keeps the provider's name when it says something; otherwise `photo-yyyyMMdd-HHmmss.<ext>`.
     * The extension comes from the provider's name when it has one, else from the MIME type.
     */
    fun displayNameOrFallback(
        providerName: String?,
        mimeType: String?,
        now: LocalDateTime,
    ): String {
        val cleaned = providerName?.trim()?.takeIf { it.isNotEmpty() }
        if (cleaned != null && !isPickerRowName(cleaned, mimeType)) {
            return cleaned
        }

        val prefix =
            when {
                mimeType?.startsWith("video/") == true -> "video"
                mimeType == null || mimeType.startsWith("image/") -> "photo"
                else -> "file"
            }
        val extension =
            cleaned?.substringAfterLast('.', "")?.takeIf { it.isNotEmpty() }
                ?: extensionFor(mimeType)
        return "$prefix-${FALLBACK_STAMP.format(now)}.$extension"
    }

    /**
     * The photo picker names a pick after its MediaStore row (`34.png`), which tells the agent
     * nothing. Only media counts: a document called `1099.pdf` was named that by a person.
     */
    private fun isPickerRowName(name: String, mimeType: String?): Boolean {
        val isMedia =
            mimeType?.startsWith("image/") == true || mimeType?.startsWith("video/") == true
        if (!isMedia) {
            return false
        }

        val stem = name.substringBeforeLast('.')
        return stem.isNotEmpty() && stem.all { it in '0'..'9' }
    }

    private fun extensionFor(mimeType: String?): String =
        when (mimeType?.lowercase(Locale.US)) {
            "image/png" -> "png"
            "image/gif" -> "gif"
            "image/webp" -> "webp"
            "image/heic" -> "heic"
            "image/heif" -> "heif"
            "video/mp4" -> "mp4"
            "video/quicktime" -> "mov"
            "video/webm" -> "webm"
            "application/pdf" -> "pdf"
            "text/plain" -> "txt"
            else -> "jpg"
        }

    /** Replaces the chip with [id] in [map], leaving every other block's list untouched. */
    fun updateIn(
        map: Map<String, List<ComposerAttachment>>,
        blockId: String,
        id: String,
        transform: (ComposerAttachment) -> ComposerAttachment,
    ): Map<String, List<ComposerAttachment>> {
        val list = map[blockId] ?: return map
        val next = list.map { if (it.id == id) transform(it) else it }
        return map + (blockId to next)
    }

    fun removeFrom(
        map: Map<String, List<ComposerAttachment>>,
        blockId: String,
        id: String,
    ): Map<String, List<ComposerAttachment>> {
        val list = map[blockId] ?: return map
        val next = list.filterNot { it.id == id }
        return if (next.isEmpty()) map - blockId else map + (blockId to next)
    }

    /** After a successful send the finished chips have done their job; in-flight ones stay. */
    fun clearFinished(
        map: Map<String, List<ComposerAttachment>>,
        blockId: String,
    ): Map<String, List<ComposerAttachment>> {
        val list = map[blockId] ?: return map
        val next = list.filterNot { it.phase == AttachmentPhase.DONE }
        return if (next.isEmpty()) map - blockId else map + (blockId to next)
    }
}
