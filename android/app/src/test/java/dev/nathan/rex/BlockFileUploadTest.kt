package dev.nathan.rex

import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.transport.BLOCK_FILES_CAPABILITY
import dev.nathan.rex.transport.BridgeTransport
import dev.nathan.rex.transport.DemoOfflineTransport
import dev.nathan.rex.transport.MAX_UPLOAD_BYTES
import dev.nathan.rex.transport.StreamingUploadBody
import dev.nathan.rex.transport.UploadSource
import dev.nathan.rex.transport.UploadSourceUnreadableException
import dev.nathan.rex.transport.UploadTooLargeException
import dev.nathan.rex.transport.blockFilesUrl
import dev.nathan.rex.transport.bridgeApiError
import dev.nathan.rex.transport.buildBlockFileRequest
import dev.nathan.rex.transport.decodeBlockFileResponse
import dev.nathan.rex.transport.exceedsUploadLimit
import dev.nathan.rex.transport.formatBytes
import dev.nathan.rex.transport.isRetryableUploadFailure
import dev.nathan.rex.transport.uploadFailureReason
import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import okio.blackholeSink
import okio.buffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class BlockFileUploadTest {
    private val base = "http://bridge.test:7460"

    private val okReply =
        """
        {"ok":true,"blockId":"herdr:t3d0","name":"IMG_0012.png","bytes":5,
         "path":"/Users/dev/.local/state/herdr-core/default/files/t3d0/IMG_0012.png",
         "futureField":42}
        """
            .trimIndent()

    private fun bytesSource(
        bytes: ByteArray,
        name: String = "IMG_0012.png",
        mime: String = "image/png",
        size: Long? = bytes.size.toLong(),
        opens: AtomicInteger = AtomicInteger(),
    ): UploadSource =
        UploadSource(name = name, mimeType = mime, sizeBytes = size) {
            opens.incrementAndGet()
            ByteArrayInputStream(bytes)
        }

    /** Endless zeros without allocating them, for limit tests. */
    private class ZeroStream(private val limit: Long) : InputStream() {
        private var served = 0L

        override fun read(): Int {
            if (served >= limit) {
                return -1
            }
            served++
            return 0
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (served >= limit) {
                return -1
            }
            val n = minOf(len.toLong(), limit - served).toInt()
            b.fill(0, off, off + n)
            served += n
            return n
        }
    }

    // Request building.

    @Test
    fun urlEncodesBlockIdLikeSendAndNameWithPercentTwenty() {
        val url = blockFilesUrl("$base/", "herdr:t3d0", "IMG 0012.png")

        assertEquals("$base/api/blocks/herdr%3At3d0/files?name=IMG%200012.png", url)
    }

    @Test
    fun urlEncodesUnicodeSlashesPlusAndAmpersand() {
        val name = "café 日本/../a+b&c=d\\e.txt"
        val url = blockFilesUrl(base, "herdr:t3d0", name)

        val expectedName = "caf%C3%A9%20%E6%97%A5%E6%9C%AC%2F..%2Fa%2Bb%26c%3Dd%5Ce.txt"
        assertEquals("$base/api/blocks/herdr%3At3d0/files?name=$expectedName", url)
        assertFalse(url.substringAfter("?").contains('+'))
    }

    @Test
    fun okHttpRoundTripsTheNameAndKeepsTheEncodedPath() {
        val name = "screen shot 2026/12/10 ✓.png"
        val request = buildBlockFileRequest(base, "herdr:t3d0", bytesSource(ByteArray(3), name)) {}

        assertEquals("POST", request.method)
        assertEquals("/api/blocks/herdr%3At3d0/files", request.url.encodedPath)
        assertEquals(name, request.url.queryParameter("name"))
    }

    @Test
    fun requestCarriesMimeTypeAndKnownLength() {
        val request = buildBlockFileRequest(base, "b1", bytesSource(ByteArray(5))) {}

        assertEquals("image/png", request.header("Content-Type"))
        assertEquals("image/png".toMediaType(), request.body!!.contentType())
        assertEquals(5L, request.body!!.contentLength())
    }

    @Test
    fun unknownOrGarbageMimeFallsBackToOctetStreamAndUnknownSizeIsChunked() {
        val garbage = bytesSource(ByteArray(2), mime = "not a mime", size = null)
        val blank = bytesSource(ByteArray(2), mime = " ", size = 0L)

        val first = buildBlockFileRequest(base, "b1", garbage) {}
        val second = buildBlockFileRequest(base, "b1", blank) {}

        assertEquals("application/octet-stream", first.header("Content-Type"))
        assertEquals("application/octet-stream", second.header("Content-Type"))
        assertEquals(-1L, first.body!!.contentLength())
        assertEquals(-1L, second.body!!.contentLength())
    }

    // Streaming body.

    @Test
    fun bodyStreamsBytesAndReportsMonotonicProgress() {
        val payload = ByteArray(200_000) { (it % 251).toByte() }
        val progress = CopyOnWriteArrayList<Long>()
        val body = StreamingUploadBody(bytesSource(payload)) { progress += it }

        val sink = Buffer()
        body.writeTo(sink)

        assertArrayEquals(payload, sink.readByteArray())
        assertEquals(0L, progress.first())
        assertEquals(payload.size.toLong(), progress.last())
        assertEquals(progress.sorted(), progress.toList())
        assertTrue("several chunks expected", progress.size >= 4)
    }

    @Test
    fun streamPastTheLimitFailsOnceAndARetryDoesNotReread() {
        val opens = AtomicInteger()
        val source =
            UploadSource("big.bin", "application/octet-stream", sizeBytes = null) {
                opens.incrementAndGet()
                ZeroStream(MAX_UPLOAD_BYTES + 1)
            }
        val body = StreamingUploadBody(source) {}

        val first = runCatching { body.writeTo(blackholeSink().buffer()) }.exceptionOrNull()
        val second = runCatching { body.writeTo(blackholeSink().buffer()) }.exceptionOrNull()

        assertTrue(first is UploadTooLargeException)
        assertSame(first, second)
        assertEquals(1, opens.get())
    }

    @Test
    fun providerFailuresSurfaceAsIoExceptions() {
        val denied = UploadSource("x.png", "image/png", 4L) { throw SecurityException("revoked") }
        val body = StreamingUploadBody(denied) {}

        val error = runCatching { body.writeTo(Buffer()) }.exceptionOrNull()

        assertTrue(error is UploadSourceUnreadableException)
        assertEquals("Can't read the file", uploadFailureReason(error!!))
    }

    @Test
    fun preflightLimitIsInclusiveOfExactly64Mib() {
        assertFalse(exceedsUploadLimit(null))
        assertFalse(exceedsUploadLimit(MAX_UPLOAD_BYTES))
        assertTrue(exceedsUploadLimit(MAX_UPLOAD_BYTES + 1))
        assertEquals("64 MB", formatBytes(MAX_UPLOAD_BYTES))
    }

    // Response decoding and error mapping.

    @Test
    fun decodesTheContractReplyAndIgnoresUnknownFields() {
        val reply = decodeBlockFileResponse(okReply)

        assertTrue(reply.ok)
        assertEquals("herdr:t3d0", reply.blockId)
        assertEquals("IMG_0012.png", reply.name)
        assertEquals(5L, reply.bytes)
        assertEquals(
            "/Users/dev/.local/state/herdr-core/default/files/t3d0/IMG_0012.png",
            reply.path,
        )
    }

    @Test
    fun mapsBridgeErrorEnvelopes() {
        fun envelope(code: String, message: String) =
            """{"ok":false,"error":{"code":"$code","message":"$message","retryable":false}}"""

        val tooLarge = bridgeApiError(413, envelope("payload_too_large", "Body over 64 MiB."))
        val missing = bridgeApiError(404, envelope("not_found", "No block herdr:t9."))
        val macFailed = bridgeApiError(502, envelope("rex_unavailable", "copy failed"))
        val invalid = bridgeApiError(400, envelope("invalid_request", "name is required"))

        assertEquals("payload_too_large", tooLarge.code)
        assertEquals("Too large (max 64 MB)", uploadFailureReason(tooLarge))
        assertFalse(isRetryableUploadFailure(tooLarge))

        assertEquals("Session not found", uploadFailureReason(missing))
        assertTrue(isRetryableUploadFailure(missing))

        assertEquals("Mac couldn't save it", uploadFailureReason(macFailed))
        assertEquals("name is required", uploadFailureReason(invalid))
    }

    @Test
    fun bareHttpErrorsStillMap() {
        val proxy413 = bridgeApiError(413, "<html>Request Entity Too Large</html>")
        val gateway = bridgeApiError(503, "")

        assertEquals("http_413", proxy413.code)
        assertEquals("Too large (max 64 MB)", uploadFailureReason(proxy413))
        assertFalse(isRetryableUploadFailure(proxy413))
        assertTrue(gateway.retryable)
        assertEquals("HTTP 503", uploadFailureReason(gateway))
    }

    @Test
    fun networkFailuresMapToShortReasons() {
        assertEquals("Timed out", uploadFailureReason(SocketTimeoutException("write")))
        assertEquals("Network error", uploadFailureReason(ConnectException("refused")))
        assertTrue(isRetryableUploadFailure(ConnectException("refused")))
        assertFalse(isRetryableUploadFailure(UploadTooLargeException(MAX_UPLOAD_BYTES + 1)))
    }

    // End to end through OkHttp, with an interceptor standing in for the bridge (no sockets).

    private class FakeBridge(private val status: Int, private val reply: String) : Interceptor {
        val requests = CopyOnWriteArrayList<Request>()
        val bodies = CopyOnWriteArrayList<ByteArray>()

        override fun intercept(chain: Interceptor.Chain): Response {
            val request = chain.request()
            requests += request

            val sink = Buffer()
            request.body?.writeTo(sink)
            bodies += sink.readByteArray()

            return Response.Builder()
                .request(request)
                .protocol(Protocol.HTTP_1_1)
                .code(status)
                .message("fake")
                .body(reply.toResponseBody("application/json".toMediaType()))
                .build()
        }
    }

    private fun transportWith(bridge: FakeBridge): BridgeTransport {
        val client = OkHttpClient.Builder().addInterceptor(bridge).build()
        return BridgeTransport(base, client)
    }

    @Test
    fun uploadPostsRawBytesAndReturnsTheFinalPath() = runBlocking {
        val bridge = FakeBridge(200, okReply)
        val transport = transportWith(bridge)
        val payload = "hello".toByteArray()
        val progress = CopyOnWriteArrayList<Long>()

        val result =
            transport.uploadBlockFile("herdr:t3d0", bytesSource(payload)) { progress += it }

        val reply = result.getOrThrow()
        assertTrue(reply.path.endsWith("/t3d0/IMG_0012.png"))
        assertArrayEquals(payload, bridge.bodies.single())
        assertEquals("/api/blocks/herdr%3At3d0/files", bridge.requests.single().url.encodedPath)
        assertEquals(5L, progress.last())
    }

    @Test
    fun uploadErrorsComeBackAsRexApiExceptions() = runBlocking {
        val envelope = """{"ok":false,"error":{"code":"rex_unavailable","message":"copy failed"}}"""
        val transport = transportWith(FakeBridge(502, envelope))

        val error = transport.uploadBlockFile("b1", bytesSource(ByteArray(3))).exceptionOrNull()

        assertTrue(error is RexApiException)
        assertEquals("rex_unavailable", (error as RexApiException).code)
        assertEquals(502, error.httpStatus)
    }

    @Test
    fun knownOversizeFailsBeforeAnyRequest() = runBlocking {
        val bridge = FakeBridge(200, okReply)
        val transport = transportWith(bridge)
        val opens = AtomicInteger()
        val huge = bytesSource(ByteArray(1), size = MAX_UPLOAD_BYTES + 1, opens = opens)

        val error = transport.uploadBlockFile("b1", huge).exceptionOrNull()

        assertTrue(error is UploadTooLargeException)
        assertTrue(bridge.requests.isEmpty())
        assertEquals(0, opens.get())
    }

    // Capability gating.

    @Test
    fun healthCapabilityTurnsUploadsOnAndOff() = runBlocking {
        val withFiles = """{"ok":true,"capabilities":["history-tiers","$BLOCK_FILES_CAPABILITY"]}"""
        val without = """{"ok":true,"capabilities":["history-tiers"]}"""

        val upgraded = transportWith(FakeBridge(200, withFiles))
        upgraded.checkHealth().getOrThrow()
        assertTrue(upgraded.connectionStatus.value.blockFiles)

        val older = transportWith(FakeBridge(200, without))
        older.checkHealth().getOrThrow()
        assertFalse(older.connectionStatus.value.blockFiles)
    }

    @Test
    fun welcomeCapabilityAlsoEnablesUploads() {
        val transport = BridgeTransport("http://127.0.0.1:9")
        assertFalse(transport.connectionStatus.value.blockFiles)

        transport.ingestTextFrame(
            """{"t":"welcome","capabilities":["$BLOCK_FILES_CAPABILITY"]}""",
        )

        assertTrue(transport.connectionStatus.value.blockFiles)
    }

    // Demo mode.

    private fun fixture(name: String): String {
        val candidates =
            listOf(
                File("../../shared/fixtures/$name"),
                File("../shared/fixtures/$name"),
                File("shared/fixtures/$name"),
            )
        val file = candidates.firstOrNull { it.exists() } ?: error("Missing fixture $name")
        return file.readText()
    }

    @Test
    fun demoFakesTheUploadAndAdvertisesTheCapability() = runTest {
        val demo =
            DemoOfflineTransport(
                stateJson = fixture("demo-state.json"),
                transcriptsJson = fixture("demo-transcripts.json"),
                screensJson = fixture("demo-screens.json"),
                diffsJson = fixture("demo-diffs.json"),
                actionsJson = fixture("demo-actions.json"),
                armingDelayEnabled = false,
            )
        val opens = AtomicInteger()
        val progress = CopyOnWriteArrayList<Long>()

        val reply =
            demo
                .uploadBlockFile("b1", bytesSource(ByteArray(600), "notes.txt", opens = opens)) {
                    progress += it
                }
                .getOrThrow()

        assertEquals("/demo/files/notes.txt", reply.path)
        assertEquals(600L, progress.last())
        assertEquals(0, opens.get())
        assertTrue(BLOCK_FILES_CAPABILITY in demo.checkHealth().getOrThrow().capabilities)
    }
}
