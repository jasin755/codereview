import XCTest
@testable import CodeReview

/// Plays GitHub: refuses comments on given paths and enforces the write limit.
@MainActor
private final class FakeGitHub: ReviewGateway {
    var time = Date(timeIntervalSince1970: 1_000_000)
    var refuses: (String) -> Bool = { _ in false }
    var perMinute = 80, perHour = 500
    var listed = Set<String>()
    var failAfter: Int?
    /// Most comments a review may have to be finished in time; `true` = the cut-off review is created all the same.
    var inTime = 1000
    var createsCutOff = false
    var cutOff = 0
    var conversationCutOffs = 0
    var readCutOffs = 0
    private(set) var attempts: [Date] = []
    private(set) var limited = 0
    var lines: [GitHubAPI.ReviewCommentInput] = []
    var files: [String] = []
    var conversation: [String] = []
    var verdicts: [String] = []

    private func countWrite() throws {
        attempts.append(time)
        if let failAfter, attempts.count > failAfter { throw URLError(.notConnectedToInternet) }
        if attempts.filter({ time.timeIntervalSince($0) < 60 }).count > perMinute || attempts.filter({ time.timeIntervalSince($0) < 3600 }).count > perHour {
            limited += 1
            throw GitHubError(status: 403, message: "You have exceeded a secondary rate limit")
        }
    }
    func createReview(_ pr: PRRef, commitId: String, event: String, body: String, comments: [GitHubAPI.ReviewCommentInput]) async throws -> Int {
        try countWrite()
        if comments.count > inTime || (inTime == 0 && comments.count > 0) {
            cutOff += 1
            if createsCutOff { lines += comments }
            throw GitHubError(status: 502, message: "Server Error")
        }
        if comments.contains(where: { refuses($0.path) }) { throw GitHubError(status: 422, message: "Path could not be resolved") }
        if comments.isEmpty { verdicts.append(event) }
        lines += comments
        return 1
    }
    func createFileComment(_ pr: PRRef, commitId: String, path: String, body: String) async throws -> Int {
        try countWrite(); files.append(path); return 7
    }
    func createIssueComment(_ pr: PRRef, body: String) async throws -> Int { 
        try countWrite(); conversation.append(body)
        if conversationCutOffs > 0 { conversationCutOffs -= 1; throw GitHubError(status: 502, message: "Server Error") }
        return 1
    }
    func reviewComments(_ pr: PRRef) async throws -> [GHReviewComment] {
        if readCutOffs > 0 { readCutOffs -= 1; throw GitHubError(status: 502, message: "Server Error") }
        return lines.map { GHReviewComment(id: 1, body: $0.body, path: $0.path, line: $0.line, side: $0.side.rawValue) }
    }
    func issueCommentBodies(_ pr: PRRef) async throws -> [String] { conversation }
    func changedPaths(_ pr: PRRef) async throws -> Set<String> { listed }
}

@MainActor
final class ReviewSenderTests: XCTestCase {
    private let gh = FakeGitHub()
    private var comments: [DraftComment] = []
    private var waits: [Date] = []

    private func make(_ n: Int, texts: Int = 3) {
        comments = (0..<n).map {
            DraftComment(path: "F\($0 / 2).swift", line: $0 + 1, side: .right, body: "Text \($0 % texts)", headSha: "h", lineText: "x")
        }
    }
    private func send(event: String = "COMMENT", body: String = "", oversized: Bool = false, head: String = "h", conversationOnly: Bool = false) async throws -> ReviewSender.Outcome {
        let clock = ReviewSender.Clock(now: { self.gh.time }, sleep: { self.gh.time += $0; try Task.checkCancellation() })
        let sender = ReviewSender(github: gh, pr: PRRef(owner: "o", repo: "r", number: 1), head: head, oversized: oversized, clock: clock,
                                  isInDiff: { !$0.path.hasPrefix("Outside") }, isStartInDiff: { _ in true },
                                  draft: { id in self.comments.first { $0.id == id } },
                                  update: { id, f in self.comments.firstIndex { $0.id == id }.map { f(&self.comments[$0]) } },
                                  report: { if let w = $0.waitingUntil { self.waits.append(w) } })
        return try await sender.send(comments.filter { $0.status == .draft }.map(\.id), event: event, body: body, conversationOnly: conversationOnly)
    }
    private var allPosted: Bool { comments.allSatisfy { $0.status == .posted } }

