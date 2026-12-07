import AppKit
import SwiftUI

final class TreeNode {
    let name: String
    let dirPath: String
    var children: [TreeNode] = []
    var fileIndex: Int?
    weak var parent: TreeNode?
    var fileIndices: [Int] = []   // all files below (for progress)

    init(name: String, dirPath: String, fileIndex: Int? = nil) {
        self.name = name; self.dirPath = dirPath; self.fileIndex = fileIndex
    }
    var isDir: Bool { fileIndex == nil }
}

/// Sidebar file tree with viewed state; follows the diff scroll position.
struct FileTreeView: NSViewRepresentable {
    let session: ReviewSession
    let rowsVersion: Int
    let currentFile: Int?

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let outline = NSOutlineView()
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowHeight = 22
        outline.indentationPerLevel = 12
        outline.autoresizesOutlineColumn = false
        outline.floatsGroupRows = false
        let col = NSTableColumn(identifier: .init("c"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.action = #selector(Coordinator.clicked)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu
        scroll.documentView = outline
        context.coordinator.outline = outline
        context.coordinator.rebuild()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        c.session = session
        if c.lastVersion != rowsVersion {
            c.lastVersion = rowsVersion
            if c.visibleKey != session.visible { c.rebuild() } else { c.refreshVisibleRows() }
        }
        if c.lastCurrent != currentFile {
            c.lastCurrent = currentFile
            c.reveal(currentFile)
        }
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var session: ReviewSession
        weak var outline: NSOutlineView!
        var root = TreeNode(name: "", dirPath: "")
        var nodeForFile: [Int: TreeNode] = [:]
        var collapsedDirs = Set<String>()
        var lastVersion = -1
        var lastCurrent: Int?
        var visibleKey: [Int] = []
        private var programmatic = false

        init(session: ReviewSession) { self.session = session }

        @MainActor func rebuild() {
            visibleKey = session.visible
            let r = TreeNode(name: "", dirPath: "")
            nodeForFile = [:]
            var dirs: [String: TreeNode] = ["": r]
            for fi in session.visible {
                let path = session.files[fi].path
                let comps = path.split(separator: "/").map(String.init)
                var parent = r
                var acc = ""
                for comp in comps.dropLast() {
                    acc = acc.isEmpty ? comp : acc + "/" + comp
                    if let d = dirs[acc] { parent = d; continue }
                    let d = TreeNode(name: comp, dirPath: acc)
                    d.parent = parent
                    parent.children.append(d)
                    dirs[acc] = d
                    parent = d
                }
                let leaf = TreeNode(name: comps.last ?? path, dirPath: parent.dirPath, fileIndex: fi)
                leaf.parent = parent
                parent.children.append(leaf)
                nodeForFile[fi] = leaf
            }
            // compress single-child directory chains: a/b/c
            func compress(_ n: TreeNode) -> TreeNode {
                n.children = n.children.map(compress)
                if n.isDir, n !== r, n.children.count == 1, let only = n.children.first, only.isDir {
                    let merged = TreeNode(name: n.name + "/" + only.name, dirPath: only.dirPath)
                    merged.children = only.children
                    merged.parent = n.parent
                    for c in merged.children { c.parent = merged }
                    return merged
                }
                return n
            }
            root = compress(r)
            func collect(_ n: TreeNode) -> [Int] {
                if let f = n.fileIndex { n.fileIndices = [f]; return [f] }
                n.fileIndices = n.children.flatMap(collect)
                return n.fileIndices
            }
            _ = collect(root)

            let origin = outline.enclosingScrollView?.contentView.bounds.origin
            programmatic = true
            outline.reloadData()
            func expand(_ n: TreeNode) {
                for c in n.children where c.isDir {
                    if !collapsedDirs.contains(c.dirPath) { outline.expandItem(c) }
                    expand(c)
                }
            }
            expand(root)
            programmatic = false
            if let origin { outline.enclosingScrollView?.contentView.scroll(to: origin) }
            reveal(session.currentFile)
        }

        @MainActor func refreshVisibleRows() {
            let r = outline.rows(in: outline.visibleRect)
            outline.reloadData(forRowIndexes: IndexSet(r), columnIndexes: [0])
        }

        @MainActor func reveal(_ fi: Int?) {
            guard let fi, let node = nodeForFile[fi] else { return }
            programmatic = true
            var chain: [TreeNode] = []
            var p = node.parent
            while let n = p, n !== root { chain.insert(n, at: 0); p = n.parent }
            for n in chain where !outline.isItemExpanded(n) { outline.expandItem(n) }
            let row = outline.row(forItem: node)
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
            programmatic = false
        }

        // Data source
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            ((item as? TreeNode) ?? root).children.count
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            ((item as? TreeNode) ?? root).children[index]
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? TreeNode)?.isDir ?? false
        }
        func outlineViewItemDidCollapse(_ notification: Notification) {
            if !programmatic, let n = notification.userInfo?["NSObject"] as? TreeNode { collapsedDirs.insert(n.dirPath) }
        }
        func outlineViewItemDidExpand(_ notification: Notification) {
            if !programmatic, let n = notification.userInfo?["NSObject"] as? TreeNode { collapsedDirs.remove(n.dirPath) }
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("tree")
            let v = (outlineView.makeView(withIdentifier: id, owner: nil) as? TreeCellView) ?? {
                let c = TreeCellView(); c.identifier = id; return c
            }()
            v.node = item as? TreeNode
            v.coordinator = self
            v.needsDisplay = true
            return v
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !programmatic else { return }
            MainActor.assumeIsolated {
                let r = outline.selectedRow
                guard r >= 0, let n = outline.item(atRow: r) as? TreeNode, let fi = n.fileIndex else { return }
                lastCurrent = fi
                session.scrollTo(file: fi)
            }
        }

