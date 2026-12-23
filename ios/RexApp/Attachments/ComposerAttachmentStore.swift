import Foundation
import Observation

/// A local copy staged for upload. Staging copies out of the picker or security scope at pick
/// time, so a retry never needs the original again.
struct StagedAttachmentFile: Sendable, Equatable {
    let localURL: URL
    let fileName: String
    let contentType: String
}

struct ComposerAttachment: Identifiable, Equatable {
    enum Status: Equatable {
        case queued
        case uploading(Double)
        case uploaded(path: String, draftToken: String)
        case failed(reason: String)
    }

    let id: UUID
    let blockId: String
    let file: StagedAttachmentFile
    var status: Status

    /// The name on the Mac once uploaded, which the receiving side may have sanitized or
    /// de-duplicated; the picked name until then.
    var fileName: String {
        if case .uploaded(let path, _) = status {
            return (path as NSString).lastPathComponent
        }
        return file.fileName
    }

    var isFinished: Bool {
        if case .uploaded = status {
            return true
        }
        return false
    }
}

typealias BlockFileUploadHandler =
    @Sendable (
        _ blockId: String,
        _ file: StagedAttachmentFile,
        _ progress: @escaping BlockFileUploader.ProgressHandler
    ) async throws -> BlockFileUploadResponse

/// Composer attachments per block: a sequential upload queue plus the draft edits each finished
/// upload makes. Drafts are edited through `DraftStore`, and `draftRevision(for:)` tells a
/// visible composer to reload; nothing here ever sends. The edits are kept as values so a
/// composer mid-dictation can replay them (`draftEdits(for:from:to:)`).
@Observable
@MainActor
final class ComposerAttachmentStore {
    private(set) var attachmentsByBlockID: [String: [ComposerAttachment]] = [:]
    /// Every draft change made here, oldest first; the count is the block's draft revision.
    private(set) var draftEditsByBlockID: [String: [ComposerDraftEdit]] = [:]

    @ObservationIgnored private let draftStore: DraftStore
    @ObservationIgnored private var uploadHandler: BlockFileUploadHandler?
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    @ObservationIgnored private var queueGeneration = 0
    @ObservationIgnored private var activeUpload:
        (id: UUID, task: Task<BlockFileUploadResponse, Error>)?

    init(draftStore: DraftStore, uploadHandler: BlockFileUploadHandler? = nil) {
        self.draftStore = draftStore
        self.uploadHandler = uploadHandler
    }

    // MARK: Reads

    func attachments(for blockId: String) -> [ComposerAttachment] {
        attachmentsByBlockID[blockId] ?? []
    }

    func draftRevision(for blockId: String) -> Int {
        draftEditsByBlockID[blockId]?.count ?? 0
    }

    /// The edits that took the draft from revision `from` to revision `to`; empty when the
    /// range does not describe this block's history.
    func draftEdits(for blockId: String, from: Int, to: Int) -> [ComposerDraftEdit] {
        let edits = draftEditsByBlockID[blockId] ?? []
        guard from >= 0, from < to, to <= edits.count else {
            return []
        }
        return Array(edits[from..<to])
    }

    // MARK: Connection

    /// Points uploads at a new transport. Work aimed at the old one fails visibly with a retry,
    /// instead of silently landing on a different Mac.
    func connectionChanged(uploadHandler: BlockFileUploadHandler?) {
        activeUpload?.task.cancel()
        activeUpload = nil
        queueTask?.cancel()
        queueTask = nil
        self.uploadHandler = uploadHandler

        for (blockId, items) in attachmentsByBlockID {
            attachmentsByBlockID[blockId] = items.map { item in
                var updated = item
                switch item.status {
                case .queued, .uploading:
                    updated.status = .failed(reason: "Connection changed")
                case .uploaded, .failed:
                    break
                }
                return updated
            }
        }
    }

    // MARK: Mutations

    func enqueue(_ files: [StagedAttachmentFile], blockId: String) {
        guard !files.isEmpty else {
            return
        }

        let added = files.map { file in
            ComposerAttachment(id: UUID(), blockId: blockId, file: file, status: .queued)
        }
        attachmentsByBlockID[blockId, default: []].append(contentsOf: added)
        startQueueIfIdle()
    }

