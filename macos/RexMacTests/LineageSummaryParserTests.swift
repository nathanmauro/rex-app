import Foundation
import XCTest

@testable import RexMac

final class LineageSummaryParserTests: XCTestCase {
    func testJSONSummaryBecomesProse() {
        let raw = #"{"summary":"Title is mergeable. The diff passes contrast."}"#

        let parsed = LineageSummaryParser.parse(raw)

        XCTAssertEqual(parsed.text, "Title is mergeable. The diff passes contrast.")
        XCTAssertNil(parsed.verdict)
        XCTAssertNil(parsed.status)
    }

    func testVerdictIsExtractedAlongsideSummary() {
        let raw = #"{"verdict":"pass-with-defects","summary":"Minor tooltip clip at 1280w."}"#

        let parsed = LineageSummaryParser.parse(raw)

        XCTAssertEqual(parsed.text, "Minor tooltip clip at 1280w.")
        XCTAssertEqual(parsed.verdict, "pass-with-defects")
    }

    func testMergedArrayFallback() {
        let raw = #"{"status":"done","merged":["dump","endgame","coach","title"]}"#

        let parsed = LineageSummaryParser.parse(raw)

        XCTAssertEqual(parsed.text, "Merged 4: dump, endgame, coach, title")
        XCTAssertEqual(parsed.status, "done")
        XCTAssertNil(parsed.verdict)
    }

    func testOtherKeysFallBackToSortedKeyValues() {
        let raw = #"{"verdict":"pass","unpushed":1,"dirtyRepos":0,"clean":true}"#

        let parsed = LineageSummaryParser.parse(raw)

        XCTAssertEqual(parsed.text, "clean true · dirtyRepos 0 · unpushed 1")
        XCTAssertEqual(parsed.verdict, "pass")
    }

    func testVerdictOnlyObjectShowsVerdict() {
        let parsed = LineageSummaryParser.parse(#"{"verdict":"pass"}"#)

        XCTAssertEqual(parsed.text, "pass")
        XCTAssertEqual(parsed.verdict, "pass")
    }

    func testPlainTextIsUntouched() {
        let plain = "200 seeds replayed in 1.42s (p99 frame 4.8ms)"

        let parsed = LineageSummaryParser.parse(plain)

        XCTAssertEqual(parsed.text, plain)
        XCTAssertNil(parsed.verdict)
        XCTAssertNil(parsed.status)
    }

    func testBraceTextThatIsNotJSONIsUntouched() {
        let raw = "{not json} but braces"
        XCTAssertEqual(LineageSummaryParser.parse(raw).text, raw)

        let almost = "{\"summary\": unterminated}"
        XCTAssertEqual(LineageSummaryParser.parse(almost).text, almost)
    }

    func testChipVerdictHidesStatusEcho() {
        XCTAssertNil(LineageSummaryParser.chipVerdict(nil, status: "done"))
        XCTAssertNil(LineageSummaryParser.chipVerdict("done", status: "done"))
        XCTAssertNil(LineageSummaryParser.chipVerdict("DONE", status: "done"))
        XCTAssertEqual(LineageSummaryParser.chipVerdict("pass", status: "done"), "pass")
    }

    func testToolCallsUnitIsSpelledOut() {
        XCTAssertEqual(LineageSummaryParser.toolCallsText(1), "1 tool")
        XCTAssertEqual(LineageSummaryParser.toolCallsText(233), "233 tools")
    }
}
