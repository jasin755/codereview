import AppKit
import Foundation
import Observation

enum CompareMode: String, CaseIterable, Identifiable {
    case fullPR = "Celý PR"
    case sinceViewed = "Od mého zobrazení"
    var id: String { rawValue }
}

enum ViewState { case unviewed, viewed, changedSinceViewed }

enum StatusFilter: String, CaseIterable, Identifiable {
    case all = "Vše", unviewed = "Nezobrazené", changed = "Změněné od zobrazení", commented = "S komentáři"
    var id: String { rawValue }
}

struct CommentDraftRequest: Identifiable {
    var id = UUID()
    var path: String
    var side: Side
    var line: Int
    var startLine: Int?
    var lineText: String
    var editing: DraftComment?
    var replyTo: GHThread?
}

@MainActor
@Observable
final class ReviewSession {
    let pr: PRRef
    private let store: ReviewStore
    var state: ReviewState

    // Loading
    var loadingMessage: String?
    var progressLine: String = ""
    var errorMessage: String?
    var errorURL: URL?
    var isReady = false

    // PR data
    var info: PRInfo?
    var headSha = ""
    var mergeBase = ""
    /// Full PR diff (merge-base → head).
    var fullFiles: [FileDiff] = []
    /// Files displayed in the current compare mode.
    var files: [FileDiff] = []
    var fullDiffData = Data()
    var threads: [GHThread] = []
    var hunkSignatureCount: [Int: Int] = [:]
    var newHeadSinceLastVisit = false

    // View options
    var compareMode: CompareMode = .fullPR
    var ignoreWhitespace = false
    var splitView = UserDefaults.standard.bool(forKey: "splitView") {
        didSet { UserDefaults.standard.set(splitView, forKey: "splitView"); rebuildRows() }
    }
    var collapseViewed = true
    var largeFileThreshold = 1500

    // Sidebar filters
    var filterText = "" { didSet { recomputeVisible() } }
    var statusFilter: StatusFilter = .all { didSet { recomputeVisible() } }
    var hideSkipped = false { didSet { recomputeVisible() } }
    var signatureFilter: Int? { didSet { recomputeVisible() } }
    /// File extensions to include (or exclude when `extExclude`); empty = all.
    var extFilter = Set<String>() { didSet { recomputeVisible() } }
    var extExclude = false { didSet { recomputeVisible() } }
    /// Change types to show; empty = all.
    var changeFilter = Set<FileStatus>() { didSet { recomputeVisible() } }
    /// Snapshot for undoing the last bulk viewed action.
    var lastBulk: (label: String, previous: [String: ViewedEntry?])?

    // Per-file UI state
    var userCollapsed = Set<String>()
    var userExpanded = Set<String>()

    // Derived for views
    var visible: [Int] = []
    var rows: [Row] = []
    var fileHeaderRow: [Int: Int] = [:]
    var rowsVersion = 0
    var currentFile: Int?
    /// Set by the sidebar/keyboard → diff view scrolls there.
    var scrollRequest: (row: Int, token: Int)?
    private var scrollToken = 0

    // Search
    var searchText = ""
    var searchResults: [Int] = []
    var searchIndex = 0

    // Sheets
    var commentRequest: CommentDraftRequest?
    var bulkReview: BulkReviewModel?
    /// Bulk-review state per chat message, so closing the sheet does not lose groups, comments and selection.
    @ObservationIgnored private var bulkReviews: [UUID: BulkReviewModel] = [:]
    var showSubmit = false
    var interdiffComment: DraftComment?
    var selectionForAI: String?
    /// Whole-file modal.
    var fullFileRequest: FullFileRequest?

    func showFullFile(path: String, line: Int? = nil, side: Side = .right) {
        // In "since viewed" mode the left side numbers belong to the viewed version, not to the PR base.
        let line = compareMode == .sinceViewed && side == .left ? nil : line
        fullFileRequest = FullFileRequest(path: path, line: line, side: side)
    }

    /// The PR head version of a file with all of the PR's changes marked in place.
    func loadFullFile(path: String) async throws -> [FullFileLine] {
        guard let f = fullFile(for: path), let repo else { throw GitHubError(status: 0, message: "Soubor není v diffu PR") }
        var newLines: [String] = []
        if f.status != .deleted {
            let data: Data
            if let blob = f.newBlob, !blob.allSatisfy({ $0 == "0" }) {
                data = try await repo.catFile(blob)
            } else {
                data = Data(try await repo.show(headSha, path: f.newPath).utf8)
            }
            newLines = FullFileBuilder.lines(of: data)
        }
        return await Task.detached(priority: .userInitiated) { FullFileBuilder.merge(newLines: newLines, hunks: f.hunks) }.value
    }
    /// Text to append to the chat input (from the diff's context menu); consumed by AIChatView.
    var pendingAIInsert: String?

