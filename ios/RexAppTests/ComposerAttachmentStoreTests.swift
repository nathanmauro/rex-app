import Foundation
import XCTest

@testable import RexApp

/// Scripted stand-in for the transport upload call.
private final class FakeUploader: @unchecked Sendable {
    enum Outcome {
        case succeed(path: String)
        case fail(RexAPIError)
        case hang
    }

    private let lock = NSLock()
    private var outcomes: [String: [Outcome]] = [:]
    private var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var calls: [String] = []

    func script(_ fileName: String, _ sequence: [Outcome]) {
        lock.lock()
        defer { lock.unlock() }
        outcomes[fileName] = sequence
    }

    var handler: BlockFileUploadHandler {
        { [self] blockId, file, progress in
            let outcome = begin(file.fileName)
            defer { end() }

            progress(0.5)
            try await Task.sleep(for: .milliseconds(20))

            switch outcome {
            case .succeed(let path):
                progress(1)
                return BlockFileUploadResponse(
                    blockId: blockId,
                    name: file.fileName,
                    bytes: 1,
                    path: path
                )
            case .fail(let error):
                throw error
            case .hang:
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
        }
    }

    private func begin(_ fileName: String) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        calls.append(fileName)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        let next = outcomes[fileName]?.first ?? .succeed(path: "/files/\(fileName)")
        if outcomes[fileName]?.isEmpty == false {
            outcomes[fileName]?.removeFirst()
        }
        return next
    }

    private func end() {
        lock.lock()
        defer { lock.unlock() }
        inFlight -= 1
    }
}

@MainActor
final class ComposerAttachmentStoreTests: XCTestCase {
    private let blockId = "herdr:t3d0"
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var drafts: DraftStore!
    private var uploader: FakeUploader!
    private var store: ComposerAttachmentStore!

    override func setUp() async throws {
        suiteName = "dev.nathan.rex.tests.attach.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        drafts = DraftStore(defaults: defaults, storageKey: "drafts")
        uploader = FakeUploader()
        store = ComposerAttachmentStore(draftStore: drafts, uploadHandler: uploader.handler)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func staged(_ name: String) throws -> StagedAttachmentFile {
        let url = try AttachmentStaging.makeStagingURL(fileName: name)
        try Data("x".utf8).write(to: url)
        return StagedAttachmentFile(
            localURL: url,
            fileName: name,
            contentType: BlockFileUploadPolicy.contentType(forFileName: name)
        )
    }

    private func waitUntil(
        _ what: String,
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                XCTFail("Timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func statuses() -> [ComposerAttachment.Status] {
        store.attachments(for: blockId).map(\.status)
    }

    // MARK: Tests

    func testSuccessAppendsPathToDraftWithoutSendingAndDeletesStagedCopy() async throws {
        drafts.setDraft("look at", for: blockId)
        let file = try staged("shot.png")

        store.enqueue([file], blockId: blockId)
        try await waitUntil("upload") { store.attachments(for: blockId).first?.isFinished == true }

        XCTAssertEqual(drafts.draft(for: blockId), "look at /files/shot.png ")
        XCTAssertEqual(store.draftRevision(for: blockId), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.localURL.path))
        XCTAssertFalse(drafts.autoSendOnReconnect)
    }

    func testUploadsRunOneAtATimeInPickOrder() async throws {
        let files = try ["a.png", "b.png", "c.png"].map(staged)

        store.enqueue(files, blockId: blockId)
        try await waitUntil("all uploads") {
            store.attachments(for: blockId).allSatisfy(\.isFinished)
        }

        XCTAssertEqual(uploader.calls, ["a.png", "b.png", "c.png"])
        XCTAssertEqual(uploader.maxInFlight, 1)
        XCTAssertEqual(
            drafts.draft(for: blockId),
            "/files/a.png /files/b.png /files/c.png "
        )
    }

    func testFailureShowsShortReasonAndRetrySucceeds() async throws {
        let tooBusy = RexAPIError(
            statusCode: 502,
            code: "rex_unavailable",
            message: "copy failed",
            retryable: true,
            draftPreview: nil
        )
        uploader.script("doc.pdf", [.fail(tooBusy), .succeed(path: "/files/doc.pdf")])
        let file = try staged("doc.pdf")

        store.enqueue([file], blockId: blockId)
        try await waitUntil("failure") {
            statuses() == [.failed(reason: "Mac could not save it")]
        }
        XCTAssertEqual(drafts.draft(for: blockId), "")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: file.localURL.path),
            "Staged copy must survive a failure so retry can resend it"
        )

