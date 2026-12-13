import XCTest
@testable import CodeReview

@MainActor
final class FileTriageTests: XCTestCase {
    private func file(_ path: String, _ changes: [String], status: FileStatus = .modified, blob: String = "b1") -> FileDiff {
        let lines = changes.map { c -> DiffLine in
            let kind: LineKind = c.hasPrefix("+") ? .addition : c.hasPrefix("-") ? .deletion : .context
            return DiffLine(kind: kind, oldNumber: 1, newNumber: 1, text: String(c.dropFirst()))
        }
        let hunks = lines.isEmpty ? [] : [Hunk(header: "@@", oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, lines: lines)]
        return FileDiff(oldPath: path, newPath: path, status: status, oldBlob: "a", newBlob: blob, isBinary: false, similarity: nil,
                        hunks: hunks, additions: lines.filter { $0.kind == .addition }.count,
                        deletions: lines.filter { $0.kind == .deletion }.count)
    }

    func testChangeKinds() {
        XCTAssertEqual(file("A.swift", ["-import A", "+@testable import B", "+public import struct Foo.Bar", "+"]).changeKind(), .imports)
        XCTAssertEqual(file("A.swift", ["+import A", "+let x = 1"]).changeKind(), .code)
        XCTAssertEqual(file("A.swift", ["+import A; run()"]).changeKind(), .code)
        XCTAssertEqual(file("A.swift", ["-  a(b,c)", "+a(b,", "+    c)"]).changeKind(), .whitespace)
        XCTAssertEqual(file("A.swift", ["-a", "+  a", " ctx", "-", " ctx", "+  b", "-b"]).changeKind(), .whitespace)
        XCTAssertEqual(file("A.swift", ["+setUp()", " ctx", "-setUp()"]).changeKind(), .code)  // moved statement
        XCTAssertEqual(file("A.swift", ["-// old", "+/// new"]).changeKind(), .comments)
        XCTAssertEqual(file("A.swift", ["-// call()", "+call()"]).changeKind(), .code)      // uncommented code is a change
        XCTAssertEqual(file("a.yml", ["-// x", "+// y"]).changeKind(), .code)                 // not a comment there
        XCTAssertEqual(file("A.swift", ["-let a = true", "+let a = false"]).changeKind(), .code)
        XCTAssertEqual(file("A.swift", [], status: .renamed).changeKind(), .renamed)
        XCTAssertEqual(file("A.swift", []).changeKind(), .empty)
        XCTAssertEqual(file("A.swift", []).changeKind(ignoringWhitespace: true), .whitespace)
        // whole new / deleted files are never trivial by the look of their lines
        XCTAssertEqual(file("A.swift", ["+import A"], status: .added).changeKind(), .code)
        XCTAssertEqual(file("A.swift", ["-// x"], status: .deleted).changeKind(), .code)
    }

    func testIdsAreStableAndUnique() {
        let paths = (0..<6000).map { "Modules/Feature\($0 % 70)/Sources/View\($0).swift" }
        let ids = FileTriage.ids(for: paths)
        XCTAssertEqual(Set(ids.values).count, paths.count)
        XCTAssertEqual(FileTriage.ids(for: ["x.swift", paths[42]])[paths[42]], ids[paths[42]])
    }

    func testExtractsTheBlock() {
        let r = FileTriage.extract(from: "Našel jsem (viz files.tsv):\n\n```files\n[{\"title\": \"T\", \"files\": [\"kind:imports\"]}]\n```\nHotovo.")
        XCTAssertEqual(r.groups, [.init(title: "T", files: ["kind:imports"])])
        XCTAssertEqual(r.clean, "Našel jsem (viz files.tsv):\n\n\nHotovo.")
        XCTAssertNil(FileTriage.extract(from: "nic ```findings\n[]\n```").groups)
        // cut-off answer
        let cut = FileTriage.extract(from: "Text\n```files\n[{\"title\": \"T\", \"files\": [\"f1")
        XCTAssertTrue(cut.broken); XCTAssertNil(cut.groups); XCTAssertEqual(cut.clean, "Text")
    }

    func testResolvesIdsKindsAndExclusions() {
        let files: [(path: String, version: String, kind: ChangeKind)] =
            [("a", "1", .imports), ("b", "2", .imports), ("c", "3", .code), ("d", "4", .code)]
        let ids = FileTriage.ids(for: files.map(\.path))
        let (groups, unknown) = FileTriage.resolve([
            .init(title: "Importy", files: ["kind:imports", "!\(ids["b"]!)"]),
            .init(title: "", files: [ids["c"]!, "a", "nonsense", "kind:code"]),   // "a" is taken, kind:code not allowed
            .init(title: "Prázdná", files: ["kind:renamed"]),
        ], files: files)
        XCTAssertEqual(groups.map(\.title), ["Importy", "Soubory"])
        XCTAssertEqual(groups.map(\.files), [[.init(path: "a", version: "1")], [.init(path: "c", version: "3")]])
        XCTAssertEqual(unknown, 2)
    }

