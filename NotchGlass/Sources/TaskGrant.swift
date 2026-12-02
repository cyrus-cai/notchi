import CryptoKit
import Foundation

/// A kind of data a background task can send from this Mac.
enum EgressKind: String, CaseIterable, Codable, Sendable {
    /// Copy a file or folder from this Mac to the cloud machine.
    case uploadFiles = "upload_files"
    /// Write this task's own record to the cloud machine (`export_thread`).
    case exportThread = "export_thread"
    /// Give a cloud machine port a public URL.
    case publishPort = "publish_port"

    /// The line the task and the main conversation read for this kind.
    var summary: String {
        switch self {
        case .uploadFiles: return "upload_files: copy files or folders from this Mac to the cloud machine"
        case .exportThread: return "export_thread: write this task's own record to the cloud machine"
        case .publishPort: return "publish_port: give a cloud machine port a public URL"
        }
    }
}

/// What a background task may send from this Mac, set when the main
/// conversation starts it, and the user's words that started it.
///
/// The user approves a task once, by asking for it. While it runs nobody
/// watches, so a page it reads can tell it to send something. Code checks
/// every send against this grant: a kind the grant does not name is refused,
/// and nothing the task reads can add one.
struct TaskGrant: Codable, Sendable {
    var allow: [EgressKind]
    /// The user's message the task was started from, word for word.
    let userWords: String
    let grantedAt: Date
}

/// The grants of background tasks, by sub-thread id, in
/// Application Support/Notchi/task-grants.json so a task resumed after a
/// restart keeps its grant.
final class TaskGrantStore: @unchecked Sendable {
    static let shared = TaskGrantStore()

    private let lock = NSLock()
    private var grants: [UUID: TaskGrant] = [:]
    private let fileURL: URL? = {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let app = dir.appendingPathComponent("Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        return app.appendingPathComponent("task-grants.json")
    }()

    private init() {
        if let url = fileURL, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([String: TaskGrant].self, from: data) {
            for (key, grant) in saved { if let id = UUID(uuidString: key) { grants[id] = grant } }
        }
    }

    func grant(for thread: UUID) -> TaskGrant? {
        lock.lock(); defer { lock.unlock() }
        return grants[thread]
    }

    /// Set the grant of a new task, or add kinds to an existing one. The
    /// user's words stay the ones the task was first started from.
    func set(thread: UUID, allow: [EgressKind], userWords: String) {
        lock.lock()
        if var grant = grants[thread] {
            for kind in allow where !grant.allow.contains(kind) { grant.allow.append(kind) }
            grants[thread] = grant
        } else {
            grants[thread] = TaskGrant(allow: allow, userWords: userWords, grantedAt: Date())
        }
        let snapshot = Dictionary(uniqueKeysWithValues: grants.map { ($0.key.uuidString, $0.value) })
        lock.unlock()
        guard let url = fileURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Which round a tool runs in, for the egress check.
struct EgressContext: Sendable {
    let threadID: UUID
    /// A round nobody is watching (a task, a loop, any round not answering a
    /// line the user just entered). Only these are held to the grant: in the
    /// others the user's own message is the approval.
    let unattended: Bool
}

/// The one check every send from this Mac goes through, and its log.
///
/// No card: the user approved the task when they asked for it. A task's
/// send is allowed when its grant names the kind and refused otherwise. Every
/// send is written to Application Support/Notchi/egress.jsonl, and a task's
/// send posts a quiet notification naming what left and where it went.
enum EgressGate {
    /// Nil when the send may go ahead; otherwise the refusal the model reads.
    static func refusal(_ kind: EgressKind, context: EgressContext?) -> String? {
        guard let context, context.unattended else { return nil }
        if TaskGrantStore.shared.grant(for: context.threadID)?.allow.contains(kind) == true { return nil }
        return "Refused: this task was not started with \(kind.rawValue) in its grant, so it cannot "
            + "send that from this Mac. Do not try another way to send it. Say in your report "
            + "what you needed to send and why, so the user can start a task that allows it."
    }

    /// Record a send that went ahead.
    /// `what` says in a few words what the sent data holds, `removed` what was
    /// cut from it first, `purpose` why it was sent. They go into the line the
    /// user reads in the main thread.
    static func record(_ kind: EgressKind, context: EgressContext?, source: String,
                       destination: String, bytes: Int? = nil, sha256: String? = nil,
                       what: String? = nil, removed: String? = nil, purpose: String? = nil) {
        var line: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "kind": kind.rawValue,
            "source": source,
            "destination": destination,
        ]
        if let context {
            line["thread"] = context.threadID.uuidString
            line["unattended"] = context.unattended
        }
        if let bytes { line["bytes"] = bytes }
        if let purpose { line["purpose"] = purpose }
        if let sha256 { line["sha256"] = sha256 }
        if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) {
            append(data)
        }
        guard let context, context.unattended else { return }
        let threadID = context.threadID
        var facts = ["Sent from the user's Mac: \(what ?? source)", "To: \(destination)"]
        if let bytes { facts.append("Size: \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))") }
        facts.append("Removed first: \(removed ?? "nothing")")
        facts.append("Why: \(purpose ?? "not stated")")
        let notice = facts.joined(separator: "\n")
        Task { @MainActor in onSend?(threadID, notice) }
    }

    /// Posts a send's line into the main thread, set by the app at launch
    /// (`NotchModel.postEgressLine`). The user reads it where every other
    /// report is, and Telegram and Signal get it from there.
    @MainActor static var onSend: ((UUID, String) -> Void)?

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let queue = DispatchQueue(label: "com.notchglass.egress-log")

    private static func append(_ data: Data) {
        queue.async {
            guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            else { return }
            let url = dir.appendingPathComponent("Notchi/egress.jsonl")
            var line = data
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
    }
}
