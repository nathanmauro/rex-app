import Foundation
import RexCore
import WebKit

/// Sandboxed `rexlens://` URL scheme handler (§3.4):
/// - `rexlens://app/<file>` serves ONLY bundled `index.html`, `lens.css`, and `lens.js` with a
///   strict zero-network Content-Security-Policy header.
/// - `rexlens://media/<blockId>/<mediaId>` proxies media natively through `MediaCache`
///   (ImageIO downsampled to max 1,120 px wide, SVG strictly blocked).
@MainActor
public final class LensSchemeHandler: NSObject, WKURLSchemeHandler {
    public static let scheme = "rexlens"
    public static let appOrigin = "rexlens://app"
    public static let indexURL = URL(string: "rexlens://app/index.html")!

    public static let appCSP =
        "default-src 'none'; script-src rexlens://app; style-src rexlens://app; "
        + "img-src rexlens://media; connect-src 'none'; frame-src 'none'; "
        + "object-src 'none'; base-uri 'none'; form-action 'none'"

    public static let mediaCSP = "default-src 'none'; sandbox"

    private static let allowedAppAssets: [String: (name: String, ext: String, mime: String)] = [
        "index.html": ("index", "html", "text/html; charset=utf-8"),
        "lens.css": ("lens", "css", "text/css; charset=utf-8"),
        "lens.js": ("lens", "js", "application/javascript; charset=utf-8"),
    ]

    private let bundle: Bundle
    private var mediaCache: MediaCache
    private var inFlightTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stoppedTasks: Set<ObjectIdentifier> = []

    public init(mediaCache: MediaCache, bundle: Bundle = .main) {
        self.mediaCache = mediaCache
        self.bundle = bundle
        super.init()
    }

    public func updateMediaCache(_ next: MediaCache) {
        mediaCache = next
    }

    // MARK: - WKURLSchemeHandler

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskKey = ObjectIdentifier(urlSchemeTask)
        stoppedTasks.remove(taskKey)

        guard let url = urlSchemeTask.request.url,
            url.scheme?.lowercased() == Self.scheme,
            let host = url.host?.lowercased()
        else {
            finishStatus(404, url: urlSchemeTask.request.url ?? Self.indexURL, task: urlSchemeTask)
            return
        }

        switch host {
        case "app":
            serveAppAsset(url: url, task: urlSchemeTask)

        case "media":
            serveMedia(url: url, task: urlSchemeTask, taskKey: taskKey)

        default:
            finishStatus(404, url: url, task: urlSchemeTask)
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskKey = ObjectIdentifier(urlSchemeTask)
        stoppedTasks.insert(taskKey)
        inFlightTasks.removeValue(forKey: taskKey)?.cancel()
    }

    // MARK: - Asset Serving (`rexlens://app/<file>`)

    private func serveAppAsset(url: URL, task: any WKURLSchemeTask) {
        let trimmed = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.contains("/"),
            !trimmed.contains(".."),
            let descriptor = Self.allowedAppAssets[trimmed],
            let assetURL = resolveBundledWebAsset(name: descriptor.name, ext: descriptor.ext),
            let data = try? Data(contentsOf: assetURL)
        else {
            finishStatus(404, url: url, task: task)
            return
        }

        let headers: [String: String] = [
            "Content-Type": descriptor.mime,
            "Content-Length": String(data.count),
            "Content-Security-Policy": Self.appCSP,
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "no-store",
        ]
        deliver(data: data, statusCode: 200, headers: headers, url: url, task: task)
    }

    /// Checks `subdirectory: "web"`, `subdirectory: "Lens/web"`, and flattened root so Xcode 77
    /// synchronized resource groups resolve reliably regardless of flattening mode.
    private func resolveBundledWebAsset(name: String, ext: String) -> URL? {
        bundle.url(forResource: name, withExtension: ext, subdirectory: "web")
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Lens/web")
            ?? bundle.url(forResource: name, withExtension: ext)
    }

    // MARK: - Media Proxy (`rexlens://media/<blockId>/<mediaId>`)

    private func serveMedia(
        url: URL,
        task: any WKURLSchemeTask,
        taskKey: ObjectIdentifier
    ) {
        guard let (blockId, mediaId) = Self.parseMediaPath(url: url) else {
            finishStatus(404, url: url, task: task)
            return
        }

        let cache = mediaCache
        let asyncTask = Task { @MainActor [weak self] in
            do {
                let payload = try await cache.inlinePayload(blockId: blockId, mediaId: mediaId)
                guard let self, !Task.isCancelled, !self.stoppedTasks.remove(taskKey).isNotNil
                else {
                    return
                }
                self.inFlightTasks.removeValue(forKey: taskKey)

                let normalized = LensMediaPolicy.normalizeMIMEType(payload.mimeType)
                guard LensMediaPolicy.isAllowedMIMEType(normalized) else {
                    self.finishStatus(415, url: url, task: task)
                    return
                }

                let headers: [String: String] = [
                    "Content-Type": payload.mimeType,
                    "Content-Length": String(payload.data.count),
                    "Content-Security-Policy": Self.mediaCSP,
                    "X-Content-Type-Options": "nosniff",
                    "Cache-Control": "private, max-age=31536000, immutable",
                ]
                self.deliver(
                    data: payload.data, statusCode: 200, headers: headers, url: url, task: task)
            } catch {
                guard let self, !Task.isCancelled, !self.stoppedTasks.remove(taskKey).isNotNil
                else {
                    return
                }
                self.inFlightTasks.removeValue(forKey: taskKey)
                let code = (error as? RexAPIError)?.statusCode ?? 404
                let safeCode = (code == 413 || code == 415) ? code : 404
                self.finishStatus(safeCode, url: url, task: task)
            }
        }
        inFlightTasks[taskKey] = asyncTask
    }

    /// Parses raw percent-encoded path segments so `block%3A...` never splits improperly and
    /// path traversal attempts (`..`, embedded `/`, NUL) are rejected with `nil`.
    public static func parseMediaPath(url: URL) -> (blockId: String, mediaId: String)? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let rawPath = components.percentEncodedPath
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        guard segments.count == 2,
            let blockId = String(segments[0]).removingPercentEncoding,
            let mediaId = String(segments[1]).removingPercentEncoding,
            isValidSegment(blockId),
            isValidSegment(mediaId)
        else {
            return nil
        }
        return (blockId, mediaId)
    }

    private static func isValidSegment(_ value: String) -> Bool {
        !value.isEmpty
            && value.count <= 256
            && !value.contains("/")
            && !value.contains("\\")
            && !value.contains("..")
            && !value.contains("\0")
    }

    // MARK: - Response Delivery

    private func deliver(
        data: Data,
        statusCode: Int,
        headers: [String: String],
        url: URL,
        task: any WKURLSchemeTask
    ) {
        guard
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )
        else {
            task.didFailWithError(URLError(.cannotLoadFromNetwork))
            return
        }
        task.didReceive(response)
        if !data.isEmpty {
            task.didReceive(data)
        }
        task.didFinish()
    }

    private func finishStatus(_ statusCode: Int, url: URL, task: any WKURLSchemeTask) {
        let headers: [String: String] = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": "0",
            "Content-Security-Policy": Self.mediaCSP,
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "no-store",
        ]
        deliver(data: Data(), statusCode: statusCode, headers: headers, url: url, task: task)
    }
}

extension Optional {
    fileprivate var isNotNil: Bool { self != nil }
}
