import Foundation

/// The GitHub calls needed to rewrite comments that were already sent.
protocol SentCommentGateway {
    func currentUser() async throws -> String
    func reviewComments(_ pr: PRRef) async throws -> [GHReviewComment]
    func issueComments(_ pr: PRRef) async throws -> [GHIssueComment]
    func updateReviewComment(_ pr: PRRef, id: Int, body: String) async throws
    func updateIssueComment(_ pr: PRRef, id: Int, body: String) async throws
}
extension GitHubAPI: SentCommentGateway {}

/// Rewrites the text of sent comments on GitHub. A comment is only touched when it still has exactly the text we sent, so
/// edits made on GitHub are never overwritten; the others are reported as not found.
@MainActor
final class SentCommentEditor {
    struct Outcome: Equatable {
        /// Places with the new text.
        var edited = 0
        /// Places whose comment is not on GitHub with the text we know (deleted or changed there).
        var missing = 0
    }

    private struct Change {
        enum Kind { case review, conversation }
        var kind: Kind
        var id: Int
        var body: String
        /// The comment has the new text already (an earlier run was interrupted).
        var done: Bool
        var places: [UUID]
        var delivery: CommentDelivery
    }

    private let github: SentCommentGateway
    private let pr: PRRef
    private let pacer: GitHubPacer
    private let update: (UUID, (inout DraftComment) -> Void) -> Void
    private let report: (ReviewSender.Progress) -> Void
    private var progress = ReviewSender.Progress() { didSet { if progress != oldValue { report(progress) } } }

    init(github: SentCommentGateway, pr: PRRef, clock: GitHubPacer.Clock = .init(),
         update: @escaping (UUID, (inout DraftComment) -> Void) -> Void, report: @escaping (ReviewSender.Progress) -> Void) {
        self.github = github; self.pr = pr; self.update = update; self.report = report
        pacer = GitHubPacer(clock: clock)
        pacer.onWait = { [unowned self] until, reason in
            if until != nil { progress.waitingFor = reason }
            progress.waitingUntil = until
        }
    }

    /// Every changed comment is stored right away: after a stop or an error the rest still has the old text.
    func edit(_ comments: [DraftComment], to text: String) async throws -> Outcome {
        progress = .init(total: comments.count, text: "Hledám komentáře na GitHubu…")
        let me = try await pacer.read { try await self.github.currentUser() }.lowercased()
        let onCode = try await pacer.read { try await self.github.reviewComments(self.pr) }
            .filter { $0.user?.login.lowercased() == me && $0.in_reply_to_id == nil }
        let inConversation = try await pacer.read { try await self.github.issueComments(self.pr) }
            .filter { $0.user?.login.lowercased() == me }

        let changes = Self.changes(for: comments, to: text, onCode: onCode, inConversation: inConversation)
        progress.text = "Opravuji komentáře na GitHubu…"
        var outcome = Outcome()
        for change in changes {
            if !change.done {
                do {
                    // The same edit twice does no harm, so it is simply repeated when GitHub did not answer.
                    _ = try await pacer.writeOnce {
                        switch change.kind {
                        case .review: try await self.github.updateReviewComment(self.pr, id: change.id, body: change.body)
                        case .conversation: try await self.github.updateIssueComment(self.pr, id: change.id, body: change.body)
                        }
                    } arrived: { false }
                } catch let e as GitHubError where e.status == 404 { continue }     // deleted in the meantime
            }
            for id in change.places {
                update(id) { $0.body = text; $0.githubId = change.id; $0.delivery = change.delivery }
            }
            outcome.edited += change.places.count
            progress.done += change.places.count
        }
        outcome.missing = comments.count - outcome.edited
        return outcome
    }

    // MARK: Finding the comments

    private static func changes(for comments: [DraftComment], to text: String, onCode: [GHReviewComment],
                                inConversation: [GHIssueComment]) -> [Change] {
        var out: [Change] = []
        var index: [String: Int] = [:]          // "kind id" → position in `out`
        func add(_ c: DraftComment, _ kind: Change.Kind, _ id: Int, _ body: String, done: Bool, _ delivery: CommentDelivery) {
            let key = "\(kind) \(id)"
            if let i = index[key] { out[i].places.append(c.id); return }
            index[key] = out.count
            out.append(Change(kind: kind, id: id, body: body, done: done, places: [c.id], delivery: delivery))
        }
        let byPath = Dictionary(grouping: onCode, by: \.path)
        let conversation = inConversation.map { (id: $0.id, body: normalized($0.body ?? "")) }

        for c in comments {
            if c.delivery != .conversation, let hit = onCodeMatch(c, to: text, in: byPath[c.path] ?? []) {
                add(c, .review, hit.id, hit.body, done: hit.done, hit.delivery)
            } else if c.delivery == .conversation || c.delivery == nil, let hit = conversationMatch(c, to: text, in: conversation) {
                add(c, .conversation, hit.id, hit.body, done: hit.done, .conversation)
            }
        }
        return out
    }

    private static func normalized(_ s: String) -> String { ReviewSender.trim(s) }

    private static func onCodeMatch(_ c: DraftComment, to text: String, in candidates: [GHReviewComment])
        -> (id: Int, body: String, done: Bool, delivery: CommentDelivery)? {
        // `line` moves with new commits, so it can point at the place of another comment; `original_line` stays.
        let onLine = candidates.filter {
            ($0.original_line ?? $0.line) == c.line && ($0.side ?? "RIGHT") == c.side.rawValue || $0.id == c.githubId
        }
        let onFile = candidates.filter { ($0.line == nil && $0.original_line == nil) || $0.id == c.githubId }
        // The old text first: the new one may be on the same line already, as another comment.
        for (wanted, done) in [(c.body, false), (text, true)] {
            if let hit = onLine.first(where: { normalized($0.body) == normalized(wanted) }) { return (hit.id, text, done, .line) }
            let file = normalized(ReviewSender.fileComment(c, body: wanted))
            if let hit = onFile.first(where: { normalized($0.body) == file }) {
                return (hit.id, ReviewSender.fileComment(c, body: text), done, .file)
            }
        }
        return nil
    }

    /// A conversation comment is the text followed by the list of its places; only the text is replaced.
    private static func conversationMatch(_ c: DraftComment, to text: String, in comments: [(id: Int, body: String)])
        -> (id: Int, body: String, done: Bool)? {
        let place = ReviewSender.place(c)
        for (wanted, done) in [(c.body, false), (text, true)] {
            let start = normalized(wanted) + "\n\n- `"
            for g in comments where g.body.hasPrefix(start) {
                let places = g.body.dropFirst(normalized(wanted).count)
                if places.split(separator: "\n").contains(Substring(place)) { return (g.id, text + places, done) }
            }
        }
        return nil
    }
}