        @objc func clicked() {
            MainActor.assumeIsolated {
                let r = outline.clickedRow
                guard r >= 0, let n = outline.item(atRow: r) as? TreeNode else { return }
                if n.isDir {
                    if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
                } else if let fi = n.fileIndex {
                    lastCurrent = fi
                    session.scrollTo(file: fi)
                }
            }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            MainActor.assumeIsolated {
                menu.removeAllItems()
                let r = outline.clickedRow
                guard r >= 0, let n = outline.item(atRow: r) as? TreeNode else { return }
                let paths = n.fileIndices.map { session.files[$0].path }
                func add(_ t: String, _ a: @escaping () -> Void) {
                    let i = ClosureMenuItem(title: t, action: #selector(ClosureMenuItem.fire), keyEquivalent: "")
                    i.target = i; i.closure = a; menu.addItem(i)
                }
                add(n.isDir ? "Označit vše v \(n.name) jako zobrazené (\(paths.count))" : "Označit jako zobrazené") { [weak self] in
                    self?.session.setViewed(paths, true)
                }
                add(n.isDir ? "Označit vše v \(n.name) jako nezobrazené" : "Označit jako nezobrazené") { [weak self] in
                    self?.session.setViewed(paths, false)
                }
                if n.isDir {
                    add("Filtrovat jen tento adresář") { [weak self] in self?.session.filterText = n.dirPath + "/" }
                    add("Přidat do skip vzorů (\(n.dirPath)/**)") { [weak self] in
                        guard let s = self?.session else { return }
                        s.setSkipPatterns(s.state.skipPatterns + ["\(n.dirPath)/**"])
                    }
                }
                add("Kopírovat cestu") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(n.isDir ? n.dirPath : paths.first ?? "", forType: .string)
                }
            }
        }
    }
}

final class TreeCellView: NSTableCellView {
    var node: TreeNode?
    weak var coordinator: FileTreeView.Coordinator?
    private var checkRect = NSRect.zero

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if checkRect.contains(p), let node, let c = coordinator {
            MainActor.assumeIsolated {
                let s = c.session
                let paths = node.fileIndices.map { s.files[$0].path }
                let allViewed = node.fileIndices.allSatisfy { s.viewState(s.files[$0]) == .viewed }
                s.setViewed(paths, !allViewed)
            }
            return
        }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let node, let c = coordinator else { return }
        MainActor.assumeIsolated {
            let s = c.session
            let h = bounds.height
            var x: CGFloat = 2
            let right = bounds.width - 6
            let font = NSFont.systemFont(ofSize: 12)
            let small = NSFont.systemFont(ofSize: 10.5)
            // checkbox
            let viewedCount = node.fileIndices.reduce(0) { $0 + (s.viewState(s.files[$1]) == .viewed ? 1 : 0) }
            let anyChanged = node.fileIndices.contains { s.viewState(s.files[$0]) == .changedSinceViewed }
            let all = viewedCount == node.fileIndices.count && viewedCount > 0
            let symbol = all ? "checkmark.circle.fill" : anyChanged ? "exclamationmark.circle" : viewedCount > 0 ? "circle.lefthalf.filled" : "circle"
            let tint: NSColor = all ? Theme.viewedGreen : anyChanged ? Theme.changedOrange : viewedCount > 0 ? Theme.viewedGreen : .tertiaryLabelColor
            checkRect = NSRect(x: x, y: (h - 16) / 2, width: 16, height: 16)
            NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [tint])))?
                .draw(in: checkRect)
            x += 20

            var nameColor = NSColor.labelColor
            var trailing = ""
            var hasComments = false
            if let fi = node.fileIndex {
                let f = s.files[fi]
                let col: NSColor = switch f.status {
                case .added: Theme.viewedGreen
                case .deleted: .systemRed
                case .renamed, .copied: .systemPurple
                case .modified: Theme.changedOrange
                }
                (f.status.letter as NSString).draw(at: NSPoint(x: x, y: (h - 14) / 2),
                                                   withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .bold), .foregroundColor: col])
                x += 13
                if s.viewState(f) == .viewed { nameColor = .secondaryLabelColor }
                let comments = s.state.comments.contains { $0.path == f.path } || s.threads.contains { $0.path == f.path }
                hasComments = comments
                trailing = "+\(f.additions) −\(f.deletions)"
            } else {
                NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))?
                    .draw(in: NSRect(x: x, y: (h - 13) / 2, width: 14, height: 13))
                x += 18
                trailing = "\(viewedCount)/\(node.fileIndices.count)"
            }
            let ta: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: NSColor.tertiaryLabelColor]
            let tw = (trailing as NSString).size(withAttributes: ta).width
            (trailing as NSString).draw(at: NSPoint(x: right - tw, y: (h - 13) / 2), withAttributes: ta)
            var trailingW = tw
            if hasComments {
                trailingW += 16
                NSImage(systemSymbolName: "text.bubble.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 10, weight: .regular).applying(.init(paletteColors: [Theme.accent])))?
                    .draw(in: NSRect(x: right - tw - 15, y: (h - 12) / 2, width: 12, height: 12))
            }
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingMiddle
            let nameRect = NSRect(x: x, y: (h - 16) / 2, width: max(10, right - trailingW - 6 - x), height: 16)
            (node.name as NSString).draw(with: nameRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                         attributes: [.font: node.isDir ? NSFont.systemFont(ofSize: 12, weight: .medium) : font,
                                                      .foregroundColor: nameColor, .paragraphStyle: para])
        }
    }
}
