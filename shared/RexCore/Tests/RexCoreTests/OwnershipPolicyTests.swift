import Foundation
import RexTerminalKit
import XCTest

@testable import RexWire

/// Ownership transport double that records RPCs and can fail `disown_block`.
private actor PolicyTransport: OwnershipTransport {
    enum Call: Equatable, Sendable {
        case resize(String, TerminalGrid)
        case own(String, RexClaimMode)
        case disown(String)
    }

    var currentClientId: String? = "client:mac"
    private(set) var calls: [Call] = []
    private var owners: [String: String?] = [:]
    private var disownError: RexWireError?

    func setOwners(_ map: [String: String?]) {
        owners = map
    }

    func failDisown(with error: RexWireError?) {
        disownError = error
    }

    func reset() {
        calls.removeAll()
    }

    func terminalResize(sessionId: String, blockId: String, grid: TerminalGrid) async throws {
        calls.append(.resize(blockId, grid))
    }

    func ownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs,
        mode: RexClaimMode
    ) async throws -> [String: String?] {
        calls.append(.own(blockIds.first, mode))
        return owners
    }

    func disownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs
    ) async throws -> [String: String?] {
        calls.append(.disown(blockIds.first))
        if let disownError {
            throw disownError
        }
        return owners
    }
}

final class OwnershipPolicyTests: XCTestCase {
    private let g80 = TerminalGrid(cols: 80, rows: 24)
    private let g120 = TerminalGrid(cols: 120, rows: 40)

