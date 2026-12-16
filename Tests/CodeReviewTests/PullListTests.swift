import XCTest
@testable import CodeReview

/// Answers the app's GraphQL queries from a few made-up repositories.
private actor FakeGitHub {
    struct Pull { var number: Int; var author = "ann"; var labels: [String] = []; var title = "T"; var body = ""; var draft = false }

    var repos: [String: [Pull]]
    var sso: Set<String> = []
    /// Requests for more PRs than this time out.
    var mostAtOnce = Int.max
    var down: Set<String> = []
    private(set) var requests: [[String]] = []

    init(_ repos: [String: [Pull]]) { self.repos = repos }

    func set(sso: Set<String> = [], mostAtOnce: Int = .max, down: Set<String> = []) { self.sso = sso; self.mostAtOnce = mostAtOnce; self.down = down }
    func add(_ p: Pull, to repo: String) { repos[repo, default: []].append(p) }

    private func node(_ p: Pull, _ slug: String) -> [String: Any] {
        ["number": p.number, "title": p.title, "body": p.body, "state": "OPEN", "isDraft": p.draft,
         "createdAt": "2026-12-01T10:00:00Z", "updatedAt": String(format: "2026-12-02T10:%02d:%02dZ", p.number / 60 % 60, p.number % 60),
         "headRefOid": "head\(p.number)", "headRefName": "feature", "baseRefName": "main", "additions": 1, "deletions": 1, "changedFiles": 1,
         "totalCommentsCount": 0, "author": ["login": p.author], "labels": ["nodes": p.labels.map { ["name": $0, "color": "ff0000"] }],
         "reviewDecision": NSNull(), "viewerLatestReview": NSNull()]
    }

    func answer(_ query: String, _ v: [String: Any]) throws -> Data {
        var data: [String: Any] = [:]
        var errors: [[String: Any]] = []
        if query.contains("viewer { login }") {
            data = ["viewer": ["login": "me"], "search": ["nodes": [["number": 1, "repository": ["nameWithOwner": "o/a"]], [String: Any]()]]]
        } else if query.contains("repositories(") {
            let all = repos.keys.sorted()
            let from = Int(v["after"] as? String ?? "0")!
            let page = all.dropFirst(from).prefix(2)
            data = ["viewer": ["repositories": ["nodes": page.map { ["nameWithOwner": $0, "pullRequests": ["totalCount": repos[$0]!.count]] },
                                                "pageInfo": ["hasNextPage": from + 2 < all.count, "endCursor": "\(from + 2)"]]]]
        } else {
            var i = 0
            var asked: [String] = []
            let size = query.firstMatch(of: #/first: (\d+), after/#).map { Int($0.1)! } ?? 0
            while let o = v["o\(i)"] as? String, let n = v["n\(i)"] as? String {
                let wanted = "\(o)/\(n)"
                asked.append(wanted)
                let slug = repos.keys.first { $0.lowercased() == wanted.lowercased() }
                if let number = v["p\(i)"] as? Int {
                    let found = slug.flatMap { s in repos[s]!.first { $0.number == number }.map { node($0, s) } }
                    data["r\(i)"] = ["pullRequest": found.map { $0 as Any } ?? NSNull()]
                } else if let slug, !sso.contains(slug) {
                    let from = Int(v["c\(i)"] as? String ?? "0")!
                    data["r\(i)"] = ["nameWithOwner": slug, "pullRequests": [
                        "nodes": repos[slug]!.dropFirst(from).prefix(size).map { node($0, slug) },
                        "pageInfo": ["hasNextPage": from + size < repos[slug]!.count, "endCursor": "\(from + size)"]]] as [String: Any]
                } else {
                    data["r\(i)"] = NSNull()
                    errors.append(["message": slug == nil ? "Could not resolve" : "Resource protected by organization SAML enforcement.",
                                   "type": slug == nil ? "NOT_FOUND" : "FORBIDDEN", "path": ["r\(i)"]])
                }
                i += 1
            }
            requests.append(asked)
            if size * asked.count > mostAtOnce || !down.isDisjoint(with: asked) { throw GitHubError(status: 502, message: "Server Error") }
        }
        var answer: [String: Any] = ["data": data]
        if !errors.isEmpty { answer["errors"] = errors }
        return try JSONSerialization.data(withJSONObject: answer)
    }

    nonisolated var loader: PullListLoader {
        PullListLoader(send: { try await self.answer($0, $1) },
                       probe: { _ in throw GitHubError(status: 403, message: "SSO", ssoURL: URL(string: "https://github.com/orgs/x/sso")) })
    }
}

@MainActor
final class PullListTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: "PullListTests")
        defaults.removePersistentDomain(forName: "PullListTests")
    }
    override func tearDown() { defaults.removePersistentDomain(forName: "PullListTests") }

    private func repo(_ s: String) -> RepoSummary { RepoSummary(slug: s, openPulls: 50) }
    private func pulls(_ n: Int) -> [FakeGitHub.Pull] { (1...n).map { .init(number: $0) } }

    // MARK: Loading

    func testPagesThroughLargeRepositoriesAndSharesRequestsBetweenSmallOnes() async throws {
        let hub = FakeGitHub(["o/big": pulls(120), "o/x": pulls(2), "o/y": pulls(3)])
        let r = try await hub.loader.openPulls(in: [.init(slug: "o/big", openPulls: 120), .init(slug: "o/x", openPulls: 2), .init(slug: "o/y", openPulls: 3)])
        XCTAssertEqual(r.pulls.count, 125)
        XCTAssertEqual(Set(r.pulls.map(\.id)).count, 125)
        XCTAssertTrue(r.problems.isEmpty)
        let requests = await hub.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.contains(["o/x", "o/y"]))
    }

    func testTimeoutsAreSplitAndReportedOnlyForTheRepositoryThatFails() async throws {
        let hub = FakeGitHub(["o/a": pulls(60), "o/b": pulls(2), "o/c": pulls(2)])
        await hub.set(mostAtOnce: 50, down: ["o/c"])
        let r = try await hub.loader.openPulls(in: ["o/a", "o/b", "o/c"].map { RepoSummary(slug: $0, openPulls: 2) })
        XCTAssertEqual(r.pulls.count, 62)
        XCTAssertEqual(r.problems.map(\.slug), ["o/c"])
        XCTAssertTrue(r.problems[0].isTemporary)
    }

    func testMissingAndProtectedRepositoriesDoNotHideTheOthers() async throws {
        let hub = FakeGitHub(["o/a": pulls(1), "x/secret": pulls(1)])
        await hub.set(sso: ["x/secret"])
        let r = try await hub.loader.openPulls(in: [repo("O/A"), repo("o/nothing"), repo("x/secret")])
        XCTAssertEqual(r.pulls.map(\.id), ["o/a#1"], "GitHub's spelling decides where the local review is stored")
        XCTAssertEqual(Set(r.problems.map(\.slug)), ["o/nothing", "x/secret"])
        XCTAssertEqual(r.problems.first { $0.slug == "x/secret" }?.ssoURL?.absoluteString, "https://github.com/orgs/x/sso")
    }

    func testListsAllRepositoriesAcrossPages() async throws {
        let hub = FakeGitHub(["o/a": pulls(1), "o/b": [], "o/c": pulls(3)])
        let r = try await hub.loader.repositories()
        XCTAssertEqual(r.repos, [.init(slug: "o/a", openPulls: 1), .init(slug: "o/b", openPulls: 0), .init(slug: "o/c", openPulls: 3)])
        let requested = try await hub.loader.pulls([PRRef(owner: "o", repo: "c", number: 2), PRRef(owner: "o", repo: "c", number: 9)])
        XCTAssertEqual(requested.map(\.id), ["o/c#2"])
    }

    // MARK: The list

    private func list(_ hub: FakeGitHub, cache: URL? = nil) -> PullList { PullList(cache: cache, defaults: defaults) { hub.loader } }

    func testLoadsWatchedRepositoriesAndRemembersThem() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("pulls-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: cache) }
        let hub = FakeGitHub(["o/a": pulls(2), "o/b": pulls(1)])
        let l = list(hub, cache: cache)
        await l.load()
        XCTAssertNil(l.failure)
        XCTAssertEqual(l.pulls.count, 3)
        XCTAssertEqual(l.repoCounts.map(\.name), ["o/a", "o/b"])
        l.filter.scope = .waiting
        XCTAssertEqual(l.listed.map(\.id), ["o/a#1"])

        l.filter = PullFilter(repo: "o/b")
        l.watched = WatchedRepos(all: false, selected: ["o/a"])
        XCTAssertEqual(Set(l.pulls.map(\.ref.slug)), ["o/a"], "gone right away")
        XCTAssertNil(l.filter.repo)
        l.refresh()     // in place of the delayed one
        await l.load()
        XCTAssertEqual(l.pulls.count, 2)

        for _ in 0..<50 where !FileManager.default.fileExists(atPath: cache.path) { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let again = list(hub, cache: cache)
        XCTAssertEqual(again.watched, WatchedRepos(all: false, selected: ["o/a"]))
        XCTAssertEqual(again.pulls.count, 2, "shown before GitHub answers")
    }

    func testPullsOfATemporarilyUnavailableRepositoryStay() async {
        let hub = FakeGitHub(["o/a": pulls(1), "o/b": pulls(1)])
        let l = list(hub)
        await l.load()
        await hub.set(down: ["o/b"])
        await hub.add(.init(number: 7), to: "o/a")
        await l.load()
        XCTAssertEqual(Set(l.pulls.map(\.id)), ["o/a#1", "o/a#7", "o/b#1"])
        XCTAssertEqual(l.problems.map(\.slug), ["o/b"])
    }

    func testWithoutTokenSaysSo() async {
        let l = PullList(defaults: defaults) { nil }
        await l.load()
        XCTAssertEqual(l.failure, .noToken)
    }

    // MARK: Filters

    private func filterable() async -> PullList {
        let hub = FakeGitHub(["o/a": [
            .init(number: 1, author: "ann", labels: ["bug", "ui"], title: "Přihlášení biometrií", body: "První řádek\r\nOpravuje žluťoučký pád"),
            .init(number: 2, author: "bob", labels: ["bug"], title: "Platby"),
            .init(number: 3, author: "cyd", labels: ["ui"], title: "Karty", draft: true),
        ]])
        let l = list(hub)
        await l.load()
        return l
    }

    func testAuthorsAndLabels() async {
        let l = await filterable()
        l.filter.authors = ["ann", "cyd"]
        XCTAssertEqual(l.listed.map(\.ref.number), [3, 1])
        XCTAssertEqual(l.labelCounts.map { "\($0.name) \($0.count)" }, ["ui 2", "bug 1"])
        XCTAssertEqual(l.authorCounts.map(\.name), ["ann", "bob", "cyd"], "others can still be added")
        l.filter = PullFilter(labels: ["bug", "ui"])
        XCTAssertEqual(l.listed.map(\.ref.number), [1])
        l.filter.anyLabel = true
        XCTAssertEqual(l.listed.map(\.ref.number), [3, 2, 1])
        l.filter.hideDrafts = true
        XCTAssertEqual(l.listed.map(\.ref.number), [2, 1])
        XCTAssertEqual(list(FakeGitHub([:])).filter, l.filter, "kept for the next launch")
    }

    func testFullTextSearch() async {
        let l = await filterable()
        func found(_ s: String) -> [Int] { l.filter.text = s; return l.listed.map(\.ref.number) }
        XCTAssertEqual(found("prihlaseni"), [1])
        XCTAssertEqual(found("ZLUTOUCKY biometrii"), [1], "all words, anywhere")
        XCTAssertEqual(found("zlutoucky platby"), [])
        XCTAssertEqual(found("#2"), [2])
        XCTAssertEqual(found("bob"), [2])
        XCTAssertEqual(found("ui"), [3, 1])
        l.filter.text = "zlutoucky"
        XCTAssertEqual(l.filter.excerpt(l.listed[0]), "Opravuje žluťoučký pád")
        l.filter.text = "biometrii"
        XCTAssertNil(l.filter.excerpt(l.listed[0]), "the title already shows it")
        XCTAssertEqual(list(FakeGitHub([:])).filter.text, "", "a forgotten search must not hide PRs after the next launch")
    }

    func testRepositoryFromText() {
        XCTAssertEqual(WatchedRepos.parse(" apple/swift "), "apple/swift")
        XCTAssertEqual(WatchedRepos.parse("https://github.com/apple/swift/pull/12"), "apple/swift")
        XCTAssertEqual(WatchedRepos.parse("git@github.com:apple/swift.git"), "apple/swift")
        XCTAssertNil(WatchedRepos.parse("apple"))
        XCTAssertNil(WatchedRepos.parse("a/b/c"))
        XCTAssertNil(WatchedRepos.parse("a b/c"))
    }

    // MARK: Going back and forth

    func testReviewIsNeverOpenTwiceAndWorkingOnesAreKept() {
        let reviews = OpenReviews()
        func ref(_ n: Int) -> PRRef { PRRef(owner: "test", repo: "open", number: n) }
        weak var first: ReviewSession?
        weak var second: ReviewSession?
        autoreleasepool {
            let a = reviews.open(ref(1)).session
            a.aiRunning = true
            first = a
            second = reviews.open(ref(2)).session
            let again = reviews.open(PRRef(owner: "Test", repo: "Open", number: 2))
            XCTAssertTrue(again.session === second)
            XCTAssertFalse(again.isNew)
            for n in 3...6 { _ = reviews.open(ref(n)) }
        }
        XCTAssertNotNil(first, "the assistant is still answering")
        XCTAssertNil(second)
        XCTAssertNotNil(reviews.session(for: ref(6)))
    }

    func testLocalProgressIsReadFromTheSavedReview() throws {
        let ref = PRRef(owner: "test", repo: "progress", number: 1)
        let store = ReviewStore(pr: ref)
        defer { try? FileManager.default.removeItem(at: store.url) }
        var s = ReviewState(pr: ref)
        s.viewed["a.swift"] = ViewedEntry(versionKey: "k", headSha: "h", date: Date())
        s.comments = [DraftComment(path: "a", line: 1, side: .right, body: "x", headSha: "h", lineText: ""),
                      DraftComment(path: "a", line: 2, side: .right, body: "y", headSha: "h", lineText: "", status: .posted)]
        s.snapshots = [Snapshot(headSha: "old", date: Date()), Snapshot(headSha: "h", date: Date())]
        store.save(s, immediately: true)
        XCTAssertEqual(LocalProgress(file: store.url), LocalProgress(viewed: 1, drafts: 1, head: "h"))
        XCTAssertEqual(LocalProgress(s), LocalProgress(file: store.url))
        XCTAssertNil(LocalProgress(file: store.url.appendingPathExtension("missing")))
    }

    func testSearchingAThousandPullsIsFast() async {
        let body = String(repeating: "Popis změny v obrazovce přihlášení a v platbách. ", count: 60)
        let hub = FakeGitHub(["o/a": (1...1000).map { .init(number: $0, labels: ["l\($0 % 9)"], title: "PR \($0)", body: body) }])
        let l = list(hub)
        await l.load()
        XCTAssertEqual(l.pulls.count, 1000)
        l.filter.text = "platbach nenalezeno"
        let start = Date()
        for _ in 0..<5 { _ = l.listed }
        XCTAssertLessThan(Date().timeIntervalSince(start) / 5, 0.1)
        print("SEARCH_MS", Date().timeIntervalSince(start) / 5 * 1000)
    }
}
