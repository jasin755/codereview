import Foundation

struct ShellError: LocalizedError {
    var command: String
    var status: Int32
    var stderr: String
    var errorDescription: String? {
        "\(command) selhal (\(status)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500))"
    }
}

struct ShellResult {
    var stdout: Data
    var stderr: String
    var status: Int32
    var string: String { String(decoding: stdout, as: UTF8.self) }
}

enum Shell {
    /// PATH a GUI app doesn't get by default.
    static let extendedPath: String = {
        let base = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin",
                     NSHomeDirectory() + "/.claude/local", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return (extra + base.split(separator: ":").map(String.init)).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }.joined(separator: ":")
    }()

    static func which(_ name: String) -> String? {
        for dir in extendedPath.split(separator: ":") {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Runs a process and collects its output. `onStderrLine` gets progress lines (git --progress writes there).
    static func run(_ executable: String, _ args: [String], cwd: URL? = nil,
                    env: [String: String] = [:], removeEnv: [String] = [],
                    stdin: Data? = nil,
                    onStderrLine: ((String) -> Void)? = nil,
                    check: Bool = true) async throws -> ShellResult {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            if let cwd { p.currentDirectoryURL = cwd }
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = extendedPath
            for k in removeEnv { environment.removeValue(forKey: k) }
            for (k, v) in env { environment[k] = v }
            p.environment = environment

            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            let inPipe = Pipe()
            p.standardInput = stdin != nil ? inPipe : FileHandle.nullDevice

            var outData = Data()
            var errData = Data()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = out.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let h = err.fileHandleForReading
                var pending = Data()
                while true {
                    let chunk = h.availableData
                    if chunk.isEmpty { break }
                    errData.append(chunk)
                    if let onStderrLine {
                        pending.append(chunk)
                        // git progress uses \r as well as \n
                        while let idx = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                            let line = String(decoding: pending[pending.startIndex..<idx], as: UTF8.self)
                            pending.removeSubrange(pending.startIndex...idx)
                            if !line.isEmpty { onStderrLine(line) }
                        }
                    }
                }
                group.leave()
            }
            let finish = DispatchGroup()
            finish.enter()
            p.terminationHandler = { _ in finish.leave() }
            do {
                try p.run()
            } catch {
                cont.resume(throwing: error)
                return
            }
            if let stdin {
                DispatchQueue.global().async {
                    inPipe.fileHandleForWriting.write(stdin)
                    try? inPipe.fileHandleForWriting.close()
                }
            }
            finish.notify(queue: .global()) {
                group.notify(queue: .global()) {
                    let res = ShellResult(stdout: outData, stderr: String(decoding: errData, as: UTF8.self), status: p.terminationStatus)
                    if check && res.status != 0 {
                        let cmd = ([URL(fileURLWithPath: executable).lastPathComponent] + args.prefix(3)).joined(separator: " ")
                        cont.resume(throwing: ShellError(command: cmd, status: res.status, stderr: res.stderr))
                    } else {
                        cont.resume(returning: res)
                    }
                }
            }
        }
    }
}
