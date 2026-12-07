import Foundation

/// Runs the Claude Code CLI headless (`claude -p … --output-format stream-json`) with the OAuth token
/// from `claude setup-token`. Context is kept across questions with `--resume <session-id>`.
final class ClaudeAgent {
    enum Event {
        case sessionStarted(String)
        case text(String)
        case toolUse(String)
        case done(result: String, sessionId: String?, costUSD: Double?)
        case failed(String)
    }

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
      - files.tsv  : every file changed by the PR (status, additions, deletions, path)
      - pr.diff    : the complete unified diff of the PR (merge-base → head)
      - context.md : PR title/description and the merge-base / head SHAs
    Use `git diff <merge-base> HEAD -- <path>` to see the change of a single file. Restrict your search to files changed by the PR
    unless the user asks otherwise. Answer concisely, in the language the user writes in.

    Whenever the user asks you to find places/occurrences/similar problems (or whenever your answer points at concrete lines),
    end your answer with a fenced code block whose info string is `findings`, containing a JSON array:
    ```findings
    [{"path": "Modules/X/Y.swift", "line": 42, "endLine": 44, "side": "RIGHT", "reason": "why it is suspicious", "suggestedComment": "optional review comment"}]
    ```
    `line`/`endLine` are 1-based line numbers in the PR head version of the file (side RIGHT). Use side LEFT only for code that
    was deleted by the PR (then the numbers refer to the merge-base version). Include every occurrence you found – the app shows
    them to the user for bulk commenting. Never edit files.
    """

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
            return .done(result: result, sessionId: j["session_id"] as? String, costUSD: j["total_cost_usd"] as? Double)
        default: break
        }
        return nil
    }

    /// Extracts the ```findings JSON block from an answer.
    static func extractFindings(from text: String) -> (clean: String, findings: [Finding]) {
        guard let start = text.range(of: "```findings") else { return (text, []) }
        let after = text[start.upperBound...]
        guard let end = after.range(of: "```") else { return (text, []) }
        let json = after[..<end.lowerBound]
        let findings = (try? JSONDecoder().decode([Finding].self, from: Data(json.utf8))) ?? []
        var clean = text
        clean.removeSubrange(start.lowerBound..<end.upperBound)
        return (clean.trimmingCharacters(in: .whitespacesAndNewlines), findings)
    }
}