    func retry(_ id: UUID) {
        guard let current = attachment(id), case .failed = current.status else {
            return
        }
        setStatus(.queued, for: id)
        startQueueIfIdle()
    }

    func remove(_ id: UUID) {
        guard let removed = attachment(id) else {
            return
        }

        if activeUpload?.id == id {
            activeUpload?.task.cancel()
        }
        if case .uploaded(_, let token) = removed.status {
            editDraft(for: removed.blockId, .remove(token: token))
        }

        attachmentsByBlockID[removed.blockId]?.removeAll { $0.id == id }
        discardStagedFile(removed.file)
    }

    /// After a send the paths are in the agent's hands; their chips have done their job.
    func clearFinished(blockId: String) {
        attachmentsByBlockID[blockId]?.removeAll(where: \.isFinished)
    }

    // MARK: Queue

    private func startQueueIfIdle() {
        guard queueTask == nil else {
            return
        }
        queueGeneration += 1
        let generation = queueGeneration
        queueTask = Task { [weak self] in
            await self?.drainQueue(generation: generation)
        }
    }

    private func drainQueue(generation: Int) async {
        while !Task.isCancelled, let next = nextQueued() {
            await upload(next)
        }
        // A connection switch may already have started a newer drain; leave that one alone.
        if generation == queueGeneration {
            queueTask = nil
        }
    }

    private func nextQueued() -> ComposerAttachment? {
        for items in attachmentsByBlockID.values {
            if let queued = items.first(where: { $0.status == .queued }) {
                return queued
            }
        }
        return nil
    }

    private func upload(_ item: ComposerAttachment) async {
        guard let handler = uploadHandler else {
            setStatus(.failed(reason: "Not connected"), for: item.id)
            return
        }

        let id = item.id
        setStatus(.uploading(0), for: id)

        let progress: BlockFileUploader.ProgressHandler = { [weak self] fraction in
            Task { @MainActor in
                self?.updateProgress(fraction, for: id)
            }
        }
        let task = Task {
            try await handler(item.blockId, item.file, progress)
        }
        activeUpload = (id: id, task: task)
        let result = await task.result
        if activeUpload?.id == id {
            activeUpload = nil
        }

        switch result {
        case .success(let response):
            finishUpload(id, response: response)
        case .failure(let error):
            // A removed chip is already gone; a cancelled connection switch already failed it.
            guard !(error is CancellationError), attachment(id) != nil else {
                return
            }
            let reason = BlockFileUploadPolicy.failureReason(for: error)
            setStatus(.failed(reason: reason), for: id)
        }
    }

    private func finishUpload(_ id: UUID, response: BlockFileUploadResponse) {
        guard let item = attachment(id) else {
            return
        }

        let token = ComposerDraftEditor.token(forPath: response.path)
        setStatus(.uploaded(path: response.path, draftToken: token), for: id)
        editDraft(for: item.blockId, .insert(token: token))
        discardStagedFile(item.file)
    }

    private func updateProgress(_ fraction: Double, for id: UUID) {
        guard let item = attachment(id), case .uploading(let current) = item.status else {
            return
        }
        // Coarse steps keep SwiftUI from re-rendering the composer on every socket write.
        guard fraction >= 1 || fraction - current >= 0.02 else {
            return
        }
        setStatus(.uploading(fraction), for: id)
    }

    // MARK: Helpers

    private func attachment(_ id: UUID) -> ComposerAttachment? {
        for items in attachmentsByBlockID.values {
            if let match = items.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    private func setStatus(_ status: ComposerAttachment.Status, for id: UUID) {
        for (blockId, items) in attachmentsByBlockID {
            guard let index = items.firstIndex(where: { $0.id == id }) else {
                continue
            }
            attachmentsByBlockID[blockId]?[index].status = status
            return
        }
    }

    private func editDraft(for blockId: String, _ edit: ComposerDraftEdit) {
        let current = draftStore.draft(for: blockId)
        let next = edit.applied(to: current)
        guard next != current else {
            return
        }
        draftStore.setDraft(next, for: blockId)
        draftEditsByBlockID[blockId, default: []].append(edit)
    }

    private func discardStagedFile(_ file: StagedAttachmentFile) {
        AttachmentStaging.discard(file.localURL)
    }
}
