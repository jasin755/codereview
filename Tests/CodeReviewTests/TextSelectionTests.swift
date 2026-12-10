import XCTest
@testable import CodeReview

@MainActor
final class TextSelectionTests: XCTestCase {
    private func coordinator(split: Bool = false) -> DiffTableView.Coordinator {
        let diff = """
        diff --git a/A.swift b/A.swift
        index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644
        --- a/A.swift
        +++ b/A.swift
        @@ -1,3 +1,3 @@
         struct FieldBadge: View {
        -\tlet title = "Žluťoučký"
        +\tlet title = "kůň"
         }

        """
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "selection", number: 1))
        let files = DiffParser.parse(Data(diff.utf8))
        s.fullFiles = files
        s.files = files
        s.recomputeVisible()
        let c = DiffTableView.Coordinator(session: s)
        // Unified rows regardless of the user's split-view setting (the tests run inside the real app).
        c.rows = RowBuilder.build(RowBuildInput(files: files, visible: s.visible, collapsed: { _ in false }, largeHidden: { _ in false },
                                                split: false, comments: [], threads: [])).0
        return c
    }

    private func row(_ c: DiffTableView.Coordinator, containing text: String) -> Int {
        c.rows.indices.first { c.isCodeRow($0) && (c.displayedText(row: $0, side: nil) ?? "").contains(text) }!
    }

    func testWordOnOneLine() {
        let c = coordinator()
        let r = row(c, containing: "FieldBadge")
        c.textSel = TextSelection(anchor: TextPos(row: r, col: 7), head: TextPos(row: r, col: 17), side: nil)
        XCTAssertEqual(c.selectedText(), "FieldBadge")
        XCTAssertEqual(c.copyableText(), "FieldBadge")
    }

    func testAcrossLinesBackwardsWithTabsAndDiacritics() {
        let c = coordinator()
        let a = row(c, containing: "FieldBadge"), b = row(c, containing: "Žluťoučký")
        // Dragged upwards: head before anchor. Tabs are shown as 4 spaces, so columns count those.
        c.textSel = TextSelection(anchor: TextPos(row: b, col: 27), head: TextPos(row: a, col: 7), side: nil)
        XCTAssertEqual(c.selectedText(), "FieldBadge: View {\n    let title = \"Žluťoučký\"")
    }

    func testEmptySelectionCopiesNothing() {
        let c = coordinator()
        let r = row(c, containing: "FieldBadge")
        c.textSel = TextSelection(anchor: TextPos(row: r, col: 3), head: TextPos(row: r, col: 3), side: nil)
        XCTAssertNil(c.selectedText())
        XCTAssertNil(c.selectedColumns(row: r, side: nil))
    }
}
