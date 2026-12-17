import Foundation

struct PRRef: Codable, Hashable {
    var owner: String
    var repo: String
    var number: Int

    var id: String { "\(owner)/\(repo)#\(number)" }
    var slug: String { "\(owner)/\(repo)" }
    var htmlURL: URL { URL(string: "https://github.com/\(owner)/\(repo)/pull/\(number)")! }

    /// Accepts `https://github.com/o/r/pull/123`, `o/r#123`, `o/r/pull/123`.
    static func parse(_ s: String) -> PRRef? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = t.firstMatch(of: #/github\.com\/([^\/\s]+)\/([^\/\s]+)\/pull\/(\d+)/#) {
            return PRRef(owner: String(m.1), repo: String(m.2), number: Int(m.3)!)
        }
        if let m = t.firstMatch(of: ##/^([^\/\s]+)\/([^\/\s#]+)(?:#|\/pull\/)(\d+)$/##) {
            return PRRef(owner: String(m.1), repo: String(m.2), number: Int(m.3)!)
        }
        return nil
    }
}

struct PRInfo: Codable {
    var title: String
    var body: String?
    var author: String
    var headSha: String
    var headRef: String
    var baseSha: String
    var baseRef: String
    var nodeId: String
    var state: String
    var merged: Bool? = nil
    var additions: Int?
    var deletions: Int?
    var changedFiles: Int?
    var commits: Int?
}

struct GHUser: Codable { var login: String }

struct GHReviewComment: Codable, Identifiable {
    var id: Int
    var body: String
    var path: String
    var line: Int?
    var original_line: Int?
    var side: String?
    var start_line: Int?
    var commit_id: String?
    var original_commit_id: String?
    var in_reply_to_id: Int?
    var user: GHUser?
    var created_at: String?
    var html_url: String?
    var diff_hunk: String?
}

/// A comment in the PR conversation.
struct GHIssueComment: Codable {
    var id: Int
    var body: String?
    var user: GHUser?
    var created_at: String? = nil
    var html_url: String? = nil
}

/// A submitted review: its verdict and summary (line comments are separate).
struct GHReview: Codable {
    var id: Int
    var state: String
    var body: String?
    var user: GHUser?
    var submitted_at: String?
    var html_url: String?
}

struct GitHubError: LocalizedError {
    var status: Int
    var message: String
    /// Self-service SAML SSO authorization link for the token (classic PATs need no admin approval).
    var ssoURL: URL? = nil
    /// Seconds GitHub asked to wait before the next request.
    var retryAfter: TimeInterval? = nil
    /// The request count for this hour is used up (`x-ratelimit-remaining: 0`).
    var quotaUsedUp = false

    /// Too many requests (the primary or the secondary limit). GitHub reports some of it as 422 "submitted too quickly".
    var isRateLimit: Bool {
        let m = message.lowercased()
        if status == 422 { return m.contains("too quickly") || m.contains("spam") }
        return status == 429 || (status == 403 && (retryAfter != nil || quotaUsedUp || m.contains("rate limit")))
    }
    /// GitHub can't place the comment in its diff.
    var isPlacementError: Bool { status == 422 && !isRateLimit }
    var errorDescription: String? { "GitHub API \(status): \(message)" }
}

final class GitHubAPI {
    let token: String?
    private let session: URLSession

