import Foundation

enum FileStatus: String, Codable {
    case added, deleted, modified, renamed, copied

    var letter: String {
        switch self {
        case .added: return "A"
        case .deleted: return "D"
        case .modified: return "M"
        case .renamed: return "R"
        case .copied: return "C"
        }
    }
}

enum LineKind: UInt8 {
    case context, addition, deletion, noNewline
}

struct DiffLine {
    var kind: LineKind
    /// Line number in the old file (0 = none).
    var oldNumber: Int32
    /// Line number in the new file (0 = none).
    var newNumber: Int32
    var text: String
}

struct Hunk {
    var header: String
    var oldStart: Int
    var oldCount: Int
    var newStart: Int
    var newCount: Int
    var lines: [DiffLine]
    /// Hash of only the changed (+/-) lines – identical refactor hunks across files share it.
    var signature: Int = 0
}

struct FileDiff: Identifiable {
    var id: String { path }
    var oldPath: String
    var newPath: String
    var status: FileStatus
    var oldBlob: String?
    var newBlob: String?
    var isBinary: Bool
    var similarity: Int?
    var hunks: [Hunk]
    var additions: Int
    var deletions: Int
    /// Hash of all hunk signatures – files with identical changes share it.
    var changeSignature: Int = 0
    /// Longest line in UTF-8 bytes (for horizontal scroll width).
    var maxLineLength: Int = 0

    /// Path displayed / used for comments (new path, or old path for deletions).
    var path: String { status == .deleted ? oldPath : newPath }

    var lineCount: Int { hunks.reduce(0) { $0 + $1.lines.count } }

    /// Stable key of the file's *content version* – used for the “viewed” state.
    var versionKey: String {
        if status == .deleted { return "del:" + (oldBlob ?? path) }
        if let newBlob, !newBlob.allSatisfy({ $0 == "0" }) { return newBlob }
        return "sig:\(changeSignature)"
    }

    var isImage: Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "pdf", "heic", "webp", "tiff"].contains(ext)
    }

    /// Blobs of both versions of an image (nil = there is no such version).
    var oldImageBlob: String? { isImage && status != .added ? Self.existing(oldBlob) : nil }
    var newImageBlob: String? { isImage && status != .deleted ? Self.existing(newBlob) : nil }
    /// False also for an image that was only renamed (git gives no blobs for it).
    var canShowImage: Bool { oldImageBlob != nil || newImageBlob != nil }

    private static func existing(_ blob: String?) -> String? {
        blob.flatMap { $0.allSatisfy { $0 == "0" } ? nil : $0 }
    }

    /// Finds the line inside the diff for a given side/line number.
    func locate(line: Int, side: Side) -> (hunk: Int, line: Int)? {
        for (hi, h) in hunks.enumerated() {
            if side == .right {
                guard line >= h.newStart, line < h.newStart + max(h.newCount, 1) + 1 else { continue }
            } else {
                guard line >= h.oldStart, line < h.oldStart + max(h.oldCount, 1) + 1 else { continue }
            }
            for (li, l) in h.lines.enumerated() {
                if side == .right, l.kind != .deletion, Int(l.newNumber) == line { return (hi, li) }
                if side == .left, l.kind == .deletion, Int(l.oldNumber) == line { return (hi, li) }
                if side == .left, l.kind == .context, Int(l.oldNumber) == line { return (hi, li) }
            }
        }
        return nil
    }
}

enum Side: String, Codable {
    case left = "LEFT", right = "RIGHT"
}
