import Darwin
import Foundation

/// Commands `run_shell` started with background=true, and who started them.
///
/// A job's end reaches the run that started it on its own: the harness adds
/// a line to that run's next tool result (`finishedNote`). `wait_job` blocks
/// until jobs end. Before this, models polled with `sleep 90; tail log`:
/// about 1,000 s of one task on 2026-12-02 went to that.
///
/// A job on this Mac that ends after its run did, or that Notchi finds gone at
/// the next launch, is told in the conversation it was started from
/// (`Report`, `NotchModel.postJobReports`). Until then it is on disk (`file`).
final class BackgroundJobs: @unchecked Sendable {
    static let shared = BackgroundJobs()

    /// The harness run a tool call belongs to; set around each call.
    @TaskLocal static var owner: UUID?
    /// The conversation that run answers in.
    @TaskLocal static var thread: UUID?

    struct Job {
        let pid: Int32
        let log: URL
        let command: String
        let started: Date
        let owner: UUID?
        var exitCode: Int32?
        var ended: Date?
        var reported = false
        var thread: UUID? = nil
        /// When the process started, so that another one given the same pid
        /// later is not taken for it.
        var born: UInt64 = 0
        /// It listens on a port: a server. Its end at a quit is not news.
        var serves = false
        /// Ended while Notchi was not running, so its exit code is not known.
        var lost = false
        /// Handed to the conversation, not yet written there.
        var handed = false

        /// Someone stopped it with a signal.
        var wasStopped: Bool {
            guard let exitCode else { return false }
            return [128 + SIGHUP, 128 + SIGINT, 128 + SIGKILL, 128 + SIGTERM].contains(exitCode)
        }
    }

    /// The end of a job, for the conversation it was started from.
    struct Report: Sendable {
        let pid: Int32
        let born: UInt64
        let thread: UUID
        let command: String
        let seconds: Int
        let exitCode: Int32?
        let lost: Bool
        /// The end of its output, when it failed.
        let reason: String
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
        jobs[pid] = Job(pid: pid, log: log, command: command, started: Date(), owner: Self.owner,
                        thread: Self.thread, born: Self.born(pid) ?? 0)
        saveLocked()
        if Self.thread != nil { watchPortsLocked() }
    }

    /// `status`: the exit code; 128 and the signal's number when a signal
    /// ended it, as a shell gives it. Nil when it is not known.
    func finish(pid: Int32, status: Int32?) {
        lock.lock(); defer { lock.unlock() }
        guard jobs[pid] != nil, jobs[pid]?.ended == nil else { return }
        jobs[pid]?.exitCode = status
        jobs[pid]?.ended = Date()
        saveLocked()
        handOverSoon()
    }

