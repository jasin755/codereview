import Foundation

enum AppPaths {
    static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let u = base.appendingPathComponent("CodeReview", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    static func dir(_ parts: String...) -> URL {
        var u = root
        for p in parts { u.appendPathComponent(p, isDirectory: true) }
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func key(_ pr: PRRef) -> String { "\(pr.owner)_\(pr.repo)_\(pr.number)" }
}

/// A blobless bare clone of a GitHub repository, used to compute diffs locally
/// (the GitHub API caps PR files at 3000 and truncates large patches).
final class GitRepo {
    let pr: PRRef
    let token: String?
    let gitDir: URL
    let git: String

    init(pr: PRRef, token: String?) {
        self.pr = pr
        self.token = token
        gitDir = AppPaths.dir("repos", pr.owner).appendingPathComponent(pr.repo + ".git", isDirectory: true)
        git = Shell.which("git") ?? "/usr/bin/git"
    }

    var headRef: String { "refs/cr/pr/\(pr.number)/head" }
    var baseRef: String { "refs/cr/pr/\(pr.number)/base" }
    var worktreeDir: URL { AppPaths.dir("worktrees", pr.owner, pr.repo).appendingPathComponent("pr-\(pr.number)", isDirectory: true) }

    private var authEnv: [String: String] { Self.authEnv(token) }

    private static func authEnv(_ token: String?) -> [String: String] {
        guard let token else { return ["GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/true"] }
        let basic = Data("x-access-token:\(token)".utf8).base64EncodedString()
        return [
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "http.https://github.com/.extraheader",
            "GIT_CONFIG_VALUE_0": "AUTHORIZATION: basic \(basic)",
            "GIT_ASKPASS": "/usr/bin/true",
        ]
    }

    @discardableResult
    func run(_ args: [String], cwd: URL? = nil, progress: ((String) -> Void)? = nil, check: Bool = true) async throws -> ShellResult {
        let base = cwd == nil ? ["--git-dir", gitDir.path] : []
        return try await Shell.run(git, ["-c", "core.quotePath=false"] + base + args, cwd: cwd, env: authEnv,
                                   onStderrLine: progress, check: check)
    }

    func ensureRepo() async throws {
        if FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) { return }
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        _ = try await Shell.run(git, ["init", "--bare", "-q", gitDir.path])
        let cfg: [(String, String)] = [
            ("remote.origin.url", "https://github.com/\(pr.owner)/\(pr.repo).git"),
            ("remote.origin.promisor", "true"),
            ("remote.origin.partialclonefilter", "blob:none"),
            ("core.repositoryformatversion", "1"),
            ("extensions.partialClone", "origin"),
            ("gc.auto", "0"),
            ("fetch.writeCommitGraph", "true"),
        ]
        for (k, v) in cfg { try await run(["config", k, v]) }
    }

    /// Fetches PR head + base branch. Returns (headSha, mergeBase).
    func fetch(baseBranch: String, progress: @escaping (String) -> Void) async throws -> (head: String, mergeBase: String) {
        try await ensureRepo()
        try await run(["fetch", "--filter=blob:none", "--no-tags", "--progress", "--force", "origin",
                       "+refs/pull/\(pr.number)/head:\(headRef)",
                       "+refs/heads/\(baseBranch):\(baseRef)"], progress: progress)
        let head = try await revParse(headRef)
        let mb = try await run(["merge-base", baseRef, headRef]).string.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep every head we ever reviewed reachable (force-pushes would otherwise orphan them).
        _ = try? await run(["update-ref", "refs/cr/pr/\(pr.number)/snap/\(head)", head])
        return (head, mb)
    }

    /// Fetches another PR the assistant was asked about, without touching the refs of a review of that PR.
    /// The base is the commit GitHub recorded: in a merged PR the base branch already contains the head, and it can be deleted.
    func fetchReference(baseSha: String, baseBranch: String, progress: @escaping (String) -> Void) async throws -> (head: String, mergeBase: String) {
        try await ensureRepo()
        let head = "refs/cr/pr/\(pr.number)/reference/head", base = "refs/cr/pr/\(pr.number)/reference/base"
        let options = ["fetch", "--filter=blob:none", "--no-tags", "--progress", "--force", "origin", "+refs/pull/\(pr.number)/head:\(head)"]
        do { try await run(options + ["+\(baseSha):\(base)"], progress: progress) }
        catch { try await run(options + ["+refs/heads/\(baseBranch):\(base)"], progress: progress) }
        let mergeBase = try await run(["merge-base", base, head]).string.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try await revParse(head), mergeBase)
    }

