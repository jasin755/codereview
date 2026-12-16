import Foundation

/// A pull request as listed on the start screen.
struct PullSummary: Codable, Identifiable, Hashable {
    enum State: String, Codable { case open = "OPEN", closed = "CLOSED", merged = "MERGED" }
    struct Label: Codable, Hashable {
        var name: String
        /// Hex without `#`, as GitHub sends it.
        var color: String
    }

    var ref: PRRef
    var title: String
    var body = ""
    var author = ""
    var state = State.open
    var isDraft = false
    var createdAt: Date
    var updatedAt: Date
    var headSha = ""
    var headRef = ""
    var baseRef = ""
    var additions = 0
    var deletions = 0
    var changedFiles = 0
    var comments = 0
    var labels: [Label] = []
    /// `APPROVED`, `CHANGES_REQUESTED`, `REVIEW_REQUIRED`
    var decision: String?
    /// State of the user's latest review: `APPROVED`, `CHANGES_REQUESTED`, `COMMENTED`, …
    var myReview: String?

    var id: String { ref.id }
}

struct RepoSummary: Codable, Identifiable, Hashable {
    var slug: String
    var openPulls: Int
    var id: String { slug }
}

/// A repository whose pull requests could not be (completely) loaded.
struct RepoProblem: Hashable {
    var slug: String
    var message: String
    var ssoURL: URL?
    /// Pull requests loaded earlier are worth keeping (a timeout, not a lost permission).
    var isTemporary = false
}

/// Reads pull requests of many repositories through GraphQL: one request carries several repositories.
struct PullListLoader {
    /// Sends a GraphQL query with variables and returns the raw answer.
    var send: (String, [String: Any]) async throws -> Data
    /// Asks the REST API for a repository; its error carries the SSO link that GraphQL does not give.
    var probe: (String) async throws -> Void = { _ in }

    static let pageSize = 50
    static let maxPerRepo = 1000
    private static let maxReposPerRequest = 10
    private static let parallelRequests = 4

    init(send: @escaping (String, [String: Any]) async throws -> Data, probe: @escaping (String) async throws -> Void = { _ in }) {
        self.send = send
        self.probe = probe
    }

    init(api: GitHubAPI) {
        self.init(send: { try await api.graphql($0, variables: $1) }, probe: { try await api.checkRepository($0) })
    }

    // MARK: - Queries

    /// The user's login and the open pull requests that ask them (or their team) for a review.
    func viewer() async throws -> (login: String, waiting: Set<String>) {
        struct Answer: Decodable {
            struct Viewer: Decodable { var login: String }
            struct Search: Decodable {
                struct Node: Decodable {
                    struct Repo: Decodable { var nameWithOwner: String }
                    var number: Int?
                    var repository: Repo?
                }
                var nodes: [Node?]?
            }
            var viewer: Viewer
            var search: Search?
        }
        let query = """
        query($q: String!) { viewer { login }
          search(type: ISSUE, query: $q, first: 100) { nodes { ... on PullRequest { number repository { nameWithOwner } } } } }
        """
        let (answer, errors) = try await ask(query, ["q": "is:open is:pr archived:false review-requested:@me"], as: Answer.self)
        guard let answer else { throw Self.failure(errors) }
        let ids = (answer.search?.nodes ?? []).compactMap { n -> String? in
            guard let number = n?.number, let slug = n?.repository?.nameWithOwner else { return nil }
            return "\(slug)#\(number)"
        }
        return (answer.viewer.login, Set(ids))
    }

