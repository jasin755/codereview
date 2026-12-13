import Foundation
import Observation

/// What a file's diff consists of, computed from the diff itself (no AI) – so "nothing important" can be verified.
enum ChangeKind: String, CaseIterable {
    case renamed, binary, empty, whitespace, comments, imports, code

    /// Short label; nil for ordinary code changes.
    var label: String? {
        switch self {
        case .renamed: return "jen přejmenování"
        case .binary: return "binární"
        case .empty: return "beze změny obsahu"
        case .whitespace: return "jen bílé znaky"
        case .comments: return "jen komentáře"
        case .imports: return "jen importy"
        case .code: return nil
        }
    }

    /// The whole change is of a harmless kind, proven by the app.
    var isVerifiedTrivial: Bool { self != .code && self != .binary }
}

extension FileDiff {
    /// - Parameter ignoringWhitespace: the diff was made with `-w`, so a modified file without hunks changed only whitespace.
    func changeKind(ignoringWhitespace: Bool = false) -> ChangeKind {
        if isBinary { return .binary }
        if hunks.isEmpty {
            if status == .renamed || status == .copied { return .renamed }
            return ignoringWhitespace && status == .modified && oldBlob != newBlob ? .whitespace : .empty
        }
        // A whole new or deleted file is never trivial just because of what its lines look like.
        guard status != .added, status != .deleted else { return .code }

        let ext = (path as NSString).pathExtension.lowercased()
        var onlyImports = ["swift", "kt", "java"].contains(ext)
        var onlyComments = onlyImports || ["m", "mm", "h", "c", "cpp", "js", "ts", "tsx", "go"].contains(ext)
        var sawText = false
        // Compared block by block (changes between two context lines): over the whole file a statement moved to another
        // place would look like a whitespace change.
        var onlyWhitespace = true
        for h in hunks {
            var added: [UInt8] = [], deleted: [UInt8] = []
            func endBlock() {
                if added != deleted { onlyWhitespace = false }
                added.removeAll(keepingCapacity: true); deleted.removeAll(keepingCapacity: true)
            }
            for l in h.lines {
                if l.kind == .noNewline { continue }
                if l.kind == .context { endBlock(); continue }
                let bytes = l.text.utf8.filter { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }
                if l.kind == .addition { added += bytes } else { deleted += bytes }
                guard !bytes.isEmpty, onlyImports || onlyComments else { continue }
                sawText = true
                let t = l.text.trimmingCharacters(in: .whitespaces)
                if !t.hasPrefix("//") { onlyComments = false }
                if !Self.isImport(t) { onlyImports = false }
            }
            endBlock()
        }
        if onlyWhitespace { return .whitespace }
        if sawText, onlyImports { return .imports }
        if sawText, onlyComments { return .comments }
        return .code
    }

    /// `import X`, also with attributes and an access level; a line that does anything else too does not count.
    private static func isImport(_ line: String) -> Bool {
        guard !line.contains(";") else { return false }
        let words = line.split(separator: " ").drop {
            $0.hasPrefix("@") || ["public", "package", "internal", "fileprivate", "private"].contains($0)
        }
        return words.first == "import" && words.count > 1
    }
}

/// One file of a triage group, pinned to the version the assistant saw.
struct TriageFile: Codable, Hashable {
    var path: String
    var version: String
}

/// Files the assistant put together (e.g. "Jen změna importů"), offered for marking as viewed.
struct TriageGroup: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var reason: String
    var files: [TriageFile]
}

/// The ```files block of an answer: groups of whole files, referenced by the short ids of `files.tsv`.
enum FileTriage {
    struct RawGroup: Decodable, Equatable {
        var title: String
        var reason: String
        var files: [String]

