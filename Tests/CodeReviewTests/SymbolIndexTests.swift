import XCTest
@testable import CodeReview

final class SymbolIndexTests: XCTestCase {
    let code = """
    import SwiftUI

    /// Docs { not a brace }
    public struct PrimaryButton: View {
        let title: String
        @State private var isPressed = false
        public static let height: CGFloat = 48

        enum Style { case primary, secondary(Int), tertiary = 3 }

        var body: some View {
            let local = "{"
            Button(title) { action() }
                .frame(width: 320)
        }

        func action() {
            let inner = 1
            switch Style.primary { case .primary: break; default: break }
        }

        init(title: String) { self.title = title }
    }

    extension PrimaryButton {
        @MainActor func tapped() {}
    }

    final class Store<State>: ObservableObject {}
    protocol Themable { var theme: Theme { get } }
    typealias Handler = () -> Void
    """

    func testParse() {
        let syms = SymbolIndex.parse(code, path: "A.swift")
        let names = Set(syms.map(\.name))
        for n in ["PrimaryButton", "title", "isPressed", "height", "Style", "primary", "secondary", "tertiary",
                  "body", "action", "init", "tapped", "Store", "Themable", "theme", "Handler"] {
            XCTAssertTrue(names.contains(n), "missing \(n)")
        }
        XCTAssertFalse(names.contains("local"))
        XCTAssertFalse(names.contains("inner"))
        let fb = syms.first { $0.name == "PrimaryButton" && $0.kind == .struct }
        XCTAssertEqual(fb?.line, 4)
        XCTAssertEqual(syms.first { $0.name == "title" }?.container, "PrimaryButton")
        XCTAssertEqual(syms.first { $0.name == "secondary" }?.container, "PrimaryButton.Style")
        XCTAssertEqual(syms.first { $0.name == "tapped" }?.container, "PrimaryButton")
    }

    func testWordAt() {
        let line = "    Button(title) { self.action() }"
        XCTAssertEqual(SymbolIndex.word(in: line, at: 6)?.word, "Button")
        let w = SymbolIndex.word(in: line, at: 27)
        XCTAssertEqual(w?.word, "action")
        XCTAssertEqual(w?.isMember, true)
        XCTAssertNil(SymbolIndex.word(in: line, at: 1))
    }

    func testDeclarationVsUse() {
        func decl(_ line: String, _ word: String, occurrence: Int = 0) -> Bool? {
            var r = line.startIndex..<line.startIndex
            for _ in 0...occurrence { r = line.range(of: word, range: r.upperBound..<line.endIndex)! }
            return SymbolIndex.word(in: line, at: line.distance(from: line.startIndex, to: r.lowerBound) + 1)?.isDeclaration
        }
        XCTAssertEqual(decl("+                PillView(.icon(.system(Asset.star.image)))", "PillView"), false)
        XCTAssertEqual(decl("public struct PillView: View {", "PillView"), true)
        XCTAssertEqual(decl("public struct PillView: View {", "View", occurrence: 1), false)
        XCTAssertEqual(decl("extension PillView {", "PillView"), false)
        XCTAssertEqual(decl("    @MainActor public func action(_ x: Int) {", "action"), true)
        XCTAssertEqual(decl("        self.action(1)", "action"), false)
        XCTAssertEqual(decl("    case primary, secondary(Int)", "secondary"), true)
        XCTAssertEqual(decl("    case .primary: break", "primary"), false)
        XCTAssertEqual(decl("enum Style { case primary, secondary }", "secondary"), true)
        XCTAssertEqual(decl("    let title: String", "title"), true)
        XCTAssertEqual(decl("        Text(title)", "title"), false)
        XCTAssertEqual(decl("    let title: String = defaultTitle", "defaultTitle"), false)
        XCTAssertEqual(decl("    init(title: String) {", "init"), true)
    }

    func testRankingPrefersProductionSources() {
        let idx = SymbolIndex(root: URL(fileURLWithPath: "/"))
        let docs = SymbolIndex.parse("struct State {}", path: "Sources/Lib/Documentation.docc/Tutorial/code.swift")
        let tests = SymbolIndex.parse("struct State {}", path: "Tests/LibTests/StateTests.swift")
        let prod = SymbolIndex.parse("struct State {}", path: "Modules/Feature/Sources/State.swift")
        idx.setForTesting(docs + tests + prod)
        XCTAssertEqual(idx.candidates(for: "State", isMember: false, fromPath: "Sources/Lib/Store.swift").first?.path,
                       "Modules/Feature/Sources/State.swift")
    }
}