    /// Everything the token can see, last pushed first. `incomplete` = an organization wants SSO for the token.
    func repositories() async throws -> (repos: [RepoSummary], incomplete: Bool) {
        struct Answer: Decodable {
            struct Viewer: Decodable { var repositories: Page }
            struct Page: Decodable { var nodes: [Node?]?; var pageInfo: PageInfo }
            struct Node: Decodable {
                struct Count: Decodable { var totalCount: Int }
                var nameWithOwner: String
                var pullRequests: Count
            }
            var viewer: Viewer
        }
        let query = """
        query($after: String) { viewer { repositories(first: 50, after: $after, isArchived: false,
            affiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER], ownerAffiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER],
            orderBy: {field: PUSHED_AT, direction: DESC}) {
          nodes { nameWithOwner pullRequests(states: OPEN) { totalCount } } pageInfo { hasNextPage endCursor } } } }
        """
        var all: [RepoSummary] = []
        var after: String?
        var incomplete = false
        while true {
            let (answer, errors) = try await repeating { try await ask(query, ["after": after ?? NSNull()], as: Answer.self) }
            guard let page = answer?.viewer.repositories else { throw Self.failure(errors) }
            if errors.contains(where: \.isSSO) { incomplete = true }
            all += (page.nodes ?? []).compactMap { $0 }.map { RepoSummary(slug: $0.nameWithOwner, openPulls: $0.pullRequests.totalCount) }
            guard page.pageInfo.hasNextPage, let next = page.pageInfo.endCursor else { return (all, incomplete) }
            after = next
        }
    }

    /// Open pull requests of the repositories. `arrived` gets them as they come.
    func openPulls(in repos: [RepoSummary], arrived: ([PullSummary]) async -> Void = { _ in }) async throws -> (pulls: [PullSummary], problems: [RepoProblem]) {
        var jobs = repos.map { Job(slug: $0.slug, expected: min(max($0.openPulls, 1), Self.pageSize)) }
        var pulls: [PullSummary] = []
        var problems: [RepoProblem] = []
        while !jobs.isEmpty {
            var batches = Self.batches(jobs)
            jobs = []
            while !batches.isEmpty {
                let now = batches.prefix(Self.parallelRequests)
                batches.removeFirst(now.count)
                let results = try await withThrowingTaskGroup(of: PageResult.self) { group in
                    for b in now { group.addTask { try await page(b) } }
                    return try await group.reduce(into: [PageResult]()) { $0.append($1) }
                }
                for r in results {
                    pulls += r.pulls
                    problems += r.problems
                    jobs += r.next
                }
                await arrived(results.flatMap(\.pulls))
            }
        }
        return (pulls, problems)
    }

    /// Details of given pull requests, whatever their state. Those that can't be read are left out.
    func pulls(_ refs: [PRRef]) async throws -> [PullSummary] {
        struct Repo: Decodable { var pullRequest: PullNode? }
        guard !refs.isEmpty else { return [] }
        var variables: [String: Any] = [:]
        var declared: [String] = [], parts: [String] = []
        for (i, r) in refs.enumerated() {
            variables["o\(i)"] = r.owner; variables["n\(i)"] = r.repo; variables["p\(i)"] = r.number
            declared.append("$o\(i): String!, $n\(i): String!, $p\(i): Int!")
            parts.append("r\(i): repository(owner: $o\(i), name: $n\(i)) { pullRequest(number: $p\(i)) { ...pull } }")
        }
        let query = "query(\(declared.joined(separator: ", "))) { \(parts.joined(separator: "\n")) }\n\(PullNode.fragment)"
        let (answer, _) = try await ask(query, variables, as: [String: Repo?].self)
        // The stored reference is kept: local reviews are filed under it, even if the repository was renamed since.
        return refs.enumerated().compactMap { i, ref in (answer?["r\(i)"] ?? nil)?.pullRequest?.summary(ref) }
    }

    // MARK: - Paging

    struct Job: Equatable {
        var slug: String
        var cursor: String?
        /// Pull requests expected on the page.
        var expected: Int
        var loaded = 0
        var pageSize = PullListLoader.pageSize
    }

    private struct PageResult {
        var pulls: [PullSummary] = []
        var problems: [RepoProblem] = []
        var next: [Job] = []
    }

