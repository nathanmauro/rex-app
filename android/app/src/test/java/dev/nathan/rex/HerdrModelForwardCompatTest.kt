package dev.nathan.rex

import dev.nathan.rex.model.BackendFilter
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.HealthResponse
import dev.nathan.rex.model.HostInfo
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.state.DeepLinkRouter
import dev.nathan.rex.transport.BridgeTransport
import dev.nathan.rex.transport.TerminalSink
import dev.nathan.rex.transport.TerminalStreamEvent
import java.io.File
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Additive Herdr wire fields decode on this APK, and pre-Herdr payloads still decode. */
class HerdrModelForwardCompatTest {
    private val localBlock =
        """
        {"blockId":"herdr:t7","sessionId":"herdr-space:sp1","windowId":"herdr-win:tab3",
         "title":"⠋ codex","agent":"codex","state":"working","updatedAt":"2026-12-09T05:00:00Z",
         "backend":"herdr","remoteHost":null,"herdrTerminalId":"t7","herdrSpaceId":"sp1",
         "herdrTabId":"tab3","supportsGuestTyping":true,"supportsResize":false,
         "someFutureField":{"nested":[1,2,3]}}
        """

    private val remoteBlock =
        """
        {"blockId":"herdr:m2~t7","sessionId":"herdr-space:~fleet~m2","windowId":"herdr-win:~m2~t7",
         "agent":"claude","state":"blocked","backend":"herdr","remoteHost":"m2",
         "herdrTerminalId":"m2/t7","supportsGuestTyping":false}
        """

    @Test
    fun decodesLocalAndRemoteHerdrBlocks() {
        val local = RexJson.decodeFromString<BlockSummary>(localBlock)
        assertTrue(local.isHerdr)
        assertEquals("HRD", local.sourceBadge)
        assertEquals("t7", local.herdrTerminalId)
        assertEquals("sp1", local.herdrSpaceId)
        assertEquals("tab3", local.herdrTabId)
        assertEquals(true, local.supportsGuestTyping)
        assertEquals(false, local.supportsResize)
        assertNull(local.remoteHost)

        val remote = RexJson.decodeFromString<BlockSummary>(remoteBlock)
        assertEquals("herdr:m2~t7", remote.blockId)
        assertEquals("m2", remote.remoteHost)
        assertEquals("m2·HRD", remote.sourceBadge)
        // The raw address may hold '/', the id never does.
        assertEquals("m2/t7", remote.herdrTerminalId)
        assertFalse(remote.blockId.contains('/'))
        assertEquals(BlockState.BLOCKED, remote.state)

        assertTrue(BackendFilter.HERDR.matches(remote))
        assertFalse(BackendFilter.REX.matches(remote))
    }

    @Test
    fun remoteIdSurvivesPathEncodingAndDeepLinks() {
        val id = "herdr:m2~t7"
        val encoded = URLEncoder.encode(id, StandardCharsets.UTF_8.name()).replace("+", "%20")
        assertFalse(encoded.contains('/'))
        assertEquals(id, URLDecoder.decode(encoded, StandardCharsets.UTF_8.name()))
        val cmd = DeepLinkRouter.parseUri("rexapp://session/$encoded?tab=terminal")
        assertEquals(id, cmd?.blockId)
    }

    @Test
    fun preHerdrPayloadsDecodeWithNullDefaultsAndUnknownBackendStaysAString() {
        val legacy =
            RexJson.decodeFromString<BlockSummary>(
                """{"blockId":"block:1","sessionId":"session:1","windowId":"window:1"}""",
            )
        assertNull(legacy.backend)
        assertNull(legacy.supportsResize)
        assertFalse(legacy.isHerdr)
        assertEquals("REX", legacy.sourceBadge)

        val other =
            RexJson.decodeFromString<BlockSummary>(
                """{"blockId":"z:1","sessionId":"s","windowId":"w","backend":"zellij"}""",
            )
        assertEquals("zellij", other.backend)
        assertFalse(other.isHerdr)
    }

