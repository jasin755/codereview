import XCTest
@testable import CodeReview

/// Hits GitHub (public repo, no token). Run with: TEST_RUNNER_CR_INTEGRATION=1 xcodebuild -project CodeReview.xcodeproj -scheme CodeReview test -only-testing:CodeReviewTests/IntegrationTests
@MainActor
final class IntegrationTests: XCTestCase {
    func testLoadPublicPR() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CR_INTEGRATION"] == "1")
        UserDefaults.standard.set(true, forKey: "CR_NO_KEYCHAIN")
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
}
