package dev.nathan.rex.transport

import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.OscStatusRecord
import dev.nathan.rex.model.PromptKind
import dev.nathan.rex.model.REX_API_REVISION
import dev.nathan.rex.model.RexJson
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.util.Base64
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Pure, unit-testable wire framing helpers for Direct Rex API revision 37 (`rex.control.v1` and
 * `rex.data.terminal.v1`, docs/protocol.md).
 */
object DirectRexProtocol {
    const val CONTROL_SUBPROTOCOL = "rex.control.v1"
    const val DATA_SUBPROTOCOL = "rex.data.terminal.v1"
    const val MAX_HELLO_BYTES = 512

    const val OPCODE_HELLO: Byte = 0x01
    const val OPCODE_RESUME: Byte = 0x02
    const val OPCODE_WELCOME: Byte = 0x81.toByte()
    const val OPCODE_REJECT: Byte = 0x82.toByte()

    const val HELLO_FRAME_SIZE = 17
    const val RESUME_FRAME_SIZE = 25
    const val WELCOME_FRAME_SIZE = 32
    const val REJECT_FRAME_SIZE = 2

    const val REJECT_BAD_TICKET: Byte = 0x01
    const val REJECT_DUPLICATE: Byte = 0x02
    const val REJECT_CLOSED_OR_UNDERCOUNT: Byte = 0x03
    const val REJECT_MALFORMED_OR_OVERCOUNT: Byte = 0x05
    const val REJECT_WRONG_SUBPROTOCOL: Byte = 0x07

    /** Ghostty binary snapshot prefix (`GHOSTSNP`). Must NEVER be fed into a VT parser. */
    val GHOSTSNP_MAGIC: ByteArray = "GHOSTSNP".toByteArray(StandardCharsets.US_ASCII)

