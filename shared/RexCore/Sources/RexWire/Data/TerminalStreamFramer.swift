import Foundation
import RexCore
import RexTerminalKit
import os

/// Exact `rex.data.terminal.v1` `REJECT` (`0x82`) reason codes (API rev 37).
///
/// NOTE: `0x04` is `rateLimited` and `0x06` is `internalError` (do not swap!).
public enum RexDataRejectReason: UInt8, Equatable, Hashable, Sendable, CustomStringConvertible {
    case badOrExpiredTicketOrToken = 0x01
    case duplicateStream = 0x02
    case closedOrUndercount = 0x03
    case rateLimited = 0x04
    case malformedOrOvercount = 0x05
    case internalError = 0x06
    case wrongSubprotocol = 0x07

    public var description: String {
        switch self {
        case .badOrExpiredTicketOrToken:
            return "bad_or_expired_ticket_or_token"
        case .duplicateStream:
            return "duplicate_stream"
        case .closedOrUndercount:
            return "closed_or_undercount"
        case .rateLimited:
            return "rate_limited"
        case .malformedOrOvercount:
            return "malformed_or_overcount"
        case .internalError:
            return "internal_error"
        case .wrongSubprotocol:
            return "wrong_subprotocol"
        }
    }
}

/// Decoded 32-byte `WELCOME` (`0x81`) handshake header.
public struct RexDataWelcome: Equatable, Hashable, Sendable {
    public let reconnectToken: Data
    public let resumeTtlMs: UInt32
    public let channelNonce: UInt64

    public init(reconnectToken: Data, resumeTtlMs: UInt32, channelNonce: UInt64) {
        self.reconnectToken = reconnectToken
        self.resumeTtlMs = resumeTtlMs
        self.channelNonce = channelNonce
    }
}

/// Decoded 2-byte `REJECT` (`0x82`) handshake header.
public struct RexDataReject: Equatable, Hashable, Sendable {
    public let reasonCode: UInt8
    public let reason: RexDataRejectReason?

    public init(reasonCode: UInt8) {
        self.reasonCode = reasonCode
        self.reason = RexDataRejectReason(rawValue: reasonCode)
    }
}

/// Binary `rex.data.terminal.v1` handshake response.
public enum RexDataHandshake: Equatable, Hashable, Sendable {
    case welcome(RexDataWelcome)
    case reject(RexDataReject)
}

/// Binary encoders and chunk-invariant stream decoder for `rex.data.terminal.v1` handshakes.
public enum RexDataHandshakeCodec {
    public static let helloTag: UInt8 = 0x01
    public static let resumeTag: UInt8 = 0x02
    public static let welcomeTag: UInt8 = 0x81
    public static let rejectTag: UInt8 = 0x82

    public static let ticketByteLength = 16
    public static let tokenByteLength = 16
    public static let helloByteLength = 17
    public static let resumeByteLength = 25
    public static let welcomeByteLength = 32
    public static let rejectByteLength = 2

    /// Decodes a base64url-encoded 16-byte data ticket returned by `data.connect`.
    public static func decodeBase64UrlTicket(_ ticket: String) throws -> Data {
        var normalized =
            ticket
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder != 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }

