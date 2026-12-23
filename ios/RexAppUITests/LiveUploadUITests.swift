import CryptoKit
import XCTest

/// Phone -> Mac file attach, driven through the real composer against a real bridge.
///
/// Opt-in: it never sends, but it does copy a file next to a terminal, so the run has to name a
/// throwaway one. Every test skips unless `REX_UPLOAD_BLOCK` is set.
///
///     hc run --bg --rm --no-parent --no-notify --name rex-upload-probe sleep 1800
///     xcrun simctl addmedia <udid> shot.png          # becomes the newest photo
///     TEST_RUNNER_REX_UPLOAD_BLOCK=herdr:<address> \
///     TEST_RUNNER_REX_UPLOAD_SHA256=<sha256 of shot.png> \
///       xcodebuild test -project ios/RexApp.xcodeproj -scheme RexAppUITests \
///         -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
///         -collect-test-diagnostics never
///
/// The Files test also needs `REX_UPLOAD_FILE_NAME` (a file in the simulator's On My iPhone
/// folder) and takes `REX_UPLOAD_FILE_SHA256`. `REX_BRIDGE_URL` defaults to the local bridge.
///
/// The simulator shares the Mac's disk, so each test reads the uploaded file back and compares
/// its hash with the one given.
@MainActor
final class LiveUploadUITests: XCTestCase {
    private struct LiveTarget {
        let bridgeURL: String
        let blockId: String
        let photoSHA256: String?
        let fileName: String?
        let fileSHA256: String?
    }

    override func setUp() {
        super.setUp()
        // Stop at the first failure: nothing after it can pass.
        continueAfterFailure = false
    }

    func testPhotoFromLibraryLandsInDraftAndOnTheMac() throws {
        let target = try liveTarget()
        let app = launch(target)

        let attached = try attachNewestPhoto(in: app)

        try verifyUploadedFile(draft: attached.draft, expectedSHA256: target.photoSHA256)
    }

    /// Removing a chip is the undo for an attach: its path leaves the draft, the rest stays.
    func testRemovingAChipTakesItsPathOutOfTheDraft() throws {
        let target = try liveTarget()
        let app = launch(target)

        let attached = try attachNewestPhoto(in: app)
        let token = try XCTUnwrap(Self.tokens(in: attached.draft).last)
        let fileName = URL(fileURLWithPath: Self.unescaped(token)).lastPathComponent

        let remove = app.buttons["Remove \(fileName)"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 10), "No chip for \(fileName)")
        remove.tap()

        let draftAfter = waitForDraft(in: app) { text in
            !Self.tokens(in: text).contains(token)
        }
        print("REX_UPLOAD_REMOVED=\(token)")

