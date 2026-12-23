import Foundation

extension BridgeTransport {
    /// Nonisolated so a long upload never queues behind the actor's socket work.
    public nonisolated func uploadBlockFile(
        blockId: String,
        fileURL: URL,
        fileName: String,
        contentType: String,
        progress: @escaping BlockFileUploader.ProgressHandler
    ) async throws -> BlockFileUploadResponse {
        try await fileUploader.upload(
            blockId: blockId,
            fileURL: fileURL,
            fileName: fileName,
            contentType: contentType,
            progress: progress
        )
    }
}
