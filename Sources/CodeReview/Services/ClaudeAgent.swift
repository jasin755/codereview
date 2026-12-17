import Foundation

/// Events shared by the CLI agents (Claude Code, GitHub Copilot).
enum AgentEvent {
    case sessionStarted(String)
    case text(String)
    case toolUse(String)
    /// Cumulative usage of the session so far (Copilot), in `unit` ("AIC" or "premium req.").
    case usage(total: Double, unit: String)
    /// `cost` in USD.
    case done(result: String, sessionId: String?, cost: Double?)
    case failed(String)
}

/// Runs the Claude Code CLI headless (`claude -p … --output-format stream-json`) with the OAuth token
/// from `claude setup-token`. Context is kept across questions with `--resume <session-id>`.
final class ClaudeAgent {
    typealias Event = AgentEvent

    static var defaultsModelKey = "claudeModel"
    static var defaultsPathKey = "claudePath"

    private var process: Process?

    static func claudePath() -> String? {
        if let p = UserDefaults.standard.string(forKey: defaultsPathKey), !p.isEmpty,
           FileManager.default.isExecutableFile(atPath: p) { return p }
        return Shell.which("claude")
    }

    static let systemPrompt = """
    You are a senior code reviewer embedded in a macOS code-review app. The user is reviewing a very large GitHub pull request.
    The current working directory is a checkout of the PR head. The directory given via --add-dir contains:
      - files.tsv  : every file changed by the PR (id, status, additions, deletions, kind, path, old_path)
      - pr.diff    : the complete unified diff of the PR (merge-base → head)
      - context.md : PR title/description and the merge-base / head SHAs
    Use `git diff <merge-base> HEAD -- <path>` to see the change of a single file. Restrict your search to files changed by the PR
    unless the user asks otherwise. Answer concisely, in the language the user writes in.
    The chat renders only inline Markdown (bold, italics, `code`, links): use short paragraphs and lines starting with “- ”, no
    tables and no headings.

    The app understands two kinds of results. Decide by what the user wants to do with them, not by the format of your earlier
    answers: `findings` are lines to write review comments on, `files` are whole files to go through or mark as viewed.

    Whenever the user asks you to find places/occurrences/similar problems (or whenever your answer points at concrete lines),
    end your answer with a fenced code block whose info string is `findings`, containing a JSON array of groups:
    ```findings
    [{"category": "Force unwrap", "comment": "review comment posted on every finding of this group",
      "findings": [{"path": "Modules/X/Y.swift", "line": 42, "endLine": 44, "side": "RIGHT", "reason": "why this place is suspicious"}]}]
    ```
    Group the findings by kind of problem: places that deserve the same review comment go into one group, different problems
    into different groups (a group may hold a single finding). The app shows the groups to the user, who posts each group's
    `comment` verbatim on all of its findings – so write it to make sense at every place of the group, without naming a
    specific file or line. `category` is a short label (2–4 words). Write `category`, `comment` and `reason` in the user's
    language. Findings are always grouped like this, even if earlier findings in this conversation were not.
    `line`/`endLine` are 1-based line numbers in the PR head version of the file (side RIGHT). Use side LEFT only for code that
    was deleted by the PR (then the numbers refer to the merge-base version). Include every occurrence you found.

    \(FileTriage.promptFormat)

    \(AIReference.promptFormat)
    Never edit files.
    """

    static let instructionsVersion = FileTriage.stableHash(systemPrompt)

    /// The question as it is sent. Claude Code records the system prompt on a conversation's first request and keeps sending
    /// that copy after `--resume`, whatever a later launch passes; so a conversation started by an older version of the app has
    /// to get changed instructions as part of a question.
    static func question(_ text: String, resuming: Bool, knownInstructions: String?, knownHead: String?, head: String,
                         downloaded: [String] = []) -> String {
        var notes: [String] = []
        if resuming, knownInstructions != instructionsVersion {
            notes.append("""
            (The app was updated. These instructions replace the ones from the start of this conversation; files.tsv has new \
            columns, read it again.)
            \(systemPrompt)
            (End of the updated instructions. The user's question follows.)
            """)
        }
        if resuming, let knownHead, knownHead != head {
            notes.append("""
            (The PR got new commits since your last answer: the head is now \(head). files.tsv, pr.diff and the checkout were \
            updated – read them again instead of relying on what you read before.)
            """)
        }
        if !downloaded.isEmpty {
            notes.append("(The app downloaded what the question refers to:\n" + downloaded.map { "- \($0)" }.joined(separator: "\n") + ")")
        }
        return (notes + [text]).joined(separator: "\n\n")
    }