    /// Only the files of one commit, without history, in a repository of its own. Returns the commit.
    static func shallowCheckout(slug: String, version: String?, at dir: URL, token: String?,
                                progress: @escaping (String) -> Void) async throws -> String {
        let git = Shell.which("git") ?? "/usr/bin/git"
        // Files kept in LFS stay pointers: they would be downloaded from an address the repository chooses.
        let env = authEnv(token).merging(["GIT_LFS_SKIP_SMUDGE": "1"]) { $1 }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await Shell.run(git, ["init", "-q"], cwd: dir)
        _ = try await Shell.run(git, ["fetch", "--depth", "1", "--no-tags", "--progress", "--force",
                                      "https://github.com/\(slug).git", version ?? "HEAD"], cwd: dir, env: env, onStderrLine: progress)
        _ = try await Shell.run(git, ["checkout", "--detach", "--force", "-q", "FETCH_HEAD"], cwd: dir, env: env, onStderrLine: progress)
        return try await Shell.run(git, ["rev-parse", "HEAD"], cwd: dir).string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func revParse(_ ref: String) async throws -> String {
        try await run(["rev-parse", ref]).string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func hasObject(_ sha: String) async -> Bool {
        (try? await run(["cat-file", "-e", sha + "^{commit}"], check: false).status) == 0
    }

    func diff(from: String, to: String, ignoreWhitespace: Bool, paths: [String] = [],
              progress: ((String) -> Void)? = nil) async throws -> Data {
        var args = ["-c", "diff.renameLimit=30000", "diff", "--full-index", "-M", "--no-color", "--no-ext-diff",
                    "--no-textconv", "-U3"]
        if ignoreWhitespace { args.append("-w") }
        args += [from, to]
        if !paths.isEmpty { args.append("--"); args += paths }
        return try await run(args, progress: progress).stdout
    }

    /// Diff of two blobs (used for "changes since I viewed/commented").
    func blobDiff(_ a: String?, _ b: String?, ignoreWhitespace: Bool) async throws -> Data {
        let empty = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391" // empty blob
        let lhs = (a == nil || a!.allSatisfy { $0 == "0" }) ? empty : a!
        let rhs = (b == nil || b!.allSatisfy { $0 == "0" }) ? empty : b!
        if lhs == empty || rhs == empty {
            // make sure the empty blob exists locally
            _ = try? await Shell.run(git, ["--git-dir", gitDir.path, "hash-object", "-w", "--stdin"], stdin: Data())
        }
        var args = ["diff", "--full-index", "--no-color", "--no-ext-diff", "-U3"]
        if ignoreWhitespace { args.append("-w") }
        return try await run(args + [lhs, rhs], check: false).stdout
    }

    func catFile(_ sha: String) async throws -> Data {
        try await run(["cat-file", "blob", sha]).stdout
    }

    func show(_ commit: String, path: String) async throws -> String {
        try await run(["show", "\(commit):\(path)"]).string
    }

    /// Checked-out working tree of the PR head – the AI agent works inside it.
    func ensureWorktree(head: String, at dir: URL? = nil, progress: @escaping (String) -> Void) async throws -> URL {
        let wt = dir ?? worktreeDir
        if FileManager.default.fileExists(atPath: wt.appendingPathComponent(".git").path) {
            let current = try? await Shell.run(git, ["rev-parse", "HEAD"], cwd: wt, env: authEnv).string
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if current != head {
                _ = try await Shell.run(git, ["checkout", "--detach", "--force", "-q", head], cwd: wt, env: authEnv, onStderrLine: progress)
            }
            return wt
        }
        try? FileManager.default.removeItem(at: wt)
        try await run(["worktree", "prune"], check: false)
        try await run(["worktree", "add", "--detach", "--force", wt.path, head], progress: progress)
        return wt
    }
}