        init(title: String, reason: String = "", files: [String]) {
            self.title = title; self.reason = reason; self.files = files
        }
        enum Keys: String, CodingKey { case title, reason, files }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            title = (try? c.decode(String.self, forKey: .title)) ?? ""
            reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
            files = try c.decode([String].self, forKey: .files)
        }
    }

    /// Part of the system prompt (also repeated to Copilot, whose resumed sessions may not know the format yet).
    static let promptFormat = """
    Whenever the user asks for changed files as a whole (e.g. files where nothing important changed, files that can be marked
    as viewed, files that belong to some topic), do NOT use `findings` – it would post a comment on every file. End your answer with a fenced code block whose info string is `files`:
    ```files
    [{"title": "Only imports changed", "reason": "one sentence why these files belong together", "files": ["kind:imports", "f3k9a1z"]}]
    ```
    `files` holds ids from files.tsv (column `id`), not paths. "kind:<kind>" stands for every file of that kind and "!<id>"
    leaves a file out, so do not enumerate the files of a whole kind. The app shows the groups, the user checks them and marks
    the files as viewed – you cannot do that yourself. Do not list the files in the text as well; summarize.
    Column `kind` is computed by the app from the diff and is reliable: renamed (no content change), empty, whitespace,
    comments and imports (nothing else changed), binary, code (anything else).
    When the user asks for unimportant files, read the actual diff of every `code` file you include; never judge by its name
    or size. Changed conditions, values, defaults, optionality, access, threading, strings, URLs, configuration, build settings
    or dependencies are important. When in doubt leave the file out, and say how many files you did not check.
    A renamed file has its previous path in column `old_path`; pass both paths to `git diff -M`, otherwise the whole file looks
    new. If an answer needs both blocks, put `findings` first and `files` second.
    `title` and `reason` are in the user's language. Put each file into one group only.
    """

    /// Files of an answer that came as findings, so they can be marked as viewed too. A file stays in its first group.
    static func groups(from findings: [FindingGroup], version: (String) -> String) -> [TriageGroup] {
        var taken = Set<String>()
        return findings.compactMap { g in
            let paths = g.findings.map(\.path).filter { taken.insert($0).inserted }
            return paths.isEmpty ? nil : TriageGroup(title: g.title, reason: g.comment, files: paths.map { TriageFile(path: $0, version: version($0)) })
        }
    }

    /// FNV-1a, the same in every launch (unlike `hashValue`).
    static func stableHash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 36)
    }

    /// Short ids that stay the same when the PR changes (a row number would silently point to another file).
    static func ids(for paths: [String]) -> [String: String] {
        var out: [String: String] = [:]
        var used = Set<String>()
        for p in paths where out[p] == nil {
            let digits = stableHash(p)
            var n = 6
            var id = "f" + digits.suffix(n)
            while used.contains(id), n < digits.count { n += 1; id = "f" + digits.suffix(n) }
            used.insert(id)
            out[p] = id
        }
        return out
    }

    /// Takes the ```files block out of an answer. `groups` is nil when there is none, `broken` when it can't be read
    /// (e.g. the answer was cut off).
    static func extract(from text: String) -> (clean: String, groups: [RawGroup]?, broken: Bool) {
        guard let start = text.range(of: "(?m)^[ \\t]*```files[ \\t]*$", options: .regularExpression) else { return (text, nil, false) }
        let end = text.range(of: "```", range: start.upperBound..<text.endIndex)
        let json = text[start.upperBound..<(end?.lowerBound ?? text.endIndex)]
        var clean = text
        clean.removeSubrange(start.lowerBound..<(end?.upperBound ?? text.endIndex))
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let groups = try? JSONDecoder().decode([RawGroup].self, from: Data(json.utf8)) else { return (clean, nil, true) }
        return (clean, groups, false)
    }

    /// Turns ids, paths and `kind:` entries into files. A file stays in the first group that names it.
    /// `unknown` counts entries that match nothing in the PR.
    static func resolve(_ raw: [RawGroup], files: [(path: String, version: String, kind: ChangeKind)]) -> (groups: [TriageGroup], unknown: Int) {
        let ids = ids(for: files.map(\.path))
        var byName: [String: Int] = [:]
        for (i, f) in files.enumerated() {
            byName[f.path] = i
            if let id = ids[f.path] { byName[id] = i }
        }
        var taken = Set<Int>()
        var unknown = 0
        var out: [TriageGroup] = []
        for g in raw {
            var picked: [Int] = []
            var excluded = Set<Int>()
            for entry in g.files {
                let e = entry.trimmingCharacters(in: .whitespaces)
                if e.hasPrefix("!") {
                    if let i = byName[String(e.dropFirst())] { excluded.insert(i) } else { unknown += 1 }
                } else if e.hasPrefix("kind:") {
                    // "kind:code" would sweep in every real change, so it has to be listed file by file.
                    guard let k = ChangeKind(rawValue: String(e.dropFirst(5))), k != .code else { unknown += 1; continue }
                    picked += files.indices.filter { files[$0].kind == k }
                } else if let i = byName[e] { picked.append(i) } else { unknown += 1 }
            }
            let members = picked.filter { !excluded.contains($0) && taken.insert($0).inserted }
            guard !members.isEmpty else { continue }
            out.append(TriageGroup(title: g.title.isEmpty ? "Soubory" : g.title, reason: g.reason,
                                   files: members.map { TriageFile(path: files[$0].path, version: files[$0].version) }))
        }
        return (out, unknown)
    }
}