    func run(prompt: String, cwd: URL, contextDir: URL, sessionId: String?, token: String,
             onEvent: @escaping (Event) -> Void) {
        guard let claude = Self.claudePath() else {
            onEvent(.failed("Claude CLI nebylo nalezeno. Nainstaluj Claude Code nebo nastav cestu v Nastavení."))
            return
        }
        var args = ["-p", prompt, "--output-format", "stream-json", "--verbose",
                    "--append-system-prompt", Self.systemPrompt,
                    "--add-dir", contextDir.path,
                    "--allowedTools", "Read", "Grep", "Glob", "LS",
                    "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)", "Bash(git grep:*)", "Bash(wc:*)",
                    "--disallowedTools", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch",
                    "--strict-mcp-config"]
        if let model = UserDefaults.standard.string(forKey: Self.defaultsModelKey), !model.isEmpty {
            args += ["--model", model]
        } else {
            args += ["--model", "claude-opus-5-5"]
        }
        if let sessionId { args += ["--resume", sessionId] }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = args
        p.currentDirectoryURL = cwd
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Shell.extendedPath
        env["CLAUDE_CODE_OAUTH_TOKEN"] = token
        env.removeValue(forKey: "ANTHROPIC_API_KEY")
        env.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        process = p

        var errText = Data()
        var gotResult = false
        let done = DispatchGroup()
        done.enter(); done.enter()
        p.terminationHandler = { _ in done.leave() }
        DispatchQueue.global().async {
            errText = err.fileHandleForReading.readDataToEndOfFile()
            done.leave()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let h = out.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let ev = Self.parse(Data(line)) {
                        if case .done = ev { gotResult = true }
                        DispatchQueue.main.async { onEvent(ev) }
                    }
                }
            }
            done.wait()
            if !gotResult {
                let msg = String(decoding: errText, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    onEvent(.failed(msg.isEmpty ? "Claude skončil s kódem \(p.terminationStatus)" : msg))
                }
            }
        }
        do { try p.run() } catch { onEvent(.failed(error.localizedDescription)) }
    }

    func cancel() { process?.terminate() }

    private static func parse(_ line: Data) -> Event? {
        guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = j["type"] as? String else { return nil }
        switch type {
        case "system":
            if (j["subtype"] as? String) == "init", let sid = j["session_id"] as? String { return .sessionStarted(sid) }
        case "assistant":
            guard let msg = j["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return nil }
            var texts: [String] = []
            var tools: [String] = []
            for block in content {
                switch block["type"] as? String {
                case "text": if let t = block["text"] as? String { texts.append(t) }
                case "tool_use":
                    let name = block["name"] as? String ?? "tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    let detail = (input["pattern"] ?? input["command"] ?? input["file_path"] ?? input["path"]).map { "\($0)" } ?? ""
                    tools.append("\(name) \(detail)".trimmingCharacters(in: .whitespaces))
                default: break
                }
            }
            if !tools.isEmpty { return .toolUse(tools.joined(separator: "\n")) }
            if !texts.isEmpty { return .text(texts.joined(separator: "\n")) }
        case "result":
            let isError = (j["is_error"] as? Bool) ?? false
            let result = j["result"] as? String ?? ""
            if isError { return .failed(result.isEmpty ? "Chyba: \(j["subtype"] ?? "")" : result) }
            return .done(result: result, sessionId: j["session_id"] as? String,
                         cost: j["total_cost_usd"] as? Double)
        default: break
        }
        return nil
    }

    /// One group proposed by `groupFindings`: `indices` point into the findings that were sent.
    struct Grouping: Equatable {
        var category: String
        var comment: String
        var indices: [Int]
    }

    /// Asks Claude (one turn, no tools) to sort findings into groups by kind of problem, with a shared comment per group.
    /// `context` is the answer the findings came from.
    static func groupFindings(_ findings: [Finding], context: String, provider: AIProvider = .claude,
                              token: String?) async throws -> [Grouping] {
        let items: [[String: Any]] = findings.enumerated().map { i, f in
            ["i": i, "path": f.path, "reason": f.reason, "suggestedComment": f.suggestedComment ?? ""]
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: items, options: [.sortedKeys]), as: UTF8.self)
        let prompt = """
        You are sorting code-review findings into groups so that a reviewer can post one shared comment per group.
        Group the findings below by kind of problem: findings that deserve the same review comment belong together, different
        problems go into different groups (a group may hold a single finding).
        Reply with ONLY a JSON array, no prose:
        [{"category": "short label, 2–4 words", "comment": "review comment that fits every finding of the group", "findings": [0, 3]}]
        `findings` lists the `i` values; every finding must appear in exactly one group. Write `category` and `comment` in the
        language of the findings. The comment is posted verbatim on every place of the group, so it must not name a specific
        file or line.

        Findings:
        \(json)

        The reviewer's summary these findings come from (context only):
        \(context.prefix(8000))
        """
        let result: String
        switch provider {
        case .claude:
            result = try await askClaude(prompt, token: token ?? "")
        case .copilot:
            result = try await CopilotAgent.ask(prompt, token: token)
        }
        guard let groups = parseGrouping(result, count: findings.count) else {
            throw GitHubError(status: 0, message: "\(provider.title) nevrátil skupiny ve správném formátu.")
        }
        return groups
    }

    /// One Claude turn without tools; returns the answer.
    private static func askClaude(_ prompt: String, token: String) async throws -> String {
        guard let claude = claudePath() else { throw GitHubError(status: 0, message: "Claude CLI nebylo nalezeno.") }
        let r = try await Shell.run(claude, ["-p", prompt, "--output-format", "json", "--max-turns", "1",
                                             "--model", "claude-sonnet-5-5", "--strict-mcp-config",
                                             "--disallowedTools", "Bash", "Read", "Grep", "Glob", "LS", "Edit", "Write",
                                             "NotebookEdit", "WebFetch", "WebSearch", "Task"],
                                    env: ["CLAUDE_CODE_OAUTH_TOKEN": token],
                                    removeEnv: ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"], stdin: Data(), check: false)
        let obj = try? JSONSerialization.jsonObject(with: r.stdout) as? [String: Any]
        let result = obj?["result"] as? String ?? ""
        if r.status != 0 || (obj?["is_error"] as? Bool) == true {
            throw GitHubError(status: 0, message: result.isEmpty ? (r.stderr.isEmpty ? "Claude skončil s kódem \(r.status)" : r.stderr) : result)
        }
        return result
    }

    /// Parses the grouping reply, tolerating surrounding prose or a code fence. Unknown and repeated indices are dropped;
    /// findings Claude left out form a trailing group without a category.
    static func parseGrouping(_ text: String, count: Int) -> [Grouping]? {
        struct Raw: Decodable { var category: String?; var comment: String?; var findings: [Int] }
        guard let a = text.firstIndex(of: "["), let b = text.lastIndex(of: "]"), a < b,
              let raw = try? JSONDecoder().decode([Raw].self, from: Data(text[a...b].utf8)) else { return nil }
        var seen = Set<Int>()
        var out: [Grouping] = []
        for g in raw {
            let idx = g.findings.filter { (0..<count).contains($0) && seen.insert($0).inserted }
            if !idx.isEmpty { out.append(Grouping(category: g.category ?? "", comment: g.comment ?? "", indices: idx)) }
        }
        guard !out.isEmpty else { return nil }
        let rest = (0..<count).filter { !seen.contains($0) }
        if !rest.isEmpty { out.append(Grouping(category: "", comment: "", indices: rest)) }
        return out
    }

    /// One element of the ```findings array: a group (`{"category", "comment", "findings": […]}`) or, in older answers,
    /// a single finding.
    private struct FindingsEntry: Decodable {
        var findings: [Finding]
        enum Keys: String, CodingKey { case category, comment, findings }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            guard c.contains(.findings) else { findings = [try Finding(from: decoder)]; return }
            let category = try? c.decode(String.self, forKey: .category)
            let comment = try? c.decode(String.self, forKey: .comment)
            findings = try c.decode([Finding].self, forKey: .findings).map { f in
                var f = f
                if (f.category ?? "").isEmpty { f.category = category }
                if (f.groupComment ?? "").isEmpty { f.groupComment = comment }
                return f
            }
        }
    }

    /// Extracts the ```findings JSON block from an answer.
    static func extractFindings(from text: String) -> (clean: String, findings: [Finding]) {
        guard let start = text.range(of: "```findings") else { return (text, []) }
        let after = text[start.upperBound...]
        guard let end = after.range(of: "```") else { return (text, []) }
        let json = after[..<end.lowerBound]
        let findings = ((try? JSONDecoder().decode([FindingsEntry].self, from: Data(json.utf8))) ?? []).flatMap(\.findings)
        var clean = text
        clean.removeSubrange(start.lowerBound..<end.upperBound)
        return (clean.trimmingCharacters(in: .whitespacesAndNewlines), findings)
    }
}
