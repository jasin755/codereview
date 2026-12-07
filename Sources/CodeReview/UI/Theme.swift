import AppKit

enum Theme {
    static func dyn(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }
    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
    static let smallFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let uiFont = NSFont.systemFont(ofSize: 12)
    static let uiBold = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let charWidth: CGFloat = ("M" as NSString).size(withAttributes: [.font: font]).width

    static let addBg = dyn(rgb(230, 255, 236), rgb(46, 160, 67, 0.16))
    static let addGutter = dyn(rgb(204, 255, 216), rgb(46, 160, 67, 0.28))
    static let addWord = dyn(rgb(172, 242, 189), rgb(46, 160, 67, 0.45))
    static let delBg = dyn(rgb(255, 235, 233), rgb(248, 81, 73, 0.16))
    static let delGutter = dyn(rgb(255, 215, 213), rgb(248, 81, 73, 0.28))
    static let delWord = dyn(rgb(255, 188, 184), rgb(248, 81, 73, 0.45))
    static let emptyBg = dyn(rgb(246, 248, 250), rgb(110, 118, 129, 0.08))
    static let hunkBg = dyn(rgb(221, 244, 255), rgb(56, 139, 253, 0.12))
    static let hunkText = dyn(rgb(87, 96, 106), rgb(139, 148, 158))
    static let headerBg = dyn(rgb(246, 248, 250), rgb(22, 27, 34))
    static let headerBorder = dyn(rgb(208, 215, 222), rgb(48, 54, 61))
    static let lineNumber = dyn(rgb(110, 119, 129), rgb(110, 118, 129))
    static let text = NSColor.textColor
    static let secondary = NSColor.secondaryLabelColor
    static let accent = NSColor.controlAccentColor
    static let commentBg = dyn(rgb(255, 255, 255), rgb(13, 17, 23))
    static let draftBg = dyn(rgb(255, 248, 197), rgb(187, 128, 9, 0.15))
    static let viewedGreen = dyn(rgb(31, 136, 61), rgb(63, 185, 80))
    static let changedOrange = dyn(rgb(191, 135, 0), rgb(210, 153, 34))
    static let searchHit = dyn(rgb(255, 223, 93, 0.8), rgb(187, 128, 9, 0.6))

    static let keyword = dyn(rgb(207, 34, 46), rgb(255, 123, 114))
    static let string = dyn(rgb(10, 48, 105), rgb(165, 214, 255))
    static let comment = dyn(rgb(110, 119, 129), rgb(139, 148, 158))
    static let number = dyn(rgb(5, 80, 174), rgb(121, 192, 255))
    static let type = dyn(rgb(149, 56, 0), rgb(255, 166, 87))
    static let attribute = dyn(rgb(130, 80, 223), rgb(210, 168, 255))
}

