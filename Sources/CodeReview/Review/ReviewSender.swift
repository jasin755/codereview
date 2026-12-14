import Foundation

/// The GitHub calls needed to send a review (a protocol so tests can play GitHub).
protocol ReviewGateway {
    @discardableResult
    func createReview(_ pr: PRRef, commitId: String, event: String, body: String, comments: [GitHubAPI.ReviewCommentInput]) async throws -> Int
    func createFileComment(_ pr: PRRef, commitId: String, path: String, body: String) async throws -> Int
    @discardableResult
    func createIssueComment(_ pr: PRRef, body: String) async throws -> Int
    func reviewComments(_ pr: PRRef) async throws -> [GHReviewComment]
    func issueCommentBodies(_ pr: PRRef) async throws -> [String]
    /// Paths GitHub itself lists as changed (it stops at 3000 files).
    func changedPaths(_ pr: PRRef) async throws -> Set<String>
}
extension GitHubAPI: ReviewGateway {}

/// Where a comment ended up on GitHub.
enum CommentDelivery: String, Codable { case line, file, conversation }

/// Sends drafts to GitHub without running into its limits (80 writes a minute, 500 an hour, less for some endpoints).
///
/// Every outcome is stored right away, so a stopped or failed run continues where it ended. Comments GitHub can't place in
/// its diff go to the PR conversation, one comment per distinct text.
@MainActor
final class ReviewSender {
    enum WaitReason { case rateLimit, noAnswer }
    struct Progress: Equatable {
        var done = 0
        var total = 0
        var text = ""
        /// GitHub asked to wait; sending continues by itself then.
        var waitingUntil: Date?
        var waitingFor = WaitReason.rateLimit
    }
    struct Outcome: Equatable {
        var line = 0, file = 0, conversation = 0
        var total: Int { line + file + conversation }
    }
    /// Replaced in tests, so they don't really wait.
    struct Clock {
        var now: () -> Date = { Date() }
        var sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    }

    static let batchSize = 50
    /// GitHub needs much longer for a comment in a PR with thousands of files.
    static let oversizedBatchSize = 10
    static let maxUnanswered = 4
    static let probes = 8
    static let hourlyWrites = 450
    static let maxWaits = 6

    private let github: ReviewGateway
    private let pr: PRRef
    private let head: String
    /// Whether the PR has more files than GitHub lists.
    private let oversized: Bool
    private let isInDiff: (DraftComment) -> Bool
    private let isStartInDiff: (DraftComment) -> Bool
    /// The current version of a draft; nil when it was deleted or sent in the meantime.
    private let draft: (UUID) -> DraftComment?
    private let update: (UUID, (inout DraftComment) -> Void) -> Void
    private let report: (Progress) -> Void
    private let clock: Clock

    private var progress = Progress() { didSet { if progress != oldValue { report(progress) } } }
    private var outcome = Outcome()
    private var writes: [Date] = []
    private var pause: TimeInterval = 1.2

    init(github: ReviewGateway, pr: PRRef, head: String, oversized: Bool, clock: Clock = Clock(),
         isInDiff: @escaping (DraftComment) -> Bool, isStartInDiff: @escaping (DraftComment) -> Bool,
         draft: @escaping (UUID) -> DraftComment?, update: @escaping (UUID, (inout DraftComment) -> Void) -> Void,
         report: @escaping (Progress) -> Void) {
        self.github = github; self.pr = pr; self.head = head; self.oversized = oversized; self.clock = clock
        self.isInDiff = isInDiff; self.isStartInDiff = isStartInDiff
        self.draft = draft; self.update = update; self.report = report
    }

