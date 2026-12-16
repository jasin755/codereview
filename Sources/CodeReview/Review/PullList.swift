import Foundation
import Observation

/// Which repositories the start screen lists.
struct WatchedRepos: Codable, Equatable {
    var all = true
    /// `owner/repo`; used when `all` is off, and kept when it is on.
    var selected: [String] = []

    func contains(_ slug: String) -> Bool { all || selected.contains { $0.caseInsensitiveCompare(slug) == .orderedSame } }

    /// Accepts `owner/repo` and any GitHub address inside the repository.
    static func parse(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = t.range(of: "github.com/") ?? t.range(of: "github.com:") { t = String(t[r.upperBound...]) }
        let parts = t.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts.count == 2 || t != s.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !name.isEmpty, (parts[0] + name).unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return parts[0] + "/" + name
    }
}

struct PullFilter: Codable, Equatable {
    enum Scope: String, Codable, CaseIterable, Identifiable {
        case all, waiting, mine, recent
        var id: String { rawValue }
    }
    enum Sort: String, Codable, CaseIterable, Identifiable {
        case updated = "Naposledy změněné", newest = "Nejnovější", oldest = "Nejstarší", largest = "Největší"
        var id: String { rawValue }
    }
    enum Facet { case repo, authors, labels, drafts }

    var scope = Scope.all
    var repo: String?
    /// Any of them.
    var authors = Set<String>()
    var labels = Set<String>()
    /// One of the labels is enough; otherwise the PR must have them all.
    var anyLabel = false
    var hideDrafts = false
    var sort = Sort.updated
    /// Not saved: a list narrowed by a forgotten search would look as if PRs were missing.
    var text = "" { didSet { words = Self.fold(text).split(whereSeparator: \.isWhitespace).map(String.init) } }
    private(set) var words: [String] = []

    private enum CodingKeys: CodingKey { case scope, repo, authors, labels, anyLabel, hideDrafts, sort }

    var isNarrowed: Bool { !authors.isEmpty || !labels.isEmpty || hideDrafts || !words.isEmpty }

    mutating func clear() { authors = []; labels = []; hideDrafts = false; text = "" }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    /// Everything the full-text search looks into.
    static func haystack(_ p: PullSummary) -> [UInt8] {
        Array(fold(([p.title, p.ref.id, p.author, p.headRef, p.baseRef] + p.labels.map(\.name) + [p.body]).joined(separator: "\n")).utf8)
    }

    /// Compares bytes: descriptions are long and the list is searched with every key.
    private static func contains(_ haystack: [UInt8], _ word: String) -> Bool {
        var word = word
        return word.withUTF8 { w in haystack.withUnsafeBytes { memmem($0.baseAddress, $0.count, w.baseAddress, w.count) != nil } }
    }

    /// - Parameter ignoring: left out, to count what choosing another value would list.
    func matches(_ p: PullSummary, haystack: @autoclosure () -> [UInt8], ignoring: Facet? = nil) -> Bool {
        if ignoring != .repo, let repo, p.ref.slug != repo { return false }
        if ignoring != .authors, !authors.isEmpty, !authors.contains(p.author) { return false }
        if ignoring != .drafts, hideDrafts, p.isDraft { return false }
        if ignoring != .labels, !labels.isEmpty {
            let has = Set(p.labels.map(\.name))
            guard anyLabel ? !labels.isDisjoint(with: has) : labels.isSubset(of: has) else { return false }
        }
        guard !words.isEmpty else { return true }
        let h = haystack()
        return words.allSatisfy { Self.contains(h, $0) }
    }

    /// The line of the description that matches, when nothing visible in the row says why the PR was found.
    func excerpt(_ p: PullSummary) -> String? {
        var shown = p
        shown.body = ""
        let visible = Self.haystack(shown)
        guard let word = words.first(where: { !Self.contains(visible, $0) }) else { return nil }
        for line in p.body.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard let r = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) else { continue }
            let from = text.index(r.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
            return (from > text.startIndex ? "…" : "") + text[from...].prefix(200)
        }
        return nil
    }
}

/// How far the user got with a PR in this app.
struct LocalProgress: Equatable {
    var viewed = 0
    var drafts = 0
    /// The last PR head the user had open.
    var head: String?

