import XCTest
@testable import CodeReview

/// TEST_RUNNER_CR_PERF_DIFF=/path/to/huge.diff xcodebuild -project CodeReview.xcodeproj -scheme CodeReview test -only-testing:CodeReviewTests/PerfTests
final class PerfTests: XCTestCase {
    func testParseAndBuildRows() throws {
        guard let path = ProcessInfo.processInfo.environment["CR_PERF_DIFF"] else { throw XCTSkip("no CR_PERF_DIFF") }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var t = Date()
        let files = DiffParser.parse(data)
        let parse = Date().timeIntervalSince(t)
        t = Date()
        let sorted = files.sorted(by: ReviewSession.treeOrder)
        let sort = Date().timeIntervalSince(t)
        t = Date()
        let input = RowBuildInput(files: sorted, visible: Array(sorted.indices), collapsed: { _ in false },
                                  largeHidden: { $0.lineCount > 1500 }, split: false, comments: [], threads: [])
        let (rows, _) = RowBuilder.build(input)
        let build = Date().timeIntervalSince(t)
        t = Date()
        let split = RowBuilder.build(RowBuildInput(files: sorted, visible: Array(sorted.indices), collapsed: { _ in false },
                                                   largeHidden: { _ in false }, split: true, comments: [], threads: []))
        let buildSplit = Date().timeIntervalSince(t)
        print(String(format: "PERF files=%d lines=%d rows=%d splitRows=%d parse=%.2fs sort=%.2fs rows=%.3fs splitRows=%.3fs",
                     files.count, files.reduce(0) { $0 + $1.lineCount }, rows.count, split.rows.count, parse, sort, build, buildSplit))
    }
}

/// TEST_RUNNER_CR_INDEX_ROOT=/path/to/checkout TEST_RUNNER_CR_INDEX_QUERY=MyView xcodebuild … test -only-testing:CodeReviewTests/IndexDiagnostics
final class IndexDiagnostics: XCTestCase {
    func testIndexRoot() throws {
        guard let root = ProcessInfo.processInfo.environment["CR_INDEX_ROOT"] else { throw XCTSkip("no CR_INDEX_ROOT") }
        let t = Date()
        let idx = SymbolIndex.build(root: URL(fileURLWithPath: root))
        print(String(format: "INDEX symbols=%d time=%.2fs", idx.count, Date().timeIntervalSince(t)))
        for q in (ProcessInfo.processInfo.environment["CR_INDEX_QUERY"] ?? "").split(separator: ",") {
            let c = idx.candidates(for: String(q), isMember: false, fromPath: nil)
            print("QUERY \(q): \(c.count)")
            for s in c.prefix(6) { print("   \(s.kind) \(s.qualifiedName) \(s.path):\(s.line)") }
        }
    }
}
