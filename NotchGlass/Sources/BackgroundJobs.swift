import Foundation

/// Commands `run_shell` started with background=true, and who started them.
///
/// A job's end reaches the run that started it on its own: the harness adds
/// a line to that run's next tool result (`finishedNote`). `wait_job` blocks
/// until jobs end. Before this, models polled with `sleep 90; tail log`:
/// about 1,000 s of one task on 2026-12-02 went to that.
final class BackgroundJobs: @unchecked Sendable {
    static let shared = BackgroundJobs()

    /// The harness run a tool call belongs to; set around each call.
    @TaskLocal static var owner: UUID?

    struct Job {
        let pid: Int32
        let log: URL
        let command: String
        let started: Date
        let owner: UUID?
        var exitCode: Int32?
        var ended: Date?
        var reported = false
    }

    private let lock = NSLock()
    private var jobs: [Int32: Job] = [:]
    private var activeWaits = 0

    /// True while at least one `wait_job` call is intentionally waiting for a
    /// background command to finish, so the wait UI does not flag it as stalled.
    var isWaiting: Bool {
        lock.lock(); defer { lock.unlock() }
        return activeWaits > 0
    }

    func beginWait() {
        lock.lock(); defer { lock.unlock() }
        activeWaits += 1
    }

    func endWait() {
        lock.lock(); defer { lock.unlock() }
        activeWaits = max(0, activeWaits - 1)
    }

    func register(pid: Int32, log: URL, command: String) {
        lock.lock(); defer { lock.unlock() }
        jobs[pid] = Job(pid: pid, log: log, command: command, started: Date(), owner: Self.owner)
    }

    func finish(pid: Int32, status: Int32) {
        lock.lock(); defer { lock.unlock() }
        jobs[pid]?.exitCode = status
        jobs[pid]?.ended = Date()
    }

    func job(_ pid: Int32) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[pid]
    }

    /// Ended jobs whose end the model has already read.
    func markReported(_ pids: [Int32]) {
        lock.lock(); defer { lock.unlock() }
        for pid in pids where jobs[pid]?.ended != nil { jobs[pid]?.reported = true }
    }

    /// Jobs of `owner` that are still running.
    func running(owner: UUID?) -> [Int32] {
        lock.lock(); defer { lock.unlock() }
        return jobs.values.filter { $0.owner == owner && $0.ended == nil }.map(\.pid).sorted()
    }

    /// Jobs of `owner` that ended since the last note, as one line each with
    /// the log's last lines. Marks them reported.
    func finishedNote(owner: UUID) -> String? {
        lock.lock()
        let done = jobs.values.filter { $0.owner == owner && $0.ended != nil && !$0.reported }
        for job in done { jobs[job.pid]?.reported = true }
        lock.unlock()
        guard !done.isEmpty else { return nil }
        let lines = done.sorted { $0.started < $1.started }.map { Self.summary($0) }
        return "\n\n[Background jobs that ended]\n" + lines.joined(separator: "\n\n")
    }

    static func summary(_ job: Job, lines: Int = 15) -> String {
        let seconds = Int((job.ended ?? Date()).timeIntervalSince(job.started))
        let head = job.ended == nil
            ? "pid \(job.pid) still running after \(seconds)s"
            : "pid \(job.pid) ended with exit code \(job.exitCode ?? -1) after \(seconds)s"
        return head + " (log \(job.log.path)):\n" + tail(job.log, lines: lines)
    }

    static func tail(_ url: URL, lines: Int) -> String {
        guard let data = try? Data(contentsOf: url) else { return "(no log)" }
        let text = String(decoding: data.suffix(8_000), as: UTF8.self)
        let last = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines)
        let body = last.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? "(no output)" : body
    }
}

/// Waits for background jobs to end instead of polling with `sleep`.
struct WaitJobTool: NotchTool {
    static let toolName = "wait_job"
    let name = WaitJobTool.toolName
    let description = """
    Waits until background commands end and returns each one's exit code and \
    the end of its log. Without pids it waits for every job this run started \
    with run_shell background=true. Also takes the pid of any other process. \
    Use it instead of sleep to wait for a job; a job that ends while you do \
    other work is reported in your next tool result anyway.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "pids": ["type": "array", "items": ["type": "integer"], "description": "Process ids to wait for."],
            "timeout_seconds": ["type": "integer", "minimum": 1, "maximum": 600,
                                "description": "Longest wait. Default 300."],
        ],
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        let jobs = BackgroundJobs.shared
        var pids = ((input["pids"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.int32Value }
        if pids.isEmpty { pids = jobs.running(owner: BackgroundJobs.owner) }
        guard !pids.isEmpty else { return "No background job of this run is running." }
        let timeout = min(max((input["timeout_seconds"] as? NSNumber)?.doubleValue ?? 300, 1), 600)
        let deadline = Date().addingTimeInterval(timeout)
        func alive(_ pid: Int32) -> Bool {
            if let job = jobs.job(pid) { return job.ended == nil }
            return kill(pid, 0) == 0 || errno == EPERM
        }
        jobs.beginWait()
        defer { jobs.endWait() }
        while pids.contains(where: alive), Date() < deadline {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        jobs.markReported(pids)
        return pids.map { pid -> String in
            if let job = jobs.job(pid) { return BackgroundJobs.summary(job, lines: 30) }
            return alive(pid) ? "pid \(pid) still running after \(Int(timeout))s" : "pid \(pid) has ended"
        }.joined(separator: "\n\n")
    }
}