    init(viewed: Int = 0, drafts: Int = 0, head: String? = nil) { self.viewed = viewed; self.drafts = drafts; self.head = head }
    init(_ s: ReviewState) {
        self.init(viewed: s.viewed.count, drafts: s.comments.filter { $0.status == .draft }.count, head: s.snapshots.last?.headSha)
    }

    /// Reads only what is needed: the file also holds the whole conversation with the assistant.
    init?(file: URL) {
        struct Saved: Decodable {
            struct Anything: Decodable { init(from decoder: Decoder) throws {} }
            struct Comment: Decodable { var status: CommentStatus }
            struct Head: Decodable { var headSha: String }
            var viewed: [String: Anything]
            var comments: [Comment]
            var snapshots: [Head]
        }
        guard let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Saved.self, from: d) else { return nil }
        self.init(viewed: s.viewed.count, drafts: s.comments.filter { $0.status == .draft }.count, head: s.snapshots.last?.headSha)
    }
}

/// Pull requests of the watched repositories, shared by all windows.
@MainActor
@Observable
final class PullList {
    static let shared = PullList(cache: AppPaths.root.appendingPathComponent("pulls.json"))

    enum Failure: Equatable { case noToken, other(String, URL?) }

    /// Open pull requests of the watched repositories.
    private(set) var pulls: [PullSummary] = [] { didSet { index() } }
    /// Details of recently opened PRs, which may be closed or from elsewhere.
    private(set) var recentDetails: [String: PullSummary] = [:]
    private(set) var login = ""
    /// PRs asking the user for a review.
    private(set) var waiting = Set<String>()
    private(set) var problems: [RepoProblem] = []
    private(set) var failure: Failure?
    private(set) var loadedAt: Date?
    private(set) var isLoading = false
    private(set) var progress: [String: LocalProgress] = [:]
    /// PRs opened in this app, latest first.
    private(set) var recents: [RecentPR] = []

    /// All repositories of the user, for the settings.
    private(set) var repositories: [RepoSummary] = []
    /// Some organizations hide their repositories until the token is authorized for SSO.
    private(set) var repositoriesIncomplete = false
    private(set) var repositoriesError: String?
    private(set) var isLoadingRepositories = false

    var filter: PullFilter {
        didSet {
            guard filter != oldValue else { return }
            if let d = try? JSONEncoder().encode(filter) { defaults.set(d, forKey: "pullFilter") }
        }
    }
    var watched: WatchedRepos {
        didSet {
            guard watched != oldValue else { return }
            if let d = try? JSONEncoder().encode(watched) { defaults.set(d, forKey: "watchedRepos") }
            pulls.removeAll { !watched.contains($0.ref.slug) }
            problems.removeAll { !watched.contains($0.slug) }
            if let r = filter.repo, !watched.contains(r) { filter.repo = nil }
            refresh(after: 0.8)        // several boxes are usually ticked in a row
        }
    }
    /// The PR opened last, to return to its place in the list.
    var lastOpened: String?

    @ObservationIgnored private var isFromDisk = true
    @ObservationIgnored private var haystacks: [String: [UInt8]] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    private let cache: URL?
    private let defaults: UserDefaults
    @ObservationIgnored private let makeLoader: () async -> PullListLoader?

    private struct Cache: Codable {
        var watched: WatchedRepos
        var login: String
        var waiting: Set<String>
        var pulls: [PullSummary]
        var recent: [String: PullSummary]
        var loadedAt: Date
    }

    init(cache: URL? = nil, defaults: UserDefaults = .standard, loader: (() async -> PullListLoader?)? = nil) {
        self.cache = cache
        self.defaults = defaults
        makeLoader = loader ?? { await Secrets.githubToken().map { PullListLoader(api: GitHubAPI(token: $0)) } }
        func saved<T: Decodable>(_ key: String) -> T? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
        filter = saved("pullFilter") ?? PullFilter()
        watched = saved("watchedRepos") ?? WatchedRepos()
        recents = RecentPRs.load(defaults)
        if let cache, let d = try? Data(contentsOf: cache), let c = try? JSONDecoder().decode(Cache.self, from: d), c.watched == watched {
            pulls = c.pulls; login = c.login; waiting = c.waiting; recentDetails = c.recent; loadedAt = c.loadedAt
            index()
        }
    }

