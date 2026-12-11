import SwiftUI

struct ExcerptLine: Identifiable {
    var id: Int
    var number: Int
    var kind: LineKind
    var text: String
    var highlighted: Bool
}

extension ReviewSession {
    /// Code around a finding: from the PR diff when possible, otherwise from the checked-out file.
    func excerpt(path: String, side: Side, line: Int, endLine: Int?, radius: Int = 4) -> (lines: [ExcerptLine], inDiff: Bool) {
        let end = max(endLine ?? line, line)
        if let f = fullFile(for: path), let loc = f.locate(line: line, side: side) {
            let h = f.hunks[loc.hunk]
            let lo = max(0, loc.line - radius), hi = min(h.lines.count - 1, loc.line + radius + (end - line))
            var out: [ExcerptLine] = []
            for i in lo...hi {
                let l = h.lines[i]
                let n = Int(l.kind == .deletion ? l.oldNumber : l.newNumber)
                let inRange = side == .left ? (l.kind != .addition && Int(l.oldNumber) >= line && Int(l.oldNumber) <= end)
                                            : (l.kind != .deletion && n >= line && n <= end)
                out.append(ExcerptLine(id: i, number: n, kind: l.kind, text: l.text, highlighted: inRange))
            }
            return (out, true)
        }
        let url = AppPaths.dir("worktrees", pr.owner, pr.repo).appendingPathComponent("pr-\(pr.number)").appendingPathComponent(path)
        guard side == .right, let content = try? String(contentsOf: url, encoding: .utf8) else { return ([], false) }
        let all = content.components(separatedBy: "\n")
        let lo = max(1, line - radius), hi = min(all.count, end + radius)
        guard lo <= hi else { return ([], false) }
        return ((lo...hi).map { ExcerptLine(id: $0, number: $0, kind: .context, text: all[$0 - 1], highlighted: $0 >= line && $0 <= end) }, false)
    }
}

struct ExcerptView: View {
    var lines: [ExcerptLine]
    @State private var visibleWidth: CGFloat = 0
    private static let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let charWidth = ("M" as NSString).size(withAttributes: [.font: font]).width

    var body: some View {
        let texts = lines.map { $0.text.replacingOccurrences(of: "\t", with: "    ") }
        // Long lines scroll sideways instead of being cut off; every row is as wide as the widest one so the
        // added/removed backgrounds run across the whole snippet.
        let contentWidth = 44 + 6 + 10 + 6 + CGFloat(texts.map(\.count).max() ?? 0) * Self.charWidth + 12
        let rowWidth = max(contentWidth, visibleWidth)
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.element.id) { i, l in
                    HStack(spacing: 6) {
                        Text(l.number > 0 ? "\(l.number)" : "").frame(width: 44, alignment: .trailing).foregroundStyle(.secondary)
                        Text(l.kind == .addition ? "+" : l.kind == .deletion ? "−" : " ").foregroundStyle(.secondary).frame(width: 10)
                        Text(texts[i]).fixedSize().textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                    .font(Font(Self.font))
                    .padding(.vertical, 1)
                    .frame(width: rowWidth, alignment: .leading)
                    .background(bg(l))
                    .overlay(alignment: .leading) {
                        if l.highlighted { Rectangle().fill(Color.accentColor).frame(width: 3) }
                    }
                }
            }
        }
        .scrollIndicators(contentWidth > visibleWidth ? .visible : .hidden)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { visibleWidth = $0 }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
    }

    func bg(_ l: ExcerptLine) -> Color {
        switch l.kind {
        case .addition: return Color(nsColor: Theme.addBg)
        case .deletion: return Color(nsColor: Theme.delBg)
        default: return l.highlighted ? Color.accentColor.opacity(0.08) : .clear
        }
    }
}

// MARK: - Comment editor