        guard let raw = Data(base64Encoded: normalized) else {
            throw RexWireError.invalidTicket("Malformed base64url encoding")
        }
        guard raw.count == ticketByteLength else {
            throw RexWireError.invalidTicket(
                "Expected \(ticketByteLength) bytes, got \(raw.count)"
            )
        }
        return raw
    }

    /// Encodes 17-byte `HELLO`: `[0x01][16B raw ticket]`.
    public static func encodeHello(ticket: Data) throws -> Data {
        guard ticket.count == ticketByteLength else {
            throw RexWireError.invalidTicket(
                "HELLO ticket must be \(ticketByteLength) bytes, got \(ticket.count)"
            )
        }
        var out = Data()
        out.reserveCapacity(helloByteLength)
        out.append(helloTag)
        out.append(ticket)
        return out
    }

    /// Encodes 25-byte `RESUME`: `[0x02][16B reconnect_token][u64le bytes_consumed]`.
    public static func encodeResume(reconnectToken: Data, bytesConsumed: UInt64) throws -> Data {
        guard reconnectToken.count == tokenByteLength else {
            throw RexWireError.invalidHandshake(
                "RESUME token must be \(tokenByteLength) bytes, got \(reconnectToken.count)"
            )
        }
        var out = Data()
        out.reserveCapacity(resumeByteLength)
        out.append(resumeTag)
        out.append(reconnectToken)
        var le = bytesConsumed.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        return out
    }

    /// Decodes a complete `WELCOME` (32 B) or `REJECT` (2 B) frame.
    public static func decode(_ frame: Data) throws -> RexDataHandshake {
        guard let tag = frame.first else {
            throw RexWireError.invalidHandshake("Empty data handshake frame")
        }

        switch tag {
        case welcomeTag:
            guard frame.count == welcomeByteLength else {
                throw RexWireError.invalidHandshake(
                    "WELCOME must be \(welcomeByteLength) bytes, got \(frame.count)"
                )
            }
            let base = frame.startIndex
            let token = Data(frame[(base + 1)..<(base + 17)])
            let ttl = readUInt32LE(frame, offset: 20)
            let nonce = readUInt64LE(frame, offset: 24)

            guard nonce != 0 else {
                throw RexWireError.invalidHandshake("WELCOME channel_nonce must be non-zero")
            }

            return .welcome(
                RexDataWelcome(
                    reconnectToken: token,
                    resumeTtlMs: ttl,
                    channelNonce: nonce
                )
            )

        case rejectTag:
            guard frame.count == rejectByteLength else {
                throw RexWireError.invalidHandshake(
                    "REJECT must be \(rejectByteLength) bytes, got \(frame.count)"
                )
            }
            let code = frame[frame.startIndex + 1]
            return .reject(RexDataReject(reasonCode: code))

        default:
            throw RexWireError.invalidHandshake(
                "Unexpected data handshake tag 0x\(String(tag, radix: 16))"
            )
        }
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1]) << 8
        let b2 = UInt32(data[base + 2]) << 16
        let b3 = UInt32(data[base + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func readUInt64LE(_ data: Data, offset: Int) -> UInt64 {
        let base = data.startIndex + offset
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(data[base + i]) << (UInt64(i) * 8)
        }
        return value
    }
}

/// Chunk-invariant byte-stream decoder for the initial `WELCOME` (32 B) or `REJECT` (2 B) header.
///
/// Any trailing bytes immediately following byte 32 of `WELCOME` belong to post-`WELCOME` stream `T`
/// and are returned so the caller can feed them straight into `TerminalStreamFramer`.
public struct RexDataHandshakeDecoder: Sendable {
    private var buffer = Data()
    private var completed = false

    public init() {}

    public mutating func feed(_ chunk: Data) throws -> (
        handshake: RexDataHandshake, trailing: Data
    )? {
        guard !completed else {
            throw RexWireError.invalidHandshake("Handshake decoder already completed")
        }

        if !chunk.isEmpty {
            buffer.append(chunk)
        }

        guard let tag = buffer.first else {
            return nil
        }

        let needed: Int
        switch tag {
        case RexDataHandshakeCodec.welcomeTag:
            needed = RexDataHandshakeCodec.welcomeByteLength
        case RexDataHandshakeCodec.rejectTag:
            needed = RexDataHandshakeCodec.rejectByteLength
        default:
            throw RexWireError.invalidHandshake(
                "Unexpected data handshake tag 0x\(String(tag, radix: 16))"
            )
        }

        guard buffer.count >= needed else {
            return nil
        }

        let header = Data(buffer.prefix(needed))
        let trailing = Data(buffer.dropFirst(needed))
        buffer.removeAll(keepingCapacity: false)
        completed = true

        let handshake = try RexDataHandshakeCodec.decode(header)
        return (handshake, trailing)
    }
}