    /// Small repositories share a request, big ones get their own: GitHub cuts off requests that take over 10 seconds.
    static func batches(_ jobs: [Job]) -> [[Job]] {
        var out: [[Job]] = []
        var weight = 0
        for j in jobs {
            if let last = out.last, last.count < maxReposPerRequest, weight + j.expected <= pageSize {
                out[out.count - 1].append(j)
                weight += j.expected
            } else {
                out.append([j])
                weight = j.expected
            }
        }
        return out
    }

    private func page(_ jobs: [Job]) async throws -> PageResult {
        struct Repo: Decodable {
            struct Page: Decodable { var nodes: [PullNode?]?; var pageInfo: PageInfo }
            var nameWithOwner: String
            var pullRequests: Page
        }
        var variables: [String: Any] = [:]
        var declared: [String] = [], parts: [String] = []
        for (i, j) in jobs.enumerated() {
            let names = j.slug.split(separator: "/", maxSplits: 1).map(String.init)
            variables["o\(i)"] = names.first ?? ""
            variables["n\(i)"] = names.count > 1 ? names[1] : ""
            variables["c\(i)"] = j.cursor ?? NSNull()
            declared.append("$o\(i): String!, $n\(i): String!, $c\(i): String")
            parts.append("""
            r\(i): repository(owner: $o\(i), name: $n\(i)) { nameWithOwner pullRequests(states: OPEN, first: \(j.pageSize), after: $c\(i), \
            orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { ...pull } pageInfo { hasNextPage endCursor } } }
            """)
        }
        let query = "query(\(declared.joined(separator: ", "))) { \(parts.joined(separator: "\n")) }\n\(PullNode.fragment)"
        let answer: [String: Repo?]?, errors: [GraphQLError]
        do {
            (answer, errors) = try await ask(query, variables, as: [String: Repo?].self)
        } catch where GitHubPacer.isNoAnswer(error) {
            return try await smallerPages(jobs, error)
        }
        if answer == nil { throw Self.failure(errors) }

        var out = PageResult()
        for (i, j) in jobs.enumerated() {
            guard let repo = answer?["r\(i)"] ?? nil, let slash = repo.nameWithOwner.firstIndex(of: "/") else {
                out.problems.append(await problem(j.slug, errors.first { $0.path?.first == .key("r\(i)") }))
                continue
            }
            let found = repo.pullRequests
            // GitHub's spelling, not the one typed into the settings: local reviews are filed under it.
            let owner = String(repo.nameWithOwner[..<slash]), name = String(repo.nameWithOwner[repo.nameWithOwner.index(after: slash)...])
            let pulls = (found.nodes ?? []).compactMap { $0 }.map { $0.summary(PRRef(owner: owner, repo: name, number: $0.number)) }
            out.pulls += pulls
            guard found.pageInfo.hasNextPage, let cursor = found.pageInfo.endCursor else { continue }
            let loaded = j.loaded + pulls.count
            if loaded >= Self.maxPerRepo {
                out.problems.append(RepoProblem(slug: j.slug, message: "Má víc než \(Self.maxPerRepo) otevřených PR, v seznamu jsou jen naposledy změněné."))
            } else {
                out.next.append(Job(slug: j.slug, cursor: cursor, expected: j.pageSize, loaded: loaded, pageSize: j.pageSize))
            }
        }
        return out
    }

    /// GitHub did not manage the request in time: ask for less at once, and give up on the repository only at the end.
    private func smallerPages(_ jobs: [Job], _ error: Error) async throws -> PageResult {
        try Task.checkCancellation()
        var out = PageResult()
        let parts: [[Job]]
        if jobs.count > 1 {
            parts = [Array(jobs.prefix(jobs.count / 2)), Array(jobs.dropFirst(jobs.count / 2))]
        } else if var j = jobs.first, j.pageSize > 10 {
            j.pageSize = 10
            parts = [[j]]
        } else {
            out.problems = jobs.map { RepoProblem(slug: $0.slug, message: "GitHub neodpověděl včas, zkus to znovu.", isTemporary: true) }
            return out
        }
        for p in parts {
            let r = try await page(p)
            out.pulls += r.pulls; out.problems += r.problems; out.next += r.next
        }
        return out
    }