        let id = try XCTUnwrap(store.attachments(for: blockId).first?.id)
        store.retry(id)
        try await waitUntil("retry") { store.attachments(for: blockId).first?.isFinished == true }

        XCTAssertEqual(drafts.draft(for: blockId), "/files/doc.pdf ")
    }

    func testRemovingFinishedChipTakesItsPathOutOfTheDraft() async throws {
        drafts.setDraft("compare", for: blockId)
        store.enqueue([try staged("a.png"), try staged("b.png")], blockId: blockId)
        try await waitUntil("uploads") {
            store.attachments(for: blockId).allSatisfy(\.isFinished)
        }
        XCTAssertEqual(drafts.draft(for: blockId), "compare /files/a.png /files/b.png ")

        let first = try XCTUnwrap(store.attachments(for: blockId).first?.id)
        store.remove(first)

        XCTAssertEqual(drafts.draft(for: blockId), "compare /files/b.png ")
        XCTAssertEqual(store.attachments(for: blockId).map(\.fileName), ["b.png"])
        XCTAssertEqual(store.draftRevision(for: blockId), 3)
    }

    func testFinishedChipShowsTheNameOnTheMac() async throws {
        uploader.script("my shot.png", [.succeed(path: "/files/my_shot-2.png")])
        store.enqueue([try staged("my shot.png")], blockId: blockId)
        XCTAssertEqual(store.attachments(for: blockId).map(\.fileName), ["my shot.png"])

        try await waitUntil("upload") { store.attachments(for: blockId).first?.isFinished == true }

        XCTAssertEqual(store.attachments(for: blockId).map(\.fileName), ["my_shot-2.png"])
    }

    func testDraftEditsLetADictatingComposerKeepThePath() async throws {
        // Held mic: the base is "fix this", the words spoken so far are already on screen.
        let dictationBase = "fix this"
        drafts.setDraft("fix this please look", for: blockId)
        let revisionAtPress = store.draftRevision(for: blockId)

        store.enqueue([try staged("a.png")], blockId: blockId)
        try await waitUntil("upload") { store.attachments(for: blockId).first?.isFinished == true }

        let revision = store.draftRevision(for: blockId)
        let edits = store.draftEdits(for: blockId, from: revisionAtPress, to: revision)
        XCTAssertEqual(edits, [.insert(token: "/files/a.png")])

        // The next partial result rebuilds the draft from the base; the path must be in it.
        let rebased = edits.reduce(dictationBase) { base, edit in edit.applied(to: base) }
        XCTAssertEqual(rebased + "please look at", "fix this /files/a.png please look at")

        XCTAssertEqual(store.draftEdits(for: blockId, from: revision, to: revision), [])
        XCTAssertEqual(store.draftEdits(for: blockId, from: revision, to: revision + 1), [])
        XCTAssertEqual(store.draftEdits(for: "block:other", from: 0, to: 1), [])
    }

    func testRemovingAfterNathanEditedThePathAwayLeavesDraftAlone() async throws {
        store.enqueue([try staged("a.png")], blockId: blockId)
        try await waitUntil("upload") { store.attachments(for: blockId).first?.isFinished == true }

        drafts.setDraft("rewrote everything", for: blockId)
        let id = try XCTUnwrap(store.attachments(for: blockId).first?.id)
        store.remove(id)

        XCTAssertEqual(drafts.draft(for: blockId), "rewrote everything")
    }

    func testRemovingAnInFlightUploadCancelsItAndNeverTouchesTheDraft() async throws {
        uploader.script("big.mov", [.hang])
        store.enqueue([try staged("big.mov"), try staged("next.png")], blockId: blockId)
        try await waitUntil("upload start") {
            if case .uploading = statuses().first {
                return true
            }
            return false
        }

        let id = try XCTUnwrap(store.attachments(for: blockId).first?.id)
        store.remove(id)
        try await waitUntil("next upload") {
            store.attachments(for: blockId).first?.isFinished == true
        }

        XCTAssertEqual(store.attachments(for: blockId).map(\.fileName), ["next.png"])
        XCTAssertEqual(drafts.draft(for: blockId), "/files/next.png ")
    }

    func testConnectionChangeFailsPendingWorkAndRetryUsesTheNewTransport() async throws {
        uploader.script("a.png", [.hang])
        store.enqueue([try staged("a.png"), try staged("b.png")], blockId: blockId)
        try await waitUntil("upload start") {
            if case .uploading = statuses().first {
                return true
            }
            return false
        }

        let replacement = FakeUploader()
        store.connectionChanged(uploadHandler: replacement.handler)
        XCTAssertEqual(
            statuses(),
            [.failed(reason: "Connection changed"), .failed(reason: "Connection changed")]
        )

        let id = try XCTUnwrap(store.attachments(for: blockId).first?.id)
        store.retry(id)
        try await waitUntil("retry") { store.attachments(for: blockId).first?.isFinished == true }

        XCTAssertEqual(replacement.calls, ["a.png"])
    }

    func testClearFinishedKeepsFailedAndPendingChips() async throws {
        let refused = RexAPIError(
            statusCode: 404,
            code: "not_found",
            message: "gone",
            retryable: false,
            draftPreview: nil
        )
        uploader.script("bad.png", [.fail(refused)])
        store.enqueue([try staged("ok.png"), try staged("bad.png")], blockId: blockId)
        try await waitUntil("settle") {
            statuses().count == 2
                && statuses().allSatisfy { status in
                    switch status {
                    case .uploaded, .failed:
                        return true
                    case .queued, .uploading:
                        return false
                    }
                }
        }

        store.clearFinished(blockId: blockId)

        XCTAssertEqual(statuses(), [.failed(reason: "Session is gone")])
    }

    func testDemoTransportRoundTripThroughTheAppUploadHandler() async throws {
        let demoStore = ComposerAttachmentStore(
            draftStore: drafts,
            uploadHandler: AppStore.makeUploadHandler(DemoOfflineTransport())
        )
        drafts.setDraft("what is this?", for: blockId)

        demoStore.enqueue(
            [try staged("shot.png"), try staged("fail-on-mac.txt")], blockId: blockId)
        try await waitUntil("demo uploads", timeout: .seconds(6)) {
            let settled = demoStore.attachments(for: blockId).map(\.status)
            return settled.count == 2 && !settled.contains(.queued)
                && !settled.contains { status in
                    if case .uploading = status {
                        return true
                    }
                    return false
                }
        }

        XCTAssertEqual(drafts.draft(for: blockId), "what is this? /demo/files/shot.png ")
        XCTAssertEqual(
            demoStore.attachments(for: blockId).last?.status,
            .failed(reason: "Mac could not save it")
        )
    }

    func testNoTransportFailsInsteadOfHanging() async throws {
        let offline = ComposerAttachmentStore(draftStore: drafts)

        offline.enqueue([try staged("a.png")], blockId: blockId)
        try await waitUntil("failure") {
            offline.attachments(for: blockId).first?.status == .failed(reason: "Not connected")
        }
    }
}
