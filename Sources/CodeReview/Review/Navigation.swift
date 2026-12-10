import AppKit
import Foundation
import Observation

struct CodeLocation: Hashable {
    var path: String
    var line: Int
    var title: String
}

struct Usage: Identifiable, Hashable {
    var path: String
    var line: Int
    var text: String
    var id: String { "\(path):\(line)" }
}

/// State of the "peek definition" sheet: a small code browser with history.
@MainActor
@Observable
final class PeekModel: Identifiable {
    let id = UUID()
    var stack: [CodeLocation] = []
    var candidates: [SwiftSymbol] = []
    var query: String
    var message: String?
    var usages: [Usage]?
    var usagesLoading = false
    /// Query waiting for the symbol index to finish.
    var pending: (word: String, isMember: Bool, fromPath: String?)?
    @ObservationIgnored private var fileCache: [String: [String]] = [:]

    init(query: String) { self.query = query }

    var current: CodeLocation? { stack.last }

    func lines(for path: String, root: URL?) -> [String] {
        if let l = fileCache[path] { return l }
        guard let root, let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else { return [] }
        var l = text.components(separatedBy: "\n")
        if l.last == "" { l.removeLast() }
        fileCache[path] = l
        return l
    }
}

extension ReviewSession {
    /// Checked-out PR head (shared by the AI agent and the symbol index). Started once, awaited by everyone.
    func worktree() async throws -> URL {
        guard let repo else { throw GitHubError(status: 0, message: "PR není načtený") }
        if let t = worktreeTask, worktreeHead == headSha { return try await t.value }
        let head = headSha
        worktreeHead = head
        let task = Task { [weak self] () throws -> URL in
            try await repo.ensureWorktree(head: head) { [weak self] line in
                Task { @MainActor in
                    self?.indexStatus = "Checkout: \(line)"
                    if self?.aiRunning == true { self?.aiStatus = line }
                }
            }
        }
        worktreeTask = task
        do { return try await task.value } catch { worktreeTask = nil; throw error }
    }

    func buildSymbolIndex() async {
        guard symbolIndex == nil || symbolIndex?.root != repo?.worktreeDir || worktreeHead != headSha else { return }
        indexStatus = "Připravuji checkout PR pro navigaci v kódu…"
        do {
            let root = try await worktree()
            indexStatus = "Indexuji Swift deklarace…"
            let idx = await Task.detached(priority: .utility) {
                SymbolIndex.build(root: root) { n in
                    if n % 2000 < 200 { Task { @MainActor in self.indexStatus = "Indexuji Swift deklarace… (\(n) souborů)" } }
                }
            }.value
            symbolIndex = idx
            indexStatus = "⌘-klik: \(idx.count.formatted()) symbolů"
            if let m = peek, let p = m.pending {
                m.pending = nil
                resolve(word: p.word, isMember: p.isMember, fromPath: p.fromPath, in: m)
            }
        } catch {
            indexStatus = "Index se nepodařilo postavit: \(error.localizedDescription)"
        }
    }

    // MARK: - Go to definition

    func goToDefinition(word: String, isMember: Bool, fromPath: String?) {
        let model = PeekModel(query: word)
        peek = model
        resolve(word: word, isMember: isMember, fromPath: fromPath, in: model)
    }

    /// Xcode-like ⌘-click: on a use → definition; on the declaration itself → usages.
    func navigate(_ hit: SymbolIndex.WordHit, fromPath: String?, line: Int?, in existing: PeekModel? = nil) {
        let model = existing ?? PeekModel(query: hit.word)
        if existing == nil { peek = model }
        if hit.isDeclaration {
            model.query = hit.word
            model.message = nil
            if let fromPath, let line, symbolIndex != nil {
                let here = symbolIndex?.lookup(hit.word).filter { $0.path == fromPath } ?? []
                model.candidates = symbolIndex?.candidates(for: hit.word, isMember: hit.isMember, fromPath: fromPath) ?? []
                if model.current?.path != fromPath || model.current?.line != line {
                    let kind = here.first(where: { $0.line == line })?.kind.rawValue ?? "deklarace"
                    model.stack.append(CodeLocation(path: fromPath, line: line, title: "\(kind) \(hit.word) – použití"))
                }
            } else {
                resolve(word: hit.word, isMember: hit.isMember, fromPath: fromPath, in: model)
            }
            findUsages(hit.word, in: model)
        } else {
            resolve(word: hit.word, isMember: hit.isMember, fromPath: fromPath, in: model)
        }
    }

    /// Should a word be shown as a link while ⌘ is held?
    func isNavigable(_ hit: SymbolIndex.WordHit) -> Bool {
        if hit.isDeclaration { return true }
        guard let idx = symbolIndex else { return true }
        return !idx.lookup(hit.word).isEmpty
    }

    func resolve(word: String, isMember: Bool, fromPath: String?, in model: PeekModel) {
        model.query = word
        model.usages = nil
        guard let idx = symbolIndex else {
            // Wait for the index and resolve automatically when it's ready.
            model.pending = (word, isMember, fromPath)
            model.message = nil
            if indexStatus.isEmpty || indexStatus.hasPrefix("Index se nepodařilo") { Task { await buildSymbolIndex() } }
            return
        }
        let c = idx.candidates(for: word, isMember: isMember, fromPath: fromPath)
        if !c.isEmpty || model.stack.isEmpty { model.candidates = c }
        if let first = c.first {
            model.message = nil
            model.stack.append(CodeLocation(path: first.path, line: first.line, title: "\(first.kind.rawValue) \(first.qualifiedName)"))
        } else {
            model.message = "„\(word)“ není v repozitáři deklarované – nejspíš pochází ze systémového frameworku (SwiftUI, UIKit, Foundation…)."
        }
    }

    func open(_ s: SwiftSymbol, in model: PeekModel) {
        model.stack.append(CodeLocation(path: s.path, line: s.line, title: "\(s.kind.rawValue) \(s.qualifiedName)"))
    }

    func open(_ u: Usage, in model: PeekModel) {
        model.stack.append(CodeLocation(path: u.path, line: u.line, title: "\(u.path.split(separator: "/").last ?? ""):\(u.line)"))
    }

    func findUsages(_ word: String, in model: PeekModel) {
        guard let repo else { return }
        model.usagesLoading = true
        Task {
            let wt = try? await worktree()
            var out: [Usage] = []
            if let wt, let r = try? await repo.run(["grep", "-n", "-w", "-I", "--no-color", "-e", word, "--", "*.swift"],
                                                    cwd: wt, check: false) {
                for line in r.string.split(separator: "\n").prefix(2000) {
                    let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count == 3, let n = Int(parts[1]) else { continue }
                    out.append(Usage(path: String(parts[0]), line: n, text: parts[2].trimmingCharacters(in: .whitespaces)))
                }
            }
            // Files touched by the PR first
            let changed = Set(fullFiles.map(\.path))
            model.usages = out.sorted { (changed.contains($0.path) ? 0 : 1, $0.path, $0.line) < (changed.contains($1.path) ? 0 : 1, $1.path, $1.line) }
            model.usagesLoading = false
        }
    }

    /// New-side line numbers changed by the PR in a file (for highlighting in the peek view).
    func changedLines(_ path: String) -> Set<Int> {
        guard let f = fullFile(for: path) else { return [] }
        var s = Set<Int>()
        for h in f.hunks { for l in h.lines where l.kind == .addition { s.insert(Int(l.newNumber)) } }
        return s
    }

    func isChangedFile(_ path: String) -> Bool { fullFile(for: path) != nil }
}