    func job(_ pid: Int32) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[pid]
    }

    /// Ended jobs whose end the model has already read.
    func markReported(_ pids: [Int32]) {
        lock.lock(); defer { lock.unlock() }
        for pid in pids where jobs[pid]?.ended != nil && jobs[pid]?.reported == false {
            jobs[pid]?.reported = true
            if let owner = Self.owner { justRead[owner, default: []].insert(pid) }
        }
        saveLocked()
    }

    // MARK: After the run

    /// Runs whose model is still at work: they read a job's end themselves.
    private var activeRuns: Set<UUID> = []
    /// Ends a run got with its latest tool results. When the run is stopped
    /// before its next step, nobody has read them.
    private var justRead: [UUID: Set<Int32>] = [:]
    /// Writes ended jobs into their conversations. Set by `NotchModel`.
    var deliver: (@MainActor ([Report]) -> Void)?

    func runBegan(_ owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        activeRuns.insert(owner)
    }

    /// A new step: the model has read what came with the one before.
    func stepBegan(_ owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        justRead[owner] = nil
    }

    func runEnded(_ owner: UUID, finished: Bool) {
        lock.lock(); defer { lock.unlock() }
        activeRuns.remove(owner)
        let unread = justRead.removeValue(forKey: owner) ?? []
        if !finished {
            for pid in unread { jobs[pid]?.reported = false }
            if !unread.isEmpty { saveLocked() }
        }
        if jobs.values.contains(where: { $0.owner == owner && $0.ended != nil && !$0.reported }) { handOverSoon() }
    }

    /// A little later, so that the answer is in its conversation first.
    private func handOverSoon() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.handOver() }
    }

    private func handOver() {
        lock.lock()
        var reports: [Report] = []
        for job in jobs.values.sorted(by: { $0.started < $1.started }) {
            guard let thread = job.thread, let ended = job.ended, !job.reported, !job.handed,
                  !(job.owner.map(activeRuns.contains) ?? false) else { continue }
            if job.wasStopped {
                jobs[job.pid]?.reported = true
                continue
            }
            guard deliver != nil else { continue }
            jobs[job.pid]?.handed = true
            let failed = (job.exitCode ?? 0) != 0
            reports.append(Report(pid: job.pid, born: job.born, thread: thread, command: Self.label(job.command),
                                  seconds: Int(ended.timeIntervalSince(job.started)), exitCode: job.exitCode,
                                  lost: job.lost, reason: failed ? Self.reason(job.log) : ""))
        }
        saveLocked()
        let deliver = deliver
        lock.unlock()
        guard !reports.isEmpty, let deliver else { return }
        Task { @MainActor in deliver(reports) }
    }

    /// Whether the end is still untold; from here on it counts as told.
    func take(_ report: Report) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[report.pid], job.born == report.born, !job.reported else { return false }
        jobs[report.pid]?.reported = true
        saveLocked()
        return true
    }

    /// The command as the conversation names it: one line, short, no keys.
    static func label(_ command: String) -> String {
        let line = command.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? command
        let safe = CloudMachineTool.maskedSecrets(line).text.replacingOccurrences(of: "`", with: "'")
        return safe.count > 80 ? safe.prefix(80) + "…" : safe
    }

    /// The last lines a failed command printed.
    private static func reason(_ log: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 8_000 ? size - 8_000 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("[exit code:") }
            .suffix(3)
            .map { $0.count > 200 ? $0.prefix(200) + "…" : $0 }
        return CloudMachineTool.maskedSecrets(lines.joined(separator: "\n")).text
            .replacingOccurrences(of: "```", with: String(repeating: "'", count: 3))
    }

    /// Jobs of conversation `thread`: running, or ended in the last day.
    func recent(thread: UUID) -> [Job] {
        lock.lock(); defer { lock.unlock() }
        return jobs.values.filter {
            $0.thread == thread && ($0.ended.map { $0.timeIntervalSinceNow > -86_400 } ?? true)
        }.sorted { $0.started < $1.started }.suffix(6)
    }

    /// The conversation's earlier jobs, for a new question in it.
    func note(thread: UUID) -> String {
        let jobs = recent(thread: thread)
        guard !jobs.isEmpty else { return "" }
        let lines = jobs.map { job -> String in
            let seconds = Int((job.ended ?? Date()).timeIntervalSince(job.started))
            let state = job.ended == nil ? "running for \(seconds)s"
                : job.lost ? "ended while Notchi was not running, exit code unknown"
                : "ended with exit code \(job.exitCode.map(String.init) ?? "unknown") after \(seconds)s"
            return "- pid \(job.pid) | \(Self.label(job.command)) | \(state) | log \(job.log.path)"
        }
        return "\n\n[Background commands started earlier in this conversation. When the user asks whether one is "
            + "done, these are what they mean: answer from this list, or read the log. wait_job with the pid waits "
            + "for one that is running.\n" + lines.joined(separator: "\n") + "]"
    }

    // MARK: On disk

    private struct Saved: Codable {
        var pid: Int32
        var born: UInt64
        var log: String
        var command: String
        var started: Date
        var thread: UUID
        var serves: Bool
        var ended: Date?
        var exitCode: Int32?
        var lost: Bool
    }

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notch/background-jobs.json")
    }
    private let disk = DispatchQueue(label: "notchi.background-jobs")
    private var onDisk = 0
    private var restored = false

    /// Jobs whose end nobody has been told yet.
    private func saveLocked() {
        let saved = jobs.values.compactMap { job -> Saved? in
            guard let thread = job.thread, !job.reported else { return nil }
            return Saved(pid: job.pid, born: job.born, log: job.log.path, command: String(job.command.prefix(4_000)),
                         started: job.started, thread: thread, serves: job.serves, ended: job.ended,
                         exitCode: job.exitCode, lost: job.lost)
        }
        guard !saved.isEmpty || onDisk > 0 else { return }
        onDisk = saved.count
        disk.async {
            let file = Self.file
            guard !saved.isEmpty else { try? FileManager.default.removeItem(at: file); return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(saved) else { return }
            try? data.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    /// At launch, once the conversations are read: jobs that outlived the last
    /// run of the app are watched again, and those that did not are told.
    func restore() {
        lock.lock(); defer { lock.unlock() }
        guard !restored else { return }
        restored = true
        guard let data = try? Data(contentsOf: Self.file),
              let saved = try? JSONDecoder().decode([Saved].self, from: data) else { return }
        onDisk = saved.count
        for one in saved where jobs[one.pid] == nil {
            var job = Job(pid: one.pid, log: URL(fileURLWithPath: one.log), command: one.command, started: one.started,
                          owner: nil, exitCode: one.exitCode, ended: one.ended, thread: one.thread, born: one.born,
                          serves: one.serves, lost: one.lost)
            if job.ended == nil {
                if one.born != 0, Self.born(one.pid) == one.born {
                    jobs[one.pid] = job
                    watchExit(one.pid)
                    continue
                }
                // Nobody waits for a server to finish.
                if one.serves { continue }
                job.ended = Date()
                job.lost = true
            }
            jobs[one.pid] = job
        }
        saveLocked()
        watchPortsLocked()
        handOverSoon()
    }

    /// The process's start time in microseconds; nil when there is none.
    private static func born(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    /// Waits for a process this run of the app did not start.
    private func watchExit(_ pid: Int32) {
        Thread.detachNewThread { [weak self] in
            let queue = kqueue()
            defer { close(queue) }
            var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                                fflags: UInt32(NOTE_EXIT) | UInt32(NOTE_EXITSTATUS), data: 0, udata: nil)
            var event = kevent()
            var got = kevent(queue, &change, 1, &event, 1, nil)
            while got < 0, errno == EINTR { got = kevent(queue, nil, 0, &event, 1, nil) }
            let known = got == 1 && event.flags & UInt16(EV_ERROR) == 0
            let signal = Int32(event.data & 0x7f)
            self?.finish(pid: pid, status: !known ? nil : signal != 0 ? 128 + signal : Int32((event.data >> 8) & 0xff))
        }
    }

    private var watchingPorts = false

    /// Looks, while commands run, which of them listen on a port.
    private func watchPortsLocked() {
        guard !watchingPorts else { return }
        watchingPorts = true
        Task.detached(priority: .utility) { [weak self] in
            var wait: UInt64 = 10
            while true {
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                wait = 60
                guard let self, self.lookAtPorts() else { return }
            }
        }
    }

    /// False when there is nothing left to look at.
    @discardableResult
    func lookAtPorts() -> Bool {
        lock.lock()
        // Each command leads a process group of its own.
        let pids = jobs.values.filter { $0.thread != nil && $0.ended == nil && !$0.serves }.map(\.pid)
        if pids.isEmpty { watchingPorts = false }
        lock.unlock()
        guard !pids.isEmpty else { return false }
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-a", "-g", pids.map(String.init).joined(separator: ","),
                          "-iTCP", "-sTCP:LISTEN", "-Fg"]
        let out = Pipe()
        lsof.standardOutput = out
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return true }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        lsof.waitUntilExit()
        let groups = Set(text.split(separator: "\n").filter { $0.hasPrefix("g") }.compactMap { Int32($0.dropFirst()) })
        lock.lock(); defer { lock.unlock() }
        for pid in groups { jobs[pid]?.serves = true }
        if !groups.isEmpty { saveLocked() }
        return true
    }

    #if DEBUG
    /// `FeatureSelfCheck`: as after a quit. Processes go on.
    func checkForget() {
        disk.sync {}
        lock.lock(); defer { lock.unlock() }
        jobs = [:]; activeRuns = []; justRead = [:]; onDisk = 0; restored = false
    }
    func checkSave() { disk.sync {} }
    #endif

    /// Jobs of `owner` that are still running.
    func running(owner: UUID?) -> [Int32] {
        lock.lock(); defer { lock.unlock() }
        return jobs.values.filter { $0.owner == owner && $0.ended == nil }.map(\.pid).sorted()
    }

    // MARK: Cloud machine jobs

    /// A job `cloud_machine` started with background=true. Its pid is a
    /// process on the cloud machine, not on this Mac, so it is kept apart from
    /// `jobs`: on 2026-12-06 `wait_job` checked cloud pids with `kill` on the
    /// Mac, answered "has ended" at once for jobs still running, and the round
    /// read empty logs and started the same script again, 35 times in 30 minutes.
    struct CloudJob {
        let pid: Int32
        let log: String
        let command: String
        let started: Date
        let owner: UUID?
        var exitCode: Int32?
        var ended: Date?
        var tail: String = ""
    }

    private var cloudJobs: [Int32: CloudJob] = [:]

    func registerCloud(pid: Int32, log: String, command: String) {
        lock.lock(); defer { lock.unlock() }
        cloudJobs[pid] = CloudJob(pid: pid, log: log, command: command, started: Date(), owner: Self.owner)
    }

    func cloudJob(_ pid: Int32) -> CloudJob? {
        lock.lock(); defer { lock.unlock() }
        return cloudJobs[pid]
    }

    func finishCloud(pid: Int32, exitCode: Int32?, tail: String) {
        lock.lock(); defer { lock.unlock() }
        guard var job = cloudJobs[pid] else { return }
        job.exitCode = exitCode
        job.ended = job.ended ?? Date()
        job.tail = tail
        cloudJobs[pid] = job
    }

    func updateCloudTail(pid: Int32, tail: String) {
        lock.lock(); defer { lock.unlock() }
        cloudJobs[pid]?.tail = tail
    }

    /// Cloud jobs of `owner` that have not been seen to end.
    func runningCloud(owner: UUID?) -> [Int32] {
        lock.lock(); defer { lock.unlock() }
        return cloudJobs.values.filter { $0.owner == owner && $0.ended == nil }.map(\.pid).sorted()
    }

    static func summary(_ job: CloudJob) -> String {
        let seconds = Int((job.ended ?? Date()).timeIntervalSince(job.started))
        let head = job.ended == nil
            ? "cloud machine pid \(job.pid) still running after \(seconds)s"
            : "cloud machine pid \(job.pid) ended with exit code \(job.exitCode.map(String.init) ?? "unknown") after \(seconds)s"
        let body = job.tail.trimmingCharacters(in: .whitespacesAndNewlines)
        return head + " (log \(job.log) on the cloud machine):\n" + (body.isEmpty ? "(no output yet)" : body)
    }

    /// Jobs of `owner` that ended since the last note, as one line each with
    /// the log's last lines. Marks them reported.
    func finishedNote(owner: UUID) -> String? {
        lock.lock()
        let done = jobs.values.filter { $0.owner == owner && $0.ended != nil && !$0.reported }
        for job in done { jobs[job.pid]?.reported = true }
        // `wait_job` of this same step has added its own.
        if !done.isEmpty {
            justRead[owner, default: []].formUnion(done.map(\.pid))
            saveLocked()
        }
        lock.unlock()
        guard !done.isEmpty else { return nil }
        let lines = done.sorted { $0.started < $1.started }.map { Self.summary($0) }
        return "\n\n[Background jobs that ended]\n" + lines.joined(separator: "\n\n")
    }

    static func summary(_ job: Job, lines: Int = 15) -> String {
        let seconds = Int((job.ended ?? Date()).timeIntervalSince(job.started))
        let head = job.ended == nil
            ? "pid \(job.pid) still running after \(seconds)s"
            : "pid \(job.pid) ended with exit code \(job.exitCode.map(String.init) ?? "unknown") after \(seconds)s"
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
    with run_shell background=true or cloud_machine background=true, or, when it \
    started none, for the run_shell ones started earlier in this conversation. Takes the \
    pid that either one returned, or the pid of any other process on this Mac. \
    Use it instead of sleep to wait for a job; a job on this Mac that ends while \
    you do other work is reported in your next tool result anyway.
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
        var pids = ((input["pids"] as? [Any]) ?? []).compactMap {
            ($0 as? NSNumber)?.int32Value ?? ($0 as? String).flatMap { Int32($0) }
        }
        if pids.isEmpty {
            pids = jobs.running(owner: BackgroundJobs.owner) + jobs.runningCloud(owner: BackgroundJobs.owner)
        }
        // A question about a command an earlier answer started.
        if pids.isEmpty, let thread = BackgroundJobs.thread {
            let earlier = jobs.recent(thread: thread)
            let running = earlier.filter { $0.ended == nil }
            pids = (running.isEmpty ? earlier : running).map(\.pid)
        }
        guard !pids.isEmpty else { return "No background job of this conversation is running." }
        let timeout = min(max((input["timeout_seconds"] as? NSNumber)?.doubleValue ?? 300, 1), 600)
        let deadline = Date().addingTimeInterval(timeout)
        // A pid `cloud_machine` started is a process on the cloud machine; it is
        // looked up there, never with `kill` on this Mac.
        let cloud = pids.filter { jobs.job($0) == nil && jobs.cloudJob($0) != nil }
        let local = pids.filter { !cloud.contains($0) }
        let unknown = Set(local.filter { jobs.job($0) == nil && !(kill($0, 0) == 0 || errno == EPERM) })
        func alive(_ pid: Int32) -> Bool {
            if let job = jobs.job(pid) { return job.ended == nil }
            if unknown.contains(pid) { return false }
            return kill(pid, 0) == 0 || errno == EPERM
        }
        func cloudRunning() -> [Int32] { cloud.filter { jobs.cloudJob($0)?.ended == nil } }
        jobs.beginWait()
        defer { jobs.endWait() }
        var nextCloudPoll = Date()
        while Date() < deadline {
            if !cloudRunning().isEmpty, Date() >= nextCloudPoll {
                await CloudMachineTool.pollJobs(cloudRunning())
                nextCloudPoll = Date().addingTimeInterval(3)
            }
            if !local.contains(where: alive) && cloudRunning().isEmpty { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        if !cloudRunning().isEmpty { await CloudMachineTool.pollJobs(cloudRunning()) }
        jobs.markReported(local)
        return pids.map { pid -> String in
            if let job = jobs.cloudJob(pid), cloud.contains(pid) { return BackgroundJobs.summary(job) }
            if let job = jobs.job(pid) { return BackgroundJobs.summary(job, lines: 30) }
            if unknown.contains(pid) {
                return "pid \(pid) is not a process on this Mac and not a job this run started with "
                    + "cloud_machine background=true, so there is nothing to wait for. A process on the cloud "
                    + "machine that was started another way: check it there with action=shell (kill -0 \(pid))."
            }
            return alive(pid) ? "pid \(pid) still running after \(Int(timeout))s" : "pid \(pid) has ended"
        }.joined(separator: "\n\n")
    }
}
