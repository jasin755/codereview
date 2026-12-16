import Foundation

/// Reviews that stay in memory after going back to the list, so returning to them is instant and what runs in them
/// (the assistant's answer, sending) goes on. A review is never open twice: two copies would overwrite each other's progress.
@MainActor
final class OpenReviews {
    static let shared = OpenReviews()
    /// Large PRs take hundreds of megabytes, so only the last few are kept.
    static let kept = 3

    /// Most recently opened first.
    private var kept: [ReviewSession] = []
    /// Every session that still exists, e.g. in another window.
    private let living = NSMapTable<NSString, ReviewSession>.strongToWeakObjects()

    private static func key(_ ref: PRRef) -> NSString { ref.id.lowercased() as NSString }

    func session(for ref: PRRef) -> ReviewSession? { living.object(forKey: Self.key(ref)) }

    /// - Returns: the session and whether it is new (nothing is loaded yet).
    func open(_ ref: PRRef) -> (session: ReviewSession, isNew: Bool) {
        let existing = session(for: ref)
        let s = existing ?? ReviewSession(pr: ref)
        if existing == nil { living.setObject(s, forKey: Self.key(ref)) }
        kept.removeAll { $0 === s }
        kept.insert(s, at: 0)
        // Work in progress holds on to its session; it is let go when something else is opened after it has finished.
        kept = kept.enumerated().filter { $0.offset < Self.kept || $0.element.isWorking }.map(\.element)
        return (s, existing == nil)
    }
}
