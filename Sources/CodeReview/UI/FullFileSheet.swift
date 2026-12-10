import AppKit
import SwiftUI

/// Modal with the whole PR-head file and the PR's changes marked in place – for the context around a change.
struct FullFileSheet: View {
    var session: ReviewSession
    var request: FullFileRequest
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [FullFileLine]?
    @State private var error: String?
    @State private var showDeleted = true
    @State private var scroll = FullFileScroll(index: 0, token: 0)
    @State private var currentChange = 0
    /// Comment editor opened from this modal (a sheet on top of it, so the file stays open).
    @State private var commentRequest: CommentDraftRequest?
    /// Size of the review window behind the sheet, read once – the sheet fills most of it.
    @State private var hostSize = NSApp.mainWindow?.frame.size ?? CGSize(width: 1300, height: 900)

    private var file: FileDiff? { session.fullFile(for: request.path) }
    private var shown: [FullFileLine] { (lines ?? []).filter { showDeleted || $0.kind != .deletion } }
    /// Index of the first line of every block of changes.
    private var changeStarts: [Int] {
        let l = shown
        return l.indices.filter { l[$0].kind != .context && ($0 == 0 || l[$0 - 1].kind == .context) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
                // The comment editor floats over the code (a sheet on top of this sheet is unreliable on macOS).
                .overlay(alignment: .bottom) {
                    if let req = commentRequest {
                        CommentEditorSheet(session: session, request: req, onClose: { commentRequest = nil })
                            .id(req.id)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                            .shadow(radius: 12)
                            .padding(.bottom, 16)
                    }
                }
        }
        .frame(width: max(900, hostSize.width - 80), height: max(560, hostSize.height - 110))
        .task {
            do {
                lines = try await session.loadFullFile(path: request.path)
                jumpToInitialLine()
            } catch { self.error = error.localizedDescription }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Celý soubor").font(.headline)
                HStack(spacing: 8) {
                    Text(request.path).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.head)
                    if let f = file {
                        Text("+\(f.additions)").foregroundStyle(Color(nsColor: Theme.viewedGreen))
                        Text("−\(f.deletions)").foregroundStyle(.red)
                    }
                }
                .font(.callout)
                Text("Komentář: klik na číslo řádku (nebo označ řádky a stiskni c) · klik na ikonku upraví existující komentář")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Smazané řádky", isOn: $showDeleted)
                .toggleStyle(.checkbox)
                .help("Zobrazit i řádky, které PR odstranil (červeně, na původním místě)")
                .onChange(of: showDeleted) { _, _ in jump(toChange: min(currentChange, max(0, changeStarts.count - 1))) }
            let starts = changeStarts
            HStack(spacing: 4) {
                Button { jump(toChange: currentChange - 1) } label: { Image(systemName: "chevron.up") }
                    .keyboardShortcut(.upArrow, modifiers: .option)
                    .help("Předchozí změna (⌥↑)")
                    .disabled(currentChange <= 0)
                Text(starts.isEmpty ? "Bez změn" : "Změna \(currentChange + 1) z \(starts.count)")
                    .font(.callout.monospacedDigit()).frame(minWidth: 96)
                Button { jump(toChange: currentChange + 1) } label: { Image(systemName: "chevron.down") }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                    .help("Další změna (⌥↓)")
                    .disabled(currentChange >= starts.count - 1)
            }
            Button("Otevřít v Xcode") {
                let l = shown.indices.contains(scroll.index) ? shown[scroll.index] : nil
                session.openInEditor(path: request.path, line: max(1, l?.new ?? 1))
            }
            Button("Zavřít") { dismiss() }.keyboardShortcut(commentRequest == nil ? .cancelAction : nil)
        }
        .padding(12)
    }

    @ViewBuilder
    private var content: some View {
        if let error {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text("Soubor se nepodařilo načíst").font(.headline)
                Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } else if lines == nil {
            ProgressView("Načítám soubor…")
        } else {
            FullFileView(lines: shown, ext: (request.path as NSString).pathExtension.lowercased(), scroll: scroll,
                         markers: markers, onComment: comment(rows:), onMarker: open(_:))
        }
    }

    // MARK: Comments

    /// Drafts and GitHub threads by displayed line index (deleted lines carry base-side comments).
    private var markers: [Int: FullFileMarker] {
        let l = shown
        var right: [Int: Int] = [:], left: [Int: Int] = [:]
        for (i, x) in l.enumerated() {
            if x.kind != .deletion, x.new > 0 { right[x.new] = i }
            if x.kind == .deletion { left[x.old] = i } else if x.kind == .context, left[x.old] == nil { left[x.old] = i }
        }
        var m: [Int: FullFileMarker] = [:]
        for c in session.state.comments where c.path == request.path {
            if let i = (c.side == .left ? left : right)[c.line] { m[i, default: FullFileMarker()].drafts.append(c) }
        }
        for t in session.threads where t.path == request.path {
            if let line = t.line, let i = (t.side == .left ? left : right)[line] { m[i, default: FullFileMarker()].threads.append(t) }
        }
        return m
    }

    /// New comment on displayed lines; the side follows the first line (removed line → base side).
    private func comment(rows: ClosedRange<Int>) {
        guard let t = FullFileBuilder.commentTarget(shown, rows: rows) else { return }
        commentRequest = CommentDraftRequest(path: request.path, side: t.side, line: t.end, startLine: t.start < t.end ? t.start : nil,
                                             lineText: t.text)
    }

    /// Edits the line's own draft, otherwise replies to its GitHub thread.
    private func open(_ m: FullFileMarker) {
        if let c = m.drafts.first {
            commentRequest = CommentDraftRequest(path: c.path, side: c.side, line: c.line, startLine: c.startLine,
                                                 lineText: c.lineText, editing: c)
        } else if let t = m.threads.first {
            commentRequest = CommentDraftRequest(path: t.path, side: t.side, line: t.line ?? 0, lineText: "", replyTo: t)
        }
    }

    private func jumpToInitialLine() {
        let l = shown
        var target: Int?
        if let line = request.line {
            target = l.firstIndex { request.side == .left ? ($0.old == line && $0.kind != .addition) : $0.new == line }
        }
        let starts = changeStarts
        if let target {
            currentChange = max(0, (starts.lastIndex { $0 <= target }) ?? 0)
            scroll = FullFileScroll(index: target, token: scroll.token + 1)
        } else {
            jump(toChange: 0)
        }
    }

    private func jump(toChange i: Int) {
        let starts = changeStarts
        guard !starts.isEmpty else { return }
        currentChange = min(max(0, i), starts.count - 1)
        scroll = FullFileScroll(index: starts[currentChange], token: scroll.token + 1)
    }
}

