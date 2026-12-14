import AppKit
import SwiftUI

struct ImageViewerRequest: Identifiable {
    let id = UUID()
    var path: String
}

/// Which versions of the image are on screen.
enum ImageViewerMode: String, CaseIterable, Identifiable {
    case both = "Vedle sebe", before = "Před", after = "Po"
    var id: String { rawValue }

    /// The mode that makes sense for a file: an added or deleted image has only one version.
    func available(hasOld: Bool, hasNew: Bool) -> ImageViewerMode {
        if hasOld && hasNew { return self }
        return hasOld ? .before : .after
    }
}

/// Modal that shows an image of the PR as large as the window allows, with zoom and a walk through all images.
struct ImageViewerSheet: View {
    var session: ReviewSession
    @Environment(\.dismiss) private var dismiss
    /// Images of the (filtered) PR when the sheet was opened – marking one as viewed must not change the list.
    @State private var paths: [String]
    @State private var path: String
    @State private var mode = ImageViewerMode.both
    @State private var images: [String: NSImage] = [:]
    @State private var errors: [String: String] = [:]
    @State private var zoom = ImageZoom()
    @State private var hostSize = NSApp.mainWindow?.frame.size ?? CGSize(width: 1300, height: 900)

    init(session: ReviewSession, request: ImageViewerRequest) {
        self.session = session
        let all = session.imagePaths
        _paths = State(initialValue: all.contains(request.path) ? all : [request.path])
        _path = State(initialValue: request.path)
    }

