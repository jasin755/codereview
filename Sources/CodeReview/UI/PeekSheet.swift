import AppKit
import SwiftUI

/// "Peek definition" – a small code browser over the PR head checkout. ⌘-click jumps further, ← goes back.
struct PeekSheet: View {
    var session: ReviewSession
    @Bindable var model: PeekModel
    /// Embedded in another view (the whole-file modal) instead of being its own sheet.
    var embedded: Embedding? = nil
    @Environment(\.dismiss) private var dismiss

    struct Embedding {
        /// Closes just the peek panel.
        var close: () -> Void
        /// "Ukázat v diffu": closes the host too.
        var closeAll: () -> Void
        /// The file the host shows, and how to jump there instead of peeking.
        var hostPath: String
        var showInHost: (Int) -> Void
    }

    private func close() { if let embedded { embedded.close() } else { dismiss() } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                sidebar
                    .frame(minWidth: 240, idealWidth: 300, maxWidth: 420)
                codeArea
                    .frame(minWidth: 500)
            }
        }
        .frame(minWidth: embedded == nil ? 1100 : nil, idealWidth: embedded == nil ? 1250 : nil,
               maxWidth: embedded == nil ? nil : .infinity,
               minHeight: embedded == nil ? 720 : nil, idealHeight: embedded == nil ? 820 : nil,
               maxHeight: embedded == nil ? nil : .infinity)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { _ = model.stack.popLast() } label: { Image(systemName: "chevron.backward") }
                .disabled(model.stack.count <= 1)
                .keyboardShortcut("[", modifiers: .command)
                .help("Zpět (⌘[)")
            VStack(alignment: .leading, spacing: 2) {
                Text(model.current?.title ?? model.query).font(.headline.monospaced())
                if let c = model.current {
                    Text("\(c.path):\(c.line)").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Spacer()
            if let msg = model.message, model.current != nil {
                Label(msg, systemImage: "info.circle").font(.caption).foregroundStyle(.orange).lineLimit(2).frame(maxWidth: 360)
            } else {
                Text("⌘-klik / dvojklik na symbol = další skok").font(.caption).foregroundStyle(.tertiary)
            }
            Button("Najít použití „\(model.query)“") { session.findUsages(model.query, in: model) }
            if let c = model.current, let embedded, c.path == embedded.hostPath {
                Button("Ukázat v celém souboru") { embedded.showInHost(c.line); embedded.close() }
            }
            if let c = model.current, session.isChangedFile(c.path) {
                Button("Ukázat v diffu") {
                    session.reveal(path: c.path, line: c.line, side: .right)
                    if let embedded { embedded.closeAll() } else { dismiss() }
                }
            }
            if let c = model.current {
                Button("Otevřít v Xcode") { session.openInEditor(path: c.path, line: c.line) }
            }
            Button(embedded == nil ? "Zavřít" : "Zpět na soubor") { close() }.keyboardShortcut(.cancelAction)
        }
        .padding(10)
    }

    private var sidebar: some View {
        List {
            if !model.candidates.isEmpty {
                Section("Definice „\(model.query)“ (\(model.candidates.count))") {
                    ForEach(model.candidates) { s in
                        Button { session.open(s, in: model) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(s.kind.rawValue).font(.caption2.bold()).foregroundStyle(.purple)
                                    Text(s.qualifiedName).font(.callout.monospaced()).lineLimit(1)
                                }
                                Text("\(s.path):\(s.line)").font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isCurrent(s.path, s.line) ? Color.accentColor.opacity(0.15) : Color.clear)
                    }
                }
            }
            if model.usagesLoading {
                Section("Použití") { ProgressView().controlSize(.small) }
            } else if let usages = model.usages {
                Section("Použití „\(model.query)“ (\(usages.count))") {
                    ForEach(usages) { u in
                        Button { session.open(u, in: model) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    if session.isChangedFile(u.path) {
                                        Circle().fill(Color.orange).frame(width: 6, height: 6).help("Soubor je změněný v PR")
                                    }
                                    Text("\(u.path.split(separator: "/").last ?? ""):\(u.line)").font(.caption.monospaced().bold())
                                }
                                Text(u.text).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isCurrent(u.path, u.line) ? Color.accentColor.opacity(0.15) : Color.clear)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func isCurrent(_ path: String, _ line: Int) -> Bool {
        model.current?.path == path && model.current?.line == line
    }

    @ViewBuilder
    private var codeArea: some View {
        if let c = model.current {
            CodeFileView(lines: model.lines(for: c.path, root: session.repo?.worktreeDir),
                         path: c.path, target: c.line, changed: session.changedLines(c.path),
                         canNavigate: { session.isNavigable($0) }) { hit, line in
                session.navigate(hit, fromPath: c.path, line: line, in: model)
            }
            .id(c)
        } else if model.pending != nil {
            VStack(spacing: 12) {
                ProgressView()
                Text("Čekám na index symbolů – „\(model.query)“ otevřu hned, jak bude hotový.")
                Text(session.indexStatus).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "questionmark.circle").font(.largeTitle).foregroundStyle(.secondary)
                Text(model.message ?? "Nic nenalezeno").multilineTextAlignment(.center).frame(maxWidth: 420)
                HStack {
                    Button("Najít použití v repozitáři") { session.findUsages(model.query, in: model) }
                    Button("Hledat v dokumentaci Apple") {
                        let q = model.query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? model.query
                        NSWorkspace.shared.open(URL(string: "https://developer.apple.com/search/?q=\(q)")!)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// AppKit code view: draws only visible lines, ⌘-click on an identifier calls `onSymbol`.
struct CodeFileView: NSViewRepresentable {
    var lines: [String]
    var path: String
    var target: Int
    var changed: Set<Int>
    var canNavigate: (SymbolIndex.WordHit) -> Bool
    var onSymbol: (SymbolIndex.WordHit, Int) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        let doc = CodeDocView()
        scroll.documentView = doc
        configure(doc, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let doc = scroll.documentView as? CodeDocView else { return }
        doc.onSymbol = onSymbol
        doc.canNavigate = canNavigate
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? CodeDocView)?.teardown()
    }

    private func configure(_ doc: CodeDocView, scroll: NSScrollView) {
        doc.lines = lines
        doc.ext = (path as NSString).pathExtension.lowercased()
        doc.target = target
        doc.changed = changed
        doc.onSymbol = onSymbol
        doc.canNavigate = canNavigate
        let maxChars = min(lines.reduce(0) { max($0, $1.count) }, 400)
        doc.frame = NSRect(x: 0, y: 0, width: max(800, CodeDocView.textX + CGFloat(maxChars + 4) * Theme.charWidth + 40),
                           height: CGFloat(lines.count) * CodeDocView.lineH + 12)
        DispatchQueue.main.async {
            let y = max(0, CGFloat(target - 1) * CodeDocView.lineH - scroll.contentSize.height * 0.3)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
}

final class CodeDocView: NSView {
    static let lineH: CGFloat = 18
    static let textX: CGFloat = 70
    var lines: [String] = []
    var ext = "swift"
    var target = 0
    var changed = Set<Int>()
    var onSymbol: ((SymbolIndex.WordHit, Int) -> Void)?
    var canNavigate: ((SymbolIndex.WordHit) -> Bool)?
    private var link: (line: Int, start: Int, length: Int)?
    private var flagsMonitor: Any?
    private var moveArea: NSTrackingArea?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, flagsMonitor == nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            self?.updateLink(windowPoint: self?.window?.mouseLocationOutsideOfEventStream, flags: e.modifierFlags)
            return e
        }
    }

    func teardown() {
        if let m = flagsMonitor { NSEvent.removeMonitor(m) }
        flagsMonitor = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let moveArea { removeTrackingArea(moveArea) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        moveArea = a
    }

    override func mouseMoved(with event: NSEvent) { updateLink(windowPoint: event.locationInWindow, flags: event.modifierFlags) }
    override func mouseExited(with event: NSEvent) { updateLink(windowPoint: nil, flags: []) }

    private func hit(at p: NSPoint) -> (SymbolIndex.WordHit, Int)? {
        let i = Int((p.y - 6) / Self.lineH)
        guard i >= 0, i < lines.count, p.x >= Self.textX else { return nil }
        let expanded = lines[i].replacingOccurrences(of: "\t", with: "    ")
        guard let h = SymbolIndex.word(in: expanded, at: Int((p.x - Self.textX) / Theme.charWidth)) else { return nil }
        return (h, i + 1)
    }

    private func updateLink(windowPoint: NSPoint?, flags: NSEvent.ModifierFlags) {
        var new: (line: Int, start: Int, length: Int)?
        if (flags.contains(.command) || UserDefaults.standard.bool(forKey: "CR_LINKS_WITHOUT_CMD")), let wp = windowPoint, let (h, line) = hit(at: convert(wp, from: nil)),
           canNavigate?(h) ?? true {
            new = (line, h.start, h.length)
        }
        if new?.line == link?.line && new?.start == link?.start { return }
        if let old = link { setNeedsDisplay(rect(forLine: old.line)) }
        link = new
        if let n = new { setNeedsDisplay(rect(forLine: n.line)); NSCursor.pointingHand.set() } else { NSCursor.iBeam.set() }
    }

    private func rect(forLine n: Int) -> NSRect {
        NSRect(x: 0, y: 6 + CGFloat(n - 1) * Self.lineH, width: bounds.width, height: Self.lineH)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        let first = max(0, Int((dirtyRect.minY - 6) / Self.lineH))
        let last = min(lines.count - 1, Int((dirtyRect.maxY - 6) / Self.lineH) + 1)
        guard first <= last else { return }
        let numAttrs: [NSAttributedString.Key: Any] = [.font: Theme.smallFont, .foregroundColor: Theme.lineNumber]
        for i in first...last {
            let n = i + 1
            let y = 6 + CGFloat(i) * Self.lineH
            let rowRect = NSRect(x: dirtyRect.minX, y: y, width: dirtyRect.width, height: Self.lineH)
            if n == target {
                Theme.accent.withAlphaComponent(0.22).setFill(); rowRect.fill()
            } else if changed.contains(n) {
                Theme.addBg.setFill(); rowRect.fill()
            }
            if changed.contains(n) {
                Theme.viewedGreen.setFill()
                NSRect(x: 56, y: y, width: 3, height: Self.lineH).fill()
            }
            let num = String(n) as NSString
            let w = num.size(withAttributes: numAttrs).width
            num.draw(at: NSPoint(x: 50 - w, y: y + 2), withAttributes: numAttrs)
            Highlighter.attributed(lines[i], ext: ext).draw(at: NSPoint(x: Self.textX, y: y + 1))
            if let l = link, l.line == n {
                let r = NSRect(x: Self.textX + CGFloat(l.start) * Theme.charWidth, y: y,
                               width: CGFloat(l.length) * Theme.charWidth, height: Self.lineH)
                Theme.accent.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: -1, dy: 0), xRadius: 3, yRadius: 3).fill()
                Theme.accent.setFill()
                NSRect(x: r.minX, y: r.maxY - 2.5, width: r.width, height: 1.5).fill()
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .iBeam)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard event.modifierFlags.contains(.command) || event.clickCount == 2, let (h, line) = hit(at: p) else {
            super.mouseDown(with: event); return
        }
        link = nil
        onSymbol?(h, line)
    }
}
