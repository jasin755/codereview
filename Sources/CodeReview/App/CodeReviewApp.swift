import AppKit
import SwiftUI

@main
struct CodeReviewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("Code Review", id: "main") {
            RootView()
                .frame(minWidth: 1100, minHeight: 700)
        }
        .windowToolbarStyle(.unified)
        .commands {
            NewWindowCommand()
        }

        Settings {
            SettingsView()
        }
    }
}

struct NewWindowCommand: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Nové okno") { openWindow(id: "main") }
                .keyboardShortcut("n")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Always start with a fresh window (restored-but-empty window state left the app windowless).
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        WindowLayout.dropOversizedSavedColumns()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct RootView: View {
    @State private var session: ReviewSession?
    /// `-CR_OPEN <url>` opens a PR right away (handy for testing).
    private static var autoOpen: String? = UserDefaults.standard.string(forKey: "CR_OPEN")

    var body: some View {
        Group {
            if let session {
                ReviewView(session: session, close: { self.session = nil })
            } else {
                StartView { ref in open(ref) }
            }
        }
        .onAppear {
            if let u = Self.autoOpen, let ref = PRRef.parse(u) {
                Self.autoOpen = nil
                open(ref)
            }
        }
    }

    private func open(_ ref: PRRef) {
        let s = ReviewSession(pr: ref)
        session = s
        Task { await s.load() }
    }
}

struct StartView: View {
    var open: (PRRef) -> Void
    @State private var input = ""
    @State private var recents = RecentPRs.load()
    @State private var hasGitHub = true
    @State private var hasAI = AIProvider.current.isConfigured

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 54)).foregroundStyle(.tint)
            Text("Code Review pro obří PR").font(.largeTitle.bold())
            Text("Diff se počítá lokálně přes git – bez limitu 3000 souborů, s pamětí zobrazených souborů a AI asistentem.")
                .foregroundStyle(.secondary)
            HStack {
                TextField("URL pull requestu", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 520)
                    .onSubmit(submit)
                Button("Otevřít", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(PRRef.parse(input) == nil)
            }
            if !hasGitHub || !hasAI {
                VStack(alignment: .leading, spacing: 6) {
                    if !hasGitHub { Label("Chybí GitHub token – nastav ho v Nastavení (⌘,)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    if !hasAI { Label("\(AIProvider.current == .claude ? "Chybí Claude token (`claude setup-token`)" : "Chybí Copilot CLI") – AI asistent nepoběží", systemImage: "sparkles").foregroundStyle(.secondary) }
                    SettingsLink { Text("Otevřít Nastavení…") }
                }
            }
            if !recents.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nedávné").font(.headline)
                    ForEach(recents) { r in
                        Button {
                            open(r.ref)
                        } label: {
                            HStack {
                                Text(r.ref.id).monospaced().foregroundStyle(.secondary)
                                Text(r.title).lineLimit(1)
                                Spacer()
                                Text(r.opened, style: .relative).foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 620)
                .padding()
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            hasGitHub = await Secrets.githubToken() != nil
            hasAI = AIProvider.current.isConfigured
        }
    }

    private func submit() {
        if let r = PRRef.parse(input) { open(r) }
    }
}