    // MARK: - Loading

    /// Loads again unless it was done a moment ago. What was read from the disk is always out of date.
    func refreshIfStale(_ age: TimeInterval = 60) {
        if !isLoading, isFromDisk || failure != nil || loadedAt.map({ Date().timeIntervalSince($0) > age }) ?? true { refresh() }
    }

    func refresh(after delay: TimeInterval = 0) {
        task?.cancel()
        isLoading = true
        task = Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await load()
            // A newer refresh has taken over when this one was cancelled.
            if !Task.isCancelled { isLoading = false }
        }
    }

    func load() async {
        guard let loader = await makeLoader() else {
            if !Task.isCancelled { failure = .noToken }
            return
        }
        do {
            let watched = self.watched
            async let me = loader.viewer()
            let repos: [RepoSummary]
            var incomplete = repositoriesIncomplete
            if watched.all {
                let all = try await loader.repositories()
                repos = all.repos.filter { $0.openPulls > 0 }
                incomplete = all.incomplete
                try Task.checkCancellation()
                repositories = all.repos
                repositoriesIncomplete = incomplete
            } else {
                // How many PRs they have is not known yet; a guess that puts two of them into one request.
                repos = watched.selected.map { RepoSummary(slug: $0, openPulls: PullListLoader.pageSize / 2) }
            }
            // The first time, PRs are shown as they arrive.
            let showPartly = pulls.isEmpty
            let found = try await loader.openPulls(in: repos) { [weak self] some in
                if showPartly, !Task.isCancelled { await MainActor.run { self?.add(some) } }
            }
            let viewer = try await me
            let recent = recents.map(\.ref)
            let listed = Set(found.pulls.map(\.id))
            let details = try? await loader.pulls(recent.filter { !listed.contains($0.id) })
            try Task.checkCancellation()

            let temporary = Set(found.problems.filter(\.isTemporary).map(\.slug))
            let kept = pulls.filter { temporary.contains($0.ref.slug) && !listed.contains($0.id) }
            pulls = Self.unique(found.pulls + kept)
            problems = found.problems
            if watched.all, incomplete {
                problems.append(RepoProblem(slug: "Některé organizace", message: "Token nemá povolené jejich SSO, takže jejich repozitáře chybí."))
            }
            login = viewer.login
            waiting = viewer.waiting
            if let details { recentDetails = Dictionary(details.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
            if let r = filter.repo, !repos.contains(where: { $0.slug.caseInsensitiveCompare(r) == .orderedSame }) { filter.repo = nil }
            failure = nil
            isFromDisk = false
            loadedAt = Date()
            save()
            await reloadProgress()
        } catch {
            guard !Task.isCancelled else { return }
            failure = .other(Self.describe(error), (error as? GitHubError)?.ssoURL)
        }
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? GitHubError {
            if e.status == 401 { return "GitHub token neplatí nebo vypršel. Zadej nový v Nastavení (⌘,)." }
            if e.isRateLimit { return "GitHub hlásí příliš mnoho požadavků, zkus to za chvíli." }
        }
        return error.localizedDescription
    }

    private func add(_ some: [PullSummary]) { pulls = Self.unique(pulls + some) }

    /// A PR changed while paging can come twice.
    private static func unique(_ all: [PullSummary]) -> [PullSummary] {
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
    }

    func loadRepositories() async {
        guard !isLoadingRepositories else { return }
        isLoadingRepositories = true
        defer { isLoadingRepositories = false }
        guard let loader = await makeLoader() else { repositoriesError = "Nejdřív ulož GitHub token."; return }
        do {
            (repositories, repositoriesIncomplete) = try await loader.repositories()
            repositoriesError = nil
        } catch { repositoriesError = Self.describe(error) }
    }

    private func save() {
        guard let cache, let loadedAt else { return }
        let c = Cache(watched: watched, login: login, waiting: waiting, pulls: pulls, recent: recentDetails, loadedAt: loadedAt)
        Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(c) { try? d.write(to: cache, options: .atomic) }
        }
    }

    private func index() {
        haystacks = Dictionary(pulls.map { ($0.id, PullFilter.haystack($0)) }, uniquingKeysWith: { a, _ in a })
    }

    /// Reads local progress of the listed PRs. Reviews in memory are newer than their files.
    func reloadProgress() async {
        recents = RecentPRs.load(defaults)
        let refs = Set(pulls.map(\.ref)).union(recents.map(\.ref))
        var result: [String: LocalProgress] = [:]
        var files: [(String, URL)] = []
        let dir = AppPaths.dir("reviews")
        for r in refs {
            if let s = OpenReviews.shared.session(for: r) { result[r.id] = LocalProgress(s.state) }
            else { files.append((r.id, dir.appendingPathComponent(AppPaths.key(r) + ".json"))) }
        }
        let read = await Task.detached(priority: .userInitiated) {
            files.compactMap { id, url in LocalProgress(file: url).map { (id, $0) } }
        }.value
        for (id, p) in read { result[id] = p }
        progress = result
    }

    // MARK: - Listing

    /// PRs of the chosen section before filtering.
    private func source(_ scope: PullFilter.Scope) -> [PullSummary] {
        switch scope {
        case .all: return pulls
        case .waiting: return pulls.filter { waiting.contains($0.id) }
        case .mine: return pulls.filter { !login.isEmpty && $0.author == login }
        case .recent:
            let byId = Dictionary(pulls.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return recents.map { r in
                byId[r.id] ?? recentDetails[r.id] ?? PullSummary(ref: r.ref, title: r.title, createdAt: r.opened, updatedAt: r.opened)
            }
        }
    }

    private func matches(_ p: PullSummary, ignoring: PullFilter.Facet? = nil) -> Bool {
        filter.matches(p, haystack: haystacks[p.id] ?? PullFilter.haystack(p), ignoring: ignoring)
    }

    /// What is listed, in order. Recent PRs stay in the order they were opened.
    var listed: [PullSummary] {
        let found = source(filter.scope).filter { matches($0) }
        if filter.scope == .recent { return found }
        switch filter.sort {
        case .updated: return found.sorted { $0.updatedAt > $1.updatedAt }
        case .newest: return found.sorted { $0.createdAt > $1.createdAt }
        case .oldest: return found.sorted { $0.createdAt < $1.createdAt }
        case .largest: return found.sorted { $0.additions + $0.deletions > $1.additions + $1.deletions }
        }
    }

    /// PRs of the section and repository, without the other filters.
    var total: Int { source(filter.scope).filter { filter.repo == nil || $0.ref.slug == filter.repo }.count }

    func count(_ scope: PullFilter.Scope) -> Int { source(scope).count }

    var repoCounts: [(name: String, count: Int)] {
        Self.ranked(source(filter.scope).map(\.ref.slug)).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Authors with the number of PRs each would list next to the other filters. Chosen ones stay even with none.
    var authorCounts: [(name: String, count: Int)] {
        Self.ranked(source(filter.scope).filter { matches($0, ignoring: .authors) }.map(\.author).filter { !$0.isEmpty }, keeping: filter.authors)
    }

    var labelCounts: [(name: String, count: Int)] {
        // With "all of them", another label narrows the list further, so the counts respect those already chosen.
        let from = source(filter.scope).filter { matches($0, ignoring: filter.anyLabel ? .labels : nil) }
        return Self.ranked(from.flatMap { Set($0.labels.map(\.name)) }, keeping: filter.labels)
    }

    var labelColors: [String: String] {
        Dictionary(source(filter.scope).flatMap(\.labels).map { ($0.name, $0.color) }, uniquingKeysWith: { a, _ in a })
    }

    private static func ranked(_ names: [String], keeping: Set<String> = []) -> [(name: String, count: Int)] {
        var c = Dictionary(uniqueKeysWithValues: keeping.map { ($0, 0) })
        for n in names { c[n, default: 0] += 1 }
        return c.map { (name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A pasted address, spelled the way GitHub spells it when the PR is in the list.
    func reference(in text: String) -> PRRef? {
        guard let r = PRRef.parse(text) else { return nil }
        return pulls.first { $0.id.caseInsensitiveCompare(r.id) == .orderedSame }?.ref ?? r
    }
}