// MARK: - Authenticated APC Payloads

public struct RexResizeAPC: Equatable, Hashable, Sendable {
    public let cols: Int
    public let rows: Int
    public let cellWidthPx: Int?
    public let cellHeightPx: Int?
    public let owner: String?

    public init(
        cols: Int,
        rows: Int,
        cellWidthPx: Int? = nil,
        cellHeightPx: Int? = nil,
        owner: String? = nil
    ) {
        self.cols = cols
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
        self.owner = owner
    }

    public var grid: TerminalGrid {
        TerminalGrid(
            cols: cols,
            rows: rows,
            cellWidthPx: cellWidthPx ?? 0,
            cellHeightPx: cellHeightPx ?? 0
        )
    }
}

public struct RexThemeAPC: Equatable, Hashable, Sendable {
    public let foreground: String?
    public let background: String?
    public let cursor: String?
    public let palette: [String]?
    public let scheme: String?
    public let rawJSON: Data

    public init(
        foreground: String? = nil,
        background: String? = nil,
        cursor: String? = nil,
        palette: [String]? = nil,
        scheme: String? = nil,
        rawJSON: Data = Data()
    ) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.palette = palette
        self.scheme = scheme
        self.rawJSON = rawJSON
    }

    /// Converts an explicit theme APC with hex/X11 RGB colors into `TerminalTheme`.
    /// Returns `nil` when the APC carries no concrete color values (e.g. scheme-only notices).
    public func makeTerminalTheme() -> TerminalTheme? {
        let fg = foreground.flatMap(Self.parseRGB)
        let bg = background.flatMap(Self.parseRGB)
        let cur = cursor.flatMap(Self.parseRGB)
        let parsedPalette = palette?.compactMap(Self.parseRGB) ?? []

        guard fg != nil || bg != nil || cur != nil || parsedPalette.count == 16 else {
            return nil
        }

        let isLight = scheme?.lowercased() == "light"
        let defaultBg: (UInt8, UInt8, UInt8) = isLight ? (0xF7, 0xF6, 0xF2) : (0x0F, 0x0F, 0x11)
        let defaultFg: (UInt8, UInt8, UInt8) = isLight ? (0x1B, 0x1B, 0x1F) : (0xE6, 0xE6, 0xEC)
        let defaultCursor: (UInt8, UInt8, UInt8) = (0x5B, 0x9D, 0xFF)
        let defaultSelection: (UInt8, UInt8, UInt8) =
            isLight ? (0xD6, 0xE4, 0xFF) : (0x2B, 0x3A, 0x55)

        let bgTuple = bg ?? defaultBg
        let fgTuple = fg ?? defaultFg
        let curTuple = cur ?? defaultCursor

        let ansiTuples: [(UInt8, UInt8, UInt8)]
        if parsedPalette.count >= 16 {
            ansiTuples = Array(parsedPalette.prefix(16))
        } else {
            ansiTuples = Self.fallbackANSI16(isLight: isLight)
        }

        return TerminalTheme(
            background: .init(r: bgTuple.0, g: bgTuple.1, b: bgTuple.2),
            foreground: .init(r: fgTuple.0, g: fgTuple.1, b: fgTuple.2),
            cursor: .init(r: curTuple.0, g: curTuple.1, b: curTuple.2),
            selection: .init(r: defaultSelection.0, g: defaultSelection.1, b: defaultSelection.2),
            ansi16: ansiTuples.map { .init(r: $0.0, g: $0.1, b: $0.2) }
        )
    }

    static func parseRGB(_ raw: String) -> (UInt8, UInt8, UInt8)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("rgb:") {
            let parts = trimmed.dropFirst(4).split(separator: "/")
            guard parts.count == 3 else { return nil }
            func channel(_ s: Substring) -> UInt8? {
                guard !s.isEmpty, s.count <= 4, let value = UInt32(s, radix: 16) else { return nil }
                switch s.count {
                case 1: return UInt8(value * 17)
                case 2: return UInt8(value)
                case 3: return UInt8((value * 255) / 0xFFF)
                default: return UInt8((value >> 8) & 0xFF)
                }
            }
            guard let r = channel(parts[0]), let g = channel(parts[1]), let b = channel(parts[2])
            else {
                return nil
            }
            return (r, g, b)
        }

        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else {
            return nil
        }
        return (
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    private static func fallbackANSI16(isLight: Bool) -> [(UInt8, UInt8, UInt8)] {
        if isLight {
            return [
                (0x2B, 0x2B, 0x30), (0xC9, 0x3B, 0x3B), (0x3D, 0x7A, 0x3D), (0x9A, 0x6F, 0x1F),
                (0x2E, 0x63, 0xB8), (0x7B, 0x4B, 0xB5), (0x2B, 0x7A, 0x8C), (0x6B, 0x6B, 0x74),
                (0x52, 0x52, 0x5B), (0xDC, 0x4E, 0x4E), (0x4D, 0x91, 0x4D), (0xB5, 0x84, 0x29),
                (0x3D, 0x78, 0xD6), (0x92, 0x62, 0xCC), (0x3A, 0x91, 0xA3), (0x1B, 0x1B, 0x1F),
            ]
        }
        return [
            (0x1C, 0x1C, 0x21), (0xF0, 0x85, 0x7A), (0x9B, 0xBF, 0x7F), (0xD6, 0xB2, 0x5E),
            (0x5B, 0x9D, 0xFF), (0xA8, 0x94, 0xE6), (0x76, 0xB8, 0xC4), (0xC8, 0xC8, 0xD0),
            (0x5A, 0x5A, 0x66), (0xF5, 0x9D, 0x94), (0xB1, 0xD1, 0x99), (0xE3, 0xC4, 0x7A),
            (0x7D, 0xB2, 0xFF), (0xBE, 0xAD, 0xF0), (0x91, 0xCB, 0xD6), (0xF0, 0xF0, 0xF5),
        ]
    }
}

