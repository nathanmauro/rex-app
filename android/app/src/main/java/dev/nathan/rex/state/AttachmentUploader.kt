package dev.nathan.rex.state

import android.content.ContentResolver
import android.net.Uri
import android.os.SystemClock
import android.provider.OpenableColumns
import androidx.core.net.toUri
import dev.nathan.rex.transport.RexTransport
import dev.nathan.rex.transport.UploadSource
import dev.nathan.rex.transport.UploadTooLargeException
import dev.nathan.rex.transport.exceedsUploadLimit
import dev.nathan.rex.transport.isRetryableUploadFailure
import dev.nathan.rex.transport.uploadFailureReason
import java.io.FileNotFoundException
import java.time.LocalDateTime
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Owns composer attachments for every block: resolves picked URIs, uploads them one at a time, and
 * reports each finished path through [onUploaded]. Kept out of `RexUiState` so per-chunk progress
 * recomposes the chip row only, never the app root.
 */
class AttachmentUploader(
    private val scope: CoroutineScope,
    private val resolver: ContentResolver,
    private val transportProvider: () -> RexTransport,
    /** Places the uploaded path and returns where it went, which the chip then says. */
    private val onUploaded:
        (blockId: String, remotePath: String, target: AttachmentTarget) -> AttachmentTarget,
) {
    private val _attachments = MutableStateFlow<Map<String, List<ComposerAttachment>>>(emptyMap())
    val attachments: StateFlow<Map<String, List<ComposerAttachment>>> = _attachments.asStateFlow()

    // FIFO and sequential: one upload at a time keeps the radio and the Mac-side copy calm.
    private val uploadLock = Mutex()
    private val jobs = ConcurrentHashMap<String, Job>()

    fun attach(blockId: String, uris: List<Uri>, target: AttachmentTarget) {
        if (uris.isEmpty()) {
            return
        }

        scope.launch {
            val picked =
                withContext(Dispatchers.IO) {
                    uris.map { describe(blockId, it).copy(target = target) }
                }
            _attachments.update { cur -> cur + (blockId to cur[blockId].orEmpty() + picked) }

            picked.filter { it.phase == AttachmentPhase.QUEUED }.forEach(::enqueue)
        }
    }

    fun retry(blockId: String, id: String) {
        val chip = find(blockId, id) ?: return
        if (chip.phase != AttachmentPhase.FAILED || !chip.retryable) {
            return
        }

        val reset =
            chip.copy(
                phase = AttachmentPhase.QUEUED,
                bytesSent = 0L,
                error = null,
                retryable = true,
            )
        replace(reset)
        enqueue(reset)
    }

    /** Cancels an in-flight upload; returns the removed chip so the caller can tidy the draft. */
    fun remove(blockId: String, id: String): ComposerAttachment? {
        val chip = find(blockId, id) ?: return null
        jobs.remove(id)?.cancel()
        _attachments.update { ComposerAttachments.removeFrom(it, blockId, id) }
        return chip
    }

    fun clearFinished(blockId: String) {
        _attachments.update { ComposerAttachments.clearFinished(it, blockId) }
    }

    private fun enqueue(chip: ComposerAttachment) {
        val job = scope.launch { uploadLock.withLock { upload(chip) } }
        jobs[chip.id] = job
        job.invokeOnCompletion { jobs.remove(chip.id, job) }
    }

    private suspend fun upload(chip: ComposerAttachment) {
        // Removed while it waited its turn.
        if (find(chip.blockId, chip.id) == null) {
            return
        }

        update(chip) { it.copy(phase = AttachmentPhase.UPLOADING, bytesSent = 0L) }

        val source = uploadSourceFor(chip)
        val result =
            transportProvider().uploadBlockFile(chip.blockId, source, throttledProgress(chip))

        result
            .onSuccess { reply ->
                val landed = onUploaded(chip.blockId, reply.path, chip.target)

                update(chip) {
                    it.copy(
                        phase = AttachmentPhase.DONE,
                        // The Mac may have sanitized or de-duplicated the name; show its version.
                        displayName = reply.name.ifBlank { it.displayName },
                        bytesSent = reply.bytes.takeIf { b -> b > 0L } ?: it.bytesSent,
                        remotePath = reply.path,
                        target = landed,
                    )
                }
            }
            .onFailure { err ->
                update(chip) {
                    it.copy(
                        phase = AttachmentPhase.FAILED,
                        error = uploadFailureReason(err),
                        retryable = isRetryableUploadFailure(err),
                    )
                }
            }
    }

    private fun uploadSourceFor(chip: ComposerAttachment): UploadSource {
        val uri = chip.uri.toUri()
        return UploadSource(
            name = chip.displayName,
            mimeType = chip.mimeType,
            sizeBytes = chip.sizeBytes,
        ) {
            resolver.openInputStream(uri) ?: throw FileNotFoundException("No stream for $uri")
        }
    }

    /** Progress arrives per 64 KiB chunk on OkHttp's thread; publish at most every 100 ms. */
    private fun throttledProgress(chip: ComposerAttachment): (Long) -> Unit {
        var lastEmitMs = 0L
        return { sent ->
            val now = SystemClock.elapsedRealtime()
            if (now - lastEmitMs >= PROGRESS_EMIT_INTERVAL_MS) {
                lastEmitMs = now
                update(chip) { it.copy(bytesSent = sent) }
            }
        }
    }

    /** Runs on IO: provider queries can block on cloud-backed documents. */
    private fun describe(blockId: String, uri: Uri): ComposerAttachment {
        val mimeType = runCatching { resolver.getType(uri) }.getOrNull() ?: OCTET_STREAM
        val (providerName, size) = queryNameAndSize(uri)
        val name =
            ComposerAttachments.displayNameOrFallback(providerName, mimeType, LocalDateTime.now())

        val chip =
            ComposerAttachment(
                id = UUID.randomUUID().toString(),
                blockId = blockId,
                uri = uri.toString(),
                displayName = name,
                mimeType = mimeType,
                sizeBytes = size,
            )
        if (!exceedsUploadLimit(size)) {
            return chip
        }

        val tooLarge = UploadTooLargeException(size ?: 0L)
        return chip.copy(
            phase = AttachmentPhase.FAILED,
            error = uploadFailureReason(tooLarge),
            retryable = false,
        )
    }

    private fun queryNameAndSize(uri: Uri): Pair<String?, Long?> {
        val projection = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return runCatching {
            resolver.query(uri, projection, null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) {
                    return@use null to null
                }

                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                val name =
                    if (nameIndex >= 0 && !cursor.isNull(nameIndex)) {
                        cursor.getString(nameIndex)
                    } else {
                        null
                    }
                val size =
                    if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) {
                        cursor.getLong(sizeIndex)
                    } else {
                        null
                    }
                name to size
            }
        }
            .getOrNull() ?: (null to null)
    }

    private fun find(blockId: String, id: String): ComposerAttachment? =
        _attachments.value[blockId]?.firstOrNull { it.id == id }

    private fun replace(chip: ComposerAttachment) {
        update(chip) { chip }
    }

    private fun update(
        chip: ComposerAttachment,
        transform: (ComposerAttachment) -> ComposerAttachment,
    ) {
        _attachments.update { ComposerAttachments.updateIn(it, chip.blockId, chip.id, transform) }
    }

    private companion object {
        const val PROGRESS_EMIT_INTERVAL_MS = 100L
        const val OCTET_STREAM = "application/octet-stream"
    }
}
