import Foundation
import RexCore
import RexCoreUI
import RexFixtures
import XCTest

final class FixtureParityTests: XCTestCase {
    private var canonicalFixturesDir: URL {
        // Resolve `shared/RexCore/Tests/RexCoreTests/FixtureParityTests.swift` -> `shared/fixtures`
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RexCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // RexCore
            .deletingLastPathComponent()  // shared
            .appendingPathComponent("fixtures", isDirectory: true)
    }

    func testRexFixturesByteForByteParityWithCanonicalSharedFixtures() throws {
        let fm = FileManager.default
        let canonicalFiles = try fm.contentsOfDirectory(
            at: canonicalFixturesDir,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        XCTAssertFalse(canonicalFiles.isEmpty, "Canonical shared/fixtures must not be empty")

        let expectedNames = canonicalFiles.map { $0.deletingPathExtension().lastPathComponent }
        XCTAssertEqual(
            Set(expectedNames),
            Set(RexFixturesBundle.fixtureNames),
            "RexFixturesBundle.fixtureNames drifted from shared/fixtures/"
        )

        let bundledFixturesDir = try XCTUnwrap(
            RexFixturesBundle.bundle.resourceURL?.appendingPathComponent(
                "Fixtures",
                isDirectory: true
            ),
            "Missing Fixtures directory inside RexFixtures bundle"
        )
        let bundledFiles = try fm.contentsOfDirectory(
            at: bundledFixturesDir,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        XCTAssertEqual(
            bundledFiles.map(\.lastPathComponent),
            canonicalFiles.map(\.lastPathComponent),
            "Bundled RexFixtures file list drifted from shared/fixtures/"
        )

        for canonicalURL in canonicalFiles {
            let stem = canonicalURL.deletingPathExtension().lastPathComponent
            let bundledURL = try XCTUnwrap(
                RexFixturesBundle.url(forFixture: stem),
                "Missing bundled fixture \(stem).json in RexFixtures"
            )
            let canonicalData = try Data(contentsOf: canonicalURL)
            let bundledData = try Data(contentsOf: bundledURL)
            XCTAssertEqual(
                bundledData,
                canonicalData,
                "Byte drift detected in \(canonicalURL.lastPathComponent)"
            )
        }
    }

    func testAllFourThemesExportIdenticalValidHexCSSVariables() {
        XCTAssertEqual(RexThemeID.allCases.count, 4)

        let baseline = RexTheme.resolve(.charcoal).cssVariables
        let baselineKeys = Set(baseline.keys)
        XCTAssertFalse(baselineKeys.isEmpty)

        // Verify core tokens, agent marks, and all 16 ANSI colors exist.
        let requiredKeys: [String] =
            [
                "--rex-bg",
                "--rex-bg-panel",
                "--rex-bg-elevated",
                "--rex-bg-hover",
                "--rex-bg-input",
                "--rex-border",
                "--rex-border-strong",
                "--rex-text",
                "--rex-text-dim",
                "--rex-text-strong",
                "--rex-accent",
                "--rex-accent-tint",
                "--rex-primary",
                "--rex-primary-text",
                "--rex-status-idle",
                "--rex-status-working",
                "--rex-status-working-tint",
                "--rex-status-blocked",
                "--rex-status-blocked-tint",
                "--rex-status-error",
                "--rex-status-error-tint",
                "--rex-status-done",
                "--rex-status-done-tint",
                "--rex-scrim",
                "--rex-term-bg",
                "--rex-term-fg",
                "--rex-term-cursor",
                "--rex-term-selection",
                "--rex-term-find",
                "--rex-term-find-current",
                "--rex-agent-claude",
                "--rex-agent-claude-tint",
                "--rex-agent-codex",
                "--rex-agent-codex-tint",
                "--rex-agent-agy",
                "--rex-agent-agy-tint",
                "--rex-agent-shell",
                "--rex-agent-shell-tint",
            ] + (0..<16).map { "--rex-ansi-\($0)" }

        for key in requiredKeys {
            XCTAssertTrue(baselineKeys.contains(key), "Missing CSS variable \(key)")
        }

        for themeID in RexThemeID.allCases {
            let theme = RexTheme.resolve(themeID)
            let vars = theme.cssVariables
            XCTAssertEqual(
                Set(vars.keys),
                baselineKeys,
                "Theme \(themeID.rawValue) CSS variable key set differs from charcoal"
            )
            XCTAssertEqual(theme.ansi16.count, 16)
            XCTAssertNotEqual(
                vars["--rex-status-working"],
                vars["--rex-accent"],
                "statusWorking must never equal blue accent"
            )
            for (key, value) in vars {
                XCTAssertTrue(
                    key.hasPrefix("--rex-"),
                    "Unexpected CSS variable prefix for \(key)"
                )
                XCTAssertTrue(
                    RexTheme.isValidCSSHex(value),
                    "Theme \(themeID.rawValue) key \(key) has non-hex CSS value '\(value)'"
                )
            }
        }
    }

    func testDemoOfflineTransportLoadsFromRexFixturesByDefault() async throws {
        let transport = DemoOfflineTransport()
        let state = try await transport.fetchState()
        XCTAssertEqual(state.blocks.count, 8)
        XCTAssertEqual(state.sessions.count, 3)

        // Passing an unrelated bundle must still fall back cleanly to RexFixturesBundle.
        let fallbackTransport = DemoOfflineTransport(bundle: .main)
        let fallbackState = try await fallbackTransport.fetchState()
        XCTAssertEqual(fallbackState.blocks.count, 8)
    }
}
