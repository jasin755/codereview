import Foundation

/// A Swift declaration found in the PR head checkout.
struct SwiftSymbol: Hashable, Identifiable {
    enum Kind: String {
        case `class`, `struct`, `enum`, `protocol`, actor, `extension`, `typealias`, `associatedtype`, macro
        case `func`, `var`, `let`, `case`, `init`, `subscript`

        var isType: Bool { [.class, .struct, .enum, .protocol, .actor, .typealias, .`associatedtype`, .macro].contains(self) }
        var isMember: Bool { [.func, .var, .let, .case, .`init`, .subscript].contains(self) }
        var opensScope: Bool { [.class, .struct, .enum, .protocol, .actor, .extension].contains(self) }
        /// Lower = preferred when jumping.
        var rank: Int {
            switch self {
            case .class, .struct, .enum, .protocol, .actor: return 0
            case .typealias, .`associatedtype`, .macro: return 1
            case .func, .var, .let, .case, .`init`, .subscript: return 2
            case .extension: return 3
            }
        }
    }

    var name: String
    var kind: Kind
    var path: String      // relative to repo root
    var line: Int         // 1-based
    var container: String?
    var signature: String
    var id: String { "\(path):\(line):\(name)" }
    var qualifiedName: String { container.map { "\($0).\(name)" } ?? name }
}

/// Lightweight, dependency-free index of Swift declarations (types and their direct members).
/// Not a compiler – but for "jump to the type/function this diff talks about" it is fast and good enough.
final class SymbolIndex {
    private(set) var byName: [String: [SwiftSymbol]] = [:]
    private(set) var count = 0
    let root: URL

    init(root: URL) { self.root = root }

    func lookup(_ name: String) -> [SwiftSymbol] { byName[name] ?? [] }

    func setForTesting(_ symbols: [SwiftSymbol]) {
        byName = Dictionary(grouping: symbols, by: \.name)
        count = symbols.count
    }

    /// Candidates for a word clicked in code, best first.
    func candidates(for word: String, isMember: Bool, fromPath: String?) -> [SwiftSymbol] {
        var c = lookup(word)
        if isMember {
            let members = c.filter { $0.kind.isMember }
            if !members.isEmpty { c = members }
        } else if word.first?.isUppercase == true {
            let types = c.filter { !$0.kind.isMember }
            if !types.isEmpty { c = types }
        }
        func affinity(_ s: SwiftSymbol) -> Int {
            guard let from = fromPath else { return 0 }
            if s.path == from { return 1000 }
            let a = from.split(separator: "/"), b = s.path.split(separator: "/")
            var n = 0
            while n < min(a.count, b.count), a[n] == b[n] { n += 1 }
            return n
        }
        /// Production sources first; docs, tests, demos and mocks last.
        func penalty(_ p: String) -> Int {
            let l = p.lowercased()
            if l.contains(".docc/") || l.contains("/__snapshots__/") { return 3 }
            if l.contains("tests/") || l.contains("test/") || l.hasSuffix("tests.swift") { return 2 }
            if l.contains("demo") || l.contains("mock") || l.contains("example") || l.contains("preview") { return 1 }
            return 0
        }
        return c.sorted {
            let pa = penalty($0.path), pb = penalty($1.path)
            if pa != pb { return pa < pb }
            if $0.kind.rank != $1.kind.rank { return $0.kind.rank < $1.kind.rank }
            let fa = affinity($0), fb = affinity($1)
            if fa != fb { return fa > fb }
            return $0.path < $1.path
        }
    }

    // MARK: - Building

