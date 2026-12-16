import Foundation

/// Keeps a long run of requests within GitHub's limits (80 writes a minute, 500 an hour, less for some endpoints) and
/// repeats what GitHub turned down or did not manage to answer.
@MainActor
final class GitHubPacer {
    enum WaitReason { case rateLimit, noAnswer }
    /// Replaced in tests, so they don't really wait.
    struct Clock {
        var now: () -> Date = { Date() }
        var sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    }

    static let hourlyWrites = 450
    static let maxWaits = 6
    static let maxUnanswered = 4
    static let initialPause: TimeInterval = 1.2

    /// Called with the end of a longer wait, and with nil when it is over.
    var onWait: (Date?, WaitReason) -> Void = { _, _ in }
    private let clock: Clock
    private var writes: [Date] = []
    private var pause = initialPause

    init(clock: Clock = Clock()) { self.clock = clock }

    /// GitHub cuts requests off after 10 seconds (502 “Server Error”). The request may have been carried out all the same.
    nonisolated static func isNoAnswer(_ error: Error) -> Bool {
        if let e = error as? GitHubError { return [500, 502, 503, 504].contains(e.status) }
        if let e = error as? URLError { return [.timedOut, .networkConnectionLost].contains(e.code) }
        return false
    }

    /// Runs one write: spaced from the previous ones, and repeated after a wait when GitHub says it is too much.
    @discardableResult
    func write<T>(_ request: () async throws -> T) async throws -> T {
        try await retrying {
            let now = clock.now()
            writes.removeAll { now.timeIntervalSince($0) >= 3600 }
            if writes.count >= Self.hourlyWrites {
                try await wait(3600 - now.timeIntervalSince(writes[0]), .rateLimit)
            } else if let last = writes.last, now.timeIntervalSince(last) < pause {
                try await clock.sleep(pause - now.timeIntervalSince(last))
            }
            try Task.checkCancellation()
            writes.append(clock.now())
            return try await request()
        }
    }

    /// A write that is repeated when GitHub did not answer, unless `arrived` finds that it was carried out.
    func writeOnce<T>(_ request: () async throws -> T, arrived: () async throws -> Bool) async throws -> T? {
        var attempt = 0
        while true {
            do { return try await write(request) } catch where Self.isNoAnswer(error) {
                attempt += 1
                guard attempt < Self.maxUnanswered else { throw error }
                try await wait(10 * pow(2, Double(attempt - 1)), .noAnswer)
                if try await arrived() { return nil }
            }
        }
    }

    /// Reading is safe to repeat right away when GitHub did not answer.
    func read<T>(_ request: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do { return try await retrying(request) } catch where Self.isNoAnswer(error) {
                attempt += 1
                guard attempt < Self.maxUnanswered else { throw error }
                try await clock.sleep(5 * Double(attempt))
            }
        }
    }

    func wait(_ seconds: TimeInterval, _ reason: WaitReason) async throws {
        onWait(clock.now().addingTimeInterval(seconds), reason)
        defer { onWait(nil, reason) }
        try await clock.sleep(seconds)
    }

    /// Repeats a request GitHub turned down as one too many, after the wait it asks for.
    private func retrying<T>(_ request: () async throws -> T) async throws -> T {
        var waits = 0
        while true {
            try Task.checkCancellation()
            do { return try await request() } catch let e as GitHubError where e.isRateLimit {
                waits += 1
                guard waits <= Self.maxWaits else { throw e }
                pause = min(pause * 2, 10)
                // At least a minute when GitHub does not say, then longer and longer.
                try await wait(max(e.retryAfter ?? 0, 60 * pow(2, Double(waits - 1))) + 1, .rateLimit)
            }
        }
    }
}
