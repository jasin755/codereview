import Foundation

struct ViewedEntry: Codable {
    var versionKey: String
    var oldBlob: String?
    var newBlob: String?
    var headSha: String
    var date: Date
}

enum CommentStatus: String, Codable { case draft, posted }

struct DraftComment: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    var line: Int
    var startLine: Int?
    var side: Side
    var body: String
    var createdAt = Date()
    /// PR head and file version at the time of commenting – used for “what changed since my comment”.
    var headSha: String
    var oldBlob: String?
    var newBlob: String?
    var lineText: String
    var status: CommentStatus = .draft
    var githubId: Int?
    var batchId: UUID?
    var resolvedLocally = false
    /// Where a posted comment ended up (nil for comments posted by older versions).
    var delivery: CommentDelivery?
    /// PR head at which GitHub refused to place the comment on its line, and why – it is not tried again for that head.
    var refusedAtHead: String?
    var refusalReason: String?
}

struct Finding: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    var line: Int
    var endLine: Int?
    var side: Side
    var reason: String
    /// Comment suggested for this one place (older answers; newer ones carry a comment per group).
    var suggestedComment: String?
    /// Kind of problem (e.g. “Force unwrap”). Findings of the same kind form a group that gets one shared comment.
    var category: String?
    /// The shared comment of the finding's group.
    var groupComment: String?

    enum CodingKeys: String, CodingKey { case path, line, endLine, side, reason, suggestedComment, category, groupComment }
    init(path: String, line: Int, endLine: Int?, side: Side, reason: String, suggestedComment: String?,
         category: String? = nil, groupComment: String? = nil) {
        self.path = path; self.line = line; self.endLine = endLine; self.side = side
        self.reason = reason; self.suggestedComment = suggestedComment
        self.category = category; self.groupComment = groupComment
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        line = (try? c.decode(Int.self, forKey: .line)) ?? Int((try? c.decode(String.self, forKey: .line)) ?? "") ?? 1
        endLine = try? c.decode(Int.self, forKey: .endLine)
        side = (try? c.decode(Side.self, forKey: .side)) ?? .right
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
        suggestedComment = try? c.decode(String.self, forKey: .suggestedComment)
        category = try? c.decode(String.self, forKey: .category)
        groupComment = try? c.decode(String.self, forKey: .groupComment)
    }
}

/// Findings of one kind, commented together in the bulk review sheet.
struct FindingGroup: Identifiable, Hashable {
    var id = UUID()
    var title: String
    var comment: String
    var findings: [Finding]

    static let uncategorized = "Ostatní"

    /// Groups findings by category (case/whitespace-insensitive), in order of first appearance.
    /// Findings without a category end up in a trailing “Ostatní” group.
    static func make(_ findings: [Finding]) -> [FindingGroup] {
        var groups: [FindingGroup] = []
        var index: [String: Int] = [:]
        var rest: [Finding] = []
        for f in findings {
            let title = (f.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { rest.append(f); continue }
            if let i = index[title.lowercased()] { groups[i].findings.append(f) } else {
                index[title.lowercased()] = groups.count
                groups.append(FindingGroup(title: title, comment: "", findings: [f]))
            }
        }
        if !rest.isEmpty { groups.append(FindingGroup(title: uncategorized, comment: "", findings: rest)) }
        for i in groups.indices { groups[i].comment = defaultComment(for: groups[i].findings) }
        return groups
    }

    /// The group's own comment if it has one, otherwise the first comment suggested for one of its findings.
    static func defaultComment(for findings: [Finding]) -> String {
        func first(_ key: KeyPath<Finding, String?>) -> String? {
            findings.lazy.map { ($0[keyPath: key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        }
        return first(\.groupComment) ?? first(\.suggestedComment) ?? ""
    }
}

struct AIMessage: Codable, Identifiable, Hashable {
    enum Role: String, Codable { case user, assistant, tool, error, info }
    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
    var findings: [Finding]?
    /// Groups of whole files offered for marking as viewed.
    var fileGroups: [TriageGroup]?
}

struct Snapshot: Codable, Hashable {
    var headSha: String
    var date: Date
}

/// Sidebar filters, restored when the PR is opened again.
struct SavedFilters: Codable, Equatable {
    var text = ""
    var status: StatusFilter = .all
    var hideSkipped = false
    var extensions = Set<String>()
    var extExclude = false
    var changes = Set<FileStatus>()

    var isDefault: Bool { self == SavedFilters() }
}

struct ReviewState: Codable {
    var pr: PRRef
    var title: String = ""
    var viewed: [String: ViewedEntry] = [:]
    var comments: [DraftComment] = []
    var aiSessionId: String?
    /// Provider (`AIProvider.rawValue`) that owns `aiSessionId`; nil in states saved before Copilot support (= Claude).
    var aiSessionProvider: String?
    /// `ClaudeAgent.instructionsVersion` that `aiSessionId` was told last.
    var aiSessionInstructions: String?
    /// PR head the assistant saw last in `aiSessionId`; after new commits it is told to look again.
    var aiSessionHead: String?
    /// Cumulative Copilot usage of `aiSessionId`, to show what a single answer cost.
    var aiUsageTotal: Double?
    var aiMessages: [AIMessage] = []
    var snapshots: [Snapshot] = []
    /// Summary and verdict of the review that is not sent yet.
    var reviewBody: String?
    var reviewEvent: String?
    var filters: SavedFilters?
    var skipPatterns: [String] = ["**/__Snapshots__/**", "**/*.xcassets/**", "graph.json"]
    var updatedAt = Date()
}

/// One JSON file per PR, written atomically (debounced) – survives crashes and restarts.
final class ReviewStore {
    let url: URL
    private var pending: DispatchWorkItem?
    private let queue = DispatchQueue(label: "review-store")

    init(pr: PRRef) {
        url = AppPaths.dir("reviews").appendingPathComponent(AppPaths.key(pr) + ".json")
    }

    func load(pr: PRRef) -> ReviewState {
        guard let d = try? Data(contentsOf: url) else { return ReviewState(pr: pr) }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let s = try? dec.decode(ReviewState.self, from: d) { return s }
        // Corrupted? keep a backup instead of losing progress.
        try? FileManager.default.copyItem(at: url, to: url.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))"))
        return ReviewState(pr: pr)
    }

    func save(_ state: ReviewState, immediately: Bool = false) {
        pending?.cancel()
        let url = self.url
        let work = DispatchWorkItem {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            enc.outputFormatting = [.sortedKeys]
            if let d = try? enc.encode(state) { try? d.write(to: url, options: .atomic) }
        }
        pending = work
        if immediately { queue.sync { work.perform() } } else { queue.asyncAfter(deadline: .now() + 0.05, execute: work) }
    }
}

struct RecentPR: Codable, Identifiable, Hashable {
    var ref: PRRef
    var title: String
    var opened: Date
    var id: String { ref.id }
}

enum RecentPRs {
    static func load(_ defaults: UserDefaults = .standard) -> [RecentPR] {
        guard let d = defaults.data(forKey: "recentPRs"),
              let l = try? JSONDecoder().decode([RecentPR].self, from: d) else { return [] }
        return l
    }
    static func add(_ r: RecentPR) {
        var l = load().filter { $0.ref != r.ref }
        l.insert(r, at: 0)
        if let d = try? JSONEncoder().encode(Array(l.prefix(30))) { UserDefaults.standard.set(d, forKey: "recentPRs") }
    }
}