    /// - Parameter conversationOnly: don't try lines and files any more, send the rest to the PR conversation.
    func send(_ ids: [UUID], event: String, body: String, conversationOnly: Bool = false) async throws -> Outcome {
        progress = Progress(total: ids.count, text: "Kontroluji, co už na GitHubu je…")
        try await skipAlreadySent(ids)
        if conversationOnly { refuse(ids.filter { open($0) != nil }, "Posláno do konverzace na přání") }
        else if oversized { try await refuseUnlistedFiles(ids) }

        progress.text = "Odesílám komentáře k řádkům…"
        try await sendLines(ids.filter { id in open(id).map { !isRefused($0) && isInDiff($0) } ?? false })

        progress.text = "Odesílám komentáře k souborům…"
        for id in ids {
            guard let c = open(id), !isRefused(c), !isInDiff(c) else { continue }
            let quoted = c.lineText.isEmpty ? "" : "\n```\n\(c.lineText)\n```\n"
            let text = "**Řádek \(c.line)** (mimo diff)\(quoted)\n\(c.body)"
            do {
                let gid = try await writeOnce {
                    try await self.github.createFileComment(self.pr, commitId: self.head, path: c.path, body: text)
                } arrived: {
                    try await self.read { try await self.github.reviewComments(self.pr) }
                        .contains { $0.path == c.path && Self.trim($0.body) == Self.trim(text) }
                }
                delivered([id], .file, githubId: gid)
            } catch let e as GitHubError where e.isPlacementError { refuse([id], e.message) }
        }

        progress.text = "Odesílám zbylé komentáře do konverzace PR…"
        for group in Self.conversationComments(for: ids.compactMap(open).filter(isRefused)) {
            _ = try await writeOnce {
                try await self.github.createIssueComment(self.pr, body: group.body)
            } arrived: {
                try await self.read { try await self.github.issueCommentBodies(self.pr) }.contains { Self.trim($0) == Self.trim(group.body) }
            }
            delivered(group.comments.map(\.id), .conversation)
        }

        // Last, so that a run that failed half way does not post the verdict twice.
        if event != "COMMENT" || !body.isEmpty {
            progress.text = "Odesílám souhrn review…"
            do {
                try await write { try await self.github.createReview(self.pr, commitId: self.head, event: event, body: body, comments: []) }
            } catch where Self.isNoAnswer(error) {
                throw GitHubError(status: 0, message: "Komentáře jsou odeslané, ale u souhrnu GitHub neodpověděl. Podívej se na PR, jestli tam je, a případně ho pošli znovu.")
            }
        }
        return outcome
    }

    // MARK: Before sending

    private func open(_ id: UUID) -> DraftComment? { draft(id).flatMap { $0.status == .draft ? $0 : nil } }
    private func isRefused(_ c: DraftComment) -> Bool { c.refusedAtHead == head }

    /// A request can succeed although its answer got lost (timeout, closed app): don't post such comments again.
    private func skipAlreadySent(_ ids: [UUID]) async throws {
        try await markPostedLines(ids)
        let refused = ids.compactMap(open).filter(isRefused)
        guard !refused.isEmpty else { return }
        let bodies = Set(try await read { try await self.github.issueCommentBodies(self.pr) }.map(Self.trim))
        for g in Self.conversationComments(for: refused) where bodies.contains(Self.trim(g.body)) {
            delivered(g.comments.map(\.id), .conversation)
        }
    }