    func testEverythingAccepted() async throws {
        make(120)
        comments.append(DraftComment(path: "Outside.swift", line: 3, side: .right, body: "o", headSha: "h", lineText: ""))
        let r = try await send(event: "APPROVE", body: "ok")
        XCTAssertEqual(r, .init(line: 120, file: 1, conversation: 0))
        XCTAssertEqual(gh.attempts.count, 3 + 1 + 1)
        XCTAssertEqual(gh.verdicts, ["APPROVE"])
        XCTAssertTrue(allPosted); XCTAssertEqual(comments.last?.delivery, .file); XCTAssertEqual(comments.last?.githubId, 7)
    }

    /// The reported case: a PR where GitHub takes no line comment at all.
    func testHugePRWhereGitHubRefusesEverything() async throws {
        make(433, texts: 45)
        gh.refuses = { _ in true }
        let r = try await send(event: "REQUEST_CHANGES", body: "souhrn")
        XCTAssertEqual(r, .init(line: 0, file: 0, conversation: 433))
        XCTAssertEqual(gh.attempts.count, 1 + ReviewSender.probes + 45 + 1)   // used to be 847 + 45 + 1
        XCTAssertEqual(gh.limited, 0)
        XCTAssertEqual(gh.verdicts, ["REQUEST_CHANGES"])
        XCTAssertTrue(allPosted)
        XCTAssertEqual(Set(comments.map(\.delivery)), [.conversation])
        // every place is in exactly one conversation comment
        XCTAssertEqual(gh.conversation.joined(separator: "\n").components(separatedBy: "- `F").count - 1, 433)
    }

    func testOnlyTheCulpritsGoToTheConversation() async throws {
        make(200)
        gh.refuses = { ["F3.swift", "F40.swift", "F99.swift"].contains($0) }
        let r = try await send()
        XCTAssertEqual(r, .init(line: 194, file: 0, conversation: 6))
        XCTAssertEqual(Set(comments.filter { $0.delivery == .conversation }.map(\.path)), ["F3.swift", "F40.swift", "F99.swift"])
        XCTAssertEqual(gh.limited, 0)
    }

    func testFilesGitHubDoesNotListAreNotTried() async throws {
        make(40)
        gh.listed = ["F0.swift", "F1.swift"]
        gh.refuses = { !self.gh.listed.contains($0) }
        let r = try await send(oversized: true)
        XCTAssertEqual(r, .init(line: 4, file: 0, conversation: 36))
        XCTAssertEqual(gh.attempts.count, 1 + 3)
        XCTAssertEqual(comments.last?.refusalReason?.contains("3 000"), true)
    }

    func testWaitsWhenGitHubSaysSoAndThenFinishes() async throws {
        make(300, texts: 100)
        gh.refuses = { _ in true }
        gh.perMinute = 20
        let r = try await send()
        XCTAssertEqual(r.total, 300); XCTAssertTrue(allPosted)
        XCTAssertGreaterThan(gh.limited, 0); XCTAssertFalse(waits.isEmpty)
        XCTAssertEqual(gh.conversation.count, 100)      // nothing was posted twice
    }

    func testGivesUpAfterSeveralWaits() async throws {
        make(10); gh.perMinute = 0
        do { _ = try await send(); XCTFail("should throw") } catch let e as GitHubError { XCTAssertTrue(e.isRateLimit) }
        XCTAssertEqual(gh.attempts.count, ReviewSender.maxWaits + 1)
        XCTAssertTrue(comments.allSatisfy { $0.status == .draft && $0.refusedAtHead == nil })
    }

