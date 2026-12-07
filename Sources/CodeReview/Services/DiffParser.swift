import Foundation

/// Stable (process independent) FNV‑1a hash.
struct StableHash {
    private(set) var value: UInt64 = 0xcbf29ce484222325
    mutating func combine(_ s: String) {
        for b in s.utf8 { value = (value ^ UInt64(b)) &* 0x100000001b3 }
        value = (value ^ 0xff) &* 0x100000001b3
    }
    mutating func combine(_ i: Int) { combine(String(i)) }
    var int: Int { Int(truncatingIfNeeded: value) }
}

enum DiffParser {
    /// Parses the output of `git diff --full-index -M` (unified format).
    static func parse(_ data: Data) -> [FileDiff] {
        var files: [FileDiff] = []
        var current: FileDiff?
        var hunk: Hunk?
        var oldLine = 0, newLine = 0
        var oldRemain = 0, newRemain = 0

        func flushHunk() {
            if var h = hunk, current != nil {
                var sig = StableHash()
                for l in h.lines where l.kind == .addition || l.kind == .deletion {
                    sig.combine(l.kind == .addition ? "+" : "-")
                    sig.combine(l.text.trimmingCharacters(in: .whitespaces))
                }
                h.signature = sig.int
                current!.hunks.append(h)
            }
            hunk = nil
        }
        func flushFile() {
            flushHunk()
            if var f = current {
                var sig = StableHash()
                for h in f.hunks { sig.combine(h.signature) }
                f.changeSignature = sig.int
                files.append(f)
            }
            current = nil
        }

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let n = bytes.count
            var start = 0
            while start < n {
                var end = start
                while end < n && bytes[end] != 0x0A { end += 1 }
                let lineBuf = UnsafeBufferPointer(rebasing: bytes[start..<end])
                start = end + 1
                guard let first = lineBuf.first else {
                    // Empty line inside a hunk should not happen (context lines start with a space), ignore.
                    continue
                }

                // Inside a hunk – the hot path.
                if hunk != nil {
                    switch first {
                    case 0x20, 0x2B, 0x2D: // ' ', '+', '-'
                        if oldRemain > 0 || newRemain > 0 {
                            if lineBuf.count > current!.maxLineLength { current!.maxLineLength = lineBuf.count }
                            var text = String(decoding: UnsafeBufferPointer(rebasing: lineBuf[1...]), as: UTF8.self)
                            if text.hasSuffix("\r") { text.removeLast() }
                            switch first {
                            case 0x2B:
                                newLine += 1; newRemain -= 1
                                hunk!.lines.append(DiffLine(kind: .addition, oldNumber: 0, newNumber: Int32(newLine), text: text))
                            case 0x2D:
                                oldLine += 1; oldRemain -= 1
                                hunk!.lines.append(DiffLine(kind: .deletion, oldNumber: Int32(oldLine), newNumber: 0, text: text))
                            default:
                                oldLine += 1; newLine += 1; oldRemain -= 1; newRemain -= 1
                                hunk!.lines.append(DiffLine(kind: .context, oldNumber: Int32(oldLine), newNumber: Int32(newLine), text: text))
                            }
                            current!.additions += first == 0x2B ? 1 : 0
                            current!.deletions += first == 0x2D ? 1 : 0
                            continue
                        }
                    case 0x5C: // '\'
                        hunk!.lines.append(DiffLine(kind: .noNewline, oldNumber: 0, newNumber: 0, text: "No newline at end of file"))
                        continue
                    default:
                        break
                    }
                }

                let line = String(decoding: lineBuf, as: UTF8.self)
                if line.hasPrefix("diff --git ") {
                    flushFile()
                    let (a, b) = splitGitHeader(String(line.dropFirst("diff --git ".count)))
                    current = FileDiff(oldPath: a, newPath: b, status: .modified, oldBlob: nil, newBlob: nil,
                                       isBinary: false, similarity: nil, hunks: [], additions: 0, deletions: 0)
                } else if line.hasPrefix("@@") {
                    flushHunk()
                    guard current != nil, let h = parseHunkHeader(line) else { continue }
                    hunk = h
                    oldLine = h.oldCount == 0 ? h.oldStart : h.oldStart - 1
                    newLine = h.newCount == 0 ? h.newStart : h.newStart - 1
                    oldRemain = h.oldCount
                    newRemain = h.newCount
                } else if current != nil {
                    flushHunk()
                    if line.hasPrefix("new file mode") {
                        current!.status = .added
                    } else if line.hasPrefix("deleted file mode") {
                        current!.status = .deleted
                    } else if line.hasPrefix("rename from ") {
                        current!.status = .renamed
                        current!.oldPath = unquote(String(line.dropFirst("rename from ".count)))
                    } else if line.hasPrefix("rename to ") {
                        current!.newPath = unquote(String(line.dropFirst("rename to ".count)))
                    } else if line.hasPrefix("copy from ") {
                        current!.status = .copied
                        current!.oldPath = unquote(String(line.dropFirst("copy from ".count)))
                    } else if line.hasPrefix("copy to ") {
                        current!.newPath = unquote(String(line.dropFirst("copy to ".count)))
                    } else if line.hasPrefix("similarity index ") {
                        current!.similarity = Int(line.dropFirst("similarity index ".count).dropLast())
                    } else if line.hasPrefix("index ") {
                        let rest = line.dropFirst("index ".count)
                        let shas = rest.split(separator: " ").first ?? ""
                        let parts = shas.components(separatedBy: "..")
                        if parts.count == 2 {
                            current!.oldBlob = parts[0]
                            current!.newBlob = parts[1]
                        }
                    } else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
                        current!.isBinary = true
                    } else if line.hasPrefix("--- ") {
                        // git appends a TAB after names containing spaces
                        var p = String(line.dropFirst(4))
                        if p.hasSuffix("\t") { p.removeLast() }
                        if p != "/dev/null" { current!.oldPath = stripPrefix(unquote(p)) }
                    } else if line.hasPrefix("+++ ") {
                        var p = String(line.dropFirst(4))
                        if p.hasSuffix("\t") { p.removeLast() }
                        if p != "/dev/null" { current!.newPath = stripPrefix(unquote(p)) }
                    }
                }
            }
        }
        flushFile()
        return files
    }

    static func parseHunkHeader(_ line: String) -> Hunk? {
        // @@ -a,b +c,d @@ section
        let scalars = Array(line.utf8)
        var i = 2
        func skipSpaces() { while i < scalars.count, scalars[i] == 0x20 { i += 1 } }
        func number() -> Int? {
            var v = 0, any = false
            while i < scalars.count, scalars[i] >= 0x30, scalars[i] <= 0x39 {
                v = v * 10 + Int(scalars[i] - 0x30); i += 1; any = true
            }
            return any ? v : nil
        }
        skipSpaces()
        guard i < scalars.count, scalars[i] == 0x2D else { return nil }
        i += 1
        guard let oldStart = number() else { return nil }
        var oldCount = 1
        if i < scalars.count, scalars[i] == 0x2C { i += 1; oldCount = number() ?? 1 }
        skipSpaces()
        guard i < scalars.count, scalars[i] == 0x2B else { return nil }
        i += 1
        guard let newStart = number() else { return nil }
        var newCount = 1
        if i < scalars.count, scalars[i] == 0x2C { i += 1; newCount = number() ?? 1 }
        return Hunk(header: line, oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount, lines: [])
    }

    private static func stripPrefix(_ p: String) -> String {
        if p.hasPrefix("a/") || p.hasPrefix("b/") { return String(p.dropFirst(2)) }
        return p
    }

    private static func splitGitHeader(_ s: String) -> (String, String) {
        if s.hasPrefix("\"") {
            // "a/x y" "b/x y"  or  "a/x" b/y
            if let close = s.dropFirst().firstIndex(of: "\"") {
                let a = String(s[s.startIndex...close])
                let b = String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                return (stripPrefix(unquote(a)), stripPrefix(unquote(b)))
            }
        }
        if let r = s.range(of: " b/", options: .backwards) {
            return (stripPrefix(String(s[..<r.lowerBound])), String(s[r.upperBound...]))
        }
        let parts = s.split(separator: " ", maxSplits: 1).map(String.init)
        return (stripPrefix(parts.first ?? s), stripPrefix(parts.last ?? s))
    }

    /// Undo git's C-style quoting ("a/\303\251.swift").
    static func unquote(_ s: String) -> String {
        guard s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 else { return s }
        let inner = Array(s.utf8.dropFirst().dropLast())
        var out: [UInt8] = []
        var i = 0
        while i < inner.count {
            let c = inner[i]
            if c == 0x5C, i + 1 < inner.count {
                let n = inner[i + 1]
                switch n {
                case 0x6E: out.append(0x0A); i += 2
                case 0x74: out.append(0x09); i += 2
                case 0x22: out.append(0x22); i += 2
                case 0x5C: out.append(0x5C); i += 2
                case 0x30...0x37:
                    var v = 0, j = i + 1
                    while j < inner.count, j < i + 4, inner[j] >= 0x30, inner[j] <= 0x37 { v = v * 8 + Int(inner[j] - 0x30); j += 1 }
                    out.append(UInt8(truncatingIfNeeded: v)); i = j
                default: out.append(n); i += 2
                }
            } else { out.append(c); i += 1 }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
