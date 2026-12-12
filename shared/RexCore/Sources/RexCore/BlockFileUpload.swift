import Foundation
import UniformTypeIdentifiers

// Phone -> Mac file attach: `POST /api/blocks/{blockId}/files?name=<name>` with the raw bytes as
// the body. The bridge writes the file next to the terminal and replies with its absolute path,
// which the composer drops into the draft for the agent to read.

/// Bridge reply for a finished upload.
public struct BlockFileUploadResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    /// Final name on disk; the Mac may sanitize or de-duplicate the picked name.
    public let name: String
    public let bytes: Int
    /// Absolute path on the machine that runs the terminal.
    public let path: String

    public init(ok: Bool = true, blockId: String, name: String, bytes: Int, path: String) {
        self.ok = ok
        self.blockId = blockId
        self.name = name
        self.bytes = bytes
        self.path = path
    }
}

// MARK: - Policy

public enum BlockFileUploadPolicy {
    /// Token in `GET /api/health` `capabilities` when the bridge accepts uploads.
    public static let capability = "block-files"

    /// Bridge-side body limit; checked locally so a too-big file fails before it is sent.
    public static let maxBytes = 64 * 1024 * 1024

    /// Idle timeout per request: a stalled link fails after this long without progress.
    public static let requestTimeout: TimeInterval = 120

    /// Whole-transfer ceiling: 64 MiB over a slow tailnet hop can take minutes.
    public static let resourceTimeout: TimeInterval = 600

    public static let fallbackContentType = "application/octet-stream"

    public static func bridgeSupportsUploads(capabilities: [String]?) -> Bool {
        capabilities?.contains(capability) == true
    }

    /// Whether the composer should offer the paperclip for `block` on this connection.
    public static func isAttachAvailable(
        mode: TransportMode,
        capabilities: [String]?,
        block: BlockSummary
    ) -> Bool {
        // Herdr marks panes that refuse guest input; nil means the backend does not say.
        guard block.supportsGuestTyping != false else {
            return false
        }

        switch mode {
        case .demo:
            return true
        case .bridge:
            return bridgeSupportsUploads(capabilities: capabilities)
        case .direct:
            return false
        }
    }

    public static func contentType(forFileName fileName: String) -> String {
        let fileExtension = (fileName as NSString).pathExtension
        guard !fileExtension.isEmpty,
            let type = UTType(filenameExtension: fileExtension),
            let mimeType = type.preferredMIMEType
        else {
            return fallbackContentType
        }
        return mimeType
    }

    public static func tooLargeError(byteCount: Int) -> RexAPIError {
        RexAPIError(
            statusCode: 413,
            code: "payload_too_large",
            message: "File is \(byteCount) bytes; the limit is \(maxBytes).",
            retryable: false,
            draftPreview: nil
        )
    }

    /// Short reason for a failed chip; the composer has room for a few words only.
    public static func failureReason(for error: Error) -> String {
        guard let apiError = error as? RexAPIError else {
            return "Upload failed"
        }

        switch apiError.code {
        case "payload_too_large":
            return "Too large (64 MB max)"
        case "not_found":
            return "Session is gone"
        case "rex_unavailable":
            return "Mac could not save it"
        case "invalid_request":
            return "Bridge rejected it"
        case "unsupported":
            return "Not supported here"
        case "file_unreadable":
            return "Could not read file"
        case "timed_out":
            return "Timed out"
        case "network_error":
            return "Network error"
        default:
            return apiError.statusCode >= 500 ? "Bridge error" : "Upload failed"
        }
    }
}

// MARK: - Request & Response

