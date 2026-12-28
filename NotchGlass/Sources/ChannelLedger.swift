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
    let sources: [WebSource]
    let sharedLinks: [String]

    init(turnID: UUID, answer: String, question: String, askedFrom: Channel?,
         sources: [WebSource] = [], sharedLinks: [String] = []) {
        self.turnID = turnID
        self.answer = answer
        self.question = question
        self.askedFrom = askedFrom
        self.sources = sources
        self.sharedLinks = sharedLinks
    }

    enum Channel { case telegram, signal, feishu }
}

/// The main thread's lines in order. Every save asks each channel what it is
/// missing, and it is almost always nothing, so a line's text is put together
/// only for a channel that has to send it.
struct ChannelLines {
    /// Each line's turn, and its place in the thread.
    let places: [(id: UUID, index: Int)]
    private let make: (Int) -> ChannelLine

    init(places: [(UUID, Int)], make: @escaping (Int) -> ChannelLine) {
        self.places = places.map { (id: $0.0, index: $0.1) }
        self.make = make
    }

    func line(at index: Int) -> ChannelLine { make(index) }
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
    func plan(threadID: UUID, lines current: ChannelLines, mode: Mode)
        -> (send: [ChannelLine], gone: [(UUID, [String])]) {
        // A main thread the ledger has not seen (first run, or a new main
        // thread): its lines are history, not new answers.
        if self.threadID != threadID {
            self.threadID = threadID
            lines = Dictionary(current.places.map { ($0.id, legacy[$0.id] ?? []) },
                               uniquingKeysWith: { a, _ in a })
            legacy = [:]
            inFlight.removeAll()
            save()
            return ([], [])
        }
        let missing = current.places.filter { lines.index(forKey: $0.id) == nil }
        var gone: [(UUID, [String])] = []
        // Every entry has its line when the counts match, as almost always.
        if current.places.count - missing.count != lines.count {
            let present = Set(current.places.map(\.id))
            for (id, refs) in lines where !present.contains(id) {
                gone.append((id, refs))
            }
        }
        for (id, _) in gone { lines[id] = nil }
        var send: [ChannelLine] = []
        var changed = !gone.isEmpty
        for (id, index) in missing where !inFlight.contains(id) {
            switch mode {
            case .send:
                inFlight.insert(id)
                send.append(current.line(at: index))
            case .hold:
                lines[id] = []
                changed = true
            case .wait:
                break
            }
        }
        if changed { save() }
        return (send, gone)
    }

