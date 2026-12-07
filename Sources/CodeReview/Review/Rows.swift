import Foundation

enum RowKind: UInt8 {
    case fileHeader, hunkHeader, line, split, notice, image, draftComment, ghThread, spacer
}

/// Compact row descriptor (hundreds of thousands of them for a huge PR).
struct Row {
    var kind: RowKind
    var file: Int32
    var hunk: Int32 = -1
    /// line index (unified) / left line index (split) / comment index / thread index
    var a: Int32 = -1
    /// right line index (split)
    var b: Int32 = -1
}

struct GHThread: Identifiable {
    var id: Int { root.id }
    var root: GHReviewComment
    var replies: [GHReviewComment]
    var path: String { root.path }
    var side: Side { root.side == "LEFT" ? .left : .right }
    var line: Int? { root.line }
}

struct RowBuildInput {
    var files: [FileDiff]
    var visible: [Int]                  // indices into files, in display order
    var collapsed: (FileDiff) -> Bool   // file body hidden?
    var largeHidden: (FileDiff) -> Bool // hidden because too large
    var split: Bool
    var comments: [DraftComment]
    var threads: [GHThread]
}

enum RowBuilder {
    static func key(_ path: String, _ side: Side, _ line: Int) -> String { "\(path)|\(side.rawValue)|\(line)" }

    static func build(_ input: RowBuildInput) -> (rows: [Row], fileHeaderRow: [Int: Int]) {
        var rows: [Row] = []
        rows.reserveCapacity(input.visible.reduce(0) { $0 + input.files[$1].lineCount + 3 })
        var headerRow: [Int: Int] = [:]

        var commentsByPath: [String: [Int]] = [:]
        for (i, c) in input.comments.enumerated() { commentsByPath[c.path, default: []].append(i) }
        var threadsByPath: [String: [Int]] = [:]
        for (i, t) in input.threads.enumerated() { threadsByPath[t.path, default: []].append(i) }

        for fi in input.visible {
            let f = input.files[fi]
            let fi32 = Int32(fi)
            headerRow[fi] = rows.count
            rows.append(Row(kind: .fileHeader, file: fi32))

            let collapsed = input.collapsed(f)
            let cIdx = commentsByPath[f.path] ?? []
            let tIdx = threadsByPath[f.path] ?? []

            // Anchor map for this file
            var anchored: [String: (drafts: [Int], threads: [Int])] = [:]
            var keysInDiff = Set<String>()
            if !collapsed && !f.isBinary {
                for h in f.hunks {
                    for l in h.lines {
                        if l.kind != .deletion && l.newNumber > 0 { keysInDiff.insert(key(f.path, .right, Int(l.newNumber))) }
                        if l.kind != .addition && l.oldNumber > 0 { keysInDiff.insert(key(f.path, .left, Int(l.oldNumber))) }
                    }
                }
            }
            var orphanDrafts: [Int] = []
            var orphanThreads: [Int] = []
            for ci in cIdx {
                let c = input.comments[ci]
                let k = key(c.path, c.side, c.line)
                if keysInDiff.contains(k) { anchored[k, default: ([], [])].drafts.append(ci) } else { orphanDrafts.append(ci) }
            }
            for ti in tIdx {
                let t = input.threads[ti]
                if let line = t.line, keysInDiff.contains(key(t.path, t.side, line)) {
                    anchored[key(t.path, t.side, line), default: ([], [])].threads.append(ti)
                } else { orphanThreads.append(ti) }
            }
            for ci in orphanDrafts { rows.append(Row(kind: .draftComment, file: fi32, a: Int32(ci))) }
            for ti in orphanThreads { rows.append(Row(kind: .ghThread, file: fi32, a: Int32(ti))) }

            if collapsed { continue }
            if f.isBinary {
                if f.isImage { rows.append(Row(kind: .image, file: fi32)) } else { rows.append(Row(kind: .notice, file: fi32)) }
                continue
            }
            if input.largeHidden(f) {
                rows.append(Row(kind: .notice, file: fi32))
                continue
            }
            if f.hunks.isEmpty {
                rows.append(Row(kind: .notice, file: fi32))
                continue
            }

            func appendAnchored(_ k: String) {
                guard let a = anchored[k] else { return }
                for ci in a.drafts { rows.append(Row(kind: .draftComment, file: fi32, a: Int32(ci))) }
                for ti in a.threads { rows.append(Row(kind: .ghThread, file: fi32, a: Int32(ti))) }
                anchored[k] = nil
            }

            for (hi, h) in f.hunks.enumerated() {
                rows.append(Row(kind: .hunkHeader, file: fi32, hunk: Int32(hi)))
                if input.split {
                    for (l, r) in splitPairs(h.lines) {
                        rows.append(Row(kind: .split, file: fi32, hunk: Int32(hi), a: Int32(l), b: Int32(r)))
                        if l >= 0 {
                            let ll = h.lines[l]
                            if ll.kind == .deletion { appendAnchored(key(f.path, .left, Int(ll.oldNumber))) }
                        }
                        if r >= 0 {
                            let rl = h.lines[r]
                            if rl.newNumber > 0 { appendAnchored(key(f.path, .right, Int(rl.newNumber))) }
                            if rl.kind == .context { appendAnchored(key(f.path, .left, Int(rl.oldNumber))) }
                        }
                    }
                } else {
                    for (li, l) in h.lines.enumerated() {
                        rows.append(Row(kind: .line, file: fi32, hunk: Int32(hi), a: Int32(li)))
                        if l.kind == .deletion {
                            appendAnchored(key(f.path, .left, Int(l.oldNumber)))
                        } else if l.kind != .noNewline {
                            appendAnchored(key(f.path, .right, Int(l.newNumber)))
                            if l.kind == .context { appendAnchored(key(f.path, .left, Int(l.oldNumber))) }
                        }
                    }
                }
            }
            rows.append(Row(kind: .spacer, file: fi32))
        }
        return (rows, headerRow)
    }

    /// Pairs deletions with additions for side-by-side view. -1 = empty cell.
    static func splitPairs(_ lines: [DiffLine]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0
        while i < lines.count {
            let l = lines[i]
            switch l.kind {
            case .context:
                out.append((i, i)); i += 1
            case .noNewline:
                i += 1
            case .deletion, .addition:
                var dels: [Int] = [], adds: [Int] = []
                while i < lines.count, lines[i].kind == .deletion { dels.append(i); i += 1 }
                while i < lines.count, lines[i].kind == .noNewline { i += 1 }
                while i < lines.count, lines[i].kind == .addition { adds.append(i); i += 1 }
                while i < lines.count, lines[i].kind == .noNewline { i += 1 }
                for k in 0..<max(dels.count, adds.count) {
                    out.append((k < dels.count ? dels[k] : -1, k < adds.count ? adds[k] : -1))
                }
            }
        }
        return out
    }
}
