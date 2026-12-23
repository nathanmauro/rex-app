package dev.nathan.rex

import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.ProcessInfo
import dev.nathan.rex.model.ProcessNode
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.transport.DirectRexProtocol
import dev.nathan.rex.transport.KeepalivePolicy
import dev.nathan.rex.transport.RexDataStreamFramer
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.util.Base64
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DirectRexProtocolTest {
    @Test
    fun controlHelloIsSnakeCaseRev37AndStrictlyUnder512Bytes() {
        val hello = DirectRexProtocol.buildControlHello(reconnectToken = "tok_1234567890abcdef")
        val bytes = hello.toByteArray(StandardCharsets.UTF_8)
        assertTrue("hello must be < 512 B, was ${bytes.size}", bytes.size < 512)
        assertTrue(hello.contains("\"api_revision\":37"))
        assertTrue(hello.contains("\"reconnect_token\":\"tok_1234567890abcdef\""))
        assertTrue(hello.contains("\"type\":\"hello\""))
    }

    @Test
    fun binaryHelloResumeWelcomeAndRejectMatchExactByteLayout() {
        val ticket = ByteArray(16) { (it + 1).toByte() }
        val encodedTicket = Base64.getUrlEncoder().withoutPadding().encodeToString(ticket)
        assertArrayEquals(ticket, DirectRexProtocol.decodeBase64Url16(encodedTicket))

        val hello = DirectRexProtocol.encodeDataHello(ticket)
        assertEquals(17, hello.size)
        assertEquals(0x01.toByte(), hello[0])
        assertArrayEquals(ticket, hello.copyOfRange(1, 17))

        val resume = DirectRexProtocol.encodeDataResume(ticket, 0x01020304050607L)
        assertEquals(25, resume.size)
        assertEquals(0x02.toByte(), resume[0])
        assertArrayEquals(ticket, resume.copyOfRange(1, 17))
        val parsedOffset = ByteBuffer.wrap(resume, 17, 8).order(ByteOrder.LITTLE_ENDIAN).long
        assertEquals(0x01020304050607L, parsedOffset)

        // Unsigned 64-bit nonce > Long.MAX_VALUE to verify true ULong handling!
        val bigNonce = 12_345_678_901_234_567_890UL
        val welcomeBytes =
            ByteBuffer.allocate(32)
                .order(ByteOrder.LITTLE_ENDIAN)
                .put(0x81.toByte())
                .put(ticket)
                .put(0)
                .put(0)
                .put(0)
                .putInt(60_000)
                .putLong(bigNonce.toLong())
                .array()
        val welcome = DirectRexProtocol.decodeDataWelcome(welcomeBytes)
        assertArrayEquals(ticket, welcome.reconnectToken)
        assertEquals(60_000L, welcome.resumeTtlMs)
        assertEquals(bigNonce, welcome.channelNonce)

        val reject = DirectRexProtocol.decodeDataReject(byteArrayOf(0x82.toByte(), 0x03))
        assertEquals(DirectRexProtocol.REJECT_CLOSED_OR_UNDERCOUNT, reject.reason)
        assertEquals("closed_or_undercount", reject.describe())
    }

    @Test(expected = IllegalArgumentException::class)
    fun welcomeRejectsZeroChannelNonce() {
        val zeroNonce = ByteArray(32)
        zeroNonce[0] = 0x81.toByte()
        DirectRexProtocol.decodeDataWelcome(zeroNonce)
    }

    @Test
    fun framerSkipsGhostsnpSnapshotValidatesApcNoncesAndCountsEveryByte() {
        val nonce = 18_446_744_073_709_551_001UL
        val framer = RexDataStreamFramer(channelNonce = nonce, expectInitialSnapshotCheck = true)

        val stream = ByteArrayOutputStream()
        // 1. GHOSTSNP binary header + noisy binary bytes (including bogus ESC _ inside snapshot!).
        stream.write("GHOSTSNP".toByteArray(StandardCharsets.US_ASCII))
        stream.write(byteArrayOf(0x00, 0xFF.toByte(), 0x1B, 0x5F, 0x42, 0x43, 0x1B, 0x5C, 0x7F))
        // 2. Forged resize APC with WRONG nonce inside snapshot — must be ignored!
        stream.write(
            "\u001b_rex1;99999;{\"type\":\"resize\",\"cols\":10,\"rows\":5}\u001b\\".toByteArray(),
        )
        // 3. Genuine nonce-authenticated resize APC closing GHOSTSNP skip phase.
        stream.write(
            "\u001b_rex1;$nonce;{\"type\":\"resize\",\"cols\":120,\"rows\":40}\u001b\\"
                .toByteArray(),
        )
        // 4. Real live PTY VT bytes interleaved with a forged child_exited APC and a valid one.
        stream.write("\u001b[32mhello \u001b[0m".toByteArray())
        stream.write("\u001b_rex1;42;{\"type\":\"child_exited\",\"code\":99}\u001b\\".toByteArray())
        stream.write("world".toByteArray())
        stream.write(
            "\u001b_rex1;$nonce;{\"type\":\"child_exited\",\"code\":0}\u001b\\".toByteArray(),
        )

        val allBytes = stream.toByteArray()
        val vtAccum = ByteArrayOutputStream()
        val validApcs = ArrayList<RexDataStreamFramer.ApcMessage>()
        var dropped = 0
        var skippedTriggers = 0

        // Feed in tiny 5-byte chunks to stress every chunk-boundary transition.
        var pos = 0
        while (pos < allBytes.size) {
            val end = minOf(pos + 5, allBytes.size)
            val out = framer.feed(allBytes.copyOfRange(pos, end))
            vtAccum.write(out.vtBytes)
            validApcs.addAll(out.apcMessages)
            dropped += out.droppedInvalidApcCount
            if (out.snapshotSkippedJustNow) skippedTriggers++
            pos = end
        }

        // Exact cumulative raw byte count matches EVERY byte (GHOSTSNP + APCs + VT) for RESUME!
        assertEquals(allBytes.size.toLong(), framer.bytesConsumed)
        assertTrue(framer.snapshotSkipped)
        assertEquals(1, skippedTriggers)

        // Zero GHOSTSNP or APC bytes leaked into VT output!
        assertEquals(
            "\u001b[32mhello \u001b[0mworld",
            vtAccum.toString(StandardCharsets.UTF_8.name()),
        )

        // Only the 2 genuine nonce-authenticated APCs survived; forged ones dropped.
        assertEquals(listOf("resize", "child_exited"), validApcs.map { it.type })
        assertEquals("0", validApcs[1].payload["code"].toString())
        assertTrue("Expected invalid APCs to be dropped, got $dropped", dropped >= 2)
    }

    @Test
    fun parsesSnakeCaseOscProgramStatusFromDirectRex() {
        val raw =
            """
            {
              "records": [
                {"id":"stale-1","state":"working","app":"claude-code","owner":{"pid":111,"name":"node"},"updated_at":"2026-12-08T01:00:00Z"},
                {"id":null,"state":"idle","app":"claude-code","owner":{"pid":222,"name":"claude"},"updated_at":"2026-12-08T02:00:00Z"},
                {"id":"child-2","state":"blocked","kind":"permission","app":"claude-code","owner":{"pid":222,"name":"claude"},"message":"Run cargo test","updated_at":"2026-12-08T02:00:05Z"}
              ]
            }
            """
                .trimIndent()
        val parsed =
            DirectRexProtocol.parseOscProgramStatus(RexJson.parseToJsonElement(raw).jsonObject)
        val proc =
            ProcessInfo(foreground = ProcessNode(pid = 222, name = "claude", argv0 = "claude"))
        val norm = PulseRules.normalizeOscRecords(parsed, proc)
        assertEquals(BlockState.BLOCKED, norm.effectiveState)
        assertTrue(norm.elevatedChildStatus)
        assertEquals(1, norm.records.count { it.stale })
    }

    @Test
    fun keepalivePolicyBackoffBoundsAndFrozenTimerGuard() {
        for (attempt in 0..12) {
            val ms = KeepalivePolicy.nextBackoffMs(attempt)
            assertTrue("Backoff $ms below 500", ms >= KeepalivePolicy.BACKOFF_MIN_MS)
            assertTrue("Backoff $ms above 10000", ms <= KeepalivePolicy.BACKOFF_MAX_MS)
        }
        assertFalse(KeepalivePolicy.isTimerFrozen(expectedAtMs = 10_000L, actualAtMs = 11_900L))
        assertTrue(KeepalivePolicy.isTimerFrozen(expectedAtMs = 10_000L, actualAtMs = 12_500L))
    }

    @Test
    fun extractsLiveRev37ServerVersionAndLayerLayoutLeaves() {
        val v1 = RexJson.parseToJsonElement("""{"rex_version":"1.0.2-preview.2"}""").jsonObject
        val v2 = RexJson.parseToJsonElement("""{"version":"1.0.1"}""").jsonObject
        assertEquals("1.0.2-preview.2", DirectRexProtocol.extractServerVersion(v1))
        assertEquals("1.0.1", DirectRexProtocol.extractServerVersion(v2))

        val layout =
            RexJson.parseToJsonElement(
                """
                {
                  "kind": "split",
                  "first": {"block_id": "block:019af8a0-2001-7000-8000-000000000001", "rect": {"x":0,"y":0,"w":0.5,"h":1}},
                  "second": {
                    "children": [
                      {"block_id": "block:019af8a0-2002-7000-8000-000000000002", "rect": {"x":0.5,"y":0,"w":0.5,"h":0.5}},
                      {"block_id": "block:019af8a0-2003-7000-8000-000000000003", "rect": {"x":0.5,"y":0.5,"w":0.5,"h":0.5}}
                    ]
                  }
                }
                """
                    .trimIndent(),
            )
        val leaves = DirectRexProtocol.extractLayoutLeaves(layout)
        assertEquals(3, leaves.size)
        assertEquals(
            "block:019af8a0-2003-7000-8000-000000000003",
            leaves[2]["block_id"].toString().trim('"'),
        )
    }
}