    func testContinuesAfterAFailureWithoutDuplicates() async throws {
        make(120, texts: 20)
        gh.refuses = { _ in true }
        gh.failAfter = 15
        do { _ = try await send(event: "REQUEST_CHANGES", body: "x"); XCTFail("should throw") } catch is URLError {}
        XCTAssertEqual(gh.conversation.count, 15 - 9); XCTAssertEqual(gh.verdicts, [])
        // one comment got through but its answer was lost
        let lost = ReviewSender.conversationComments(for: comments.filter { $0.status == .draft })[0]
        gh.conversation.append(lost.body)
        let before = gh.attempts.count
        gh.failAfter = nil
        _ = try await send(event: "REQUEST_CHANGES", body: "x")
        XCTAssertEqual(gh.attempts.count - before, 13 + 1)      // the refused ones are not tried on their lines again
        XCTAssertEqual(Set(gh.conversation).count, 20); XCTAssertEqual(gh.conversation.count, 20)
        XCTAssertEqual(gh.verdicts, ["REQUEST_CHANGES"]); XCTAssertTrue(allPosted)
    }

    func testLineCommentsWithALostAnswerAreNotRepeated() async throws {
        make(10)
        gh.lines = [.init(path: comments[0].path, line: comments[0].line, side: .right, startLine: nil, body: comments[0].body)]
        let r = try await send()
        XCTAssertEqual(r.line, 10); XCTAssertEqual(gh.lines.count, 10)
    }

    func testRefusalsAreForgottenWithNewCommits() async throws {
        make(2)
        for i in comments.indices { comments[i].refusedAtHead = "old" }
        let r = try await send(head: "new")
        XCTAssertEqual(r.line, 2)
    }

    /// The second reported case: GitHub does not finish a batch within its 10 seconds (502).
    func testSmallerBatchesWhenGitHubIsTooSlow() async throws {
        make(277)
        gh.listed = Set(comments.map(\.path)); gh.inTime = 3
        let r = try await send(oversized: true)
        XCTAssertEqual(r, .init(line: 277, file: 0, conversation: 0))
        XCTAssertEqual(gh.lines.count, 277)
        XCTAssertEqual(gh.cutOff, 2)                 // 10 → 5 → 2
        XCTAssertEqual(gh.limited, 0)
    }

    func testCutOffReviewsThatWereCreatedAreNotRepeated() async throws {
        make(60); gh.inTime = 3; gh.createsCutOff = true
        let r = try await send()
        XCTAssertEqual(r.line, 60); XCTAssertEqual(gh.lines.count, 60); XCTAssertTrue(allPosted)
    }

    func testOffersConversationWhenNotEvenOneCommentFits() async throws {
        make(30); gh.inTime = 0
        do { _ = try await send(); XCTFail("should throw") } catch is ReviewSender.LinesUnanswered {}
        XCTAssertTrue(comments.allSatisfy { $0.status == .draft }); XCTAssertEqual(gh.conversation, [])   // the user decides
        let r = try await send(conversationOnly: true)
        XCTAssertEqual(r, .init(line: 0, file: 0, conversation: 30)); XCTAssertEqual(gh.conversation.count, 3)
    }

    func testConversationCommentWithA502IsNotRepeated() async throws {
        make(9); gh.conversationCutOffs = 2; gh.readCutOffs = 2
        _ = try await send(conversationOnly: true)
        XCTAssertEqual(gh.conversation.count, 3); XCTAssertTrue(allPosted)
    }

    func testErrorKinds() {
        XCTAssertTrue(ReviewSender.isNoAnswer(GitHubError(status: 502, message: "Server Error")))
        XCTAssertFalse(ReviewSender.isNoAnswer(URLError(.notConnectedToInternet)))
        XCTAssertTrue(GitHubError(status: 403, message: "You have exceeded a secondary rate limit").isRateLimit)
        XCTAssertTrue(GitHubError(status: 422, message: "was submitted too quickly").isRateLimit)
        XCTAssertTrue(GitHubError(status: 422, message: "Path could not be resolved").isPlacementError)
        XCTAssertFalse(GitHubError(status: 403, message: "Resource not accessible").isRateLimit)
    }

    func testLongPlaceListsAreSplit() {
        make(1500, texts: 1)
        for i in comments.indices { comments[i].path = String(repeating: "dir/", count: 20) + comments[i].path }
        let g = ReviewSender.conversationComments(for: comments)
        XCTAssertGreaterThan(g.count, 1)
        XCTAssertTrue(g.allSatisfy { $0.body.count <= ReviewSender.maxBody })
        XCTAssertEqual(g.reduce(0) { $0 + $1.comments.count }, 1500)
    }
}
