import AppKit
import SwiftUI

/// Start screen: pull requests of the watched repositories with search and filters.
struct PullListView: View {
    var open: (PRRef) -> Void
    @Bindable private var list = PullList.shared
    @State private var highlighted: String?
    @State private var hasAI = AIProvider.current.isConfigured
    @FocusState private var searching: Bool

    var body: some View {
        HStack(spacing: 0) {
            PullSidebar(list: list).frame(width: 250)
            Divider()
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    searchField
                    filters
                }
                .padding(12)
                notices
                Divider()
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Pull requesty")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem {
                Button { list.refresh() } label: { Label("Načíst znovu", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r")
                    .disabled(list.isLoading)
                    .help("Načíst seznam z GitHubu znovu (⌘R)")
            }
        }
        .onAppear {
            highlighted = list.lastOpened
            searching = true
        }
        .task {
            hasAI = AIProvider.current.isConfigured
            await list.reloadProgress()
            while !Task.isCancelled {
                list.refreshIfStale()
                try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            list.refreshIfStale(120)
        }
    }

    private var subtitle: String {
        if list.isLoading { return "Načítám z GitHubu…" }
        return list.loadedAt.map { "Načteno \(Self.relative($0))" } ?? ""
    }

    static func relative(_ d: Date) -> String {
        if Date().timeIntervalSince(d) < 60 { return "právě teď" }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "cs_CZ")
        return f.localizedString(for: d, relativeTo: Date())
    }

    // MARK: Search and filters

    private var pasted: PRRef? { list.reference(in: list.filter.text) }

