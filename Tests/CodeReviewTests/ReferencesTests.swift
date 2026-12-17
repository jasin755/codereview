import XCTest
@testable import CodeReview

final class ReferencesTests: XCTestCase {
    private let current = PRRef(owner: "Acme", repo: "ios", number: 20)

    private func pull(_ n: Int, _ owner: String = "Acme", _ repo: String = "ios") -> AIReference {
        .pull(PRRef(owner: owner, repo: repo, number: n))
    }

    func testFindsLinkedPullRequestsAndRepositories() {
        func find(_ s: String) -> [AIReference] { AIReference.find(in: s, current: current) }
        XCTAssertEqual(find("Tento PR řeší připomínky z https://github.com/acme/IOS/pull/10 zkontroluj co se opravilo."), [pull(10)],
                       "the current repository keeps its spelling")
        XCTAssertEqual(find("viz https://github.com/acme/ios/pull/10/files#r123, a (other/lib#7)."), [pull(10), pull(7, "other", "lib")])
        XCTAssertEqual(find("porovnej s PR #10 a pull request č. 11, PR #10"), [pull(10), pull(11)])
        XCTAssertEqual(find("srovnej to s https://github.com/other/lib."), [.repository(owner: "other", repo: "lib", version: nil)])
        XCTAssertEqual(find("https://github.com/other/lib/tree/release/2.0"), [.repository(owner: "other", repo: "lib", version: "release/2.0")])
        // the PR under review, other pages of GitHub and plain numbers
        XCTAssertEqual(find("https://github.com/Acme/ios/pull/20 PR #20"), [])
        XCTAssertEqual(find("https://github.com/Acme/ios/issues/5 https://github.com/Acme/ios/blob/main/A.swift https://github.com/orgs/acme"), [])
        XCTAssertEqual(find("v PR 300 souborů, barva #333333, nález #3, cesta a/b"), [])
    }

    func testParsesRequestedItems() {
        func parse(_ s: String) -> AIReference? { AIReference.parse(s, current: current) }
        XCTAssertEqual(parse("acme/ios#10"), pull(10))
        XCTAssertEqual(parse("#10"), pull(10))
        XCTAssertEqual(parse("PR #10"), pull(10))
        XCTAssertEqual(parse("android#10"), pull(10, "Acme", "android"))
        XCTAssertEqual(parse("https://github.com/other/lib/pull/3"), pull(3, "other", "lib"))
        XCTAssertEqual(parse("https://github.com/other/lib.git"), .repository(owner: "other", repo: "lib", version: nil))
        XCTAssertEqual(parse("other/lib@feature/x"), .repository(owner: "other", repo: "lib", version: "feature/x"))
        // names that would leave the directory or pass for an option
        for bad in ["../..", "..#4", "../x#4", "-o/lib", "other/-x", "other/lib@--upload-pack=x", "other/lib@a..b", "other/lib@a:b", "ahoj", "https://example.com/a/b"] {
            XCTAssertNil(parse(bad), bad)
        }
        XCTAssertEqual(AIReference.repository(owner: "o", repo: "r", version: "feature/x").directory, "o_r@feature-x")
    }

    func testFetchBlock() throws {
        let answer = "Potřebuju druhý PR.\n```fetch\n[\"#10\", \"other/lib\", \"#10\", \"???\"]\n```\n"
        let wanted = try XCTUnwrap(AIReference.requested(in: answer, current: current))
        XCTAssertEqual(wanted.references, [pull(10), .repository(owner: "other", repo: "lib", version: nil)])
        XCTAssertEqual(wanted.unknown, ["???"])
        XCTAssertEqual(AIReference.strip(answer), "Potřebuju druhý PR.")
        XCTAssertEqual(AIReference.requested(in: "```fetch\nacme/ios#10\n```", current: current)?.references, [pull(10)], "plain lines")
        XCTAssertNil(AIReference.requested(in: "```swift\nfetch()\n```", current: current))
    }

    func testCommentsAsFiles() {
        func comment(_ id: Int, _ path: String, line: Int?, original: Int? = nil, reply: Int? = nil, _ body: String) -> GHReviewComment {
            GHReviewComment(id: id, body: body, path: path, line: line, original_line: original, side: "RIGHT", in_reply_to_id: reply,
                            user: GHUser(login: "me"), html_url: "https://x/\(id)", diff_hunk: "@@ -1 +1 @@\n+let a = b!")
        }
        let threads = ReferenceLoader.threads([
            comment(1, "B.swift", line: nil, original: 9, "Force\tunwrap\n## nadpis"),
            comment(2, "A.swift", line: 12, "druhý"), comment(3, "A.swift", line: 3, "první"),
            comment(4, "B.swift", line: 9, reply: 1, "hotovo"), comment(5, "C.swift", line: nil, reply: 99, "osiřelá odpověď"),
        ])
        XCTAssertEqual(threads.map(\.id), [3, 2, 1, 5])
        XCTAssertEqual(threads[2].replies.map(\.id), [4])

        let rows = ReferenceLoader.index(threads, resolved: [1], files: ["A.swift": "M"]).split(separator: "\n").map { $0.components(separatedBy: "\t") }
        XCTAssertEqual(rows.count, 5)
        XCTAssertTrue(rows.allSatisfy { $0.count == 8 }, "tabs and newlines of a comment must not break the table")
        XCTAssertEqual(rows[1], ["1", "A.swift", "3", "me", "0", "no", "M", "první"])
        XCTAssertEqual(rows[3], ["3", "B.swift", "9", "me", "1", "yes", "-", "Force unwrap ## nadpis"])
        XCTAssertEqual(rows[4][2], "file")
        XCTAssertTrue(ReferenceLoader.index(threads, resolved: nil, files: [:]).contains("\t?\t"), "unknown is not the same as unresolved")

        let text = ReferenceLoader.fullText(threads, resolved: [1], files: ["A.swift": "M"])
        XCTAssertEqual(text.components(separatedBy: "\n").filter { $0.hasPrefix("## ") }.count, 4, "a heading in a comment is quoted")
        XCTAssertTrue(text.contains("## 3. B.swift:9\nhttps://x/1"))
        XCTAssertTrue(text.contains("outdated"))
        XCTAssertTrue(text.contains("> hotovo"))
    }

    func testConversation() {
        let text = ReferenceLoader.conversation(
            [GHReview(id: 1, state: "COMMENTED", body: "", user: nil), GHReview(id: 2, state: "CHANGES_REQUESTED", body: "", user: GHUser(login: "me"), submitted_at: "2026-12-02T10:00:00Z")],
            [GHIssueComment(id: 3, body: "Report", user: GHUser(login: "you"), created_at: "2026-12-01T10:00:00Z")])
        XCTAssertEqual(text.components(separatedBy: "\n").filter { $0.hasPrefix("## ") },
                       ["## Comment by @you · 2026-12-01", "## Review by @me · CHANGES_REQUESTED · 2026-12-02"])
    }

    func testQuestionSaysWhatWasDownloaded() {
        func question(resuming: Bool, _ downloaded: [String]) -> String {
            ClaudeAgent.question("Otázka", resuming: resuming, knownInstructions: ClaudeAgent.instructionsVersion, knownHead: "h", head: "h", downloaded: downloaded)
        }
        XCTAssertEqual(question(resuming: false, []), "Otázka")
        for resuming in [true, false] {
            let q = question(resuming: resuming, ["Acme/ios#10 is in references/x/"])
            XCTAssertTrue(q.contains("- Acme/ios#10 is in references/x/"))
            XCTAssertTrue(q.hasSuffix("\n\nOtázka"))
        }
    }
}
