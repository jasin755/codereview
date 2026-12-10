import XCTest
@testable import CodeReview

final class DiffParserTests: XCTestCase {
    func testParsesModifiedAddedRenamed() {
        let diff = """
        diff --git a/A.swift b/A.swift
        index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644
        --- a/A.swift
        +++ b/A.swift
        @@ -1,3 +1,3 @@ struct A
         let a = 1
        -let b = 2
        +let b = 3
         let c = 4
        diff --git a/New File.swift b/New File.swift
        new file mode 100644
        index 0000000000000000000000000000000000000000..3333333333333333333333333333333333333333
        --- /dev/null
        +++ b/New File.swift
        @@ -0,0 +1,2 @@
        +line1
        +line2
        \\ No newline at end of file
        diff --git a/old.png b/new.png
        similarity index 100%
        rename from old.png
        rename to new.png
        diff --git a/img.png b/img.png
        index 4444444444444444444444444444444444444444..5555555555555555555555555555555555555555 100644
        Binary files a/img.png and b/img.png differ

        """
        let files = DiffParser.parse(Data(diff.utf8))
        XCTAssertEqual(files.count, 4)
        XCTAssertEqual(files[0].path, "A.swift")
        XCTAssertEqual(files[0].additions, 1)
        XCTAssertEqual(files[0].deletions, 1)
        XCTAssertEqual(files[0].hunks[0].lines.count, 4)
        XCTAssertEqual(files[0].hunks[0].lines[2].newNumber, 2)
        XCTAssertEqual(files[0].locate(line: 2, side: .right)?.line, 2)
        XCTAssertEqual(files[0].locate(line: 2, side: .left)?.line, 1)
        XCTAssertEqual(files[1].status, .added)
        XCTAssertEqual(files[1].path, "New File.swift")
        XCTAssertEqual(files[1].additions, 2)
        XCTAssertEqual(files[2].status, .renamed)
        XCTAssertEqual(files[2].oldPath, "old.png")
        XCTAssertEqual(files[2].newPath, "new.png")
        XCTAssertTrue(files[3].isBinary)
        XCTAssertEqual(files[3].newBlob, "5555555555555555555555555555555555555555")
    }

    func testPathWithSpaceHasNoTrailingTab() {
        let diff = "diff --git a/My Ext/A B.swift b/My Ext/A B.swift\nindex aaaaaaa..bbbbbbb 100644\n--- a/My Ext/A B.swift\t\n+++ b/My Ext/A B.swift\t\n@@ -1 +1 @@\n-a\n+b\n"
        let f = DiffParser.parse(Data(diff.utf8))
        XCTAssertEqual(f.first?.path, "My Ext/A B.swift")
    }

    func testHunkWithDashDashLines() {
        // a removed line starting with "-- " must not be treated as a file header
        let diff = """
        diff --git a/x.sql b/x.sql
        index aaaaaaa..bbbbbbb 100644
        --- a/x.sql
        +++ b/x.sql
        @@ -1,2 +1,1 @@
        --- comment
         select 1;

        """
        let f = DiffParser.parse(Data(diff.utf8))
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f[0].deletions, 1)
        XCTAssertEqual(f[0].hunks[0].lines[0].text, "-- comment")
    }

    func testGlob() {
        XCTAssertTrue(Glob("**/__Snapshots__/**").matches("App/Tests/__Snapshots__/a/b.png"))
        XCTAssertTrue(Glob("graph.json").matches("graph.json"))
        XCTAssertTrue(Glob("*.png").matches("a/b/c.png"))
        XCTAssertFalse(Glob("Documentation/**/*.png").matches("Modules/x.png"))
        XCTAssertTrue(Glob("Documentation/**/*.png").matches("Documentation/Development/Shots/x.png"))
    }

    func testSplitPairs() {
        let lines = [DiffLine(kind: .context, oldNumber: 1, newNumber: 1, text: ""),
                     DiffLine(kind: .deletion, oldNumber: 2, newNumber: 0, text: ""),
                     DiffLine(kind: .deletion, oldNumber: 3, newNumber: 0, text: ""),
                     DiffLine(kind: .addition, oldNumber: 0, newNumber: 2, text: "")]
        let p = RowBuilder.splitPairs(lines)
        XCTAssertEqual(p.map { $0.0 }, [0, 1, 2])
        XCTAssertEqual(p.map { $0.1 }, [0, 3, -1])
    }

    func testPRRefParse() {
        XCTAssertEqual(PRRef.parse("https://github.com/octo-org/ios-app/pull/1234/files")?.number, 1234)
        XCTAssertEqual(PRRef.parse("o/r#12")?.repo, "r")
    }

    func testExtractFindings() {
        let text = """
        Našel jsem tři místa.

        ```findings
        [{"path": "A.swift", "line": 106, "endLine": 115, "side": "RIGHT", "reason": "fixní šířka", "suggestedComment": "Použij maxWidth", "category": "Layout"},
         {"path": "B.swift", "line": "12", "reason": "x"}]
        ```
        """
        let (clean, f) = ClaudeAgent.extractFindings(from: text)
        XCTAssertEqual(f.count, 2)
        XCTAssertEqual(f[0].endLine, 115)
        XCTAssertEqual(f[1].line, 12)
        XCTAssertEqual(f[1].side, .right)
        XCTAssertEqual(f[0].category, "Layout")
        XCTAssertNil(f[1].category)
        XCTAssertEqual(clean, "Našel jsem tři místa.")
    }

    func testExtractGroupedFindings() {
        let text = """
        Hotovo.
        ```findings
        [{"category": "Force unwrap", "comment": "Prosím bez !",
          "findings": [{"path": "A.swift", "line": 1, "reason": "a"}, {"path": "B.swift", "line": 2, "reason": "b"}]},
         {"category": "Magic number", "comment": "Konstanta", "findings": [{"path": "C.swift", "line": 3}]}]
        ```
        """
        let (clean, f) = ClaudeAgent.extractFindings(from: text)
        XCTAssertEqual(clean, "Hotovo.")
        XCTAssertEqual(f.map(\.path), ["A.swift", "B.swift", "C.swift"])
        XCTAssertEqual(f.map(\.category), ["Force unwrap", "Force unwrap", "Magic number"])
        let groups = FindingGroup.make(f)
        XCTAssertEqual(groups.map(\.title), ["Force unwrap", "Magic number"])
        XCTAssertEqual(groups.map(\.comment), ["Prosím bez !", "Konstanta"])
    }
}
