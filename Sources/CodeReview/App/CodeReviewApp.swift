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
                PullListView { ref in open(ref) }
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
        let list = PullList.shared
        list.lastOpened = ref.id
        let (s, isNew) = OpenReviews.shared.open(ref)
        if isNew {
            Task { await s.load() }
        } else {
            let head = list.pulls.first { $0.ref == ref }?.headSha
            s.resume(known: head.flatMap { h in list.loadedAt.map { (h, $0) } })
        }
        session = s
    }
}
