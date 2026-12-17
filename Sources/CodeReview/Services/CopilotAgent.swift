import Foundation

/// Runs the GitHub Copilot CLI headless (`copilot -p … --output-format json`). Authentication is the CLI's own login
/// (`copilot login`) or an optional token (`COPILOT_GITHUB_TOKEN`). Context is kept across questions with `--session-id`.
final class CopilotAgent {
    static let defaultsModelKey = "copilotModel"
    static let defaultsPathKey = "copilotPath"
    static let defaultsProxyKey = "copilotProxy"
    static let defaultModel = "auto"

    /// Model ids offered in Settings; any other id the CLI accepts can be typed in.
    static let suggestedModels = ["auto",
                                  "claude-sonnet-5.5", "claude-opus-5.5", "claude-haiku-5.5", "claude-sonnet-5", "claude-fable-5",
                                  "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-sol", "gpt-6-luna",
                                  "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-luna", "gpt-5.3-codex",
                                  "gemini-4-neon", "gemini-4-hydrogen", "gemini-3.8-flash", "grok-4.7", "grok-4.6"]

    private var process: Process?

    static func copilotPath() -> String? {
        if let p = UserDefaults.standard.string(forKey: defaultsPathKey), !p.isEmpty,
           FileManager.default.isExecutableFile(atPath: p) { return p }
        return Shell.which("copilot")
    }

    /// Read-only access: git inspection commands only, no file writes, no network.
    private static let permissionArgs = [
        "--allow-tool=shell(git diff:*)", "--allow-tool=shell(git log:*)", "--allow-tool=shell(git show:*)",
        "--allow-tool=shell(git grep:*)", "--allow-tool=shell(wc:*)",
        "--deny-tool=write", "--deny-tool=url",
        "--no-ask-user", "--disable-builtin-mcps", "--stream", "off", "--output-format", "json",
    ]