    /// The address has served its purpose; left in the search, it would hide the list on the way back.
    private func openPasted(_ r: PRRef) {
        list.filter.text = ""
        open(r)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Hledat v názvu, popisu, větvi, autorovi a tazích – nebo vložit adresu pull requestu", text: $list.filter.text)
                .textFieldStyle(.plain)
                .focused($searching)
                .onSubmit { if let r = pasted { openPasted(r) } else if let r = target?.ref { open(r) } }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) {
                    guard !list.filter.text.isEmpty else { return .ignored }
                    list.filter.text = ""
                    return .handled
                }
            if !list.filter.text.isEmpty {
                Button { list.filter.text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Smazat hledání")
            }
            Button("") { searching = true }.keyboardShortcut("f").opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .font(.title3)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: list.filter) { _, _ in
            if let h = highlighted, !list.listed.contains(where: { $0.id == h }) { highlighted = nil }
        }
    }

    private var filters: some View {
        HStack(spacing: 8) {
            FacetButton(title: "Autor", icon: "person", items: list.authorCounts, colors: [:], chosen: $list.filter.authors)
            FacetButton(title: "Tag", icon: "tag", items: list.labelCounts, colors: list.labelColors, chosen: $list.filter.labels,
                        any: $list.filter.anyLabel)
            Toggle("Skrýt koncepty", isOn: $list.filter.hideDrafts).toggleStyle(.checkbox)
                .help("Koncept = PR označený na GitHubu jako draft")
            if list.filter.isNarrowed {
                Button("Zrušit filtry") { list.filter.clear() }.buttonStyle(.link)
            }
            Spacer()
            Text(list.filter.isNarrowed ? "\(list.listed.count) z \(list.total)" : "\(list.total) PR")
                .foregroundStyle(.secondary).monospacedDigit()
            if list.filter.scope != .recent {
                Picker("Řadit", selection: $list.filter.sort) {
                    ForEach(PullFilter.Sort.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var notices: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .other(let message, let url) = list.failure {
                HStack(alignment: .top) {
                    Label("Seznam se nepodařilo načíst: \(message)", systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
                        .textSelection(.enabled)
                    Spacer()
                    if let url { Button("Autorizovat token pro SSO") { NSWorkspace.shared.open(url) } }
                    Button("Zkusit znovu") { list.refresh() }
                }
            }
            if case .noToken = list.failure, !list.pulls.isEmpty { noToken }
            ForEach(list.problems.prefix(3), id: \.self) { p in
                HStack {
                    Label { Text("**\(p.slug)**: \(p.message)") } icon: { Image(systemName: "exclamationmark.triangle") }
                        .foregroundStyle(.orange)
                    Spacer()
                    if let url = p.ssoURL { Button("Autorizovat token pro SSO") { NSWorkspace.shared.open(url) } }
                }
            }
            if list.problems.count > 3 {
                Text("a další repozitáře (\(list.problems.count - 3)), které se nepodařilo načíst celé").foregroundStyle(.orange)
            }
            if !hasAI {
                Label("\(AIProvider.current == .claude ? "Chybí Claude token (`claude setup-token`)" : "Chybí Copilot CLI") – AI asistent nepoběží.", systemImage: "sparkles")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.bottom, list.failure != nil || !list.problems.isEmpty || !hasAI ? 10 : 0)
    }

    private var noToken: some View {
        HStack {
            Label("Seznam PR potřebuje GitHub token.", systemImage: "key").foregroundStyle(.orange)
            SettingsLink { Text("Otevřít Nastavení…") }
        }
    }

    // MARK: List

    /// The PR that ⏎ opens.
    private var target: PullSummary? {
        let l = list.listed
        return l.first { $0.id == highlighted } ?? (list.filter.words.isEmpty ? nil : l.first)
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        let ids = list.listed.map(\.id)
        guard !ids.isEmpty else { return .ignored }
        let at = ids.firstIndex { $0 == highlighted }
        highlighted = ids[at.map { min(max($0 + delta, 0), ids.count - 1) } ?? 0]
        return .handled
    }

    @ViewBuilder
    private var content: some View {
        let pulls = list.listed
        if let r = pasted {
            VStack {
                Button { openPasted(r) } label: {
                    Label("Otevřít \(r.id)", systemImage: "arrow.right.circle.fill").font(.title3).padding(6)
                }
                .buttonStyle(.borderedProminent)
                Text("⏎").foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pulls.isEmpty {
            empty.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(pulls) { p in
                            PullRow(pull: p, list: list, isHighlighted: p.id == highlighted) { open(p.ref) }
                            Divider().padding(.leading, 40)
                        }
                    }
                }
                .onAppear { if let h = highlighted { proxy.scrollTo(h, anchor: .center) } }
                .onChange(of: highlighted) { _, h in if let h { proxy.scrollTo(h) } }
            }
        }
    }

    @ViewBuilder
    private var empty: some View {
        if case .noToken = list.failure, list.filter.scope != .recent {
            VStack(spacing: 10) {
                noToken
                Text("Veřejný PR otevřeš i bez něj: vlož jeho adresu do hledání.").foregroundStyle(.secondary)
            }
        } else if list.filter.isNarrowed, list.total > 0 {
            VStack(spacing: 10) {
                Text("Filtrům neodpovídá žádný z \(list.total) PR.").foregroundStyle(.secondary)
                Button("Zrušit filtry") { list.filter.clear() }
            }
        } else if list.isLoading {
            VStack(spacing: 10) {
                ProgressView()
                Text("Načítám pull requesty z GitHubu…").foregroundStyle(.secondary)
            }
        } else if !list.watched.all, list.watched.selected.isEmpty, list.filter.scope != .recent {
            VStack(spacing: 10) {
                Text("Nesleduješ žádný repozitář.").foregroundStyle(.secondary)
                SettingsLink { Text("Vybrat repozitáře…") }
            }
        } else {
            Text(emptyText).foregroundStyle(.secondary)
        }
    }

    private var emptyText: String {
        switch list.filter.scope {
        case .all: return "Žádné otevřené pull requesty."
        case .waiting: return "Nikdo na tvoje review nečeká."
        case .mine: return "Nemáš žádný otevřený pull request."
        case .recent: return "Zatím jsi žádný PR neotevřel."
        }
    }
}

/// Sections and repositories.
private struct PullSidebar: View {
    @Bindable var list: PullList

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    scope(.all, "Všechny otevřené", "tray.full")
                    scope(.waiting, "Čeká na moje review", "eye")
                    scope(.mine, "Moje", "person")
                    scope(.recent, "Nedávno otevřené tady", "clock")
                    let repos = list.repoCounts
                    if repos.count > 1 || list.filter.repo != nil {
                        Text("Repozitáře").font(.caption.bold()).foregroundStyle(.secondary)
                            .padding(.top, 14).padding(.leading, 8).padding(.bottom, 2)
                        row("Všechny repozitáře", "square.stack.3d.up", count: nil, selected: list.filter.repo == nil) { list.filter.repo = nil }
                        // The owner only when it tells them apart.
                        let owners = Set(repos.map { $0.name.split(separator: "/").first ?? "" })
                        ForEach(repos, id: \.name) { r in
                            let parts = r.name.split(separator: "/", maxSplits: 1).map(String.init)
                            row(parts.last ?? r.name, "folder", count: r.count, selected: list.filter.repo == r.name,
                                owner: owners.count > 1 ? parts.first : nil) { list.filter.repo = r.name }
                                .help(r.name)
                        }
                    }
                }
                .padding(10)
            }
            Divider()
            SettingsLink { Label("Sledované repozitáře…", systemImage: "gearshape") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .padding(12)
                .help(list.watched.all ? "Sleduješ všechny repozitáře, kam máš přístup" : "Sleduješ vybrané repozitáře (\(list.watched.selected.count))")
        }
        .background(Color.primary.opacity(0.04))
    }

    private func scope(_ s: PullFilter.Scope, _ title: String, _ icon: String) -> some View {
        row(title, icon, count: list.count(s), selected: list.filter.scope == s) {
            list.filter.scope = s
            // A repository without PRs in the section would leave the list empty for no visible reason.
            if let r = list.filter.repo, !list.repoCounts.contains(where: { $0.name == r }) { list.filter.repo = nil }
        }
    }

    private func row(_ title: String, _ icon: String, count: Int?, selected: Bool, owner: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    if let owner { Text(owner).font(.caption2).lineLimit(1).opacity(0.65) }
                }
                Spacer(minLength: 4)
                if let count { Text("\(count)").monospacedDigit().foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)) }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A filter with several values to tick, e.g. authors.
