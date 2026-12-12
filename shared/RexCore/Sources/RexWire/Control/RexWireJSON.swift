import Foundation

/// Typed errors emitted by the clean-room `RexWire` transport stack.
public enum RexWireError: Error, Equatable, Sendable, LocalizedError {
    case invalidTicket(String)
    case invalidHandshake(String)
    case unexpectedProtocol(expected: String, actual: String)
    case helloTooLarge(byteCount: Int, limit: Int)
    case messageTooLarge(byteCount: Int, limit: Int)
    case notConnected(String)
    case closed(code: UInt16?, reason: String)
    case timedOut(String)
    case sequenceGap(expected: UInt64, actual: UInt64)
    case rpcFailed(code: String, message: String, status: Int?)
    case dataRejected(code: UInt8, reason: RexDataRejectReason?)
    case protocolViolation(String)
    case emptyBlockIDs
    case invalidGrid(cols: Int, rows: Int)
    case encodingFailed(String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTicket(let msg):
            return "Invalid Rex data ticket: \(msg)"
        case .invalidHandshake(let msg):
            return "Invalid Rex handshake: \(msg)"
        case .unexpectedProtocol(let expected, let actual):
            return "Unexpected protocol '\(actual)' (expected '\(expected)')"
        case .helloTooLarge(let count, let limit):
            return "Rex hello frame is \(count) bytes (limit \(limit))"
        case .messageTooLarge(let count, let limit):
            return "Rex message is \(count) bytes (limit \(limit))"
        case .notConnected(let detail):
            return "Not connected to Rex server: \(detail)"
        case .closed(let code, let reason):
            let codeText = code.map(String.init) ?? "none"
            return "Rex WebSocket closed (code=\(codeText), reason=\(reason))"
        case .timedOut(let detail):
            return "Rex operation timed out: \(detail)"
        case .sequenceGap(let expected, let actual):
            return "Rex control seq gap (expected <= \(expected), got \(actual))"
        case .rpcFailed(let code, let message, _):
            return "Rex RPC failed [\(code)]: \(message)"
        case .dataRejected(let code, let reason):
            let name = reason?.description ?? "unknown"
            return "Rex data handshake rejected: \(name) (0x\(String(code, radix: 16)))"
        case .protocolViolation(let msg):
            return "Rex protocol violation: \(msg)"
        case .emptyBlockIDs:
            return "block_ids must contain at least one non-empty block ID"
        case .invalidGrid(let cols, let rows):
            return "Invalid terminal grid \(cols)x\(rows)"
        case .encodingFailed(let msg):
            return "JSON encoding failed: \(msg)"
        case .decodingFailed(let msg):
            return "JSON decoding failed: \(msg)"
        }
    }
}

/// Strictly `Sendable` dynamic JSON value for wire RPC envelopes without `Any`.
public enum JSONValue: Equatable, Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }

        if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
            return
        }

        if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
            return
        }

        if let uintVal = try? container.decode(UInt64.self) {
            self = .uint(uintVal)
            return
        }

        if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
            return
        }

        if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
            return
        }

        if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
            return
        }

        if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
            return
        }

        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported JSON value"
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .uint(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v):
            return Int(exactly: v)
        case .uint(let v):
            return Int(exactly: v)
        default:
            return nil
        }
    }

    public var uint64Value: UInt64? {
        switch self {
        case .uint(let v):
            return v
        case .int(let v) where v >= 0:
            return UInt64(v)
        default:
            return nil
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let obj) = self { return obj }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

/// Shared JSON encoding helper enforcing RFC 8259 serialization and UTF-8 wire size limits.
enum RexWireJSON {
    static func encodeData<T: Encodable>(_ value: T, sortedKeys: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting =
            sortedKeys ? [.sortedKeys, .withoutEscapingSlashes] : [.withoutEscapingSlashes]

        do {
            return try encoder.encode(value)
        } catch {
            throw RexWireError.encodingFailed(error.localizedDescription)
        }
    }

    static func encodeCheckedText<T: Encodable>(
        _ value: T,
        maxBytes: Int,
        sortedKeys: Bool = false
    ) throws -> Data {
        let data = try encodeData(value, sortedKeys: sortedKeys)

        if data.count > maxBytes {
            throw RexWireError.messageTooLarge(byteCount: data.count, limit: maxBytes)
        }

        return data
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()

        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw RexWireError.decodingFailed(error.localizedDescription)
        }
    }
}

extension RexWireError {
    /// The target block or session no longer exists server-side (`not_found` / 404).
    public var isNotFound: Bool {
        guard case .rpcFailed(let code, _, let status) = self else { return false }
        return code == "not_found" || status == 404
    }

    /// Disowning a block that is already closed answers `bad_request` (400) or `not_found` (404).
    /// Either way there is no claim left to release, so callers treat it as success.
    public var isClaimAlreadyGone: Bool {
        guard case .rpcFailed(let code, _, let status) = self else { return false }
        return isNotFound || code == "bad_request" || status == 400
    }
}

extension Error {
    var isRexNotFound: Bool {
        (self as? RexWireError)?.isNotFound ?? false
    }

    var isRexClaimAlreadyGone: Bool {
        (self as? RexWireError)?.isClaimAlreadyGone ?? false
    }
}