    private static func trim(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func markPostedLines(_ ids: [UUID]) async throws {
        struct Place: Hashable { var path: String; var line: Int; var side: String; var body: String }
        let onLines = Set(try await read { try await self.github.reviewComments(self.pr) }.compactMap { c in
            (c.line ?? c.original_line).map { Place(path: c.path, line: $0, side: c.side ?? "RIGHT", body: Self.trim(c.body)) }
        })
        delivered(ids.filter { id in
            open(id).map { onLines.contains(Place(path: $0.path, line: $0.line, side: $0.side.rawValue, body: Self.trim($0.body))) } ?? false
        }, .line)
    }

    /// Comments in files GitHub does not even list would only be refused one by one.
    private func refuseUnlistedFiles(_ ids: [UUID]) async throws {
        progress.text = "Zjišťuji, které soubory GitHub v PR zobrazuje…"
        let listed = try await read { try await self.github.changedPaths(self.pr) }
        guard !listed.isEmpty else { return }
        refuse(ids.filter { id in open(id).map { !listed.contains($0.path) } ?? false },
               "GitHub v tomto PR soubor nezobrazuje (limit 3 000 souborů)")
    }

    // MARK: Line comments

    private enum Answer { case accepted, refused(String), noAnswer }

    /// Sends comments in batches. A refused batch is halved until the culprits are found – unless a few samples from the
    /// whole list show that this PR takes no line comments at all. A batch GitHub does not manage in time gets smaller.
    private func sendLines(_ all: [UUID]) async throws {
        var queue = [all]
        var size = oversized ? Self.oversizedBatchSize : Self.batchSize
        var probed = false
        var unanswered = 0
        while var batch = queue.popLast() {
            batch = batch.filter { id in open(id).map { !isRefused($0) } ?? false }
            if batch.count > size {
                queue.append(Array(batch[size...]))
                batch = Array(batch[..<size])
            }
            guard !batch.isEmpty else { continue }
            switch try await post(batch) {
            case .accepted:
                unanswered = 0
            case .refused(let message) where batch.count == 1:
                unanswered = 0
                refuse(batch, message)
            case .refused(let message):
                unanswered = 0
                if outcome.line == 0, !probed {
                    probed = true
                    if try await refusesEverything(all) { refuse(all.filter { open($0) != nil }, message); return }
                }
                let mid = batch.count / 2
                queue.append(Array(batch[mid...]))
                queue.append(Array(batch[..<mid]))
            case .noAnswer:
                unanswered = batch.count == 1 ? unanswered + 1 : 0
                guard unanswered < Self.maxUnanswered else { throw LinesUnanswered() }
                queue.append(batch)
                size = max(1, min(size, batch.count) / 2)
                try await checkAfterNoAnswer(attempt: unanswered, ids: batch)
            }
        }
    }

    /// Sends the comments as one review.
    private func post(_ ids: [UUID]) async throws -> Answer {
        let input = ids.compactMap(open).map {
            GitHubAPI.ReviewCommentInput(path: $0.path, line: $0.line, side: $0.side, startLine: isStartInDiff($0) ? $0.startLine : nil, body: $0.body)
        }
        do {
            try await write { try await self.github.createReview(self.pr, commitId: self.head, event: "COMMENT", body: "", comments: input) }
            delivered(ids, .line)
            return .accepted
        } catch let e as GitHubError where e.isPlacementError { return .refused(e.message) } catch where Self.isNoAnswer(error) { return .noAnswer }
    }

    /// Tries comments in a few files spread over the whole list.
    private func refusesEverything(_ all: [UUID]) async throws -> Bool {
        var seen = Set<String>()
        let perFile = all.compactMap(open).filter { !isRefused($0) && seen.insert($0.path).inserted }.map(\.id)
        guard perFile.count >= Self.probes else { return false }     // halving is cheap enough
        let text = progress.text
        progress.text = "GitHub dávku odmítl, zkouším vzorek z různých souborů…"
        defer { progress.text = text }
        for i in 0..<Self.probes {
            let id = perFile[i * perFile.count / Self.probes]
            switch try await post([id]) {
            case .accepted: return false
            case .refused(let reason): refuse([id], reason)
            case .noAnswer:
                try await checkAfterNoAnswer(attempt: 1, ids: [id])
                return false
            }
        }
        return true
    }

    // MARK: No answer

    /// GitHub keeps giving up on single line comments; the user may send the rest to the PR conversation instead.
    struct LinesUnanswered: LocalizedError {
        var errorDescription: String? {
            "GitHub u tohoto PR nestíhá zpracovat ani jednotlivé komentáře k řádkům. Zkus to později, nebo pošli zbytek do konverzace PR."
        }
    }

    /// GitHub cuts requests off after 10 seconds (502 “Server Error”). The request may have been carried out all the same.
    static func isNoAnswer(_ error: Error) -> Bool {
        if let e = error as? GitHubError { return [500, 502, 503, 504].contains(e.status) }
        if let e = error as? URLError { return [.timedOut, .networkConnectionLost].contains(e.code) }
        return false
    }

    private func checkAfterNoAnswer(attempt: Int, ids: [UUID]) async throws {
        try await wait(10 * pow(2, Double(max(attempt, 1) - 1)), .noAnswer)
        try await markPostedLines(ids)
    }

    /// A single write that is repeated when GitHub did not answer, unless `arrived` finds it there.
    private func writeOnce<T>(_ request: () async throws -> T, arrived: () async throws -> Bool) async throws -> T? {
        var attempt = 0
        while true {
            do { return try await write(request) } catch where Self.isNoAnswer(error) {
                attempt += 1
                guard attempt < Self.maxUnanswered else { throw error }
                try await wait(10 * pow(2, Double(attempt - 1)), .noAnswer)
                if try await arrived() { return nil }
            }
        }
    }

    // MARK: Bookkeeping

    private func delivered(_ ids: [UUID], _ how: CommentDelivery, githubId: Int? = nil) {
        for id in ids {
            update(id) { c in
                c.status = .posted; c.delivery = how
                if let githubId { c.githubId = githubId }
            }
        }
        switch how {
        case .line: outcome.line += ids.count
        case .file: outcome.file += ids.count
        case .conversation: outcome.conversation += ids.count
        }
        progress.done += ids.count
    }

    private func refuse(_ ids: [UUID], _ reason: String) {
        for id in ids { update(id) { $0.refusedAtHead = head; $0.refusalReason = reason } }
    }

    // MARK: Limits

    /// Runs one write: spaced from the previous ones, and repeated after a wait when GitHub says it is too much.
    @discardableResult
    private func write<T>(_ request: () async throws -> T) async throws -> T {
        try await retrying {
            let now = clock.now()
            writes.removeAll { now.timeIntervalSince($0) >= 3600 }
            if writes.count >= Self.hourlyWrites {
                try await wait(3600 - now.timeIntervalSince(writes[0]), .rateLimit)
            } else if let last = writes.last, now.timeIntervalSince(last) < pause {
                try await clock.sleep(pause - now.timeIntervalSince(last))
            }
            try Task.checkCancellation()
            writes.append(clock.now())
            return try await request()
        }
    }

    /// Reading is safe to repeat right away when GitHub did not answer.
    private func read<T>(_ request: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do { return try await retrying(request) } catch where Self.isNoAnswer(error) {
                attempt += 1
                guard attempt < Self.maxUnanswered else { throw error }
                try await clock.sleep(5 * Double(attempt))
            }
        }
    }

