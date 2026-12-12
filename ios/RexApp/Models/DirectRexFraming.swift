import Foundation

/// Pure binary framing and APC nonce parser for Direct Rex `rex.data.terminal.v1` (API rev 37).
/// Invariant #8: skip `GHOSTSNP` binary snapshot bytes, authenticate `ESC _ rex1;<nonce>;<json> ESC \`,
/// and count every single byte received after `WELCOME` for lossless `RESUME`.
enum DirectRexFraming {
    static let helloOpcode: UInt8 = 0x01
    static let resumeOpcode: UInt8 = 0x02
    static let welcomeOpcode: UInt8 = 0x81
    static let rejectOpcode: UInt8 = 0x82

    static let ghosttyMagic = Data([0x47, 0x48, 0x4F, 0x53, 0x54, 0x53, 0x4E, 0x50])  // "GHOSTSNP"
    static let apcStart = Data([0x1B, 0x5F])  // ESC _
    static let apcEnd = Data([0x1B, 0x5C])  // ESC \

    struct WelcomeFrame: Equatable, Sendable {
        let reconnectToken: Data  // 16 bytes
        let resumeTTLMs: UInt32
        let channelNonce: UInt64
    }

    enum RejectReason: UInt8, Equatable, Sendable {
        case badOrExpiredTicket = 0x01
        case duplicateStream = 0x02
        case closedOrUndercount = 0x03
        case internalError = 0x04
        case malformedOrOvercount = 0x05
        case rateLimited = 0x06
        case wrongSubprotocol = 0x07
    }

    enum ServerHandshake: Equatable, Sendable {
        case welcome(WelcomeFrame)
        case reject(rawCode: UInt8, reason: RejectReason?)
    }

    struct AuthenticatedAPC: Equatable, Sendable {
        let nonce: UInt64
        let jsonData: Data
        let type: String
        let cols: Int?
        let rows: Int?
        let cellWidthPx: Int?
        let cellHeightPx: Int?
        let owner: String?
        let exitCode: Int?
    }

    /// Encodes 17-byte `HELLO`: `[0x01][16B ticket]`.
    static func encodeHello(ticket16Bytes: Data) -> Data? {
        guard ticket16Bytes.count == 16 else {
            return nil
        }
        var out = Data(capacity: 17)
        out.append(helloOpcode)
        out.append(ticket16Bytes)
        return out
    }

    /// Decodes a 22-char base64url ticket (with or without padding) into 16 raw bytes.
    static func decodeTicketBase64URL(_ raw: String) -> Data? {
        var base64 =
            raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64), data.count == 16 else {
            return nil
        }
        return data
    }

    /// Encodes 25-byte `RESUME`: `[0x02][16B reconnect_token][u64 LE exact_bytes_consumed]`.
    static func encodeResume(reconnectToken: Data, bytesConsumed: UInt64) -> Data? {
        guard reconnectToken.count == 16 else {
            return nil
        }
        var out = Data(capacity: 25)
        out.append(resumeOpcode)
        out.append(reconnectToken)
        var le = bytesConsumed.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        return out
    }

    /// Decodes `WELCOME` (32 B) or `REJECT` (2 B).
    static func decodeServerHandshake(_ data: Data) -> ServerHandshake? {
        guard let opcode = data.first else {
            return nil
        }
        if opcode == welcomeOpcode {
            guard data.count == 32 else {
                return nil
            }
            let bytes = [UInt8](data)
            let token = Data(bytes[1..<17])
            // bytes[17..<20] are reserved 0x00
            let ttl = readUInt32LE(bytes, offset: 20)
            let nonce = readUInt64LE(bytes, offset: 24)
            guard nonce != 0 else {
                return nil
            }
            return .welcome(
                WelcomeFrame(
                    reconnectToken: token,
                    resumeTTLMs: ttl,
                    channelNonce: nonce
                )
            )
        }
        if opcode == rejectOpcode {
            guard data.count == 2 else {
                return nil
            }
            let code = data[data.index(after: data.startIndex)]
            return .reject(rawCode: code, reason: RejectReason(rawValue: code))
        }
        return nil
    }

    /// Validates an APC payload (inner bytes between `ESC _` and `ESC \`):
    /// `rex1;<decimal_nonce>;<json>`
    /// Returns `nil` if malformed or if `<decimal_nonce> != expectedNonce`.
    static func parseAPC(innerBytes: Data, expectedNonce: UInt64) -> AuthenticatedAPC? {
        guard let text = String(data: innerBytes, encoding: .utf8),
            text.hasPrefix("rex1;")
        else {
            return nil
        }
        let afterPrefix = text.dropFirst(5)
        guard let secondSemi = afterPrefix.firstIndex(of: ";") else {
            return nil
        }
        let nonceStr = String(afterPrefix[..<secondSemi])
        guard !nonceStr.isEmpty,
            nonceStr.allSatisfy(\.isASCII),
            nonceStr.allSatisfy(\.isNumber),
            let parsedNonce = UInt64(nonceStr),
            parsedNonce == expectedNonce
        else {
            return nil
        }

        let jsonStr = String(afterPrefix[afterPrefix.index(after: secondSemi)...])
        guard let jsonData = jsonStr.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
            let type = obj["type"] as? String
        else {
            return nil
        }

        return AuthenticatedAPC(
            nonce: parsedNonce,
            jsonData: jsonData,
            type: type,
            cols: obj["cols"] as? Int,
            rows: obj["rows"] as? Int,
            cellWidthPx: obj["cell_width_px"] as? Int,
            cellHeightPx: obj["cell_height_px"] as? Int,
            owner: obj["owner"] as? String,
            exitCode: obj["code"] as? Int
        )
    }

    private static func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ bytes: [UInt8], offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << UInt64(i * 8)
        }
        return value
    }
}

