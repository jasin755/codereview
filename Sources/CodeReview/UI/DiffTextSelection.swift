import AppKit

/// Character-level text selection in the diff: drag across lines, double-click a word, triple-click a line, ⌘C.
/// Lines are drawn in a monospaced font with tabs expanded to 4 spaces, so a column is `x / charWidth`.
struct TextPos: Comparable {
    var row: Int
    var col: Int
    static func < (a: TextPos, b: TextPos) -> Bool { a.row != b.row ? a.row < b.row : a.col < b.col }
}

struct TextSelection {
    var anchor: TextPos
    var head: TextPos
    /// Split view: which column the selection lives in (nil = unified).
    var side: Side?
    var start: TextPos { min(anchor, head) }
    var end: TextPos { max(anchor, head) }
    var isEmpty: Bool { anchor == head }

    /// Range of the "word" at a column: an identifier, a run of whitespace, or a single other character.
    static func wordRange(in text: String, at col: Int) -> Range<Int> {
        let u = Array(text.utf16)
        guard !u.isEmpty else { return 0..<0 }
        let c = min(max(0, col), u.count - 1)
        func cls(_ ch: UInt16) -> Int {
            if (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57) || ch == 95 || ch > 127 { return 0 }
            if ch == 32 { return 1 }
            return 2
        }
        let k = cls(u[c])
        if k == 2 { return c..<(c + 1) }
        var s = c, e = c + 1
        while s > 0, cls(u[s - 1]) == k { s -= 1 }
        while e < u.count, cls(u[e]) == k { e += 1 }
        return s..<e
    }
}

extension DiffTableView.Coordinator {
    // MARK: Geometry

    @MainActor func isCodeRow(_ r: Int) -> Bool {
        r >= 0 && r < rows.count && (rows[r].kind == .line || rows[r].kind == .split)
    }

    /// Side of a split row under x (nil in unified view).
    @MainActor func side(atX x: CGFloat, width: CGFloat) -> Side? {
        session.splitView ? (x < floor(width / 2) ? .left : .right) : nil
    }

    @MainActor func textX(side: Side?, width: CGFloat) -> CGFloat {
        switch side {
        case nil: return unifiedTextX
        case .left?: return Self.gutter + 16
        case .right?: return floor(width / 2) + Self.gutter + 16
        }
    }

    /// The displayed (tab-expanded) text of a code row on the given side.
    @MainActor func displayedText(row r: Int, side: Side?) -> String? {
        guard isCodeRow(r) else { return nil }
        let row = rows[r]
        let idx: Int
        if row.kind == .line { idx = Int(row.a) } else { idx = side == .left ? Int(row.a) : Int(row.b) }
        guard idx >= 0 else { return nil }
        let l = session.files[Int(row.file)].hunks[Int(row.hunk)].lines[idx]
        guard l.kind != .noNewline else { return nil }
        return l.text.replacingOccurrences(of: "\t", with: "    ")
    }

    /// Text position under a point in table coordinates (clamped to the table and to the line length).
    @MainActor func textPosition(at p: NSPoint, side: Side?) -> TextPos {
        guard !rows.isEmpty else { return TextPos(row: 0, col: 0) }
        var r = table.row(at: NSPoint(x: 1, y: p.y))
        if r < 0 { r = p.y <= 0 ? 0 : rows.count - 1 }
        if p.y <= 0 { return TextPos(row: 0, col: 0) }
        let len = displayedText(row: r, side: side)?.utf16.count ?? 0
        if p.y >= table.bounds.maxY { return TextPos(row: rows.count - 1, col: len) }
        let x0 = textX(side: side, width: table.bounds.width)
        let col = Int(((p.x - x0) / Theme.charWidth).rounded())
        return TextPos(row: r, col: min(max(0, col), len))
    }

    /// Selected column range on one row, for drawing. `extendsPastEnd` marks a selected line break.
    @MainActor func selectedColumns(row r: Int, side: Side?) -> (lo: Int, hi: Int, extendsPastEnd: Bool)? {
        guard let sel = textSel, !sel.isEmpty, sel.side == side else { return nil }
        let s = sel.start, e = sel.end
        guard r >= s.row, r <= e.row, let text = displayedText(row: r, side: side) else { return nil }
        let len = text.utf16.count
        let lo = r == s.row ? min(s.col, len) : 0
        let hi = r == e.row ? min(e.col, len) : len
        let past = r < e.row
        guard hi > lo || past else { return nil }
        return (lo, hi, past)
    }

