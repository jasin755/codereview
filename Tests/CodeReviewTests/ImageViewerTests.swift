import SwiftUI
import XCTest
@testable import CodeReview

@MainActor
final class ImageViewerTests: XCTestCase {
    private func file(_ path: String, _ status: FileStatus = .modified, old: String? = "a1", new: String? = "b1") -> FileDiff {
        FileDiff(oldPath: path, newPath: path, status: status, oldBlob: old, newBlob: new, isBinary: true, similarity: nil,
                 hunks: [], additions: 0, deletions: 0)
    }

    private func image(_ w: Int, _ h: Int) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: w / 2, height: h / 2)      // 144 DPI, like @2x assets
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    func testVersionsOfAnImage() {
        XCTAssertNil(file("a.png", .added, old: "0000000").oldImageBlob)
        XCTAssertEqual(file("a.png", .added, old: "0000000").newImageBlob, "b1")
        XCTAssertNil(file("a.png", .deleted, new: "0000000").newImageBlob)
        XCTAssertFalse(file("a.png", .renamed, old: nil, new: nil).canShowImage)
        XCTAssertFalse(file("a.zip").canShowImage)
        XCTAssertEqual(ImageViewerMode.both.available(hasOld: false, hasNew: true), .after)
        XCTAssertEqual(ImageViewerMode.after.available(hasOld: true, hasNew: false), .before)
        XCTAssertEqual(ImageViewerMode.both.available(hasOld: true, hasNew: true), .both)
    }

    func testImagesOpenInTheViewerAndOtherFilesAsText() {
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "images", number: 1))
        defer { try? FileManager.default.removeItem(at: ReviewStore(pr: s.pr).url) }
        s.files = [file("a.png"), file("b.swift"), file("c.jpg"), file("d.png")]
        s.visible = [2, 1, 0]
        XCTAssertEqual(s.imagePaths, ["c.jpg", "a.png"])
        s.showFullFile(path: "a.png")
        XCTAssertEqual(s.imageRequest?.path, "a.png")
        XCTAssertNil(s.fullFileRequest)
        s.showFullFile(path: "b.swift")
        XCTAssertEqual(s.fullFileRequest?.path, "b.swift")
    }

    func testPixelSizeIgnoresDPI() {
        XCTAssertEqual(image(200, 100).pixelSize, CGSize(width: 200, height: 100))
    }

    func testFit() {
        let view = CGSize(width: 1040, height: 884)
        XCTAssertEqual(ImageCanvasView.fitMagnification(document: CGSize(width: 2000, height: 100), view: view, screenScale: 2), 0.5)
        XCTAssertEqual(ImageCanvasView.fitMagnification(document: CGSize(width: 100, height: 1600), view: view, screenScale: 2), 0.5)
        XCTAssertEqual(ImageCanvasView.fitMagnification(document: CGSize(width: 10, height: 10), view: view, screenScale: 2), 4)
    }

    func testZoomStaysWhenSwitchingVersionsAndResetsForAnotherImage() {
        let v = ImageCanvasView(frame: NSRect(x: 0, y: 0, width: 1040, height: 884))
        v.layoutSubtreeIfNeeded()
        func item(_ w: Int, _ h: Int) -> [ImageCanvas.Item] { [.init(label: "Po", color: .red, image: image(w, h))] }
        v.show(item(2000, 1000), path: "a")
        XCTAssertEqual(v.magnification, 0.5, accuracy: 0.001)
        v.zoom(by: 4)
        XCTAssertFalse(v.fits)
        v.show(item(2000, 1000), path: "a")
        XCTAssertEqual(v.magnification, 2, accuracy: 0.001)
        v.show(item(2000, 1000), path: "b")
        XCTAssertTrue(v.fits)
        XCTAssertEqual(v.magnification, 0.5, accuracy: 0.001)
    }

    func testDragMovesTheImageAndDoubleClickZooms() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 884), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let v = ImageCanvasView(frame: window.contentLayoutRect)
        window.contentView = v
        v.layoutSubtreeIfNeeded()
        v.show([.init(label: "Po", color: .red, image: image(4000, 4000))], path: "a")
        func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1) throws {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
            let target = try XCTUnwrap(v.hitTest(NSPoint(x: 520, y: 442)))
            switch type {
            case .leftMouseDown: target.mouseDown(with: e)
            case .leftMouseDragged: target.mouseDragged(with: e)
            default: target.mouseUp(with: e)
            }
        }
        let fitted = v.magnification
        try send(.leftMouseDown, 520, 442, clicks: 2)
        try send(.leftMouseUp, 520, 442, clicks: 2)
        XCTAssertEqual(v.magnification, 1 / window.backingScaleFactor, accuracy: 0.001)
        XCTAssertGreaterThan(v.magnification, fitted)

        let before = v.visiblePart
        try send(.leftMouseDown, 520, 442)
        try send(.leftMouseDragged, 570, 422)       // 50 right, 20 down: more of the left and top comes into view
        try send(.leftMouseUp, 570, 422)
        XCTAssertEqual(v.visiblePart.minX, before.minX - 50 / v.magnification, accuracy: 1)
        XCTAssertEqual(v.visiblePart.minY, before.minY - 20 / v.magnification, accuracy: 1)

        try send(.leftMouseDown, 520, 442, clicks: 2)
        XCTAssertTrue(v.fits)
        XCTAssertEqual(v.magnification, fitted, accuracy: 0.001)
    }

    func testKeyboard() throws {
        let s = ReviewSession(pr: PRRef(owner: "test", repo: "images-keys", number: 1))
        defer { try? FileManager.default.removeItem(at: ReviewStore(pr: s.pr).url) }
        s.files = [file("a.png"), file("b.png")]
        s.fullFiles = s.files
        s.visible = [0, 1]
        let host = NSHostingView(rootView: ImageViewerSheet(session: s, request: ImageViewerRequest(path: "a.png")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        func press(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                            windowNumber: window.windowNumber, context: nil, characters: chars,
                                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)))
            settle()
        }
        func segments(_ v: NSView) -> NSSegmentedControl? {
            (v as? NSSegmentedControl) ?? v.subviews.lazy.compactMap(segments).first
        }
        settle()
        let mode = try XCTUnwrap(segments(host))
        XCTAssertEqual(mode.selectedSegment, 0)
        try press(" ", 49)
        XCTAssertEqual(mode.selectedSegment, 1)
        try press(" ", 49)
        XCTAssertEqual(mode.selectedSegment, 2)

        try press("\u{F703}", 124, [.numericPad, .function])      // →
        try press("v", 9)
        XCTAssertEqual(s.viewState(s.files[0]), .unviewed)
        XCTAssertEqual(s.viewState(s.files[1]), .viewed)
    }
}