    func insertIntoAI(_ text: String) {
        pendingAIInsert = text
        NotificationCenter.default.post(name: .focusAI, object: nil)
    }

    // Code navigation (⌘-click)
    var symbolIndex: SymbolIndex?
    var indexStatus = ""
    var peek: PeekModel?

    // AI
    var aiRunning = false
    var aiStatus = ""
    private let agent = ClaudeAgent()
    private var aiWorkspaceReady = false

    private var github: GitHubAPI?
    /// Paths in GitHub's diff of the PR when GitHub caps it (see `GitHubAPI.diffFileLimit`); nil = no cap,
    /// every file of the diff takes comments.
    var githubDiffPaths: Set<String>?
    @ObservationIgnored private var githubDiffPathsHead = ""
    var repo: GitRepo?
    @ObservationIgnored var worktreeTask: Task<URL, Error>?
    @ObservationIgnored var worktreeHead = ""
    private var skipGlobs: [Glob] = []
    private var imageCache = NSCache<NSString, NSImage>()
    private var imageLoading = Set<String>()

    init(pr: PRRef) {
        self.pr = pr
        store = ReviewStore(pr: pr)
        state = store.load(pr: pr)
        skipGlobs = state.skipPatterns.map(Glob.init)
    }

    func persist(immediately: Bool = false) {
        state.updatedAt = Date()
        store.save(state, immediately: immediately)
    }

    // MARK: - Loading

    func load() async {
        isReady = false
        errorMessage = nil
        errorURL = nil
        loadingMessage = "Ověřuji GitHub token…"
        do {
            // Without a token only public repositories work (and the API rate limit is 60 req/h).
            let token = await Secrets.githubToken()
            let api = GitHubAPI(token: token)
            github = api
            let repo = GitRepo(pr: pr, token: token)
            self.repo = repo

            loadingMessage = "Načítám informace o PR…"
            let info: PRInfo
            do {
                info = try await api.pullRequest(pr)
            } catch let e as GitHubError where token == nil && (e.status == 404 || e.status == 401) {
                throw GitHubError(status: e.status, message: "PR nenalezen – repozitář je nejspíš privátní. Nastav GitHub token v Nastavení (⌘,): classic PAT se scope „repo“ (a autorizuj ho pro SSO organizace), nebo se přihlas přes `gh auth login`.")
            }
            self.info = info
            state.title = info.title
            RecentPRs.add(RecentPR(ref: pr, title: info.title, opened: Date()))

            loadingMessage = "Stahuji git historii (první načtení velkého repa může trvat pár minut)…"
            let (head, mb) = try await repo.fetch(baseBranch: info.baseRef) { [weak self] line in
                Task { @MainActor in self?.progressLine = line }
            }
            if let last = state.snapshots.last?.headSha, last != head { newHeadSinceLastVisit = true }
            if state.snapshots.last?.headSha != head { state.snapshots.append(Snapshot(headSha: head, date: Date())) }
            headSha = head
            mergeBase = mb

            try await reloadDiff()

            loadingMessage = "Načítám komentáře z GitHubu…"
            await reloadGitHubComments()
            loadingMessage = nil
            isReady = true
            persist()
            Task { await buildSymbolIndex() }
        } catch {
            loadingMessage = nil
            errorMessage = error.localizedDescription
            errorURL = (error as? GitHubError)?.ssoURL
        }
    }

    func reloadDiff() async throws {
        guard let repo else { return }
        loadingMessage = "Počítám diff (stahují se potřebné soubory)…"
        let data = try await repo.diff(from: mergeBase, to: headSha, ignoreWhitespace: ignoreWhitespace) { [weak self] line in
            Task { @MainActor in self?.progressLine = line }
        }
        loadingMessage = "Zpracovávám diff (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))…"
        let parsed = await Task.detached(priority: .userInitiated) { () -> ([FileDiff], [Int: Int]) in
            let files = DiffParser.parse(data).sorted(by: ReviewSession.treeOrder)
            var counts: [Int: Int] = [:]
            for f in files {
                var seen = Set<Int>()
                for h in f.hunks where !seen.contains(h.signature) {
                    seen.insert(h.signature); counts[h.signature, default: 0] += 1
                }
            }
            return (files, counts)
        }.value
        if !ignoreWhitespace { fullDiffData = data }
        fullFiles = parsed.0
        hunkSignatureCount = parsed.1
        try await applyCompareMode()
    }

