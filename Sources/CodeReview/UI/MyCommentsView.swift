import AppKit
import SwiftUI

/// The user's comments, unsent or on GitHub: search on the left, the selected one with its code and an editor on the right.
/// Shown as its own sheet, or inside the submit sheet (a sheet on top of a sheet is unreliable on macOS).
struct MyCommentsView: View {
    var session: ReviewSession
    var closeTitle = "Zavřít"
    /// Leaves the list.
    var close: () -> Void
    /// Closes the whole sheet, to show a place in the diff.
    var closeAll: () -> Void

    @State private var status: CommentStatus
    @State private var selection: CommentSelection?
    @State private var expanded: Set<String> = []
    @State private var query = ""
    @State private var text = ""
    /// What the user wanted to do while there were unsaved changes.
    @State private var pending: (() -> Void)?
    @State private var askToSave = false
    @State private var confirmDelete = false
    /// What is being saved to GitHub; once it is there, the new text becomes the selected one.
    @State private var saving: (old: String, new: String, everywhere: Bool)?
    @FocusState private var editorFocused: Bool
    @State private var hostSize = NSApp.mainWindow?.frame.size ?? CGSize(width: 1300, height: 900)

    init(session: ReviewSession, status: CommentStatus = .draft, selection: CommentSelection? = nil, closeTitle: String = "Zavřít",
         close: @escaping () -> Void, closeAll: @escaping () -> Void) {
        self.session = session; self.closeTitle = closeTitle; self.close = close; self.closeAll = closeAll
        let comments = session.state.comments.filter { $0.status == status }
        let first = selection?.listed(in: comments) ?? comments.first.map { .text($0.body) }
        _status = State(initialValue: status)
        _selection = State(initialValue: first)
        if case .place(let id) = first, let c = comments.first(where: { $0.id == id }) {
            _text = State(initialValue: c.body)
            _expanded = State(initialValue: [c.body])
        } else if case .text(let t) = first {
            _text = State(initialValue: t)
        }
    }

    private var comments: [DraftComment] { session.state.comments.filter { $0.status == status } }
    /// Saving goes straight to GitHub.
    private var isSent: Bool { status == .posted }
    private var isLocked: Bool { isSent ? session.isBusyOnGitHub : session.isSending }

