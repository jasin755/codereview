import Foundation

/// Minimal glob: `**` any path, `*` within a segment, `?` one char. Patterns without `/` match the file name.
struct Glob {
    let pattern: String
    private let regex: NSRegularExpression?
    private let basenameOnly: Bool

    init(_ pattern: String) {
        self.pattern = pattern
        basenameOnly = !pattern.contains("/")
        var r = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let c = pattern[i]
            if c == "*" {
                let n = pattern.index(after: i)
                if n < pattern.endIndex, pattern[n] == "*" {
                    let nn = pattern.index(after: n)
                    if nn < pattern.endIndex, pattern[nn] == "/" {
                        r += "(?:.*/)?"; i = pattern.index(after: nn); continue
                    }
                    r += ".*"; i = nn; continue
                }
                r += "[^/]*"
            } else if c == "?" {
                r += "[^/]"
            } else {
                r += NSRegularExpression.escapedPattern(for: String(c))
            }
            i = pattern.index(after: i)
        }
        r += "$"
        regex = try? NSRegularExpression(pattern: r)
    }

    func matches(_ path: String) -> Bool {
        let target = basenameOnly ? (path as NSString).lastPathComponent : path
        guard let regex else { return false }
        return regex.firstMatch(in: target, range: NSRange(target.startIndex..., in: target)) != nil
    }
}

/// One whitespace-separated term of the file filter: substring, glob (`*`, `?`) or negated with `!`.
struct FilterTerm {
    var negated: Bool
    var text: String
    var glob: Glob?
    /// A glob with a directory part may start anywhere in the path (`Badge/*.swift` matches `Modules/…/Badge/x.swift`).
    var anywhere: Glob?

    static func parse(_ input: String) -> [FilterTerm] {
        input.split(whereSeparator: { $0.isWhitespace }).compactMap { raw in
            var t = String(raw)
            var neg = false
            if t.hasPrefix("!") { neg = true; t.removeFirst() }
            guard !t.isEmpty else { return nil }
            let isGlob = t.contains("*") || t.contains("?")
            let anywhere = isGlob && t.contains("/") && !t.hasPrefix("**") && !t.hasPrefix("/") ? Glob("**/" + t) : nil
            return FilterTerm(negated: neg, text: t.lowercased(), glob: isGlob ? Glob(t) : nil, anywhere: anywhere)
        }
    }

    func matches(_ path: String) -> Bool {
        let hit: Bool
        if let glob {
            // a glob without "/" matches the file name; with "/" the whole path. Also allow matching anywhere below.
            hit = glob.matches(path) || (anywhere?.matches(path) ?? false)
        } else {
            hit = path.lowercased().contains(text)
        }
        return hit != negated
    }
}
