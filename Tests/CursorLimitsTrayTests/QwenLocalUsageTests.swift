import XCTest
@testable import CursorLimitsTray

final class QwenLocalUsageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSumsOnlyLastSevenDaysAndTokenFields() throws {
        let project = root.appendingPathComponent("-Users-me")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let now = ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z")!
        let old = "2026-11-01T12:00:00.000Z"
        let recent = "2026-11-27T12:00:00.000Z"
        let lines = [
            #"{"type":"assistant","timestamp":"\#(recent)","message":{"usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":5,"cache_creation_input_tokens":1}}}"#,
            #"{"type":"assistant","timestamp":"\#(old)","message":{"usage":{"input_tokens":999,"output_tokens":999}}}"#,
            #"{"type":"user","timestamp":"\#(recent)","message":{"usage":{"input_tokens":999}}}"#,
            #"{"type":"assistant","timestamp":"2026-12-05T12:00:00.000Z","message":{"usage":{"input_tokens":777}}}"#,
            "not-json"
        ]
        try lines.joined(separator: "\n").write(
            to: project.appendingPathComponent("s.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(QwenLocalUsage.tokensLast7Days(projectsURL: root, now: now), 126)
    }

    func testMissingProjectsDirectoryIsZero() {
        XCTAssertEqual(
            QwenLocalUsage.tokensLast7Days(projectsURL: root.appendingPathComponent("missing"), now: Date()),
            0
        )
    }

    func testFormatTokens() {
        XCTAssertEqual(QwenLocalUsage.formatTokens(999), "999")
        XCTAssertEqual(QwenLocalUsage.formatTokens(12_300), "12.3K")
        XCTAssertEqual(QwenLocalUsage.formatTokens(61_800_000), "61.8M")
        XCTAssertEqual(QwenLocalUsage.formatTokens(2_000_000), "2M")
    }
}
