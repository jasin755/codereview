import XCTest
@testable import CodeReview

@MainActor
final class BulkReviewTests: XCTestCase {
    func f(_ line: Int, _ category: String?, suggested: String? = nil) -> Finding {
        Finding(path: "A.swift", line: line, endLine: nil, side: .right, reason: "", suggestedComment: suggested, category: category)
    }

    func testGroupsByCategory() {
        let groups = FindingGroup.make([f(1, "Force unwrap"), f(2, nil), f(3, "Magic number", suggested: "Konstanta"),
                                        f(4, " force unwrap ", suggested: "Bez !"), f(5, "")])
        XCTAssertEqual(groups.map(\.title), ["Force unwrap", "Magic number", FindingGroup.uncategorized])
        XCTAssertEqual(groups.map { $0.findings.map(\.line) }, [[1, 4], [3], [2, 5]])
        XCTAssertEqual(groups.map(\.comment), ["Bez !", "Konstanta", ""])
    }

    func testReadyAndPending() {
        let m = BulkReviewModel(findings: [f(1, "A", suggested: "x"), f(2, "B"), f(3, "C")])
        XCTAssertEqual(m.readyGroups.map(\.title), ["A"])
        XCTAssertEqual(m.pendingGroups.map(\.title), ["B", "C"])
        m.setComment("y", for: m.groups[1].id)
        m.setSelected(false, group: m.groups[2].id)
        XCTAssertEqual(m.readyGroups.map(\.title), ["A", "B"])
        XCTAssertTrue(m.pendingGroups.isEmpty)
    }

    func testApplyOneGroupAtATime() {
        let m = BulkReviewModel(findings: [f(1, "A", suggested: "a"), f(2, "A"), f(3, "B", suggested: "b"), f(4, "C", suggested: "c")])
        let (a, b, c) = (m.groups[0], m.groups[1], m.groups[2])
        m.setComment("vlastní text pro A", for: a.id)
        // what applyBulkReview(only:) does for one group
        let picked = m.selectedFindings(in: a)
        m.markApplied(picked)
        XCTAssertTrue(m.isApplied(m.groups[0]))
        XCTAssertEqual(m.readyGroups.map(\.id), [b.id, c.id])   // the other groups keep their own comments
        m.advanceAfterApplying(from: a.id)
        XCTAssertEqual(m.currentGroupId, b.id)
        m.markApplied(m.selectedFindings(in: m.groups[1]))
        m.advanceAfterApplying(from: b.id)
        XCTAssertEqual(m.currentGroupId, c.id)
        m.markApplied(m.selectedFindings(in: m.groups[2]))
        m.advanceAfterApplying(from: c.id)                       // nothing left: stays on the last group
        XCTAssertEqual(m.currentGroupId, c.id)
    }

    func testMoveAndMerge() {
        let m = BulkReviewModel(findings: [f(1, "A"), f(2, "A"), f(3, "B", suggested: "b")])
        let a = m.groups[0], b = m.groups[1]
        m.move(a.findings[1].id, to: nil)                       // split into a new group
        XCTAssertEqual(m.groups.map { $0.findings.map(\.line) }, [[1], [2], [3]])
        m.move(m.groups[1].findings[0].id, to: b.id)            // the emptied group disappears
        XCTAssertEqual(m.groups.map { $0.findings.map(\.line) }, [[1], [3, 2]])
        m.currentGroupId = b.id
        m.merge(b.id, into: a.id)                               // target without a comment inherits it
        XCTAssertEqual(m.groups.map { $0.findings.map(\.line) }, [[1, 3, 2]])
        XCTAssertEqual(m.groups[0].comment, "b")
        XCTAssertEqual(m.currentGroupId, a.id)
        m.move(m.groups[0].findings[0].id, to: nil)
        m.move(m.groups[1].findings[0].id, to: nil)             // a lone finding cannot be split further
        XCTAssertEqual(m.groups.count, 2)
    }

    func testApplyGroupingAndExport() {
        let list = [f(1, nil, suggested: "one"), f(2, nil, suggested: "two"), f(3, nil, suggested: "three")]
        let m = BulkReviewModel(findings: list)
        XCTAssertTrue(m.needsGrouping)
        m.apply([.init(category: "Async", comment: "shared", indices: [0, 2]), .init(category: "", comment: "generic", indices: [1])], to: list)
        XCTAssertEqual(m.groups.map(\.title), ["Async", FindingGroup.uncategorized])
        XCTAssertEqual(m.groups.map(\.comment), ["shared", "two"])   // a lone finding keeps its own suggestion
        let out = m.exportFindings()
        XCTAssertEqual(out.map(\.category), ["Async", "Async", nil])
        XCTAssertEqual(out.map(\.groupComment), ["shared", "shared", "two"])
        XCTAssertEqual(FindingGroup.make(out).map(\.comment), ["shared", "two"])
    }

    func testAppliedFindingsAreNotReselected() {
        let m = BulkReviewModel(findings: [f(1, "A", suggested: "x"), f(2, "A")])
        let g = m.groups[0]
        m.selected.remove(g.findings[1].id)
        m.markApplied(m.selectedFindings(in: g))
        XCTAssertTrue(m.readyGroups.isEmpty)
        XCTAssertFalse(m.isApplied(g))
        m.setSelected(true, group: g.id)
        XCTAssertEqual(m.selectedFindings(in: g).map(\.line), [2])
    }

    func testParseGrouping() {
        let text = "```json\n[{\"category\": \"A\", \"comment\": \"c\", \"findings\": [0, 2, 9]}, {\"category\": \"B\", \"findings\": [2]}]\n```"
        XCTAssertEqual(ClaudeAgent.parseGrouping(text, count: 4),
                       [.init(category: "A", comment: "c", indices: [0, 2]), .init(category: "", comment: "", indices: [1, 3])])
        XCTAssertNil(ClaudeAgent.parseGrouping("nope", count: 1))
        XCTAssertNil(ClaudeAgent.parseGrouping("[{\"category\": \"A\", \"findings\": [7]}]", count: 2))
    }
}
