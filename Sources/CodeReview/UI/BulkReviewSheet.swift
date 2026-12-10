import SwiftUI

/// Bulk commenting of AI findings: groups on the left, the selected group's comment and places on the right.
struct BulkReviewSheet: View {
    var session: ReviewSession
    @Bindable var model: BulkReviewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                sidebar.frame(width: 300)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: 1140, height: 780)
        .onAppear { if model.needsGrouping { regroup() } }
        .onDisappear { session.saveBulkReview(model) }
    }

    private func regroup() { Task { await session.regroupBulkReview(model) } }

    // MARK: Header

    private var header: some View {
        let n = model.findings.count, g = model.groups.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Nálezy od Clauda").font(.title3.bold())
                    Text("\(n) \(czPlural(n, "nález", "nálezy", "nálezů")) v \(g) \(czPlural(g, "skupině", "skupinách", "skupinách")). "
                         + "Každá skupina má jeden komentář, který se přidá ke všem jejím zaškrtnutým místům.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.grouping {
                    ProgressView().controlSize(.small)
                    Text("Claude třídí nálezy do skupin…").font(.callout).foregroundStyle(.secondary)
                } else if n > 1 {
                    Button("Seskupit znovu pomocí Clauda") { regroup() }
                        .help("Claude znovu rozdělí nálezy podle druhu problému a navrhne komentář pro každou skupinu. Přepíše současné skupiny.")
                }
            }
            if let e = model.groupingError {
                Text("Seskupení se nepovedlo: \(e)").font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding()
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.groups) { g in
                        groupRow(g)
                            .contextMenu { mergeMenuItems(g) }
                    }
                }
                .padding(8)
            }
            Divider()
            HStack {
                Button("Vybrat vše") { for g in model.groups { model.setSelected(true, group: g.id) } }
                Button("Zrušit výběr") { model.selected = [] }
                Spacer()
            }
            .controlSize(.small)
            .padding(8)
        }
        .background(Color.primary.opacity(0.04))
    }

    private func groupRow(_ g: FindingGroup) -> some View {
        let sel = model.selectedFindings(in: g).count
        return HStack(alignment: .center, spacing: 8) {
            Toggle("", isOn: Binding(get: { model.isFullySelected(g) }, set: { model.setSelected($0, group: g.id) }))
                .toggleStyle(.checkbox).labelsHidden()
                .help("Zahrnout celou skupinu")
            VStack(alignment: .leading, spacing: 1) {
                Text(g.title.isEmpty ? "Bez názvu" : g.title).lineLimit(2)
                Text("\(sel) z \(g.findings.count) \(czPlural(g.findings.count, "místa", "míst", "míst"))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            statusIcon(g, selected: sel)
        }
        .opacity(sel == 0 && !model.isApplied(g) ? 0.55 : 1)
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(g.id == model.currentGroupId ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { model.currentGroupId = g.id }
    }

    @ViewBuilder
    private func statusIcon(_ g: FindingGroup, selected: Int) -> some View {
        if model.isApplied(g) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Komentáře přidány")
        } else if selected > 0 && !model.hasComment(g) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).help("Chybí komentář")
        }
    }

    @ViewBuilder
    private func mergeMenuItems(_ g: FindingGroup) -> some View {
        let others = model.groups.filter { $0.id != g.id }
        if others.isEmpty {
            Text("Žádná další skupina")
        } else {
            Section("Sloučit do skupiny") {
                ForEach(others) { o in Button(o.title) { model.merge(g.id, into: o.id) } }
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let g = model.currentGroup {
            let sel = model.selectedFindings(in: g).count
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    TextField("Název skupiny", text: Binding(get: { g.title }, set: { model.rename(g.id, to: $0) }))
                        .textFieldStyle(.plain)
                        .font(.title3.bold())
                    Menu("Sloučit do…") { mergeMenuItems(g) }
                        .fixedSize()
                        .disabled(model.groups.count < 2)
                }
                TextEditor(text: Binding(get: { g.comment }, set: { model.setComment($0, for: g.id) }))
                    .font(.body)
                    .frame(height: 96)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .overlay(alignment: .topLeading) {
                        if g.comment.isEmpty {
                            Text("Komentář pro tuto skupinu…").foregroundStyle(.tertiary)
                                .padding(.horizontal, 5).allowsHitTesting(false)
                        }
                    }
                Text(sel == 0 ? "V této skupině není nic zaškrtnuto – komentář se nepřidá."
                              : "Komentář se přidá k \(sel) \(czPlural(sel, "zaškrtnutému místu", "zaškrtnutým místům", "zaškrtnutým místům")) této skupiny.")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(g.findings) { f in card(f, group: g) }
                    }
                    .padding(.bottom, 4)
                }
            }
            .padding()
            .id(g.id)
        } else {
            Text("Vyber skupinu vlevo.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func card(_ f: Finding, group: FindingGroup) -> some View {
        let ex = session.excerpt(path: f.path, side: f.side, line: f.line, endLine: f.endLine, radius: 3)
        let isSelected = model.selected.contains(f.id)
        let suggestion = (f.suggestedComment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Toggle(isOn: Binding(get: { isSelected }, set: { if $0 { model.selected.insert(f.id) } else { model.selected.remove(f.id) } })) {
                    Text("\(f.path):\(f.line)\(f.endLine.map { "–\($0)" } ?? "")").font(.callout.monospaced().bold())
                }
                .toggleStyle(.checkbox)
                if !ex.inDiff { badge("mimo diff", .orange) }
                if model.applied.contains(f.id) { badge("komentář přidán", .green) }
                Spacer()
                Menu("Přesunout") {
                    ForEach(model.groups.filter { $0.id != group.id }) { g in
                        Button(g.title) { model.move(f.id, to: g.id) }
                    }
                    if group.findings.count > 1 {
                        Divider()
                        Button("Do nové skupiny") { model.move(f.id, to: nil) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.groups.count < 2 && group.findings.count < 2)
                Button("Ukázat v diffu") {
                    session.reveal(path: f.path, line: f.line, side: f.side)
                    dismiss()
                }
                .buttonStyle(.link)
            }
            if !f.reason.isEmpty { Text(f.reason).font(.callout).textSelection(.enabled) }
            if !suggestion.isEmpty, suggestion != group.comment.trimmingCharacters(in: .whitespacesAndNewlines) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Návrh pro toto místo: \(suggestion)").font(.caption).foregroundStyle(.secondary)
                    Button("Použít pro skupinu") { model.setComment(suggestion, for: group.id) }
                        .buttonStyle(.link).font(.caption)
                }
            }
            if ex.lines.isEmpty {
                Text("Kód se nepodařilo dohledat (zkontroluj cestu / číslo řádku).").font(.caption).foregroundStyle(.secondary)
            } else {
                ExcerptView(lines: ex.lines)
            }
        }
        .padding(10)
        .background(isSelected ? Color.accentColor.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
        .opacity(isSelected ? 1 : 0.6)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption).padding(.horizontal, 6).background(color.opacity(0.2), in: Capsule())
    }

    // MARK: Footer

    private var footer: some View {
        let ready = model.readyGroups
        let places = ready.reduce(0) { $0 + model.selectedFindings(in: $1).count }
        let pending = model.pendingGroups
        let what = "\(ready.count) \(czPlural(ready.count, "komentář", "komentáře", "komentářů")) k \(places) \(czPlural(places, "místu", "místům", "místům"))"
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(ready.isEmpty ? "Nic k přidání" : "Připraveno: \(what)").font(.headline)
                if let first = pending.first {
                    Button("\(pending.count) \(czPlural(pending.count, "skupina čeká", "skupiny čekají", "skupin čeká")) na komentář – ukázat") {
                        model.currentGroupId = first.id
                    }
                    .buttonStyle(.link).font(.caption).tint(.orange)
                }
            }
            Spacer()
            Button("Zavřít") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Přidat \(what)") {
                session.applyBulkReview(model)
                // Groups that still wait for a comment keep the sheet open instead of being skipped silently.
                if let next = model.pendingGroups.first { model.currentGroupId = next.id } else { dismiss() }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent)
            .disabled(ready.isEmpty)
        }
        .padding()
    }
}
