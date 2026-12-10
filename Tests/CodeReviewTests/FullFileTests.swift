import XCTest
@testable import CodeReview

final class FullFileTests: XCTestCase {
    private func parse(_ hunks: String) -> [Hunk] {
        let diff = """
        diff --git a/A.swift b/A.swift
        index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644
        --- a/A.swift
        +++ b/A.swift

        """ + hunks
        return DiffParser.parse(Data(diff.utf8))[0].hunks
    }

    func testMergesHunksIntoTheWholeFile() {
        // base: a b c d e f g h i j   head: a b C d e f g h i j k (c → C, k appended)
        let head = ["a", "b", "C", "d", "e", "f", "g", "h", "i", "j", "k"]
        let hunks = parse("""
        @@ -2,3 +2,3 @@
         b
        -c
        +C
         d
        @@ -10 +10,2 @@
         j
        +k

        """)
        let m = FullFileBuilder.merge(newLines: head, hunks: hunks)
        XCTAssertEqual(m.map(\.text), ["a", "b", "c", "C", "d", "e", "f", "g", "h", "i", "j", "k"])
        XCTAssertEqual(m.map(\.kind), [.context, .context, .deletion, .addition, .context, .context, .context, .context,
                                       .context, .context, .context, .addition])
        XCTAssertEqual(m.map(\.new), [1, 2, 0, 3, 4, 5, 6, 7, 8, 9, 10, 11])
        XCTAssertEqual(m.map(\.old), [1, 2, 3, 0, 4, 5, 6, 7, 8, 9, 10, 0])
    }

    func testPureDeletionAndInsertionKeepNumbering() {
        // base: a b c d e   head: a x d e   (b c removed, x added after a ... as separate hunks)
        let head = ["a", "d", "e", "z"]
        let hunks = parse("""
        @@ -2,2 +1,0 @@
        -b
        -c
        @@ -5,0 +4 @@
        +z

        """)
        let m = FullFileBuilder.merge(newLines: head, hunks: hunks)
        XCTAssertEqual(m.map(\.text), ["a", "b", "c", "d", "e", "z"])
        XCTAssertEqual(m.map(\.old), [1, 2, 3, 4, 5, 0])
        XCTAssertEqual(m.map(\.new), [1, 0, 0, 2, 3, 4])
    }

    func testDeletedFileIsAllDeletions() {
        let hunks = parse("""
        @@ -1,2 +0,0 @@
        -a
        -b

        """)
        let m = FullFileBuilder.merge(newLines: [], hunks: hunks)
        XCTAssertEqual(m.map(\.kind), [.deletion, .deletion])
    }

    func testCommentTargets() {
        let m = [FullFileLine(kind: .context, old: 1, new: 1, text: "a"),
                 FullFileLine(kind: .deletion, old: 2, new: 0, text: "b"),
                 FullFileLine(kind: .addition, old: 0, new: 2, text: "B"),
                 FullFileLine(kind: .context, old: 3, new: 3, text: "c")]
        // context line outside the diff → head side
        XCTAssertEqual(FullFileBuilder.commentTarget(m, rows: 3...3).map { "\($0.side) \($0.start)-\($0.end)" }, "right 3-3")
        // a removed line → base side with its old number
        XCTAssertEqual(FullFileBuilder.commentTarget(m, rows: 1...1).map { "\($0.side) \($0.start)-\($0.end) \($0.text)" }, "left 2-2 -b")
        // range starting on the head side skips removed lines
        let r = FullFileBuilder.commentTarget(m, rows: 0...3)!
        XCTAssertEqual(r.side, .right); XCTAssertEqual(r.start, 1); XCTAssertEqual(r.end, 3)
        XCTAssertEqual(r.text, " a\n+B\n c")
    }

    func testSearch() {
        let m = [FullFileLine(kind: .context, old: 1, new: 1, text: "\tlet store = Store()"),
                 FullFileLine(kind: .addition, old: 0, new: 2, text: "store.send(.tap) // STORE"),
                 FullFileLine(kind: .context, old: 2, new: 3, text: "}")]
        let hits = FullFileBuilder.search(m, query: "store")
        XCTAssertEqual(hits.map(\.row), [0, 0, 1, 1])
        // columns are in the displayed text (tab = 4 spaces), case-insensitive
        XCTAssertEqual(hits.map(\.range.location), [8, 16, 0, 20])
        XCTAssertTrue(FullFileBuilder.search(m, query: "").isEmpty)
        XCTAssertTrue(FullFileBuilder.search(m, query: "nothing").isEmpty)
    }

    func testLineSplitting() {
        XCTAssertEqual(FullFileBuilder.lines(of: Data("a\nb\n".utf8)), ["a", "b"])
        XCTAssertEqual(FullFileBuilder.lines(of: Data("a\r\nb".utf8)), ["a", "b"])
        XCTAssertEqual(FullFileBuilder.lines(of: Data()), [])
    }
}
