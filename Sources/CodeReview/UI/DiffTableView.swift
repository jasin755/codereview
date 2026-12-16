import AppKit
import SwiftUI

/// The main diff list. NSTableView with fixed-height line rows handles hundreds of thousands of lines;
/// file headers are floating group rows (sticky), and the top visible file is reported back for the sidebar.
struct DiffTableView: NSViewRepresentable {
    let session: ReviewSession
    let rowsVersion: Int
    let scrollToken: Int
    let searchText: String
    let split: Bool

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor

        let table = DiffNSTableView()
        table.coordinator = context.coordinator
        table.headerView = nil
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.backgroundColor = .textBackgroundColor
        table.floatsGroupRows = false
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.selectionHighlightStyle = .regular
        table.style = .plain
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.usesAutomaticRowHeights = false
        let col = NSTableColumn(identifier: .init("main"))
        col.resizingMask = []
        table.addTableColumn(col)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        scroll.documentView = table
        context.coordinator.table = table
        context.coordinator.scroll = scroll
        // Own sticky file header (NSTableView's floating group rows show stale recycled views).
        let sticky = DiffCellView()
        sticky.overlay = true
        sticky.coordinator = context.coordinator
        sticky.isHidden = true
        scroll.addSubview(sticky, positioned: .above, relativeTo: nil)
        context.coordinator.sticky = sticky

        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.boundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.frameChanged),
                                               name: NSView.frameDidChangeNotification, object: scroll)
        scroll.postsFrameChangedNotifications = true
        let coord = context.coordinator
        coord.flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak coord] e in
            MainActor.assumeIsolated {
                coord?.updateHover(windowPoint: coord?.table?.window?.mouseLocationOutsideOfEventStream, flags: e.modifierFlags)
            }
            return e
        }
        context.coordinator.reload(preserveAnchor: false)
        return scroll
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        if let m = coordinator.flagsMonitor { NSEvent.removeMonitor(m) }
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        c.session = session
        if c.lastVersion != rowsVersion {
            c.lastVersion = rowsVersion
            c.reload(preserveAnchor: true)
        }
        if c.searchText != searchText {
            c.searchText = searchText
            c.table.reloadData(forRowIndexes: IndexSet(c.table.rows(in: c.table.visibleRect).asRange), columnIndexes: [0])
        }
        if let req = session.scrollRequest, req.token != c.lastScrollToken {
            c.lastScrollToken = req.token
            c.scroll(toRow: req.row)
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var session: ReviewSession
        weak var table: DiffNSTableView!
        weak var scroll: NSScrollView!
        var sticky: DiffCellView!
        static let headerH: CGFloat = 36
        var lastVersion = -1
        var lastScrollToken = -1
        var searchText = ""
        var rows: [Row] = []
        /// Character selection in the code (see DiffTextSelection.swift).
        var textSel: TextSelection?
        private var pairCache: [Int: [Int: Int]] = [:]
        private var reportedFile: Int?
        private var suppressReportUntil = Date.distantPast

        init(session: ReviewSession) { self.session = session }

        // Geometry
        static let lineH: CGFloat = 19
        static let gutter: CGFloat = 50
        var unifiedTextX: CGFloat { Self.gutter * 2 + 18 }

        @MainActor func reload(preserveAnchor: Bool) {
            guard let table else { return }
            let old = rows
            var anchor: (Row, CGFloat)?
            if preserveAnchor, !old.isEmpty {
                let vis = table.visibleRect
                let top = table.row(at: NSPoint(x: 1, y: vis.minY + 1))
                if top >= 0, top < old.count {
                    anchor = (old[top], vis.minY - table.rect(ofRow: top).minY)
                }
            }
            rows = session.rows
            textSel = nil
            pairCache.removeAll()
            hoverRow = nil
            hover = nil
            updateColumnWidth()
            table.reloadData()
            if let (r, off) = anchor, let idx = findRow(matching: r) {
                let y = table.rect(ofRow: idx).minY + (sameIdentity(rows[idx], r) ? off : 0)
                scrollTo(y: y)
            }
            updateSticky()
            refreshHoverFromMouse()
        }

        private func sameIdentity(_ a: Row, _ b: Row) -> Bool {
            a.kind == b.kind && a.file == b.file && a.hunk == b.hunk && a.a == b.a && a.b == b.b
        }

        @MainActor private func findRow(matching r: Row) -> Int? {
            guard let start = session.fileHeaderRow[Int(r.file)] else {
                // File no longer visible – keep the nearest following file.
                let fileOrder = session.visible
                if let next = fileOrder.first(where: { $0 > Int(r.file) }) { return session.fileHeaderRow[next] }
                return nil
            }
            var i = start
            while i < rows.count, rows[i].file == r.file {
                if sameIdentity(rows[i], r) { return i }
                i += 1
            }
            return start
        }

        @MainActor func updateColumnWidth() {
            guard let table, let scroll, let col = table.tableColumns.first else { return }
            let visibleW = scroll.contentSize.width
            var w = visibleW
            if !session.splitView {
                // widest line among visible files (cap to keep things sane)
                var maxChars = 0
                for fi in session.visible {
                    let f = session.files[fi]
                    if session.isCollapsed(f) || session.isLargeHidden(f) { continue }
                    maxChars = max(maxChars, f.maxLineLength)
                }
                maxChars = min(maxChars, 600)
                w = max(visibleW, unifiedTextX + CGFloat(maxChars) * Theme.charWidth + 40)
            }
            col.width = w
        }

        @objc func frameChanged() {
            MainActor.assumeIsolated {
                updateColumnWidth()
                // comment heights depend on width
                let idx = IndexSet(rows.indices.filter { rows[$0].kind == .draftComment || rows[$0].kind == .ghThread })
                if !idx.isEmpty { table.noteHeightOfRows(withIndexesChanged: idx) }
                updateSticky()
            }
        }

        @objc func boundsChanged() {
            MainActor.assumeIsolated {
                updateSticky()
                reportTopFile()
                refreshHoverFromMouse()
            }
        }

        @MainActor func updateSticky() {
            guard let table, let scroll, let sticky else { return }
            let vis = table.visibleRect
            let r = table.row(at: NSPoint(x: 1, y: vis.minY + 1))
            guard r >= 0, r < rows.count, let headerRow = session.fileHeaderRow[Int(rows[r].file)] else {
                sticky.isHidden = true; return
            }
            let f = Int(rows[r].file)
            // push the sticky header up when the next file's header arrives
            var push: CGFloat = 0
            if let pos = session.visible.firstIndex(of: f), pos + 1 < session.visible.count,
               let next = session.fileHeaderRow[session.visible[pos + 1]] {
                let ny = table.rect(ofRow: next).minY - vis.minY
                if ny < Self.headerH { push = Self.headerH - max(0, ny) }
            }
            let cf = scroll.contentView.frame
            let y = scroll.isFlipped ? cf.minY - push : cf.maxY - Self.headerH + push
            sticky.frame = NSRect(x: cf.minX, y: y, width: cf.width, height: Self.headerH)
            // always refresh: the same row index can point to a different file after filtering/reload
            sticky.rowIndex = headerRow
            sticky.row = rows[headerRow]
            sticky.isHidden = false
            sticky.needsDisplay = true
        }

        @MainActor private func reportTopFile() {
            guard let table, Date() > suppressReportUntil else { return }
            let vis = table.visibleRect
            // the sticky header covers the top; look just under it
            let r = table.row(at: NSPoint(x: 1, y: vis.minY + Self.headerH + 1))
            guard r >= 0, r < rows.count else { return }
            session.topRow = r
            let f = Int(rows[r].file)
            if f != reportedFile {
                reportedFile = f
                if session.currentFile != f { session.currentFile = f }
            }
        }

        @MainActor func scroll(toRow row: Int) {
            guard let table, row >= 0, row < rows.count else { return }
            suppressReportUntil = Date().addingTimeInterval(0.15)
            reportedFile = Int(rows[row].file)
            session.topRow = row
            if session.currentFile != reportedFile { session.currentFile = reportedFile }
            let offset: CGFloat = rows[row].kind == .fileHeader ? 0 : Self.headerH
            scrollTo(y: table.rect(ofRow: row).minY - offset)
            updateSticky()
        }

        private func scrollTo(y: CGFloat) {
            guard let scroll, let table else { return }
            let maxY = max(0, table.frame.height - scroll.contentView.bounds.height)
            let p = NSPoint(x: scroll.contentView.bounds.origin.x, y: min(max(0, y), maxY))
            scroll.contentView.scroll(to: p)
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard row < rows.count else { return Self.lineH }
            switch rows[row].kind {
            case .fileHeader: return 36
            case .hunkHeader: return 24
            case .line, .split: return Self.lineH
            case .notice: return 40
            case .image: return 260
            case .spacer: return 16
            case .draftComment, .ghThread:
                return MainActor.assumeIsolated { commentHeight(rows[row]) }
            }
        }

        @MainActor func commentWidth() -> CGFloat {
            max(300, (scroll?.contentSize.width ?? 900) - commentX - 24)
        }
        var commentX: CGFloat { Self.gutter * 2 + 18 }

        @MainActor func commentHeight(_ row: Row) -> CGFloat {
            let w = commentWidth() - 24
            func h(_ s: String) -> CGFloat {
                (s as NSString).boundingRect(with: NSSize(width: w, height: 10_000), options: [.usesLineFragmentOrigin],
                                             attributes: [.font: Theme.uiFont]).height
            }
            if row.kind == .draftComment {
                guard Int(row.a) < session.state.comments.count else { return 40 }
                return h(session.state.comments[Int(row.a)].body) + 74
            }
            guard Int(row.a) < session.threads.count else { return 40 }
            let t = session.threads[Int(row.a)]
            var total: CGFloat = 40
            for c in [t.root] + t.replies { total += h(c.body) + 26 }
            return total + 8
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("cell")
            let v = (tableView.makeView(withIdentifier: id, owner: nil) as? DiffCellView) ?? {
                let c = DiffCellView()
                c.identifier = id
                return c
            }()
            v.coordinator = self
            if let h = hover, h.row == row { v.link = (h.start, h.length, h.textX) } else { v.link = nil }
            v.rowIndex = row
            v.row = row < rows.count ? rows[row] : nil
            v.needsDisplay = true
            return v
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            DiffRowView()
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            row < rows.count && (rows[row].kind == .line || rows[row].kind == .split)
        }

        // MARK: Helpers for drawing

        @MainActor func pairs(file: Int, hunk: Int) -> [Int: Int] {
            let key = file << 20 | hunk
            if let p = pairCache[key] { return p }
            var m: [Int: Int] = [:]
            let lines = session.files[file].hunks[hunk].lines
            for (l, r) in RowBuilder.splitPairs(lines) where l >= 0 && r >= 0 && l != r {
                m[l] = r; m[r] = l
            }
            pairCache[key] = m
            return m
        }

        // MARK: Actions

        @MainActor func selectedLineRange() -> (file: Int, side: Side, start: Int, end: Int, text: String)? {
            let sel = table.selectedRowIndexes.filter { $0 < rows.count && (rows[$0].kind == .line || rows[$0].kind == .split) }
            guard let first = sel.first else { return nil }
            let fi = Int(rows[first].file)
            var nums: [Int] = []
            var texts: [String] = []
            var side: Side = .right
            for r in sel where rows[r].file == Int32(fi) {
                let row = rows[r]
                let h = session.files[fi].hunks[Int(row.hunk)]
                let idx = row.kind == .line ? Int(row.a) : (row.b >= 0 ? Int(row.b) : Int(row.a))
                guard idx >= 0 else { continue }
                let l = h.lines[idx]
                if l.kind == .deletion { if nums.isEmpty { side = .left }; if side == .left { nums.append(Int(l.oldNumber)) } }
                else if l.newNumber > 0 { if side == .right { nums.append(Int(l.newNumber)) } }
                let prefix = l.kind == .addition ? "+" : l.kind == .deletion ? "-" : " "
                texts.append(prefix + l.text)
            }
            guard let s = nums.min(), let e = nums.max() else { return nil }
            return (fi, side, s, e, texts.joined(separator: "\n"))
        }

        @MainActor func commentOnSelection() {
            guard let r = selectedLineRange() else { return }
            session.beginComment(fileIndex: r.file, side: r.side, line: r.end, startLine: r.start < r.end ? r.start : nil,
                                 lineText: r.text)
        }

        /// Whole-file modal for the selected line (or the file at the top of the view).
        @MainActor func showFullFileForSelection() {
            if let r = table.selectedRowIndexes.first(where: { isCodeRow($0) }) {
                let row = rows[r]
                let path = session.files[Int(row.file)].path
                if let l = session.lineFor(row: row, side: .right) { session.showFullFile(path: path, line: l, side: .right); return }
                if let l = session.lineFor(row: row, side: .left) { session.showFullFile(path: path, line: l, side: .left); return }
                session.showFullFile(path: path)
            } else if let f = session.currentFile {
                session.showFullFile(path: session.files[f].path)
            }
        }

        @MainActor func askAIAboutSelection() {
            guard let r = selectedLineRange() else { return }
            let path = session.files[r.file].path
            session.selectionForAI = "\(path) \(r.side == .left ? "(smazaný kód, merge-base) " : "")řádky \(r.start)–\(r.end):\n```\n\(r.text)\n```"
            NotificationCenter.default.post(name: .focusAI, object: nil)
        }

        @MainActor func handleKey(_ chars: String) -> Bool {
            switch chars {
            case "j": session.nextFile(1)
            case "k": session.nextFile(-1)
            case "n": session.nextFile(1, unviewedOnly: true)
            case "v":
                if let f = session.currentFile { session.toggleViewed(session.files[f].path) }
            case "x":
                if let f = session.currentFile { session.toggleCollapsed(session.files[f]) }
            case "c": commentOnSelection()
            case "f": showFullFileForSelection()
            case "a": askAIAboutSelection()
            default: return false
            }
            return true
        }

        // MARK: Symbols

        struct DiffHit {
            var hit: SymbolIndex.WordHit
            var textX: CGFloat
            var newLine: Int?
        }

        /// Identifier under a point of a line/split row (cell coordinates).
        @MainActor func symbol(at p: NSPoint, row: Row, width: CGFloat) -> DiffHit? {
            let f = session.files[Int(row.file)]
            let h = f.hunks[Int(row.hunk)]
            var idx: Int
            var textX: CGFloat
            if row.kind == .line {
                idx = Int(row.a); textX = unifiedTextX
            } else {
                let half = floor(width / 2)
                if p.x < half { idx = Int(row.a); textX = Self.gutter + 16 } else { idx = Int(row.b); textX = half + Self.gutter + 16 }
            }
            guard idx >= 0, p.x >= textX else { return nil }
            let l = h.lines[idx]
            let text = l.text.replacingOccurrences(of: "\t", with: "    ")
            let offset = Int((p.x - textX) / Theme.charWidth)
            guard let hit = SymbolIndex.word(in: text, at: offset) else { return nil }
            return DiffHit(hit: hit, textX: textX, newLine: l.kind == .deletion ? nil : Int(l.newNumber))
        }

        // MARK: ⌘-hover links

        var hover: (row: Int, start: Int, length: Int, textX: CGFloat)?
        var flagsMonitor: Any?
        /// Row under the mouse (shows the blue "+" comment button).
        var hoverRow: Int?

        @MainActor func updateHoverRow(windowPoint: NSPoint?) {
            var new: Int?
            if let wp = windowPoint, let table {
                let p = table.convert(wp, from: nil)
                if table.visibleRect.contains(p) {
                    let r = table.row(at: p)
                    if r >= 0, r < rows.count, rows[r].kind == .line || rows[r].kind == .split { new = r }
                }
            }
            guard new != hoverRow else { return }
            let old = hoverRow
            hoverRow = new
            for r in [old, new].compactMap({ $0 }) where r < rows.count {
                table?.view(atColumn: 0, row: r, makeIfNecessary: false)?.needsDisplay = true
            }
        }

        /// Re-evaluate hover state for the current mouse position (after scrolling or reloads).
        @MainActor func refreshHoverFromMouse() {
            guard let window = table?.window else { return }
            let wp = window.mouseLocationOutsideOfEventStream
            updateHoverRow(windowPoint: wp)
            updateHover(windowPoint: wp, flags: NSEvent.modifierFlags)
        }

        @MainActor func updateHover(windowPoint: NSPoint?, flags: NSEvent.ModifierFlags) {
            var new: (row: Int, start: Int, length: Int, textX: CGFloat)?
            if (flags.contains(.command) || UserDefaults.standard.bool(forKey: "CR_LINKS_WITHOUT_CMD")), let wp = windowPoint, let table, table.window?.isKeyWindow == true {
                let p = table.convert(wp, from: nil)
                let r = table.row(at: p)
                if r >= 0, r < rows.count, rows[r].kind == .line || rows[r].kind == .split {
                    let rect = table.rect(ofRow: r)
                    if let d = symbol(at: NSPoint(x: p.x, y: p.y - rect.minY), row: rows[r], width: rect.width),
                       session.isNavigable(d.hit) {
                        new = (r, d.hit.start, d.hit.length, d.textX)
                    }
                }
            }
            if new?.row == hover?.row && new?.start == hover?.start && new?.textX == hover?.textX { return }
            if let old = hover, let v = table?.view(atColumn: 0, row: old.row, makeIfNecessary: false) as? DiffCellView {
                v.link = nil; v.needsDisplay = true
            }
            hover = new
            if let n = new, let v = table?.view(atColumn: 0, row: n.row, makeIfNecessary: false) as? DiffCellView {
                v.link = (n.start, n.length, n.textX); v.needsDisplay = true
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            MainActor.assumeIsolated {
                menu.removeAllItems()
                let r = table.clickedRow
                guard r >= 0, r < rows.count else { return }
                let row = rows[r]
                let f = session.files[Int(row.file)]
                if row.kind == .line || row.kind == .split {
                    if let sel = textSel, !(sel.start.row...sel.end.row).contains(r) { setTextSelection(nil) }
                    if let text = selectedText() {
                        let short = text.count > 40 ? String(text.prefix(40)) + "…" : text
                        let label = short.contains("\n") ? "výběr" : "„\(short)“"
                        menu.addItem(item("Kopírovat \(label) (⌘C)") { [weak self] in self?.copySelection() })
                        menu.addItem(item("Vložit \(label) do chatu s Claudem") { [weak self] in self?.session.insertIntoAI(text) })
                        menu.addItem(.separator())
                    }
                    if let win = table.window {
                        let pt = table.convert(win.mouseLocationOutsideOfEventStream, from: nil)
                        let cellPt = NSPoint(x: pt.x, y: pt.y - table.rect(ofRow: r).minY)
                        if let d = symbol(at: cellPt, row: row, width: table.rect(ofRow: r).width) {
                            let hit = d.hit
                            if textSel == nil {
                                menu.addItem(item("Kopírovat „\(hit.word)“") {
                                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(hit.word, forType: .string)
                                })
                                menu.addItem(item("Vložit „\(hit.word)“ do chatu s Claudem") { [weak self] in self?.session.insertIntoAI(hit.word) })
                            }
                            menu.addItem(item("Přejít na definici „\(hit.word)“ (⌘-klik)") { [weak self] in
                                self?.session.goToDefinition(word: hit.word, isMember: hit.isMember, fromPath: f.path)
                            })
                            menu.addItem(item("Najít použití „\(hit.word)“") { [weak self] in
                                guard let s = self?.session else { return }
                                let m = PeekModel(query: hit.word)
                                s.peek = m
                                s.resolve(word: hit.word, isMember: hit.isMember, fromPath: f.path, in: m)
                                s.findUsages(hit.word, in: m)
                            })
                            menu.addItem(.separator())
                        }
                    }
                    if !table.selectedRowIndexes.contains(r) { table.selectRowIndexes([r], byExtendingSelection: false) }
                    menu.addItem(item("Komentovat (c)") { [weak self] in self?.commentOnSelection() })
                    menu.addItem(item("Zeptat se Clauda na výběr (a)") { [weak self] in self?.askAIAboutSelection() })
                    menu.addItem(.separator())
                    let fullLine: (Int, Side)? = session.lineFor(row: row, side: .right).map { ($0, .right) }
                        ?? session.lineFor(row: row, side: .left).map { ($0, .left) }
                    menu.addItem(item("Zobrazit celý soubor (f)") { [weak self] in
                        self?.session.showFullFile(path: f.path, line: fullLine?.0, side: fullLine?.1 ?? .right)
                    })
                    if let line = session.lineFor(row: row, side: .right) ?? session.lineFor(row: row, side: .left) {
                        menu.addItem(item("Otevřít v editoru") { [weak self] in self?.session.openInEditor(path: f.path, line: line) })
                    }
                    menu.addItem(item("Kopírovat řádky") { [weak self] in
                        if let t = self?.selectedLineRange()?.text {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(t, forType: .string)
                        }
                    })
                    menu.addItem(.separator())
                }
                if f.canShowImage {
                    menu.addItem(item("Zobrazit obrázek ve velkém (f)") { [weak self] in self?.session.showFullFile(path: f.path) })
                }
                let viewed = session.viewState(f) == .viewed
                menu.addItem(item(viewed ? "Označit jako nezobrazené" : "Označit jako zobrazené (v)") { [weak self] in
                    self?.session.toggleViewed(f.path)
                })
                menu.addItem(item("Sbalit / rozbalit soubor (x)") { [weak self] in self?.session.toggleCollapsed(f) })
                let dir = (f.path as NSString).deletingLastPathComponent
                if !dir.isEmpty {
                    menu.addItem(item("Označit celý adresář \(dir) jako zobrazený") { [weak self] in
                        guard let s = self?.session else { return }
                        s.setViewed(s.fullFiles.filter { $0.path.hasPrefix(dir + "/") }.map(\.path), true)
                    })
                }
                menu.addItem(item("Kopírovat cestu") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(f.path, forType: .string)
                })
                menu.addItem(item("Otevřít soubor na GitHubu") { [weak self] in
                    guard let s = self?.session else { return }
                    NSWorkspace.shared.open(URL(string: "https://github.com/\(s.pr.slug)/blob/\(s.headSha)/\(f.path)")!)
                })
            }
        }

        private func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
            let i = ClosureMenuItem(title: title, action: #selector(ClosureMenuItem.fire), keyEquivalent: "")
            i.target = i
            i.closure = action
            return i
        }
    }
}

