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
            Button("Zavřít") { dismiss() }.keyboardShortcut(.cancelAction)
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
            FullFileView(lines: shown, ext: (request.path as NSString).pathExtension.lowercased(), scroll: scroll)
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

struct FullFileView: NSViewRepresentable {
    var lines: [FullFileLine]
    var ext: String
    var scroll: FullFileScroll

    final class Coordinator { var lastToken = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = .textBackgroundColor
        sv.documentView = FullFileDocView()
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let doc = sv.documentView as? FullFileDocView else { return }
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

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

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

    override func mouseDown(with event: NSEvent) {
        guard !lines.isEmpty, let window else { return }
        window.makeFirstResponder(self)
        target = -1
        let p0 = convert(event.locationInWindow, from: nil)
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
