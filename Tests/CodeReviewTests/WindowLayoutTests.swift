import XCTest
@testable import CodeReview

final class WindowLayoutTests: XCTestCase {
    func testDropsOnlyOversizedSavedSidebarWidths() throws {
        let suite = "cz.codereview.tests.windowlayout"
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        let wide = "NSSplitView Subview Frames main-AppWindow-1, SidebarNavigationSplitView"
        let ok = "NSSplitView Subview Frames other-AppWindow-1, SidebarNavigationSplitView"
        d.set(["0.000000, 0.000000, 600.000000, 949.000000, NO, NO", "600.000000, 0.000000, 912.000000, 949.000000, NO, NO"], forKey: wide)
        d.set(["0.000000, 0.000000, 340.000000, 949.000000, NO, NO", "341.000000, 0.000000, 1171.000000, 949.000000, NO, NO"], forKey: ok)
        d.set("0 0 1512 949 0 0 1512 949 ", forKey: "NSWindow Frame main-AppWindow-1")
        WindowLayout.dropOversizedSavedColumns(d)
        XCTAssertNil(d.object(forKey: wide))
        XCTAssertNotNil(d.object(forKey: ok))
        XCTAssertNotNil(d.object(forKey: "NSWindow Frame main-AppWindow-1"))
    }
}