    static func build(root: URL, progress: ((Int) -> Void)? = nil) -> SymbolIndex {
        let index = SymbolIndex(root: root)
        let fm = FileManager.default
        var files: [URL] = []
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let url as URL in en {
                let name = url.lastPathComponent
                if name == ".build" || name == "DerivedData" || name == "Pods" || name == "Carthage" || name == "__Snapshots__" {
                    en.skipDescendants(); continue
                }
                if url.pathExtension == "swift" { files.append(url) }
            }
        }
        let rootPath = root.standardizedFileURL.path + "/"
        // Parse files in parallel chunks.
        let chunks = stride(from: 0, to: files.count, by: 200).map { Array(files[$0..<min($0 + 200, files.count)]) }
        var results = [[SwiftSymbol]](repeating: [], count: chunks.count)
        let lock = NSLock()
        var done = 0
        DispatchQueue.concurrentPerform(iterations: chunks.count) { i in
            var local: [SwiftSymbol] = []
            for url in chunks[i] {
                guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
                var rel = url.standardizedFileURL.path
                if rel.hasPrefix(rootPath) { rel.removeFirst(rootPath.count) }
                local += parse(text, path: rel)
            }
            lock.lock()
            results[i] = local
            done += chunks[i].count
            let d = done
            lock.unlock()
            progress?(d)
        }
        var map: [String: [SwiftSymbol]] = [:]
        var n = 0
        for r in results { for s in r { map[s.name, default: []].append(s); n += 1 } }
        index.byName = map
        index.count = n
        return index
    }

    private static let declRegex = try! NSRegularExpression(pattern:
        #"^\s*(?:@[A-Za-z_][\w.]*(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|open|package|final|static|class|override|mutating|nonmutating|convenience|required|lazy|weak|unowned|nonisolated|dynamic|indirect|optional|consuming|borrowing|distributed)(?:\([^)]*\))?\s+)*(class|struct|enum|protocol|actor|extension|typealias|associatedtype|macro|func|var|let|case|init|subscript)\b\s*([A-Za-z_][\w]*(?:\.[A-Za-z_][\w]*)*)?"#)

    private static let keywords: Set<String> = ["let", "var", "is", "as", "some", "any", "in", "where", "default"]

    /// Line-based scanner that tracks brace depth so only type-level members (not locals) are indexed.
    static func parse(_ text: String, path: String) -> [SwiftSymbol] {
        var out: [SwiftSymbol] = []
        var depth = 0
        var scopes: [(depth: Int, name: String)] = []   // body depth of enclosing types
        var pendingType: String?
        var inBlockComment = false
        var lineNo = 0
        text.enumerateLines { raw, _ in
            lineNo += 1
            // strip comments / strings for brace counting
            var code = ""
            var chars = Array(raw.unicodeScalars)
            var i = 0
            var inString = false
            while i < chars.count {
                let c = chars[i]
                let next: Unicode.Scalar? = i + 1 < chars.count ? chars[i + 1] : nil
                if inBlockComment {
                    if c == "*" && next == "/" { inBlockComment = false; i += 2; continue }
                    i += 1; continue
                }
                if inString {
                    if c == "\\" { i += 2; continue }
                    if c == "\"" { inString = false }
                    i += 1; continue
                }
                if c == "/" && next == "/" { break }
                if c == "/" && next == "*" { inBlockComment = true; i += 2; continue }
                if c == "\"" { inString = true; code.unicodeScalars.append(c); i += 1; continue }
                code.unicodeScalars.append(c)
                i += 1
            }
            chars = []

            func process(_ seg: String) {
                guard seg.contains(where: { !$0.isWhitespace }),
                      let m = declRegex.firstMatch(in: seg, range: NSRange(seg.startIndex..., in: seg)),
                      let kr = Range(m.range(at: 1), in: seg),
                      let kind = SwiftSymbol.Kind(rawValue: String(seg[kr])) else { return }
                var name = m.range(at: 2).location != NSNotFound ? Range(m.range(at: 2), in: seg).map { String(seg[$0]) } ?? "" : ""
                if kind == .`init` { name = "init" }
                if kind == .subscript { name = "subscript" }
                let sig = raw.trimmingCharacters(in: .whitespaces)
                let atTypeLevel = depth == 0 || scopes.last?.depth == depth
                if kind.opensScope {
                    // extension Foo.Bar → indexed under the last component
                    let last = name.split(separator: ".").last.map(String.init) ?? name
                    if !last.isEmpty {
                        out.append(SwiftSymbol(name: last, kind: kind, path: path, line: lineNo,
                                               container: kind == .extension ? nil : scopes.last?.name, signature: sig))
                    }
                    pendingType = kind == .extension ? name : (scopes.last.map { "\($0.name).\(last)" } ?? last)
                } else if atTypeLevel, !name.isEmpty, !keywords.contains(name) {
                    if kind == .case {
                        // case a, b(Int), c = 1
                        let afterCase = seg.range(of: "case").map { String(seg[$0.upperBound...]) } ?? ""
                        var parenDepth = 0
                        var current = ""
                        var parts: [String] = []
                        for ch in afterCase {
                            if ch == "(" { parenDepth += 1 } else if ch == ")" { parenDepth -= 1 }
                            if ch == ",", parenDepth == 0 { parts.append(current); current = "" } else { current.append(ch) }
                        }
                        parts.append(current)
                        for part in parts {
                            let n = part.trimmingCharacters(in: .whitespaces).prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                            if !n.isEmpty && !keywords.contains(String(n)) {
                                out.append(SwiftSymbol(name: String(n), kind: .case, path: path, line: lineNo,
                                                       container: scopes.last?.name, signature: sig))
                            }
                        }
                    } else {
                        out.append(SwiftSymbol(name: name, kind: kind, path: path, line: lineNo, container: scopes.last?.name, signature: sig))
                    }
                }
            }

            // Split the line into statements at { } ; so one-liners like `enum A { case x, y }` work.
            var seg = ""
            for ch in code {
                if ch == "{" {
                    process(seg); seg = ""
                    depth += 1
                    if let p = pendingType { scopes.append((depth, p)); pendingType = nil }
                } else if ch == "}" {
                    process(seg); seg = ""
                    if scopes.last?.depth == depth { scopes.removeLast() }
                    depth = max(0, depth - 1)
                } else if ch == ";" {
                    process(seg); seg = ""
                } else {
                    seg.append(ch)
                }
            }
            process(seg)
        }
        return out
    }

    /// Identifier at a character offset of a (tab-expanded) line; also tells whether it follows a dot.
    struct WordHit: Equatable {
        var word: String
        var isMember: Bool
        var start: Int
        var length: Int
        /// The click is on the name being declared (`struct Foo`, `func bar(`) → show usages instead of the definition.
        var isDeclaration: Bool
    }

    static func word(in line: String, at offset: Int) -> WordHit? {
        let u = Array(line.utf16)
        guard offset >= 0, offset < u.count else { return nil }
        func isIdent(_ c: UInt16) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95
        }
        guard isIdent(u[offset]) else { return nil }
        var s = offset, e = offset
        while s > 0, isIdent(u[s - 1]) { s -= 1 }
        while e + 1 < u.count, isIdent(u[e + 1]) { e += 1 }
        let w = String(utf16CodeUnits: Array(u[s...e]), count: e - s + 1)
        guard let f = w.unicodeScalars.first, !CharacterSet.decimalDigits.contains(f) else { return nil }
        let isMember = s > 0 && u[s - 1] == 46 // "."
        return WordHit(word: w, isMember: isMember, start: s, length: e - s + 1,
                       isDeclaration: isDeclaration(line: line, start: s, word: w))
    }

    /// Is the identifier at `start` the name introduced by a declaration on this line?
    static func isDeclaration(line: String, start: Int, word: String) -> Bool {
        let ns = line as NSString
        // check every statement segment on the line (`enum A { case b }`)
        var segStart = 0
        for (i, ch) in line.utf16.enumerated() where ch == 123 || ch == 125 || ch == 59 { // { } ;
            if checkSegment(ns, NSRange(location: segStart, length: i - segStart), start: start, word: word) { return true }
            segStart = i + 1
        }
        if checkSegment(ns, NSRange(location: segStart, length: ns.length - segStart), start: start, word: word) { return true }
        return false
    }

    private static func checkSegment(_ ns: NSString, _ range: NSRange, start: Int, word: String) -> Bool {
        guard range.length > 0, start >= range.location, start < range.location + range.length else { return false }
        let seg = ns.substring(with: range)
        guard let m = declRegex.firstMatch(in: seg, range: NSRange(location: 0, length: (seg as NSString).length)) else { return false }
        let kind = (seg as NSString).substring(with: m.range(at: 1))
        let local = start - range.location
        if kind == "init" || kind == "subscript" {
            return word == kind
        }
        if kind == "case" {
            // case a, b(Int) – any name right after `case` or a top-level comma
            let afterKeyword = m.range(at: 1).location + m.range(at: 1).length
            guard local >= afterKeyword else { return false }
            let before = (seg as NSString).substring(with: NSRange(location: afterKeyword, length: local - afterKeyword))
            let trimmed = before.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.hasSuffix(",")
        }
        let nameRange = m.range(at: 2)
        guard nameRange.location != NSNotFound else { return false }
        // name may be dotted (extension Foo.Bar) – the click must be inside it
        // `extension Foo` is not where Foo is defined → ⌘-click there jumps to the definition
        guard kind != "extension" else { return false }
        return local >= nameRange.location && local < nameRange.location + nameRange.length
    }
}
