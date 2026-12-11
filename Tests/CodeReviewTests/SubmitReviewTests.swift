import XCTest
@testable import CodeReview

@MainActor
final class SubmitReviewTests: XCTestCase {
    private func session() -> ReviewSession {
        let diff = """
        diff --git a/A.swift b/A.swift
        index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644
        --- a/A.swift
        +++ b/A.swift
        @@ -1,3 +1,3 @@
         struct A {
        -\tlet a = 1
        +\tlet a = 2
         }
        diff --git a/Dir/Old Name.swift b/Dir/B+New.swift
        similarity index 90%
        rename from Dir/Old Name.swift
        rename to Dir/B+New.swift
        index 3333333333333333333333333333333333333333..4444444444444444444444444444444444444444 100644
        --- a/Dir/Old Name.swift
        +++ b/Dir/B+New.swift
        @@ -1,3 +1,3 @@
         struct B {
        -\tlet b = 1
        +\tlet b = 2
         }

        """
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "submit", number: 1))
        s.fullFiles = DiffParser.parse(Data(diff.utf8))
        s.headSha = "head"
        s.mergeBase = "base"
        return s
    }

    private func comment(_ s: ReviewSession, _ path: String, line: Int, startLine: Int? = nil, side: Side = .right,
                         body: String = "text") -> DraftComment {
        DraftComment(path: path, line: line, startLine: startLine, side: side, body: body, headSha: "commented", lineText: "")
    }

    func testPlacementWithoutGitHubCap() {
        let s = session()
        XCTAssertEqual(s.placement(of: comment(s, "A.swift", line: 2)), .inline)
        XCTAssertEqual(s.placement(of: comment(s, "A.swift", line: 40)), .file)
        XCTAssertEqual(s.placement(of: comment(s, "NotInThePR.swift", line: 2)), .manual)
    }

    /// GitHub keeps only the first 3000 files of a PR's diff and refuses comments on the rest.
    func testFilesBeyondGitHubCapAreLeftToTheUser() {
        let s = session()
        s.githubDiffPaths = ["A.swift"]
        XCTAssertEqual(s.placement(of: comment(s, "A.swift", line: 2)), .inline)
        XCTAssertEqual(s.placement(of: comment(s, "A.swift", line: 40)), .file)
        XCTAssertEqual(s.placement(of: comment(s, "Dir/B+New.swift", line: 2)), .manual)
        XCTAssertEqual(s.placement(of: comment(s, "Dir/B+New.swift", line: 40)), .manual)
    }

    func testManualCommentMarkedAsWritten() {
        let s = session()
        addTeardownBlock { try? FileManager.default.removeItem(at: ReviewStore(pr: PRRef(owner: "test", repo: "submit", number: 1)).url) }
        s.githubDiffPaths = ["A.swift"]
        let manual = comment(s, "Dir/B+New.swift", line: 2)
        s.state.comments = [comment(s, "A.swift", line: 2), manual]
        XCTAssertEqual(s.draftCount, 2)
        s.markWritten(manual)
        XCTAssertEqual(s.draftCount, 1)
        XCTAssertEqual(s.state.comments.map(\.status), [.draft, .posted])
        // It is what the next launch loads, too.
        XCTAssertEqual(ReviewStore(pr: s.pr).load(pr: s.pr).comments.map(\.status), [.draft, .posted])
    }

    func testLinesOfAManualComment() {
        let s = session()
        XCTAssertEqual(SubmitReviewSheet.lines(comment(s, "A.swift", line: 12)), "řádek 12")
        XCTAssertEqual(SubmitReviewSheet.lines(comment(s, "A.swift", line: 12, startLine: 5)), "řádky 5–12")
        XCTAssertEqual(SubmitReviewSheet.lines(comment(s, "A.swift", line: 12, startLine: 12)), "řádek 12")
        XCTAssertEqual(SubmitReviewSheet.lines(comment(s, "A.swift", line: 3, side: .left)), "řádek 3 (původní verze)")
    }
}