private struct FacetButton: View {
    var title: String
    var icon: String
    var items: [(name: String, count: Int)]
    var colors: [String: String]
    @Binding var chosen: Set<String>
    /// Whether one of the values is enough; nil when a PR only has one.
    var any: Binding<Bool>?
    @State private var isOpen = false
    @State private var search = ""

    var body: some View {
        Button { isOpen = true } label: {
            Label(label, systemImage: icon).lineLimit(1)
        }
        .tint(chosen.isEmpty ? nil : .accentColor)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { content }
    }

    private var label: String {
        switch chosen.count {
        case 0: return title
        case 1, 2: return "\(title): \(chosen.sorted().joined(separator: ", "))"
        default: return "\(title): \(chosen.count)"
        }
    }

    private var content: some View {
        let q = search.trimmingCharacters(in: .whitespaces)
        let shown = q.isEmpty ? items : items.filter { $0.name.localizedStandardContains(q) }
        return VStack(alignment: .leading, spacing: 10) {
            TextField("Hledat", text: $search).textFieldStyle(.roundedBorder)
            if let any {
                Picker("", selection: any) {
                    Text("Všechny vybrané").tag(false)
                    Text("Aspoň jeden").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(shown, id: \.name) { item in
                        Toggle(isOn: Binding(get: { chosen.contains(item.name) },
                                             set: { if $0 { chosen.insert(item.name) } else { chosen.remove(item.name) } })) {
                            HStack {
                                if let c = colors[item.name] { PullLabel(name: item.name, color: c) } else { Text(item.name).lineLimit(1) }
                                Spacer()
                                Text("\(item.count)").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                    if shown.isEmpty { Text("Nic tu není.").foregroundStyle(.secondary) }
                }
                .padding(.trailing, 10)
            }
            .frame(height: min(320, max(40, CGFloat(shown.count) * 24)))
            Button("Zrušit výběr") { chosen = [] }.disabled(chosen.isEmpty)
        }
        .padding()
        .frame(width: 320)
    }
}

private struct PullLabel: View {
    var name: String
    var color: String

    var body: some View {
        let v = Int(color, radix: 16) ?? 0x888888
        let r = Double(v >> 16 & 0xff) / 255, g = Double(v >> 8 & 0xff) / 255, b = Double(v & 0xff) / 255
        let isLight = 0.299 * r + 0.587 * g + 0.114 * b > 0.6
        Text(name)
            .font(.caption.weight(.medium)).lineLimit(1)
            .foregroundStyle(isLight ? .black : .white)
            .padding(.horizontal, 7).padding(.vertical, 1.5)
            .background(Color(.sRGB, red: r, green: g, blue: b), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
    }
}

private struct PullRow: View {
    var pull: PullSummary
    var list: PullList
    var isHighlighted: Bool
    var open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 10) {
                stateIcon.frame(width: 20).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pull.title).font(.body.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    Text(details).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if !pull.labels.isEmpty {
                        HStack(spacing: 5) {
                            ForEach(pull.labels.prefix(6), id: \.name) { PullLabel(name: $0.name, color: $0.color) }
                            if pull.labels.count > 6 { Text("+\(pull.labels.count - 6)").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    if let e = list.filter.excerpt(pull) {
                        Label(e, systemImage: "text.alignleft").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 4) { status }.font(.caption).fixedSize()
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(isHighlighted ? Color.accentColor.opacity(0.16) : hovered ? Color.primary.opacity(0.05) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Otevřít", action: open)
            Button("Otevřít na GitHubu") { NSWorkspace.shared.open(pull.ref.htmlURL) }
            Button("Kopírovat odkaz") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(pull.ref.htmlURL.absoluteString, forType: .string)
            }
            if !pull.author.isEmpty {
                Divider()
                Button("Jen od autora \(pull.author)") { list.filter.authors = [pull.author] }
            }
        }
    }

    private var details: String {
        // A PR known only from local history.
        guard !pull.author.isEmpty else { return pull.ref.id }
        var parts = [pull.ref.id, pull.author, "změněno \(PullListView.relative(pull.updatedAt))",
                     "\(pull.changedFiles.formatted()) \(czPlural(pull.changedFiles, "soubor", "soubory", "souborů")) +\(pull.additions.formatted()) −\(pull.deletions.formatted())"]
        if pull.comments > 0 { parts.append("\(pull.comments) \(czPlural(pull.comments, "komentář", "komentáře", "komentářů"))") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var stateIcon: some View {
        switch pull.state {
        case .merged: Image(systemName: "arrow.triangle.merge").foregroundStyle(.purple).help("Sloučený")
        case .closed: Image(systemName: "xmark.circle").foregroundStyle(.red).help("Zavřený")
        case .open:
            Image(systemName: "arrow.triangle.pull").foregroundStyle(pull.isDraft ? Color.secondary : .green)
                .help(pull.isDraft ? "Koncept" : "Otevřený")
        }
    }

    @ViewBuilder
    private var status: some View {
        let live = OpenReviews.shared.session(for: pull.ref)
        if let p = live?.sendProgress { Label("Odesílám \(p.done)/\(p.total)", systemImage: "hourglass").foregroundStyle(.tint) }
        else if let p = live?.editProgress { Label("Opravuji \(p.done)/\(p.total)", systemImage: "hourglass").foregroundStyle(.tint) }
        if live?.aiRunning == true { Label("AI pracuje…", systemImage: "sparkles").foregroundStyle(.tint) }
        if list.waiting.contains(pull.id) { Label("Čeká na tvoje review", systemImage: "eye").foregroundStyle(.orange) }
        switch pull.state {
        case .merged: Text("Sloučený").foregroundStyle(.purple)
        case .closed: Text("Zavřený").foregroundStyle(.red)
        case .open:
            if pull.isDraft { Text("Koncept").foregroundStyle(.secondary) }
            switch pull.decision {
            case "APPROVED": Label("Schváleno", systemImage: "checkmark.circle").foregroundStyle(.green)
            case "CHANGES_REQUESTED": Label("Žádány změny", systemImage: "arrow.uturn.left.circle").foregroundStyle(.red)
            default: EmptyView()
            }
        }
        if let p = list.progress[pull.id] {
            if p.viewed > 0 || p.drafts > 0 {
                Text([p.viewed > 0 ? "Zobrazeno \(p.viewed.formatted()) \(czPlural(p.viewed, "soubor", "soubory", "souborů"))" : nil,
                      p.drafts > 0 ? "\(p.drafts) \(czPlural(p.drafts, "neodeslaný komentář", "neodeslané komentáře", "neodeslaných komentářů"))" : nil]
                    .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
            }
            if let h = p.head, !pull.headSha.isEmpty, h != pull.headSha {
                Label("Nové commity od tvé návštěvy", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
            }
        }
    }
}