    func applyCompareMode() async throws {
        switch compareMode {
        case .fullPR:
            files = fullFiles
        case .sinceViewed:
            loadingMessage = "Počítám změny od tvého posledního zobrazení…"
            files = try await interdiffFiles()
        }
        loadingMessage = nil
        recomputeVisible()
    }

    /// For each PR file: viewed & changed → diff(viewed version → current); never viewed → full diff; unchanged → hidden.
    private func interdiffFiles() async throws -> [FileDiff] {
        guard let repo else { return [] }
        var result: [FileDiff?] = Array(repeating: nil, count: fullFiles.count)
        var jobs: [(Int, ViewedEntry, FileDiff)] = []
        for (i, f) in fullFiles.enumerated() {
            if let v = state.viewed[f.path] {
                if v.versionKey != f.versionKey { jobs.append((i, v, f)) }
            } else {
                result[i] = f
            }
        }
        let ws = ignoreWhitespace
        try await withThrowingTaskGroup(of: (Int, FileDiff?).self) { group in
            var it = jobs.makeIterator()
            func addNext() {
                guard let (i, v, f) = it.next() else { return }
                group.addTask {
                    let data = try await repo.blobDiff(v.newBlob, f.status == .deleted ? nil : f.newBlob, ignoreWhitespace: ws)
                    guard var d = DiffParser.parse(data).first else { return (i, nil) }
                    d.oldPath = f.path; d.newPath = f.path
                    d.status = f.status == .deleted ? .deleted : .modified
                    d.oldBlob = v.newBlob; d.newBlob = f.newBlob
                    return (i, d)
                }
            }
            for _ in 0..<8 { addNext() }
            while let (i, d) = try await group.next() {
                result[i] = d
                addNext()
            }
        }
        return result.compactMap { $0 }
    }

    func setCompareMode(_ m: CompareMode) {
        compareMode = m
        Task { try? await applyCompareMode() }
    }

    func setIgnoreWhitespace(_ v: Bool) {
        ignoreWhitespace = v
        Task {
            do { try await reloadDiff() } catch { errorMessage = error.localizedDescription }
        }
    }

    func refresh() {
        Task { await load() }
    }

    func reloadGitHubComments() async {
        guard let github else { return }
        do {
            let all = try await github.reviewComments(pr)
            var roots: [Int: GHThread] = [:]
            var order: [Int] = []
            for c in all where c.in_reply_to_id == nil {
                roots[c.id] = GHThread(root: c, replies: [])
                order.append(c.id)
            }
            for c in all {
                if let parent = c.in_reply_to_id { roots[parent]?.replies.append(c) }
            }
            threads = order.compactMap { roots[$0] }
            rebuildRows()
        } catch {
            // Non-fatal
            progressLine = "Komentáře z GitHubu se nepodařilo načíst: \(error.localizedDescription)"
        }
    }

    nonisolated static func treeOrder(_ a: FileDiff, _ b: FileDiff) -> Bool {
        let pa = a.path.split(separator: "/"), pb = b.path.split(separator: "/")
        let n = min(pa.count, pb.count)
        for i in 0..<n {
            if pa[i] == pb[i] { continue }
            let aIsDir = i < pa.count - 1, bIsDir = i < pb.count - 1
            if aIsDir != bIsDir { return aIsDir }
            return pa[i].localizedStandardCompare(pb[i]) == .orderedAscending
        }
        return pa.count < pb.count
    }

    // MARK: - Viewed state

    func viewState(_ f: FileDiff) -> ViewState {
        // In "since viewed" mode the displayed diff is a delta; look up the full PR file by path.
        let key = fullFile(for: f.path)?.versionKey ?? f.versionKey
        guard let v = state.viewed[f.path] else { return .unviewed }
        return v.versionKey == key ? .viewed : .changedSinceViewed
    }

    func fullFile(for path: String) -> FileDiff? {
        if let i = fullIndexByPath[path] { return fullFiles[i] }
        return nil
    }

    @ObservationIgnored private var _fullIndex: (count: Int, map: [String: Int]) = (-1, [:])
    private var fullIndexByPath: [String: Int] {
        if _fullIndex.count != fullFiles.count {
            var m: [String: Int] = [:]
            for (i, f) in fullFiles.enumerated() { m[f.path] = i }
            _fullIndex = (fullFiles.count, m)
        }
        return _fullIndex.map
    }