    @Test
    fun decodesSessionHostHealthAndSnapshotAdditions() {
        val session =
            RexJson.decodeFromString<SessionGroup>(
                """{"sessionId":"herdr-space:~fleet~m2","label":"m2","backend":"herdr",
                   "remoteHost":"m2","windows":[]}""",
            )
        assertTrue(session.isHerdr)
        assertEquals("m2", session.remoteHost)

        val host =
            RexJson.decodeFromString<HostInfo>(
                """{"hostName":"my-mac","herdrConnected":true,"herdrVersion":"0.9.2"}""",
            )
        assertEquals(true, host.herdrConnected)
        assertEquals("0.9.2", host.herdrVersion)
        assertNull(RexJson.decodeFromString<HostInfo>("""{"hostName":"x"}""").herdrConnected)

        val health =
            RexJson.decodeFromString<HealthResponse>(
                """{"ok":true,"capabilities":["herdr-backend","follow-focus","history-tiers"],
                   "herdrConnected":true}""",
            )
        assertTrue(BridgeTransport.HISTORY_TIERS_CAPABILITY in health.capabilities)

        val snap =
            RexJson.decodeFromString<StateSnapshot>(
                """{"revision":7,"host":{"herdrConnected":true},
                   "blocks":[$localBlock,$remoteBlock],
                   "activeFocus":{"seq":3,"updatedAt":"now","backend":"herdr",
                     "blockId":"herdr:t7","byBackend":{"rex":null,"herdr":"herdr:t7"}},
                   "unknownTopLevel":42}""",
            )
        assertEquals(2, snap.blocks.size)
        assertEquals("herdr:t7", snap.activeFocus?.byBackend?.herdr)
        assertEquals(3L, snap.activeFocus?.seq)
        assertNull(RexJson.decodeFromString<StateSnapshot>("{}").activeFocus)
    }

    @Test
    fun decodesTerminalReadyHistoryFieldsAndIgnoresUnknownFrames() {
        val ready =
            BridgeTransport.decodeTerminalReady(
                RexJson.parseToJsonElement(
                        """{"t":"terminal_ready","blockId":"herdr:m2~t7","streamId":4,"cols":120,
                           "rows":40,"historyLines":200,"hasMoreHistory":true,"reset":false}""",
                    )
                    .jsonObject,
            )!!
        assertEquals(200, ready.historyLines)
        assertEquals(true, ready.hasMoreHistory)
        assertFalse(ready.reset)

        val old =
            BridgeTransport.decodeTerminalReady(
                RexJson.parseToJsonElement("""{"blockId":"block:1","streamId":1}""").jsonObject,
            )!!
        assertNull(old.historyLines)
        assertNull(old.hasMoreHistory)
        assertTrue(old.reset)

        // Route frames through a live transport (no socket): unknown types are ignored, VT
        // bytes reach only the registered stream, in order, and Ready carries the new fields.
        val transport = BridgeTransport("http://127.0.0.1:9")
        val received = mutableListOf<String>()
        val sink =
            object : TerminalSink {
                override fun onTerminalBytes(bytes: ByteArray, offset: Int, length: Int) {
                    received += "bytes:" + String(bytes, offset, length, StandardCharsets.UTF_8)
                }

                override fun onTerminalControl(event: TerminalStreamEvent) {
                    received +=
                        "control:" +
                            event::class.simpleName +
                            ((event as? TerminalStreamEvent.Ready)?.hasMoreHistory?.let { ":$it" }
                                ?: "")
                }
            }
        transport.subscribeTerminal(
            blockId = "herdr:m2~t7",
            streamId = 4,
            history = 200,
            sink = sink,
        )
        transport.ingestTextFrame("""{"t":"focus_changed","activeFocus":{"seq":9}}""")
        transport.ingestTextFrame("""{"t":"some_future_frame","x":1}""")
        transport.ingestTextFrame(
            """{"t":"terminal_ready","blockId":"herdr:m2~t7","streamId":4,"hasMoreHistory":true}""",
        )
        transport.ingestBinaryFrame(byteArrayOf(0x01, 4) + "seed".toByteArray())
        transport.ingestBinaryFrame(byteArrayOf(0x01, 5) + "other stream".toByteArray())
        transport.ingestBinaryFrame(byteArrayOf(0x01, 4) + " more".toByteArray())
        assertEquals(listOf("control:Ready:true", "bytes:seed", "bytes: more"), received)

        transport.unsubscribeTerminal("herdr:m2~t7", 4)
        transport.ingestBinaryFrame(byteArrayOf(0x01, 4) + "late".toByteArray())
        assertEquals(3, received.size)
    }

    @Test
    fun decodesCanonicalSharedHerdrStateFixture() {
        val candidates =
            listOf(
                File("../../shared/fixtures/herdr-state.json"),
                File("../shared/fixtures/herdr-state.json"),
                File("shared/fixtures/herdr-state.json"),
            )
        val fixture = candidates.firstOrNull { it.isFile }
        assertTrue(
            "shared/fixtures/herdr-state.json not found from ${File(".").absolutePath}",
            fixture != null,
        )
        val snap =
            RexJson.decodeFromString<StateSnapshot>(fixture!!.readText(StandardCharsets.UTF_8))
        assertEquals("rex-bridge.v1", snap.protocolVersion)
        assertEquals(true, snap.host.herdrConnected)
        assertEquals("herdr:t7", snap.activeFocus?.blockId)
        assertEquals(3, snap.blocks.size)
        assertTrue(snap.blocks.any { !it.isHerdr })
        assertTrue(snap.blocks.any { it.isHerdr && it.remoteHost == null })
        assertTrue(snap.blocks.any { it.isHerdr && it.remoteHost != null })
        assertTrue(snap.blocks.none { it.blockId.contains('/') })
    }
}