    var body: some View {
        let comments = comments
        VStack(spacing: 0) {
            header(comments)
            Divider()
            HStack(spacing: 0) {
                list(CommentGroup.groups(of: comments, status, matching: query, keeping: selection)).frame(width: 380)
                Divider()
                detail(comments).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: min(1180, max(940, hostSize.width - 80)), height: min(780, max(560, hostSize.height - 110)))
        .onChange(of: session.isEditingSent) { _, editing in if !editing { finishSaving() } }
        .confirmationDialog(isSent ? "Uložit změny na GitHub?" : "Uložit změny v komentáři?", isPresented: $askToSave) {
            let (here, same) = targets(comments)
            if same.count > here.count { Button("Uložit na všech \(same.count) místech") { save(same); proceed() } }
            Button(same.count > here.count ? hereTitle(here) : "Uložit") { save(here); proceed() }
            Button("Zahodit změny", role: .destructive) { proceed() }
            Button("Pokračovat v úpravách", role: .cancel) { pending = nil }
        }
    }

    // MARK: Header and list

    private func header(_ comments: [DraftComment]) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Moje komentáře").font(.headline)
                let texts = Set(comments.map(\.body)).count
                Text("\(comments.count) \(czPlural(comments.count, "komentář", "komentáře", "komentářů")), \(texts) \(czPlural(texts, "různý text", "různé texty", "různých textů")) · stejný text na více místech je v seznamu jen jednou")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: Binding(get: { status }, set: { new in leave { status = new; open(self.comments.first.map { .text($0.body) }) } })) {
                Text("Neodeslané (\(session.draftCount))").tag(CommentStatus.draft)
                Text("Odeslané (\(session.state.comments.count - session.draftCount))").tag(CommentStatus.posted)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Button(closeTitle) { leave(close) }.keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    private func list(_ groups: [CommentGroup]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Hledat v textu komentáře nebo cestě", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Smazat hledání")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .padding(8)
            if groups.isEmpty {
                ContentUnavailableView(query.isEmpty ? (isSent ? "Žádné odeslané komentáře" : "Žádné neodeslané komentáře") : "Nic nenalezeno", systemImage: "text.bubble")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    // Flat rows: places inside a DisclosureGroup did not show the selection they were opened with.
                    List(selection: Binding(get: { selection }, set: { select($0) })) {
                        ForEach(rows(groups)) { r in
                            if let c = r.place {
                                Text("\((c.path as NSString).lastPathComponent):\(String(c.line))")
                                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(c.path)
                                    .padding(.leading, 26)
                            } else { groupRow(r.group) }
                        }
                    }
                    .task { if let selection { proxy.scrollTo(selection, anchor: .center) } }
                    .onChange(of: selection) { _, new in if let new { proxy.scrollTo(new) } }
                }
            }
        }
    }

    private struct ListRow: Identifiable {
        var id: CommentSelection
        var group: CommentGroup
        var place: DraftComment?
    }

    private func rows(_ groups: [CommentGroup]) -> [ListRow] {
        groups.flatMap { g in
            [ListRow(id: .text(g.text), group: g)]
                + (g.comments.count > 1 && expanded.contains(g.text) ? g.comments.map { ListRow(id: .place($0.id), group: g, place: $0) } : [])
        }
    }

    private func groupRow(_ g: CommentGroup) -> some View {
        HStack(alignment: .top, spacing: 4) {
            let open = expanded.contains(g.text)
            Button {
                if open { expanded.remove(g.text) } else { expanded.insert(g.text) }
            } label: {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption).frame(width: 16, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .opacity(g.comments.count > 1 ? 1 : 0).disabled(g.comments.count == 1)
            .accessibilityLabel(open ? "Skrýt místa" : "Zobrazit místa")
            .help(open ? "Skrýt místa" : "Zobrazit všechna místa s tímto textem")
            VStack(alignment: .leading, spacing: 2) {
                Text(g.text).lineLimit(2)
                let c = g.comments[0]
                Text(g.comments.count == 1 ? "\((c.path as NSString).lastPathComponent):\(String(c.line))"
                     : "\(g.comments.count)× stejný text")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Detail

    /// Comments the selection stands for, and all that share its text.
    private func targets(_ comments: [DraftComment]) -> (here: [DraftComment], same: [DraftComment]) {
        switch selection {
        case .text(let t):
            let all = comments.filter { $0.body == t }.sorted { ($0.path, $0.line) < ($1.path, $1.line) }
            return (all, all)
        case .place(let id):
            guard let c = comments.first(where: { $0.id == id }) else { return ([], []) }
            return (session.sharingComment(with: c), comments.filter { $0.body == c.body })
        case nil: return ([], [])
        }
    }

    @ViewBuilder
    private func detail(_ comments: [DraftComment]) -> some View {
        let (here, same) = targets(comments)
        if let c = here.first {
            let edited = text != c.body
            let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment: .leading, spacing: 10) {
                CommentPlace(session: session, comment: c, others: here.count - 1)
                TextEditor(text: $text)
                    .font(.body)
                    .focused($editorFocused)
                    .frame(minHeight: 120, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .disabled(isLocked)
                if session.isSending {
                    Label("Review se právě odesílá, komentáře teď nejde měnit.", systemImage: "hourglass").font(.caption).foregroundStyle(.orange)
                } else if isSent, let p = session.editProgress {
                    editing(p)
                } else {
                    if isSent { sentNote(here, same) }
                    if here.count < same.count {
                        Text("Stejný text máš na \(same.count) místech. Můžeš ho opravit jen tady, nebo všude najednou.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if isSent, let r = session.editResult { Label(r, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green) }
                    if isSent, let e = session.editError { Text(e).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                }
                HStack {
                    Button("Ukázat v diffu") {
                        leave { session.reveal(path: c.path, line: c.line, side: c.side); closeAll() }
                    }
                    if !isSent {
                        Button(here.count > 1 ? "Smazat všech \(here.count)…" : "Smazat", role: .destructive) {
                            if here.count > 1 { confirmDelete = true } else { delete(here) }
                        }
                        .disabled(isLocked)
                        .confirmationDialog("Smazat tento komentář na \(here.count) místech?", isPresented: $confirmDelete) {
                            Button("Smazat \(here.count) komentářů", role: .destructive) { delete(here) }
                            Button("Zrušit", role: .cancel) {}
                        } message: { Text("Nejde to vrátit zpět.") }
                    }
                    Spacer()
                    // While saving, the counts change under the user's hands.
                    if !isLocked {
                        if edited { Button("Vrátit") { text = c.body } }
                        if same.count > here.count {
                            Button(hereTitle(here)) { save(here) }.disabled(!edited || empty)
                        }
                        Button((isSent ? "Opravit na GitHubu" : "Uložit") + (same.count > 1 ? " na všech \(same.count) místech" : "")) { save(same) }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(!edited || empty)
                    }
                }
            }
            .padding(14)
        } else {
            ContentUnavailableView("Vyber komentář vlevo", systemImage: "text.bubble")
        }
    }

    private func hereTitle(_ here: [DraftComment]) -> String {
        here.count > 1 ? "Jen v konverzaci PR (\(here.count) \(czPlural(here.count, "místo", "místa", "míst")))" : isSent ? "Opravit jen tady" : "Uložit jen tady"
    }

    /// Where the selected comments are on GitHub and how long a change of all of them takes.
    private func sentNote(_ here: [DraftComment], _ same: [DraftComment]) -> some View {
        let shared = here.filter { $0.delivery == .conversation }.count
        let onCode = same.filter { $0.delivery != .conversation }.count
        let seconds = Double(onCode) * 1.5
        var parts: [String] = []
        if shared == here.count, shared > 0 {
            parts.append("Je v konverzaci PR jako jeden komentář" + (shared > 1 ? " společný pro \(shared) \(czPlural(shared, "místo", "místa", "míst")), takže se mění najednou." : "."))
        } else if shared > 0 {
            parts.append("U kódu: \(here.count - shared), společně v konverzaci PR: \(shared).")
        }
        parts.append("Uložení změní text rovnou na GitHubu." + (seconds > 30 ? " Všech \(same.count) míst potrvá zhruba \(seconds < 90 ? "minutu" : "\(Int((seconds / 60).rounded(.up))) min")." : ""))
        return Text(parts.joined(separator: " ")).font(.caption).foregroundStyle(.secondary)
    }

    private func editing(_ p: ReviewSender.Progress) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: Double(p.done), total: Double(max(p.total, 1))) {
                Text(p.text).font(.callout)
            } currentValueLabel: {
                HStack(spacing: 4) {
                    Text("\(p.done) z \(p.total)").monospacedDigit()
                    if let until = p.waitingUntil {
                        Text(p.waitingFor == .rateLimit ? "· GitHub chce zpomalit, pokračuji za" : "· GitHub neodpověděl, zkusím to znovu za")
                        Text(timerInterval: Date()...max(until, Date().addingTimeInterval(1)), countsDown: true).monospacedDigit()
                    }
                }
            }
            Button("Zastavit") { session.stopEditing() }
        }
    }

    // MARK: Actions

    private var isEdited: Bool {
        guard let c = targets(comments).here.first else { return false }
        return text != c.body && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isLocked
    }

    /// Runs the action now, or after the user decided about unsaved changes.
    private func leave(_ action: @escaping () -> Void) {
        if isEdited { pending = action; askToSave = true } else { action() }
    }

    private func proceed() {
        let action = pending
        pending = nil
        action?()
    }

    private func select(_ new: CommentSelection?) {
        guard let new, new != selection else { return }
        leave { open(new) }
    }

    private func open(_ new: CommentSelection?) {
        selection = new
        saving = nil
        if !session.isEditingSent { session.editResult = nil; session.editError = nil }
        text = targets(comments).here.first?.body ?? ""
    }

    private func save(_ comments: [DraftComment]) {
        guard let old = comments.first?.body else { return }
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSent {
            saving = (old, new, comments.count == targets(self.comments).same.count)
            if expanded.contains(old) { expanded.insert(new) }
            session.editSent(Set(comments.map(\.id)), to: new)
            return
        }
        session.updateDrafts(Set(comments.map(\.id)), body: new)
        if expanded.contains(old) { expanded.insert(new) }
        if case .text = selection { selection = .text(new) } else { selection = selection?.listed(in: self.comments) }
        text = new
    }

    /// Follows the comment to its new text; after an error the rest with the old text stays open and can be saved again.
    private func finishSaving() {
        guard let (old, new, everywhere) = saving else { return }
        saving = nil
        if session.editError != nil, everywhere, comments.contains(where: { $0.body == old }) {
            selection = .text(old)
            text = new
            return
        }
        if targets(comments).here.isEmpty, comments.contains(where: { $0.body == new }) { selection = .text(new) }
        selection = selection?.listed(in: comments)
        if let c = targets(comments).here.first, c.body == new { text = new }
    }

    private func delete(_ comments: [DraftComment]) {
        let before = CommentGroup.groups(of: session.drafts, matching: query, keeping: selection).map(\.text)
        let body = comments.first?.body ?? ""
        session.deleteDrafts(Set(comments.map(\.id)))
        // Go on with the rest of the same text, otherwise with the next one in the list.
        let left = Set(session.drafts.map(\.body))
        let i = before.firstIndex(of: body) ?? 0
        open((before[i...] + before[..<i].reversed()).first { left.contains($0) }.map { .text($0) })
    }
}

/// Where the comment is. A view of its own, so that typing does not look the code up again.
private struct CommentPlace: View {
    var session: ReviewSession
    var comment: DraftComment
    var others: Int

    var body: some View {
        let c = comment
        VStack(alignment: .leading, spacing: 6) {
            Text(c.path + ":" + (c.startLine.map { "\($0)–\(c.line)" } ?? "\(c.line)"))
                .font(.caption.monospaced()).textSelection(.enabled).lineLimit(2).truncationMode(.head)
            if others > 0 {
                Text("a \(others) \(czPlural(others, "další místo", "další místa", "dalších míst")) se stejným textem (rozbal ho v seznamu)").font(.caption).foregroundStyle(.secondary)
            }
            let ex = session.excerpt(path: c.path, side: c.side, line: c.startLine ?? c.line, endLine: c.line, radius: 4)
            if ex.lines.isEmpty {
                if !c.lineText.isEmpty { Text(c.lineText).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(6) }
            } else {
                ScrollView(.vertical) { ExcerptView(lines: ex.lines) }.frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
