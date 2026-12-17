import XCTest
@testable import CodeReview

/// Hits GitHub (public repo, no token). Run with: TEST_RUNNER_CR_INTEGRATION=1 xcodebuild -project CodeReview.xcodeproj -scheme CodeReview test -only-testing:CodeReviewTests/IntegrationTests
@MainActor
final class IntegrationTests: XCTestCase {
    func testLoadPublicPR() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CR_INTEGRATION"] == "1")
        let ref = PRRef(owner: "pointfreeco", repo: "swift-composable-architecture", number: 2593)
        // clean persisted state of this PR
        try? FileManager.default.removeItem(at: ReviewStore(pr: ref).url)
        let s = ReviewSession(pr: ref)
        let t0 = Date()
        await s.load()
        XCTAssertNil(s.errorMessage, s.errorMessage ?? "")
        print("load took \(Date().timeIntervalSince(t0))s, files=\(s.fullFiles.count), rows=\(s.rows.count)")
        XCTAssertEqual(s.fullFiles.count, 357)
        XCTAssertGreaterThan(s.rows.count, 10000)
        XCTAssertEqual(s.rows.filter { $0.kind == .fileHeader }.count, 357)

        // viewed + collapse
        let first = s.files[s.visible[0]]
        let before = s.rows.count
        s.setViewed([first.path], true)
        XCTAssertEqual(s.viewState(first), .viewed)
        XCTAssertLessThan(s.rows.count, before)

        // since-viewed mode: the viewed file is unchanged → hidden
        s.compareMode = .sinceViewed
        try await s.applyCompareMode()
        XCTAssertEqual(s.files.count, 356)

        // fake an older viewed version → interdiff shows up
        if let f = s.fullFiles.first(where: { $0.status == .modified && $0.oldBlob != nil }) {
            s.state.viewed[f.path] = ViewedEntry(versionKey: "old", oldBlob: nil, newBlob: f.oldBlob, headSha: "x", date: Date())
            try await s.applyCompareMode()
            let d = s.files.first { $0.path == f.path }
            XCTAssertNotNil(d)
            XCTAssertEqual(d?.additions, f.additions)
        }

        // split view rows
        s.compareMode = .fullPR
        try await s.applyCompareMode()
        s.splitView = true
        XCTAssertTrue(s.rows.contains { $0.kind == .split })
        s.splitView = false

        // comments anchor into rows
        if let f = s.fullFiles.first(where: { !$0.hunks.isEmpty && $0.status == .modified }),
           let add = f.hunks[0].lines.first(where: { $0.kind == .addition }) {
            s.userExpanded.insert(f.path)
            s.applyBulkComment([Finding(path: f.path, line: Int(add.newNumber), endLine: nil, side: .right, reason: "", suggestedComment: nil)], body: "test")
            XCTAssertTrue(s.rows.contains { $0.kind == .draftComment })
            XCTAssertTrue(s.isInPRDiff(path: f.path, side: .right, line: Int(add.newNumber)))
        }
        // symbol index over the PR head checkout
        let t1 = Date()
        await s.buildSymbolIndex()
        let idx = try XCTUnwrap(s.symbolIndex, s.indexStatus)
        print("index took \(Date().timeIntervalSince(t1))s, symbols=\(idx.count)")
        let store = idx.candidates(for: "Store", isMember: false, fromPath: nil)
        print("Store →", store.prefix(3).map { "\($0.kind) \($0.path):\($0.line)" })
        XCTAssertEqual(store.first?.kind, .class)
        XCTAssertTrue(store.first?.path.hasSuffix("Store.swift") ?? false)
        let send = idx.candidates(for: "send", isMember: true, fromPath: "Sources/ComposableArchitecture/Store.swift")
        print("send →", send.prefix(3).map { "\($0.qualifiedName) \($0.path):\($0.line)" })
        XCTAssertFalse(send.isEmpty)

