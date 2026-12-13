import SwiftUI

/// Files the assistant considers e.g. unimportant: groups on the left, the group's files in the middle, the diff of the
/// current file on the right. Nothing is marked as viewed until the user says so.
struct FileTriageSheet: View {
    var session: ReviewSession
    @Bindable var model: FileTriageModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var listFocused: Bool
    /// Size of the review window behind the sheet, read once. Right after another sheet closed there may be no main window.
    @State private var hostSize = (NSApp.mainWindow ?? NSApp.windows.filter(\.isVisible).max { $0.frame.width < $1.frame.width })?
        .frame.size ?? CGSize(width: 1300, height: 900)

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                groupList.frame(width: 260)
                Divider()
                fileList.frame(width: 380)
                Divider()
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: max(1080, hostSize.width - 80), height: max(600, hostSize.height - 110))
        .onAppear { listFocused = true }
    }

    private func files(_ n: Int) -> String { "\(n) \(czPlural(n, "soubor", "soubory", "souborů"))" }

    private var header: some View {
        let items = model.groups.flatMap(\.items)
        let warned = items.filter { $0.warning != nil }.count
        return VStack(alignment: .leading, spacing: 3) {
            Text("Soubory k označení jako viewed").font(.title3.bold())
            Text("Asistent vybral \(files(items.count)). Zkontroluj je a označ po skupinách nebo najednou. "
                 + (warned == 0 ? "" : "\(files(warned)) s oranžovým upozorněním \(czPlural(warned, "není předvybraný", "nejsou předvybrané", "není předvybraných"))."))
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }

    // MARK: Groups

    private var groupList: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(model.groups) { g in groupRow(g) }
            }
            .padding(8)
        }
        .background(Color.primary.opacity(0.04))
    }

    private func groupRow(_ g: FileTriageModel.Group) -> some View {
        let pending = session.triagePending(model, only: g.id).count
        let viewed = g.items.filter { isViewed($0.path) }.count
        let lines = g.items.reduce(0) { $0 + $1.additions + $1.deletions }
        let paths = g.items.map(\.path)
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { paths.allSatisfy(model.selected.contains) },
                                     set: { if $0 { model.selected.formUnion(paths) } else { model.selected.subtract(paths) } }))
                .toggleStyle(.checkbox).labelsHidden().help("Vybrat celou skupinu")
            Button { model.show(g) } label: {
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(g.title).lineLimit(2)
                        Text(viewed == g.items.count ? "\(files(g.items.count)) · hotovo"
                             : "\(pending) z \(files(g.items.count)) · \(lines) \(czPlural(lines, "řádek", "řádky", "řádků"))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if viewed == g.items.count {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(g.title)
        }
        .padding(.vertical, 5).padding(.horizontal, 8)
        .background(g.id == model.currentGroupId ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    // MARK: Files

    private func isViewed(_ path: String) -> Bool {
        session.fullFile(for: path).map { session.viewState($0) == .viewed } ?? false
    }

    @ViewBuilder
    private var fileList: some View {
        if let g = model.currentGroup {
            let pending = session.triagePending(model, only: g.id).count
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(g.title).font(.headline)
                    if !g.reason.isEmpty { Text(g.reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                    let verified = g.items.filter { $0.kind.isVerifiedTrivial }.count
                    Label(verified == g.items.count ? "Aplikace ověřila z diffu, že jde jen o drobné změny."
                          : "Aplikace z diffu ověřila \(verified) z \(g.items.count), zbytek posoudil asistent.",
                          systemImage: verified == g.items.count ? "checkmark.seal" : "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Označit \(files(pending)) jako viewed") { mark(only: g.id) }
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                        .help("Označí jen tuto skupinu a přejde na další (⇧⌘⏎).")
                        .disabled(pending == 0)
                }
                .padding(10)
                Divider()
                List(selection: $model.currentPath) {
                    ForEach(g.items) { item in fileRow(item).tag(item.path) }
                }
                .listStyle(.plain)
                .focused($listFocused)
                .onKeyPress(.space) {
                    guard let p = model.currentPath else { return .ignored }
                    model.toggle(p); return .handled
                }
                .id(g.id)
            }
        } else {
            Text("Žádný z vybraných souborů už v PR není.").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileRow(_ i: TriageItem) -> some View {
        let viewed = isViewed(i.path)
        let path = i.path as NSString
        return HStack(spacing: 8) {
            if viewed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Už je viewed").frame(width: 16)
            } else {
                Toggle("", isOn: Binding(get: { model.selected.contains(i.path) }, set: { _ in model.toggle(i.path) }))
                    .toggleStyle(.checkbox).labelsHidden().frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(i.status.letter).font(.caption.monospaced().bold()).foregroundStyle(.secondary)
                    Text(path.lastPathComponent).lineLimit(1).truncationMode(.middle)
                }
                Text(path.deletingLastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                switch i.warning {
                case .changedSince?:
                    Text("změněn od odpovědi asistenta").font(.caption2).foregroundStyle(.orange)
                case .large(let n)?:
                    Text("\(n) změněných řádků – projdi si ho").font(.caption2).foregroundStyle(.orange)
                case nil:
                    if let l = i.kind.label {
                        Text(l).font(.caption2).foregroundStyle(i.kind.isVerifiedTrivial ? Color.green : .secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            Text("+\(i.additions)").font(.caption.monospacedDigit()).foregroundStyle(Color(nsColor: Theme.viewedGreen))
            Text("−\(i.deletions)").font(.caption.monospacedDigit()).foregroundStyle(.red)
        }
        .opacity(viewed ? 0.55 : 1)
        .help(i.path)
    }

    // MARK: Diff preview

    /// Hunks up to about this many lines are shown; the rest is one click away in the diff.
    private static let previewLines = 600

    @ViewBuilder
    private var preview: some View {
        if let p = model.currentPath, let f = session.fullFile(for: p) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(f.status == .renamed ? "\(f.oldPath) → \(f.newPath)" : p)
                        .font(.callout.monospaced()).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Button("Ukázat v diffu") {
                        session.reveal(path: p, line: f.hunks.first?.newStart ?? 0, side: .right)
                        dismiss()
                    }
                    .buttonStyle(.link)
                    .help("Zavře okno a skočí na soubor. K výběru se vrátíš tlačítkem v chatu.")
                }
                .padding(10)
                Divider()
                if f.hunks.isEmpty {
                    Text(session.changeKind(f).label.map { "Bez textového diffu – \($0)." } ?? "Bez textového diffu.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    hunks(f)
                }
            }
            .id(p)
        } else {
            Text("Vyber soubor.").foregroundStyle(.secondary)
        }
    }

    private func hunks(_ f: FileDiff) -> some View {
        var budget = Self.previewLines
        var shown: [Hunk] = []
        for var h in f.hunks where budget > 0 {
            h.lines = Array(h.lines.prefix(budget))
            budget -= h.lines.count
            shown.append(h)
        }
        let hidden = f.lineCount - shown.reduce(0) { $0 + $1.lines.count }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, h in
                    Text(h.header).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    ExcerptView(lines: h.lines.enumerated().map { i, l in
                        ExcerptLine(id: i, number: Int(l.kind == .deletion ? l.oldNumber : l.newNumber), kind: l.kind, text: l.text,
                                    highlighted: false)
                    })
                }
                if hidden > 0 {
                    Text("… a dalších \(hidden) řádků. Celý diff otevře „Ukázat v diffu“.").font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(10)
        }
    }

    // MARK: Footer

    private var footer: some View {
        let pending = session.triagePending(model).count
        return HStack {
            if let r = model.lastResult {
                Label(r, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
                if session.lastBulk != nil { Button("Vrátit", action: undo).buttonStyle(.link) }
            } else {
                Text("↑↓ soubory · mezerník vybere / zruší").font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            Button("Zavřít") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Označit vše: \(files(pending))") { mark(only: nil) }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(pending == 0)
        }
        .padding()
    }

    /// Marks the selected files and keeps the sheet open for the next group.
    private func mark(only: UUID?) {
        let paths = session.triagePending(model, only: only)
        guard !paths.isEmpty else { return }
        session.setViewedUndoable(paths, true)
        model.lastResult = "Označeno \(files(paths.count)) jako viewed"
        if only != nil, session.triagePending(model, only: only).isEmpty { 
            model.advance { !session.triagePending(model, only: $0.id).isEmpty }
        }
    }

    private func undo() {
        session.undoBulk()
        model.lastResult = nil
    }
}