/// Very small, fast, line-based syntax highlighter (no multi-line state).
enum Highlighter {
    private static let cache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 20000
        return c
    }()

    static let swiftKeywords: Set<String> = ["func", "let", "var", "if", "else", "guard", "return", "struct", "class", "enum",
        "protocol", "extension", "import", "init", "deinit", "self", "Self", "super", "static", "private", "fileprivate",
        "public", "internal", "open", "final", "override", "mutating", "throws", "throw", "try", "catch", "do", "for", "in",
        "while", "repeat", "switch", "case", "default", "break", "continue", "where", "as", "is", "nil", "true", "false",
        "some", "any", "async", "await", "lazy", "weak", "unowned", "inout", "typealias", "associatedtype", "defer",
        "fallthrough", "convenience", "required", "nonisolated", "isolated", "actor", "get", "set", "willSet", "didSet",
        "@escaping", "#if", "#else", "#endif", "#elseif", "#available", "#Preview", "subscript", "operator", "rethrows"]
    static let cKeywords: Set<String> = ["if", "else", "return", "for", "while", "do", "switch", "case", "default", "break",
        "continue", "static", "const", "void", "int", "char", "float", "double", "struct", "typedef", "enum", "unsigned",
        "self", "super", "nil", "YES", "NO", "NULL", "true", "false", "@interface", "@implementation", "@end", "@property",
        "#import", "#include", "#define", "#if", "#endif", "#else", "#pragma", "instancetype", "id", "BOOL"]
    static let genericKeywords: Set<String> = ["true", "false", "null", "nil", "if", "else", "for", "in", "do", "done",
        "then", "fi", "function", "return", "def", "lane", "end", "import", "export", "const", "let", "var"]

    static func keywords(for ext: String) -> Set<String> {
        switch ext {
        case "swift", "swiftinterface": return swiftKeywords
        case "m", "h", "mm", "c", "cpp": return cKeywords
        default: return genericKeywords
        }
    }

    static func attributed(_ raw: String, ext: String) -> NSAttributedString {
        let key = (ext + "\u{1}" + raw) as NSString
        if let c = cache.object(forKey: key) { return c }
        let text = raw.replacingOccurrences(of: "\t", with: "    ")
        let s = NSMutableAttributedString(string: text, attributes: [.font: Theme.font, .foregroundColor: Theme.text])
        if text.utf16.count > 2000 { cache.setObject(s, forKey: key); return s }
        let kw = keywords(for: ext)
        let u = Array(text.utf16)
        let n = u.count
        var i = 0
        let trimmed = text.drop(while: { $0 == " " })
        if trimmed.hasPrefix("* ") || trimmed == "*" || trimmed.hasPrefix("*/") || trimmed.hasPrefix("///") {
            s.addAttribute(.foregroundColor, value: Theme.comment, range: NSRange(location: 0, length: n))
            cache.setObject(s, forKey: key)
            return s
        }
        let isJSONish = ext == "json" || ext == "yml" || ext == "yaml" || ext == "plist" || ext == "xml" || ext == "strings"
        func isIdent(_ c: UInt16) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95 || c == 64 || c == 35
        }
        while i < n {
            let c = u[i]
            // line comment
            if c == 47, i + 1 < n, u[i + 1] == 47 {
                s.addAttribute(.foregroundColor, value: Theme.comment, range: NSRange(location: i, length: n - i)); break
            }
            if c == 35, ext == "rb" || ext == "sh" || ext == "yml" || ext == "yaml" || ext == "py" || ext == "" {
                if ext != "" || (i == 0) {
                    s.addAttribute(.foregroundColor, value: Theme.comment, range: NSRange(location: i, length: n - i)); break
                }
            }
            if c == 47, i + 1 < n, u[i + 1] == 42 { // /* ... */
                var j = i + 2
                while j + 1 < n, !(u[j] == 42 && u[j + 1] == 47) { j += 1 }
                let end = min(n, j + 2)
                s.addAttribute(.foregroundColor, value: Theme.comment, range: NSRange(location: i, length: end - i))
                i = end; continue
            }
            if c == 34 || (c == 39 && ext != "swift") { // strings
                var j = i + 1
                while j < n, u[j] != c { if u[j] == 92 { j += 1 }; j += 1 }
                let end = min(n, j + 1)
                s.addAttribute(.foregroundColor, value: Theme.string, range: NSRange(location: i, length: end - i))
                i = end; continue
            }
            if c >= 48 && c <= 57 {
                var j = i
                while j < n, (u[j] >= 48 && u[j] <= 57) || u[j] == 46 || u[j] == 95 || u[j] == 120 { j += 1 }
                if i == 0 || !isIdent(u[i - 1]) {
                    s.addAttribute(.foregroundColor, value: Theme.number, range: NSRange(location: i, length: j - i))
                }
                i = j; continue
            }
            if isIdent(c) {
                var j = i
                while j < n, isIdent(u[j]) { j += 1 }
                let word = String(utf16CodeUnits: Array(u[i..<j]), count: j - i)
                if kw.contains(word) {
                    s.addAttribute(.foregroundColor, value: Theme.keyword, range: NSRange(location: i, length: j - i))
                } else if word.hasPrefix("@") {
                    s.addAttribute(.foregroundColor, value: Theme.attribute, range: NSRange(location: i, length: j - i))
                } else if !isJSONish, let f = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(f) {
                    s.addAttribute(.foregroundColor, value: Theme.type, range: NSRange(location: i, length: j - i))
                }
                i = j; continue
            }
            i += 1
        }
        cache.setObject(s, forKey: key)
        return s
    }

    /// Common prefix/suffix based intra-line change range (in UTF-16 units of the tab-expanded strings).
    static func changedRanges(old: String, new: String) -> (NSRange, NSRange)? {
        let a = Array(old.replacingOccurrences(of: "\t", with: "    ").utf16)
        let b = Array(new.replacingOccurrences(of: "\t", with: "    ").utf16)
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        let ra = NSRange(location: p, length: a.count - p - s)
        let rb = NSRange(location: p, length: b.count - p - s)
        // Not useful when nearly everything changed
        if p + s < 3 { return nil }
        return (ra, rb)
    }
}