    // MARK: Text

    @MainActor func selectedText() -> String? {
        guard let sel = textSel, !sel.isEmpty else { return nil }
        let s = sel.start, e = sel.end
        var parts: [String] = []
        for r in s.row...e.row {
            guard let text = displayedText(row: r, side: sel.side) else { continue }
            let u = Array(text.utf16)
            let lo = r == s.row ? min(s.col, u.count) : 0
            let hi = r == e.row ? min(e.col, u.count) : u.count
            parts.append(hi > lo ? String(decoding: u[lo..<hi], as: UTF16.self) : "")
        }
        let out = parts.joined(separator: "\n")
        return out.isEmpty ? nil : out
    }

    /// Text for ⌘C: the selected characters, otherwise the selected lines (without the +/- markers).
    @MainActor func copyableText() -> String? {
        if let t = selectedText() { return t }
        let sel = table.selectedRowIndexes.filter { isCodeRow($0) }
        guard !sel.isEmpty else { return nil }
        let lines = sel.compactMap { r -> String? in
            if rows[r].kind == .split { return displayedText(row: r, side: rows[r].b >= 0 ? .right : .left) }
            return displayedText(row: r, side: nil)
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    @MainActor func copySelection() {
        guard let t = copyableText() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t, forType: .string)
    }

    // MARK: Changing the selection

    @MainActor func setTextSelection(_ new: TextSelection?) {
        textSel = new
        if let new, !new.isEmpty {
            // Keep the row selection in sync so "c" (comment) and "a" (ask Claude) work on the same lines.
            let ids = IndexSet((new.start.row...new.end.row).filter { isCodeRow($0) && displayedText(row: $0, side: new.side) != nil })
            if !ids.isEmpty, ids != table.selectedRowIndexes { table.selectRowIndexes(ids, byExtendingSelection: false) }
        }
        for r in table.rows(in: table.visibleRect).asRange {
            table.view(atColumn: 0, row: r, makeIfNecessary: false)?.needsDisplay = true
        }
    }

    /// Runs the mouse-tracking loop for a click into the code area of a line row.
    @MainActor func trackTextSelection(mouseDown event: NSEvent, row: Int) {
        guard let window = table.window else { return }
        window.makeFirstResponder(table)
        let p0 = table.convert(event.locationInWindow, from: nil)
        let side = side(atX: p0.x, width: table.bounds.width)
        let pos = textPosition(at: p0, side: side)
        let shift = event.modifierFlags.contains(.shift)

        // Double click selects a word, triple click a line; dragging afterwards extends by characters.
        var anchor = pos, head = pos
        if event.clickCount == 2, let text = displayedText(row: pos.row, side: side) {
            let w = TextSelection.wordRange(in: text, at: textPosition(at: NSPoint(x: p0.x - Theme.charWidth / 2, y: p0.y), side: side).col)
            anchor = TextPos(row: pos.row, col: w.lowerBound); head = TextPos(row: pos.row, col: w.upperBound)
        } else if event.clickCount >= 3, let text = displayedText(row: pos.row, side: side) {
            anchor = TextPos(row: pos.row, col: 0); head = TextPos(row: pos.row, col: text.utf16.count)
        } else if shift, let old = textSel, old.side == side {
            anchor = old.anchor
        }
        setTextSelection(TextSelection(anchor: anchor, head: head, side: side))

        var dragged = false
        var lastDrag = event
        NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }
        while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if e.type == .leftMouseUp { break }
            if e.type == .leftMouseDragged { lastDrag = e; dragged = true }
            guard dragged else { continue }
            // Scroll while the mouse is held above/below the visible area.
            _ = table.autoscroll(with: lastDrag)
            let p = table.convert(lastDrag.locationInWindow, from: nil)
            let h = textPosition(at: p, side: side)
            if h != textSel?.head { setTextSelection(TextSelection(anchor: anchor, head: h, side: side)) }
        }

        // A plain click (no drag) behaves as before: selects the row, clears the text selection.
        if !dragged, event.clickCount == 1, !shift {
            setTextSelection(nil)
            table.selectRowIndexes([row], byExtendingSelection: event.modifierFlags.contains(.command))
        }
    }
}