    func setViewed(_ paths: [String], _ viewed: Bool) {
        for p in paths {
            guard let f = fullFile(for: p) else { continue }
            if viewed {
                state.viewed[p] = ViewedEntry(versionKey: f.versionKey, oldBlob: f.oldBlob, newBlob: f.newBlob, headSha: headSha, date: Date())
                userCollapsed.remove(p); userExpanded.remove(p)
            } else {
                state.viewed[p] = nil
            }
        }
        persist()
        recomputeVisible()
    }

    func toggleViewed(_ path: String) {
        guard let f = fullFile(for: path) ?? files.first(where: { $0.path == path }) else { return }
        let v = viewState(f) == .viewed
        setViewed([path], !v)
        if !v, let fi = files.firstIndex(where: { $0.path == path }) {
            // GitHub-like: after marking viewed, keep the next file in front of the user.
            if let pos = visible.firstIndex(of: fi), pos + 1 < visible.count, currentFile == fi {
                scrollTo(file: visible[pos + 1])
            }
        }
    }

    var viewedCount: Int { fullFiles.reduce(0) { $0 + (viewState($1) == .viewed ? 1 : 0) } }

    func isSkipped(_ f: FileDiff) -> Bool { skipGlobs.contains { $0.matches(f.path) } }

    func setSkipPatterns(_ patterns: [String]) {
        state.skipPatterns = patterns
        skipGlobs = patterns.map(Glob.init)
        persist()
        recomputeVisible()
    }

    var skippedPaths: [String] { fullFiles.filter(isSkipped).map(\.path) }

    // MARK: - Visible files & rows

    func recomputeVisible() {
        let terms = FilterTerm.parse(filterText)
        let commentedPaths = Set(state.comments.map(\.path)).union(threads.map(\.path))
        visible = files.indices.filter { i in
            let f = files[i]
            if !terms.allSatisfy({ $0.matches(f.path) }) { return false }
            if !changeFilter.isEmpty && !changeFilter.contains(f.status == .copied ? .renamed : f.status) { return false }
            if !extFilter.isEmpty && extFilter.contains(Self.ext(of: f.path)) == extExclude { return false }
            if hideSkipped && isSkipped(f) { return false }
            if let sig = signatureFilter, !f.hunks.contains(where: { $0.signature == sig }) { return false }
            switch statusFilter {
            case .all: return true
            case .unviewed: return viewState(f) != .viewed
            case .changed: return viewState(f) == .changedSinceViewed
            case .commented: return commentedPaths.contains(f.path)
            }
        }
        rebuildRows()
    }

    nonisolated static func ext(of path: String) -> String {
        (path as NSString).pathExtension.lowercased()
    }

