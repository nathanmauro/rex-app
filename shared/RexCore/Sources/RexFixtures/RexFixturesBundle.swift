import Foundation

/// Exposes the bundled copy of `shared/fixtures/*.json` inside `RexFixtures`.
/// Byte-for-byte parity with `shared/fixtures/` is enforced by `FixtureParityTests`.
public enum RexFixturesBundle {
    public static let bundle: Bundle = .module

    public static let fixtureNames: [String] = [
        "demo-actions",
        "demo-commands",
        "demo-diffs",
        "demo-lineage",
        "demo-screens",
        "demo-state",
        "demo-transcripts",
        "herdr-state",
    ]

    public static func url(forFixture name: String, withExtension ext: String = "json") -> URL? {
        bundle.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")
            ?? bundle.url(forResource: name, withExtension: ext)
    }
}
