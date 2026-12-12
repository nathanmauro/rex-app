import AppKit
import Foundation
import ImageIO
import QuickLookUI
import RexCore
import UniformTypeIdentifiers

/// Immutable cache payload box stored inside `NSCache` (safe across actor boundaries).
private final class CachedMediaEntry: NSObject, @unchecked Sendable {
    let data: Data
    let mimeType: String

    init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

public struct MediaPayload: Equatable, Sendable {
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// 64 MB memory-bounded media cache with `ImageIO` downsampling to max **1,120 px** wide for
/// inline `WKWebView` display (§3.2) plus full-resolution temp file export for native Quick Look.
public actor MediaCache {
    public static let memoryLimitBytes = 64 * 1024 * 1024
    public static let inlineMaxPixelWidth = 1_120

    private let inlineCache: NSCache<NSString, CachedMediaEntry>
    private let fullResCache: NSCache<NSString, CachedMediaEntry>
    private let quickLookDirectory: URL
    private var provider: any LensDataProviding
    private var inFlightInline: [String: Task<MediaPayload, Error>] = [:]
    private var inFlightFull: [String: Task<MediaPayload, Error>] = [:]
    private var quickLookFiles: [String: URL] = [:]

    public init(provider: any LensDataProviding) {
        self.provider = provider

        let inline = NSCache<NSString, CachedMediaEntry>()
        inline.totalCostLimit = Self.memoryLimitBytes
        inline.countLimit = 256
        self.inlineCache = inline

        let full = NSCache<NSString, CachedMediaEntry>()
        full.totalCostLimit = Self.memoryLimitBytes / 2
        full.countLimit = 48
        self.fullResCache = full

        self.quickLookDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dev.nathan.rex.mac.quicklook", isDirectory: true)
    }

    public func updateProvider(_ next: any LensDataProviding) {
        provider = next
        inlineCache.removeAllObjects()
        fullResCache.removeAllObjects()
        for task in inFlightInline.values {
            task.cancel()
        }
        inFlightInline.removeAll()
        for task in inFlightFull.values {
            task.cancel()
        }
        inFlightFull.removeAll()
    }

    public func clearMemory() {
        inlineCache.removeAllObjects()
        fullResCache.removeAllObjects()
    }

    /// Returns a downsampled (≤ 1,120 px wide) image or unmodified `text/plain` kind-4 payload
    /// ready to be served via `rexlens://media/<blockId>/<mediaId>`.
    public func inlinePayload(blockId: String, mediaId: String) async throws -> MediaPayload {
        let key = cacheKey(blockId: blockId, mediaId: mediaId)
        if let hit = inlineCache.object(forKey: key as NSString) {
            return MediaPayload(data: hit.data, mimeType: hit.mimeType)
        }

        if let existing = inFlightInline[key] {
            return try await existing.value
        }

        let currentProvider = provider
        let task = Task<MediaPayload, Error> {
            let raw = try await currentProvider.fetchMediaData(blockId: blockId, mediaId: mediaId)
            let normalizedMIME = LensMediaPolicy.normalizeMIMEType(raw.mimeType)
            guard LensMediaPolicy.isAllowedMIMEType(normalizedMIME) else {
                throw RexAPIError(
                    statusCode: 415,
                    code: "unsupported_media_type",
                    message: "Disallowed media MIME '\(raw.mimeType)'.",
                    retryable: false,
                    draftPreview: nil
                )
            }
            guard raw.data.count <= LensMediaPolicy.maxMediaBytes else {
                throw RexAPIError(
                    statusCode: 413,
                    code: "media_too_large",
                    message: "Media exceeds 16 MiB cap.",
                    retryable: false,
                    draftPreview: nil
                )
            }

            if LensMediaPolicy.isImageMIMEType(normalizedMIME) {
                return Self.downsampleImageIfNeeded(
                    data: raw.data,
                    mimeType: normalizedMIME,
                    maxWidth: Self.inlineMaxPixelWidth
                )
            }
            return MediaPayload(data: raw.data, mimeType: "text/plain; charset=utf-8")
        }

        inFlightInline[key] = task
        defer { inFlightInline.removeValue(forKey: key) }

        let result = try await task.value
        let box = CachedMediaEntry(data: result.data, mimeType: result.mimeType)
        inlineCache.setObject(box, forKey: key as NSString, cost: max(1, result.data.count))
        return result
    }

    /// Fetches the unmodified full-resolution payload and writes it into a scoped temp file for
    /// native macOS `QLPreviewPanel` (Quick Look).
    public func quickLookFileURL(
        blockId: String,
        mediaId: String,
        suggestedLabel: String?
    ) async throws -> URL {
        let key = cacheKey(blockId: blockId, mediaId: mediaId)
        if let existingURL = quickLookFiles[key],
            FileManager.default.fileExists(atPath: existingURL.path)
        {
            return existingURL
        }

        let full = try await fullPayload(blockId: blockId, mediaId: mediaId)
        let ext = Self.fileExtension(for: full.mimeType)
        let safeStem = Self.sanitizedFilenameStem(suggestedLabel ?? mediaId)
        let digest = LensFormatting.stableFallbackPatchHash(key)
            .replacingOccurrences(of: ":", with: "-")
        let filename = "\(safeStem)-\(digest).\(ext)"

        let fm = FileManager.default
        if !fm.fileExists(atPath: quickLookDirectory.path) {
            try fm.createDirectory(at: quickLookDirectory, withIntermediateDirectories: true)
        }

        let targetURL = quickLookDirectory.appendingPathComponent(filename)
        try full.data.write(to: targetURL, options: [.atomic])
        quickLookFiles[key] = targetURL
        return targetURL
    }

    /// Removes temporary Quick Look files exported during the session.
    public func cleanupQuickLookFiles() {
        quickLookFiles.removeAll()
        try? FileManager.default.removeItem(at: quickLookDirectory)
    }

    private func fullPayload(blockId: String, mediaId: String) async throws -> MediaPayload {
        let key = cacheKey(blockId: blockId, mediaId: mediaId)
        if let hit = fullResCache.object(forKey: key as NSString) {
            return MediaPayload(data: hit.data, mimeType: hit.mimeType)
        }
        if let existing = inFlightFull[key] {
            return try await existing.value
        }

        let currentProvider = provider
        let task = Task<MediaPayload, Error> {
            let raw = try await currentProvider.fetchMediaData(blockId: blockId, mediaId: mediaId)
            let normalized = LensMediaPolicy.normalizeMIMEType(raw.mimeType)
            guard LensMediaPolicy.isAllowedMIMEType(normalized) else {
                throw RexAPIError(
                    statusCode: 415,
                    code: "unsupported_media_type",
                    message: "Disallowed media MIME '\(raw.mimeType)'.",
                    retryable: false,
                    draftPreview: nil
                )
            }
            guard raw.data.count <= LensMediaPolicy.maxMediaBytes else {
                throw RexAPIError(
                    statusCode: 413,
                    code: "media_too_large",
                    message: "Media exceeds 16 MiB cap.",
                    retryable: false,
                    draftPreview: nil
                )
            }
            return MediaPayload(data: raw.data, mimeType: normalized)
        }

        inFlightFull[key] = task
        defer { inFlightFull.removeValue(forKey: key) }

        let result = try await task.value
        let box = CachedMediaEntry(data: result.data, mimeType: result.mimeType)
        fullResCache.setObject(box, forKey: key as NSString, cost: max(1, result.data.count))
        return result
    }

    private func cacheKey(blockId: String, mediaId: String) -> String {
        "\(blockId)\u{0000}\(mediaId)"
    }

    /// Uses `ImageIO` thumbnail generation to downsample oversized images without decoding the
    /// full uncompressed bitmap into RAM. Preserves small images and animated GIFs unmodified.
    public static func downsampleImageIfNeeded(
        data: Data,
        mimeType: String,
        maxWidth: Int = inlineMaxPixelWidth
    ) -> MediaPayload {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return MediaPayload(data: data, mimeType: mimeType)
        }

        // Preserve animated GIFs directly if frame count > 1.
        if mimeType == "image/gif", CGImageSourceGetCount(source) > 1 {
            return MediaPayload(data: data, mimeType: mimeType)
        }

        guard
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let pixelWidth = props[kCGImagePropertyPixelWidth] as? Int,
            let pixelHeight = props[kCGImagePropertyPixelHeight] as? Int,
            pixelWidth > maxWidth,
            pixelHeight > 0
        else {
            return MediaPayload(data: data, mimeType: mimeType)
        }

        // `kCGImageSourceThumbnailMaxPixelSize` bounds the longest edge; compute the exact edge
        // size so width scales cleanly to `maxWidth` even for tall portrait screenshots.
        let targetHeight = Int(
            (Double(pixelHeight) * Double(maxWidth) / Double(pixelWidth)).rounded())
        let maxPixelSize = max(maxWidth, min(targetHeight, maxWidth * 4))

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            return MediaPayload(data: data, mimeType: mimeType)
        }