    /// Extensions present in the current file list, most frequent first.
    var extensionCounts: [(ext: String, count: Int)] {
        var c: [String: Int] = [:]
        for f in files { c[Self.ext(of: f.path), default: 0] += 1 }
        return c.map { ($0.key, $0.value) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    }

    func changeCount(_ s: FileStatus) -> Int {
        files.reduce(0) { $0 + (($1.status == .copied ? .renamed : $1.status) == s ? 1 : 0) }
    }

    var filtersActive: Bool {
        !filterText.isEmpty || statusFilter != .all || hideSkipped || signatureFilter != nil || !extFilter.isEmpty || !changeFilter.isEmpty
    }

    func clearFilters() {
        filterText = ""; statusFilter = .all; hideSkipped = false; signatureFilter = nil
        extFilter = []; extExclude = false; changeFilter = []
    }

    /// Marks every file currently listed (after filters) as viewed / unviewed. Undoable.
    func bulkSetViewed(_ viewed: Bool) {
        let paths = visible.map { files[$0].path }
        guard !paths.isEmpty else { return }
        var previous: [String: ViewedEntry?] = [:]
        for p in paths { previous[p] = .some(state.viewed[p]) }
        lastBulk = ("\(viewed ? "Označeno" : "Odznačeno") \(paths.count) souborů", previous)
        setViewed(paths, viewed)
    }

    func undoBulk() {
        guard let b = lastBulk else { return }
        for (p, entry) in b.previous { state.viewed[p] = entry }
        lastBulk = nil
        persist()
        recomputeVisible()
    }

    func isCollapsed(_ f: FileDiff) -> Bool {
        if userCollapsed.contains(f.path) { return true }
        if userExpanded.contains(f.path) { return false }
        if collapseViewed && viewState(f) == .viewed { return true }
        return false
    }

    func isLargeHidden(_ f: FileDiff) -> Bool {
        f.lineCount > largeFileThreshold && !userExpanded.contains(f.path)
    }

    func toggleCollapsed(_ f: FileDiff) {
        if isCollapsed(f) { userCollapsed.remove(f.path); userExpanded.insert(f.path) }
        else { userExpanded.remove(f.path); userCollapsed.insert(f.path) }
        rebuildRows()
    }

    func expandLarge(_ f: FileDiff) {
        userExpanded.insert(f.path)
        rebuildRows()
    }

    func rebuildRows() {
        let input = RowBuildInput(files: files, visible: visible,
                                  collapsed: { [unowned self] in self.isCollapsed($0) },
                                  largeHidden: { [unowned self] in self.isLargeHidden($0) },
                                  split: splitView, comments: state.comments, threads: threads)
        let (r, h) = RowBuilder.build(input)
        rows = r
        fileHeaderRow = h
        rowsVersion += 1
        if !searchText.isEmpty { runSearch() }
    }

    // MARK: - Navigation

    func scrollTo(file: Int) {
        guard let row = fileHeaderRow[file] else { return }
        currentFile = file
        scrollToken += 1
        scrollRequest = (row, scrollToken)
    }

    func scrollTo(row: Int) {
        scrollToken += 1
        scrollRequest = (row, scrollToken)
    }

    func nextFile(_ delta: Int, unviewedOnly: Bool = false) {
        guard !visible.isEmpty else { return }
        var pos = currentFile.flatMap { visible.firstIndex(of: $0) } ?? -1
        for _ in 0..<visible.count {
            pos += delta
            if pos < 0 || pos >= visible.count { return }
            let fi = visible[pos]
            if !unviewedOnly || viewState(files[fi]) != .viewed { scrollTo(file: fi); return }
        }
    }

    /// Jump to a path/line (AI findings, comments).
    func reveal(path: String, line: Int, side: Side) {
        guard let fi = files.firstIndex(where: { $0.path == path }) else { return }
        if !visible.contains(fi) { clearFilters() }
        if isCollapsed(files[fi]) || isLargeHidden(files[fi]) { userCollapsed.remove(path); userExpanded.insert(path); rebuildRows() }
        guard let start = fileHeaderRow[fi] else { return }
        var r = start + 1
        while r < rows.count, rows[r].file == Int32(fi) {
            let row = rows[r]
            if let l = lineFor(row: row, side: side), l == line { scrollTo(row: max(start, r - 8)); return }
            r += 1
        }
        scrollTo(file: fi)
    }

    func lineFor(row: Row, side: Side) -> Int? {
        guard row.kind == .line || row.kind == .split else { return nil }
        let h = files[Int(row.file)].hunks[Int(row.hunk)]
        let idx = row.kind == .line ? Int(row.a) : (side == .left ? Int(row.a) : Int(row.b))
        guard idx >= 0 else { return nil }
        let l = h.lines[idx]
        if side == .left { return l.oldNumber > 0 && l.kind != .addition ? Int(l.oldNumber) : nil }
        return l.newNumber > 0 && l.kind != .deletion ? Int(l.newNumber) : nil
    }

    // MARK: - Search

    func runSearch() {
        let q = searchText.lowercased()
        guard !q.isEmpty else { searchResults = []; return }
        var res: [Int] = []
        for (ri, row) in rows.enumerated() where row.kind == .line || row.kind == .split {
            let h = files[Int(row.file)].hunks[Int(row.hunk)]
            if row.a >= 0, h.lines[Int(row.a)].text.lowercased().contains(q) { res.append(ri); continue }
            if row.kind == .split, row.b >= 0, h.lines[Int(row.b)].text.lowercased().contains(q) { res.append(ri) }
        }
        searchResults = res
        searchIndex = 0
    }

    func searchStep(_ d: Int) {
        guard !searchResults.isEmpty else { return }
        searchIndex = (searchIndex + d + searchResults.count) % searchResults.count
        scrollTo(row: max(0, searchResults[searchIndex] - 6))
    }

    // MARK: - Comments

    func beginComment(fileIndex: Int, side: Side, line: Int, startLine: Int? = nil, lineText: String) {
        commentRequest = CommentDraftRequest(path: files[fileIndex].path, side: side, line: line, startLine: startLine, lineText: lineText)
    }

    func saveComment(_ req: CommentDraftRequest, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thread = req.replyTo {
            Task {
                do {
                    try await github?.reply(pr, to: thread.root.id, body: trimmed)
                    await reloadGitHubComments()
                } catch { errorMessage = error.localizedDescription }
            }
            return
        }
        if var existing = req.editing, let i = state.comments.firstIndex(where: { $0.id == existing.id }) {
            if trimmed.isEmpty { state.comments.remove(at: i) } else { existing.body = trimmed; state.comments[i] = existing }
        } else if !trimmed.isEmpty {
            state.comments.append(makeComment(path: req.path, side: req.side, line: req.line, startLine: req.startLine,
                                              lineText: req.lineText, body: trimmed, batch: nil))
        }
        persist()
        recomputeVisible()
    }

    func makeComment(path: String, side: Side, line: Int, startLine: Int?, lineText: String, body: String, batch: UUID?) -> DraftComment {
        let f = fullFile(for: path)
        return DraftComment(path: path, line: line, startLine: startLine, side: side, body: body, headSha: headSha,
                            oldBlob: f?.oldBlob, newBlob: f?.newBlob, lineText: lineText, batchId: batch)
    }

    func deleteComment(_ c: DraftComment) {
        state.comments.removeAll { $0.id == c.id }
        persist()
        recomputeVisible()
    }

    func editComment(_ c: DraftComment) {
        commentRequest = CommentDraftRequest(path: c.path, side: c.side, line: c.line, startLine: c.startLine, lineText: c.lineText, editing: c)
    }

    func toggleResolved(_ c: DraftComment) {
        guard let i = state.comments.firstIndex(where: { $0.id == c.id }) else { return }
        state.comments[i].resolvedLocally.toggle()
        persist()
        rebuildRows()
    }

    /// Was the file changed since this comment was written?
    func fileChangedSince(_ c: DraftComment) -> Bool {
        guard let f = fullFile(for: c.path) else { return c.status == .posted }
        return (f.newBlob ?? "") != (c.newBlob ?? "")
    }

    /// Is a line part of the full PR diff (= can be an inline GitHub comment)?
    func isInPRDiff(path: String, side: Side, line: Int) -> Bool {
        fullFile(for: path)?.locate(line: line, side: side) != nil
    }

    func lineText(path: String, side: Side, line: Int) -> String {
        guard let f = fullFile(for: path), let loc = f.locate(line: line, side: side) else { return "" }
        return f.hunks[loc.hunk].lines[loc.line].text
    }

    var draftCount: Int { state.comments.filter { $0.status == .draft }.count }

    /// Where a draft ends up.
    enum CommentPlacement {
        /// Inline comment on a line of the PR diff.
        case inline
        /// Comment on the file – the line is outside of the diff hunks.
        case file
        /// GitHub's API attaches nothing to the file (it is past the cap of GitHub's diff, or not in the PR):
        /// the draft is not sent, the user writes it on GitHub by hand.
        case manual
    }

    func placement(of c: DraftComment) -> CommentPlacement {
        guard fullFile(for: c.path) != nil, githubDiffPaths?.contains(c.path) ?? true else { return .manual }
        return isInPRDiff(path: c.path, side: c.side, line: c.line) ? .inline : .file
    }

    /// The user wrote a `manual` draft on GitHub by hand: it counts as sent from now on.
    func markWritten(_ c: DraftComment) {
        guard let i = state.comments.firstIndex(where: { $0.id == c.id }) else { return }
        state.comments[i].status = .posted
        persist(immediately: true)
        recomputeVisible()
    }

    /// Loads the paths of GitHub's diff when the PR is big enough for GitHub to cap it.
    func loadGitHubDiffPaths() async throws {
        guard let github, githubDiffPathsHead != headSha else { return }
        let count = max(info?.changedFiles ?? 0, fullFiles.count)
        githubDiffPaths = count > GitHubAPI.diffFileLimit ? try await github.diffPaths(pr, changedFiles: count) : nil
        githubDiffPathsHead = headSha
    }

    /// Posts the drafts GitHub accepts as one (or more, chunked) GitHub review; `manual` ones stay drafts.
    func submitReview(event: String, body: String) async throws {
        guard let github else { return }
        try await loadGitHubDiffPaths()
        let drafts = state.comments.filter { $0.status == .draft }
        let inline = drafts.filter { placement(of: $0) == .inline }
        let outside = drafts.filter { placement(of: $0) == .file }
        let chunks = stride(from: 0, to: max(inline.count, 1), by: 50).map { Array(inline[$0..<min($0 + 50, inline.count)]) }
        for (n, chunk) in chunks.enumerated() {
            let isLast = n == chunks.count - 1
            let input = chunk.map { c -> GitHubAPI.ReviewCommentInput in
                var start = c.startLine
                if let s = start, !isInPRDiff(path: c.path, side: c.side, line: s) { start = nil }
                return .init(path: c.path, line: c.line, side: c.side, startLine: start, body: c.body)
            }
            try await github.createReview(pr, commitId: headSha, event: isLast ? event : "COMMENT",
                                          body: isLast ? body : "", comments: input)
            for c in chunk {
                if let i = state.comments.firstIndex(where: { $0.id == c.id }) { state.comments[i].status = .posted }
            }
            persist(immediately: true)
        }
        for c in outside {
            let quoted = c.lineText.isEmpty ? "" : "\n```\n\(c.lineText)\n```\n"
            let body = "**Řádek \(c.line)** (mimo diff)\(quoted)\n\(c.body)"
            let id = try await github.createFileComment(pr, commitId: headSha, path: c.path, body: body)
            if let i = state.comments.firstIndex(where: { $0.id == c.id }) {
                state.comments[i].status = .posted
                state.comments[i].githubId = id
            }
            persist(immediately: true)
        }
        await reloadGitHubComments()
        recomputeVisible()
    }

    // MARK: - Interdiff for a comment

    func interdiff(for c: DraftComment) async -> FileDiff? {
        guard let repo, let f = fullFile(for: c.path) else { return nil }
        guard let data = try? await repo.blobDiff(c.newBlob, f.newBlob, ignoreWhitespace: false),
              var d = DiffParser.parse(data).first else { return nil }
        d.oldPath = c.path; d.newPath = c.path
        return d
    }

    // MARK: - Images

    func image(_ sha: String?) -> NSImage? {
        guard let sha, !sha.allSatisfy({ $0 == "0" }) else { return nil }
        if let img = imageCache.object(forKey: sha as NSString) { return img }
        guard !imageLoading.contains(sha), let repo else { return nil }
        imageLoading.insert(sha)
        Task {
            if let d = try? await repo.catFile(sha), let img = NSImage(data: d) {
                imageCache.setObject(img, forKey: sha as NSString)
                rowsVersion += 1
            }
        }
        return nil
    }

    // MARK: - Bulk actions

    func applyBulkComment(_ findings: [Finding], body: String) {
        let batch = UUID()
        for f in findings {
            let text = lineText(path: f.path, side: f.side, line: f.line)
            var start: Int? = nil
            var line = f.line
            if let e = f.endLine, e > f.line { start = f.line; line = e }
            state.comments.append(makeComment(path: f.path, side: f.side, line: line, startLine: start,
                                              lineText: text, body: body, batch: batch))
        }
        persist()
        recomputeVisible()
    }

    func openInEditor(path: String, line: Int) {
        let url = repo?.worktreeDir.appendingPathComponent(path)
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            NSWorkspace.shared.open(URL(string: "https://github.com/\(pr.slug)/blob/\(headSha)/\(path)#L\(line)")!)
            return
        }
        if let xed = Shell.which("xed") {
            Task { _ = try? await Shell.run(xed, ["--line", "\(line)", url.path], check: false) }
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - AI

    private func prepareAIWorkspace() async throws -> (cwd: URL, ctx: URL) {
        guard let repo else { throw GitHubError(status: 0, message: "PR není načtený") }
        let ctx = AppPaths.dir("ai", AppPaths.key(pr))
        if !aiWorkspaceReady {
            aiStatus = "Připravuji pracovní kopii PR pro Clauda (checkout head)…"
            let wt = try await worktree()
            var tsv = "status\tadditions\tdeletions\tpath\n"
            for f in fullFiles { tsv += "\(f.status.letter)\t\(f.additions)\t\(f.deletions)\t\(f.path)\n" }
            try tsv.write(to: ctx.appendingPathComponent("files.tsv"), atomically: true, encoding: .utf8)
            if !fullDiffData.isEmpty { try fullDiffData.write(to: ctx.appendingPathComponent("pr.diff")) }
            let md = """
            # \(info?.title ?? "")
            PR: \(pr.htmlURL.absoluteString)
            merge-base: \(mergeBase)
            head: \(headSha)
            base branch: \(info?.baseRef ?? "")

            \(info?.body ?? "")
            """
            try md.write(to: ctx.appendingPathComponent("context.md"), atomically: true, encoding: .utf8)
            aiWorkspaceReady = true
            return (wt, ctx)
        }
        return (repo.worktreeDir, ctx)
    }

    func askAI(_ text: String) {
        guard !aiRunning else { return }
        guard let token = Secrets.claudeToken, !token.isEmpty else {
            state.aiMessages.append(AIMessage(role: .error, text: "Chybí Claude token. Vygeneruj ho v terminálu příkazem `claude setup-token` a vlož ho v Nastavení (⌘,)."))
            return
        }
        var prompt = text
        if let sel = selectionForAI {
            prompt = "Kontext (vybraný kód z diffu):\n\(sel)\n\n\(text)"
            selectionForAI = nil
        }
        state.aiMessages.append(AIMessage(role: .user, text: prompt))
        persist()
        aiRunning = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let (cwd, ctx) = try await prepareAIWorkspace()
                aiStatus = "Claude přemýšlí…"
                var finalText = ""
                agent.run(prompt: prompt, cwd: cwd, contextDir: ctx, sessionId: state.aiSessionId, token: token) { [weak self] ev in
                    guard let self else { return }
                    switch ev {
                    case .sessionStarted(let sid):
                        self.state.aiSessionId = sid
                    case .toolUse(let t):
                        self.aiStatus = t
                        self.state.aiMessages.append(AIMessage(role: .tool, text: t))
                    case .text(let t):
                        finalText = t
                    case .done(let result, let sid, let cost):
                        if let sid { self.state.aiSessionId = sid }
                        let (clean, findings) = ClaudeAgent.extractFindings(from: result.isEmpty ? finalText : result)
                        var msg = AIMessage(role: .assistant, text: clean, findings: findings.isEmpty ? nil : findings)
                        if let cost { msg.text += String(format: "\n\n_(%.2f USD)_", cost) }
                        self.state.aiMessages.append(msg)
                        self.aiRunning = false
                        self.aiStatus = ""
                        self.persist()
                        self.openBulkReview(msg)
                    case .failed(let e):
                        self.state.aiMessages.append(AIMessage(role: .error, text: e))
                        self.aiRunning = false
                        self.aiStatus = ""
                        self.persist()
                    }
                }
            } catch {
                state.aiMessages.append(AIMessage(role: .error, text: error.localizedDescription))
                aiRunning = false
                aiStatus = ""
            }
        }
    }

