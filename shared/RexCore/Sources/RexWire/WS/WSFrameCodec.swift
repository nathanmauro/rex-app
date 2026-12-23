import Foundation
import Security

/// RFC 6455 opcodes supported by `WSFrameCodec`.
public enum WSOpcode: UInt8, Equatable, Hashable, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA

    public var isControl: Bool {
        rawValue >= 0x8
    }
}

/// Decoded, reassembled RFC 6455 WebSocket message or control frame.
public enum WSMessage: Equatable, Sendable {
    case text(Data)
    case binary(Data)
    case ping(Data)
    case pong(Data)
    case close(code: UInt16?, reason: String)
}

/// Protocol/size errors thrown while decoding server → client RFC 6455 frames.
public enum WSFrameError: Error, Equatable, Sendable {
    case nonZeroReservedBits(UInt8)
    case maskedServerFrame
    case unknownOpcode(UInt8)
    case fragmentedControlFrame(WSOpcode)
    case controlFrameTooLarge(Int)
    case invalidExtendedLength
    case messageTooLarge(length: Int, limit: Int)
    case unexpectedContinuation
    case interleavedDataFrame
    case invalidClosePayloadLength(Int)
    case randomGenerationFailed(OSStatus)
}

/// Hand-rolled RFC 6455 client frame encoder and streaming server-frame decoder.
///
/// No extensions (e.g. `permessage-deflate`) are offered or accepted, guaranteeing
/// uncompressed frames for both `<512 B` control `hello` and `rex.data.terminal.v1`.
public struct WSFrameCodec: Sendable {
    public static let defaultMaxMessageBytes = 1_048_576
    private static let maxControlPayloadBytes = 125

    public let maxMessageBytes: Int

    private var buffer = Data()
    private var readOffset = 0
    private var fragmentOpcode: WSOpcode?
    private var fragmentBuffer = Data()

    public init(maxMessageBytes: Int = defaultMaxMessageBytes) {
        self.maxMessageBytes = max(1, maxMessageBytes)
    }

    /// Number of unparsed bytes currently retained in the decoder buffer.
    public var bufferedByteCount: Int {
        buffer.count - readOffset
    }

    // MARK: - Client → Server Encoding (always masked per RFC 6455 §5.1)

