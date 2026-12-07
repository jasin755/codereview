import XCTest
@testable import CodeReview

final class FilterTests: XCTestCase {
    func ok(_ filter: String, _ path: String) -> Bool { FilterTerm.parse(filter).allSatisfy { $0.matches(path) } }

    func testTerms() {
        let p = "Modules/UIKitExtras/Sources/Components/Pill/PillView.swift"
        XCTAssertTrue(ok("pill", p))
        XCTAssertTrue(ok("*.swift", p))
        XCTAssertFalse(ok("*.png", p))
        XCTAssertTrue(ok("Pill/*.swift", p))
        XCTAssertTrue(ok("Modules/**/Pill*.swift", p))
        XCTAssertFalse(ok("!Pill", p))
        XCTAssertTrue(ok("UIKitExtras !Tests", p))
        XCTAssertFalse(ok("UIKitExtras !Components", p))
        XCTAssertTrue(ok("", p))
    }
}