public enum RexTerminalAPC: Equatable, Hashable, Sendable {
    case resize(RexResizeAPC)
    case theme(RexThemeAPC)
    case childExited(exitCode: Int?)
}

/// Chunk-invariant byte automaton for `rex.data.terminal.v1` post-`WELCOME` stream `T` (§1.3).
///
/// Guarantees:
/// - **Completeness:** every `0x1B` byte is attempted as a candidate start; rejected candidates
///   flush verbatim and reprocess the offending byte in `ground`.
/// - **Chunk invariance:** output depends strictly on the concatenated post-`WELCOME` byte stream,
///   ignoring WebSocket frame boundaries.
/// - **Cap safety:** `maxApcBytes` (default `65_536`) is charged **only after nonce authentication**.
/// - **Multi-nonce epochs:** `nonces` is a `Set<UInt64>` so both stable (P1) and future rotated
///   nonces across `RESUME` remain authenticated.
/// - **Exact `RESUME` accounting:** `bytesConsumed` advances by every post-`WELCOME` byte passed
///   to `feed(_:)`, including `GHOSTSNP`, held candidate bytes, and APC frames.
public struct TerminalStreamFramer: Sendable {
    public enum Phase: String, Equatable, Hashable, Sendable {
        case seeking
        case live
    }

    public enum Output: Equatable, Sendable {
        case snapshot(Data)
        case vt(Data)
        case apc(RexTerminalAPC)
        case protocolViolation(String)
    }

    public static let defaultMaxApcBytes = 65_536
    public static let defaultMaxSnapshotBytes = 64 * 1_048_576
    private static let maxNonceDigits = 20

    private static let escByte: UInt8 = 0x1B
    private static let stByte: UInt8 = 0x5C  // '\'
    private static let semicolonByte: UInt8 = 0x3B  // ';'
    private static let zeroByte: UInt8 = 0x30  // '0'
    private static let nineByte: UInt8 = 0x39  // '9'