    /// Encodes a single `FIN=1`, masked client frame using `SecRandomCopyBytes` (or an injected mask for tests).
    public static func encodeClientFrame(
        opcode: WSOpcode,
        payload: Data,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        if opcode.isControl && payload.count > maxControlPayloadBytes {
            throw WSFrameError.controlFrameTooLarge(payload.count)
        }

        let mask: (UInt8, UInt8, UInt8, UInt8)
        if let provided = maskingKey {
            mask = provided
        } else {
            mask = try generateMaskingKey()
        }

        let length = payload.count
        let headerLength: Int

        if length < 126 {
            headerLength = 2 + 4
        } else if length <= Int(UInt16.max) {
            headerLength = 4 + 4
        } else {
            headerLength = 10 + 4
        }

        var out = Data()
        out.reserveCapacity(headerLength + length)

        // FIN = 1, RSV1..3 = 0, opcode
        out.append(0x80 | (opcode.rawValue & 0x0F))

        // MASK = 1 + payload length
        if length < 126 {
            out.append(0x80 | UInt8(length))
        } else if length <= Int(UInt16.max) {
            out.append(0x80 | 126)
            out.append(UInt8((length >> 8) & 0xFF))
            out.append(UInt8(length & 0xFF))
        } else {
            out.append(0x80 | 127)
            let u64 = UInt64(length)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((u64 >> shift) & 0xFF))
            }
        }

        let maskBytes = [mask.0, mask.1, mask.2, mask.3]
        out.append(contentsOf: maskBytes)

        if length > 0 {
            payload.withUnsafeBytes { raw in
                guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var masked = [UInt8](repeating: 0, count: length)
                for i in 0..<length {
                    masked[i] = src[i] ^ maskBytes[i & 3]
                }
                out.append(contentsOf: masked)
            }
        }

        return out
    }

    public static func encodeText(
        _ data: Data,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        try encodeClientFrame(opcode: .text, payload: data, maskingKey: maskingKey)
    }

    public static func encodeText(
        _ string: String,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        try encodeClientFrame(opcode: .text, payload: Data(string.utf8), maskingKey: maskingKey)
    }

    public static func encodeBinary(
        _ data: Data,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        try encodeClientFrame(opcode: .binary, payload: data, maskingKey: maskingKey)
    }

    public static func encodePing(
        _ payload: Data = Data(),
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        let trimmed =
            payload.count > maxControlPayloadBytes
            ? payload.prefix(maxControlPayloadBytes) : payload
        return try encodeClientFrame(opcode: .ping, payload: Data(trimmed), maskingKey: maskingKey)
    }

    public static func encodePong(
        _ payload: Data = Data(),
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        let trimmed =
            payload.count > maxControlPayloadBytes
            ? payload.prefix(maxControlPayloadBytes) : payload
        return try encodeClientFrame(opcode: .pong, payload: Data(trimmed), maskingKey: maskingKey)
    }

    public static func encodeClose(
        code: UInt16?,
        reason: String = "",
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) throws -> Data {
        var payload = Data()

        if let code {
            payload.append(UInt8((code >> 8) & 0xFF))
            payload.append(UInt8(code & 0xFF))

            if !reason.isEmpty {
                let reasonBytes = truncateUTF8(reason, maxBytes: maxControlPayloadBytes - 2)
                payload.append(reasonBytes)
            }
        }

        return try encodeClientFrame(opcode: .close, payload: payload, maskingKey: maskingKey)
    }

    public static func generateRandomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)

        guard status == errSecSuccess else {
            throw WSFrameError.randomGenerationFailed(status)
        }

        return Data(bytes)
    }

    private static func generateMaskingKey() throws -> (UInt8, UInt8, UInt8, UInt8) {
        var bytes: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
        let status = withUnsafeMutableBytes(of: &bytes) { raw in
            SecRandomCopyBytes(kSecRandomDefault, 4, raw.baseAddress!)
        }

        guard status == errSecSuccess else {
            throw WSFrameError.randomGenerationFailed(status)
        }

        return bytes
    }

    // MARK: - Server → Client Decoding

    /// Feeds raw socket bytes and returns all complete reassembled messages and control frames.
    public mutating func decode(_ incoming: Data) throws -> [WSMessage] {
        if !incoming.isEmpty {
            if readOffset == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                readOffset = 0
            }
            buffer.append(incoming)
        }

        var messages: [WSMessage] = []

        while true {
            let available = buffer.count - readOffset
            if available < 2 {
                break
            }

            let b0 = byte(at: readOffset)
            let b1 = byte(at: readOffset + 1)

            let fin = (b0 & 0x80) != 0
            let rsv = b0 & 0x70
            let rawOpcode = b0 & 0x0F

            if rsv != 0 {
                throw WSFrameError.nonZeroReservedBits(rsv)
            }

            guard let opcode = WSOpcode(rawValue: rawOpcode) else {
                throw WSFrameError.unknownOpcode(rawOpcode)
            }

            let masked = (b1 & 0x80) != 0
            if masked {
                throw WSFrameError.maskedServerFrame
            }

            if opcode.isControl && !fin {
                throw WSFrameError.fragmentedControlFrame(opcode)
            }

            let len7 = Int(b1 & 0x7F)
            var headerSize = 2
            let payloadLength: Int

            if len7 < 126 {
                payloadLength = len7
            } else if len7 == 126 {
                if available < 4 {
                    break
                }
                headerSize = 4
                payloadLength = (Int(byte(at: readOffset + 2)) << 8) | Int(byte(at: readOffset + 3))
            } else {
                if available < 10 {
                    break
                }
                headerSize = 10
                var len64: UInt64 = 0
                for i in 0..<8 {
                    len64 = (len64 << 8) | UInt64(byte(at: readOffset + 2 + i))
                }
                if (len64 & 0x8000_0000_0000_0000) != 0 {
                    throw WSFrameError.invalidExtendedLength
                }
                if len64 > UInt64(maxMessageBytes) {
                    let clamped = len64 > UInt64(Int.max) ? Int.max : Int(len64)
                    throw WSFrameError.messageTooLarge(length: clamped, limit: maxMessageBytes)
                }
                payloadLength = Int(len64)
            }

            if opcode.isControl && payloadLength > Self.maxControlPayloadBytes {
                throw WSFrameError.controlFrameTooLarge(payloadLength)
            }

            if !opcode.isControl {
                if opcode == .continuation {
                    if fragmentOpcode == nil {
                        throw WSFrameError.unexpectedContinuation
                    }
                    let combined = fragmentBuffer.count + payloadLength
                    if combined > maxMessageBytes {
                        throw WSFrameError.messageTooLarge(length: combined, limit: maxMessageBytes)
                    }
                } else {
                    if fragmentOpcode != nil {
                        throw WSFrameError.interleavedDataFrame
                    }
                    if payloadLength > maxMessageBytes {
                        throw WSFrameError.messageTooLarge(
                            length: payloadLength,
                            limit: maxMessageBytes
                        )
                    }
                }
            }

            let totalFrameSize = headerSize + payloadLength
            if available < totalFrameSize {
                break
            }

            let payloadStart = readOffset + headerSize
            let payloadEnd = payloadStart + payloadLength
            let payload = copySlice(payloadStart..<payloadEnd)
            readOffset = payloadEnd

            if opcode.isControl {
                switch opcode {
                case .ping:
                    messages.append(.ping(payload))
                case .pong:
                    messages.append(.pong(payload))
                case .close:
                    messages.append(try parseClosePayload(payload))
                default:
                    break
                }
                continue
            }

            switch opcode {
            case .text, .binary:
                if fin {
                    messages.append(opcode == .text ? .text(payload) : .binary(payload))
                } else {
                    fragmentOpcode = opcode
                    fragmentBuffer.removeAll(keepingCapacity: true)
                    fragmentBuffer.append(payload)
                }
            case .continuation:
                fragmentBuffer.append(payload)
                if fin, let activeOpcode = fragmentOpcode {
                    let assembled = fragmentBuffer
                    fragmentOpcode = nil
                    fragmentBuffer = Data()
                    messages.append(activeOpcode == .text ? .text(assembled) : .binary(assembled))
                }
            default:
                break
            }
        }

        compactIfNeeded()
        return messages
    }

    private func byte(at index: Int) -> UInt8 {
        buffer[buffer.startIndex + index]
    }

    private func copySlice(_ range: Range<Int>) -> Data {
        if range.isEmpty {
            return Data()
        }
        let start = buffer.startIndex + range.lowerBound
        let end = buffer.startIndex + range.upperBound
        return Data(buffer[start..<end])
    }

    private mutating func compactIfNeeded() {
        if readOffset == 0 {
            return
        }
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
            return
        }
        if readOffset >= 65_536 && readOffset * 2 >= buffer.count {
            let start = buffer.startIndex + readOffset
            buffer = Data(buffer[start..<buffer.endIndex])
            readOffset = 0
        }
    }

    private func parseClosePayload(_ payload: Data) throws -> WSMessage {
        if payload.isEmpty {
            return .close(code: nil, reason: "")
        }
        if payload.count == 1 {
            throw WSFrameError.invalidClosePayloadLength(1)
        }

        let hi = UInt16(payload[payload.startIndex])
        let lo = UInt16(payload[payload.startIndex + 1])
        let code = (hi << 8) | lo
        let reasonSlice = payload[(payload.startIndex + 2)..<payload.endIndex]
        let reason = String(decoding: reasonSlice, as: UTF8.self)
        return .close(code: code, reason: reason)
    }

    static func truncateUTF8(_ string: String, maxBytes: Int) -> Data {
        let data = Data(string.utf8)
        if data.count <= maxBytes {
            return data
        }
        if maxBytes <= 0 {
            return Data()
        }

        var end = maxBytes
        // Back up over any trailing UTF-8 continuation bytes (10xxxxxx).
        while end > 0 && (data[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return Data(data.prefix(end))
    }
}
