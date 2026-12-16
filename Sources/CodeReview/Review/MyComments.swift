import Foundation

/// The user's comments with the same text. A bulk comment is one text on hundreds of places, so this is how it is found and fixed.
struct CommentGroup: Identifiable, Equatable {
    var id: String { text }
    var text: String
    var comments: [DraftComment]

    /// Groups in the order the texts were written, places by file and line. `keeping` stays listed even if it no longer
    /// matches the search (e.g. right after its typo was fixed).
    static func groups(of comments: [DraftComment], _ status: CommentStatus = .draft, matching query: String = "", keeping: CommentSelection? = nil) -> [CommentGroup] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var order: [String] = []
        var byText: [String: [DraftComment]] = [:]
        for c in comments where c.status == status {
            let kept = keeping == .text(c.body) || keeping == .place(c.id)
            guard q.isEmpty || kept || c.body.localizedStandardContains(q) || c.path.localizedStandardContains(q) else { continue }
            if byText[c.body] == nil { order.append(c.body) }
            byText[c.body, default: []].append(c)
        }
        return order.map { t in
            CommentGroup(text: t, comments: byText[t]!.sorted { ($0.path, $0.line) < ($1.path, $1.line) })
        }
    }
}

/// What is open in the list of the user's comments: a text with all its places, or one place.
enum CommentSelection: Hashable {
    case text(String)
    case place(UUID)

    /// A text on a single place has one row in the list, so the place is selected as that text.
    func listed(in comments: [DraftComment]) -> CommentSelection {
        guard case .place(let id) = self, let c = comments.first(where: { $0.id == id }) else { return self }
        return comments.filter { $0.body == c.body }.count == 1 ? .text(c.body) : self
    }
}

/// Opens the list of the user's comments.
struct MyCommentsRequest: Identifiable {
    let id = UUID()
    var status: CommentStatus
    var selection: CommentSelection?
}

extension ReviewSession {
    /// Opens the list at a comment, or at the unsent ones (the sent ones when everything is sent).
    func showMyComments(_ c: DraftComment? = nil) {
        commentsRequest = MyCommentsRequest(status: c?.status ?? (drafts.isEmpty ? .posted : .draft), selection: c.map { .place($0.id) })
    }

    /// Comments that can only be changed together: places listed under one comment in the PR conversation.
    func sharingComment(with c: DraftComment) -> [DraftComment] {
        guard c.status == .posted, c.delivery == .conversation else { return [c] }
        return [c] + state.comments.filter { $0.status == .posted && $0.delivery == .conversation && $0.body == c.body && $0.id != c.id }
    }

    var drafts: [DraftComment] { state.comments.filter { $0.status == .draft } }

    /// Rewrites unsent comments; what is already on GitHub stays as it was sent.
    func updateDrafts(_ ids: Set<UUID>, body: String) {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        for i in state.comments.indices where ids.contains(state.comments[i].id) && state.comments[i].status == .draft {
            state.comments[i].body = text
        }
        persist()
        recomputeVisible()
    }

    func deleteDrafts(_ ids: Set<UUID>) {
        guard !isSending else { return }
        state.comments.removeAll { ids.contains($0.id) && $0.status == .draft }
        persist()
        recomputeVisible()
    }
}