    // MARK: - Bulk review of AI findings

    func openBulkReview(_ message: AIMessage) {
        guard let findings = message.findings, !findings.isEmpty else { return }
        let model = bulkReviews[message.id] ?? BulkReviewModel(findings: findings, messageId: message.id)
        bulkReviews[message.id] = model
        bulkReview = model
    }

    /// Adds one draft comment per selected finding for every group that has a comment (`only`: just that group).
    /// Returns the number of comments.
    @discardableResult
    func applyBulkReview(_ model: BulkReviewModel, only: UUID? = nil) -> Int {
        var count = 0
        for g in model.readyGroups where only == nil || g.id == only {
            let picked = model.selectedFindings(in: g)
            applyBulkComment(picked, body: g.comment.trimmingCharacters(in: .whitespacesAndNewlines))
            model.markApplied(picked)
            count += picked.count
        }
        saveBulkReview(model)
        return count
    }

    /// Stores the current groups and their comments in the chat message the findings came from.
    func saveBulkReview(_ model: BulkReviewModel) {
        guard let i = state.aiMessages.firstIndex(where: { $0.id == model.messageId }) else { return }
        let findings = model.exportFindings()
        guard state.aiMessages[i].findings != findings else { return }
        state.aiMessages[i].findings = findings
        persist()
    }

    /// Lets Claude sort the findings into groups (short separate call, no tools).
    func regroupBulkReview(_ model: BulkReviewModel) async {
        guard !model.grouping else { return }
        guard let token = Secrets.claudeToken, !token.isEmpty else {
            model.groupingError = "Chybí Claude token (Nastavení ⌘,)."
            return
        }
        model.grouping = true
        model.groupingError = nil
        model.triedAutoGrouping = true
        defer { model.grouping = false }
        let findings = model.findings
        let context = state.aiMessages.first { $0.id == model.messageId }?.text ?? ""
        do {
            model.apply(try await ClaudeAgent.groupFindings(findings, context: context, token: token), to: findings)
            saveBulkReview(model)
        } catch {
            model.groupingError = error.localizedDescription
        }
    }

    func cancelAI() {
        agent.cancel()
        aiRunning = false
        aiStatus = ""
    }

    func resetAI() {
        state.aiSessionId = nil
        state.aiMessages.append(AIMessage(role: .info, text: "— Nová konverzace —"))
        persist()
    }
}