extension Notification.Name {
    static let focusAI = Notification.Name("focusAI")
}

final class ClosureMenuItem: NSMenuItem {
    var closure: (() -> Void)?
    @objc func fire() { closure?() }
}

extension IndexSet {
    init(_ r: NSRange) { self.init(integersIn: r.location..<(r.location + r.length)) }
}
extension NSRange {
    var asRange: Range<Int> { location..<(location + length) }
}

final class DiffNSTableView: NSTableView {
    weak var coordinator: DiffTableView.Coordinator?
    private var moveArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let moveArea { removeTrackingArea(moveArea) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        moveArea = a
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if let c = coordinator {
            MainActor.assumeIsolated {
                c.updateHoverRow(windowPoint: event.locationInWindow)
                c.updateHover(windowPoint: event.locationInWindow, flags: event.modifierFlags)
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if let c = coordinator {
            MainActor.assumeIsolated {
                c.updateHoverRow(windowPoint: nil)
                c.updateHover(windowPoint: nil, flags: [])
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty, let chars = event.charactersIgnoringModifiers, let c = coordinator,
           MainActor.assumeIsolated({ c.handleKey(chars) }) {
            return
        }
        super.keyDown(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    @objc func copy(_ sender: Any?) {
        guard let c = coordinator else { return }
        MainActor.assumeIsolated { c.copySelection() }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            guard let c = coordinator else { return false }
            return MainActor.assumeIsolated { c.copyableText() != nil }
        }
        return super.validateUserInterfaceItem(item)
    }
}

final class DiffRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.accent.withAlphaComponent(0.18).setFill()
        bounds.fill()
        Theme.accent.setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
    override var isOpaque: Bool { true }
    override func drawBackground(in dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }
}
