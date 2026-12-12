package dev.nathan.rex.transport

import dev.nathan.rex.model.ApiErrorEnvelope
import dev.nathan.rex.model.BlockFileUploadResponse
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.RexJson
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.net.ProtocolException
import java.net.SocketTimeoutException
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.Locale
import kotlinx.serialization.json.JsonPrimitive
import okhttp3.MediaType
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.Request
import okhttp3.RequestBody
import okio.BufferedSink

/** Capability string a bridge lists in `/api/health` when it accepts block file uploads. */
const val BLOCK_FILES_CAPABILITY = "block-files"

/** Bridge-side body limit for one upload (64 MiB). */
const val MAX_UPLOAD_BYTES: Long = 64L * 1024L * 1024L

private const val OCTET_STREAM = "application/octet-stream"
private const val COPY_BUFFER_BYTES = 64 * 1024

/**
 * One file to upload. [open] is called once per HTTP attempt so the bytes stream straight from the
 * provider; nothing is buffered whole in memory.
 */
class UploadSource(
    val name: String,
    val mimeType: String,
    /** Provider-reported size; null when the provider does not know it. */
    val sizeBytes: Long?,
    private val opener: () -> InputStream,
) {
    fun open(): InputStream = opener()
}

/** Raised locally once a stream passes [MAX_UPLOAD_BYTES]; never worth retrying. */
class UploadTooLargeException(val bytes: Long) :
    IOException("File is larger than ${formatBytes(MAX_UPLOAD_BYTES)}.")

/**
 * The provider would not open or read the file. Wrapped as an [IOException] because OkHttp rethrows
 * anything else on its dispatcher thread, which would crash the app.
 */
class UploadSourceUnreadableException(cause: Throwable) :
    IOException("Can't read the file: ${cause.message ?: cause.javaClass.simpleName}", cause)

/** `blockId` is percent-encoded like `/send`; `name` is percent-encoded with `%20` for spaces. */
fun blockFilesUrl(baseUrl: String, blockId: String, name: String): String {
    val base = baseUrl.trim().trimEnd('/')
    val block = percentEncode(blockId)
    val encodedName = percentEncode(name)
    return "$base/api/blocks/$block/files?name=$encodedName"
}

/** UTF-8 percent-encoding that never emits `+`, so path and query decoders agree on spaces. */
fun percentEncode(value: String): String =
    URLEncoder.encode(value, StandardCharsets.UTF_8.name()).replace("+", "%20")

fun uploadMediaType(mimeType: String?): MediaType =
    mimeType?.trim()?.takeIf { it.isNotEmpty() }?.toMediaTypeOrNull() ?: OCTET_STREAM.toMediaType()

fun buildBlockFileRequest(
    baseUrl: String,
    blockId: String,
    source: UploadSource,
    onProgress: (Long) -> Unit,
): Request {
    val body = StreamingUploadBody(source, onProgress)
    return Request.Builder()
        .url(blockFilesUrl(baseUrl, blockId, source.name))
        .header("Content-Type", body.contentType().toString())
        .post(body)
        .build()
}

/**
 * Copies the provider stream into the socket in 64 KiB chunks, reporting cumulative bytes. A local
 * failure is remembered so an OkHttp connection retry rethrows it without re-reading.
 */
class StreamingUploadBody(
    private val source: UploadSource,
    private val onProgress: (Long) -> Unit,
) : RequestBody() {
    private val mediaType = uploadMediaType(source.mimeType)

    @Volatile private var localFailure: IOException? = null

    override fun contentType(): MediaType = mediaType

    // A provider size of 0 is usually "unknown"; chunked encoding is safer than a wrong length.
    override fun contentLength(): Long = source.sizeBytes?.takeIf { it > 0L } ?: -1L

    override fun writeTo(sink: BufferedSink) {
        localFailure?.let { throw it }

        val input = openOrFail()
        input.use { stream ->
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            var total = 0L
            onProgress(0L)

            while (true) {
                val read = readOrFail(stream, buffer)
                if (read < 0) {
                    break
                }

                total += read
                if (total > MAX_UPLOAD_BYTES) {
                    throw remember(UploadTooLargeException(total))
                }

                sink.write(buffer, 0, read)
                onProgress(total)
            }
        }
    }

    private fun openOrFail(): InputStream =
        try {
            source.open()
        } catch (t: Throwable) {
            throw remember(UploadSourceUnreadableException(t))
        }

    private fun readOrFail(stream: InputStream, buffer: ByteArray): Int =
        try {
            stream.read(buffer)
        } catch (t: Throwable) {
            throw remember(UploadSourceUnreadableException(t))
        }

    private fun remember(error: IOException): IOException {
        localFailure = error
        return error
    }
}