    // P := ESC '_' "rex1;" (7 bytes)
    private static let prefixBytes: [UInt8] = [0x1B, 0x5F, 0x72, 0x65, 0x78, 0x31, 0x3B]
    // "GHOSTSNP" (8 bytes, telemetry only)
    private static let ghostsnpMagic: [UInt8] = [0x47, 0x48, 0x4F, 0x53, 0x54, 0x53, 0x4E, 0x50]

    private static let logger = Logger(
        subsystem: "dev.nathan.rex.wire", category: "TerminalStreamFramer")

    private enum AutomatonState: Equatable, Sendable {
        case ground
        case prefix(Int)  // 1..<7
        case nonce(value: UInt64, digits: Int, overflow: Bool)
        case body
        case bodyEsc
    }

    public private(set) var phase: Phase
    public private(set) var nonces: Set<UInt64>
    public private(set) var bytesConsumed: UInt64 = 0
    public private(set) var sawGhostsnpMagic: Bool = false
    public private(set) var protocolViolation: Bool = false
    public private(set) var swallowedUnknownApcCount: Int = 0
    public let maxApcBytes: Int
    public let captureSnapshot: Bool
    public let maxSnapshotBytes: Int

    private var state: AutomatonState = .ground
    private var holdBuffer: [UInt8] = []
    private var bodyStartIndex: Int = 0
    private var snapshotBuffer: [UInt8] = []
    private var magicCheckedCount: Int = 0
    private var magicStillMatches: Bool

    public var streamOffset: StreamOffset {
        StreamOffset(bytesConsumed)
    }

    public init(
        nonces: Set<UInt64>,
        initialPhase: Phase = .seeking,
        maxApcBytes: Int = defaultMaxApcBytes,
        captureSnapshot: Bool = false,
        maxSnapshotBytes: Int = defaultMaxSnapshotBytes
    ) {
        self.nonces = nonces.filter { $0 != 0 }
        self.phase = initialPhase
        self.maxApcBytes = max(1, maxApcBytes)
        self.captureSnapshot = captureSnapshot
        self.maxSnapshotBytes = max(0, maxSnapshotBytes)
        self.magicStillMatches = (initialPhase == .seeking)
    }

    public init(
        channelNonce: UInt64,
        initialPhase: Phase = .seeking,
        maxApcBytes: Int = defaultMaxApcBytes,
        captureSnapshot: Bool = false,
        maxSnapshotBytes: Int = defaultMaxSnapshotBytes
    ) {
        self.init(
            nonces: channelNonce == 0 ? [] : [channelNonce],
            initialPhase: initialPhase,
            maxApcBytes: maxApcBytes,
            captureSnapshot: captureSnapshot,
            maxSnapshotBytes: maxSnapshotBytes
        )
    }

    /// Registers an additional authenticated channel nonce for the current epoch (e.g. rotated on RESUME).
    public mutating func addNonce(_ nonce: UInt64) {
        guard nonce != 0 else { return }
        nonces.insert(nonce)
    }