public enum BlockFileUploadRequest {
    public static func make(
        baseURL: URL,
        blockId: String,
        fileName: String,
        contentType: String
    ) throws -> URLRequest {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        let encodedName = encodeQueryValue(fileName)
        let urlString =
            baseURL.absoluteString + "/api/blocks/\(encodedBlock)/files?name=\(encodedName)"

        guard let url = URL(string: urlString) else {
            throw RexAPIError(
                statusCode: 0,
                code: "invalid_request",
                message: "Could not build an upload URL for \(fileName).",
                retryable: false,
                draftPreview: nil
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = BlockFileUploadPolicy.requestTimeout
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    /// RFC 3986 unreserved characters only. `URLQueryItem` leaves `+`, `&`, `=` and `/` alone,
    /// and the bridge's form-style decoder would read a bare `+` as a space.
    public static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "abcdefghijklmnopqrstuvwxyz")
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        allowed.insert(charactersIn: "0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Maps an HTTP reply to the decoded body or the bridge's error envelope.
    public static func decodeResponse(
        statusCode: Int,
        data: Data
    ) throws -> BlockFileUploadResponse {
        let decoder = JSONDecoder()

        guard (200..<300).contains(statusCode) else {
            throw errorFromEnvelope(statusCode: statusCode, data: data, decoder: decoder)
        }

        do {
            return try decoder.decode(BlockFileUploadResponse.self, from: data)
        } catch {
            throw RexAPIError(
                statusCode: statusCode,
                code: "decode_error",
                message: "Unexpected upload reply: \(error.localizedDescription)",
                retryable: false,
                draftPreview: nil
            )
        }
    }

    private static func errorFromEnvelope(
        statusCode: Int,
        data: Data,
        decoder: JSONDecoder
    ) -> RexAPIError {
        if let envelope = try? decoder.decode(BridgeErrorEnvelope.self, from: data) {
            return RexAPIError(
                statusCode: statusCode,
                code: envelope.error.code,
                message: envelope.error.message,
                retryable: envelope.error.retryable,
                draftPreview: nil
            )
        }

        // A proxy in front of the bridge can answer 413 without the JSON envelope.
        let code = statusCode == 413 ? "payload_too_large" : "http_\(statusCode)"
        return RexAPIError(
            statusCode: statusCode,
            code: code,
            message: "Bridge returned HTTP \(statusCode).",
            retryable: statusCode >= 500 || statusCode == 429,
            draftPreview: nil
        )
    }
}

// MARK: - Uploader

/// Streams a file from disk to the bridge with byte-level progress.
public struct BlockFileUploader: Sendable {
    public typealias ProgressHandler = @Sendable (Double) -> Void

    let baseURL: URL
    let session: URLSession

    public init(baseURL: URL, session: URLSession = BlockFileUploader.makeSession()) {
        self.baseURL = baseURL
        self.session = session
    }

    /// A dedicated session: the bridge transport's shared one caps whole requests at 60 s.
    public static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = BlockFileUploadPolicy.requestTimeout
        config.timeoutIntervalForResource = BlockFileUploadPolicy.resourceTimeout
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    public static func fileSize(at fileURL: URL) throws -> Int {
        do {
            let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
            return values.fileSize ?? 0
        } catch {
            throw RexAPIError(
                statusCode: 0,
                code: "file_unreadable",
                message: "Could not read \(fileURL.lastPathComponent).",
                retryable: false,
                draftPreview: nil
            )
        }
    }

    public func upload(
        blockId: String,
        fileURL: URL,
        fileName: String,
        contentType: String,
        progress: @escaping ProgressHandler
    ) async throws -> BlockFileUploadResponse {
        let byteCount = try Self.fileSize(at: fileURL)
        guard byteCount <= BlockFileUploadPolicy.maxBytes else {
            throw BlockFileUploadPolicy.tooLargeError(byteCount: byteCount)
        }

        let request = try BlockFileUploadRequest.make(
            baseURL: baseURL,
            blockId: blockId,
            fileName: fileName,
            contentType: contentType
        )
        let delegate = UploadProgressDelegate(onProgress: progress)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(
                for: request,
                fromFile: fileURL,
                delegate: delegate
            )
        } catch {
            throw Self.mapTransportError(error)
        }

        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try BlockFileUploadRequest.decodeResponse(statusCode: statusCode, data: data)
    }

    static func mapTransportError(_ error: Error) -> Error {
        guard let urlError = error as? URLError else {
            return error is CancellationError
                ? error : RexAPIError.network(error.localizedDescription)
        }

        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            return RexAPIError(
                statusCode: 0,
                code: "timed_out",
                message: "Upload timed out.",
                retryable: true,
                draftPreview: nil
            )
        default:
            return RexAPIError.network(urlError.localizedDescription)
        }
    }
}

/// Per-task delegate so progress reaches the caller without a session-wide delegate.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let onProgress: BlockFileUploader.ProgressHandler

    init(onProgress: @escaping BlockFileUploader.ProgressHandler) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else {
            return
        }
        let fraction = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        onProgress(min(1, max(0, fraction)))
    }
}