/// Which line to bring into view; a new token scrolls again even to the same line.
struct FullFileScroll: Equatable {
    var index: Int
    var token: Int
}

/// Comments on one line of the whole-file view.
struct FullFileMarker {
    var drafts: [DraftComment] = []
    var threads: [GHThread] = []
    var tooltip: String {
        (drafts.map { "Koncept: \($0.body)" } + threads.map { "\($0.root.user?.login ?? "GitHub"): \($0.root.body)" }).joined(separator: "\n\n")
    }
}

struct FullFileView: NSViewRepresentable {
    var lines: [FullFileLine]
    var ext: String
    var scroll: FullFileScroll
    var markers: [Int: FullFileMarker]
    var onComment: (ClosedRange<Int>) -> Void
    var onMarker: (FullFileMarker) -> Void

    final class Coordinator { var lastToken = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = .textBackgroundColor
        let doc = FullFileDocView()
        sv.documentView = doc
        DispatchQueue.main.async { doc.window?.makeFirstResponder(doc) }   // so "c" and ⌘C work right away
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let doc = sv.documentView as? FullFileDocView else { return }
        doc.onComment = onComment
        doc.onMarker = onMarker
        doc.markers = markers
        doc.needsDisplay = true
        if doc.lines != lines || doc.ext != ext {
            doc.lines = lines
            doc.ext = ext
            doc.selection = nil
            let maxChars = min(lines.reduce(0) { max($0, $1.text.count) }, 500)
            doc.frame = NSRect(x: 0, y: 0, width: max(sv.contentSize.width, FullFileDocView.textX + CGFloat(maxChars + 4) * Theme.charWidth + 40),
                               height: CGFloat(lines.count) * FullFileDocView.lineH + 12)
            doc.needsDisplay = true
        }
        if context.coordinator.lastToken != scroll.token {
            context.coordinator.lastToken = scroll.token
            doc.target = scroll.index
            doc.needsDisplay = true
            Self.scroll(sv, doc: doc, to: scroll.index, attempts: 20)
        }
    }
}

extension FullFileView {
    /// Puts the line about a third from the top. The sheet may not be laid out yet on the first pass, so wait for a size.
    static func scroll(_ sv: NSScrollView, doc: FullFileDocView, to index: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            let h = sv.contentView.bounds.height
            if h < 50, attempts > 0 { return scroll(sv, doc: doc, to: index, attempts: attempts - 1) }
            let y = max(0, FullFileDocView.top + CGFloat(index) * FullFileDocView.lineH - h * 0.3)
            sv.contentView.scroll(to: NSPoint(x: 0, y: min(y, max(0, doc.frame.height - h))))
            sv.reflectScrolledClipView(sv.contentView)
        }
    }
}