/// One row of the triage sheet, with the facts the app knows about the file.
struct TriageItem: Identifiable, Equatable {
    enum Warning: Equatable {
        /// The file got new commits after the assistant looked at it.
        case changedSince
        /// A real code change too big to wave through unseen.
        case large(Int)
    }
    var id: String { path }
    var path: String
    var status: FileStatus
    var additions: Int
    var deletions: Int
    var kind: ChangeKind
    var warning: Warning?

    /// More changed lines of real code than this need a look.
    static let largeChange = 40

    init(file f: FileDiff, kind: ChangeKind, version: String) {
        path = f.path; status = f.status; additions = f.additions; deletions = f.deletions
        self.kind = kind
        if f.versionKey != version { warning = .changedSince }
        else if kind == .code, f.additions + f.deletions > Self.largeChange { warning = .large(f.additions + f.deletions) }
    }
}

/// State of the triage sheet: groups of files and which of them will be marked as viewed.
@MainActor
@Observable
final class FileTriageModel: Identifiable {
    struct Group: Identifiable {
        var id: UUID
        var title: String
        var reason: String
        var items: [TriageItem]
    }
    nonisolated let id = UUID()
    let groups: [Group]
    var selected: Set<String>
    var currentGroupId: UUID?
    var currentPath: String?
    var lastResult: String?

    /// `item` returns nil for files that are not in the PR any more.
    init(groups: [TriageGroup], item: (TriageFile) -> TriageItem?) {
        self.groups = groups.compactMap { g in
            // What deserves a look comes first: files with a warning, then the biggest changes.
            let items = g.files.compactMap(item).sorted {
                if ($0.warning != nil) != ($1.warning != nil) { return $0.warning != nil }
                let a = $0.additions + $0.deletions, b = $1.additions + $1.deletions
                return a != b ? a > b : $0.path < $1.path
            }
            return items.isEmpty ? nil : Group(id: g.id, title: g.title, reason: g.reason, items: items)
        }
        selected = Set(self.groups.flatMap(\.items).filter { $0.warning == nil }.map(\.path))
        currentGroupId = self.groups.first?.id
        currentPath = self.groups.first?.items.first?.path
    }

    var currentGroup: Group? { groups.first { $0.id == currentGroupId } }
    func selectedPaths(in g: Group) -> [String] { g.items.map(\.path).filter(selected.contains) }

    func toggle(_ path: String) {
        if selected.remove(path) == nil { selected.insert(path) }
    }

    func show(_ g: Group) {
        currentGroupId = g.id
        currentPath = g.items.first?.path
    }

    /// The next group with something left to mark (wraps around).
    func advance(where hasPending: (Group) -> Bool) {
        guard let i = groups.firstIndex(where: { $0.id == currentGroupId }) else { return }
        if let next = (groups[(i + 1)...] + groups[..<i]).first(where: hasPending) { show(next) }
    }
}
