import XCTest
@testable import CodeReview

/// Plays GitHub with comments that can be rewritten.
@MainActor
private final class FakeComments: SentCommentGateway {
    var time = Date(timeIntervalSince1970: 1_000_000)
    var review: [GHReviewComment] = []
    var conversation: [GHIssueComment] = []
    var edits: [Int] = []
    var writeTimes: [Date] = []
    /// Errors for the next writes; a cut-off write is carried out all the same.
    var failures: [Error] = []

    func currentUser() async throws -> String { "Me" }
    func reviewComments(_ pr: PRRef) async throws -> [GHReviewComment] { review }
    func issueComments(_ pr: PRRef) async throws -> [GHIssueComment] { conversation }
    func updateReviewComment(_ pr: PRRef, id: Int, body: String) async throws {
        try write(id) {
            guard let i = review.firstIndex(where: { $0.id == id }) else { throw GitHubError(status: 404, message: "Not Found") }
            review[i].body = body
        }
    }
    func updateIssueComment(_ pr: PRRef, id: Int, body: String) async throws {
        try write(id) {
            guard let i = conversation.firstIndex(where: { $0.id == id }) else { throw GitHubError(status: 404, message: "Not Found") }
            conversation[i].body = body
        }
    }
    private func write(_ id: Int, _ change: () throws -> Void) throws {
        writeTimes.append(time)
        let failure = failures.isEmpty ? nil : failures.removeFirst()
        if let failure, !GitHubPacer.isNoAnswer(failure) { throw failure }
        try change()
        if let failure { throw failure }
        edits.append(id)
    }

    func add(_ id: Int, _ path: String, _ line: Int?, _ body: String, by user: String = "me", original: Int? = nil, replyTo: Int? = nil) {
        review.append(GHReviewComment(id: id, body: body, path: path, line: line, original_line: original ?? line, side: line == nil ? nil : "RIGHT",
                                      in_reply_to_id: replyTo, user: GHUser(login: user)))
    }
}

@MainActor
final class SentCommentEditorTests: XCTestCase {
    private let gh = FakeComments()
    private var comments: [DraftComment] = []
    private var clock: GitHubPacer.Clock { .init(now: { self.gh.time }, sleep: { self.gh.time += $0; try Task.checkCancellation() }) }

    private func sent(_ path: String, _ line: Int, _ body: String, _ delivery: CommentDelivery?, id: Int? = nil, start: Int? = nil, code: String = "") -> DraftComment {
        DraftComment(path: path, line: line, startLine: start, side: .right, body: body, headSha: "h", lineText: code, status: .posted,
                     githubId: id, delivery: delivery)
    }
    private func edit(_ which: [DraftComment]? = nil, to text: String) async throws -> SentCommentEditor.Outcome {
        let editor = SentCommentEditor(github: gh, pr: PRRef(owner: "o", repo: "r", number: 1), clock: clock,
                                       update: { id, f in self.comments.firstIndex { $0.id == id }.map { f(&self.comments[$0]) } }, report: { _ in })
        return try await editor.edit(which ?? comments, to: text)
    }

    func testOneTextEverywhere() async throws {
        let outside = sent("c.swift", 9, "přeprk", .file, id: 3, code: "let x")
        let shared = [sent("d.swift", 4, "přeprk", .conversation, start: 2), sent("e.swift", 5, "přeprk", .conversation)]
        comments = [sent("a.swift", 1, "přeprk", .line), sent("a.swift", 2, "přeprk", .line), outside] + shared
        gh.add(1, "a.swift", 1, "přeprk"); gh.add(2, "a.swift", 2, "přeprk\r\n")
        gh.add(3, "c.swift", nil, ReviewSender.fileComment(outside, body: "přeprk"))
        gh.add(4, "a.swift", 1, "přeprk", by: "colleague"); gh.add(5, "a.swift", 1, "přeprk", replyTo: 1); gh.add(6, "a.swift", 1, "Jiný")
        // Exactly what the sender posts.
        gh.conversation = [GHIssueComment(id: 8, body: "přeprk", user: GHUser(login: "me")),
                           GHIssueComment(id: 9, body: ReviewSender.conversationComments(for: shared)[0].body, user: GHUser(login: "me"))]

        let r = try await edit(to: "překlep")
        XCTAssertEqual(r, .init(edited: 5, missing: 0))
        XCTAssertEqual(gh.edits, [1, 2, 3, 9])        // the shared comment only once
        XCTAssertEqual(gh.review.map(\.body), ["překlep", "překlep", "**Řádek 9** (mimo diff)\n```\nlet x\n```\n\npřeklep", "přeprk", "přeprk", "Jiný"])
        XCTAssertEqual(gh.conversation[0].body, "přeprk")
        XCTAssertEqual(gh.conversation[1].body, "překlep\n\n- `d.swift:2-4`\n- `e.swift:5`")
        XCTAssertTrue(comments.allSatisfy { $0.body == "překlep" })
        XCTAssertEqual(comments.map(\.githubId), [1, 2, 3, 9, 9])
        for (a, b) in zip(gh.writeTimes, gh.writeTimes.dropFirst()) { XCTAssertGreaterThanOrEqual(b.timeIntervalSince(a), 1) }
        // And once more, now that the ids are known.
        let again = try await edit(to: "Podruhé")
        XCTAssertEqual(again, .init(edited: 5, missing: 0))
        XCTAssertEqual(gh.conversation[1].body, "Podruhé\n\n- `d.swift:2-4`\n- `e.swift:5`")
    }