    data class DataWelcome(
        val reconnectToken: ByteArray,
        val resumeTtlMs: Long,
        val channelNonce: ULong,
    ) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is DataWelcome) return false
            return reconnectToken.contentEquals(other.reconnectToken) &&
                resumeTtlMs == other.resumeTtlMs &&
                channelNonce == other.channelNonce
        }

        override fun hashCode(): Int {
            var h = reconnectToken.contentHashCode()
            h = 31 * h + resumeTtlMs.hashCode()
            h = 31 * h + channelNonce.hashCode()
            return h
        }
    }

    data class DataReject(val reason: Byte) {
        fun describe(): String =
            when (reason) {
                REJECT_BAD_TICKET -> "bad_or_expired_ticket"
                REJECT_DUPLICATE -> "duplicate_stream"
                REJECT_CLOSED_OR_UNDERCOUNT -> "closed_or_undercount"
                REJECT_MALFORMED_OR_OVERCOUNT -> "malformed_or_overcount"
                REJECT_WRONG_SUBPROTOCOL -> "wrong_subprotocol"
                else -> "reject_0x${(reason.toInt() and 0xFF).toString(16)}"
            }
    }

    /**
     * Uncompressed `< 512 B` snake_case control handshake for `rex.control.v1` rev 37. Keeping it
     * small ensures `reconnect_token` is never compressed over permessage-deflate.
     */
    fun buildControlHello(
        clientName: String = "rex-app",
        clientVersion: String = "0.1.0",
        reconnectToken: String? = null,
    ): String {
        val reconnectPart =
            if (!reconnectToken.isNullOrBlank()) {
                ""","reconnect_token":"${escapeJson(reconnectToken)}""""
            } else {
                ""
            }
        val json =
            """{"type":"hello","api_revision":$REX_API_REVISION,"client":{"kind":"app","platform":"other","name":"${escapeJson(clientName)}","version":"${escapeJson(clientVersion)}"}$reconnectPart}"""
        val size = json.toByteArray(StandardCharsets.UTF_8).size
        require(size < MAX_HELLO_BYTES) {
            "rex.control.v1 hello exceeded $MAX_HELLO_BYTES B ($size)"
        }
        return json
    }

    fun decodeBase64Url16(ticket: String): ByteArray {
        val bytes = Base64.getUrlDecoder().decode(ticket.trim())
        require(bytes.size == 16) { "Expected 16-byte Rex data ticket, got ${bytes.size}" }
        return bytes
    }

    /** `HELLO` (C -> S, 17 B): `[0x01][16B ticket]`. */
    fun encodeDataHello(ticket16: ByteArray): ByteArray {
        require(ticket16.size == 16) { "HELLO ticket must be 16 bytes" }
        val out = ByteArray(HELLO_FRAME_SIZE)
        out[0] = OPCODE_HELLO
        System.arraycopy(ticket16, 0, out, 1, 16)
        return out
    }

    /** `RESUME` (C -> S, 25 B): `[0x02][16B reconnect_token][u64 LE exact_bytes_consumed]`. */
    fun encodeDataResume(token16: ByteArray, bytesConsumed: Long): ByteArray {
        require(token16.size == 16) { "RESUME reconnect_token must be 16 bytes" }
        require(bytesConsumed >= 0L) { "bytesConsumed must be >= 0" }
        val buf = ByteBuffer.allocate(RESUME_FRAME_SIZE).order(ByteOrder.LITTLE_ENDIAN)
        buf.put(OPCODE_RESUME)
        buf.put(token16)
        buf.putLong(bytesConsumed)
        return buf.array()
    }

    /**
     * `WELCOME` (S -> C, 32 B): `[0x81][16B reconnect_token][3B 0x00][u32 LE resume_ttl_ms][u64 LE
     * channel_nonce != 0]`.
     */
    fun decodeDataWelcome(frame: ByteArray): DataWelcome {
        require(frame.size == WELCOME_FRAME_SIZE) {
            "Expected 32-byte WELCOME frame, got ${frame.size}"
        }
        require(frame[0] == OPCODE_WELCOME) {
            "Expected WELCOME opcode 0x81, got 0x${(frame[0].toInt() and 0xFF).toString(16)}"
        }
        val buf = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN)
        buf.get() // opcode
        val token = ByteArray(16)
        buf.get(token)
        val r0 = buf.get()
        val r1 = buf.get()
        val r2 = buf.get()
        require(r0 == 0.toByte() && r1 == 0.toByte() && r2 == 0.toByte()) {
            "WELCOME reserved bytes must be zero"
        }
        val ttlMs = buf.int.toLong() and 0xFFFFFFFFL
        val nonce = buf.long.toULong()
        require(nonce != 0UL) { "WELCOME channel_nonce must be non-zero" }
        return DataWelcome(token, ttlMs, nonce)
    }

    /** `REJECT` (S -> C, 2 B): `[0x82][reason 0x01..0x07]`. */
    fun decodeDataReject(frame: ByteArray): DataReject {
        require(frame.size == REJECT_FRAME_SIZE) {
            "Expected 2-byte REJECT frame, got ${frame.size}"
        }
        require(frame[0] == OPCODE_REJECT) {
            "Expected REJECT opcode 0x82, got 0x${(frame[0].toInt() and 0xFF).toString(16)}"
        }
        return DataReject(frame[1])
    }

    /** Parses snake_case `com.superlogical.terminal.program_status` `{ records: [...] }`. */
    fun parseOscProgramStatus(payload: JsonObject): List<OscStatusRecord> {
        val array = payload["records"]?.jsonArray ?: return emptyList()
        return array.mapNotNull { elem ->
            val obj = runCatching { elem.jsonObject }.getOrNull() ?: return@mapNotNull null
            val owner = runCatching { obj["owner"]?.jsonObject }.getOrNull()
            OscStatusRecord(
                id = obj["id"]?.jsonPrimitive?.content?.takeIf { it.isNotEmpty() && it != "null" },
                state = BlockState.fromWire(obj["state"]?.jsonPrimitive?.content),
                kind = PromptKind.fromWire(obj["kind"]?.jsonPrimitive?.content),
                app = obj["app"]?.jsonPrimitive?.content.orEmpty(),
                effectiveApp =
                    obj["effective_app"]?.jsonPrimitive?.content
                        ?: obj["app"]?.jsonPrimitive?.content.orEmpty(),
                progress = obj["progress"]?.jsonPrimitive?.intOrNull,
                message = obj["message"]?.jsonPrimitive?.content?.takeIf { it != "null" },
                updatedAt = obj["updated_at"]?.jsonPrimitive?.content.orEmpty(),
                ownerPid =
                    owner?.get("pid")?.jsonPrimitive?.intOrNull
                        ?: obj["owner_pid"]?.jsonPrimitive?.intOrNull
                        ?: 0,
                ownerName =
                    owner?.get("name")?.jsonPrimitive?.content
                        ?: obj["owner_name"]?.jsonPrimitive?.content.orEmpty(),
                stale = false,
                elevated = false,
            )
        }
    }

    /**
     * Recursively collects leaf pane descriptors (`{ block_id, rect }`) from Rex rev-37
     * `layer.layout` trees (handles direct leaves, split nodes with `children`/`first`/`second`,
     * and flat arrays).
     */
    fun extractLayoutLeaves(node: JsonElement?): List<JsonObject> {
        if (node == null) return emptyList()
        val out = ArrayList<JsonObject>()
        fun walk(el: JsonElement?) {
            when (el) {
                is JsonArray -> el.forEach(::walk)
                is JsonObject -> {
                    val hasBlock =
                        el["block_id"]?.jsonPrimitive?.content?.takeIf {
                            it.isNotBlank() && it != "null"
                        } != null
                    if (hasBlock) {
                        out.add(el)
                    }
                    walk(el["children"])
                    walk(el["nodes"])
                    walk(el["leaves"])
                    walk(el["first"])
                    walk(el["second"])
                    walk(el["left"])
                    walk(el["right"])
                    walk(el["top"])
                    walk(el["bottom"])
                    walk(el["child"])
                    walk(el["root"])
                }
                else -> Unit
            }
        }
        walk(node)
        return out
    }

    /** Reads `rex_version` (live rev-37 field) with fallback to `version`. */
    fun extractServerVersion(payload: JsonObject?): String {
        if (payload == null) return ""
        return payload["rex_version"]?.jsonPrimitive?.content?.takeIf {
            it.isNotBlank() && it != "null"
        }
            ?: payload["version"]?.jsonPrimitive?.content?.takeIf {
                it.isNotBlank() && it != "null"
            }
            ?: ""
    }

    private fun escapeJson(value: String): String =
        buildString(value.length) {
            for (ch in value) {
                when (ch) {
                    '\\' -> append("\\\\")
                    '"' -> append("\\\"")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    else -> append(ch)
                }
            }
        }
}

