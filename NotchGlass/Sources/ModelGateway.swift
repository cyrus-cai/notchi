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

    /// The gate for the gateway's limit on unbilled background work. That
    /// limit counts only titles, suggestions, naming and memory, so it holds
    /// back only those and never a question the user is waiting on.
    private static let backgroundWork = ModelGateway(provider: "Notchi background")

    private static var isBackgroundWork: Bool {
        [NoNoRequestContext.title, NoNoRequestContext.suggest,
         NoNoRequestContext.naming, NoNoRequestContext.memory]
            .contains(NoNoRequestContext.current?.surface)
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
    /// After a 429 the gate reopens to one request at a time: the first one
    /// admitted goes alone and the rest wait for its answer. On 2026-12-12 at
    /// 22:14 the main thread's reply and a task it had just started both went
    /// out each time the window ended, both got 429 again, and the reply took
    /// 88 seconds over 4 attempts.
    private var probeSince: Date?
    /// How long a request admitted alone holds the others back with no answer
    /// (a dropped connection reports neither success nor 429).
    private static let probeLease: TimeInterval = 30
    /// Foreground requests waiting at the gate. While one waits, a background
    /// request does not take the single place.
    private var foregroundWaiting = 0

    private init(provider: String) { self.provider = provider }

    /// A round the user is waiting on: a question typed in the panel, a
    /// shortcut, a detached window or a channel message, and not a side
    /// request made inside it (`RequestAudit.purpose`, e.g. reply-check).
    static var isForeground: Bool {
        guard RequestAudit.purpose == nil,
              let surface = NoNoRequestContext.current?.surface else { return false }
        return [NoNoRequestContext.ask, NoNoRequestContext.shortcut, NoNoRequestContext.forceTouch,
                NoNoRequestContext.window, NoNoRequestContext.telegram, NoNoRequestContext.signal]
            .contains(surface)
    }

    /// When the gate is closed, the time it opens.
    var closedUntil: Date? {
        lock.lock(); defer { lock.unlock() }
        guard let until = blockedUntil, until > Date() else { return nil }
        return until
    }

    /// Wait until the gate is open. Throws `CancellationError` if the round is
    /// cancelled while waiting.
    func admit() async throws {
        if Self.isBackgroundWork, self !== Self.backgroundWork {
            try await Self.backgroundWork.admit()
        }
        let foreground = Self.isForeground
        if foreground { countForeground(1) }
        defer { if foreground { countForeground(-1) } }
        while true {
            switch take(foreground: foreground) {
            case .go: return
            case .refuse: throw CancellationError()
            case .wait(let secs): try await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            }
        }
    }

    private enum Admission { case go, refuse, wait(TimeInterval) }

    private func countForeground(_ delta: Int) {
        lock.lock(); defer { lock.unlock() }
        foregroundWaiting += delta
    }

    /// One look at the gate. A quick request is refused wherever another
    /// request would wait.
    private func take(foreground: Bool) -> Admission {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        if let until = blockedUntil, until > now {
            return Self.quick ? .refuse : .wait(min(1, max(0.05, until.timeIntervalSince(now))))
        }
        guard strikes > 0 else { return .go }
        if let since = probeSince, now.timeIntervalSince(since) < Self.probeLease {
            return Self.quick ? .refuse : .wait(0.25)
        }
        if !foreground, foregroundWaiting > 0 { return Self.quick ? .refuse : .wait(0.25) }
        probeSince = now
        return .go
    }

    /// A response came back that was not a 429.
    func succeeded() {
        if Self.isBackgroundWork, self !== Self.backgroundWork { Self.backgroundWork.succeeded() }
        lock.lock(); defer { lock.unlock() }
        strikes = 0
        probeSince = nil
    }

    /// The provider answered 429: close the gate. Returns how long it stays
    /// closed from now.
    @discardableResult
    func block(retryAfter: TimeInterval?) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        strikes += 1
        probeSince = nil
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
        guard case .http(_, 429, let body, let retryAfter)? = error as? OpenAICompatAIService.ServiceError
        else { return false }
        var gate = shared(provider)
        if isBackgroundWork {
            // Today's allowance is used up. Waiting minutes does not bring it back.
            if body.contains("\"daily_limit\"") { return false }
            if body.contains("\"rate_limited\"") { gate = backgroundWork }
        }
        guard waited < maxWait else { return false }
        waited += gate.block(retryAfter: retryAfter)
        return true
    }
}