    func testWarmWatchOpenSendsNothing() async throws {
        let transport = PolicyTransport()
        let controller = OwnershipController(transport: transport)

        let role = try await controller.open(
            blockId: "b", sessionId: "s", intent: .watch, initialCapacity: nil)
        try await controller.updateSettledCapacity(g120, for: "b")

        XCTAssertEqual(role, .watching)
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty, "A warm watch stream must never resize or claim")
    }

    func testGuestSendsZeroResizes() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:rexapp"])
        let controller = OwnershipController(transport: transport)

        let role = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        XCTAssertEqual(role, .guest(ownerClientId: "client:rexapp"))
        await transport.reset()

        for cols in 81...96 {
            try await controller.updateSettledCapacity(
                TerminalGrid(cols: cols, rows: 30), for: "b")
        }

        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty, "Guest window drags must not reach the server")
    }

    func testDriverStillResizes() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:mac"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        await transport.reset()
        try await controller.updateSettledCapacity(g120, for: "b")

        let calls = await transport.calls
        XCTAssertEqual(calls, [.resize("b", g120)])
    }

    func testOwnerChangedToSelfFlushesCapacityStoredAsGuest() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:rexapp"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        try await controller.updateSettledCapacity(g120, for: "b")
        await transport.reset()

        let role = await controller.handleOwnerChanged(blockId: "b", owner: "client:mac")
        XCTAssertEqual(role, .driver)
        _ = await controller.reconcileAfterOwnerChange(blockId: "b")

        let calls = await transport.calls
        XCTAssertEqual(calls, [.resize("b", g120)])
    }

    func testOwnerLeavingReclaimsWithResizeThenRequest() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:rexapp"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        await transport.reset()
        await transport.setOwners(["b": "client:mac"])

        _ = await controller.handleOwnerChanged(blockId: "b", owner: nil)
        let role = await controller.reconcileAfterOwnerChange(blockId: "b")

        XCTAssertEqual(role, .driver)
        let calls = await transport.calls
        XCTAssertEqual(calls, [.resize("b", g80), .own("b", .request)])
    }

    func testOwnerLeavingWatchPaneStaysQuiet() async throws {
        let transport = PolicyTransport()
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(blockId: "b", sessionId: "s", intent: .watch)
        _ = await controller.handleOwnerChanged(blockId: "b", owner: nil)
        let role = await controller.reconcileAfterOwnerChange(blockId: "b")

        XCTAssertNil(role)
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testPreemptedPaneDoesNotFightBack() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:mac"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        await transport.reset()

        _ = await controller.handleOwnerChanged(blockId: "b", owner: "client:rexapp")
        let role = await controller.reconcileAfterOwnerChange(blockId: "b")
        let engaged = try await controller.noteUserEngagement(for: "b")

        XCTAssertNil(role)
        XCTAssertFalse(engaged)
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testRestartReplaysTakeAsRequest() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:mac"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .take, initialCapacity: g80)
        await transport.reset()

        await controller.handleControlDisconnected()
        _ = await controller.handleControlReconnected(resumed: false, clientId: "client:mac-2")

        let calls = await transport.calls
        XCTAssertEqual(calls, [.resize("b", g80), .own("b", .request)])
        let intent = await controller.intent(for: "b")
        XCTAssertEqual(intent, .request)
    }

    func testForgetDropsRecordWithoutRPC() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:mac"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        await transport.reset()

        await controller.forget(blockId: "b")
        await controller.close(blockId: "b")

        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        let intent = await controller.intent(for: "b")
        XCTAssertNil(intent)
    }

    func testDisownOfClosedBlockCountsAsSuccess() async throws {
        for status in [400, 404] {
            let transport = PolicyTransport()
            await transport.setOwners(["b": "client:mac"])
            let controller = OwnershipController(transport: transport)

            _ = try await controller.open(
                blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
            let code = status == 400 ? "bad_request" : "not_found"
            await transport.failDisown(
                with: .rpcFailed(code: code, message: "gone", status: status))
            await controller.close(blockId: "b")
            await transport.reset()

            // A resumed reconnect must not retry the disown, and reopening must not throw.
            await controller.handleControlDisconnected()
            _ = await controller.handleControlReconnected(resumed: true, clientId: "client:mac")
            await transport.failDisown(with: nil)
            _ = try await controller.open(blockId: "b", sessionId: "s", intent: .watch)

            let calls = await transport.calls
            XCTAssertTrue(calls.isEmpty, "status \(status) must not be re-queued: \(calls)")
        }
    }

    func testDisownTransientFailureIsRetriedOnResume() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:mac"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        await transport.failDisown(with: .timedOut("disown"))
        await controller.close(blockId: "b")
        await transport.failDisown(with: nil)
        await transport.reset()

        await controller.handleControlDisconnected()
        _ = await controller.handleControlReconnected(resumed: true, clientId: "client:mac")

        let calls = await transport.calls
        XCTAssertEqual(calls, [.disown("b")])
    }

    func testResumedReconnectWhileGuestDoesNotResize() async throws {
        let transport = PolicyTransport()
        await transport.setOwners(["b": "client:rexapp"])
        let controller = OwnershipController(transport: transport)

        _ = try await controller.open(
            blockId: "b", sessionId: "s", intent: .request, initialCapacity: g80)
        await controller.handleControlDisconnected()
        try await controller.updateSettledCapacity(g120, for: "b")
        await transport.reset()

        _ = await controller.handleControlReconnected(resumed: true, clientId: "client:mac")

        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty, "Resumed reconnect while guest must not resize: \(calls)")
    }

    func testClientDisplayNames() {
        let rexApp = RexClientInfo(clientId: "c1", name: "Rex", label: "my-mac", platform: "macos")
        let unnamed = RexClientInfo(clientId: "c2", name: nil, label: "phone", platform: "ios")
        let other = RexClientInfo(clientId: "c3", name: "herdr", label: nil, platform: nil)

        XCTAssertEqual(rexApp.displayName, "Rex.app")
        XCTAssertEqual(unnamed.displayName, "phone")
        XCTAssertEqual(other.displayName, "herdr")
    }

    func testErrorClassification() {
        XCTAssertTrue(
            RexWireError.rpcFailed(code: "not_found", message: "", status: nil).isNotFound)
        XCTAssertTrue(RexWireError.rpcFailed(code: "x", message: "", status: 404).isNotFound)
        XCTAssertTrue(
            RexWireError.rpcFailed(code: "bad_request", message: "", status: 400)
                .isClaimAlreadyGone)
        XCTAssertFalse(RexWireError.timedOut("x").isClaimAlreadyGone)
        XCTAssertFalse(
            RexWireError.rpcFailed(code: "internal", message: "", status: 500).isClaimAlreadyGone)
    }
}