/**
 * Stateful framer for `rex.data.terminal.v1` chunks arriving after `WELCOME`.
 *
 * Guarantees Invariant 8:
 * 1. Counts **every single raw byte** received after `WELCOME` (snapshot + APCs + VT) for `RESUME`.
 * 2. Detects leading `GHOSTSNP` binary snapshot magic and skips all snapshot bytes up through the
 *    initial nonce-authenticated `resize` APC — never leaking snapshot bytes to a VT parser.
 * 3. Strictly validates `ESC _ rex1;<decimal_nonce>;<json> ESC \` against [channelNonce] and drops
 *    any forged or mismatched APC frame.
 */
class RexDataStreamFramer(
    private val channelNonce: ULong,
    expectInitialSnapshotCheck: Boolean = true,
) {
    data class ApcMessage(
        val type: String,
        val payload: JsonObject,
    )

    data class FrameOutput(
        val vtBytes: ByteArray,
        val apcMessages: List<ApcMessage>,
        val droppedInvalidApcCount: Int,
        val snapshotSkippedJustNow: Boolean,
    )

    private enum class Phase {
        DETECT_MAGIC,
        SKIP_SNAPSHOT,
        STREAMING,
    }

    private var phase = if (expectInitialSnapshotCheck) Phase.DETECT_MAGIC else Phase.STREAMING

    private val magicBuf = ByteArrayOutputStream(8)
    private var inApc = false
    private var pendingEsc = false
    private val apcBuf = ByteArrayOutputStream(256)

    /** Exact cumulative raw bytes received after `WELCOME` (pass directly to `RESUME`). */
    var bytesConsumed: Long = 0L
        private set

    var snapshotSkipped: Boolean = !expectInitialSnapshotCheck
        private set

    fun feed(chunk: ByteArray): FrameOutput {
        if (chunk.isEmpty()) {
            return FrameOutput(ByteArray(0), emptyList(), 0, false)
        }
        bytesConsumed += chunk.size.toLong()

        val vtOut = ByteArrayOutputStream(chunk.size)
        val apcOut = ArrayList<ApcMessage>()
        var dropped = 0
        var skippedJustNow = false

        var i = 0
        while (i < chunk.size) {
            if (phase == Phase.DETECT_MAGIC) {
                val needed = DirectRexProtocol.GHOSTSNP_MAGIC.size - magicBuf.size()
                val take = minOf(needed, chunk.size - i)
                magicBuf.write(chunk, i, take)
                i += take

                val buffered = magicBuf.toByteArray()
                var matchesPrefix = true
                for (k in buffered.indices) {
                    if (buffered[k] != DirectRexProtocol.GHOSTSNP_MAGIC[k]) {
                        matchesPrefix = false
                        break
                    }
                }
                if (!matchesPrefix) {
                    // Not a GHOSTSNP stream; replay buffered bytes through normal APC/VT parser.
                    phase = Phase.STREAMING
                    snapshotSkipped = true
                    magicBuf.reset()
                    for (b in buffered) {
                        val r = consumeStreamByte(b, vtOut, apcOut, dropVt = false)
                        if (r.droppedInvalid) dropped++
                    }
                } else if (buffered.size == DirectRexProtocol.GHOSTSNP_MAGIC.size) {
                    phase = Phase.SKIP_SNAPSHOT
                    magicBuf.reset()
                }
                continue
            }

            val b = chunk[i++]
            if (phase == Phase.SKIP_SNAPSHOT) {
                val r = consumeStreamByte(b, vtOut, apcOut, dropVt = true)
                if (r.droppedInvalid) dropped++
                if (r.authenticatedResize) {
                    phase = Phase.STREAMING
                    snapshotSkipped = true
                    skippedJustNow = true
                }
            } else {
                val r = consumeStreamByte(b, vtOut, apcOut, dropVt = false)
                if (r.droppedInvalid) dropped++
            }
        }

        return FrameOutput(
            vtBytes = vtOut.toByteArray(),
            apcMessages = apcOut,
            droppedInvalidApcCount = dropped,
            snapshotSkippedJustNow = skippedJustNow,
        )
    }

    private data class ByteStep(
        val droppedInvalid: Boolean = false,
        val authenticatedResize: Boolean = false,
    )

    private fun consumeStreamByte(
        b: Byte,
        vtOut: ByteArrayOutputStream,
        apcOut: MutableList<ApcMessage>,
        dropVt: Boolean,
    ): ByteStep {
        val u = b.toInt() and 0xFF
        if (!inApc) {
            if (pendingEsc) {
                pendingEsc = false
                if (u == 0x5F) { // '_' -> ESC _ starts APC
                    inApc = true
                    apcBuf.reset()
                    return ByteStep()
                }
                if (!dropVt) {
                    vtOut.write(0x1B)
                }
                if (u == 0x1B) {
                    pendingEsc = true
                } else if (!dropVt) {
                    vtOut.write(u)
                }
                return ByteStep()
            }

            if (u == 0x1B) {
                pendingEsc = true
            } else if (!dropVt) {
                vtOut.write(u)
            }
            return ByteStep()
        }

        // Inside APC (`ESC _ ... ESC \`).
        if (pendingEsc) {
            pendingEsc = false
            if (u == 0x5C) { // '\' -> ST terminates APC
                inApc = false
                val raw = apcBuf.toString(StandardCharsets.UTF_8.name())
                apcBuf.reset()
                val parsed = validateAndParseApc(raw)
                return if (parsed != null) {
                    apcOut.add(parsed)
                    ByteStep(authenticatedResize = parsed.type == "resize")
                } else {
                    ByteStep(droppedInvalid = true)
                }
            }
            if (u == 0x5F) {
                // Restart APC if an unescaped ESC _ occurs inside binary GHOSTSNP noise.
                apcBuf.reset()
                return ByteStep()
            }
            if (apcBuf.size() < MAX_APC_BYTES) {
                apcBuf.write(0x1B)
            }
            if (u == 0x1B) {
                pendingEsc = true
            } else if (apcBuf.size() < MAX_APC_BYTES) {
                apcBuf.write(u)
            }
            return ByteStep()
        }

        if (u == 0x1B) {
            pendingEsc = true
        } else if (apcBuf.size() < MAX_APC_BYTES) {
            apcBuf.write(u)
        } else if (dropVt) {
            // Abandon accidental ESC _ inside binary snapshot payload that ran past cap.
            inApc = false
            apcBuf.reset()
        }
        return ByteStep()
    }

    private fun validateAndParseApc(raw: String): ApcMessage? {
        if (!raw.startsWith(APC_PREFIX)) {
            return null
        }
        val afterPrefix = raw.substring(APC_PREFIX.length)
        val semi = afterPrefix.indexOf(';')
        if (semi <= 0) {
            return null
        }
        val nonceStr = afterPrefix.substring(0, semi)
        val parsedNonce = nonceStr.toULongOrNull() ?: return null
        if (parsedNonce != channelNonce) {
            return null
        }
        val jsonStr = afterPrefix.substring(semi + 1)
        val obj =
            runCatching { RexJson.parseToJsonElement(jsonStr).jsonObject }.getOrNull()
                ?: return null
        val type = obj["type"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() } ?: return null
        return ApcMessage(type = type, payload = obj)
    }

    private companion object {
        const val APC_PREFIX = "rex1;"
        const val MAX_APC_BYTES = 128 * 1024
    }
}
