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
    /// The list of unsent comments is shown instead of the form, open at this one.
    @State private var editing: CommentSelection?
    @State private var showDrafts = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if showDrafts {
                MyCommentsView(session: session, selection: editing, closeTitle: "Zpět k odeslání",
                           close: { showDrafts = false }, closeAll: { dismiss() })
            } else { main }
        }
        .onAppear {
            body_ = session.state.reviewBody ?? ""
            event = session.state.reviewEvent ?? "COMMENT"
        }
        .onDisappear {
            if session.sendResult == nil {
                session.state.reviewBody = body_; session.state.reviewEvent = event
                session.persist()
            } else { session.sendResult = nil }
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Odeslat review").font(.title3.bold())
            if let p = session.sendProgress {
                sending(p)
            } else if let r = session.sendResult {
                result(r)
            } else {
                form
            }
        }
        .padding()
        .frame(width: 640)
    }

    // MARK: Form

    @ViewBuilder
    private var form: some View {
        let drafts = session.state.comments.filter { $0.status == .draft }
        let outside = drafts.filter { !session.isInPRDiff(path: $0.path, side: $0.side, line: $0.line) }
        let refused = drafts.filter { $0.refusedAtHead == session.headSha }.count
        Text("\(drafts.count) \(czPlural(drafts.count, "koncept komentáře", "koncepty komentářů", "konceptů komentářů")) v \(Set(drafts.map(\.path)).count) souborech." +
             (outside.isEmpty ? "" : " \(outside.count) z nich je mimo diff PR → odejdou jako komentáře k souboru."))
            .foregroundStyle(.secondary)
        Text("Co GitHub nedovolí připsat k řádku, pošle se do konverzace PR – jeden komentář pro každý text se seznamem míst."
             + (refused == 0 ? "" : " Zatím je takových \(refused)."))
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Text("Kliknutím komentář otevřeš a upravíš.").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button { editing = nil; showDrafts = true } label: { Label("Najít a upravit…", systemImage: "magnifyingglass") }
                .disabled(drafts.isEmpty)
        }
        List(drafts) { c in
            Button { editing = .place(c.id); showDrafts = true } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text("\(c.path):\(String(c.line))").font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text(c.body).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "pencil").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Otevřít a upravit")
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
        let noBody = body_.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if event == "REQUEST_CHANGES", noBody {
            Text("K požadavku na změny GitHub vyžaduje souhrnný komentář.").font(.caption).foregroundStyle(.orange)
        }
        if let error = session.sendError {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
            Text("Co se stihlo odeslat, zůstává odeslané. Další pokus pokračuje zbytkem.").font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button("Zrušit") { dismiss() }.keyboardShortcut(.cancelAction)
            if session.linesUnanswered {
                Button("Poslat zbytek do konverzace PR") {
                    session.startSending(event: event, body: noBody ? "" : body_, conversationOnly: true)
                }
                .disabled(session.isEditingSent || (event == "REQUEST_CHANGES" && noBody))
            }
            Button(session.sendError == nil ? "Odeslat na GitHub" : "Pokračovat v odesílání") {
                session.startSending(event: event, body: noBody ? "" : body_)
            }
            .buttonStyle(.borderedProminent)
            .disabled(session.isEditingSent || (event == "REQUEST_CHANGES" ? noBody : drafts.isEmpty && event == "COMMENT" && noBody))
        }
    }

    // MARK: Progress and result

    @ViewBuilder
    private func sending(_ p: ReviewSender.Progress) -> some View {
        ProgressView(value: Double(p.done), total: Double(max(p.total, 1))) {
            Text(p.text)
        } currentValueLabel: {
            Text("Odesláno \(p.done) z \(p.total)").monospacedDigit()
        }
        if let until = p.waitingUntil {
            HStack(spacing: 4) {
                Image(systemName: "hourglass").foregroundStyle(.orange)
                Text(p.waitingFor == .rateLimit ? "GitHub chce zpomalit. Pokračuji sám za"
                     : "GitHub nestihl odpovědět. Ověřím, co došlo, a zkusím menší dávku za")
                Text(timerInterval: Date()...max(until, Date().addingTimeInterval(1)), countsDown: true).monospacedDigit()
            }
        }
        Text("Posílá se pomalu schválně, aby tě GitHub nezablokoval. Okno můžeš zavřít, průběh je vidět v liště. PR ale nech otevřený.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("Zastavit", role: .destructive) { session.stopSending() }
            Spacer()
            Button("Skrýt") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private func result(_ r: ReviewSender.Outcome) -> some View {
        Label("Odesláno", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
        Grid(alignment: .leading, verticalSpacing: 4) {
            GridRow { Text("\(r.line)").monospacedDigit().bold(); Text("přímo k řádkům") }
            GridRow { Text("\(r.file)").monospacedDigit().bold(); Text("jako komentář k souboru") }
            GridRow { Text("\(r.conversation)").monospacedDigit().bold(); Text("v konverzaci PR, seskupené podle textu") }
        }
        if r.conversation > 0 {
            Text("Do konverzace šly komentáře, které GitHub nedovolil připsat k řádku. U každého je v diffu napsáno, kde skončil.")
                .font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button("Otevřít PR na GitHubu") { NSWorkspace.shared.open(session.pr.htmlURL) }
            Button("Hotovo") { dismiss() }.keyboardShortcut(.defaultAction)
        }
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
