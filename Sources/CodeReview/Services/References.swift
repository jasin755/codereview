import Foundation

/// Something outside of the reviewed PR that a question is about: another pull request or a whole repository.
/// The assistant has no network access, so the app downloads it and hands it over as files.
enum AIReference: Hashable {
    case pull(PRRef)
    /// `version` is a branch, a tag or a commit; nil = the default branch.
    case repository(owner: String, repo: String, version: String?)

    var owner: String {
        switch self { case .pull(let p): p.owner; case .repository(let o, _, _): o }
    }
    var repo: String {
        switch self { case .pull(let p): p.repo; case .repository(_, let r, _): r }
    }
    var title: String {
        switch self {
        case .pull(let p): p.id
        case .repository(let o, let r, let v): "\(o)/\(r)" + (v.map { "@\($0)" } ?? "")
        }
    }
    /// Directory under `references/`.
    var directory: String {
        switch self {
        case .pull(let p): AppPaths.key(p)
        case .repository(let o, let r, let v): "\(o)_\(r)" + (v.map { "@" + $0.replacingOccurrences(of: "/", with: "-") } ?? "")
        }
    }

    // MARK: Reading references

    /// One item of the assistant's ```fetch block. Names end up in paths and git arguments, so only plain ones pass.
    static func parse(_ text: String, current: PRRef) -> AIReference? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pr = PRRef.parse(t) { return checked(.pull(pr), current) }
        if let m = t.wholeMatch(of: ##/(?:PR\s*)?#?(\d{1,9})/##) {
            return checked(.pull(PRRef(owner: current.owner, repo: current.repo, number: Int(m.1)!)), current)
        }
        if let m = t.wholeMatch(of: ##/([^\/\s#@]+)#(\d{1,9})/##) {
            return checked(.pull(PRRef(owner: current.owner, repo: String(m.1), number: Int(m.2)!)), current)
        }
        if let r = repositoryURL(t) { return checked(r, current) }
        if let m = t.wholeMatch(of: ##/([^\/\s@:]+)\/([^\/\s@:]+)(?:@(\S+))?/##) {
            return checked(.repository(owner: String(m.1), repo: String(m.2), version: m.3.map(String.init)), current)
        }
        return nil
    }

    /// Pull requests and repositories the user names so clearly that they can be downloaded before the assistant is asked:
    /// addresses, `owner/repo#123` and `PR #123`. Anything vaguer is left to the assistant, which can ask for it.
    static func find(in text: String, current: PRRef) -> [AIReference] {
        var found: [(Range<String.Index>, AIReference?)] = []
        for m in text.matches(of: ##/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/(\d{1,9})/##) {
            found.append((m.range, .pull(PRRef(owner: String(m.1), repo: String(m.2), number: Int(m.3)!))))
        }
        for m in text.matches(of: ##/(?:^|[\s(\[„"'])([\w.-]+)\/([\w.-]+)#(\d{1,9})\b/##) {
            found.append((m.range, .pull(PRRef(owner: String(m.1), repo: String(m.2), number: Int(m.3)!))))
        }
        for m in text.matches(of: ##/(?:^|[^\w])(?:pull request|PR)\p{L}*\s*(?:č\.\s*#?|#)(\d{1,9})\b/##.ignoresCase()) {
            found.append((m.range, .pull(PRRef(owner: current.owner, repo: current.repo, number: Int(m.1)!))))
        }
        for m in text.matches(of: ##/https?:\/\/(?:www\.)?github\.com\/[^\s<>"'“”)\]]+/##) {
            let url = String(m.0).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
            found.append((m.range, repositoryURL(url)))
        }
        var seen = Set<AIReference>()
        let all = found.sorted { $0.0.lowerBound < $1.0.lowerBound }.compactMap { $0.1.flatMap { checked($0, current) } }
        return Array(all.filter { $0 != .pull(current) && seen.insert($0).inserted }.prefix(maxCount))
    }

    static let maxCount = 5

    /// `https://github.com/o/r` and `…/tree/<branch>`; other pages (issues, files, settings) are not a repository.
    private static func repositoryURL(_ t: String) -> AIReference? {
        guard let m = t.wholeMatch(of: ##/(?:https?:\/\/)?(?:www\.)?github\.com\/([\w.-]+)\/([\w.-]+?)(?:\.git)?(?:\/tree\/(\S+?))?\/?/##) else { return nil }
        guard !["orgs", "users", "settings", "marketplace", "topics"].contains(m.1.lowercased()) else { return nil }
        return .repository(owner: String(m.1), repo: String(m.2), version: m.3.map(String.init))
    }

    /// Drops names that could leave the directory or pass for a git option; the current repository gets its usual spelling.
    private static func checked(_ r: AIReference, _ current: PRRef) -> AIReference? {
        func isName(_ s: String) -> Bool { s.wholeMatch(of: /[A-Za-z0-9_.][A-Za-z0-9_.-]*/) != nil && !s.allSatisfy { $0 == "." } }
        guard isName(r.owner), isName(r.repo) else { return nil }
        let same = r.owner.lowercased() == current.owner.lowercased() && r.repo.lowercased() == current.repo.lowercased()
        let owner = same ? current.owner : r.owner, repo = same ? current.repo : r.repo
        switch r {
        case .pull(let p):
            return .pull(PRRef(owner: owner, repo: repo, number: p.number))
        case .repository(_, _, let version):
            if let version, version.wholeMatch(of: /[\w][\w.\/+#-]*/) == nil || version.contains("..") { return nil }
            return .repository(owner: owner, repo: repo, version: version)
        }
    }

    // MARK: Protocol with the assistant

    /// Part of the system prompt (also repeated to Copilot).
    static let promptFormat = """
    Other pull requests and repositories: you have no network access. `gh`, `curl` and any command that needs an approval are
    refused and nobody can approve them, so never ask the user to allow a command or to export anything. Instead the app
    downloads what you need with the user's GitHub access, into `references/` in the directory given via --add-dir:
      references/<owner>_<repo>_<number>/ for a pull request
        context.md      : title, state, author, SHAs, description, and how to look at its code
        comments.tsv    : index of its review comments, one thread per row; column `this_pr` says what the PR under review
                          does with the commented file (A/M/D/R, `-` = it does not touch it)
        comments.md     : the same threads (same numbers) in full, with the commented code and the replies
        conversation.md : summaries of its reviews and the comments of its conversation
        files.tsv, pr.diff, commits.txt
        commented-files.diff : same repository only – the commented files, from the head of that PR to the head of the PR under review
        checkout/       : another repository only – its code at the head of that PR
      references/<owner>_<repo>/checkout/ for a repository (default branch; `@branch` is added for another one)
    Pull requests the user linked are downloaded before you are asked; a note in the question says so. When you need another one
    (the user means it by `#123` or in words, or a description links to it) reply with nothing but a fenced code block whose
    info string is `fetch`, and the app downloads it and continues the conversation:
    ```fetch
    ["owner/repo#123", "owner/repo", "owner/repo@branch"]
    ```
    Ask only for what the question needs. If a download fails, say what is missing and answer what you can without it.
    When the user asks whether comments of another PR were addressed, go through every row of comments.tsv, not a sample. For
    each one read the comment and the current code in this checkout (not just whether the file changed; the code may have moved,
    so look for the symbol too) and decide: fixed, partly, not fixed, or cannot tell. Summarize how it was fixed and whether
    that is enough, by kind of problem, with numbers that add up to the number of rows; say which rows you did not check.
    A resolved thread only means that somebody clicked the button. Put the insufficient and missing fixes into `findings` on
    lines of the PR under review, each `reason` with the link to the original comment.
    """

    /// The ```fetch block of an answer; nil when there is none.
    static func requested(in answer: String, current: PRRef) -> (references: [AIReference], unknown: [String])? {
        guard let start = answer.range(of: "```fetch") else { return nil }
        let rest = answer[start.upperBound...]
        let body = String(rest[..<(rest.range(of: "```")?.lowerBound ?? rest.endIndex)])
        let items = (try? JSONDecoder().decode([String].self, from: Data(body.utf8)))
            ?? body.components(separatedBy: CharacterSet(charactersIn: "\n,")).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t[]\"")) }
        var out: (references: [AIReference], unknown: [String]) = ([], [])
        for item in items where !item.isEmpty {
            if let r = parse(item, current: current) { if !out.references.contains(r) { out.references.append(r) } } else { out.unknown.append(item) }
        }
        return out
    }

    /// The answer without the block.
    static func strip(_ answer: String) -> String {
        guard let start = answer.range(of: "```fetch") else { return answer }
        let end = answer[start.upperBound...].range(of: "```")?.upperBound ?? answer.endIndex
        return (answer[..<start.lowerBound] + answer[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Downloads references for the assistant into `<ctx>/references`.
struct ReferenceLoader {
    /// The PR under review.
    let current: PRRef
    let currentHead: String
    /// Path (old and new) → letter of the change in the PR under review.
    let currentFiles: [String: String]
    let token: String?
    let root: URL
    let progress: (String) -> Void

    struct Loaded {
        var reference: AIReference
        /// Shown in the chat.
        var summary: String
        /// Told to the assistant.
        var note: String
        var failed = false
    }

    func load(_ r: AIReference) async -> Loaded {
        do {
            let dir = root.appendingPathComponent(r.directory, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            switch r {
            case .pull(let pr): return try await loadPull(pr, into: dir)
            case .repository: return try await loadRepository(r, into: dir)
            }
        } catch {
            let why = Self.explain(error)
            return Loaded(reference: r, summary: "\(r.title): \(why)", note: "\(r.title): the download FAILED (\(why))", failed: true)
        }
    }

    private static func explain(_ error: Error) -> String {
        guard let e = error as? GitHubError else { return error.localizedDescription }
        if let url = e.ssoURL { return "token není autorizovaný pro SAML SSO této organizace. Autorizuj ho tady a zkus to znovu: \(url.absoluteString)" }
        if e.status == 404 { return "na GitHubu není, nebo k němu tvůj token nemá přístup" }
        return e.localizedDescription
    }

    /// GitHub answers large requests with an occasional 502/504.
    private func retrying<T>(_ work: () async throws -> T) async throws -> T {
        for delay in [1.0, 4.0] {
            do { return try await work() } catch let e as GitHubError where (500...504).contains(e.status) {
            } catch let e as URLError where [.timedOut, .networkConnectionLost].contains(e.code) {}
            try await Task.sleep(for: .seconds(delay))
        }
        return try await work()
    }

    // MARK: Pull request

    private func loadPull(_ pr: PRRef, into dir: URL) async throws -> Loaded {
        let api = GitHubAPI(token: token)
        progress("Stahuji komentáře z \(pr.id)…")
        let info = try await retrying { try await api.pullRequest(pr) }
        let comments = try await retrying { try await api.reviewComments(pr) }
        let reviews = try await retrying { try await api.reviews(pr) }
        let conversation = try await retrying { try await api.issueComments(pr) }
        // Needs a token; without it the index just does not say what is resolved.
        let resolved = token == nil ? nil : try? await retrying { try await api.resolvedComments(pr) }

        let threads = Self.threads(comments)
        try write(Self.index(threads, resolved: resolved, files: currentFiles), dir, "comments.tsv")
        try write(Self.fullText(threads, resolved: resolved, files: currentFiles), dir, "comments.md")
        try write(Self.conversation(reviews, conversation), dir, "conversation.md")

        let sameRepo = pr.slug == current.slug
        var code = ""
        var fileCount = info.changedFiles ?? 0
        do {
            let repo = GitRepo(pr: pr, token: token)
            let line: (String) -> Void = { progress("\(pr.id): \($0)") }
            progress("Stahuji kód \(pr.id)…")
            let (head, mergeBase) = try await repo.fetchReference(baseSha: info.baseSha, baseBranch: info.baseRef, progress: line)
            let stamp = dir.appendingPathComponent(".diff-of")
            let version = "\(mergeBase) \(head)"
            if (try? String(contentsOf: stamp, encoding: .utf8)) != version {
                let diff = try await repo.diff(from: mergeBase, to: head, ignoreWhitespace: false, progress: line)
                try diff.write(to: dir.appendingPathComponent("pr.diff"))
                let files = DiffParser.parse(diff)
                var tsv = "status\tadditions\tdeletions\tpath\told_path\n"
                for f in files {
                    tsv += "\(f.status.letter)\t\(f.additions)\t\(f.deletions)\t\(f.path)\t\(f.oldPath == f.newPath ? "" : f.oldPath)\n"
                }
                try write(tsv, dir, "files.tsv")
                let log = try await repo.run(["log", "--format=%h %ad %an: %s", "--date=short", "\(mergeBase)..\(head)"])
                try log.stdout.write(to: dir.appendingPathComponent("commits.txt"))
                fileCount = files.count
                try write(version, dir, ".diff-of")
            }
            if sameRepo {
                let paths = Set(threads.map(\.root.path)).sorted()
                let diff = paths.isEmpty ? Data() : try await repo.diff(from: head, to: currentHead, ignoreWhitespace: false,
                                                                       paths: paths.map { ":(literal)" + $0 }, progress: line)
                try diff.write(to: dir.appendingPathComponent("commented-files.diff"))
                code = """
                merge-base: \(mergeBase)
                head: \(head)

                It is in the same git repository as the working directory, so its files can be read by commit:
                  git diff \(mergeBase) \(head) -- <path>   what that PR changed
                  git show \(head):<path>   a file as that PR left it
                  git diff \(head) HEAD -- <path>   how it differs from the PR under review
                Only the files changed by that PR and the commented ones are sure to be available this way.
                """
            } else {
                progress("Připravuji kód \(pr.id)…")
                _ = try await repo.ensureWorktree(head: head, at: dir.appendingPathComponent("checkout", isDirectory: true), progress: line)
                code = """
                merge-base: \(mergeBase)
                head: \(head)

                It is in another repository than the working directory. Its code at that head is in checkout/ (use Read, Grep and
                Glob there; git commands only see the repository of the working directory).
                """
            }
        } catch {
            code = "Its code could not be downloaded (\(Self.explain(error))); only the comments are available."
        }

        let context = """
        # \(info.title)
        PR: \(pr.htmlURL.absoluteString)
        state: \(info.merged == true ? "merged" : info.state)
        author: \(info.author)
        branch: \(info.headRef) → \(info.baseRef)
        downloaded: \(Date().ISO8601Format())
        \(code)

        ## Description
        \(info.body ?? "")
        """
        try write(context, dir, "context.md")

        let codeFailed = code.hasPrefix("Its code")
        let n = threads.count
        let summary = "\(pr.id) „\(info.title)“ – \(n) \(czPlural(n, "připomínka", "připomínky", "připomínek")) v kódu, \(conversation.count) v konverzaci"
            + (codeFailed ? ". Kód se nepodařilo stáhnout" : fileCount > 0 ? ", \(fileCount) \(czPlural(fileCount, "soubor", "soubory", "souborů"))" : "")
        let note = "\(pr.id) is in references/\(AIReference.pull(pr).directory)/ – \(n) review threads (rows of comments.tsv), "
            + "\(conversation.count) conversation comments, \(reviews.count) reviews" + (codeFailed ? ". \(code)" : "")
        return Loaded(reference: .pull(pr), summary: summary, note: note)
    }

    private func write(_ text: String, _ dir: URL, _ name: String) throws {
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    // MARK: Comments as text

    /// Threads by file and line; a reply to a deleted comment starts a thread of its own.
    static func threads(_ comments: [GHReviewComment]) -> [GHThread] {
        var roots: [Int: GHThread] = [:]
        for c in comments where c.in_reply_to_id == nil { roots[c.id] = GHThread(root: c, replies: []) }
        for c in comments {
            guard let parent = c.in_reply_to_id else { continue }
            if roots[parent] != nil { roots[parent]!.replies.append(c) } else { roots[parent] = GHThread(root: c, replies: []) }
        }
        func line(_ t: GHThread) -> Int { t.root.line ?? t.root.original_line ?? 0 }
        return roots.values.sorted { ($0.root.path, line($0), $0.root.id) < ($1.root.path, line($1), $1.root.id) }
    }

    private static func cell(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func index(_ threads: [GHThread], resolved: Set<Int>?, files: [String: String]) -> String {
        var out = "n\tpath\tline\tauthor\treplies\tresolved\tthis_pr\tcomment\n"
        for (i, t) in threads.enumerated() {
            let c = t.root
            let line = (c.line ?? c.original_line).map(String.init) ?? "file"
            let isResolved = resolved.map { $0.contains(c.id) ? "yes" : "no" } ?? "?"
            let text = cell(c.body)
            out += "\(i + 1)\t\(c.path)\t\(line)\t\(c.user?.login ?? "?")\t\(t.replies.count)\t\(isResolved)\t\(files[c.path] ?? "-")\t"
                + (text.count > 160 ? text.prefix(159) + "…" : text) + "\n"
        }
        return out
    }

    static func fullText(_ threads: [GHThread], resolved: Set<Int>?, files: [String: String]) -> String {
        threads.enumerated().map { i, t in
            let c = t.root
            let line = c.line ?? c.original_line
            var facts = [c.html_url ?? "", "written for commit \(c.original_commit_id?.prefix(10) ?? "?")"]
            if line == nil { facts.append("about the whole file") }
            else if c.side == Side.left.rawValue { facts.append("on a deleted line") }
            if c.line == nil, c.original_line != nil { facts.append("outdated: that PR changed the code later") }
            if resolved?.contains(c.id) == true { facts.append("marked as resolved") }
            facts.append(files[c.path].map { "the PR under review: \($0)" } ?? "the PR under review does not touch this file")
            var out = "## \(i + 1). \(c.path)\(line.map { ":\($0)" } ?? "")\n\(facts.filter { !$0.isEmpty }.joined(separator: " · "))\n\n"
            // GitHub's excerpt ends with the commented line.
            if line != nil, let hunk = c.diff_hunk, !hunk.isEmpty {
                out += hunk.components(separatedBy: "\n").suffix(15).map { "    " + $0 }.joined(separator: "\n") + "\n\n"
            }
            for m in [c] + t.replies {
                out += "@\(m.user?.login ?? "?") (\(m.created_at?.prefix(10) ?? "?")):\n" + quote(m.body) + "\n\n"
            }
            return out
        }.joined()
    }

    static func conversation(_ reviews: [GHReview], _ comments: [GHIssueComment]) -> String {
        // A review that only carries line comments has neither a verdict nor a text.
        let verdicts = reviews.filter { !($0.body ?? "").isEmpty || $0.state != "COMMENTED" }.map { r in
            (r.submitted_at ?? "", "## Review by @\(r.user?.login ?? "?") · \(r.state) · \(r.submitted_at?.prefix(10) ?? "")\n\(r.html_url ?? "")\n\n\(quote(r.body ?? ""))\n")
        }
        let talk = comments.map { c in
            (c.created_at ?? "", "## Comment by @\(c.user?.login ?? "?") · \(c.created_at?.prefix(10) ?? "")\n\(c.html_url ?? "")\n\n\(quote(c.body ?? ""))\n")
        }
        return (verdicts + talk).sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n")
    }

    /// Keeps headings and fences of a comment from mixing with the structure of the file.
    private static func quote(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
    }

    // MARK: Repository

    private func loadRepository(_ r: AIReference, into dir: URL) async throws -> Loaded {
        guard case .repository(let owner, let name, let version) = r else { fatalError("not a repository") }
        progress("Stahuji repozitář \(r.title)…")
        // A clear answer about a missing repository or SSO before git, which only says "not found".
        let api = GitHubAPI(token: token)
        try await retrying { try await api.checkRepository("\(owner)/\(name)") }
        let checkout = dir.appendingPathComponent("checkout", isDirectory: true)
        let commit = try await GitRepo.shallowCheckout(slug: "\(owner)/\(name)", version: version, at: checkout, token: token) {
            progress("\(r.title): \($0)")
        }
        return Loaded(reference: r, summary: "repozitář \(r.title) (\(commit.prefix(8)))",
                      note: "The code of \(r.title) at commit \(commit) is in references/\(r.directory)/checkout/ (no history; use Read, Grep and Glob).")
    }
}