    func testOnlyTheChosenPlace() async throws {
        comments = [sent("a.swift", 1, "x", .line), sent("a.swift", 7, "x", .line)]
        // New commits moved the first comment to the line where the second one was written.
        gh.add(1, "a.swift", 7, "x", original: 1); gh.add(2, "a.swift", 12, "x", original: 7)
        _ = try await edit([comments[1]], to: "y")
        XCTAssertEqual(gh.edits, [2])
        XCTAssertEqual(comments.map(\.body), ["x", "y"])
    }

    func testCommentsChangedOrDeletedOnGitHubAreLeftAlone() async throws {
        comments = [sent("a.swift", 1, "x", .line, id: 1), sent("b.swift", 1, "x", .line, id: 2), sent("c.swift", 1, "x", .line)]
        gh.add(1, "a.swift", 1, "upraveno na webu"); gh.add(3, "c.swift", 1, "x")
        gh.failures = [GitHubError(status: 404, message: "Not Found")]
        let r = try await edit(to: "y")
        XCTAssertEqual(r, .init(edited: 0, missing: 3))
        XCTAssertEqual(gh.review.map(\.body), ["upraveno na webu", "x"])
        XCTAssertTrue(comments.allSatisfy { $0.body == "x" })
    }

    func testLimitsTimeoutsAndContinuingAfterAnError() async throws {
        comments = (1...6).map { sent("a.swift", $0, "x", .line) }
        for i in 1...6 { gh.add(i, "a.swift", i, "x") }
        gh.failures = [GitHubError(status: 403, message: "You have exceeded a secondary rate limit"), GitHubError(status: 502, message: "Server Error")]
        let r = try await edit([comments[0], comments[1]], to: "y")
        XCTAssertEqual(r.edited, 2)
        gh.failures = [URLError(.notConnectedToInternet)]
        do { _ = try await edit(to: "y"); XCTFail() } catch {}
        // The fourth was changed, but the answer never came and the app was closed.
        gh.review[3].body = "y"
        gh.edits = []
        let left = comments.filter { $0.body == "x" }
        XCTAssertEqual(left.count, 4)
        let rest = try await edit(left, to: "y")
        XCTAssertEqual(rest, .init(edited: 4, missing: 0))
        XCTAssertEqual(gh.edits, [3, 5, 6])
    }

    func testSessionReportsTheResult() async throws {
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "sent", number: 1))
        defer {
            s.persist(immediately: true)
            try? FileManager.default.removeItem(at: ReviewStore(pr: s.pr).url)
        }
        let draft = DraftComment(path: "a.swift", line: 3, side: .right, body: "x", headSha: "h", lineText: "")
        s.state.comments = [sent("a.swift", 1, "x", .line), sent("a.swift", 2, "x", .conversation), sent("b.swift", 2, "x", .conversation), draft]
        gh.add(1, "a.swift", 1, "x")
        XCTAssertEqual(s.sharingComment(with: s.state.comments[0]).count, 1)
        XCTAssertEqual(s.sharingComment(with: s.state.comments[2]).map(\.path), ["b.swift", "a.swift"])
        s.editSent(Set(s.state.comments.map(\.id)), to: " y ", gateway: gh, clock: clock)
        XCTAssertTrue(s.isEditingSent)
        for _ in 0..<200 where s.isEditingSent { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(s.isEditingSent)
        XCTAssertNil(s.editProgress)
        XCTAssertEqual(s.state.comments.map(\.body), ["y", "x", "x", "x"])
        XCTAssertEqual(s.editResult, "Opraveno na GitHubu: 1 místo.")
        XCTAssertTrue(s.editError?.hasPrefix("2 komentáře") == true)
        s.showMyComments()
        XCTAssertEqual(s.commentsRequest?.status, .draft)
    }
}
