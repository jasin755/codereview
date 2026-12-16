import AppKit

/// Custom-drawn cell for every row kind (fast: no subviews, no Auto Layout).
final class DiffCellView: NSView {
    weak var coordinator: DiffTableView.Coordinator?
    var row: Row?
    var rowIndex = -1
    /// The sticky header drawn above the table (own coordinate space).
    var overlay = false
    /// ⌘-hover link: character range in the line and the x where text starts.
    var link: (start: Int, length: Int, textX: CGFloat)?
    private var hotspots: [(NSRect, () -> Void)] = []
    /// Hover is owned by the table coordinator (per-cell tracking areas go stale when rows are recycled while scrolling).
    private var hovering: Bool { MainActor.assumeIsolated { coordinator?.hoverRow == rowIndex && !overlay } }

    override func resetCursorRects() {
        for (r, _) in hotspots { addCursorRect(r, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return super.mouseDown(with: event) }
        if let hit = hotspots.last(where: { $0.0.contains(p) }) {
            hit.1()
            return
        }
        // ⌘-click on code → go to definition
        if event.modifierFlags.contains(.command), let row, row.kind == .line || row.kind == .split, let c = coordinator {
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let d = c.symbol(at: p, row: row, width: bounds.width) else { return false }
                c.session.navigate(d.hit, fromPath: c.session.files[Int(row.file)].path, line: d.newLine)
                return true
            }
            if handled { return }
        }
        // click into line-number gutter starts a comment
        if let row, row.kind == .line || row.kind == .split, let c = coordinator {
            let handled = MainActor.assumeIsolated { () -> Bool in
                if row.kind == .line, p.x < c.unifiedTextX {
                    gutterComment(row: row, side: nil); return true
                }
                if row.kind == .split {
                    let half = bounds.width / 2
                    if p.x < DiffTableView.Coordinator.gutter + 14 { gutterComment(row: row, side: .left); return true }
                    if p.x >= half, p.x < half + DiffTableView.Coordinator.gutter + 14 { gutterComment(row: row, side: .right); return true }
                }
                return false
            }
            if handled { return }
        }
        // anywhere else in a code line → text selection (drag, double/triple click); a plain click selects the row
        if !overlay, let row, row.kind == .line || row.kind == .split, let c = coordinator,
           !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) {
            MainActor.assumeIsolated { c.trackTextSelection(mouseDown: event, row: rowIndex) }
            return
        }
        super.mouseDown(with: event)
    }

    @MainActor private func gutterComment(row: Row, side: Side?) {
        guard let c = coordinator else { return }
        let s = c.session
        let fi = Int(row.file)
        let h = s.files[fi].hunks[Int(row.hunk)]
        // If several lines are selected and the click is inside them → comment on the range
        if c.table.selectedRowIndexes.count > 1, c.table.selectedRowIndexes.contains(rowIndex) {
            c.commentOnSelection(); return
        }
        let idx: Int
        if row.kind == .line { idx = Int(row.a) } else { idx = side == .left ? Int(row.a) : Int(row.b) }
        guard idx >= 0 else { return }
        let l = h.lines[idx]
        let commentSide: Side = (l.kind == .deletion) ? .left : .right
        let num = commentSide == .left ? Int(l.oldNumber) : Int(l.newNumber)
        let prefix = l.kind == .addition ? "+" : l.kind == .deletion ? "-" : " "
        s.beginComment(fileIndex: fi, side: commentSide, line: num, lineText: prefix + l.text)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        hotspots.removeAll()
        guard let row, let c = coordinator else { return }
        MainActor.assumeIsolated {
            let s = c.session
            guard Int(row.file) < s.files.count else { return }
            let f = s.files[Int(row.file)]
            switch row.kind {
            case .fileHeader: drawHeader(f, s)
            case .hunkHeader: drawHunk(f, Int(row.hunk), s)
            case .line: drawUnified(f, row, s, c); drawLink()
            case .split: drawSplit(f, row, s, c); drawLink()
            case .notice: drawNotice(f, s)
            case .image: drawImage(f, s)
            case .spacer:
                NSColor.textBackgroundColor.setFill(); bounds.fill()
            case .draftComment: drawDraft(Int(row.a), s, c)
            case .ghThread: drawThread(Int(row.a), s, c)
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    private var visibleX: CGFloat {
        overlay ? 0 : MainActor.assumeIsolated { coordinator?.scroll?.documentVisibleRect.minX ?? 0 }
    }
    private var visibleW: CGFloat {
        overlay ? bounds.width : MainActor.assumeIsolated { coordinator?.scroll?.documentVisibleRect.width ?? bounds.width }
    }

    private func text(_ s: String, _ p: NSPoint, font: NSFont = Theme.uiFont, color: NSColor = Theme.text) -> CGFloat {
        let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        (s as NSString).draw(at: p, withAttributes: a)
        return (s as NSString).size(withAttributes: a).width
    }

    private func pill(_ s: String, at p: NSPoint, color: NSColor, filled: Bool = false) -> NSRect {
        let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let size = (s as NSString).size(withAttributes: [.font: font])
        let r = NSRect(x: p.x, y: p.y, width: size.width + 12, height: 18)
        let path = NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9)
        if filled { color.setFill(); path.fill() } else { color.withAlphaComponent(0.15).setFill(); path.fill() }
        (s as NSString).draw(at: NSPoint(x: r.minX + 6, y: r.minY + 2),
                             withAttributes: [.font: font, .foregroundColor: filled ? NSColor.white : color])
        return r
    }

    @MainActor private func drawHeader(_ f: FileDiff, _ s: ReviewSession) {
        Theme.headerBg.setFill(); bounds.fill()
        Theme.headerBorder.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        let x0 = visibleX + 10
        let collapsed = s.isCollapsed(f)
        let chevron = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
        chevron?.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))?.draw(in: NSRect(x: x0, y: 11, width: 12, height: 14))
        var x = x0 + 20
        let statusColor: NSColor = switch f.status {
        case .added: Theme.viewedGreen
        case .deleted: .systemRed
        case .renamed, .copied: .systemPurple
        case .modified: Theme.changedOrange
        }
        x = pill(f.status.letter, at: NSPoint(x: x, y: 9), color: statusColor).maxX + 8
        // Right side: viewed toggle (computed first so the title can be clipped before it)
        let vs = s.viewState(f)
        let right = visibleX + visibleW - 12
        let label = vs == .changedSinceViewed ? "Změněno – znovu" : "Viewed"
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let lw = (label as NSString).size(withAttributes: [.font: font]).width
        let box = NSRect(x: right - lw - 36, y: 7, width: lw + 34, height: 22)
        // "Whole file" button left of the viewed toggle (for images the image viewer; other binaries have nothing to show).
        var titleLimit = box.minX - 12
        if f.canShowImage || (!f.isBinary && !f.isImage) {
            let fl = f.canShowImage ? "Zvětšit obrázek" : "Celý soubor"
            let fw = (fl as NSString).size(withAttributes: [.font: font]).width
            let fbox = NSRect(x: box.minX - fw - 38, y: 7, width: fw + 30, height: 22)
            let fpath = NSBezierPath(roundedRect: fbox, xRadius: 6, yRadius: 6)
            NSColor.controlBackgroundColor.setFill(); fpath.fill()
            Theme.headerBorder.setStroke(); fpath.stroke()
            if let img = NSImage(systemSymbolName: f.canShowImage ? "arrow.up.left.and.arrow.down.right" : "doc.text.magnifyingglass", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [Theme.secondary]))) {
                img.draw(in: NSRect(x: fbox.minX + 6, y: fbox.minY + 3, width: 15, height: 16))
            }
            _ = text(fl, NSPoint(x: fbox.minX + 24, y: fbox.minY + 3), font: font)
            hotspots.append((fbox, { [weak s] in s?.showFullFile(path: f.path) }))
            titleLimit = fbox.minX - 12
        }

        var title = f.path
        if f.status == .renamed || f.status == .copied { title = "\(f.oldPath) → \(f.newPath)" }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: x, y: 0, width: max(0, titleLimit - x), height: bounds.height).clip()
        let pathW = text(title, NSPoint(x: x, y: 10), font: Theme.boldFont)
        let toggleRect = NSRect(x: visibleX, y: 0, width: min(x + pathW, titleLimit) - visibleX, height: bounds.height)
        hotspots.append((toggleRect, { [weak s] in s?.toggleCollapsed(f) }))
        x += pathW + 10
        x += text("+\(f.additions)", NSPoint(x: x, y: 10), font: Theme.smallFont, color: Theme.viewedGreen) + 6
        x += text("−\(f.deletions)", NSPoint(x: x, y: 10), font: Theme.smallFont, color: .systemRed) + 10
        let nComments = s.state.comments.filter { $0.path == f.path }.count + s.threads.filter { $0.path == f.path }.count
        if nComments > 0 { x = pill("\(nComments) koment.", at: NSPoint(x: x, y: 9), color: Theme.accent).maxX + 6 }
        if s.compareMode == .sinceViewed, s.state.viewed[f.path] != nil {
            x = pill("změny od zobrazení", at: NSPoint(x: x, y: 9), color: Theme.changedOrange).maxX + 6
        }
        if s.isSkipped(f) { x = pill("skip", at: NSPoint(x: x, y: 9), color: Theme.secondary).maxX + 6 }
        NSGraphicsContext.restoreGraphicsState()

        let path = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        switch vs {
        case .viewed: Theme.viewedGreen.withAlphaComponent(0.15).setFill()
        case .changedSinceViewed: Theme.changedOrange.withAlphaComponent(0.18).setFill()
        case .unviewed: NSColor.controlBackgroundColor.setFill()
        }
        path.fill()
        Theme.headerBorder.setStroke(); path.stroke()
        let symbol = vs == .viewed ? "checkmark.square.fill" : vs == .changedSinceViewed ? "exclamationmark.square" : "square"
        let tint: NSColor = vs == .viewed ? Theme.viewedGreen : vs == .changedSinceViewed ? Theme.changedOrange : Theme.secondary
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular).applying(.init(paletteColors: [tint]))) {
            img.draw(in: NSRect(x: box.minX + 7, y: box.minY + 3, width: 16, height: 16))
        }
        _ = text(label, NSPoint(x: box.minX + 27, y: box.minY + 3), font: font, color: tint == Theme.secondary ? Theme.text : tint)
        hotspots.append((box, { [weak s] in s?.toggleViewed(f.path) }))
    }

    @MainActor private func drawHunk(_ f: FileDiff, _ hi: Int, _ s: ReviewSession) {
        Theme.hunkBg.setFill(); bounds.fill()
        let h = f.hunks[hi]
        var x = text(h.header, NSPoint(x: 12, y: 4), font: Theme.smallFont, color: Theme.hunkText) + 24
        let same = (s.hunkSignatureCount[h.signature] ?? 1) - 1
        if same > 0 && h.lines.contains(where: { $0.kind != .context }) {
            let label = s.signatureFilter == h.signature ? "✕ zrušit filtr stejných změn" : "stejná změna v dalších \(same) souborech →"
            let r = pill(label, at: NSPoint(x: x, y: 3), color: Theme.accent)
            hotspots.append((r, { [weak s] in
                guard let s else { return }
                s.signatureFilter = s.signatureFilter == h.signature ? nil : h.signature
            }))
            x = r.maxX
        }
    }

    private func bg(for kind: LineKind) -> (NSColor, NSColor) {
        switch kind {
        case .addition: return (Theme.addBg, Theme.addGutter)
        case .deletion: return (Theme.delBg, Theme.delGutter)
        default: return (NSColor.textBackgroundColor, NSColor.textBackgroundColor)
        }
    }

    private func drawNumber(_ n: Int32, right: CGFloat) {
        guard n > 0 else { return }
        let s = String(n) as NSString
        let a: [NSAttributedString.Key: Any] = [.font: Theme.smallFont, .foregroundColor: Theme.lineNumber]
        let w = s.size(withAttributes: a).width
        s.draw(at: NSPoint(x: right - w - 6, y: 3), withAttributes: a)
    }

    @MainActor private func codeString(_ l: DiffLine, ext: String, word: NSRange?, s: ReviewSession, c: DiffTableView.Coordinator) -> NSAttributedString {
        let base = Highlighter.attributed(l.text, ext: ext)
        let needsSearch = !c.searchText.isEmpty
        guard word != nil || needsSearch else { return base }
        let m = NSMutableAttributedString(attributedString: base)
        if let word, word.location + word.length <= m.length, word.length > 0 {
            m.addAttribute(.backgroundColor, value: l.kind == .addition ? Theme.addWord : Theme.delWord, range: word)
        }
        if needsSearch {
            let str = m.string as NSString
            var r = str.range(of: c.searchText, options: .caseInsensitive)
            while r.location != NSNotFound {
                m.addAttribute(.backgroundColor, value: Theme.searchHit, range: r)
                let next = r.location + r.length
                r = str.range(of: c.searchText, options: .caseInsensitive, range: NSRange(location: next, length: str.length - next))
            }
        }
        return m
    }

    @MainActor private func wordRange(_ f: FileDiff, hunk: Int, idx: Int, c: DiffTableView.Coordinator) -> NSRange? {
        let lines = f.hunks[hunk].lines
        let l = lines[idx]
        guard l.kind == .addition || l.kind == .deletion, let other = c.pairs(file: Int(row!.file), hunk: hunk)[idx] else { return nil }
        let o = lines[other]
        guard let (ra, rb) = l.kind == .deletion ? Highlighter.changedRanges(old: l.text, new: o.text)
                : Highlighter.changedRanges(old: o.text, new: l.text) else { return nil }
        return l.kind == .deletion ? ra : rb
    }

    @MainActor private func drawUnified(_ f: FileDiff, _ row: Row, _ s: ReviewSession, _ c: DiffTableView.Coordinator) {
        let h = f.hunks[Int(row.hunk)]
        let l = h.lines[Int(row.a)]
        let (bgc, gutter) = bg(for: l.kind)
        bgc.setFill(); bounds.fill()
        let g = DiffTableView.Coordinator.gutter
        gutter.setFill(); NSRect(x: 0, y: 0, width: g * 2, height: bounds.height).fill()
        if l.kind == .noNewline {
            _ = text("⏎ " + l.text, NSPoint(x: c.unifiedTextX, y: 2), font: Theme.smallFont, color: Theme.secondary); return
        }
        drawNumber(l.oldNumber, right: g)
        drawNumber(l.newNumber, right: g * 2)
        let marker = l.kind == .addition ? "+" : l.kind == .deletion ? "−" : " "
        _ = text(marker, NSPoint(x: g * 2 + 5, y: 2), font: Theme.font, color: Theme.secondary)
        let ext = (f.path as NSString).pathExtension.lowercased()
        let str = codeString(l, ext: ext, word: wordRange(f, hunk: Int(row.hunk), idx: Int(row.a), c: c), s: s, c: c)
        str.draw(at: NSPoint(x: c.unifiedTextX, y: 2))
        drawTextSelection(side: nil, textX: c.unifiedTextX, c: c)
        if hovering { drawPlus(at: NSPoint(x: g * 2 - 10, y: 1)) }
    }

    @MainActor private func drawSplit(_ f: FileDiff, _ row: Row, _ s: ReviewSession, _ c: DiffTableView.Coordinator) {
        let h = f.hunks[Int(row.hunk)]
        let half = floor(bounds.width / 2)
        let g = DiffTableView.Coordinator.gutter
        let ext = (f.path as NSString).pathExtension.lowercased()
        for (side, idx) in [(Side.left, Int(row.a)), (Side.right, Int(row.b))] {
            let x0: CGFloat = side == .left ? 0 : half
            let rect = NSRect(x: x0, y: 0, width: half, height: bounds.height)
            guard idx >= 0 else { Theme.emptyBg.setFill(); rect.fill(); continue }
            let l = h.lines[idx]
            let (bgc, gutter) = bg(for: l.kind)
            bgc.setFill(); rect.fill()
            gutter.setFill(); NSRect(x: x0, y: 0, width: g, height: bounds.height).fill()
            drawNumber(side == .left ? l.oldNumber : l.newNumber, right: x0 + g)
            let marker = l.kind == .addition ? "+" : l.kind == .deletion ? "−" : " "
            _ = text(marker, NSPoint(x: x0 + g + 3, y: 2), font: Theme.font, color: Theme.secondary)
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: x0 + g + 14, y: 0, width: half - g - 16, height: bounds.height).clip()
            codeString(l, ext: ext, word: wordRange(f, hunk: Int(row.hunk), idx: idx, c: c), s: s, c: c)
                .draw(at: NSPoint(x: x0 + g + 16, y: 2))
            drawTextSelection(side: side, textX: x0 + g + 16, c: c)
            NSGraphicsContext.restoreGraphicsState()
        }
        Theme.headerBorder.setFill()
        NSRect(x: half - 0.5, y: 0, width: 1, height: bounds.height).fill()
        if hovering {
            if row.a >= 0 { drawPlus(at: NSPoint(x: g - 10, y: 1)) }
            if row.b >= 0 { drawPlus(at: NSPoint(x: half + g - 10, y: 1)) }
        }
    }

    @MainActor private func drawTextSelection(side: Side?, textX: CGFloat, c: DiffTableView.Coordinator) {
        guard !overlay, let sel = c.selectedColumns(row: rowIndex, side: side) else { return }
        let cw = Theme.charWidth
        let w = CGFloat(sel.hi - sel.lo) * cw + (sel.extendsPastEnd ? cw / 2 : 0)
        let color = window?.isKeyWindow == true ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor
        color.withAlphaComponent(0.55).setFill()
        NSRect(x: textX + CGFloat(sel.lo) * cw, y: 0, width: w, height: bounds.height).fill(using: .sourceOver)
    }

    private func drawLink() {
        guard let link else { return }
        let r = NSRect(x: link.textX + CGFloat(link.start) * Theme.charWidth, y: 1,
                       width: CGFloat(link.length) * Theme.charWidth, height: bounds.height - 2)
        Theme.accent.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: r.insetBy(dx: -1, dy: 0), xRadius: 3, yRadius: 3).fill()
        Theme.accent.setFill()
        NSRect(x: r.minX, y: r.maxY - 2.5, width: r.width, height: 1.5).fill()
    }

    private func drawPlus(at p: NSPoint) {
        let r = NSRect(x: p.x, y: p.y, width: 17, height: 17)
        Theme.accent.setFill()
        NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
        ("+" as NSString).draw(at: NSPoint(x: r.minX + 4.5, y: r.minY), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.white])
    }

    @MainActor private func drawNotice(_ f: FileDiff, _ s: ReviewSession) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        let msg: String
        var action: (() -> Void)?
        if f.isBinary { msg = "Binární soubor – bez textového diffu" }
        else if f.hunks.isEmpty {
            msg = f.status == .renamed ? "Přejmenováno beze změny obsahu (\(f.similarity ?? 100)% podobnost)" : "Beze změny obsahu (změna módu / prázdný soubor)"
        } else {
            msg = "Velký diff – \(f.lineCount) řádků. Klikni pro zobrazení."
            action = { [weak s] in s?.expandLarge(f) }
        }
        let w = text(msg, NSPoint(x: visibleX + 20, y: 12), font: Theme.uiFont, color: action == nil ? Theme.secondary : Theme.accent)
        if let action { hotspots.append((NSRect(x: visibleX + 14, y: 4, width: w + 16, height: 32), action)) }
    }

    @MainActor private func drawImage(_ f: FileDiff, _ s: ReviewSession) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        let w = min(visibleW, 1400)
        let half = (w - 60) / 2
        for (i, sha) in [f.oldImageBlob, f.newImageBlob].enumerated() {
            let frame = NSRect(x: visibleX + 20 + CGFloat(i) * (half + 20), y: 24, width: half, height: bounds.height - 34)
            _ = text(i == 0 ? "Před" : "Po", NSPoint(x: frame.minX, y: 4), font: Theme.uiBold, color: i == 0 ? .systemRed : Theme.viewedGreen)
            Theme.emptyBg.setFill(); NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).fill()
            guard let sha else { _ = text("—", NSPoint(x: frame.midX, y: frame.midY), color: Theme.secondary); continue }
            if let img = s.image(sha) {
                let sz = img.size
                let scale = min(frame.width / max(sz.width, 1), frame.height / max(sz.height, 1), 1)
                let dw = sz.width * scale, dh = sz.height * scale
                img.draw(in: NSRect(x: frame.midX - dw / 2, y: frame.midY - dh / 2, width: dw, height: dh),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                hotspots.append((frame, { [weak s] in s?.showFullFile(path: f.path) }))
            } else if let err = s.imageErrors[sha] {
                _ = text(err, NSPoint(x: frame.minX + 16, y: frame.midY - 8), color: Theme.secondary)
            } else {
                _ = text("Načítám…", NSPoint(x: frame.midX - 30, y: frame.midY - 8), color: Theme.secondary)
            }
        }
    }

    // MARK: Comments

    private func link(_ title: String, at p: NSPoint, color: NSColor = Theme.accent, _ action: @escaping () -> Void) -> CGFloat {
        let w = text(title, p, font: NSFont.systemFont(ofSize: 11.5, weight: .medium), color: color)
        hotspots.append((NSRect(x: p.x - 2, y: p.y - 2, width: w + 4, height: 18), action))
        return w
    }

    @MainActor private func drawDraft(_ idx: Int, _ s: ReviewSession, _ c: DiffTableView.Coordinator) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        guard idx < s.state.comments.count else { return }
        let cm = s.state.comments[idx]
        let box = NSRect(x: c.commentX, y: 6, width: c.commentWidth(), height: bounds.height - 12)
        let path = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        (cm.status == .draft ? Theme.draftBg : Theme.commentBg).setFill(); path.fill()
        Theme.headerBorder.setStroke(); path.stroke()
        var x = box.minX + 12
        let sent = switch cm.delivery {
        case .file: "Odesláno k souboru"
        case .conversation: "Odesláno do konverzace PR"
        case .line, nil: "Odesláno"
        }
        x = pill(cm.status == .draft ? "Koncept" : sent, at: NSPoint(x: x, y: box.minY + 8),
                 color: cm.status == .draft ? Theme.changedOrange : Theme.viewedGreen).maxX + 8
        let range = cm.startLine.map { "ř. \($0)–\(cm.line)" } ?? "ř. \(cm.line)"
        x += text("Ty · \(range)\(cm.side == .left ? " (vlevo)" : "")", NSPoint(x: x, y: box.minY + 9), font: Theme.uiBold, color: Theme.secondary) + 8
        if cm.batchId != nil { x = pill("hromadný", at: NSPoint(x: x, y: box.minY + 8), color: .systemPurple).maxX + 8 }
        if cm.resolvedLocally { x = pill("vyřešeno", at: NSPoint(x: x, y: box.minY + 8), color: Theme.viewedGreen).maxX + 8 }
        if s.fileChangedSince(cm) {
            x = pill("soubor se od komentáře změnil", at: NSPoint(x: x, y: box.minY + 8), color: Theme.changedOrange).maxX + 8
        }
        let bodyRect = NSRect(x: box.minX + 12, y: box.minY + 32, width: box.width - 24, height: box.height - 54)
        (cm.body as NSString).draw(with: bodyRect, options: [.usesLineFragmentOrigin],
                                   attributes: [.font: Theme.uiFont, .foregroundColor: Theme.text])
        var lx = box.minX + 12
        let ly = box.maxY - 20
        if cm.status == .draft {
            lx += link("Upravit", at: NSPoint(x: lx, y: ly)) { [weak s] in s?.editComment(cm) } + 14
            lx += link("Smazat", at: NSPoint(x: lx, y: ly), color: .systemRed) { [weak s] in s?.deleteComment(cm) } + 14
        } else {
            lx += link("Upravit na GitHubu…", at: NSPoint(x: lx, y: ly)) { [weak s] in s?.showMyComments(cm) } + 14
            lx += link(cm.resolvedLocally ? "Znovu otevřít" : "Označit jako vyřešené", at: NSPoint(x: lx, y: ly)) { [weak s] in s?.toggleResolved(cm) } + 14
        }
        if s.fileChangedSince(cm) {
            lx += link("Zobrazit změny od komentáře", at: NSPoint(x: lx, y: ly)) { [weak s] in s?.interdiffComment = cm } + 14
        }
    }

    @MainActor private func drawThread(_ idx: Int, _ s: ReviewSession, _ c: DiffTableView.Coordinator) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        guard idx < s.threads.count else { return }
        let t = s.threads[idx]
        let box = NSRect(x: c.commentX, y: 4, width: c.commentWidth(), height: bounds.height - 8)
        let path = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        Theme.commentBg.setFill(); path.fill()
        Theme.headerBorder.setStroke(); path.stroke()
        var y = box.minY + 8
        let w = box.width - 24
        if t.line == nil {
            _ = pill("outdated – řádek už v diffu není (původně ř. \(t.root.original_line ?? 0))", at: NSPoint(x: box.minX + 12, y: y), color: Theme.secondary)
            y += 4
        }
        for (i, cm) in ([t.root] + t.replies).enumerated() {
            if i > 0 || t.line == nil { y += 18 }
            _ = text("@\(cm.user?.login ?? "?")  ·  \(String((cm.created_at ?? "").prefix(10)))", NSPoint(x: box.minX + 12, y: y),
                     font: Theme.uiBold, color: Theme.secondary)
            y += 18
            let h = (cm.body as NSString).boundingRect(with: NSSize(width: w, height: 10_000), options: [.usesLineFragmentOrigin],
                                                        attributes: [.font: Theme.uiFont]).height
            (cm.body as NSString).draw(with: NSRect(x: box.minX + 12, y: y, width: w, height: h), options: [.usesLineFragmentOrigin],
                                       attributes: [.font: Theme.uiFont, .foregroundColor: Theme.text])
            y += h - 10
        }
        var lx = box.minX + 12
        let ly = box.maxY - 20
        lx += link("Odpovědět", at: NSPoint(x: lx, y: ly)) { [weak s] in
            s?.commentRequest = CommentDraftRequest(path: t.path, side: t.side, line: t.line ?? 0, lineText: "", replyTo: t)
        } + 14
        if let url = t.root.html_url.flatMap(URL.init(string:)) {
            _ = link("Otevřít na GitHubu", at: NSPoint(x: lx, y: ly)) { NSWorkspace.shared.open(url) }
        }
    }
}