/** Decodes the bridge's JSON error envelope; falls back to `http_<status>` for bare replies. */
fun bridgeApiError(httpStatus: Int, raw: String): RexApiException {
    val envelope = runCatching { RexJson.decodeFromString<ApiErrorEnvelope>(raw) }.getOrNull()
    val code = envelope?.error?.code ?: "http_$httpStatus"
    val message = envelope?.error?.message?.takeIf { it.isNotBlank() } ?: "HTTP $httpStatus"
    val draftPreview = (envelope?.error?.details?.get("draftPreview") as? JsonPrimitive)?.content

    return RexApiException(
        httpStatus = httpStatus,
        code = code,
        message = message,
        retryable = envelope?.error?.retryable ?: (httpStatus >= 500),
        draftPreview = draftPreview,
    )
}

fun decodeBlockFileResponse(raw: String): BlockFileUploadResponse =
    RexJson.decodeFromString<BlockFileUploadResponse>(raw)

/** Local pre-flight: a known size over the limit fails before any byte leaves the phone. */
fun exceedsUploadLimit(sizeBytes: Long?): Boolean =
    sizeBytes != null && sizeBytes > MAX_UPLOAD_BYTES

/** Too-large fails the same way every time; everything else may succeed on a retry. */
fun isRetryableUploadFailure(error: Throwable): Boolean =
    when {
        error is UploadTooLargeException -> false
        error is RexApiException && isPayloadTooLarge(error) -> false
        else -> true
    }

/** Short chip text for a failed upload. */
fun uploadFailureReason(error: Throwable): String =
    when (error) {
        is UploadTooLargeException -> "Too large (max ${formatBytes(MAX_UPLOAD_BYTES)})"
        is UploadSourceUnreadableException -> "Can't read the file"
        is RexApiException -> apiFailureReason(error)
        is FileNotFoundException -> "Can't read the file"
        is SecurityException -> "Can't read the file"
        is SocketTimeoutException -> "Timed out"
        is ProtocolException -> "Upload interrupted"
        is UnsupportedOperationException -> error.message ?: "Uploads not supported"
        is IOException -> "Network error"
        else -> error.message?.takeIf { it.isNotBlank() } ?: "Upload failed"
    }

private fun apiFailureReason(error: RexApiException): String =
    when {
        isPayloadTooLarge(error) -> "Too large (max ${formatBytes(MAX_UPLOAD_BYTES)})"
        error.code == "not_found" || error.httpStatus == 404 -> "Session not found"
        error.code == "rex_unavailable" -> "Mac couldn't save it"
        error.code == "invalid_request" -> error.message.ifBlank { "Bridge rejected the file" }
        error.httpStatus == 403 -> "Not authorized"
        else -> error.message.ifBlank { "Upload failed" }
    }

private fun isPayloadTooLarge(error: RexApiException): Boolean =
    error.code == "payload_too_large" || error.httpStatus == 413

/** `812 B`, `4.2 KB`, `63.9 MB`: compact binary units for chips. */
fun formatBytes(bytes: Long): String {
    val kib = 1024.0
    val mib = kib * 1024.0
    return when {
        bytes < 1024L -> "$bytes B"
        bytes < 1024L * 1024L -> String.format(Locale.US, "%.1f KB", bytes / kib)
        else -> {
            val value = bytes / mib
            if (value % 1.0 == 0.0) {
                String.format(Locale.US, "%.0f MB", value)
            } else {
                String.format(Locale.US, "%.1f MB", value)
            }
        }
    }
}
