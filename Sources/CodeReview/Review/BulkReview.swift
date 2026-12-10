import Foundation
import Observation

/// Czech plural: 1 → one, 2–4 → few, otherwise many.
func czPlural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    n == 1 ? one : (2...4).contains(n) ? few : many
}

/// State of the bulk-review sheet: AI findings sorted into groups, one shared comment per group.
@MainActor
@Observable
final class BulkReviewModel: Identifiable {
    nonisolated let id = UUID()
    /// Chat message the findings came from (groups and comments are saved back into it).
    let messageId: UUID?
    private(set) var groups: [FindingGroup] = []
    /// Findings that will get their group's comment.
    var selected: Set<UUID>
    /// Findings that already got a comment from this sheet.
    private(set) var applied: Set<UUID> = []
    /// Group shown in the detail pane.
    var currentGroupId: UUID?
    var grouping = false
    var groupingError: String?
    var triedAutoGrouping = false
    private var newGroupCounter = 0

    init(findings: [Finding], messageId: UUID? = nil) {
        self.messageId = messageId
        selected = Set(findings.map(\.id))
        groups = FindingGroup.make(findings)
        currentGroupId = groups.first?.id
    }

    var findings: [Finding] { groups.flatMap(\.findings) }
    var currentGroup: FindingGroup? { groups.first { $0.id == currentGroupId } }

    func selectedFindings(in g: FindingGroup) -> [Finding] { g.findings.filter { selected.contains($0.id) } }
    func hasComment(_ g: FindingGroup) -> Bool { !g.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    func isApplied(_ g: FindingGroup) -> Bool { g.findings.allSatisfy { applied.contains($0.id) } }

    /// Groups that can be commented right now: something selected and a comment written.
    var readyGroups: [FindingGroup] { groups.filter { !selectedFindings(in: $0).isEmpty && hasComment($0) } }
    /// Groups with selected findings that still lack a comment.
    var pendingGroups: [FindingGroup] { groups.filter { !selectedFindings(in: $0).isEmpty && !hasComment($0) } }

    /// Claude sometimes returns findings without groups (older answers, resumed conversations) – then they all sit in
    /// the single “Ostatní” group.
    var needsGrouping: Bool {
        !triedAutoGrouping && findings.count > 1 && groups.count == 1 && groups[0].title == FindingGroup.uncategorized
    }

    // MARK: Editing

    func setComment(_ text: String, for id: UUID) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].comment = text
    }

    func rename(_ id: UUID, to title: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].title = title
    }

    /// Selects/deselects a whole group. Findings that were already commented stay out unless nothing else is left.
    func setSelected(_ on: Bool, group id: UUID) {
        guard let g = groups.first(where: { $0.id == id }) else { return }
        let ids = g.findings.map(\.id)
        if on {
            let fresh = ids.filter { !applied.contains($0) }
            selected.formUnion(fresh.isEmpty ? ids : fresh)
        } else {
            selected.subtract(ids)
        }
    }

    func isFullySelected(_ g: FindingGroup) -> Bool {
        let fresh = g.findings.filter { !applied.contains($0.id) }
        return !fresh.isEmpty && fresh.allSatisfy { selected.contains($0.id) }
    }

    /// Moves a finding into another group, or into a new group of its own when `target` is nil.
    func move(_ findingId: UUID, to target: UUID?) {
        guard let from = groups.firstIndex(where: { $0.findings.contains { $0.id == findingId } }),
              let f = groups[from].findings.first(where: { $0.id == findingId }),
              groups[from].id != target else { return }
        if let target {
            guard let to = groups.firstIndex(where: { $0.id == target }) else { return }
            groups[to].findings.append(f)
        } else {
            guard groups[from].findings.count > 1 else { return }
            newGroupCounter += 1
            let comment = (f.suggestedComment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            groups.insert(FindingGroup(title: "Nová skupina \(newGroupCounter)", comment: comment, findings: [f]), at: from + 1)
        }
        groups[from].findings.removeAll { $0.id == findingId }
        dropEmptyGroups(fallback: target)
    }

    /// Appends all findings of `source` to `target`; the target keeps its comment (or inherits the source's if it has none).
    func merge(_ source: UUID, into target: UUID) {
        guard source != target, let s = groups.firstIndex(where: { $0.id == source }),
              let t = groups.firstIndex(where: { $0.id == target }) else { return }
        groups[t].findings += groups[s].findings
        if !hasComment(groups[t]) { groups[t].comment = groups[s].comment }
        groups[s].findings = []
        dropEmptyGroups(fallback: target)
    }

    private func dropEmptyGroups(fallback: UUID?) {
        groups.removeAll { $0.findings.isEmpty }
        if currentGroup == nil { currentGroupId = groups.first { $0.id == fallback }?.id ?? groups.first?.id }
    }

    // MARK: Grouping by Claude

    /// Replaces the groups with Claude's grouping of `findings` (the list that was sent to it).
    func apply(_ grouping: [ClaudeAgent.Grouping], to findings: [Finding]) {
        var out: [FindingGroup] = []
        for g in grouping {
            let members = g.indices.filter { findings.indices.contains($0) }.map { findings[$0] }
            guard !members.isEmpty else { continue }
            let title = g.category.trimmingCharacters(in: .whitespacesAndNewlines)
            // A lone finding keeps the comment written for exactly that place; a real group needs the shared one.
            let own = members.count == 1 ? (members[0].suggestedComment ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let shared = g.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            let comment = !own.isEmpty ? own : !shared.isEmpty ? shared : FindingGroup.defaultComment(for: members)
            out.append(FindingGroup(title: title.isEmpty ? FindingGroup.uncategorized : title, comment: comment, findings: members))
        }
        guard !out.isEmpty else { return }
        groups = out
        currentGroupId = groups.first?.id
    }

    // MARK: Result

    /// Confirmation shown in the sheet after comments were added (the sheet stays open).
    var lastResult: String?

    /// After a group got its comments: the next group that still has selected places, else stay.
    func advanceAfterApplying(from id: UUID) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        let order = groups[(i + 1)...] + groups[..<i]
        if let next = order.first(where: { !selectedFindings(in: $0).isEmpty }) { currentGroupId = next.id }
    }

    func markApplied(_ findings: [Finding]) {
        let ids = findings.map(\.id)
        applied.formUnion(ids)
        selected.subtract(ids)
    }

    /// Findings carrying the current groups and comments – the form stored in the chat message.
    func exportFindings() -> [Finding] {
        groups.flatMap { g in
            g.findings.map { f in
                var f = f
                let title = g.title.trimmingCharacters(in: .whitespacesAndNewlines)
                f.category = title.isEmpty || title == FindingGroup.uncategorized ? nil : title
                f.groupComment = hasComment(g) ? g.comment : nil
                return f
            }
        }
    }
}
