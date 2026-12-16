import SwiftUI

struct ReviewView: View {
    @Bindable var session: ReviewSession
    var close: () -> Void
    @State private var showAI = true
    @State private var showSkip = false
    @State private var showDescription = false

    var body: some View {
        NavigationSplitView {
            SidebarView(session: session, close: close, showSkip: $showSkip)
                .navigationSplitViewColumnWidth(min: 260, ideal: 340, max: WindowLayout.sidebarMax)
        } detail: {
            ZStack {
                if session.isReady || !session.rows.isEmpty {
                    VStack(spacing: 0) {
                        if session.newHeadSinceLastVisit { newHeadBanner }
                        if let sig = session.signatureFilter { signatureBanner(sig) }
                        DiffTableView(session: session, rowsVersion: session.rowsVersion,
                                      scrollToken: session.scrollRequest?.token ?? 0,
                                      searchText: session.searchText, split: session.splitView)
                    }
                }
                if let msg = session.loadingMessage, !session.isReady {
                    LoadingView(message: msg, detail: session.progressLine)
                }
                if let err = session.errorMessage {
                    VStack {
                        Spacer()
                        HStack(alignment: .top) {
                            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                            Text(err).textSelection(.enabled)
                            Spacer()
                            if let url = session.errorURL {
                                Button("Autorizovat token pro SSO") { NSWorkspace.shared.open(url) }
                                    .buttonStyle(.borderedProminent)
                            }
                            Button("Zkusit znovu") { session.refresh() }
                            Button("Zavřít") { session.errorMessage = nil }
                        }
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding()
                    }
                }
            }
            .inspector(isPresented: $showAI) {
                AIChatView(session: session)
                    .inspectorColumnWidth(min: 320, ideal: 420, max: WindowLayout.inspectorMax)
            }
        }
        .navigationTitle(session.info.map { "#\(session.pr.number) \($0.title)" } ?? session.pr.id)
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .sheet(item: $session.commentRequest) { req in
            CommentEditorSheet(session: session, request: req)
        }
        .sheet(item: $session.bulkReview, onDismiss: session.openPendingTriage) { model in
            BulkReviewSheet(session: session, model: model)
        }
        .sheet(item: $session.fileTriage) { model in
            FileTriageSheet(session: session, model: model)
        }
        .sheet(item: $session.fullFileRequest) { req in
            FullFileSheet(session: session, request: req)
        }
        .sheet(item: $session.imageRequest) { req in
            ImageViewerSheet(session: session, request: req)
        }
        .sheet(item: $session.peek) { model in
            PeekSheet(session: session, model: model)
        }
        .sheet(item: $session.commentsRequest) { req in
            MyCommentsView(session: session, status: req.status, selection: req.selection,
                           close: { session.commentsRequest = nil }, closeAll: { session.commentsRequest = nil })
        }
        .sheet(isPresented: $session.showSubmit) {
            SubmitReviewSheet(session: session)
        }
        .sheet(item: $session.interdiffComment) { c in
            InterdiffSheet(session: session, comment: c)
        }
        .sheet(isPresented: $showDescription) {
            ScrollView {
                Text(LocalizedStringKey(session.info?.body ?? "")).textSelection(.enabled).padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 800, height: 700)
            .toolbar { ToolbarItem { Button("Zavřít") { showDescription = false } } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusAI)) { _ in showAI = true }
        .onDisappear {
            // The session stays in `OpenReviews`, so sending or the assistant's answer goes on while the list is shown.
            session.persist(immediately: true)
        }
    }

    private var subtitle: String {
        guard !session.fullFiles.isEmpty else { return session.info?.headRef ?? "" }
        let v = session.viewedCount, n = session.fullFiles.count
        let pct = n > 0 ? Int(Double(v) / Double(n) * 100) : 0
        return "Zobrazeno \(v)/\(n) souborů (\(pct) %) · \(session.draftCount) konceptů · head \(session.headSha.prefix(8))"
    }

    private var newHeadBanner: some View {
        HStack {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
            Text("PR má od tvé poslední návštěvy nové commity. Přepni na „Od mého zobrazení“ a uvidíš jen to, co se změnilo v souborech, které už jsi prošel.")
            Spacer()
            Button("Zobrazit změny") { session.setCompareMode(.sinceViewed); session.newHeadSinceLastVisit = false }
            Button("Skrýt") { session.newHeadSinceLastVisit = false }
        }
        .padding(8)
        .background(Color.orange.opacity(0.12))
    }

