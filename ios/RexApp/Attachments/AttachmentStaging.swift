import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Copies picked files into the app's temp area so uploads and retries do not depend on picker
/// lifetimes or security-scoped access.
enum AttachmentStaging {
    static var rootDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RexUploads", isDirectory: true)
    }

    /// One folder per file keeps the original name intact even when two picks share it.
    static func makeStagingURL(fileName: String) throws -> URL {
        let folder = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(safeLocalName(fileName))
    }

    static func discard(_ stagedURL: URL) {
        let folder = stagedURL.deletingLastPathComponent()
        guard
            folder.deletingLastPathComponent().standardizedFileURL
                == rootDirectory.standardizedFileURL
        else {
            return
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Leftovers from a previous run (crash, kill mid-upload) are never retried.
    static func purgeAll() {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    /// Stages a `fileImporter` URL while holding its security scope.
    static func stageImportedFile(at url: URL) throws -> StagedAttachmentFile {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let fileName = url.lastPathComponent
        let destination = try makeStagingURL(fileName: fileName)
        try FileManager.default.copyItem(at: url, to: destination)

        return StagedAttachmentFile(
            localURL: destination,
            fileName: fileName,
            contentType: BlockFileUploadPolicy.contentType(forFileName: fileName)
        )
    }

    static func stagePhoto(
        _ item: PhotosPickerItem,
        pickedAt: Date
    ) async throws -> StagedAttachmentFile {
        guard let picked = try await item.loadTransferable(type: PickedPhotoFile.self) else {
            throw CocoaError(.fileReadUnknown)
        }

        let fileName = AttachmentNaming.pickedPhotoName(
            receivedName: picked.receivedName,
            date: pickedAt
        )
        return StagedAttachmentFile(
            localURL: picked.stagedURL,
            fileName: fileName,
            contentType: BlockFileUploadPolicy.contentType(forFileName: fileName)
        )
    }

    /// The upload sends the display name separately; the on-disk copy only needs to be valid.
    private static func safeLocalName(_ fileName: String) -> String {
        let cleaned = fileName.replacingOccurrences(of: "/", with: "_")
        return cleaned.isEmpty ? "file" : cleaned
    }
}

/// Receives a photo or video from `PhotosPicker` as a file, so large picks never sit in memory.
struct PickedPhotoFile: Transferable {
    let stagedURL: URL
    let receivedName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try stage(received)
        }
        FileRepresentation(importedContentType: .movie) { received in
            try stage(received)
        }
        FileRepresentation(importedContentType: .item) { received in
            try stage(received)
        }
    }

    /// The received file is deleted when the closure returns, so copy it out first.
    private static func stage(_ received: ReceivedTransferredFile) throws -> PickedPhotoFile {
        let receivedName = received.file.lastPathComponent
        let destination = try AttachmentStaging.makeStagingURL(fileName: receivedName)
        try FileManager.default.copyItem(at: received.file, to: destination)
        return PickedPhotoFile(stagedURL: destination, receivedName: receivedName)
    }
}
