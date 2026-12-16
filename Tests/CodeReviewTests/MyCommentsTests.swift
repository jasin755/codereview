import XCTest
@testable import CodeReview

@MainActor
final class MyCommentsTests: XCTestCase {
    private func comment(_ path: String, _ line: Int, _ body: String, _ status: CommentStatus = .draft) -> DraftComment {
        DraftComment(path: path, line: line, side: .right, body: body, headSha: "h", lineText: "", status: status)
    }

    func testSameTextsAreOneGroup() {
        let all = [comment("b.swift", 9, "Barva"), comment("a.swift", 1, "Jiné"), comment("a.swift", 20, "Barva"),
                   comment("a.swift", 3, "Barva"), comment("c.swift", 1, "Barva", .posted)]
        let g = CommentGroup.groups(of: all)
        XCTAssertEqual(g.map(\.text), ["Barva", "Jiné"])
        XCTAssertEqual(g[0].comments.map { "\($0.path):\($0.line)" }, ["a.swift:3", "a.swift:20", "b.swift:9"])
    }

    func testSearchInTextAndPathIgnoresDiacritics() {
        let all = [comment("Views/Login.swift", 1, "Tohle je přeprk"), comment("b.swift", 1, "Jiné")]
        XCTAssertEqual(CommentGroup.groups(of: all, matching: "PREPRK").map(\.text), ["Tohle je přeprk"])
        XCTAssertEqual(CommentGroup.groups(of: all, matching: "login").map(\.text), ["Tohle je přeprk"])
        XCTAssertEqual(CommentGroup.groups(of: all, matching: "nic").count, 0)
        // The open comment does not vanish when its text no longer matches.
        XCTAssertEqual(CommentGroup.groups(of: all, matching: "preprk", keeping: .place(all[1].id)).count, 2)
    }

    func testSinglePlaceIsSelectedAsItsText() {
        let a = comment("a.swift", 1, "x"), b = comment("b.swift", 1, "x"), c = comment("c.swift", 1, "y")
        XCTAssertEqual(CommentSelection.place(a.id).listed(in: [a, b, c]), .place(a.id))
        XCTAssertEqual(CommentSelection.place(c.id).listed(in: [a, b, c]), .text("y"))
    }

    func testEditingAndDeletingLeavesSentCommentsAlone() {
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "drafts", number: 1))
        defer {
            s.persist(immediately: true)        // otherwise the delayed save writes the file again after it was removed
            try? FileManager.default.removeItem(at: ReviewStore(pr: s.pr).url)
        }
        let a = comment("a.swift", 1, "přeprk"), b = comment("b.swift", 1, "přeprk"), sent = comment("c.swift", 1, "přeprk", .posted)
        s.state.comments = [a, b, sent]
        s.updateDrafts([a.id], body: "  jen tady\n")
        XCTAssertEqual(s.state.comments.map(\.body), ["jen tady", "přeprk", "přeprk"])
        s.updateDrafts([a.id, b.id, sent.id], body: "překlep")
        XCTAssertEqual(s.state.comments.map(\.body), ["překlep", "překlep", "přeprk"])
        s.updateDrafts([a.id], body: "   ")        // never turns into an empty comment
        XCTAssertEqual(s.state.comments[0].body, "překlep")
        s.deleteDrafts([a.id, sent.id])
        XCTAssertEqual(s.state.comments.map(\.id), [b.id, sent.id])
    }
}
