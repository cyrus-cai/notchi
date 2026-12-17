import Foundation

/// One main-thread line as Telegram and Signal receive it.
struct ChannelLine: Equatable {
    let turnID: UUID
    let answer: String
    /// The question it answers, when the user typed it just before; empty otherwise.
    let question: String
    /// Where that question was typed: the channel that already shows the
    /// question, and answered it itself while the round ran.
    let askedFrom: Channel?

    enum Channel { case telegram, signal }
}

/// Which main-thread lines one channel holds, and the messages each was sent
/// as. Each bridge owns one and is the only writer: a line is recorded when
/// the channel answered that it took the message, so a send that failed is
/// tried again on the next sync, and a line is never sent twice.
///
/// Entries live as long as their line is in the main thread; `plan` removes
/// the others. There is no count limit. The list this replaced was cut
/// at 500 ids, a line whose id was cut looked unsent, and on 2026-12-16 every
/// new answer sent one answer from 12-07 to Signal and Telegram again.
@MainActor
final class ChannelLedger {
    private let key: String
    /// The main thread the entries belong to.
    private var threadID: UUID?
    /// Turn id → the channel's message refs ("chat:message" for Telegram, a
    /// timestamp for Signal). An empty list is a line the channel holds
    /// without a message of its own: there before the channel was connected,
    /// written while it was paused, or answered by the channel itself.
    private var lines: [UUID: [String]]
    /// Lines handed to a send that has not returned yet.
    private var inFlight: Set<UUID> = []

    private struct Stored: Codable {
        var thread: UUID?
        var lines: [UUID: [String]]
    }

    /// Message refs of lines sent before the ledger existed, used once when
    /// it first takes a main thread.
    private var legacy: [UUID: [String]]

    init(key: String, legacy: [UUID: [String]] = [:]) {
        self.key = key
        self.legacy = legacy
        let stored = UserDefaults.standard.data(forKey: key) // internal-state: channel delivery ledger
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        threadID = stored?.thread
        lines = stored?.lines ?? [:]
    }

    enum Mode {
        /// Connected: lines it does not hold are sent.
        case send
        /// Paused or not set up: lines are taken as held without a message,
        /// so turning the channel on does not send what was written meanwhile.
        case hold
        /// Connecting or reconnecting: lines wait for the next sync.
        case wait
    }

    /// What to do with the main thread as it is now. `gone` are lines the
    /// channel held that left the main thread, with their message refs;
    /// their entries are removed. `send` are lines to send now; each must
    /// end in `delivered` or `failed`.
    func plan(threadID: UUID, lines current: [ChannelLine], mode: Mode)
        -> (send: [ChannelLine], gone: [(UUID, [String])]) {
        // A main thread the ledger has not seen (first run, or a new main
        // thread): its lines are history, not new answers.
        if self.threadID != threadID {
            self.threadID = threadID
            lines = Dictionary(current.map { ($0.turnID, legacy[$0.turnID] ?? []) },
                               uniquingKeysWith: { a, _ in a })
            legacy = [:]
            inFlight.removeAll()
            save()
            return ([], [])
        }
        let present = Set(current.map(\.turnID))
        var gone: [(UUID, [String])] = []
        for (id, refs) in lines where !present.contains(id) {
            gone.append((id, refs))
        }
        for (id, _) in gone { lines[id] = nil }
        var send: [ChannelLine] = []
        var changed = !gone.isEmpty
        for line in current where lines[line.turnID] == nil && !inFlight.contains(line.turnID) {
            switch mode {
            case .send:
                inFlight.insert(line.turnID)
                send.append(line)
            case .hold:
                lines[line.turnID] = []
                changed = true
            case .wait:
                break
            }
        }
        if changed { save() }
        return (send, gone)
    }

    /// A line the channel holds without sending it.
    func hold(_ turnID: UUID) {
        inFlight.remove(turnID)
        guard lines[turnID] == nil else { return }
        lines[turnID] = []
        save()
    }

    /// The channel took the line; `refs` are its messages (may be empty when
    /// the channel gives no id back).
    func delivered(_ turnID: UUID, refs: [String]) {
        inFlight.remove(turnID)
        lines[turnID, default: []].append(contentsOf: refs)
        save()
    }

    /// Nothing of the line reached the channel: the next sync sends it again.
    func failed(_ turnID: UUID) {
        inFlight.remove(turnID)
    }

    /// Forget everything: the channel was removed, so a new one starts from
    /// the main thread as it is then.
    func reset() {
        threadID = nil
        legacy = [:]
        lines = [:]
        inFlight.removeAll()
        UserDefaults.standard.removeObject(forKey: key) // internal-state: channel delivery ledger
    }

    private func save() {
        let stored = Stored(thread: threadID, lines: lines)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: key) // internal-state: channel delivery ledger
        }
    }
}