/// Stateful byte-accurate demuxer for a `rex.data.terminal.v1` stream after `WELCOME`.
struct DirectRexStreamDemuxer: Sendable {
    let channelNonce: UInt64
    private(set) var bytesConsumed: UInt64 = 0
    private(set) var skippingGhosttySnapshot = false
    private var checkedLeadingMagic = false
    private var pending = Data()

    struct Output: Equatable, Sendable {
        var vtBytes: Data = Data()
        var apcEvents: [DirectRexFraming.AuthenticatedAPC] = []
        var rejectedAPCCount: Int = 0
        var skippedSnapshotComplete: Bool = false
    }

    init(channelNonce: UInt64, initialBytesConsumed: UInt64 = 0, expectSnapshot: Bool = true) {
        self.channelNonce = channelNonce
        self.bytesConsumed = initialBytesConsumed
        self.checkedLeadingMagic = !expectSnapshot
    }

    mutating func ingest(_ chunk: Data) -> Output {
        bytesConsumed &+= UInt64(chunk.count)
        pending.append(chunk)

        var out = Output()

        if !checkedLeadingMagic {
            if pending.count < DirectRexFraming.ghosttyMagic.count {
                // Wait until we can decide whether leading magic is GHOSTSNP unless prefix diverges.
                if pending == DirectRexFraming.ghosttyMagic.prefix(pending.count) {
                    return out
                }
                checkedLeadingMagic = true
            } else {
                if pending.prefix(DirectRexFraming.ghosttyMagic.count)
                    == DirectRexFraming.ghosttyMagic
                {
                    skippingGhosttySnapshot = true
                    pending.removeFirst(DirectRexFraming.ghosttyMagic.count)
                }
                checkedLeadingMagic = true
            }
        }

        while !pending.isEmpty {
            guard let startRange = pending.range(of: DirectRexFraming.apcStart) else {
                // Preserve trailing ESC byte in case ESC _ splits across chunks.
                let keepCount = pending.last == 0x1B ? 1 : 0
                let emitCount = pending.count - keepCount
                if emitCount > 0 {
                    if !skippingGhosttySnapshot {
                        out.vtBytes.append(pending.prefix(emitCount))
                    }
                    pending.removeFirst(emitCount)
                }
                break
            }

            if startRange.lowerBound > pending.startIndex {
                let prefix = pending[pending.startIndex..<startRange.lowerBound]
                if !skippingGhosttySnapshot {
                    out.vtBytes.append(prefix)
                }
                pending.removeSubrange(pending.startIndex..<startRange.lowerBound)
                continue
            }

            // `pending` starts with ESC _
            let searchStart = pending.index(pending.startIndex, offsetBy: 2)
            guard
                let endRange = pending.range(
                    of: DirectRexFraming.apcEnd, in: searchStart..<pending.endIndex)
            else {
                // Incomplete APC across chunk boundary; wait for ESC \.
                break
            }

            let inner = Data(pending[searchStart..<endRange.lowerBound])
            pending.removeSubrange(pending.startIndex..<endRange.upperBound)

            if let apc = DirectRexFraming.parseAPC(innerBytes: inner, expectedNonce: channelNonce) {
                out.apcEvents.append(apc)
                if skippingGhosttySnapshot && apc.type == "resize" {
                    skippingGhosttySnapshot = false
                    out.skippedSnapshotComplete = true
                }
            } else if inner.starts(with: Data("rex1;".utf8)) {
                out.rejectedAPCCount += 1
            } else if !skippingGhosttySnapshot {
                // Non-rex APC dropped safely so raw APC bytes never leak into terminal text.
            }
        }

        return out
    }
}