    private func signatureBanner(_ sig: Int) -> some View {
        let paths = session.visible.map { session.files[$0].path }
        return HStack {
            Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.tint)
            Text("Zobrazuji \(paths.count) souborů se stejnou změnou. Stačí zkontrolovat jednu a ostatní hromadně označit.")
            Spacer()
            Button("Označit všech \(paths.count) jako zobrazené") { session.setViewed(paths, true) }
            Button("Zrušit filtr") { session.signatureFilter = nil }
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.1))
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { close() } label: { Label("Seznam PR", systemImage: "chevron.backward") }
                .keyboardShortcut("[", modifiers: .command)
                .help("Zpět na seznam pull requestů (⌘[). Rozdělaná práce zůstane uložená a co běží, poběží dál.")
        }
        // Separate items (not one big group), so a narrow diff column can move what does not fit into the » menu.
        ToolbarItem {
            Picker("Porovnání", selection: Binding(get: { session.compareMode }, set: { session.setCompareMode($0) })) {
                ForEach(CompareMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("Celý PR = změna oproti merge-base (jako GitHub). Od mého zobrazení = u souborů, které jsi už viděl, jen změny od té verze.")
        }
        ToolbarItemGroup {
            Toggle(isOn: $session.splitView) { Image(systemName: "rectangle.split.2x1") }
                .help("Split / unified diff")
            Toggle(isOn: Binding(get: { session.ignoreWhitespace }, set: { session.setIgnoreWhitespace($0) })) {
                Image(systemName: "space")
            }.help("Ignorovat whitespace")
            Toggle(isOn: Binding(get: { session.collapseViewed }, set: { session.collapseViewed = $0; session.rebuildRows() })) {
                Image(systemName: "rectangle.compress.vertical")
            }.help("Sbalovat zobrazené soubory")
        }
        ToolbarItem {
            SearchField(session: session)
                .frame(minWidth: 120, idealWidth: 220, maxWidth: 260)
        }
        ToolbarItemGroup {
            Button { session.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .help("Stáhnout nové commity a komentáře")
                .disabled(session.isBusyOnGitHub)
            Button { showDescription = true } label: { Image(systemName: "doc.plaintext") }
                .help("Popis PR")
            Button {
                session.showSubmit = true
            } label: {
                Label(session.sendProgress.map { "Odesílám \($0.done)/\($0.total)" } ?? "Odeslat review (\(session.draftCount))",
                      systemImage: session.isSending ? "hourglass" : "paperplane.fill")
                    .labelStyle(.titleAndIcon)
            }
            .help("Odeslat koncepty komentářů na GitHub jako review")
            Button { showAI.toggle() } label: { Image(systemName: "sparkles") }
                .help("AI asistent (\(AIProvider.current.title))")
        }
    }
}

/// Column limits of the review window. The diff column needs roughly 630 pt next to the side columns: with a wider
/// sidebar or AI panel on a laptop screen (e.g. after unplugging an external monitor), the split view's Auto Layout
/// looped until AppKit crashed ("more Update Constraints in Window passes than there are views in the window").
enum WindowLayout {
    static let sidebarMax: CGFloat = 420
    static let inspectorMax: CGFloat = 460

    /// Drops saved split-view column widths that the limits above no longer allow – otherwise the app crashed on every
    /// launch once a wide sidebar had been saved.
    static func dropOversizedSavedColumns(_ defaults: UserDefaults = .standard) {
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix("NSSplitView Subview Frames") {
            guard let items = value as? [String], let first = items.first else { continue }
            let parts = first.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count >= 3, let width = parts[2], width > Double(sidebarMax) + 1 { defaults.removeObject(forKey: key) }
        }
    }
}

struct SearchField: View {
    @Bindable var session: ReviewSession
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Hledat v diffu", text: $session.searchText)
                .textFieldStyle(.plain)
                .onSubmit {
                    if session.searchResults.isEmpty { session.runSearch(); session.searchStep(0) } else { session.searchStep(1) }
                }
                .onChange(of: session.searchText) { _, _ in session.runSearch() }
            if !session.searchText.isEmpty {
                Text(session.searchResults.isEmpty ? "0" : "\(session.searchIndex + 1)/\(session.searchResults.count)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Button { session.searchStep(-1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain)
                Button { session.searchStep(1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct LoadingView: View {
    var message: String
    var detail: String
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(message).font(.headline)
            Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(30)
        .frame(maxWidth: 600)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct SidebarView: View {
    @Bindable var session: ReviewSession
    var close: () -> Void
    @Binding var showSkip: Bool
    @State private var showFilters = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                // With its name here; in the toolbar the name would push "Odeslat review" into the » menu.
                Button(action: close) { Label("Seznam PR", systemImage: "chevron.backward") }
                    .buttonStyle(.link)
                    .help("Zpět na seznam pull requestů (⌘[)")
                progress
                // In the sidebar: the toolbar hides what does not fit into its » menu.
                Button { session.showMyComments() } label: {
                    Label(myCommentsLabel, systemImage: session.isEditingSent ? "hourglass" : "text.bubble").frame(maxWidth: .infinity)
                }
                .help("Vypsat, najít a upravit tvoje komentáře – neodeslané i ty, které už jsou na GitHubu")
                .disabled(session.state.comments.isEmpty)
                TextField("Filtr: text, *.swift, Modules/**/*View.swift, !Tests", text: $session.filterText)
                    .textFieldStyle(.roundedBorder)
                    .help("Více výrazů = všechny musí platit. * a ? = glob, ! na začátku = vyloučit.")
                HStack(spacing: 6) {
                    Picker("", selection: $session.statusFilter) {
                        ForEach(StatusFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 150)
                    Button { showFilters = true } label: {
                        Label(typeFilterLabel, systemImage: "doc.badge.gearshape")
                    }
                    .help("Filtr podle přípony a typu změny (přidané, smazané, …)")
                    .popover(isPresented: $showFilters, arrowEdge: .bottom) { FileFiltersView(session: session) }
                    Toggle("Skrýt skip", isOn: $session.hideSkipped).toggleStyle(.checkbox)
                    Button { showSkip = true } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                        .buttonStyle(.borderless)
                        .help("Skip vzory – generované soubory, snapshoty, assety…")
                        .popover(isPresented: $showSkip) { SkipPatternsView(session: session) }
                }
                bulkBar
                Text("j/k další/předchozí · n další nezobrazený · v viewed · c komentář · a zeptat se AI · f celý soubor / obrázek · ⌘-klik definice")
                    .font(.caption2).foregroundStyle(.tertiary)
                if !session.indexStatus.isEmpty {
                    Label(session.indexStatus, systemImage: session.symbolIndex == nil ? "hourglass" : "arrow.turn.down.right")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(10)
            Divider()
            FileTreeView(session: session, rowsVersion: session.rowsVersion, currentFile: session.currentFile)
        }
    }

    private var myCommentsLabel: String {
        if let p = session.editProgress { return "Opravuji na GitHubu \(p.done)/\(p.total)" }
        let drafts = session.draftCount, all = session.state.comments.count
        return drafts > 0 || all == 0 ? "Neodeslané komentáře (\(drafts))" : "Odeslané komentáře (\(all))"
    }

    private var typeFilterLabel: String {
        var parts: [String] = []
        if !session.changeFilter.isEmpty {
            parts.append(FileStatus.filterOrder.filter { session.changeFilter.contains($0) }.map(\.letter).joined())
        }
        if !session.extFilter.isEmpty {
            let exts = session.extFilter.sorted().map { $0.isEmpty ? "–" : "." + $0 }
            parts.append((session.extExclude ? "bez " : "") + (exts.count > 2 ? "\(exts.count) přípon" : exts.joined(separator: " ")))
        }
        return parts.isEmpty ? "Typ" : parts.joined(separator: " · ")
    }

    private var bulkBar: some View {
        let n = session.visible.count
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(session.filtersActive ? "\(n) z \(session.files.count) souborů" : "\(n) souborů")
                    .font(.caption.bold())
                if session.filtersActive {
                    Button("Zrušit filtry") { session.clearFilters() }
                        .buttonStyle(.link).font(.caption)
                }
                Spacer()
                Button { session.bulkSetViewed(true) } label: { Label("Zobrazeno", systemImage: "checkmark.circle.fill") }
                    .help("Označit všech \(n) vyfiltrovaných souborů jako zobrazené")
                    .disabled(n == 0)
                Button { session.bulkSetViewed(false) } label: { Image(systemName: "circle") }
                    .help("Odznačit všech \(n) vyfiltrovaných souborů")
                    .disabled(n == 0)
            }
            .controlSize(.small)
            if let last = session.lastBulk {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward").foregroundStyle(.secondary)
                    Text(last.label).font(.caption).foregroundStyle(.secondary)
                    Button("Vrátit") { session.undoBulk() }.buttonStyle(.link).font(.caption)
                }
            }
        }
    }

    private var progress: some View {
        let n = max(session.fullFiles.count, 1)
        let v = session.viewedCount
        let changed = session.fullFiles.filter { session.viewState($0) == .changedSinceViewed }.count
        return VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: Double(v), total: Double(n)).tint(.green)
            HStack {
                Text("\(v) / \(session.fullFiles.count) zobrazeno").font(.caption)
                if changed > 0 {
                    Text("· \(changed) změněno od zobrazení").font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}

struct SkipPatternsView: View {
    @Bindable var session: ReviewSession
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Skip vzory").font(.headline)
            Text("Soubory odpovídající vzorům (glob, jeden na řádek) dostanou štítek „skip“, jdou skrýt a hromadně označit jako zobrazené.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.body.monospaced())
                .frame(height: 140)
                .border(.quaternary)
            HStack {
                Button("Uložit") {
                    session.setSkipPatterns(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                }
                Spacer()
                let n = session.skippedPaths.count
                Button("Označit \(n) skip souborů jako zobrazené") { session.setViewed(session.skippedPaths, true) }
                    .disabled(n == 0)
            }
        }
        .padding()
        .frame(width: 460)
        .onAppear { text = session.state.skipPatterns.joined(separator: "\n") }
    }
}

extension FileStatus {
    static let filterOrder: [FileStatus] = [.added, .modified, .deleted, .renamed]
    var label: String {
        switch self {
        case .added: return "Přidané"
        case .deleted: return "Smazané"
        case .modified: return "Změněné"
        case .renamed, .copied: return "Přejmenované / přesunuté"
        }
    }
}

struct FileFiltersView: View {
    @Bindable var session: ReviewSession
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Typ změny").font(.headline)
            ForEach(FileStatus.filterOrder, id: \.self) { st in
                Toggle(isOn: Binding(get: { session.changeFilter.contains(st) },
                                     set: { if $0 { session.changeFilter.insert(st) } else { session.changeFilter.remove(st) } })) {
                    HStack {
                        Text(st.letter).font(.caption.monospaced().bold()).foregroundStyle(color(st)).frame(width: 14)
                        Text(st.label)
                        Spacer()
                        Text("\(session.changeCount(st))").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .toggleStyle(.checkbox)
            }
            Divider()
            HStack {
                Text("Přípony").font(.headline)
                Spacer()
                Picker("", selection: $session.extExclude) {
                    Text("Jen vybrané").tag(false)
                    Text("Kromě vybraných").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
            }
            TextField("Hledat příponu", text: $search).textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(session.extensionCounts.filter { search.isEmpty || $0.ext.contains(search.lowercased()) }, id: \.ext) { item in
                        Toggle(isOn: Binding(get: { session.extFilter.contains(item.ext) },
                                             set: { if $0 { session.extFilter.insert(item.ext) } else { session.extFilter.remove(item.ext) } })) {
                            HStack {
                                Text(item.ext.isEmpty ? "(bez přípony)" : "." + item.ext).font(.body.monospaced())
                                Spacer()
                                Text("\(item.count)").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(.trailing, 8)
            }
            .frame(maxHeight: 280)
            HStack {
                Button("Zrušit výběr") { session.extFilter = []; session.changeFilter = [] }
                Spacer()
                Text("\(session.visible.count) souborů").foregroundStyle(.secondary)
                Button("Označit jako zobrazené") { session.bulkSetViewed(true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.visible.isEmpty)
            }
        }
        .padding()
        .frame(width: 380)
    }

    private func color(_ s: FileStatus) -> Color {
        switch s {
        case .added: return .green
        case .deleted: return .red
        case .modified: return .orange
        case .renamed, .copied: return .purple
        }
    }
}