        // persistence round-trip
        s.persist(immediately: true)
        let reloaded = ReviewStore(pr: ref).load(pr: ref)
        XCTAssertNotNil(reloaded.viewed[first.path])
        XCTAssertEqual(reloaded.comments.count, 1)
    }

    /// Another PR of the same repository, one from a different repository, a repository and something that does not exist.
    /// Set TEST_RUNNER_CR_REFERENCES_DIR to keep the files.
    func testDownloadReferences() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["CR_INTEGRATION"] == "1")
        let root = env["CR_REFERENCES_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { if env["CR_REFERENCES_DIR"] == nil { try? FileManager.default.removeItem(at: root) } }
        func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

        let current = PRRef(owner: "pointfreeco", repo: "swift-snapshot-testing", number: 867)
        let repo = GitRepo(pr: current, token: nil)
        let info = try await GitHubAPI(token: nil).pullRequest(current)
        let (head, _) = try await repo.fetchReference(baseSha: info.baseSha, baseBranch: info.baseRef) { _ in }
        let loader = ReferenceLoader(current: current, currentHead: head, currentFiles: [:], token: nil, root: root) { _ in }

        let same = await loader.load(.pull(PRRef(owner: "pointfreeco", repo: "swift-snapshot-testing", number: 628)))
        print(same.summary, "\n", same.note)
        XCTAssertFalse(same.failed)
        let dir = "pointfreeco_swift-snapshot-testing_628/"
        XCTAssertGreaterThan(try text(dir + "comments.tsv").split(separator: "\n").count, 1)
        XCTAssertGreaterThan(try text(dir + "files.tsv").split(separator: "\n").count, 1, "a merged PR must not have an empty diff")
        XCTAssertFalse(try text(dir + "commits.txt").isEmpty)
        XCTAssertTrue(try text(dir + "context.md").contains("state: merged"))

        let other = await loader.load(.pull(PRRef(owner: "pointfreeco", repo: "swift-case-paths", number: 264)))
        print(other.summary, "\n", other.note)
        XCTAssertFalse(other.failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pointfreeco_swift-case-paths_264/checkout/Package.swift").path))

        let whole = await loader.load(.repository(owner: "pointfreeco", repo: "swift-tagged", version: "0.10.0"))
        print(whole.summary, "\n", whole.note)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pointfreeco_swift-tagged@0.10.0/checkout/Package.swift").path))

        let missing = await loader.load(.pull(PRRef(owner: "pointfreeco", repo: "swift-tagged", number: 99999)))
        print(missing.summary)
        XCTAssertTrue(missing.failed)
    }

    /// The assistant asks for a PR, gets it and answers – with a stand-in for the Claude CLI.
    func testAssistantAsksForAnotherPullRequest() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CR_INTEGRATION"] == "1")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Keeps the arguments of every run; asks for a PR first and answers when the conversation is resumed.
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" >> "\(dir.path)/args"
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"s1"}'
        case "$2" in *SLOW*) exec sleep 30;; esac
        case "$*" in
          *--resume*) printf '%s\\n' '{"type":"result","result":"Hotovo.","session_id":"s1","total_cost_usd":0.25}';;
          *) printf '%s\\n' '{"type":"result","result":"```fetch\\n[\\"#628\\", \\"#867\\", \\"nic\\"]\\n```","session_id":"s1","total_cost_usd":0.5}';;
        esac
        """
        let cli = dir.appendingPathComponent("claude")
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        // Only for this process; the settings of the real app stay as they are.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(arguments.merging([ClaudeAgent.defaultsPathKey: cli.path]) { $1 }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }

        let ref = PRRef(owner: "pointfreeco", repo: "swift-snapshot-testing", number: 867)
        try? FileManager.default.removeItem(at: ReviewStore(pr: ref).url)
        let s = ReviewSession(pr: ref)
        await s.load()
        XCTAssertNil(s.errorMessage, s.errorMessage ?? "")
        func wait() async throws { for _ in 0..<600 where s.aiRunning { try await Task.sleep(for: .milliseconds(100)) } }

        s.startAI("Jsou opravené připomínky z toho staršího PR?", provider: .claude)
        try await wait()
        print(s.state.aiMessages.map { "\($0.role): \($0.text)" }.joined(separator: "\n"))
        guard s.state.aiMessages.map(\.role) == [.user, .info, .assistant] else { return XCTFail("unexpected messages") }
        XCTAssertTrue(s.state.aiMessages[1].text.hasPrefix("Staženo: pointfreeco/swift-snapshot-testing#628"))
        XCTAssertTrue(s.state.aiMessages[2].text.hasPrefix("Hotovo."))
        XCTAssertTrue(s.state.aiMessages[2].text.contains("0.75 USD"), "both runs are paid")
        var args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.contains("- pointfreeco/swift-snapshot-testing#628 is in references/"))
        XCTAssertTrue(args.contains("#867 is the PR under review"))
        XCTAssertTrue(args.contains("“nic” is not a pull request"))

        // a link is downloaded before the first question of a new conversation
        s.resetAI()
        try FileManager.default.removeItem(at: dir.appendingPathComponent("args"))
        s.startAI("Srovnej to s https://github.com/pointfreeco/swift-snapshot-testing/pull/628", provider: .claude)
        try await wait()
        args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("-p\n(The app downloaded what the question refers to:\n- pointfreeco/swift-snapshot-testing#628"))

        // stopping is final: nothing from the stopped run shows up later
        s.startAI("SLOW", provider: .claude)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(s.aiRunning)
        s.cancelAI()
        let count = s.state.aiMessages.count
        XCTAssertEqual(s.state.aiMessages.last?.text, "— Zastaveno —")
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(s.state.aiMessages.count, count)
        XCTAssertFalse(s.aiRunning)
    }
}
