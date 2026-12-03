import Foundation

/// One request gate per provider, shared by every round that calls it: the main
/// thread, background tasks, report distills and the channel first line.
///
/// A 429 closes the gate for a window. Every request to that provider waits at
/// `admit()` until the window opens, so a round that is rate limited does not
/// keep three other rounds sending into the same limit. On 2026-12-02 the main
/// thread and three tasks shared GLM Coding Plan; each retried twice within two
/// seconds, every one of them failed, and the user saw the 429 text four times.
final class ModelGateway: @unchecked Sendable {
    private static let registryLock = NSLock()
    private static var gates: [String: ModelGateway] = [:]

    /// The gate for a provider, keyed by its display name (the name the
    /// services already carry in their errors).
    static func shared(_ provider: String) -> ModelGateway {
        registryLock.lock(); defer { registryLock.unlock() }
        if let gate = gates[provider] { return gate }
        let gate = ModelGateway(provider: provider)
        gates[provider] = gate
        return gate
    }

    /// The latest time any provider's gate opens, when one is closed.
    static var latestClosedUntil: Date? {
        registryLock.lock()
        let all = Array(gates.values)
        registryLock.unlock()
        return all.compactMap(\.closedUntil).max()
    }

    /// Bound around a short side request (the channel first line): sent with
    /// reasoning off and a small output cap, and never queued behind a
    /// closed gate.
    @TaskLocal static var quick = false

    /// Longest time one request waits at the gate in total before its 429 is
    /// surfaced.
    static let maxWait: TimeInterval = 300

    /// The wait after the Nth 429 in a row when the provider sends no
    /// `Retry-After`. Reset by any successful response.
    private static let windows: [TimeInterval] = [5, 15, 30, 60]

    let provider: String
    private let lock = NSLock()
    private var blockedUntil: Date?
    private var strikes = 0

    private init(provider: String) { self.provider = provider }

    /// When the gate is closed, the time it opens.
    var closedUntil: Date? {
        lock.lock(); defer { lock.unlock() }
        guard let until = blockedUntil, until > Date() else { return nil }
        return until
    }

    /// Wait until the gate is open. Throws `CancellationError` if the round is
    /// cancelled while waiting.
    func admit() async throws {
        if Self.quick, closedUntil != nil { throw CancellationError() }
        while let until = closedUntil {
            let secs = min(1, max(0.05, until.timeIntervalSinceNow))
            try await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
        }
    }

    /// A response came back that was not a 429.
    func succeeded() {
        lock.lock(); defer { lock.unlock() }
        strikes = 0
    }

    /// The provider answered 429: close the gate. Returns how long it stays
    /// closed from now.
    @discardableResult
    func block(retryAfter: TimeInterval?) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        strikes += 1
        let secs = retryAfter ?? Self.windows[min(strikes, Self.windows.count) - 1]
        let until = Date().addingTimeInterval(secs)
        if blockedUntil.map({ $0 < until }) ?? true { blockedUntil = until }
        return max(0, (blockedUntil ?? until).timeIntervalSinceNow)
    }

    /// For a request's catch block: when `error` is a 429 and the request has
    /// waited less than `maxWait` in total, close the gate, add the wait to
    /// `waited`, and return true so the caller sends the request again (its
    /// next `admit()` waits out the window). Otherwise false.
    static func absorbRateLimit(_ error: Error, provider: String,
                                waited: inout TimeInterval) -> Bool {
        guard case .http(_, 429, _, let retryAfter)? = error as? OpenAICompatAIService.ServiceError
        else { return false }
        guard waited < maxWait else { return false }
        waited += shared(provider).block(retryAfter: retryAfter)
        return true
    }

    /// Whether an error is a provider's rate limit (HTTP 429).
    static func isRateLimit(_ error: Error) -> Bool {
        if case .http(_, 429, _, _)? = error as? OpenAICompatAIService.ServiceError { return true }
        return false
    }
}