struct CommentEditorSheet: View {
    var session: ReviewSession
    var request: CommentDraftRequest
    /// Set when shown inside another view (e.g. the whole-file modal) instead of as its own sheet.
    var onClose: (() -> Void)? = nil
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    private func close() { if let onClose { onClose() } else { dismiss() } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(request.path).font(.caption.monospaced()).foregroundStyle(.secondary)
            if request.replyTo == nil {
                let ex = session.excerpt(path: request.path, side: request.side, line: request.startLine ?? request.line,
                                         endLine: request.line, radius: 2)
                if !ex.lines.isEmpty { ExcerptView(lines: ex.lines) }
                if !session.isInPRDiff(path: request.path, side: request.side, line: request.line) {
                    Label("Řádek není v diffu celého PR – na GitHub se odešle jako komentář k souboru.", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else if let t = request.replyTo {
                Text(t.root.body).font(.callout).foregroundStyle(.secondary).lineLimit(6)
            }
            TextEditor(text: $text)
                .font(.body)
                // As a floating panel it must not grow over the whole file behind it.
                .frame(minHeight: 140, maxHeight: onClose == nil ? .infinity : 160)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                Text("Markdown. Koncept se uloží lokálně, na GitHub odejde až s review.").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Zrušit") { close() }.keyboardShortcut(.cancelAction)
                Button(request.replyTo != nil ? "Odeslat odpověď" : "Uložit koncept") {
                    session.saveComment(request, body: text)
                    close()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && request.editing == nil)
            }
        }
        .padding()
        .frame(width: 680)
        .onAppear { text = request.editing?.body ?? "" }
    }

    var title: String {
        if request.replyTo != nil { return "Odpověď na komentář" }
        if request.editing != nil { return "Upravit komentář" }
        if let s = request.startLine { return "Komentář k řádkům \(s)–\(request.line)" }
        return "Komentář k řádku \(request.line)"
    }
}

// MARK: - Submit review

struct SubmitReviewSheet: View {
    var session: ReviewSession
    @State private var body_ = ""
    @State private var event = "COMMENT"
    @State private var sending = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let drafts = session.state.comments.filter { $0.status == .draft }
        let outside = drafts.filter { !session.isInPRDiff(path: $0.path, side: $0.side, line: $0.line) }
        VStack(alignment: .leading, spacing: 12) {
            Text("Odeslat review").font(.title3.bold())
            Text("\(drafts.count) konceptů komentářů v \(Set(drafts.map(\.path)).count) souborech." +
                 (outside.isEmpty ? "" : " \(outside.count) z nich je mimo diff PR → odejdou jako komentáře k souboru."))
                .foregroundStyle(.secondary)
            if drafts.count > 50 {
                Text("Komentáře se odešlou po dávkách 50 (víc review najednou), aby je GitHub API zvládlo.").font(.caption).foregroundStyle(.secondary)
            }
            List(drafts) { c in
                VStack(alignment: .leading) {
                    Text("\(c.path):\(c.line)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(c.body).lineLimit(2)
                }
            }
            .frame(height: 220)
            Text("Souhrnný komentář").font(.headline)
            TextEditor(text: $body_).frame(height: 100).overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            Picker("Typ", selection: $event) {
                Text("Komentář").tag("COMMENT")
                Text("Požadovat změny").tag("REQUEST_CHANGES")
                Text("Schválit").tag("APPROVE")
            }
            .pickerStyle(.segmented)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Zrušit") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    sending = true
                    error = nil
                    Task {
                        do {
                            let rejected = try await session.submitReview(event: event, body: body_)
                            if rejected.isEmpty {
                                dismiss()
                            } else {
                                self.error = "Odesláno. \(rejected.count) komentářů GitHub nepřijal jako inline (řádek není v jeho diffu), proto je appka poslala jako komentáře k PR – jeden pro každý druh komentáře, se seznamem míst."
                            }
                        } catch {
                            self.error = error.localizedDescription
                        }
                        sending = false
                    }
                } label: {
                    if sending { ProgressView().controlSize(.small) } else { Text("Odeslat na GitHub") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || (drafts.isEmpty && event == "COMMENT" && body_.isEmpty))
            }
        }
        .padding()
        .frame(width: 640)
    }
}

// MARK: - What changed since my comment

struct InterdiffSheet: View {
    var session: ReviewSession
    var comment: DraftComment
    @State private var diff: FileDiff?
    @State private var loading = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Změny od tvého komentáře").font(.title3.bold())
            Text("\(comment.path) · komentář k ř. \(comment.line) ze \(comment.createdAt.formatted(date: .abbreviated, time: .shortened)) (head \(comment.headSha.prefix(8)))")
                .font(.caption).foregroundStyle(.secondary)
            GroupBox("Tvůj komentář") { Text(comment.body).frame(maxWidth: .infinity, alignment: .leading) }
            if !comment.lineText.isEmpty {
                Text(comment.lineText).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
            }
            if loading { ProgressView().frame(maxWidth: .infinity) }
            else if let diff, !diff.hunks.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, h in
                            let near = abs(h.oldStart - comment.line) < 30
                            Text(h.header).font(.caption.monospaced()).foregroundStyle(near ? Color.accentColor : .secondary)
                            ExcerptView(lines: h.lines.enumerated().map { i, l in
                                ExcerptLine(id: i, number: Int(l.kind == .deletion ? l.oldNumber : l.newNumber), kind: l.kind, text: l.text,
                                            highlighted: Int(l.oldNumber) == comment.line && l.kind != .addition)
                            })
                        }
                    }
                }
            } else {
                Text("Soubor se od komentáře nezměnil (nebo verze není k dispozici).").foregroundStyle(.secondary)
            }
            HStack {
                Button("Ukázat v diffu") { session.reveal(path: comment.path, line: comment.line, side: comment.side); dismiss() }
                Spacer()
                Button("Zavřít") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 900, height: 700)
        .task {
            diff = await session.interdiff(for: comment)
            loading = false
        }
    }
}