        XCTAssertEqual(
            Self.tokens(in: draftAfter),
            Self.tokens(in: attached.draftBefore),
            "Removing the chip should leave the draft as it was before the attach"
        )
        XCTAssertFalse(remove.exists, "The chip is still on screen")
    }

    func testFileFromFilesLandsInDraftAndOnTheMac() throws {
        let target = try liveTarget()
        guard let fileName = target.fileName else {
            throw XCTSkip("Set TEST_RUNNER_REX_UPLOAD_FILE_NAME to a file in On My iPhone")
        }
        let app = launch(target)

        let paperclip = app.buttons["Attach file"]
        XCTAssertTrue(paperclip.waitForExistence(timeout: 20))
        let draftBefore = draftText(in: app)
        paperclip.tap()

        let files = app.buttons["Files"]
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()

        try pickFile(named: fileName, in: app)

        let draft = try waitForNewDraftPath(in: app, after: draftBefore)
        try verifyUploadedFile(draft: draft, expectedSHA256: target.fileSHA256)
    }

    // MARK: Steps

    private func liveTarget() throws -> LiveTarget {
        let environment = ProcessInfo.processInfo.environment
        guard let blockId = environment["REX_UPLOAD_BLOCK"], !blockId.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_REX_UPLOAD_BLOCK to a throwaway block to run this")
        }

        return LiveTarget(
            bridgeURL: environment["REX_BRIDGE_URL"] ?? "http://127.0.0.1:7460",
            blockId: blockId,
            photoSHA256: environment["REX_UPLOAD_SHA256"]?.lowercased(),
            fileName: environment["REX_UPLOAD_FILE_NAME"],
            fileSHA256: environment["REX_UPLOAD_FILE_SHA256"]?.lowercased()
        )
    }

    private func launch(_ target: LiveTarget) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-rex-bridge-url", target.bridgeURL,
            "-rex-route", "session",
            "-rex-block-id", target.blockId,
            "-rex-tab", "terminal",
        ]
        app.launch()
        return app
    }

    /// `simctl addmedia` makes the test image the newest photo, and the picker lists newest
    /// first. A wrong pick still fails the hash check, with the picked label in the log.
    private func pickNewestPhoto(in app: XCUIApplication) throws {
        let cells = app.images.matching(identifier: "PXGGridLayout-Info")
        guard cells.firstMatch.waitForExistence(timeout: 15) else {
            print("REX_UI_TREE\n\(app.debugDescription)")
            XCTFail("Photo picker did not show any photos")
            return
        }

        // Each frame read is a round trip to the picker's process; read them once.
        let placed = cells.allElementsBoundByIndex.map { cell in
            (cell: cell, frame: cell.frame)
        }
        let inReadingOrder = placed.sorted { left, right in
            if left.frame.minY != right.frame.minY {
                return left.frame.minY < right.frame.minY
            }
            return left.frame.minX < right.frame.minX
        }
        let newest = try XCTUnwrap(inReadingOrder.first).cell
        print("REX_UPLOAD_PICKED=\(newest.label)")

        // The picker is drawn by another process; its cells report no hit point, so tap by place.
        newest.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        // Multi-select pickers confirm with a button.
        for label in ["Add", "Done"] {
            let confirm = app.buttons[label]
            if confirm.waitForExistence(timeout: 3) {
                confirm.tap()
                return
            }
        }

        let buttons = app.buttons.allElementsBoundByIndex.map { button in
            "\(button.identifier)|\(button.label)"
        }
        print("REX_UI_BUTTONS=\(buttons)")
        XCTFail("Picker has no confirm button")
    }

    /// The document browser opens wherever it was last; walk to On My iPhone when the file is
    /// not already on screen.
    private func pickFile(named fileName: String, in app: XCUIApplication) throws {
        let stem = (fileName as NSString).deletingPathExtension
        let match = NSPredicate(format: "label CONTAINS %@", stem)
        let file = app.cells.matching(match).firstMatch

        if !file.waitForExistence(timeout: 5) {
            let browse = app.buttons["Browse"].firstMatch
            if browse.waitForExistence(timeout: 3) {
                browse.tap()
            }
            let onMyPhone = app.staticTexts["On My iPhone"].firstMatch
            if onMyPhone.waitForExistence(timeout: 3) {
                onMyPhone.tap()
            }
        }

        guard file.waitForExistence(timeout: 8) else {
            print("REX_UI_TREE\n\(app.debugDescription)")
            XCTFail("\(fileName) is not in the document browser")
            return
        }
        file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        // A multiple-selection browser confirms with Open.
        let open = app.buttons["Open"].firstMatch
        if open.waitForExistence(timeout: 3) {
            open.tap()
        }
    }

    /// Paperclip -> Photo Library -> newest photo, then waits for its path to reach the draft.
    private func attachNewestPhoto(
        in app: XCUIApplication
    ) throws -> (draftBefore: String, draft: String) {
        let paperclip = app.buttons["Attach file"]
        XCTAssertTrue(
            paperclip.waitForExistence(timeout: 20),
            "No paperclip: the bridge must list block-files and the block must take input"
        )
        let draftBefore = draftText(in: app)
        paperclip.tap()

        let photoLibrary = app.buttons["Photo Library"]
        XCTAssertTrue(photoLibrary.waitForExistence(timeout: 5))
        photoLibrary.tap()

        try pickNewestPhoto(in: app)

        let draft = try waitForNewDraftPath(in: app, after: draftBefore)
        return (draftBefore, draft)
    }

    /// Polls the composer until `isSettled` accepts its text, and returns the last text read.
    private func waitForDraft(
        in app: XCUIApplication,
        timeout: TimeInterval = 10,
        until isSettled: (String) -> Bool
    ) -> String {
        let draftField = app.descendants(matching: .any)["composer-draft"]
        let deadline = Date().addingTimeInterval(timeout)
        var text = Self.typedText(of: draftField)

        while !isSettled(text), Date() < deadline {
            usleep(250_000)
            text = Self.typedText(of: draftField)
        }
        return text
    }

    private func draftText(in app: XCUIApplication) -> String {
        let draftField = app.descendants(matching: .any)["composer-draft"]
        guard draftField.waitForExistence(timeout: 10) else {
            return ""
        }
        return Self.typedText(of: draftField)
    }

    /// An empty SwiftUI text field reports its placeholder as its value.
    private static func typedText(of field: XCUIElement) -> String {
        let value = field.value as? String ?? ""
        return value == field.placeholderValue ? "" : value
    }

    /// Returns the composer text once the upload has added a path to `before`. The draft outlives
    /// the app, so paths from earlier runs may already be in it.
    private func waitForNewDraftPath(in app: XCUIApplication, after before: String) throws -> String
    {
        let draftField = app.descendants(matching: .any)["composer-draft"]
        XCTAssertTrue(draftField.waitForExistence(timeout: 10))
        let countBefore = Self.tokens(in: before).count

        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let text = Self.typedText(of: draftField)
            let tokens = Self.tokens(in: text)
            if tokens.count > countBefore, tokens.last?.hasPrefix("/") == true {
                return text
            }
            usleep(250_000)
        }

        XCTFail("No new path reached the draft; it reads: \(Self.typedText(of: draftField))")
        return ""
    }

    private func verifyUploadedFile(draft: String, expectedSHA256: String?) throws {
        XCTAssertTrue(draft.hasSuffix(" "), "The path is followed by a space, ready for typing")

        let token = try XCTUnwrap(Self.tokens(in: draft).last)
        let path = Self.unescaped(token)
        print("REX_UPLOAD_PATH=\(path)")

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertFalse(data.isEmpty)

        let digest = SHA256.hash(data: data)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        print("REX_UPLOAD_SHA256=\(actual) bytes=\(data.count)")

        if let expected = expectedSHA256 {
            XCTAssertEqual(actual, expected, "The file on the Mac differs from the one picked")
        }
    }

    /// Splits on spaces that are not backslash-escaped.
    private static func tokens(in draft: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var escaping = false

        for character in draft {
            if character == " " && !escaping {
                if !current.isEmpty {
                    tokens.append(current)
                }
                current = ""
                continue
            }
            current.append(character)
            escaping = character == "\\" && !escaping
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    /// Undoes the composer's terminal-style escaping.
    private static func unescaped(_ token: String) -> String {
        var path = ""
        var escaping = false
        for character in token {
            if character == "\\" && !escaping {
                escaping = true
                continue
            }
            path.append(character)
            escaping = false
        }
        return path
    }
}