        let preferJPEG = (mimeType == "image/jpeg")
        let uti = (preferJPEG ? UTType.jpeg : UTType.png).identifier as CFString
        let outMIME = preferJPEG ? "image/jpeg" : "image/png"

        let destinationData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(destinationData, uti, 1, nil)
        else {
            return MediaPayload(data: data, mimeType: mimeType)
        }

        let destOptions: [CFString: Any] =
            preferJPEG ? [kCGImageDestinationLossyCompressionQuality: 0.86] : [:]
        CGImageDestinationAddImage(destination, thumbnail, destOptions as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            return MediaPayload(data: data, mimeType: mimeType)
        }

        return MediaPayload(data: destinationData as Data, mimeType: outMIME)
    }

    private static func fileExtension(for mimeType: String) -> String {
        switch LensMediaPolicy.normalizeMIMEType(mimeType) {
        case "image/png": "png"
        case "image/jpeg": "jpg"
        case "image/webp": "webp"
        case "image/gif": "gif"
        default: "txt"
        }
    }

    private static func sanitizedFilenameStem(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).deletingPathExtension().lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let stem = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return stem.isEmpty ? "rex-media" : String(stem.prefix(48))
    }
}

// MARK: - Native Quick Look Presenter

private final class LensPreviewItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String?) {
        self.previewItemURL = url
        self.previewItemTitle = title
    }
}

/// Presents full-resolution inline transcript screenshots in native macOS Quick Look (`QLPreviewPanel`).
@MainActor
public final class LensQuickLookController: NSObject, QLPreviewPanelDataSource,
    QLPreviewPanelDelegate
{
    public static let shared = LensQuickLookController()

    private var currentItem: LensPreviewItem?

    public func present(url: URL, title: String?) {
        currentItem = LensPreviewItem(url: url, title: title)
        guard let panel = QLPreviewPanel.shared() else {
            NSWorkspace.shared.open(url)
            return
        }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    public nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            currentItem == nil ? 0 : 1
        }
    }

    public nonisolated func previewPanel(
        _ panel: QLPreviewPanel!,
        previewItemAt index: Int
    ) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            currentItem
        }
    }
}