    /// Repeats a request GitHub turned down as one too many, after the wait it asks for.
    private func retrying<T>(_ request: () async throws -> T) async throws -> T {
        var waits = 0
        while true {
            try Task.checkCancellation()
            do { return try await request() } catch let e as GitHubError where e.isRateLimit {
                waits += 1
                guard waits <= Self.maxWaits else { throw e }
                pause = min(pause * 2, 10)
                // At least a minute when GitHub does not say, then longer and longer.
                try await wait(max(e.retryAfter ?? 0, 60 * pow(2, Double(waits - 1))) + 1, .rateLimit)
            }
        }
    }

    private func wait(_ seconds: TimeInterval, _ reason: WaitReason) async throws {
        progress.waitingFor = reason
        progress.waitingUntil = clock.now().addingTimeInterval(seconds)
        defer { progress.waitingUntil = nil }
        try await clock.sleep(seconds)
    }

    // MARK: PR conversation

    /// GitHub takes 65 536 characters per comment.
    static let maxBody = 60_000

    /// One PR comment per distinct comment text: the text once, then every place it applies to.
    static func conversationComments(for comments: [DraftComment]) -> [(body: String, comments: [DraftComment])] {
        var order: [String] = []
        var groups: [String: [DraftComment]] = [:]
        for c in comments {
            let key = c.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(c)
        }
        return order.flatMap { key -> [(body: String, comments: [DraftComment])] in
            var out: [(body: String, comments: [DraftComment])] = []
            for c in groups[key]! {
                let range = c.startLine.map { $0 < c.line ? "\($0)-\(c.line)" : "\(c.line)" } ?? "\(c.line)"
                let place = "\n- `\(c.path):\(range)`"
                if let last = out.indices.last, out[last].body.count + place.count <= maxBody {
                    out[last].body += place; out[last].comments.append(c)
                } else {
                    out.append(("\(key)\n\(place)", [c]))
                }
            }
            return out
        }
    }
}