/// Draws only the visible lines (files can have thousands); drag / double / triple click selects text, ⌘C copies.
final class FullFileDocView: NSView, NSUserInterfaceValidations {
    static let lineH: CGFloat = 18
    static let top: CGFloat = 6
    static let gutterW: CGFloat = 104
    static let textX: CGFloat = 116
    var lines: [FullFileLine] = []
    var ext = "swift"
    /// Line briefly highlighted after a jump.
    var target = -1
    var selection: TextSelection?
    var markers: [Int: FullFileMarker] = [:]
    var onComment: ((ClosedRange<Int>) -> Void)?
    var onMarker: ((FullFileMarker) -> Void)?
    /// Line under the mouse – shows the blue "+" in the gutter.
    private var hoverRow: Int?
    private var moveArea: NSTrackingArea?
    static let badgeRect = NSRect(x: 2, y: 2, width: 14, height: 14)   // relative to a line
    static let plusX: CGFloat = 78

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// A click into the gutter acts right away, even when the window was not active yet.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func text(_ i: Int) -> String { lines[i].text.replacingOccurrences(of: "\t", with: "    ") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard !lines.isEmpty else { return }
        let first = max(0, Int((dirtyRect.minY - Self.top) / Self.lineH))
        let last = min(lines.count - 1, Int((dirtyRect.maxY - Self.top) / Self.lineH) + 1)
        guard first <= last else { return }
        let numAttrs: [NSAttributedString.Key: Any] = [.font: Theme.smallFont, .foregroundColor: Theme.lineNumber]
        let cw = Theme.charWidth
        let sel = selection.flatMap { $0.isEmpty ? nil : $0 }
        for i in first...last {
            let l = lines[i]
            let y = Self.top + CGFloat(i) * Self.lineH
            let row = NSRect(x: dirtyRect.minX, y: y, width: dirtyRect.width, height: Self.lineH)
            switch l.kind {
            case .addition:
                Theme.addBg.setFill(); row.fill()
                Theme.addGutter.setFill(); NSRect(x: 0, y: y, width: Self.gutterW, height: Self.lineH).fill()
            case .deletion:
                Theme.delBg.setFill(); row.fill()
                Theme.delGutter.setFill(); NSRect(x: 0, y: y, width: Self.gutterW, height: Self.lineH).fill()
            default: break
            }
            if i == target { Theme.accent.withAlphaComponent(0.18).setFill(); row.fill() }
            for (n, right) in [(l.old, CGFloat(46)), (l.new, CGFloat(92))] where n > 0 {
                let s = String(n) as NSString
                s.draw(at: NSPoint(x: right - s.size(withAttributes: numAttrs).width, y: y + 2), withAttributes: numAttrs)
            }
            if let m = markers[i] {
                let symbol = m.drafts.isEmpty ? "bubble.left.fill" : "text.bubble.fill"
                let tint: NSColor = m.drafts.isEmpty ? Theme.changedOrange : Theme.accent
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 11, weight: .regular).applying(.init(paletteColors: [tint])))?
                    .draw(in: Self.badgeRect.offsetBy(dx: 0, dy: y))
            }
            if i == hoverRow {
                let r = NSRect(x: Self.plusX, y: y + 1, width: 16, height: 16)
                Theme.accent.setFill()
                NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
                ("+" as NSString).draw(at: NSPoint(x: r.minX + 4, y: r.minY - 1),
                                       withAttributes: [.font: NSFont.boldSystemFont(ofSize: 12), .foregroundColor: NSColor.white])
            }
            let marker = l.kind == .addition ? "+" : l.kind == .deletion ? "−" : " "
            (marker as NSString).draw(at: NSPoint(x: 98, y: y + 1), withAttributes: [.font: Theme.font, .foregroundColor: Theme.secondary])
            Highlighter.attributed(l.text, ext: ext).draw(at: NSPoint(x: Self.textX, y: y + 1))
            if let sel, i >= sel.start.row, i <= sel.end.row {
                let len = text(i).utf16.count
                let lo = i == sel.start.row ? min(sel.start.col, len) : 0
                let hi = i == sel.end.row ? min(sel.end.col, len) : len
                let w = CGFloat(hi - lo) * cw + (i < sel.end.row ? cw / 2 : 0)
                if w > 0 {
                    let c = window?.isKeyWindow == true ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor
                    c.withAlphaComponent(0.55).setFill()
                    NSRect(x: Self.textX + CGFloat(lo) * cw, y: y, width: w, height: Self.lineH).fill(using: .sourceOver)
                }
            }
        }
    }

    // MARK: Selection

    private func position(at p: NSPoint) -> TextPos {
        if p.y < Self.top { return TextPos(row: 0, col: 0) }
        let row = Int((p.y - Self.top) / Self.lineH)
        if row >= lines.count { return TextPos(row: lines.count - 1, col: text(lines.count - 1).utf16.count) }
        let col = Int(((p.x - Self.textX) / Theme.charWidth).rounded())
        return TextPos(row: row, col: min(max(0, col), text(row).utf16.count))
    }

    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .iBeam) }

    // MARK: Hover and comments

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let moveArea { removeTrackingArea(moveArea) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        moveArea = a
    }

    private func row(at p: NSPoint) -> Int? {
        let r = Int(floor((p.y - Self.top) / Self.lineH))
        return p.y >= Self.top && r >= 0 && r < lines.count ? r : nil
    }

    private func lineRect(_ r: Int) -> NSRect { NSRect(x: 0, y: Self.top + CGFloat(r) * Self.lineH, width: bounds.width, height: Self.lineH) }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p)
        if r != hoverRow {
            if let old = hoverRow { setNeedsDisplay(lineRect(old)) }
            hoverRow = r
            if let r { setNeedsDisplay(lineRect(r)) }
        }
        let overBadge = r.flatMap { markers[$0] }.map { _ in p.x < Self.badgeRect.maxX + 2 } ?? false
        toolTip = overBadge ? r.flatMap { markers[$0]?.tooltip } : nil
    }

    override func mouseExited(with event: NSEvent) {
        if let old = hoverRow { setNeedsDisplay(lineRect(old)) }
        hoverRow = nil
        toolTip = nil
    }

    /// Lines to comment on: the selected lines when there are any, else the given line.
    private func commentRows(clicked: Int?) -> ClosedRange<Int>? {
        if let sel = selection, !sel.isEmpty, clicked.map({ (sel.start.row...sel.end.row).contains($0) }) ?? true {
            return sel.start.row...sel.end.row
        }
        return clicked.map { $0...$0 }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty, event.charactersIgnoringModifiers == "c", let rows = commentRows(clicked: nil) ?? (target >= 0 ? target...target : nil) {
            onComment?(rows); return
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard !lines.isEmpty, let window else { return }
        window.makeFirstResponder(self)
        let p0 = convert(event.locationInWindow, from: nil)
        // Gutter (line numbers): the comment badge edits, anywhere else starts a new comment.
        if p0.x < Self.gutterW, let r = row(at: p0) {
            if let m = markers[r], p0.x < Self.badgeRect.maxX + 2 { onMarker?(m); return }
            if let rows = commentRows(clicked: r) { onComment?(rows) }
            return
        }
        target = -1
        let pos = position(at: p0)
        var anchor = pos, head = pos
        if event.clickCount == 2 {
            let w = TextSelection.wordRange(in: text(pos.row), at: position(at: NSPoint(x: p0.x - Theme.charWidth / 2, y: p0.y)).col)
            anchor = TextPos(row: pos.row, col: w.lowerBound); head = TextPos(row: pos.row, col: w.upperBound)
        } else if event.clickCount >= 3 {
            anchor = TextPos(row: pos.row, col: 0); head = TextPos(row: pos.row, col: text(pos.row).utf16.count)
        } else if event.modifierFlags.contains(.shift), let old = selection {
            anchor = old.anchor
        }
        selection = TextSelection(anchor: anchor, head: head, side: nil)
        needsDisplay = true
        var last = event
        NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }
        while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if e.type == .leftMouseUp { break }
            if e.type == .leftMouseDragged { last = e } else if last === event { continue }
            _ = autoscroll(with: last)
            let h = position(at: convert(last.locationInWindow, from: nil))
            if h != selection?.head { selection = TextSelection(anchor: anchor, head: h, side: nil); needsDisplay = true }
        }
    }

    var selectedText: String? {
        guard let sel = selection, !sel.isEmpty else { return nil }
        let parts = (sel.start.row...sel.end.row).map { i -> String in
            let u = Array(text(i).utf16)
            let lo = i == sel.start.row ? min(sel.start.col, u.count) : 0
            let hi = i == sel.end.row ? min(sel.end.col, u.count) : u.count
            return hi > lo ? String(decoding: u[lo..<hi], as: UTF16.self) : ""
        }
        return parts.joined(separator: "\n")
    }

    @objc func copy(_ sender: Any?) {
        guard let t = selectedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t, forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        guard !lines.isEmpty else { return }
        selection = TextSelection(anchor: TextPos(row: 0, col: 0),
                                  head: TextPos(row: lines.count - 1, col: text(lines.count - 1).utf16.count), side: nil)
        needsDisplay = true
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectedText != nil }
        if item.action == #selector(selectAll(_:)) { return !lines.isEmpty }
        return true
    }
}