    /// A GUI app doesn't inherit the proxy variables of the terminal, but the Copilot CLI (unlike URLSession)
    /// ignores the system proxy. An explicit value from Settings wins, otherwise the login shell's variables are used.
    private static let shellProxyEnv: [String: String] = {
        guard let shell = ProcessInfo.processInfo.environment["SHELL"] else { return [:] }
        let names = ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "NODE_EXTRA_CA_CERTS"]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-lic", names.map { "printf '\\n\($0)=%s' \"$\($0)\"" }.joined(separator: "; ")]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var env: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]), value = String(line[line.index(after: eq)...])
            if names.contains(key), !value.isEmpty { env[key] = value }
        }
        return env
    }()

    /// Variables the Copilot CLI needs on top of the app's own environment.
    static func extraEnvironment(token: String?) -> [String: String] {
        var env: [String: String] = [:]
        if let token, !token.isEmpty { env["COPILOT_GITHUB_TOKEN"] = token }
        let proxy = (UserDefaults.standard.string(forKey: defaultsProxyKey) ?? "").trimmingCharacters(in: .whitespaces)
        if !proxy.isEmpty {
            env["HTTPS_PROXY"] = proxy
            env["HTTP_PROXY"] = proxy
        } else {
            env.merge(shellProxyEnv) { $1 }
        }
        return env
    }

    private static func environment(token: String?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Shell.extendedPath
        env.merge(extraEnvironment(token: token)) { $1 }
        return env
    }

    /// A resumed session already holds the instructions, so only the output format is repeated.
    static func fullPrompt(_ prompt: String, resuming: Bool) -> String {
        let instructions = resuming
            ? """
              Reminder: end answers that point at concrete lines with the grouped ```findings JSON block, and never edit files.
              \(FileTriage.promptFormat)

              \(AIReference.promptFormat)
              """
            : ClaudeAgent.systemPrompt
        return "\(instructions)\n\n---\n\n\(prompt)"
    }

    func run(prompt: String, cwd: URL, contextDir: URL, sessionId: String?, token: String?,
             onEvent: @escaping (AgentEvent) -> Void) {
        guard let copilot = Self.copilotPath() else {
            onEvent(.failed("Copilot CLI nebylo nalezeno. Nainstaluj ho nebo nastav cestu v Nastavení."))
            return
        }
        let sid = sessionId ?? UUID().uuidString.lowercased()
        let args = ["-p", Self.fullPrompt(prompt, resuming: sessionId != nil),
                    "--model", AIProvider.copilot.model,
                    "--session-id", sid,
                    "--add-dir", contextDir.path] + Self.permissionArgs

        let p = Process()
        p.executableURL = URL(fileURLWithPath: copilot)
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = Self.environment(token: token)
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
            var parser = Parser()
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    for ev in parser.parse(Data(line)) {
                        if case .done = ev { gotResult = true }
                        if case .failed = ev { gotResult = true }
                        DispatchQueue.main.async { onEvent(ev) }
                    }
                }
            }
            done.wait()
            if !gotResult {
                let msg = String(decoding: errText, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    onEvent(.failed(msg.isEmpty ? "Copilot skončil s kódem \(p.terminationStatus)" : msg))
                }
            }
        }
        DispatchQueue.main.async { onEvent(.sessionStarted(sid)) }
        do { try p.run() } catch { onEvent(.failed(error.localizedDescription)) }
    }

    func cancel() { process?.terminate() }

    /// Turns the JSONL stream into events. Keeps the last assistant text, which becomes the answer at `result`.
    struct Parser {
        private var lastText = ""
        private var nanoAiu = 0.0

        mutating func parse(_ line: Data) -> [AgentEvent] {
            guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = j["type"] as? String else { return [] }
            let data = j["data"] as? [String: Any] ?? [:]
            switch type {
            case "assistant.message":
                var events: [AgentEvent] = []
                let text = (data["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { lastText = text; events.append(.text(text)) }
                let tools = (data["toolRequests"] as? [[String: Any]] ?? []).map { req -> String in
                    let name = req["name"] as? String ?? "tool"
                    let input = req["arguments"] as? [String: Any] ?? [:]
                    let detail = (input["pattern"] ?? input["command"] ?? input["path"] ?? input["file_path"]).map { "\($0)" } ?? ""
                    return "\(name) \(detail)".trimmingCharacters(in: .whitespaces)
                }
                if !tools.isEmpty { events.append(.toolUse(tools.joined(separator: "\n"))) }
                return events
            case "session.usage_checkpoint":
                nanoAiu = data["totalNanoAiu"] as? Double ?? nanoAiu
                return []
            case "result":
                let code = j["exitCode"] as? Int ?? 0
                if code != 0 { return [.failed(lastText.isEmpty ? "Copilot skončil s kódem \(code)" : lastText)] }
                var events: [AgentEvent] = []
                let requests = (j["usage"] as? [String: Any])?["premiumRequests"] as? Double
                if nanoAiu > 0 {
                    events.append(.usage(total: nanoAiu / 1e9, unit: "AIC"))
                } else if let requests {
                    events.append(.usage(total: requests, unit: "premium req."))
                }
                events.append(.done(result: lastText, sessionId: j["sessionId"] as? String, cost: nil))
                return events
            default:
                return []
            }
        }
    }

    /// One non-interactive turn without tools; returns the assistant's answer.
    static func ask(_ prompt: String, token: String?) async throws -> String {
        guard let copilot = copilotPath() else { throw GitHubError(status: 0, message: "Copilot CLI nebylo nalezeno.") }
        let env = extraEnvironment(token: token)
        let args = ["-p", prompt, "--model", AIProvider.copilot.model, "--no-ask-user",
                    "--disable-builtin-mcps", "--stream", "off", "--output-format", "json", "--deny-tool=write",
                    "--deny-tool=shell", "--deny-tool=url", "--no-custom-instructions"]
        let r = try await Shell.run(copilot, args, cwd: FileManager.default.temporaryDirectory, env: env,
                                    stdin: Data(), check: false)
        var parser = Parser()
        var result = ""
        var failure: String?
        for line in r.stdout.split(separator: 0x0A) {
            for ev in parser.parse(Data(line)) {
                switch ev {
                case .done(let text, _, _): result = text
                case .failed(let msg): failure = msg
                default: break
                }
            }
        }
        if let failure { throw GitHubError(status: 0, message: failure) }
        if result.isEmpty {
            let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitHubError(status: 0, message: err.isEmpty ? "Copilot skončil s kódem \(r.status)" : err)
        }
        return result
    }
}