    private func problem(_ slug: String, _ error: GraphQLError?) async -> RepoProblem {
        guard let error else { return RepoProblem(slug: slug, message: "GitHub repozitář nevrátil.", isTemporary: true) }
        if error.isSSO {
            do { try await probe(slug) } catch let e as GitHubError where e.ssoURL != nil {
                return RepoProblem(slug: slug, message: "Token nemá povolené SSO této organizace.", ssoURL: e.ssoURL)
            } catch {}
            return RepoProblem(slug: slug, message: "Token nemá povolené SSO této organizace.")
        }
        if error.type == "NOT_FOUND" { return RepoProblem(slug: slug, message: "Repozitář neexistuje, nebo k němu token nemá přístup.") }
        return RepoProblem(slug: slug, message: error.message, isTemporary: true)
    }

    // MARK: - GraphQL

    private struct GraphQLError: Decodable {
        enum Step: Decodable, Equatable {
            case key(String), index(Int)
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let i = try? c.decode(Int.self) { self = .index(i) } else { self = .key(try c.decode(String.self)) }
            }
        }
        var message: String
        var type: String?
        var path: [Step]?
        var isSSO: Bool { message.localizedCaseInsensitiveContains("SAML") }
    }

    private struct PageInfo: Decodable { var hasNextPage: Bool; var endCursor: String? }

    private struct Reply<T: Decodable>: Decodable { var data: T?; var errors: [GraphQLError]? }

    private func ask<T: Decodable>(_ query: String, _ variables: [String: Any], as: T.Type) async throws -> (T?, [GraphQLError]) {
        let raw = try await send(query, variables)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let a = try decoder.decode(Reply<T>.self, from: raw)
        // Reported with status 200, unlike in the REST API.
        if let e = a.errors?.first(where: { $0.type == "RATE_LIMITED" }) { throw GitHubError(status: 429, message: e.message) }
        return (a.data, a.errors ?? [])
    }

    private func repeating<T>(_ request: () async throws -> T) async throws -> T {
        do { return try await request() } catch where GitHubPacer.isNoAnswer(error) {
            try Task.checkCancellation()
            return try await request()
        }
    }

    private static func failure(_ errors: [GraphQLError]) -> GitHubError {
        GitHubError(status: 200, message: errors.first?.message ?? "Neočekávaná odpověď")
    }

    private struct PullNode: Decodable {
        struct Author: Decodable { var login: String }
        struct Labels: Decodable { var nodes: [PullSummary.Label?]? }
        struct Review: Decodable { var state: String }

        var number: Int
        var title: String
        var body: String?
        var state: PullSummary.State
        var isDraft: Bool
        var createdAt: Date
        var updatedAt: Date
        var headRefOid: String
        var headRefName: String
        var baseRefName: String
        var additions: Int
        var deletions: Int
        var changedFiles: Int
        var totalCommentsCount: Int?
        var author: Author?
        var labels: Labels?
        var reviewDecision: String?
        var viewerLatestReview: Review?

        static let fragment = """
        fragment pull on PullRequest { number title body state isDraft createdAt updatedAt headRefOid headRefName baseRefName
          additions deletions changedFiles totalCommentsCount author { login } labels(first: 20) { nodes { name color } }
          reviewDecision viewerLatestReview { state } }
        """

        func summary(_ ref: PRRef) -> PullSummary {
            PullSummary(ref: ref, title: title, body: body ?? "", author: author?.login ?? "ghost", state: state, isDraft: isDraft,
                        createdAt: createdAt, updatedAt: updatedAt, headSha: headRefOid, headRef: headRefName, baseRef: baseRefName,
                        additions: additions, deletions: deletions, changedFiles: changedFiles, comments: totalCommentsCount ?? 0,
                        labels: (labels?.nodes ?? []).compactMap { $0 }, decision: reviewDecision, myReview: viewerLatestReview?.state)
        }
    }
}
