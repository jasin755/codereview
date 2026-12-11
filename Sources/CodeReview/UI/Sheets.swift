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
    @State private var preparing = false
    @State private var sent = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let drafts = session.state.comments.filter { $0.status == .draft }
        // GitHub's API takes no comment for these files – they are not sent, the user writes them on GitHub.
        let manual = drafts.filter { session.placement(of: $0) == .manual }
        let sendable = drafts.filter { session.placement(of: $0) != .manual }
        VStack(alignment: .leading, spacing: 12) {
            Text(sent ? "Review odesláno" : "Odeslat review").font(.title3.bold())
            HStack(alignment: .top, spacing: 12) {
                if !sent { sendablePanel(sendable).frame(maxWidth: .infinity, alignment: .leading) }
                if !manual.isEmpty { manualPanel(manual).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .frame(height: sent && manual.isEmpty ? 0 : 300)
            if !sent {
                Text("Souhrnný komentář").font(.headline)
                TextEditor(text: $body_).frame(height: 100).overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                Picker("Typ", selection: $event) {
                    Text("Komentář").tag("COMMENT")
                    Text("Požadovat změny").tag("REQUEST_CHANGES")
                    Text("Schválit").tag("APPROVE")
                }
                .pickerStyle(.segmented)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                if sent {
                    Button("Zavřít") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Zrušit") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button {
                        sending = true
                        error = nil
                        Task {
                            do {
                                try await session.submitReview(event: event, body: body_)
                                // What GitHub would not take stays on screen, to be carried over by hand.
                                if session.draftCount == 0 { dismiss() } else { sent = true }
                            } catch {
                                self.error = error.localizedDescription
                            }
                            sending = false
                        }
                    } label: {
                        if sending { ProgressView().controlSize(.small) } else { Text("Odeslat na GitHub") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || preparing || (sendable.isEmpty && event == "COMMENT" && body_.isEmpty))
                }
            }
        }
        .padding()
        // Two panels next to each other need the room.
        .frame(width: !sent && !manual.isEmpty ? 1000 : 640)
        // Best effort, to show what will not be sent; submitting loads it again and reports the error.
        .task {
            preparing = true
            try? await session.loadGitHubDiffPaths()
            preparing = false
        }
    }

    private func sendablePanel(_ sendable: [DraftComment]) -> some View {
        let outside = sendable.filter { session.placement(of: $0) == .file }
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(sendable.count) konceptů komentářů v \(Set(sendable.map(\.path)).count) souborech." +
                 (outside.isEmpty ? "" : " \(outside.count) z nich je mimo diff PR → odejdou jako komentáře k souboru."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if preparing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Zjišťuji, ke kterým souborům GitHub komentáře přijme…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if sendable.count > 50 {
                Text("Komentáře se odešlou po dávkách 50 (víc review najednou), aby je GitHub API zvládlo.").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            List(sendable) { c in
                VStack(alignment: .leading) {
                    Text("\(c.path):\(c.line)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(c.body).lineLimit(2)
                }
            }
        }
    }

    /// The drafts the user has to carry over to GitHub by hand, on a warning background.
    private func manualPanel(_ manual: [DraftComment]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("Zapiš na GitHubu ručně (\(manual.count))")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: Theme.changedOrange))
            }
            .font(.headline)
            Text("K těmto souborům GitHub komentář z aplikace nepřijme: v diffu PR drží jen prvních \(GitHubAPI.diffFileLimit) souborů. Neodešlou se a zůstanou tu jako koncepty, dokud je neoznačíš jako zapsané.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(manual) { c in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        Text("\(c.path) · \(Self.lines(c))").font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        CopyButton(text: c.path, help: "Kopírovat cestu k souboru")
                    }
                    HStack(alignment: .top, spacing: 6) {
                        Text(c.body).textSelection(.enabled)
                        Spacer(minLength: 4)
                        CopyButton(text: c.body, help: "Kopírovat text komentáře")
                    }
                    Button("Zapsáno", systemImage: "checkmark") {
                        session.markWritten(c)
                        if sent, session.draftCount == 0 { dismiss() }
                    }
                    .controlSize(.small)
                    .help("Komentář jsem zapsal na GitHubu – označit jako odeslaný")
                }
                .padding(.vertical, 2)
                .listRowBackground(Color.clear)
            }
            .scrollContentBackground(.hidden)
        }
        .padding(10)
        .background(Color(nsColor: Theme.draftBg), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: Theme.changedOrange).opacity(0.45)))
    }

    /// "řádek 12" / "řádky 5–12", marked when they are lines of the old version of the file.
    static func lines(_ c: DraftComment) -> String {
        let range = c.startLine.flatMap { $0 < c.line ? "řádky \($0)–\(c.line)" : nil } ?? "řádek \(c.line)"
        return c.side == .left ? range + " (původní verze)" : range
    }
}

/// Copies a text to the clipboard and shows a checkmark for a moment after it did.
struct CopyButton: View {
    let text: String
    let help: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless)
        .help(help)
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