    /// Feeds post-`WELCOME` bytes atomically, advancing `bytesConsumed` and returning ordered stream outputs.
    public mutating func feed(_ chunk: Data) -> [Output] {
        guard !chunk.isEmpty else { return [] }

        bytesConsumed &+= UInt64(chunk.count)

        var outputs: [Output] = []
        var pendingVT: [UInt8] = []

        func flushPendingVT() {
            guard !pendingVT.isEmpty else { return }
            outputs.append(.vt(Data(pendingVT)))
            pendingVT.removeAll(keepingCapacity: true)
        }

        func passByte(_ byte: UInt8) {
            switch phase {
            case .seeking:
                if captureSnapshot && snapshotBuffer.count < maxSnapshotBytes {
                    snapshotBuffer.append(byte)
                }
            case .live:
                pendingVT.append(byte)
            }
        }

        func passSlice(_ bytes: ArraySlice<UInt8>) {
            guard !bytes.isEmpty else { return }
            switch phase {
            case .seeking:
                if captureSnapshot && snapshotBuffer.count < maxSnapshotBytes {
                    let remaining = maxSnapshotBytes - snapshotBuffer.count
                    snapshotBuffer.append(contentsOf: bytes.prefix(remaining))
                }
            case .live:
                pendingVT.append(contentsOf: bytes)
            }
        }

        func flushHoldAll() {
            passSlice(holdBuffer[...])
            holdBuffer.removeAll(keepingCapacity: true)
            bodyStartIndex = 0
        }

        func flushHoldDropLast() {
            if holdBuffer.count > 1 {
                passSlice(holdBuffer[..<(holdBuffer.count - 1)])
            }
            holdBuffer.removeAll(keepingCapacity: true)
            bodyStartIndex = 0
        }

        func stepGround(_ b: UInt8) {
            if b == Self.escByte {
                holdBuffer.removeAll(keepingCapacity: true)
                holdBuffer.append(b)
                state = .prefix(1)
            } else {
                passByte(b)
            }
        }

        func stepByte(_ b: UInt8) {
            switch state {
            case .ground:
                stepGround(b)

            case .prefix(let k):
                if b == Self.prefixBytes[k] {
                    holdBuffer.append(b)
                    if k + 1 == Self.prefixBytes.count {
                        state = .nonce(value: 0, digits: 0, overflow: false)
                    } else {
                        state = .prefix(k + 1)
                    }
                } else {
                    flushHoldAll()
                    state = .ground
                    stepGround(b)
                }

            case .nonce(let value, let digits, let overflow):
                if b >= Self.zeroByte && b <= Self.nineByte {
                    let isLeadingZero = (digits == 0 && b == Self.zeroByte)
                    if !isLeadingZero && digits < Self.maxNonceDigits {
                        holdBuffer.append(b)
                        let digit = UInt64(b - Self.zeroByte)
                        let (mulVal, mulOverflow) = value.multipliedReportingOverflow(by: 10)
                        let (sumVal, addOverflow) = mulVal.addingReportingOverflow(digit)
                        state = .nonce(
                            value: sumVal,
                            digits: digits + 1,
                            overflow: overflow || mulOverflow || addOverflow
                        )
                    } else {
                        flushHoldAll()
                        state = .ground
                        stepGround(b)
                    }
                } else if b == Self.semicolonByte {
                    if digits > 0 && !overflow && nonces.contains(value) {
                        holdBuffer.append(b)
                        bodyStartIndex = holdBuffer.count
                        state = .body
                    } else {
                        flushHoldAll()
                        state = .ground
                        stepGround(b)
                    }
                } else {
                    flushHoldAll()
                    state = .ground
                    stepGround(b)
                }

            case .body:
                if b == Self.escByte {
                    holdBuffer.append(b)
                    state = .bodyEsc
                } else {
                    let bodyCount = holdBuffer.count - bodyStartIndex
                    if bodyCount < maxApcBytes {
                        holdBuffer.append(b)
                    } else {
                        flushHoldAll()
                        state = .ground
                        stepGround(b)
                    }
                }

            case .bodyEsc:
                if b == Self.stByte {
                    let bodyData = Data(holdBuffer[bodyStartIndex..<(holdBuffer.count - 1)])
                    holdBuffer.removeAll(keepingCapacity: true)
                    bodyStartIndex = 0
                    state = .ground

                    flushPendingVT()
                    finalizeAPC(bodyData, outputs: &outputs)
                } else {
                    // Flush all buffered candidate bytes EXCEPT the trailing ESC,
                    // then reprocess ESC followed by `b` from ground.
                    flushHoldDropLast()
                    state = .ground
                    stepGround(Self.escByte)
                    stepByte(b)
                }
            }
        }

        chunk.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var index = 0
            let count = bytes.count

            // Telemetry-only GHOSTSNP magic check over the first 8 post-WELCOME bytes.
            if magicStillMatches && magicCheckedCount < Self.ghostsnpMagic.count {
                let remaining = Self.ghostsnpMagic.count - magicCheckedCount
                let inspectCount = min(remaining, count)
                for i in 0..<inspectCount {
                    if bytes[i] != Self.ghostsnpMagic[magicCheckedCount + i] {
                        magicStillMatches = false
                        break
                    }
                }
                magicCheckedCount += inspectCount
                if magicStillMatches && magicCheckedCount == Self.ghostsnpMagic.count {
                    sawGhostsnpMagic = true
                }
            }

            while index < count {
                // Fast-path scan in ground state for contiguous non-ESC spans.
                if state == .ground {
                    let start = index
                    while index < count && bytes[index] != Self.escByte {
                        index += 1
                    }
                    if index > start {
                        switch phase {
                        case .seeking:
                            if captureSnapshot && snapshotBuffer.count < maxSnapshotBytes {
                                let take = min(
                                    maxSnapshotBytes - snapshotBuffer.count, index - start)
                                for j in start..<(start + take) {
                                    snapshotBuffer.append(bytes[j])
                                }
                            }
                        case .live:
                            pendingVT.append(contentsOf: bytes[start..<index])
                        }
                    }
                    if index < count {
                        stepGround(bytes[index])
                        index += 1
                    }
                } else {
                    stepByte(bytes[index])
                    index += 1
                }
            }
        }