    /// The line a channel message carries, when the ledger sent it.
    func turnID(sentAs ref: String) -> UUID? {
        lines.first(where: { $0.value.contains(ref) })?.key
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

/// Splits a Markdown reply into chat bubbles for external channels (Signal,
/// Telegram, Feishu) using the same paragraph-break rules as Notchi's own UI
/// (`LinkCardSplitter`): a blank line starts a new bubble unless the next line
/// continues a list, follows a colon/heading, or sits inside a fenced code or
/// draft block. A standalone bare URL line also splits into its own bubble so
/// channels can render a clean link preview card below the text.
enum ChannelBubbles {
    static let maxBubbles = 6

    /// True when `text` is a single bare http(s) URL with no surrounding words.
    static func isBareURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://"),
              URL(string: trimmed)?.host != nil else { return false }
        return true
    }

    /// Drops standalone link lines that fail the same trust check as the Mac
    /// UI (`LinkCardSplitter.allowed`), so channels never show a dead or
    /// hallucinated URL that the main app hid.
    static func stripUntrustedLinks(_ text: String, sources: [WebSource],
                                    question: String, shared: [String]) -> String {
        guard text.contains("http") else { return text }
        let trust = LinkCardSplitter.allowed(sources: sources, question: question, shared: shared)
        let lines = text.components(separatedBy: "\n")
        var out: [String] = []
        var inFence = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                out.append(line)
                continue
            }
            if !inFence, let links = LinkLine.parseAll(trimmed), !links.allSatisfy(trust.allows) {
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    static func split(_ text: String, limit: Int = 3500) -> [String] {
        let trimmedWhole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWhole.isEmpty else { return [] }

        let lines = trimmedWhole.components(separatedBy: "\n")
        var rawBubbles: [String] = []
        var buffer: [String] = []
        var inFence = false
        var lastLine: String? = nil
        var inList = false
        var pendingBreak = false

        func flush() {
            let chunk = buffer.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeAll()
            lastLine = nil
            inList = false
            pendingBreak = false
            if !chunk.isEmpty { rawBubbles.append(chunk) }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if !inFence, pendingBreak, let last = lastLine,
                   startsNewMessage(after: last, inList: inList, next: line) {
                    flush()
                }
                pendingBreak = false
                inFence.toggle()
                buffer.append(line)
                lastLine = trimmed
                inList = false
                continue
            }
            if inFence {
                buffer.append(line)
                continue
            }
            if trimmed.isEmpty {
                if lastLine != nil { pendingBreak = true }
                buffer.append(line)
                continue
            }
            if let last = lastLine {
                if isBareURL(trimmed) && !isBareURL(last) {
                    flush()
                } else if pendingBreak && startsNewMessage(after: last, inList: inList, next: line) {
                    flush()
                }
                pendingBreak = false
            }
            buffer.append(line)
            if isListItem(trimmed) {
                inList = true
            } else if !isIndented(line) {
                inList = false
            }
            lastLine = trimmed
        }
        flush()

        let capped: [String]
        if rawBubbles.count > maxBubbles {
            let hasTrailingURL = rawBubbles.last.map(isBareURL) ?? false
            if hasTrailingURL, maxBubbles >= 2 {
                let headCount = maxBubbles - 2
                let head = Array(rawBubbles.prefix(headCount))
                let middle = rawBubbles[headCount..<(rawBubbles.count - 1)].joined(separator: "\n\n")
                capped = head + [middle, rawBubbles.last!]
            } else {
                let headCount = maxBubbles - 1
                let head = Array(rawBubbles.prefix(headCount))
                let tail = rawBubbles[headCount...].joined(separator: "\n\n")
                capped = head + [tail]
            }
        } else {
            capped = rawBubbles
        }

        var out: [String] = []
        for bubble in capped {
            if bubble.count <= limit {
                out.append(bubble)
            } else {
                out.append(contentsOf: splitByLimit(bubble, limit: limit))
            }
        }
        return out
    }

    private static func startsNewMessage(after last: String, inList: Bool, next line: String) -> Bool {
        if last.hasSuffix(":") || last.hasSuffix("：") { return false }
        if isHeading(last) { return false }
        let next = line.trimmingCharacters(in: .whitespaces)
        if inList, isListItem(next) || isIndented(line) { return false }
        return true
    }

    private static func isHeading(_ s: String) -> Bool {
        if s.hasPrefix("#") { return true }
        for mark in ["**", "__"] where s.count > 4 && s.hasPrefix(mark) && s.hasSuffix(mark) {
            return !s.dropFirst(2).dropLast(2).contains(mark)
        }
        return false
    }

    private static func isListItem(_ s: String) -> Bool {
        if let first = s.first, "-*+•".contains(first) {
            return s.dropFirst().first == " "
        }
        let digits = s.prefix(while: { $0.isASCII && $0.isNumber })
        guard (1...3).contains(digits.count) else { return false }
        let after = s.dropFirst(digits.count)
        guard let mark = after.first, mark == "." || mark == ")" else { return false }
        return after.dropFirst().first == " "
    }

    private static func isIndented(_ line: String) -> Bool {
        line.hasPrefix("  ") || line.hasPrefix("\t")
    }

    private static func splitByLimit(_ text: String, limit: Int) -> [String] {
        var parts: [String] = []
        var rest = Substring(text)
        while rest.count > limit {
            let window = rest.prefix(limit)
            let cut = window.range(of: "\n\n", options: .backwards)?.lowerBound
                ?? window.range(of: "\n", options: .backwards)?.lowerBound
                ?? window.endIndex
            parts.append(String(rest[rest.startIndex..<cut]))
            rest = rest[cut...].drop(while: { $0 == "\n" })
        }
        if !rest.isEmpty { parts.append(String(rest)) }
        return parts
    }
}
