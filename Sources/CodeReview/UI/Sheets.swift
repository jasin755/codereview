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
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { l in
                HStack(spacing: 6) {
                    Text(l.number > 0 ? "\(l.number)" : "").frame(width: 44, alignment: .trailing).foregroundStyle(.secondary)
                    Text(l.kind == .addition ? "+" : l.kind == .deletion ? "−" : " ").foregroundStyle(.secondary)
                    Text(l.text.replacingOccurrences(of: "\t", with: "    ")).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11.5, design: .monospaced))
                .padding(.vertical, 1)
                .background(bg(l))
                .overlay(alignment: .leading) {
                    if l.highlighted { Rectangle().fill(Color.accentColor).frame(width: 3) }
                }
            }
        }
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
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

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
                .frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                Text("Markdown. Koncept se uloží lokálně, na GitHub odejde až s review.").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Zrušit") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.replyTo != nil ? "Odeslat odpověď" : "Uložit koncept") {
                    session.saveComment(request, body: text)
                    dismiss()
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

// MARK: - Bulk review of AI findings

struct BulkReviewSheet: View {
    var session: ReviewSession
    var findings: [Finding]
    @State private var selected = Set<UUID>()
    @State private var comment = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Nálezy od Clauda (\(findings.count))").font(.title3.bold())
                    Text("Projdi je, odškrtni ty, které jsou v pořádku, a napiš jeden komentář – rozkopíruje se na všechny vybrané řádky.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Vybrat vše") { selected = Set(findings.map(\.id)) }
                Button("Zrušit výběr") { selected = [] }
            }
            .padding()
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(findings) { f in card(f) }
                }
                .padding()
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Komentář pro \(selected.count) vybraných míst").font(.headline)
                TextEditor(text: $comment)
                    .font(.body)
                    .frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                HStack {
                    Spacer()
                    Button("Zavřít") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Přidat komentář k \(selected.count) místům") {
                        session.applyBulkComment(findings.filter { selected.contains($0.id) },
                                                 body: comment.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()
        }
        .frame(width: 980, height: 760)
        .onAppear {
            selected = Set(findings.map(\.id))
            comment = findings.compactMap(\.suggestedComment).first ?? ""
        }
    }

    @ViewBuilder
    private func card(_ f: Finding) -> some View {
        let ex = session.excerpt(path: f.path, side: f.side, line: f.line, endLine: f.endLine, radius: 3)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Toggle(isOn: Binding(get: { selected.contains(f.id) }, set: { if $0 { selected.insert(f.id) } else { selected.remove(f.id) } })) {
                    Text("\(f.path):\(f.line)\(f.endLine.map { "–\($0)" } ?? "")").font(.callout.monospaced().bold())
                }
                .toggleStyle(.checkbox)
                if !ex.inDiff { Text("mimo diff").font(.caption).padding(.horizontal, 6).background(.orange.opacity(0.2), in: Capsule()) }
                Spacer()
                Button("Ukázat v diffu") {
                    session.reveal(path: f.path, line: f.line, side: f.side)
                    dismiss()
                }
                .buttonStyle(.link)
            }
            Text(f.reason).font(.callout)
            if let s = f.suggestedComment, !s.isEmpty {
                Text("Návrh komentáře: \(s)").font(.caption).foregroundStyle(.secondary)
            }
            if ex.lines.isEmpty {
                Text("Kód se nepodařilo dohledat (zkontroluj cestu / číslo řádku).").font(.caption).foregroundStyle(.secondary)
            } else {
                ExcerptView(lines: ex.lines)
            }
        }
        .padding(10)
        .background(selected.contains(f.id) ? Color.accentColor.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
        .opacity(selected.contains(f.id) ? 1 : 0.6)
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
                            try await session.submitReview(event: event, body: body_)
                            dismiss()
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