        flushPendingVT()
        return outputs
    }

    private mutating func finalizeAPC(_ bodyData: Data, outputs: inout [Output]) {
        guard
            let json = try? JSONDecoder().decode(JSONValue.self, from: bodyData),
            let obj = json.objectValue,
            let typeName = obj["type"]?.stringValue
        else {
            if phase == .seeking {
                protocolViolation = true
                outputs.append(
                    .protocolViolation("Authenticated APC while seeking contained invalid JSON"))
            } else {
                Self.logger.debug("Swallowing authenticated live APC with invalid JSON")
            }
            return
        }

        switch phase {
        case .seeking:
            guard typeName == "resize", let resize = decodeResizeAPC(obj) else {
                protocolViolation = true
                outputs.append(
                    .protocolViolation(
                        "Expected initial resize APC while seeking, got '\(typeName)'"
                    )
                )
                return
            }

            if captureSnapshot {
                outputs.append(.snapshot(Data(snapshotBuffer)))
                snapshotBuffer.removeAll(keepingCapacity: false)
            }
            outputs.append(.apc(.resize(resize)))
            phase = .live

        case .live:
            switch typeName {
            case "resize":
                if let resize = decodeResizeAPC(obj) {
                    outputs.append(.apc(.resize(resize)))
                } else {
                    Self.logger.debug("Swallowing authenticated resize APC missing valid cols/rows")
                }

            case "theme":
                let palette = obj["palette"]?.arrayValue?.compactMap(\.stringValue)
                let theme = RexThemeAPC(
                    foreground: obj["foreground"]?.stringValue,
                    background: obj["background"]?.stringValue,
                    cursor: obj["cursor"]?.stringValue,
                    palette: palette,
                    scheme: obj["scheme"]?.stringValue,
                    rawJSON: bodyData
                )
                outputs.append(.apc(.theme(theme)))

            case "child_exited":
                // Rev 37 uses `exit_code` (NEVER legacy `code`).
                let exitCode = obj["exit_code"]?.intValue
                outputs.append(.apc(.childExited(exitCode: exitCode)))

            default:
                swallowedUnknownApcCount += 1
                Self.logger.debug(
                    "Swallowing unknown authenticated APC type '\(typeName, privacy: .public)'")
            }
        }
    }

    private func decodeResizeAPC(_ obj: [String: JSONValue]) -> RexResizeAPC? {
        guard
            let cols = obj["cols"]?.intValue,
            let rows = obj["rows"]?.intValue,
            cols > 0,
            rows > 0
        else {
            return nil
        }

        return RexResizeAPC(
            cols: cols,
            rows: rows,
            cellWidthPx: obj["cell_width_px"]?.intValue,
            cellHeightPx: obj["cell_height_px"]?.intValue,
            owner: obj["owner"]?.stringValue
        )
    }
}