    init(token: String?) {
        self.token = token
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        // GitHub lets answers be cached for a minute; after a write we need to see what is really there.
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    private func request(_ method: String, _ path: String, body: Any? = nil) async throws -> (Data, HTTPURLResponse) {
        let url = path.hasPrefix("http") ? URL(string: path)! : URL(string: "https://api.github.com" + path)!
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("CodeReview-macOS", forHTTPHeaderField: "User-Agent")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await session.data(for: req)
        let http = resp as! HTTPURLResponse
        guard (200..<300).contains(http.statusCode) else {
            var msg = String(decoding: data, as: UTF8.self)
            if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                msg = (j["message"] as? String ?? msg)
                if let errs = j["errors"] { msg += " – \(errs)" }
            }
            var ssoURL: URL?
            if let sso = http.value(forHTTPHeaderField: "X-GitHub-SSO"),
               let r = sso.range(of: "url=") {
                ssoURL = URL(string: String(sso[r.upperBound...]).trimmingCharacters(in: .whitespaces))
                msg = "Token není autorizovaný pro SAML SSO organizace \(pr_org(url.path)). U classic tokenu to zvládneš sám: klikni na „Autorizovat token pro SSO“, přihlas se přes SSO a dej Authorize. Pak „Zkusit znovu“."
            }
            var error = GitHubError(status: http.statusCode, message: msg, ssoURL: ssoURL)
            error.quotaUsedUp = http.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0"
            if let s = http.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init) { error.retryAfter = s }
            else if error.quotaUsedUp, let reset = http.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init) {
                error.retryAfter = max(0, reset - Date().timeIntervalSince1970)
            }
            throw error
        }
        return (data, http)
    }

    func currentUser() async throws -> String {
        let (d, _) = try await request("GET", "/user")
        return try JSONDecoder().decode(GHUser.self, from: d).login
    }

    /// The raw answer; GraphQL reports most errors inside it with status 200.
    func graphql(_ query: String, variables: [String: Any]) async throws -> Data {
        try await request("POST", "/graphql", body: ["query": query, "variables": variables]).0
    }

    func checkRepository(_ slug: String) async throws {
        _ = try await request("GET", "/repos/\(slug)")
    }

    func pullRequest(_ pr: PRRef) async throws -> PRInfo {
        let (d, _) = try await request("GET", "/repos/\(pr.slug)/pulls/\(pr.number)")
        guard let j = try JSONSerialization.jsonObject(with: d) as? [String: Any],
              let head = j["head"] as? [String: Any], let base = j["base"] as? [String: Any] else {
            throw GitHubError(status: 0, message: "Neočekávaná odpověď")
        }
        return PRInfo(
            title: j["title"] as? String ?? "",
            body: j["body"] as? String,
            author: (j["user"] as? [String: Any])?["login"] as? String ?? "",
            headSha: head["sha"] as? String ?? "",
            headRef: head["ref"] as? String ?? "",
            baseSha: base["sha"] as? String ?? "",
            baseRef: base["ref"] as? String ?? "",
            nodeId: j["node_id"] as? String ?? "",
            state: j["state"] as? String ?? "",
            merged: j["merged"] as? Bool,
            additions: j["additions"] as? Int,
            deletions: j["deletions"] as? Int,
            changedFiles: j["changed_files"] as? Int,
            commits: j["commits"] as? Int)
    }

    private func pages<T: Decodable>(_ path: String) async throws -> [T] {
        var all: [T] = []
        var next: String? = path
        while let url = next {
            let (d, resp) = try await request("GET", url)
            all += try JSONDecoder().decode([T].self, from: d)
            next = Self.nextLink(resp.value(forHTTPHeaderField: "Link"))
        }
        return all
    }

    /// All review comments (paginated).
    func reviewComments(_ pr: PRRef) async throws -> [GHReviewComment] {
        try await pages("/repos/\(pr.slug)/pulls/\(pr.number)/comments?per_page=100")
    }

    func reviews(_ pr: PRRef) async throws -> [GHReview] {
        try await pages("/repos/\(pr.slug)/pulls/\(pr.number)/reviews?per_page=100")
    }

    /// Ids of the comments that start a resolved thread. Only GraphQL knows them.
    func resolvedComments(_ pr: PRRef) async throws -> Set<Int> {
        struct Reply: Decodable {
            struct Root: Decodable { var repository: Repo? }
            struct Repo: Decodable { var pullRequest: Pull? }
            struct Pull: Decodable { var reviewThreads: Threads }
            struct Threads: Decodable { var nodes: [Thread]; var pageInfo: Page }
            struct Page: Decodable { var hasNextPage: Bool; var endCursor: String? }
            struct Thread: Decodable { var isResolved: Bool; var comments: Comments }
            struct Comments: Decodable { var nodes: [Comment] }
            struct Comment: Decodable { var databaseId: Int? }
            var data: Root?
        }
        let query = """
        query($owner: String!, $repo: String!, $number: Int!, $after: String) {
          repository(owner: $owner, name: $repo) { pullRequest(number: $number) {
            reviewThreads(first: 100, after: $after) {
              nodes { isResolved comments(first: 1) { nodes { databaseId } } }
              pageInfo { hasNextPage endCursor }
            } } }
        }
        """
        var ids = Set<Int>()
        var after: String?
        repeat {
            let vars: [String: Any] = ["owner": pr.owner, "repo": pr.repo, "number": pr.number, "after": after ?? NSNull()]
            let reply = try JSONDecoder().decode(Reply.self, from: try await graphql(query, variables: vars))
            guard let threads = reply.data?.repository?.pullRequest?.reviewThreads else {
                throw GitHubError(status: 0, message: "GitHub nevrátil vlákna PR")
            }
            for t in threads.nodes where t.isResolved { if let id = t.comments.nodes.first?.databaseId { ids.insert(id) } }
            after = threads.pageInfo.hasNextPage ? threads.pageInfo.endCursor : nil
        } while after != nil
        return ids
    }

    func issueCommentBodies(_ pr: PRRef) async throws -> [String] { try await issueComments(pr).compactMap(\.body) }

    /// Comments in the PR conversation.
    func issueComments(_ pr: PRRef) async throws -> [GHIssueComment] {
        try await pages("/repos/\(pr.slug)/issues/\(pr.number)/comments?per_page=100")
    }

    /// Paths of the PR as GitHub lists them – at most 3000.
    func changedPaths(_ pr: PRRef) async throws -> Set<String> {
        struct F: Decodable { var filename: String }
        var all = Set<String>()
        var next: String? = "/repos/\(pr.slug)/pulls/\(pr.number)/files?per_page=100"
        while let url = next {
            let (d, resp) = try await request("GET", url)
            all.formUnion(try JSONDecoder().decode([F].self, from: d).map(\.filename))
            next = Self.nextLink(resp.value(forHTTPHeaderField: "Link"))
        }
        return all
    }

    struct ReviewCommentInput {
        var path: String
        var line: Int
        var side: Side
        var startLine: Int?
        var body: String
    }

    /// Creates a review with inline comments. Returns the review id.
    @discardableResult
    func createReview(_ pr: PRRef, commitId: String, event: String, body: String,
                      comments: [ReviewCommentInput]) async throws -> Int {
        var payload: [String: Any] = ["commit_id": commitId, "event": event]
        if !body.isEmpty { payload["body"] = body }
        payload["comments"] = comments.map { c -> [String: Any] in
            var d: [String: Any] = ["path": c.path, "line": c.line, "side": c.side.rawValue, "body": c.body]
            if let s = c.startLine, s < c.line { d["start_line"] = s; d["start_side"] = c.side.rawValue }
            return d
        }
        let (d, _) = try await request("POST", "/repos/\(pr.slug)/pulls/\(pr.number)/reviews", body: payload)
        return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["id"] as? Int ?? 0
    }

    /// File-level comment (for lines outside of the PR diff).
    func createFileComment(_ pr: PRRef, commitId: String, path: String, body: String) async throws -> Int {
        let payload: [String: Any] = ["commit_id": commitId, "path": path, "body": body, "subject_type": "file"]
        let (d, _) = try await request("POST", "/repos/\(pr.slug)/pulls/\(pr.number)/comments", body: payload)
        return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["id"] as? Int ?? 0
    }

    /// Plain comment on the PR conversation (not tied to a diff line).
    @discardableResult
    func createIssueComment(_ pr: PRRef, body: String) async throws -> Int {
        let (d, _) = try await request("POST", "/repos/\(pr.slug)/issues/\(pr.number)/comments", body: ["body": body])
        return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["id"] as? Int ?? 0
    }

    func updateReviewComment(_ pr: PRRef, id: Int, body: String) async throws {
        _ = try await request("PATCH", "/repos/\(pr.slug)/pulls/comments/\(id)", body: ["body": body])
    }

    func updateIssueComment(_ pr: PRRef, id: Int, body: String) async throws {
        _ = try await request("PATCH", "/repos/\(pr.slug)/issues/comments/\(id)", body: ["body": body])
    }

    func reply(_ pr: PRRef, to commentId: Int, body: String) async throws {
        _ = try await request("POST", "/repos/\(pr.slug)/pulls/\(pr.number)/comments/\(commentId)/replies", body: ["body": body])
    }

    private func pr_org(_ path: String) -> String {
        let parts = path.split(separator: "/")
        if parts.count > 1, parts[0] == "repos" { return String(parts[1]) }
        return ""
    }

    static func nextLink(_ header: String?) -> String? {
        guard let header else { return nil }
        for part in header.components(separatedBy: ",") {
            let segs = part.components(separatedBy: ";")
            if segs.count >= 2, segs[1].contains("rel=\"next\"") {
                return segs[0].trimmingCharacters(in: CharacterSet(charactersIn: " <>"))
            }
        }
        return nil
    }
}