    private var file: FileDiff? { session.files.first { $0.path == path } }
    private var old: String? { file?.oldImageBlob }
    private var new: String? { file?.newImageBlob }
    private var shownMode: ImageViewerMode { mode.available(hasOld: old != nil, hasNew: new != nil) }
    private var position: Int { paths.firstIndex(of: path) ?? 0 }
    private var shownBlobs: [(label: String, color: NSColor, sha: String)] {
        var r: [(label: String, color: NSColor, sha: String)] = []
        if shownMode != .after, let old { r.append(("Před", .systemRed, old)) }
        if shownMode != .before, let new { r.append(("Po", Theme.viewedGreen, new)) }
        return r
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: max(900, hostSize.width - 80), height: max(560, hostSize.height - 110))
        .task(id: path) {
            for sha in [old, new].compactMap({ $0 }) where images[sha] == nil {
                do { images[sha] = try await session.loadImage(sha) } catch is CancellationError { return } catch {
                    errors[sha] = error.localizedDescription
                }
            }
        }
        .onDisappear {
            // Leave the diff at the image the user ended on.
            if let i = session.files.firstIndex(where: { $0.path == path }), session.visible.contains(i), session.currentFile != i {
                session.scrollTo(file: i)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(path).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.head)
                Text(dimensions).font(.callout).foregroundStyle(.secondary)
                Text("Dvojklik nebo gesto přiblíží · tažením posuneš · ← → další obrázek" + (old != nil && new != nil ? " · mezerník střídá Před a Po" : ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if old != nil && new != nil {
                Picker("", selection: $mode) { ForEach(ImageViewerMode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .background {
                        // Flipping between the versions in one place shows small differences best.
                        Button("") { mode = mode == .before ? .after : .before }
                            .keyboardShortcut(.space, modifiers: []).opacity(0).accessibilityHidden(true)
                    }
            }
            HStack(spacing: 4) {
                Button { zoom.step(1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .keyboardShortcut("-", modifiers: .command).help("Oddálit (⌘−)")
                Text("\(zoom.percent) %").font(.callout.monospacedDigit()).frame(minWidth: 52)
                Button { zoom.step(1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                    .keyboardShortcut("+", modifiers: .command).help("Přiblížit (⌘+)")
                Button("Na okno") { zoom.fit() }
                    .keyboardShortcut("0", modifiers: .command).help("Celý obrázek do okna (⌘0)")
                Button("1 : 1") { zoom.actualSize() }
                    .keyboardShortcut("1", modifiers: .command).help("Skutečná velikost, 100 % (⌘1)")
            }
            if paths.count > 1 {
                HStack(spacing: 4) {
                    Button { go(-1) } label: { Image(systemName: "chevron.left") }
                        .keyboardShortcut(.leftArrow, modifiers: []).help("Předchozí obrázek (←)").disabled(position == 0)
                    Text("\(position + 1) z \(paths.count)").font(.callout.monospacedDigit()).frame(minWidth: 60)
                    Button { go(1) } label: { Image(systemName: "chevron.right") }
                        .keyboardShortcut(.rightArrow, modifiers: []).help("Další obrázek (→)").disabled(position == paths.count - 1)
                }
            }
            if let f = file {
                let viewed = session.viewState(f) == .viewed
                Button { session.toggleViewed(path) } label: {
                    Label("Viewed", systemImage: viewed ? "checkmark.square.fill" : "square")
                        .foregroundStyle(viewed ? Color(nsColor: Theme.viewedGreen) : .primary)
                }
                .keyboardShortcut("v", modifiers: []).help("Označit jako zobrazené (v)")
            }
            Button("Zavřít") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    @ViewBuilder private var content: some View {
        let blobs = shownBlobs
        if blobs.isEmpty {
            ContentUnavailableView("Obrázek už v diffu není", systemImage: "photo")
        } else if let err = blobs.lazy.compactMap({ errors[$0.sha] }).first {
            ContentUnavailableView("Obrázek nejde zobrazit", systemImage: "photo.badge.exclamationmark", description: Text(err))
        } else if blobs.contains(where: { images[$0.sha] == nil }) {
            ProgressView()
        } else {
            ImageCanvas(path: path, items: blobs.map { .init(label: $0.label, color: $0.color, image: images[$0.sha]!) }, zoom: zoom)
        }
    }

    private var dimensions: String {
        func size(_ sha: String?) -> String? {
            sha.flatMap { images[$0] }.map { "\(Int($0.pixelSize.width)) × \(Int($0.pixelSize.height)) px" }
        }
        switch (size(old), size(new)) {
        case let (a?, b?): return a == b ? a : "Rozměry se změnily: \(a) → \(b)"
        case let (a?, nil): return new == nil ? "Smazaný obrázek · \(a)" : a
        case let (nil, b?): return old == nil ? "Nový obrázek · \(b)" : b
        default: return " "
        }
    }

    private func go(_ delta: Int) {
        let i = position + delta
        if paths.indices.contains(i) { path = paths[i] }
    }
}

extension NSImage {
    /// Size in pixels (`size` depends on the DPI stored in the file); vector images have only `size`.
    var pixelSize: CGSize {
        let w = representations.map(\.pixelsWide).max() ?? 0, h = representations.map(\.pixelsHigh).max() ?? 0
        return w > 0 && h > 0 ? CGSize(width: w, height: h) : CGSize(width: max(size.width, 1), height: max(size.height, 1))
    }
}

/// Connects the zoom buttons with the AppKit view. Percent = screen pixels per image pixel.
@MainActor @Observable final class ImageZoom {
    fileprivate(set) var percent = 100
    @ObservationIgnored fileprivate weak var view: ImageCanvasView?

    func step(_ factor: CGFloat) { view?.zoom(by: factor) }
    func fit() { view?.zoomToFit() }
    func actualSize() { view?.zoomToActualSize(at: nil) }
}

struct ImageCanvas: NSViewRepresentable {
    struct Item {
        var label: String
        var color: NSColor
        var image: NSImage
    }
    var path: String
    var items: [Item]
    var zoom: ImageZoom

    func makeNSView(context: Context) -> ImageCanvasView {
        let v = ImageCanvasView()
        v.onZoom = { [weak zoom] p in
            // Reported during layout, where SwiftUI state must not change.
            DispatchQueue.main.async { if zoom?.percent != p { zoom?.percent = p } }
        }
        return v
    }

    func updateNSView(_ v: ImageCanvasView, context: Context) {
        zoom.view = v
        v.show(items, path: path)
    }
}

/// All images lie in one document, so both versions always zoom and scroll together.
final class ImageCanvasView: NSView {
    private let scroll = NSScrollView()
    private let document = ImageDocumentView()
    private let labels = ImageLabelsView()
    private var path: String?
    /// The image follows the size of the window until the user zooms.
    private(set) var fits = true
    var onZoom: ((Int) -> Void)?
    var magnification: CGFloat { scroll.magnification }
    /// Visible part of the document in image pixels.
    var visiblePart: NSRect { scroll.contentView.bounds }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.contentView = CenteringClipView()
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.emptyBg
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.01
        scroll.maxMagnification = 32
        scroll.documentView = document
        scroll.contentView.postsBoundsChangedNotifications = true
        labels.document = document
        addSubview(scroll)
        addSubview(labels)
        document.onDoubleClick = { [weak self] p in
            guard let self else { return }
            if self.fits { self.zoomToActualSize(at: p) } else { self.zoomToFit() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(userZoomed), name: NSScrollView.willStartLiveMagnifyNotification,
                                               object: scroll)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ items: [ImageCanvas.Item], path: String) {
        let oldSize = document.frame.size
        guard path != self.path || !document.shows(items) else { return }
        document.items = items
        // Switching between versions of the same size keeps the zoom and the place.
        if path != self.path || document.frame.size != oldSize { fits = true }
        self.path = path
        if fits { zoomToFit() }
        document.needsDisplay = true
        labels.needsDisplay = true
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        labels.frame = bounds
        if fits { zoomToFit() }
    }

    private var screenScale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// Largest zoom that shows everything, with room for the labels. Tiny icons are enlarged at most 8×.
    static func fitMagnification(document: CGSize, view: CGSize, screenScale: CGFloat) -> CGFloat {
        guard document.width > 0, document.height > 0 else { return 1 }
        let m = min((view.width - 40) / document.width, (view.height - 84) / document.height, 8 / screenScale)
        return max(m, 0.01)
    }

    func zoomToFit() {
        fits = true
        guard bounds.width > 100, bounds.height > 100 else { return }
        scroll.magnification = Self.fitMagnification(document: document.frame.size, view: bounds.size, screenScale: screenScale)
        boundsChanged()
    }

    func zoomToActualSize(at point: NSPoint?) { setZoom(1 / screenScale, at: point) }
    func zoom(by factor: CGFloat) { setZoom(scroll.magnification * factor, at: nil) }

    private func setZoom(_ m: CGFloat, at point: NSPoint?) {
        fits = false
        let v = scroll.contentView.bounds
        scroll.setMagnification(m, centeredAt: point ?? NSPoint(x: v.midX, y: v.midY))
        boundsChanged()
    }

    @objc private func userZoomed() { fits = false }

    @objc private func boundsChanged() {
        document.magnification = scroll.magnification * screenScale
        labels.needsDisplay = true
        onZoom?(Int((scroll.magnification * screenScale * 100).rounded()))
    }
}

/// Keeps a document smaller than the view in the middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let d = documentView?.frame else { return r }
        if d.width < r.width { r.origin.x = (d.width - r.width) / 2 }
        if d.height < r.height { r.origin.y = (d.height - r.height) / 2 }
        return r
    }
}

/// Draws the images side by side; one point = one image pixel.
private final class ImageDocumentView: NSView {
    private(set) var frames: [NSRect] = []
    var onDoubleClick: ((NSPoint) -> Void)?
    /// Screen pixels per image pixel.
    var magnification: CGFloat = 1 { didSet { if oldValue != magnification { needsDisplay = true } } }
    var items: [ImageCanvas.Item] = [] {
        didSet {
            let sizes = items.map(\.image.pixelSize)
            let gap = max(8, (sizes.map(\.width).reduce(0, +) * 0.03).rounded())
            var x: CGFloat = 0
            frames = sizes.map { s in
                defer { x += s.width + gap }
                return NSRect(x: x, y: 0, width: s.width, height: s.height)
            }
            setFrameSize(NSSize(width: max(0, x - gap), height: sizes.map(\.height).max() ?? 0))
        }
    }

    func shows(_ other: [ImageCanvas.Item]) -> Bool {
        items.count == other.count && zip(items, other).allSatisfy { $0.image === $1.image && $0.label == $1.label }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current else { return }
        // Enlarged pixels stay sharp, so differences of single pixels are visible.
        ctx.imageInterpolation = magnification >= 3 ? .none : .high
        for (item, frame) in zip(items, frames) where frame.intersects(dirtyRect) {
            drawCheckerboard(frame.intersection(dirtyRect), origin: frame.origin, ctx.cgContext)
            item.image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                            hints: [.interpolation: NSNumber(value: ctx.imageInterpolation.rawValue)])
        }
    }

    /// Background of transparent images (a white icon would be invisible on white).
    private func drawCheckerboard(_ r: NSRect, origin: NSPoint, _ ctx: CGContext) {
        ctx.setFillColor(NSColor(white: 0.80, alpha: 1).cgColor)
        ctx.fill(r)
        let cell = 20 / max(magnification, 0.001)
        var cells: [CGRect] = []
        for row in Int((r.minY - origin.y) / cell)...Int((r.maxY - origin.y) / cell) {
            for col in Int((r.minX - origin.x) / cell)...Int((r.maxX - origin.x) / cell) where (row + col) % 2 == 0 {
                cells.append(CGRect(x: origin.x + CGFloat(col) * cell, y: origin.y + CGFloat(row) * cell, width: cell, height: cell).intersection(r))
            }
        }
        ctx.setFillColor(NSColor(white: 0.70, alpha: 1).cgColor)
        ctx.fill(cells)
    }

    // MARK: Mouse: drag moves the image, double click zooms

    private var dragPoint = NSPoint.zero

    override func mouseDown(with event: NSEvent) {
        dragPoint = event.locationInWindow
        if event.clickCount == 2 { onDoubleClick?(convert(event.locationInWindow, from: nil)) } else { NSCursor.closedHand.push() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let clip = superview as? NSClipView, let scroll = enclosingScrollView else { return }
        let m = scroll.magnification
        let o = clip.bounds.origin
        let p = event.locationInWindow      // window coordinates: y goes up, the image's goes down
        let target = NSRect(origin: NSPoint(x: o.x - (p.x - dragPoint.x) / m, y: o.y + (p.y - dragPoint.y) / m), size: clip.bounds.size)
        dragPoint = p
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
    }

    override func mouseUp(with event: NSEvent) {
        if event.clickCount != 2 { NSCursor.pop() }
    }
}

/// “Před” / “Po” above the images, in constant size at any zoom.
private final class ImageLabelsView: NSView {
    weak var document: ImageDocumentView?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let document else { return }
        for (item, frame) in zip(document.items, document.frames) {
            let f = convert(frame, from: document)
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
            let size = (item.label as NSString).size(withAttributes: a)
            let r = NSRect(x: max(8, f.minX), y: max(8, f.minY - 28), width: size.width + 16, height: 22)
            guard r.maxX < max(f.maxX, f.minX + r.width + 1), f.minX < bounds.maxX else { continue }
            item.color.setFill()
            NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
            (item.label as NSString).draw(at: NSPoint(x: r.minX + 8, y: r.minY + 3.5), withAttributes: a)
        }
    }
}
