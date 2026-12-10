import Foundation

/// One line of the whole-file view: the PR head file with the PR's changes marked in place
/// (added lines green, removed lines red between them).
struct FullFileLine: Equatable {
    var kind: LineKind
    /// Line number in the base file (0 = none).
    var old: Int
    /// Line number in the head file (0 = none).
    var new: Int
    var text: String
}

/// Request to show a file in the whole-file modal (`line` on `side` is scrolled into view).
struct FullFileRequest: Identifiable {
    let id = UUID()
    var path: String
    var line: Int?
    var side: Side = .right
}

enum FullFileBuilder {
    /// Merges the head file's lines with the diff hunks: lines outside hunks become context, hunks are copied as is.
    static func merge(newLines: [String], hunks: [Hunk]) -> [FullFileLine] {
        var out: [FullFileLine] = []
        out.reserveCapacity(newLines.count + hunks.reduce(0) { $0 + $1.lines.count })
        var next = 1          // next head line not emitted yet
        var delta = 0         // base line = head line + delta outside hunks
        func emitContext(upTo end: Int) {
            while next < end, next <= newLines.count {
                out.append(FullFileLine(kind: .context, old: next + delta, new: next, text: newLines[next - 1]))
                next += 1
            }
        }
        for h in hunks.sorted(by: { $0.newStart < $1.newStart }) {
            // A hunk without head lines ("+4,0") sits after head line `newStart`; likewise for base lines.
            let newNext = h.newCount == 0 ? h.newStart + 1 : h.newStart + h.newCount
            let oldNext = h.oldCount == 0 ? h.oldStart + 1 : h.oldStart + h.oldCount
            emitContext(upTo: h.newCount == 0 ? h.newStart + 1 : h.newStart)
            for l in h.lines where l.kind != .noNewline {
                out.append(FullFileLine(kind: l.kind, old: Int(l.oldNumber), new: Int(l.newNumber), text: l.text))
            }
            next = max(next, newNext)
            delta = oldNext - newNext
        }
        emitContext(upTo: Int.max)
        return out
    }

    /// Where a comment on the given displayed lines goes: the first line decides the side (removed line → base),
    /// lines of the other side in the range are left out.
    static func commentTarget(_ lines: [FullFileLine], rows: ClosedRange<Int>) -> (side: Side, start: Int, end: Int, text: String)? {
        guard !lines.isEmpty else { return nil }
        let rs = rows.clamped(to: 0...(lines.count - 1))
        let side: Side = lines[rs.lowerBound].kind == .deletion ? .left : .right
        var nums: [Int] = [], texts: [String] = []
        for i in rs {
            let x = lines[i]
            guard (x.kind == .deletion ? Side.left : .right) == side else { continue }
            nums.append(side == .left ? x.old : x.new)
            texts.append((x.kind == .addition ? "+" : x.kind == .deletion ? "-" : " ") + x.text)
        }
        guard let lo = nums.min(), let hi = nums.max(), lo > 0 else { return nil }
        return (side, lo, hi, texts.joined(separator: "\n"))
    }

    /// Case-insensitive matches of `query` per line, in columns of the displayed (tab-expanded) text.
    static func search(_ lines: [FullFileLine], query: String) -> [(row: Int, range: NSRange)] {
        guard !query.isEmpty else { return [] }
        var out: [(row: Int, range: NSRange)] = []
        for (i, l) in lines.enumerated() {
            let t = l.text.replacingOccurrences(of: "\t", with: "    ") as NSString
            var r = t.range(of: query, options: .caseInsensitive)
            while r.location != NSNotFound {
                out.append((i, r))
                let next = r.location + max(1, r.length)
                guard next < t.length else { break }
                r = t.range(of: query, options: .caseInsensitive, range: NSRange(location: next, length: t.length - next))
            }
        }
        return out
    }

    /// File content split into lines the way `git diff` counts them (a trailing newline does not add a line).
    static func lines(of data: Data) -> [String] {
        let s = String(decoding: data, as: UTF8.self)
        if s.isEmpty { return [] }
        var lines = s.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }
}
