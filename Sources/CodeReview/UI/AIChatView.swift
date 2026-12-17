import SwiftUI

struct AIChatView: View {
    @Bindable var session: ReviewSession
    @State private var input = ""
    @FocusState private var focused: Bool
    @State private var showTools = false
    // Only to refresh the header when the provider or model changes in Settings.
    @AppStorage(AIProvider.defaultsKey) private var providerRaw = ""
    @AppStorage(ClaudeAgent.defaultsModelKey) private var claudeModel = ""
    @AppStorage(CopilotAgent.defaultsModelKey) private var copilotModel = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(AIProvider.current.title, systemImage: "sparkles").font(.headline)
                Text(AIProvider.current.model).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Toggle("Nástroje", isOn: $showTools).toggleStyle(.checkbox).font(.caption)
                Button { session.resetAI() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless)
                    .help("Nová konverzace (zapomene kontext)")
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if session.state.aiMessages.isEmpty { intro }
                        ForEach(session.state.aiMessages.filter { showTools || $0.role != .tool }) { m in
                            MessageView(message: m, session: session).id(m.id)
                        }
                        if session.aiRunning {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(session.aiStatus).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .id("running")
                        }
                    }
                    .padding(10)
                }
                .onChange(of: session.state.aiMessages.count) { _, _ in
                    if let last = session.state.aiMessages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if let sel = session.selectionForAI {
                    HStack(alignment: .top) {
                        Image(systemName: "text.quote")
                        Text(sel).font(.caption.monospaced()).lineLimit(4)
                        Spacer()
                        Button { session.selectionForAI = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                    .padding(6)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }
                ZStack(alignment: .topLeading) {
                    if input.isEmpty {
                        Text("Např. „Našel jsem tu fixní šířku na celou komponentu ve SwiftUI. Najdi mi další takové komponenty, kde je to nejspíš špatně.“")
                            .foregroundStyle(.tertiary).padding(.top, 1).padding(.leading, 5)
                    }
                    TextEditor(text: $input)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .focused($focused)
                        .frame(minHeight: 60, maxHeight: 160)
                        .onKeyPress(.return, phases: .down) { press in
                            if press.modifiers.contains(.shift) { return .ignored }
                            send(); return .handled
                        }
                }
                HStack {
                    Text("⏎ odeslat · ⇧⏎ nový řádek").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                    if session.aiRunning {
                        Button("Zastavit", role: .destructive) { session.cancelAI() }
                    } else {
                        Button("Odeslat") { send() }
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .padding(10)
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusAI)) { _ in focused = true }
        .onAppear(perform: consumeInsert)
        .onChange(of: session.pendingAIInsert) { _, _ in consumeInsert() }
    }

    private func consumeInsert() {
        guard let t = session.pendingAIInsert else { return }
        session.pendingAIInsert = nil
        if !input.isEmpty, !input.hasSuffix(" "), !input.hasSuffix("\n") { input += " " }
        input += t
        focused = true
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(AIProvider.current.title) vidí checkout PR, seznam změněných souborů a celý diff. Pamatuje si kontext celé konverzace (i po restartu aplikace).")
            Text("Tip: označ řádky v diffu a zmáčkni **a** – výběr se přiloží jako kontext. Když asistent najde konkrétní místa, otevře se okno pro hromadné komentování.")
            Text("Zkus třeba „Najdi soubory, kde se nezměnilo nic důležitého“ – nabídne je po skupinách k označení jako viewed.")
            Text("Můžeš odkázat i na jiný PR nebo repozitář: „Řeší tenhle PR připomínky z [adresa PR]?“ – aplikace ho asistentovi stáhne.")
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    private func send() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !session.aiRunning else { return }
        input = ""
        session.askAI(t)
    }
}

struct MessageView: View {
    var message: AIMessage
    var session: ReviewSession

    var body: some View {
        switch message.role {
        case .user:
            Text(message.text)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                Text(LocalizedStringKey(message.text)).textSelection(.enabled)
                if let f = message.findings, !f.isEmpty {
                    Button {
                        session.openBulkReview(message)
                    } label: {
                        let groups = FindingGroup.make(f).count
                        Label("Zobrazit \(f.count) \(czPlural(f.count, "nález", "nálezy", "nálezů"))"
                              + (groups > 1 ? " v \(groups) skupinách" : "") + " – hromadné komentování", systemImage: "checklist")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if message.fileGroups == nil, let f = message.findings, !f.isEmpty {
                    let n = Set(f.map(\.path)).count
                    Button { session.openFileTriage(message) } label: {
                        Label("Projít \(n) \(czPlural(n, "soubor", "soubory", "souborů")) – označit jako viewed", systemImage: "eye")
                    }
                }
                if let g = message.fileGroups, !g.isEmpty {
                    let n = g.reduce(0) { $0 + $1.files.count }
                    Button { session.openFileTriage(message) } label: {
                        Label("Projít \(n) \(czPlural(n, "soubor", "soubory", "souborů"))"
                              + (g.count > 1 ? " v \(g.count) skupinách" : "") + " – označit jako viewed", systemImage: "eye")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        case .tool:
            Text("⚙︎ " + message.text).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(3)
        case .error:
            Label(message.text, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
        case .info:
            Text(message.text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
    }
}
