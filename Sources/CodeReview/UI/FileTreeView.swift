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
            // key by paths: after a compare-mode switch the same indices can point to different files
            if c.visibleKey != Coordinator.key(for: session) { c.rebuild() } else { c.refreshVisibleRows() }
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
        var visibleKey = 0

        @MainActor static func key(for s: ReviewSession) -> Int {
            var h = Hasher()
            h.combine(s.files.count)
            for i in s.visible { h.combine(i); h.combine(s.files[i].path) }
            return h.finalize()
        }
        private var programmatic = false

        init(session: ReviewSession) { self.session = session }

        @MainActor func rebuild() {
            visibleKey = Self.key(for: session)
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
            v.coordinator = self
            if let node = item as? TreeNode { MainActor.assumeIsolated { v.configure(node, session: session) } }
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

/// Sidebar row built from standard AppKit controls. (It used to draw its text by hand; inside the vibrant
/// source-list that path crashed in CoreText – "attempt to insert nil object" – while the tree was being refreshed.)
final class TreeCellView: NSTableCellView {
    var node: TreeNode?
    weak var coordinator: FileTreeView.Coordinator?

    private let checkView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let folderView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let commentView = NSImageView()
    private let trailingLabel = NSTextField(labelWithString: "")
    private var isDir = false
    private var hasComments = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        statusLabel.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.cell?.truncatesLastVisibleLine = true
        trailingLabel.font = .systemFont(ofSize: 10.5)
        trailingLabel.textColor = .tertiaryLabelColor
        trailingLabel.alignment = .right
        folderView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        folderView.contentTintColor = .secondaryLabelColor
        commentView.image = NSImage(systemSymbolName: "text.bubble.fill", accessibilityDescription: "komentáře")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        commentView.contentTintColor = .controlAccentColor
        for v in [checkView, statusLabel, folderView, nameLabel, commentView, trailingLabel] as [NSView] { addSubview(v) }
        textField = nameLabel
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @MainActor func configure(_ node: TreeNode, session s: ReviewSession) {
        self.node = node
        isDir = node.isDir
        let valid = node.fileIndices.filter { $0 < s.files.count }
        let viewedCount = valid.reduce(0) { $0 + (s.viewState(s.files[$1]) == .viewed ? 1 : 0) }
        let anyChanged = valid.contains { s.viewState(s.files[$0]) == .changedSinceViewed }
        let all = viewedCount == valid.count && viewedCount > 0
        let symbol = all ? "checkmark.circle.fill" : anyChanged ? "exclamationmark.circle" : viewedCount > 0 ? "circle.lefthalf.filled" : "circle"
        checkView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: all ? "zobrazeno" : "nezobrazeno")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        checkView.contentTintColor = all || viewedCount > 0 ? .systemGreen : anyChanged ? .systemOrange : .tertiaryLabelColor

        nameLabel.stringValue = node.name
        if let fi = node.fileIndex, fi < s.files.count {
            let f = s.files[fi]
            statusLabel.stringValue = f.status.letter
            statusLabel.textColor = switch f.status {
            case .added: .systemGreen
            case .deleted: .systemRed
            case .renamed, .copied: .systemPurple
            case .modified: .systemOrange
            }
            nameLabel.font = .systemFont(ofSize: 12)
            nameLabel.textColor = s.viewState(f) == .viewed ? .secondaryLabelColor : .labelColor
            hasComments = s.state.comments.contains { $0.path == f.path } || s.threads.contains { $0.path == f.path }
            trailingLabel.stringValue = "+\(f.additions) −\(f.deletions)"
        } else {
            statusLabel.stringValue = ""
            nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
            nameLabel.textColor = .labelColor
            hasComments = false
            trailingLabel.stringValue = "\(viewedCount)/\(valid.count)"
        }
        statusLabel.isHidden = isDir
        folderView.isHidden = !isDir
        commentView.isHidden = !hasComments
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        var x: CGFloat = 2
        checkView.frame = NSRect(x: x, y: (h - 16) / 2, width: 16, height: 16)
        x += 20
        if isDir {
            folderView.frame = NSRect(x: x, y: (h - 14) / 2, width: 15, height: 14)
            x += 19
        } else {
            statusLabel.sizeToFit()
            statusLabel.frame = NSRect(x: x, y: (h - statusLabel.frame.height) / 2, width: 12, height: statusLabel.frame.height)
            x += 14
        }
        trailingLabel.sizeToFit()
        let tw = trailingLabel.frame.width
        let right = bounds.width - 6
        trailingLabel.frame = NSRect(x: right - tw, y: (h - trailingLabel.frame.height) / 2, width: tw, height: trailingLabel.frame.height)
        var nameRight = right - tw - 6
        if hasComments {
            commentView.frame = NSRect(x: right - tw - 17, y: (h - 12) / 2, width: 13, height: 12)
            nameRight -= 16
        }
        let nh = nameLabel.intrinsicContentSize.height
        nameLabel.frame = NSRect(x: x, y: (h - nh) / 2, width: max(10, nameRight - x), height: nh)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if checkView.frame.insetBy(dx: -2, dy: -2).contains(p), let node, let c = coordinator {
            MainActor.assumeIsolated {
                let s = c.session
                let valid = node.fileIndices.filter { $0 < s.files.count }
                let paths = valid.map { s.files[$0].path }
                let allViewed = valid.allSatisfy { s.viewState(s.files[$0]) == .viewed }
                s.setViewed(paths, !allViewed)
            }
            return
        }
        super.mouseDown(with: event)
    }
}