    func testSuspiciousFilesAreNotPreselected() {
        let small = file("small.swift", ["-a", "+b"])
        let big = file("big.swift", (0..<60).map { "+line \($0)" })
        let pushed = file("pushed.swift", ["-a", "+b"], blob: "b2")
        let all = Dictionary(uniqueKeysWithValues: [small, big, pushed].map { ($0.path, $0) })
        let group = TriageGroup(title: "G", reason: "", files: ["small.swift", "gone.swift", "big.swift", "pushed.swift"].map {
            TriageFile(path: $0, version: "b1")
        })
        let m = FileTriageModel(groups: [group]) { ref in
            all[ref.path].map { TriageItem(file: $0, kind: $0.changeKind(), version: ref.version) }
        }
        XCTAssertEqual(m.groups[0].items.map(\.path), ["big.swift", "pushed.swift", "small.swift"])
        XCTAssertEqual(m.groups[0].items.map(\.warning), [.large(60), .changedSince, nil])
        XCTAssertEqual(m.selected, ["small.swift"])
    }

    func testMarkingIsUndoable() {
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "triage", number: 1))
        defer { try? FileManager.default.removeItem(at: ReviewStore(pr: s.pr).url) }
        s.fullFiles = [file("a.swift", ["+b"]), file("b.swift", ["+b"])]
        s.files = s.fullFiles
        s.setViewed(["a.swift"], true)
        let m = FileTriageModel(groups: [TriageGroup(title: "G", reason: "", files: s.fullFiles.map { .init(path: $0.path, version: $0.versionKey) })]) {
            s.fullFile(for: $0.path).map { TriageItem(file: $0, kind: .code, version: $0.versionKey) }
        }
        XCTAssertEqual(s.triagePending(m), ["b.swift"])      // already viewed files are left alone
        s.setViewedUndoable(s.triagePending(m), true)
        XCTAssertEqual(s.viewedCount, 2)
        s.undoBulk()
        XCTAssertEqual(s.viewedCount, 1)
        s.persist(immediately: true)
    }

    func testFindingsCanBeMarkedAsFiles() {
        func f(_ path: String, _ line: Int, _ category: String) -> Finding {
            Finding(path: path, line: line, endLine: nil, side: .right, reason: "", suggestedComment: nil, category: category, groupComment: "proč")
        }
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "triage", number: 2))
        s.fullFiles = [file("a.swift", ["+b"]), file("b.swift", ["+b"])]
        var msg = AIMessage(role: .assistant, text: "", findings: [f("a.swift", 1, "Přesun"), f("a.swift", 9, "Jiné"), f("b.swift", 2, "Jiné"), f("gone.swift", 1, "Jiné")])
        s.openFileTriage(msg)
        XCTAssertEqual(s.fileTriage?.groups.map(\.title), ["Přesun", "Jiné"])
        XCTAssertEqual(s.fileTriage?.groups.map { $0.items.map(\.path) }, [["a.swift"], ["b.swift"]])   // each file once
        XCTAssertEqual(s.fileTriage?.groups[0].reason, "proč")
        XCTAssertEqual(s.fileTriage?.selected, ["a.swift", "b.swift"])
        // commits newer than the answer: nothing is preselected
        msg.id = UUID(); msg.date = Date(timeIntervalSinceNow: -60)
        s.state.snapshots = [Snapshot(headSha: "x", date: Date())]
        s.openFileTriage(msg)
        XCTAssertEqual(s.fileTriage?.selected, [])
    }

    func testOldConversationsGetNewInstructions() {
        func q(_ resuming: Bool, _ instructions: String?, _ known: String?) -> String {
            ClaudeAgent.question("Otázka", resuming: resuming, knownInstructions: instructions, knownHead: known, head: "new")
        }
        let current = ClaudeAgent.instructionsVersion
        XCTAssertEqual(q(false, nil, nil), "Otázka")                       // new conversation: --append-system-prompt does it
        XCTAssertEqual(q(true, current, "new"), "Otázka")
        let old = q(true, nil, nil)                                        // started by an older version of the app
        XCTAssertTrue(old.contains("```files")); XCTAssertTrue(old.hasSuffix("Otázka")); XCTAssertFalse(old.contains("new commits"))
        let pushed = q(true, current, "old")
        XCTAssertTrue(pushed.contains("new commits")); XCTAssertFalse(pushed.contains("```files"))
    }

    func testOldMessagesStillDecode() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","role":"assistant","text":"x","date":0}"#
        XCTAssertNil(try JSONDecoder().decode(AIMessage.self, from: Data(json.utf8)).fileGroups)
    }
}
