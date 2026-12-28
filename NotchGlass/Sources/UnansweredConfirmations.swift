import Foundation

/// Confirmations nobody answered in time (`NotchModel.awaitUserChoice`): the
/// line under the answer, and the same row in the sidebar's Approvals tab,
/// from which the user can have the work continued for a day.
///
/// Continuing never runs what the card asked about and is no approval of it:
/// it starts one new round in the same thread, which looks at how things are
/// now and asks again.
///
/// Local only, in Application Support/Notchi/unanswered.json, across restarts.
@MainActor
final class UnansweredConfirmations: ObservableObject {
    static let shared = UnansweredConfirmations(file: defaultFile)

    enum State: String, Codable { case waiting, continued, dismissed }

    struct Entry: Codable, Identifiable, Equatable {
        /// The question's id, which its `ApprovalLog` entry has too.
        let id: UUID
        let threadID: UUID
        /// The answer the card stood under.
        var turnID: UUID
        let title: String
        let at: Date
        /// The question came from a background task's round.
        let isTask: Bool
        var state: State = .waiting
    }

    static let life: TimeInterval = 24 * 60 * 60
    private static let titleLimit = 80

    @Published private(set) var entries: [Entry] = []

    /// Starts the round that continues; false when it did not start.
    var start: (Entry) -> Bool = { _ in false }
    /// A line went to an answer already drawn: the lists draw their rows again.
    var moved: () -> Void = {}
    /// A round is running on the thread, so none may start.
    var busy: (UUID) -> Bool = { _ in false }

    private let file: URL?
    private var expiry: Task<Void, Never>?

    init(file: URL?, now: Date = Date()) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved.filter { Self.isLive($0, now) }
        }
        armExpiry()
    }

    private static var defaultFile: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = dir.appendingPathComponent("Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("unanswered.json")
    }

    // MARK: Reading

    func waiting(turn: UUID, now: Date = Date()) -> [Entry] {
        waiting(now: now).filter { $0.turnID == turn }
    }

    /// Which lines stand under an answer. A message row is drawn again only
    /// when what it is compared by changes, so this is part of that.
    func lines(under turn: UUID) -> [UUID] {
        entries.isEmpty ? [] : waiting(turn: turn).map(\.id)
    }

    func waiting(thread: UUID, now: Date = Date()) -> [Entry] {
        waiting(now: now).filter { $0.threadID == thread }
    }

    func waiting(now: Date = Date()) -> [Entry] {
        entries.filter { $0.state == .waiting && Self.isLive($0, now) }
    }

    func state(_ id: UUID) -> State? { entries.first { $0.id == id }?.state }

    private static func isLive(_ entry: Entry, _ now: Date) -> Bool {
        now.timeIntervalSince(entry.at) < life
    }

    // MARK: Changing

    /// A confirmation timed out. The same thing left unanswered twice in one
    /// thread is one line, under the newer answer.
    func add(id: UUID, threadID: UUID, turnID: UUID, question: String, isTask: Bool, now: Date = Date()) {
        guard let title = Self.title(question) else { return }
        entries.removeAll { !Self.isLive($0, now) || $0.id == id
            || ($0.state == .waiting && $0.threadID == threadID && $0.title == title) }
        entries.append(Entry(id: id, threadID: threadID, turnID: turnID, title: title, at: now, isTask: isTask))
        changed()
    }

    /// The same question came up again in the thread and was answered.
    func answered(threadID: UUID, question: String) {
        guard let title = Self.title(question) else { return }
        drop { $0.state == .waiting && $0.threadID == threadID && $0.title == title }
    }

    /// One new round, once: the entry is taken before the round starts, so a
    /// second click finds nothing to take. It is put back if none started.
    @discardableResult
    func resume(_ id: UUID, now: Date = Date()) -> Bool {
        guard let entry = entries.first(where: { $0.id == id }), entry.state == .waiting,
              Self.isLive(entry, now), !busy(entry.threadID) else { return false }
        set(id, .continued)
        if start(entry) { return true }
        set(id, .waiting)
        return false
    }

    func dismiss(_ id: UUID) {
        guard state(id) == .waiting else { return }
        set(id, .dismissed)
    }

    /// The answer was taken out of its thread (a loop round with nothing to
    /// say): the line stands under the one before it.
    func move(from turn: UUID, to other: UUID) {
        guard entries.contains(where: { $0.turnID == turn }) else { return }
        for i in entries.indices where entries[i].turnID == turn { entries[i].turnID = other }
        changed()
        moved()
    }

    /// A thread was deleted.
    func forget(thread: UUID) { drop { $0.threadID == thread } }

    /// History was cleared from `cutoff` on.
    func clear(since cutoff: Date) { drop { $0.at >= cutoff } }

    /// A round started or ended: the buttons follow `busy`.
    func roundsChanged() { if !entries.isEmpty { objectWillChange.send() } }

    private func set(_ id: UUID, _ state: State) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].state = state
        changed()
    }

    private func drop(_ gone: (Entry) -> Bool) {
        guard entries.contains(where: gone) else { return }
        entries.removeAll(where: gone)
        changed()
    }

    private func changed() {
        // Written at once: a quit right after a click must not offer it again.
        if let file, let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: file, options: .atomic)
        }
        armExpiry()
    }

    /// Takes the oldest entry off screen when its day is over.
    private func armExpiry() {
        expiry?.cancel()
        guard let oldest = entries.map(\.at).min() else { return }
        let left = max(1, oldest.addingTimeInterval(Self.life).timeIntervalSinceNow)
        expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.drop { !Self.isLive($0, Date()) }
        }
    }

    // MARK: Words

    /// The question's first line, short.
    static func title(_ question: String) -> String? {
        guard let line = question.split(separator: "\n")
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        return line.count > titleLimit ? String(line.prefix(titleLimit)) + "…" : line
    }

    /// How `instruction` begins, after which the wire keeps its words
    /// (`NotchModel.backgroundReportStub`).
    nonisolated static let instructionHead = "[Not from the user. They pressed Continue"

    /// The hidden line the new round starts from. English: only the model reads it.
    nonisolated static func instruction(_ title: String) -> String {
        instructionHead + " under a confirmation that got no answer in time: \"\(title)\". "
            + "That action was not run. Pressing Continue does not approve it: it only asks you to go on with the work. "
            + "Time has passed, so first check how things are now. Then carry on with what is left. "
            + "If the action is still needed, call its tool again, which asks the user again. "
            + "If it is no longer needed, say so in one line.]"
    }
}
