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

struct GitHubError: LocalizedError {
    var status: Int
    var message: String
    /// Self-service SAML SSO authorization link for the token (classic PATs need no admin approval).
    var ssoURL: URL? = nil
    var errorDescription: String? { "GitHub API \(status): \(message)" }
}

final class GitHubAPI {
    let token: String?
    private let session: URLSession

    init(token: String?) {
        self.token = token
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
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
            throw GitHubError(status: http.statusCode, message: msg, ssoURL: ssoURL)
        }
        return (data, http)
    }

    func currentUser() async throws -> String {
        let (d, _) = try await request("GET", "/user")
        return try JSONDecoder().decode(GHUser.self, from: d).login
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
            additions: j["additions"] as? Int,
            deletions: j["deletions"] as? Int,
            changedFiles: j["changed_files"] as? Int,
            commits: j["commits"] as? Int)
    }

    /// All review comments (paginated).
    func reviewComments(_ pr: PRRef) async throws -> [GHReviewComment] {
        var all: [GHReviewComment] = []
        var next: String? = "/repos/\(pr.slug)/pulls/\(pr.number)/comments?per_page=100"
        while let url = next {
            let (d, resp) = try await request("GET", url)
            all += try JSONDecoder().decode([GHReviewComment].self, from: d)
            next = Self.nextLink(resp.value(forHTTPHeaderField: "Link"))
        }
        return all
    }

    /// GitHub keeps only the first files of a PR's diff; comments on any other path fail with
    /// 422 "Path could not be resolved".
    static let diffFileLimit = 3000

    /// Paths of the files in GitHub's (capped) diff of the PR – the only ones a comment can be attached to.
    func diffPaths(_ pr: PRRef, changedFiles: Int) async throws -> Set<String> {
        struct File: Decodable { var filename: String }
        let perPage = 100
        let pages = max(1, (min(changedFiles, Self.diffFileLimit) + perPage - 1) / perPage)
        return try await withThrowingTaskGroup(of: [String].self) { group in
            for page in 1...pages {
                group.addTask {
                    let (d, _) = try await self.request("GET", "/repos/\(pr.slug)/pulls/\(pr.number)/files?per_page=\(perPage)&page=\(page)")
                    return try JSONDecoder().decode([File].self, from: d).map(\.filename)
                }
            }
            var all = Set<String>()
            for try await names in group { all.formUnion(names) }
            return all
        }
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
