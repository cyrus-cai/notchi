import SwiftUI
import AppKit
import Network

// MARK: - /loop

/// `/loop` re-runs one prompt on an interval: as an Agent task (the same CLI
/// session, round after round — `AgentTaskManager`) or as an Ask thread (the
/// same conversation — `ChatLoopManager` below). This file holds what both
/// share: the interval vocabulary, the wall clock rounds wait on, the interval
/// card the compose chip opens, and the round column a loop's record reads in.
enum LoopInterval {
    /// The interval card's preset rows, in minutes.
    static let presets = [10, 30, 60, 360, 1440]
    /// What a typed value may be: one minute to one day.
    static let typedRange = 1...1440
    static let defaultMinutes = 60
    /// What an agent writes at the end of a report to end its own loop.
    static let doneMarker = "[loop:done]"
    /// What a loop round writes when there is nothing worth reporting and the
    /// user asked to stay quiet unless something matches.
    static let silentMarker = "[loop:silent]"
    private static let lastKey = "loop.lastIntervalMinutes"

    /// The interval `/loop` last picked, so the next arming lands on it.
    static var lastMinutes: Int {
        let stored = UserDefaults.standard.integer(forKey: lastKey)
        return typedRange.contains(stored) ? stored : defaultMinutes
    }

    static func remember(_ minutes: Int) {
        guard typedRange.contains(minutes) else { return }
        UserDefaults.standard.set(minutes, forKey: lastKey)
    }

    /// Appended to every loop round's prompt on the wire only — the record
    /// keeps the prompt the user wrote. It states the loop's real settings, so
    /// a round never has to guess them, and what the round may do about the
    /// schedule: nothing, except report that a stop condition the user wrote
    /// has been met. Even then the loop only pauses (`LoopEndReason.doneSuggested`).
    static func wireSuffix(minutes: Int, round: Int?, endsAt: Date? = nil,
                           weekdaysOnly: Bool = false, pageSlug: String? = nil,
                           rules: [LoopRule] = []) -> String {
        var schedule = "repeats every \(short(minutes))"
        if weekdaysOnly { schedule += " on weekdays" }
        if let endsAt {
            schedule += " until "
                + endsAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
        }
        let roundText = "This is a recurring task that \(schedule)."
        let pageText = pageSlug.map {
            " This task already has a live page (\($0), https://\($0).\(PagesService.domain))."
                + " Append the full findings to that page with page(action=\"append\", page_id=\"\($0)\", text=...),"
                + " and keep your reply in this thread to one brief sentence plus the page URL on its own line."
        } ?? ""
        return "\n\n(" + roundText
            + " State the finding directly as a normal update — never mention round numbers or check framing"
            + " (no \"Round N\", \"第 N 轮\", \"本轮\", \"这一轮\", \"本次巡检\")."
            + " The app runs the schedule. You cannot start, stop, pause or re-time this loop,"
            + " and you have no tool for it, so never say you changed it."
            + " Only if the message above names a condition for stopping and that condition is now met,"
            + " end your reply with \(doneMarker); the app then pauses the loop and asks the user."
            + " Finding nothing new is not a reason to stop."
            + " If the user asked to stay quiet when there is nothing new or no match, and this round has nothing to report,"
            + " start your reply with \(silentMarker), so the app sends no message and keeps watching. After it, on the same"
            + " line, name what you checked this time and ruled out, each with its reason, for your next round;"
            + " the user never sees that line."
            + pageText + ")"
            + rulesText(rules)
    }

    /// The standing rules the user set on a running loop, after its prompt.
    /// Each is the user's own instruction as Notchi recorded it, with the words
    /// it came from. A later rule wins over the prompt and over an earlier rule.
    static func rulesText(_ rules: [LoopRule]) -> String {
        guard !rules.isEmpty else { return "" }
        let lines = rules.enumerated().map { i, rule in
            "\(i + 1). \(rule.text)" + (rule.userWords.isEmpty ? "" : " (the user said: \"\(rule.userWords)\")")
        }
        return "\n\nRules the user set for this task since it started. Follow them every round."
            + " Where one conflicts with the instruction above or with an earlier rule, the later rule wins:\n"
            + lines.joined(separator: "\n")
    }

    /// The line a silent round left for the next one: what follows the silent
    /// marker in an answer that starts with it. Nil for any other answer.
    static func quietNote(in answer: String) -> String? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(silentMarker) else { return nil }
        return text.dropFirst(silentMarker.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A loop round's answer as shown while it streams: the done/silent markers
    /// removed, including the part of them that has already arrived. A silent
    /// round shows nothing: the line after its marker is for the next round.
    static func hidingDoneMarker(_ text: String) -> String {
        if quietNote(in: text) != nil { return "" }
        var out = text
            .replacingOccurrences(of: doneMarker, with: "")
            .replacingOccurrences(of: silentMarker, with: "")
        for marker in [doneMarker, silentMarker] {
            for n in stride(from: marker.count - 1, through: 1, by: -1)
                where out.hasSuffix(marker.prefix(n)) {
                out.removeLast(n)
                break
            }
        }
        return out
    }

    /// The first slot of a schedule still ahead: `slot` itself, or as many
    /// intervals past it as have gone by. Nil `slot` counts one interval from now.
    /// A daily schedule goes by the calendar, so a change of clocks leaves it at
    /// the same time of day. The days are counted from `slot` each time: a slot
    /// the clocks skip moves for that day only.
    static func nextSlot(from slot: Date?, minutes: Int, now: Date = Date(),
                         calendar: Calendar = .current) -> Date {
        let step = TimeInterval(max(minutes, 1) * 60)
        guard let slot else { return now.addingTimeInterval(step) }
        guard slot <= now else { return slot }
        if minutes >= 1440, minutes % 1440 == 0 {
            let every = minutes / 1440
            var n = max((calendar.dateComponents([.day], from: slot, to: now).day ?? 0) / every, 0)
            while let next = calendar.date(byAdding: .day, value: n * every, to: slot) {
                if next > now { return next }
                n += 1
            }
        }
        let passed = (now.timeIntervalSince(slot) / step).rounded(.down) + 1
        return slot.addingTimeInterval(passed * step)
    }

    /// The shortest interval that keeps to fixed times. A shorter one counts
    /// from the end of the round before.
    static let fixedFrom = 60

    /// When the next round is due. `slot` is any planned time of the schedule
    /// (`ChatLoop.slot`): the round goes in the first one after `floor`, however
    /// late or long the last round was. Without one, or on a short interval, it
    /// is one interval from now.
    static func nextRound(slot: Date?, minutes: Int, weekdaysOnly: Bool = false,
                          after floor: Date? = nil, now: Date = Date(),
                          calendar: Calendar = .current) -> Date {
        guard let slot, minutes >= fixedFrom else {
            var next = nextSlot(from: nil, minutes: minutes, now: now)
            while weekdaysOnly, calendar.isDateInWeekend(next) {
                next = calendar.date(byAdding: .day, value: 1, to: next) ?? next.addingTimeInterval(86400)
            }
            return next
        }
        var next = nextSlot(from: slot, minutes: minutes, now: max(floor ?? now, now), calendar: calendar)
        while weekdaysOnly, calendar.isDateInWeekend(next) {
            next = nextSlot(from: slot, minutes: minutes, now: next, calendar: calendar)
        }
        return next
    }

    /// The slot of a daily loop saved before loops kept one. Each round then
    /// moved the next one later by its own length. `first` is when round one ran
    /// or the loop was last turned on, whichever is later: it is the loop's time
    /// only if the rounds since fit in the days since, and the time now is later
    /// in the day than it by less than half a day. Otherwise `next` stands.
    static func slotOfOlderLoop(minutes: Int, first: Date, rounds: Int, next: Date?,
                                now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard minutes == 1440 else { return nil }
        guard first <= now else { return first }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: first),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        guard rounds <= days + 1 else { return next }
        guard let next else { return first }
        guard let day = calendar.dateComponents([.day], from: first, to: next).day,
              let slot = calendar.date(byAdding: .day, value: day, to: first),
              next.timeIntervalSince(slot) < 43200 else { return next }
        return first
    }

    /// The next round of a loop given its slot by `slotOfOlderLoop`: the planned
    /// time the saved one had moved from, or the saved one if that has gone by,
    /// so no round is skipped.
    static func nextOfOlderLoop(slot: Date?, minutes: Int, next: Date, now: Date = Date(),
                                calendar: Calendar = .current) -> Date {
        guard let slot, minutes == 1440, slot < next,
              let days = calendar.dateComponents([.day], from: slot, to: next).day,
              let planned = calendar.date(byAdding: .day, value: days, to: slot),
              planned > now else { return next }
        return planned
    }

    /// "45m" · "1h" · "1h 30m" · "6h" · "1d".
    static func short(_ minutes: Int) -> String {
        if minutes >= 1440, minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes >= 60 {
            let h = minutes / 60, m = minutes % 60
            return m == 0 ? "\(h)h" : "\(h)h \(m)m"
        }
        return "\(minutes)m"
    }

    /// A waiting loop's countdown: the elapsed clock's own format under an hour
    /// ("8m 40s"), hours and minutes past it ("23h 41m").
    static func countdown(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        if s >= 3600 { return String(format: "%dh %02dm", s / 3600, s % 3600 / 60) }
        return s < 60 ? "\(s)s" : String(format: "%dm %02ds", s / 60, s % 60)
    }

    /// Wait for a wall-clock moment. Checked every 30s rather than slept out in
    /// one go, so a Mac that sleeps past the deadline runs the round once on
    /// wake instead of sleeping the whole remainder again. A round that comes
    /// due while the Mac is offline waits until the network is back.
    static func wait(until date: Date) async throws {
        while true {
            let remaining = date.timeIntervalSinceNow
            if remaining <= 0 { break }
            try await Task.sleep(nanoseconds: UInt64(min(remaining, 30) * 1_000_000_000))
        }
        while !NetworkReachability.shared.isOnline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    /// When a loop's next round is due after a failed round: right away if the
    /// Mac is offline (`wait` then holds it until the network is back), nil for
    /// the schedule's own next time otherwise.
    static func nextAfterFailure() -> Date? {
        NetworkReachability.shared.isOnline ? nil : Date()
    }
}

/// Whether the Mac has a usable network path. Loops read it so a round never
/// starts offline.
final class NetworkReachability: @unchecked Sendable {
    static let shared = NetworkReachability()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = true

    var isOnline: Bool {
        lock.lock(); defer { lock.unlock() }
        return online
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.online = path.status == .satisfied
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "notch.loop.reachability", qos: .utility))
    }
}

/// One standing rule on a chat loop: how the user wants the job done, set
/// after it started ("要钱的都不要"). The loop keeps its id, thread and rounds;
/// each round reads every rule (`LoopInterval.rulesText`).
struct LoopRule: Codable, Equatable {
    /// The rule as Notchi wrote it for the rounds.
    var text: String
    /// The user's message it came from.
    var userWords: String
    var addedAt: Date
}

/// A round that found nothing to report, and the line it left for the next
/// round (`LoopInterval.quietNote`).
struct QuietRound: Codable, Equatable {
    var at: Date
    var note: String
}

/// Why a loop is no longer running. Shown in its ⌘ card and in the banner
/// that announces it, so a loop never stops without saying why.
/// Why a loop round failed, as far as the loop's schedule cares.
enum LoopFailure: String {
    case noCredit, license, upstream, network, other

    /// Only the user can clear it: rounds stop until they do.
    var needsUser: Bool { pauseCause != nil }

    /// What the loop then waits for.
    var pauseCause: LoopPauseCause? {
        switch self {
        case .noCredit: return .noCredit
        case .license: return .license
        case .upstream, .network, .other: return nil
        }
    }

    static func classify(_ error: Error) -> LoopFailure {
        if let service = error as? OpenAICompatAIService.ServiceError {
            if service.isOutOfCredit { return .noCredit }
            if service.isLicenseRequired { return .license }
            if let status = service.httpStatus, status >= 500 { return .upstream }
            if case .cutOff = service { return .upstream }
        }
        if error is URLError { return .network }
        return .other
    }
}

enum LoopEndReason: String, Codable {
    /// Stop in the ⌘ card.
    case stopped
    /// Notchi turned it off from a manage_loop request. A pause, not an end:
    /// the schedule is kept, and the card shows the user's words it acted on.
    case pausedByNotchi
    /// The Routines switch.
    case paused
    /// A round wrote `LoopInterval.doneMarker`. The loop is paused, not ended:
    /// Continue or the Routines switch picks it back up.
    case doneSuggested
    /// The end date the user set has passed.
    case endDate
    /// The agent CLI could not be found.
    case failed
    /// A round failed on something only the user can fix (no credit, no
    /// license). No further round runs until they fix it or continue it
    /// (`ChatLoop.pauseCause`).
    case needsUser

    var cardText: String { L("loop.reason.\(rawValue)") }
}

/// What a loop's ⌘ card shows about it — the same for a chat loop and an agent
/// loop. `id` is the loop's (an agent loop's is its task's).
struct LoopMenuInfo: Equatable, Identifiable {
    var id: UUID = UUID()
    /// The loop's prompt. The card names each loop by it when a thread holds
    /// more than one.
    var prompt: String = ""
    let intervalMinutes: Int
    let rounds: Int
    let nextRoundAt: Date?
    let active: Bool
    var endReason: LoopEndReason? = nil
    /// The user's words a Notchi pause acted on.
    var endNote: String? = nil

    /// The end reason as the card shows it, with the user's words when Notchi
    /// paused it.
    var endText: String? {
        guard let endReason else { return nil }
        guard endReason == .pausedByNotchi, let endNote, !endNote.isEmpty else {
            return endReason.cardText
        }
        return L("loop.reason.pausedByNotchi.words", String(endNote.prefix(80)))
    }
}

// MARK: - Loop log

/// Every change to a chat loop's schedule, one line each, in
/// Application Support/Notchi/loops.log. A loop that stops says why and from
/// which call site, so a loop that went quiet can be traced afterwards.
enum LoopLog {
    private static let queue = DispatchQueue(label: "notch.loop.log", qos: .utility)
    private static let maxBytes = 512 * 1024
    /// Local time, so a line reads against the clock the user saw.
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static var url: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                                 in: .userDomainMask).first else { return nil }
        let appDir = dir.appendingPathComponent("Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        return appDir.appendingPathComponent("loops.log")
    }

    static func write(_ line: String) {
        let text = "\(stampFormatter.string(from: Date())) \(line)\n"
        queue.async {
            guard let url, let data = text.data(using: .utf8) else { return }
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
               size > maxBytes {
                // Keep the newer half.
                if let old = try? Data(contentsOf: url) {
                    try? old.suffix(maxBytes / 2).write(to: url)
                }
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    static func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }
}

// MARK: - Chat loops

/// What the user attached to a `/loop` question. A file is kept as its path
/// and looked up again for every round; a picture is copied beside the loop,
/// because its copy in the history goes with the message it was sent with.
struct LoopAttachments: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        var name: String
        /// Nil for an attachment that is only text (a screenshot read as text).
        var path: String?
        var isFolder = false
        var text: String?
    }

    var files: [File] = []
    /// Names in the history's image store, and of the copies in `folder`.
    var images: [String] = []

    var isEmpty: Bool { files.isEmpty && images.isEmpty }

    /// The attachments at one round's start.
    struct Found: Sendable {
        var files: [NotchModel.DroppedFile] = []
        var images: [String] = []
        /// What could not be found, by the name the user knows it by.
        var missing: [String] = []
    }

    init(files dropped: [NotchModel.DroppedFile], images: [String]) {
        files = dropped.map { file in
            let first = file.text.split(separator: "\n").first.map(String.init) ?? ""
            for head in ["File: ", "Folder: "] where first.hasPrefix(head + "/") {
                return File(name: file.name, path: String(first.dropFirst(head.count)), isFolder: file.isFolder)
            }
            return File(name: file.name, isFolder: file.isFolder, text: file.text)
        }
        self.images = images
    }

    static func folder(of loopID: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notch/LoopImages/\(loopID.uuidString)", isDirectory: true)
    }

    /// Reads the disk; a file on a volume that does not answer can take long.
    func look(loopID: UUID) -> Found {
        let fm = FileManager.default
        var found = Found()
        for file in files {
            guard let path = file.path else {
                found.files.append(.init(name: file.name, text: file.text ?? ""))
                continue
            }
            let url = URL(fileURLWithPath: path)
            if !fm.fileExists(atPath: path) {
                found.missing.append(file.name)
                found.files.append(.init(name: file.name, text: "\(file.isFolder ? "Folder" : "File"): \(path)\n"
                    + "Not found when this round started. Tell the user which one you could not find, by its name.",
                    isFolder: file.isFolder))
            } else if file.isFolder {
                found.files.append(NotchModel.folderAttachment(url))
            } else {
                var now = NotchModel.fileAttachment(url)
                now.text += " It may have changed since an earlier round: read it again in this round."
                found.files.append(now)
            }
        }
        for (i, name) in images.enumerated() {
            let shown = NotchModel.historyImageURL(name)
            if !fm.fileExists(atPath: shown.path) {
                try? fm.createDirectory(at: shown.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: Self.folder(of: loopID).appendingPathComponent(name), to: shown)
            }
            if NotchModel.historyImage(named: name) != nil {
                found.images.append(name)
            } else {
                found.missing.append(L("loop.imageName", i + 1))
            }
        }
        return found
    }

    /// Writes the loop's own copies.
    static func keep(_ pictures: [(image: NSImage, name: String)], of loopID: UUID) {
        guard !pictures.isEmpty else { return }
        let folder = folder(of: loopID)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for picture in pictures {
            guard let jpeg = NotchModel.encodeJPEGForVision(picture.image) else { continue }
            try? jpeg.write(to: folder.appendingPathComponent(picture.name), options: .atomic)
        }
    }

    static func deleteImages(of loopID: UUID) {
        try? FileManager.default.removeItem(at: folder(of: loopID))
    }
}

/// Ask loops. The rounds themselves run through the ordinary chat pipeline
/// (`NotchModel.runChatLoopRound` — tools, persistence and Recent all
/// unchanged); this owns only the schedule: when the next round is due, how
/// many have run, and when the loop is over.
///
/// A loop has its own id; `threadID` is the thread its rounds answer in. One
/// thread can hold any number of loops. Records written before loops had
/// their own id carry none, and their loop id is their thread's.
///
/// Loops are written to `UserDefaults` so a quit does not end them; the thread
/// itself already lives in Recent. A stopped loop stays on disk after its tray
/// row is dismissed, so reopening its thread from Recent can still continue it.
@MainActor
final class ChatLoopManager: ObservableObject {
    static let shared = ChatLoopManager()

    struct ChatLoop: Identifiable, Equatable {
        /// The loop's own id.
        let id: UUID
        /// The thread its rounds answer in — also its Recent row's id.
        var threadID: UUID
        var prompt: String
        var intervalMinutes: Int
        var startedAt: Date
        /// Loop rounds started so far.
        var rounds = 1
        /// Set while a loop round is running.
        var roundStartedAt: Date? = Date()
        var lastRoundDuration: TimeInterval = 0
        var nextRoundAt: Date? = nil
        /// A planned time of the schedule, which `LoopInterval.nextRound` counts
        /// from. Set on a daily loop and on one started for a given time. It does
        /// not move with the rounds; `nextRoundAt` can be later (thread busy) or
        /// earlier (Continue).
        var slot: Date? = nil
        /// When the last round started, for `schedule`. Not saved.
        var lastRoundStartedAt: Date? = nil
        var active = true
        /// Ended on a failed round, for the settled row's dot.
        var failed = false
        /// The first failed round since the last one that worked; nil while
        /// rounds work. Not saved: a restart reports a failure again.
        var failingSince: Date? = nil
        /// A stopped loop whose tray row was tapped or closed. The loop is kept
        /// so its thread can continue it.
        var dismissed = false
        /// The last moment a round may start, when the user named an end date;
        /// nil runs until it is stopped.
        var endsAt: Date? = nil
        /// Rounds skip Saturdays and Sundays.
        var weekdaysOnly = false
        /// Set while the Routines switch has the loop off: when its next round
        /// was due, so switching it back on keeps the same schedule.
        var pausedSlot: Date? = nil
        /// Why the loop stopped; nil while it runs.
        var endReason: LoopEndReason? = nil
        /// Bound Notchi page (`<slug>.notch.website`), auto-set when a round
        /// creates or updates a page.
        var pageSlug: String? = nil
        var pageTitle: String? = nil
        /// Rules the user set after the loop started (`amend`).
        var rules: [LoopRule] = []
        /// The user's words behind a `pausedByNotchi`.
        var endNote: String? = nil
        /// What a `needsUser` pause waits for; nil on any other pause.
        var pauseCause: LoopPauseCause? = nil
        /// The lowest balance seen since a pause for credit (`LoopResume`).
        var creditFloor: LoopResume.Floor? = nil
        /// The files and pictures sent with the loop's first question.
        var attached: LoopAttachments? = nil
        /// Set while a failed round is tried again before the next planned one.
        var retry: LoopRetry? = nil
        /// The user was told of the failure since `failingSince`. Not saved.
        var failureTold = false
        /// The latest silent rounds, oldest first. A round reads them, so it
        /// knows when it last looked and what it ruled out. On 2026-12-26 the
        /// hourly xanllu loop took its 08:49 report for its last check all day
        /// and looked into the same three offers again and again.
        var quiet: [QuietRound] = []
        static let quietKept = 24

        var isRunning: Bool { roundStartedAt != nil }
        var isWaiting: Bool { active && !isRunning }
        var interval: TimeInterval { TimeInterval(intervalMinutes * 60) }

        var menuInfo: LoopMenuInfo {
            LoopMenuInfo(id: id, prompt: prompt, intervalMinutes: intervalMinutes,
                         rounds: rounds, nextRoundAt: nextRoundAt, active: active,
                         endReason: active ? nil : endReason,
                         endNote: active ? nil : endNote)
        }
    }

    /// Disk shape of a loop. A round that was in flight is stored as not yet
    /// run, due when it started: the stream died with the process, and the
    /// same round runs again at launch.
    ///
    /// Every field past the required ones is read leniently: a value this
    /// build does not know (an `endReason` added later) reads as absent
    /// instead of failing the record.
    private struct Record: Codable {
        let id: UUID
        /// Absent in records written before loops had their own id: the loop's
        /// thread is then `id`.
        var threadID: UUID? = nil
        let prompt: String
        let intervalMinutes: Int
        let startedAt: Date
        let rounds: Int
        let lastRoundDuration: TimeInterval
        let nextRoundAt: Date?
        var active: Bool? = nil
        var failed: Bool? = nil
        var dismissed: Bool? = nil
        var endsAt: Date? = nil
        var weekdaysOnly: Bool? = nil
        var pausedSlot: Date? = nil
        var endReason: LoopEndReason? = nil
        var pageSlug: String? = nil
        var pageTitle: String? = nil
        var rules: [LoopRule]? = nil
        var endNote: String? = nil
        var pauseCause: LoopPauseCause? = nil
        var creditFloor: LoopResume.Floor? = nil
        /// Absent in records written before daily loops kept to their time.
        var slot: Date? = nil
        var attached: LoopAttachments? = nil
        var retry: LoopRetry? = nil
        var quiet: [QuietRound]? = nil

        init(id: UUID, threadID: UUID?, prompt: String, intervalMinutes: Int,
             startedAt: Date, rounds: Int, lastRoundDuration: TimeInterval,
             nextRoundAt: Date?, active: Bool?, failed: Bool?, dismissed: Bool?,
             endsAt: Date?, weekdaysOnly: Bool?, pausedSlot: Date?,
             endReason: LoopEndReason?, pageSlug: String? = nil, pageTitle: String? = nil,
             rules: [LoopRule]? = nil, endNote: String? = nil,
             pauseCause: LoopPauseCause? = nil, creditFloor: LoopResume.Floor? = nil,
             slot: Date? = nil, attached: LoopAttachments? = nil, retry: LoopRetry? = nil,
             quiet: [QuietRound]? = nil) {
            self.id = id; self.threadID = threadID; self.prompt = prompt
            self.intervalMinutes = intervalMinutes; self.startedAt = startedAt
            self.rounds = rounds; self.lastRoundDuration = lastRoundDuration
            self.nextRoundAt = nextRoundAt; self.active = active; self.failed = failed
            self.dismissed = dismissed; self.endsAt = endsAt
            self.weekdaysOnly = weekdaysOnly; self.pausedSlot = pausedSlot
            self.endReason = endReason; self.pageSlug = pageSlug; self.pageTitle = pageTitle
            self.rules = rules; self.endNote = endNote
            self.pauseCause = pauseCause; self.creditFloor = creditFloor
            self.slot = slot; self.attached = attached; self.retry = retry
            self.quiet = quiet
        }

        enum CodingKeys: String, CodingKey {
            case id, threadID, prompt, intervalMinutes, startedAt, rounds, lastRoundDuration,
                 nextRoundAt, active, failed, dismissed, endsAt, weekdaysOnly, pausedSlot,
                 endReason, pageSlug, pageTitle, rules, endNote, pauseCause, creditFloor, slot,
                 attached, retry, quiet
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            prompt = try c.decode(String.self, forKey: .prompt)
            intervalMinutes = (try? c.decode(Int.self, forKey: .intervalMinutes))
                ?? LoopInterval.defaultMinutes
            startedAt = (try? c.decode(Date.self, forKey: .startedAt)) ?? Date()
            rounds = (try? c.decode(Int.self, forKey: .rounds)) ?? 0
            lastRoundDuration = (try? c.decode(TimeInterval.self, forKey: .lastRoundDuration)) ?? 0
            threadID = try? c.decodeIfPresent(UUID.self, forKey: .threadID)
            nextRoundAt = try? c.decodeIfPresent(Date.self, forKey: .nextRoundAt)
            active = try? c.decodeIfPresent(Bool.self, forKey: .active)
            failed = try? c.decodeIfPresent(Bool.self, forKey: .failed)
            dismissed = try? c.decodeIfPresent(Bool.self, forKey: .dismissed)
            endsAt = try? c.decodeIfPresent(Date.self, forKey: .endsAt)
            weekdaysOnly = try? c.decodeIfPresent(Bool.self, forKey: .weekdaysOnly)
            pausedSlot = try? c.decodeIfPresent(Date.self, forKey: .pausedSlot)
            endReason = try? c.decodeIfPresent(LoopEndReason.self, forKey: .endReason)
            pageSlug = try? c.decodeIfPresent(String.self, forKey: .pageSlug)
            pageTitle = try? c.decodeIfPresent(String.self, forKey: .pageTitle)
            rules = try? c.decodeIfPresent([LoopRule].self, forKey: .rules)
            endNote = try? c.decodeIfPresent(String.self, forKey: .endNote)
            pauseCause = try? c.decodeIfPresent(LoopPauseCause.self, forKey: .pauseCause)
            creditFloor = try? c.decodeIfPresent(LoopResume.Floor.self, forKey: .creditFloor)
            slot = try? c.decodeIfPresent(Date.self, forKey: .slot)
            attached = try? c.decodeIfPresent(LoopAttachments.self, forKey: .attached)
            retry = try? c.decodeIfPresent(LoopRetry.self, forKey: .retry)
            quiet = try? c.decodeIfPresent([QuietRound].self, forKey: .quiet)
        }
    }

    private static let persistKey = "notch_chat_loops"

    /// Every loop on record, in start order.
    @Published private(set) var loops: [ChatLoop] = []
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var restored = false
    /// Entries on disk this build could not read. Written back unchanged on
    /// every save, so a record never disappears because one build failed to
    /// read it.
    private var unreadable: [Any] = []

    /// Starts round `round` of loop `loopID` on thread `threadID`; false when
    /// it could not start. Set by `NotchModel`, which owns the chat pipeline.
    var runRound: ((_ threadID: UUID, _ prompt: String, _ round: Int, _ loopID: UUID) -> Bool)?
    /// Whether any round is streaming on the thread right now.
    var isThreadBusy: ((UUID) -> Bool)?
    /// Whether the thread is a sub-thread whose rounds report in the main
    /// thread. Its rounds get no banner of their own: the main thread's
    /// screened report posts one.
    var reportsInMainThread: ((UUID) -> Bool)?

    private init() {
        loadFromDisk()
    }

    /// The loop with this id.
    func loop(for id: UUID) -> ChatLoop? { loops.first { $0.id == id } }

    /// Moves a loop's later rounds to another thread (a loop moved out of the
    /// main thread into a sub-thread of its own).
    func rehome(loopID: UUID, to threadID: UUID) {
        guard let i = loops.firstIndex(where: { $0.id == loopID }) else { return }
        loops[i].threadID = threadID
        persist()
    }
    func isActive(_ id: UUID) -> Bool { loop(for: id)?.active == true }

    /// Binds a Notchi page to a loop so subsequent rounds automatically append
    /// to it instead of piling reports into the thread.
    func bindPage(loopID: UUID, slug: String, title: String?) {
        guard let i = loops.firstIndex(where: { $0.id == loopID }) else { return }
        var changed = false
        if loops[i].pageSlug != slug {
            loops[i].pageSlug = slug
            changed = true
        }
        if let title, !title.isEmpty, loops[i].pageTitle != title {
            loops[i].pageTitle = title
            changed = true
        }
        if changed {
            persist()
            LoopLog.write("bindPage \(LoopLog.short(loopID)) slug=\(slug)")
        }
    }
    /// The loops whose rounds answer in `threadID`, in start order.
    func loops(onThread threadID: UUID) -> [ChatLoop] { loops.filter { $0.threadID == threadID } }
    func hasActiveLoop(onThread threadID: UUID) -> Bool {
        loops.contains { $0.threadID == threadID && $0.active }
    }
    /// The loops the task list shows.
    var listed: [ChatLoop] { loops.filter { !$0.dismissed } }

    /// The loop a turn belongs to: the turn's own `loopID`, or — on a turn saved
    /// before turns carried one — the loop whose id is the thread's.
    func loopID(forTurnLoopID turnLoopID: UUID?, threadID: UUID) -> UUID {
        turnLoopID ?? threadID
    }

    /// The ⌘ card's facts for a thread, one per loop. A loop thread with no
    /// record (stopped and dismissed before stopped loops were kept) reads as
    /// one stopped loop, from its turns, under the thread's id.
    func menuInfo(forThread threadID: UUID, turns: [NotchModel.Turn]) -> [LoopMenuInfo] {
        let found = loops(onThread: threadID)
        if !found.isEmpty { return found.map(\.menuInfo) }
        guard let rounds = turns.compactMap(\.loopRound).max() else { return [] }
        let prompt = turns.first(where: { $0.role == "user" })?.text ?? ""
        return [LoopMenuInfo(id: threadID, prompt: prompt,
                             intervalMinutes: LoopInterval.lastMinutes, rounds: rounds,
                             nextRoundAt: nil, active: false)]
    }

    /// Arm the waits. `NotchModel` calls this after Recent is on disk and
    /// `runRound` is wired, so a due round continues the saved thread.
    func restore() {
        guard !restored else { return }
        restored = true
        let now = Date()
        for i in loops.indices where loops[i].active && (loops[i].endsAt.map { $0 < now } ?? false) {
            loops[i].active = false
            loops[i].nextRoundAt = nil
            loops[i].endReason = .endDate
            LoopLog.write("restore \(LoopLog.short(loops[i].id)) end-date passed")
        }
        persist()
        for loop in loops where loop.active && !loop.isRunning {
            schedule(loop.id, at: loop.nextRoundAt)
        }
        LoopLog.write("restore active=\(loops.filter(\.active).count) total=\(loops.count)")
        if heldLicense { heldLicense = false; licenseUnlocked() }
        if let credit = heldCredit { heldCredit = nil; creditSeen(credit) }
    }

    private func loadFromDisk() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistKey) else { return }
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            // Not a list this build can read at all. Keep the bytes under a
            // side key before anything is saved over them.
            UserDefaults.standard.set(data, forKey: Self.persistKey + ".unreadable")
            LoopLog.write("load failed: \(data.count) bytes kept under \(Self.persistKey).unreadable")
            return
        }
        let now = Date()
        let decoder = JSONDecoder()
        for element in array {
            guard let one = try? JSONSerialization.data(withJSONObject: element),
                  let record = try? decoder.decode(Record.self, from: one) else {
                unreadable.append(element)
                continue
            }
            let active = record.active ?? true
            var next = active ? record.nextRoundAt : nil
            var slot = record.slot
            if slot == nil {
                slot = LoopInterval.slotOfOlderLoop(
                    minutes: record.intervalMinutes, first: record.startedAt, rounds: record.rounds,
                    next: record.nextRoundAt ?? record.pausedSlot, now: now)
                next = next.map {
                    LoopInterval.nextOfOlderLoop(slot: slot, minutes: record.intervalMinutes, next: $0, now: now)
                }
                if let slot { LoopLog.write("slot \(LoopLog.short(record.id)) set to \(slot)") }
            }
            loops.append(ChatLoop(id: record.id, threadID: record.threadID ?? record.id,
                                  prompt: record.prompt,
                                  intervalMinutes: record.intervalMinutes,
                                  startedAt: record.startedAt, rounds: record.rounds,
                                  roundStartedAt: nil,
                                  lastRoundDuration: record.lastRoundDuration,
                                  nextRoundAt: next, slot: slot, active: active,
                                  failed: record.failed ?? false,
                                  dismissed: record.dismissed ?? false,
                                  endsAt: record.endsAt,
                                  weekdaysOnly: record.weekdaysOnly ?? false,
                                  pausedSlot: active ? nil : record.pausedSlot,
                                  endReason: active ? nil : record.endReason,
                                  pageSlug: record.pageSlug,
                                  pageTitle: record.pageTitle,
                                  rules: record.rules ?? [],
                                  endNote: active ? nil : record.endNote,
                                  pauseCause: active ? nil : record.pauseCause,
                                  creditFloor: active ? nil : record.creditFloor,
                                  attached: record.attached,
                                  retry: active ? record.retry : nil,
                                  quiet: record.quiet ?? []))
        }
        LoopLog.write("load \(loops.count) loops, \(unreadable.count) unreadable")
    }

    /// Round one of loop `id` has just been handed to the chat pipeline on
    /// `threadID`.
    func register(id: UUID, threadID: UUID, prompt: String, minutes: Int,
                  endsAt: Date? = nil, weekdaysOnly: Bool = false,
                  attached: LoopAttachments? = nil) {
        loops.removeAll { $0.id == id }
        loops.append(ChatLoop(id: id, threadID: threadID, prompt: prompt,
                              intervalMinutes: minutes, startedAt: Date(),
                              slot: minutes == 1440 ? Date() : nil,
                              endsAt: endsAt, weekdaysOnly: weekdaysOnly, attached: attached))
        persist()
        LoopLog.write("start \(LoopLog.short(id)) thread=\(LoopLog.short(threadID)) every=\(minutes)m round 1 now"
            + (attached.map { " files=\($0.files.count) images=\($0.images.count)" } ?? ""))
    }

    /// A loop whose round one waits for `firstRoundAt` ("every morning at 9").
    /// Nothing has run yet.
    /// `fixed` is false when that time is not one the user gave.
    func register(id: UUID, threadID: UUID, prompt: String, minutes: Int, firstRoundAt: Date,
                  endsAt: Date? = nil, weekdaysOnly: Bool = false, fixed: Bool = true) {
        loops.removeAll { $0.id == id }
        loops.append(ChatLoop(id: id, threadID: threadID, prompt: prompt,
                              intervalMinutes: minutes, startedAt: firstRoundAt, rounds: 0,
                              roundStartedAt: nil, slot: fixed ? firstRoundAt : nil, endsAt: endsAt, weekdaysOnly: weekdaysOnly))
        LoopLog.write("start \(LoopLog.short(id)) thread=\(LoopLog.short(threadID)) every=\(minutes)m first=\(firstRoundAt)")
        schedule(id, at: firstRoundAt)
    }

    /// A loop started by manage_loop from an answer on thread `threadID`. Round
    /// one runs when that answer's round finishes (`roundFinished`); the timer
    /// here is only the fallback if that finish never lands.
    func registerAfterCurrentRound(id: UUID, threadID: UUID, prompt: String, minutes: Int,
                                   endsAt: Date? = nil, weekdaysOnly: Bool = false) {
        register(id: id, threadID: threadID, prompt: prompt, minutes: minutes,
                 firstRoundAt: Date().addingTimeInterval(Self.firstRoundFallback),
                 endsAt: endsAt, weekdaysOnly: weekdaysOnly, fixed: false)
    }

    private static let firstRoundFallback: TimeInterval = 60

    /// A round on thread `threadID` finished. `loopRound` is the round number
    /// its answer carried and `loopID` the loop it belongs to — nil for a
    /// follow-up the user typed into the thread, which keeps every loop's
    /// schedule and does not count as a round. `quietly` is a round superseded
    /// before it answered: the wait restarts, no banner. `silent` is a round
    /// that worked and answered `LoopInterval.silentMarker`: no banner either,
    /// but it counts as a round that worked. `done` is a round whose answer
    /// carried `LoopInterval.doneMarker`: the loop pauses there. `acted` is
    /// false only for a round known to have changed and sent nothing.
    func roundFinished(threadID: UUID, loopID: UUID?, loopRound: Int?, failed: Bool,
                       quietly: Bool = false, silent: Bool = false, done: Bool = false,
                       answer: String = "", failure: LoopFailure? = nil, acted: Bool = true) {
        defer { runHeldRounds(onThread: threadID) }
        guard loopRound != nil else { return }
        let id = loopID ?? threadID
        guard let i = loops.firstIndex(where: { $0.id == id }), loops[i].active else { return }
        if let started = loops[i].roundStartedAt {
            loops[i].lastRoundDuration = Date().timeIntervalSince(started)
            loops[i].roundStartedAt = nil
        }
        // A silent round worked. It clears a failure like any round that
        // worked: on 2026-12-20 the Gmail reply watch failed at 11:44 on a TLS
        // error, every later round answered silently, and the loop stayed
        // marked failing until the app restarted, so a second failure would
        // not have been reported. The log named those rounds "superseded".
        if silent {
            LoopLog.write("round \(LoopLog.short(id)) #\(loopRound ?? 0) silent")
            loops[i].quiet = Array((loops[i].quiet + [QuietRound(at: Date(), note: String(answer.prefix(600)))])
                .suffix(ChatLoop.quietKept))
            if loops[i].failingSince != nil {
                loops[i].failingSince = nil
                loops[i].failureTold = false
                onRecovered?(loops[i])
            }
            schedule(id, at: endRetry(i))
            return
        }
        if quietly {
            LoopLog.write("round \(LoopLog.short(id)) #\(loopRound ?? 0) superseded")
            schedule(id, at: endRetry(i))
            return
        }
        // A try the service or the connection stopped runs again soon; the
        // user hears of it once, after the last one. Offline, the round below
        // runs as soon as the network is back.
        var triedOut = false
        var plannedNext: Date?
        if failed, let failure, retries(id, after: failure, acted: acted), LoopInterval.nextAfterFailure() == nil {
            let slot = loops[i].retry?.slot ?? nextRound(of: loops[i])
            if let (retry, at) = LoopRetry.next(after: loops[i].retry, slot: slot, endsAt: loops[i].endsAt) {
                loops[i].retry = retry
                LoopLog.write("round \(LoopLog.short(id)) #\(loopRound ?? 0) failed (\(failure.rawValue)); "
                    + "try \(retry.tries) of \(LoopRetry.delays.count) in \(Int(at.timeIntervalSinceNow / 60)) min")
                schedule(id, at: at)
                return
            }
            triedOut = true
        }
        // Offline, the count and the planned time are kept for when it is back.
        if !failed || triedOut || LoopInterval.nextAfterFailure() == nil { plannedNext = endRetry(i) }
        let loop = loops[i]
        // The round reports the user's stop condition met. The loop pauses on
        // its schedule and the banner asks the user; it does not end here.
        if done {
            LoopLog.write("round \(LoopLog.short(id)) #\(loopRound ?? 0) wrote the done marker")
            pause(id, reason: .doneSuggested)
            notify(loop, subtitle: L("notify.loop.doneSuggested"),
                   silent: false, answer: answer)
            return
        }
        if let endsAt = loop.endsAt,
           (loop.slot == nil ? Date().addingTimeInterval(loop.interval) : nextRound(of: loop)) > endsAt {
            end(id, failed: failed, reason: .endDate)
            notify(loop, subtitle: L("notify.loop.endDate", loop.rounds),
                   silent: false, answer: answer)
            return
        }
        LoopLog.write("round \(LoopLog.short(id)) #\(loopRound ?? 0) \(failed ? "failed" : "ok")")
        notify(loop, subtitle: "",
               silent: true, answer: answer)
        // The main thread hears of the first failure after a round that
        // worked, and of the next round that works again. On 2026-12-03 three
        // loop rounds failed on no credit and a gateway 503, and the user
        // learned of it only by asking.
        if failed {
            let kind = failure ?? .other
            // A failure with no connection is only a line in the task list; one
            // that outlasted the tries is told.
            let first = loops[i].failingSince == nil || (triedOut && !loops[i].failureTold)
            if loops[i].failingSince == nil { loops[i].failingSince = Date() }
            if first, triedOut || kind != .network { loops[i].failureTold = true }
            if let cause = kind.pauseCause {
                pause(id, reason: .needsUser)
                if let j = loops.firstIndex(where: { $0.id == id }) {
                    loops[j].pauseCause = cause
                    // What the account held when it was last read: a payment
                    // that lands before the next read is a rise from it.
                    loops[j].creditFloor = cause == .noCredit ? Self.lastCredit : nil
                    persist()
                }
                LoopLog.write("waiting \(LoopLog.short(id)) for \(cause.rawValue)")
                // The balance as it is now, so a rise can be told from it.
                if cause == .noCredit { onCreditNeeded?() }
                if first { onRoundFailed?(loop, kind, answer, nil, triedOut) }
                return
            }
            // A failed round of any other kind does not end the loop. Offline,
            // the next round runs as soon as the network is back.
            schedule(id, at: LoopInterval.nextAfterFailure() ?? plannedNext)
            if first { onRoundFailed?(loop, kind, answer, self.loop(for: id)?.nextRoundAt, triedOut) }
        } else {
            if loops[i].failingSince != nil {
                loops[i].failingSince = nil
                loops[i].failureTold = false
                onRecovered?(loop)
            }
            schedule(id, at: plannedNext)
        }
    }

    /// Whether a round that failed this way is tried again, or told of after
    /// its last try.
    func retries(_ id: UUID, after failure: LoopFailure, acted: Bool) -> Bool {
        guard let loop = loop(for: id), loop.active, !acted else { return false }
        return loop.intervalMinutes >= LoopRetry.shortestInterval && (failure == .upstream || failure == .network)
    }

    /// The tries are over. The schedule's own next round, when there were any
    /// and it is still ahead.
    private func endRetry(_ i: Int) -> Date? {
        guard let slot = loops[i].retry?.slot else { return nil }
        loops[i].retry = nil
        return slot > Date() ? slot : nil
    }

    /// The first failed round since one that worked: the loop, why, the
    /// error text, when the next round runs (nil when paused for the user),
    /// and whether it was tried again first. Set by `NotchModel`, which tells
    /// the user in the main thread.
    var onRoundFailed: ((ChatLoop, LoopFailure, String, Date?, Bool) -> Void)?
    /// A round worked after failed ones.
    var onRecovered: ((ChatLoop) -> Void)?
    /// A loop paused for want of credit. Set by `NotchModel`, which reads the
    /// account again.
    var onCreditNeeded: (() -> Void)?
    /// This many loops went on by themselves. Set by `NotchModel`, which says
    /// so in the main thread.
    var onResumed: ((Int) -> Void)?

    // MARK: Going on after a license or credit

    /// A license or a balance that landed before `restore`.
    private var heldLicense = false
    private var heldCredit: LoopResume.Floor?

    /// Whether any loop waits for credit.
    var waitsForCredit: Bool {
        loops.contains { LoopResume.waits(for: .noCredit, active: $0.active, pausedFor: $0.pauseCause, endsAt: $0.endsAt) }
    }

    /// The app is unlocked: the loops that stopped for a license go on.
    func licenseUnlocked() {
        guard restored else { heldLicense = true; return }
        goOn(loops.filter {
            LoopResume.waits(for: .license, active: $0.active, pausedFor: $0.pauseCause, endsAt: $0.endsAt)
        }.map(\.id))
    }

    /// The account's balance, each time the gateway says it. The loops that
    /// stopped for want of credit go on once it has risen.
    func creditSeen(remaining: Double, bought: Double) {
        creditSeen(LoopResume.Floor(remaining: remaining, bought: bought))
    }

    /// The account as last read, kept across restarts.
    private static let creditKey = "notch_loop_credit_seen"
    private static var lastCredit: LoopResume.Floor? {
        get {
            UserDefaults.standard.data(forKey: creditKey) // internal-state: baseline for loops waiting for credit
                .flatMap { try? JSONDecoder().decode(LoopResume.Floor.self, from: $0) }
        }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: creditKey) } // internal-state: baseline for loops waiting for credit
    }

    private func creditSeen(_ now: LoopResume.Floor) {
        if Self.lastCredit != now { Self.lastCredit = now }
        guard restored else { heldCredit = now; return }
        var ready: [UUID] = []
        var changed = false
        for i in loops.indices where LoopResume.waits(
            for: .noCredit, active: loops[i].active, pausedFor: loops[i].pauseCause, endsAt: loops[i].endsAt) {
            let seen = LoopResume.credit(now, floor: loops[i].creditFloor)
            if seen.resumes {
                ready.append(loops[i].id)
            } else if loops[i].creditFloor != seen.floor {
                loops[i].creditFloor = seen.floor
                changed = true
            }
        }
        if changed { persist() }
        goOn(ready)
    }

    /// Each keeps its schedule (`unpause`): a round missed meanwhile is not
    /// run now.
    private func goOn(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            // A later failure is news again.
            if let i = loops.firstIndex(where: { $0.id == id }) { loops[i].failingSince = nil }
            unpause(id)
        }
        onResumed?(ids.count)
    }

    /// A round on the thread just ended, so the thread is free. Rounds held
    /// back while it streamed (due now, or within the fallback wait) run now,
    /// one at a time: the first one to start makes the thread busy again, and
    /// the rest wait for its finish.
    private func runHeldRounds(onThread threadID: UUID) {
        for loop in loops where loop.threadID == threadID && loop.isWaiting {
            let due = loop.nextRoundAt ?? Date()
            if due.timeIntervalSinceNow <= Self.firstRoundFallback {
                schedule(loop.id, at: Date())
            }
        }
    }

    /// The Stop in the loop's ⌘ card. A round already streaming finishes; no
    /// further round starts.
    func stop(_ id: UUID, file: String = #fileID, line: Int = #line) {
        guard isActive(id) else { return }
        LoopLog.write("stop \(LoopLog.short(id)) from \(file):\(line)")
        end(id, failed: false, reason: .stopped)
    }

    /// The Continue in a stopped loop's ⌘ card. The next round runs now.
    /// `turns` rebuilds a loop thread that has no record (see `menuInfo`).
    func resume(_ id: UUID, threadID: UUID? = nil, turns: [NotchModel.Turn] = [],
                file: String = #fileID, line: Int = #line) {
        if loop(for: id) == nil, let threadID,
           let rounds = turns.compactMap(\.loopRound).max(),
           let prompt = turns.first(where: { $0.role == "user" })?.text {
            loops.append(ChatLoop(id: id, threadID: threadID, prompt: prompt,
                                  intervalMinutes: LoopInterval.lastMinutes,
                                  startedAt: Date(), rounds: rounds,
                                  roundStartedAt: nil, active: false))
        }
        guard let i = loops.firstIndex(where: { $0.id == id }), !loops[i].active
        else { return }
        LoopLog.write("continue \(LoopLog.short(id)) from \(file):\(line)")
        loops[i].active = true
        loops[i].failed = false
        loops[i].dismissed = false
        loops[i].pausedSlot = nil
        loops[i].endReason = nil
        loops[i].endNote = nil
        loops[i].pauseCause = nil
        loops[i].creditFloor = nil
        loops[i].startedAt = Date()
        persist()
        schedule(id, at: Date())
    }

    /// The Routines switch's off. Like Stop — a round already streaming
    /// finishes — but the slot the next round was due in is kept for `unpause`.
    func pause(_ id: UUID, reason: LoopEndReason = .paused,
               file: String = #fileID, line: Int = #line) {
        guard let loop = loop(for: id), loop.active else { return }
        LoopLog.write("pause \(LoopLog.short(id)) reason=\(reason.rawValue) from \(file):\(line)")
        let slot = loop.retry?.slot ?? loop.nextRoundAt
            ?? loop.roundStartedAt.map { $0.addingTimeInterval(loop.interval) }
            ?? Date().addingTimeInterval(loop.interval)
        end(id, failed: false, reason: reason)
        guard let i = loops.firstIndex(where: { $0.id == id }) else { return }
        loops[i].pausedSlot = slot
        persist()
    }

    /// The Routines switch's on. Unlike Continue, nothing runs now: the next
    /// round is the paused schedule's next slot.
    func unpause(_ id: UUID, file: String = #fileID, line: Int = #line) {
        guard let i = loops.firstIndex(where: { $0.id == id }), !loops[i].active
        else { return }
        LoopLog.write("unpause \(LoopLog.short(id)) from \(file):\(line)")
        let next = loops[i].slot == nil
            ? LoopInterval.nextSlot(from: loops[i].pausedSlot, minutes: loops[i].intervalMinutes)
            : nextRound(of: loops[i])
        loops[i].active = true
        loops[i].failed = false
        loops[i].dismissed = false
        loops[i].pausedSlot = nil
        loops[i].endReason = nil
        loops[i].endNote = nil
        loops[i].pauseCause = nil
        loops[i].creditFloor = nil
        loops[i].startedAt = Date()
        schedule(id, at: next)
    }

    /// manage_loop's delete: the loop stops if it is running and leaves the
    /// task list and Routines, on or off. The thread stays in Recent.
    func delete(_ id: UUID, file: String = #fileID, line: Int = #line) {
        LoopLog.write("delete \(LoopLog.short(id)) from \(file):\(line)")
        if isActive(id) { end(id, failed: false, reason: .stopped) }
        // Deleted while it waited for a license or credit: it waits no more.
        if let i = loops.firstIndex(where: { $0.id == id }) { loops[i].pauseCause = nil }
        dismiss(id)
    }

    /// Drop a finished loop's row from the task list. The thread stays in
    /// Recent and can still continue the loop.
    func dismiss(_ id: UUID) {
        guard let i = loops.firstIndex(where: { $0.id == id }), !loops[i].active
        else { return }
        loops[i].dismissed = true
        persist()
    }

    /// The thread was deleted from Recent: its stopped loops go with it. A
    /// running loop keeps running and starts the thread again.
    func forgetStopped(onThread threadID: UUID) {
        let gone = loops.filter { $0.threadID == threadID && !$0.active }
        guard !gone.isEmpty else { return }
        for loop in gone {
            timers[loop.id]?.cancel()
            timers[loop.id] = nil
            LoopLog.write("forget \(LoopLog.short(loop.id)) (thread deleted)")
            if loop.attached?.images.isEmpty == false { LoopAttachments.deleteImages(of: loop.id) }
            looked[loop.id] = nil
        }
        loops.removeAll { $0.threadID == threadID && !$0.active }
        persist()
    }

    /// The header chip's new pick. A waiting loop restarts its wait from now, or
    /// from its slot if it keeps to one (`LoopInterval.nextRound`); a round
    /// already streaming keeps going and uses the new gap after it.
    func setInterval(_ id: UUID, minutes: Int) {
        guard LoopInterval.typedRange.contains(minutes),
              let i = loops.firstIndex(where: { $0.id == id }), loops[i].active
        else { return }
        LoopInterval.remember(minutes)
        loops[i].intervalMinutes = minutes
        loops[i].retry = nil
        persist()
        LoopLog.write("interval \(LoopLog.short(id)) every=\(minutes)m")
        if loops[i].isWaiting { schedule(id) }
    }

    /// Change what a loop's rounds run. The loop keeps its id, thread, count
    /// and schedule.
    func setPrompt(_ id: UUID, prompt: String) {
        guard let i = loops.firstIndex(where: { $0.id == id }), loops[i].active else { return }
        loops[i].prompt = prompt
        persist()
        LoopLog.write("prompt \(LoopLog.short(id)) chars=\(prompt.count)")
    }

    /// manage_loop's amend: add a standing rule, or replace rule `index`
    /// (0-based). The loop keeps its id, thread, rounds and schedule. Works on
    /// a paused loop too, so a rule can be set before it is turned back on.
    @discardableResult
    func amend(_ id: UUID, rule: String, userWords: String, replacing index: Int? = nil) -> Bool {
        guard let i = loops.firstIndex(where: { $0.id == id }) else { return false }
        let new = LoopRule(text: rule, userWords: userWords, addedAt: Date())
        if let index {
            guard loops[i].rules.indices.contains(index) else { return false }
            loops[i].rules[index] = new
        } else {
            loops[i].rules.append(new)
        }
        persist()
        LoopLog.write("amend \(LoopLog.short(id)) rule #\((index ?? loops[i].rules.count - 1) + 1) chars=\(rule.count)")
        return true
    }

    /// manage_loop's stop. Notchi does not end a loop: it pauses it, keeps the
    /// slot its next round was due in, and says on the card and in a banner
    /// which words of the user's it acted on. The user's switch or Continue
    /// turns it back on.
    func pauseByNotchi(_ id: UUID, userWords: String,
                       file: String = #fileID, line: Int = #line) {
        guard let loop = loop(for: id), loop.active else { return }
        pause(id, reason: .pausedByNotchi, file: file, line: line)
        guard let i = loops.firstIndex(where: { $0.id == id }) else { return }
        loops[i].endNote = userWords
        persist()
        LoopLog.write("pausedByNotchi \(LoopLog.short(id)) words=\"\(userWords.prefix(80))\"")
        notify(loop, subtitle: L("notify.loop.pausedByNotchi", String(userWords.prefix(60))),
               silent: false, answer: "")
    }

    private func end(_ id: UUID, failed: Bool, reason: LoopEndReason) {
        timers[id]?.cancel()
        timers[id] = nil
        guard let i = loops.firstIndex(where: { $0.id == id }) else { return }
        loops[i].active = false
        loops[i].failed = failed
        loops[i].endReason = reason
        loops[i].nextRoundAt = nil
        loops[i].retry = nil
        if let started = loops[i].roundStartedAt {
            loops[i].lastRoundDuration = Date().timeIntervalSince(started)
        }
        loops[i].roundStartedAt = nil
        persist()
        LoopLog.write("end \(LoopLog.short(id)) reason=\(reason.rawValue) after \(loops[i].rounds) rounds")
    }

    /// The loop's next planned time. A round that ran a little early, right
    /// after the answer before it (`runHeldRounds`), took the slot it was for.
    private func nextRound(of loop: ChatLoop) -> Date {
        LoopInterval.nextRound(slot: loop.slot, minutes: loop.intervalMinutes,
                               weekdaysOnly: loop.weekdaysOnly,
                               after: loop.lastRoundStartedAt?.addingTimeInterval(Self.firstRoundFallback))
    }

    private func schedule(_ id: UUID, after delay: TimeInterval? = nil, at date: Date? = nil) {
        guard let i = loops.firstIndex(where: { $0.id == id }), loops[i].active else { return }
        var next = date ?? delay.map { Date().addingTimeInterval($0) } ?? nextRound(of: loops[i])
        if loops[i].weekdaysOnly, Calendar.current.isDateInWeekend(next) {
            if loops[i].slot != nil {
                next = nextRound(of: loops[i])
            } else {
                while Calendar.current.isDateInWeekend(next) {
                    next = Calendar.current.date(byAdding: .day, value: 1, to: next) ?? next.addingTimeInterval(86400)
                }
            }
        }
        loops[i].nextRoundAt = next
        // A daily loop keeps the time of the first round it waits for.
        if loops[i].slot == nil, loops[i].intervalMinutes == 1440, loops[i].retry == nil { loops[i].slot = next }
        persist()
        timers[id]?.cancel()
        timers[id] = Task { [weak self] in
            do { try await LoopInterval.wait(until: next) } catch { return }
            await self?.readAhead(id)
            guard !Task.isCancelled else { return }
            self?.fire(id)
        }
    }

    /// The thread and the state of its last session, read from disk off the
    /// main thread before `fire` asks for them there.
    private func readAhead(_ id: UUID) async {
        guard let loop = loops.first(where: { $0.id == id }) else { return }
        let thread = loop.threadID
        if let attached = loop.attached {
            looked[id] = await Task.detached(priority: .userInitiated) { attached.look(loopID: id) }.value
        }
        await Task.detached(priority: .userInitiated) {
            NotchModel.readAhead(thread)
            _ = ThreadTrajectory.shared.sessionState(thread: thread, key: "")
        }.value
    }

    #if DEBUG
    /// `FeatureSelfCheck`: the waiting round is due.
    func checkFire(_ id: UUID) {
        timers[id]?.cancel()
        fire(id)
    }

    /// `FeatureSelfCheck`: as after a restart.
    func checkReload() {
        timers.values.forEach { $0.cancel() }
        timers = [:]; looked = [:]; loops = []
        loadFromDisk()
    }
    #endif

    /// What `readAhead` found of each loop's attachments, for the round that
    /// starts next.
    private var looked: [UUID: LoopAttachments.Found] = [:]

    /// The attachments of loop `id` as they are now; nil when it has none.
    func attachmentsNow(_ id: UUID) -> LoopAttachments.Found? {
        guard let attached = loop(for: id)?.attached else { return nil }
        return looked.removeValue(forKey: id) ?? attached.look(loopID: id)
    }

    private func persist() {
        // A round in flight is stored as not yet run and due when it started:
        // if the app quits mid-round, the same round runs again at launch
        // instead of the loop skipping to one interval later.
        let records: [Record] = loops.map { loop in
            Record(id: loop.id, threadID: loop.threadID, prompt: loop.prompt,
                   intervalMinutes: loop.intervalMinutes,
                   startedAt: loop.startedAt,
                   rounds: loop.isRunning ? max(loop.rounds - 1, 0) : loop.rounds,
                   lastRoundDuration: loop.lastRoundDuration,
                   nextRoundAt: loop.roundStartedAt ?? loop.nextRoundAt,
                   active: loop.active, failed: loop.failed,
                   dismissed: loop.dismissed, endsAt: loop.endsAt,
                   weekdaysOnly: loop.weekdaysOnly, pausedSlot: loop.pausedSlot,
                   endReason: loop.active ? nil : loop.endReason,
                   pageSlug: loop.pageSlug, pageTitle: loop.pageTitle,
                   rules: loop.rules.isEmpty ? nil : loop.rules,
                   endNote: loop.active ? nil : loop.endNote,
                   pauseCause: loop.active ? nil : loop.pauseCause,
                   creditFloor: loop.active ? nil : loop.creditFloor,
                   slot: loop.slot, attached: loop.attached, retry: loop.retry,
                   quiet: loop.quiet.isEmpty ? nil : loop.quiet)
        }
        guard let encoded = try? JSONEncoder().encode(records) else {
            LoopLog.write("save failed: could not encode \(records.count) loops")
            return
        }
        var data = encoded
        if !unreadable.isEmpty,
           var array = (try? JSONSerialization.jsonObject(with: encoded)) as? [Any] {
            array.append(contentsOf: unreadable)
            if let merged = try? JSONSerialization.data(withJSONObject: array) { data = merged }
        }
        UserDefaults.standard.set(data, forKey: Self.persistKey)
    }

    private func fire(_ id: UUID) {
        timers[id] = nil
        guard let i = loops.firstIndex(where: { $0.id == id }), loops[i].active,
              !loops[i].isRunning else { return }
        // A weekday skip can carry the next round past the end date.
        if let endsAt = loops[i].endsAt, Date() > endsAt {
            let loop = loops[i]
            end(id, failed: false, reason: .endDate)
            notify(loop, subtitle: L("notify.loop.endDate", loop.rounds), silent: false, answer: "")
            return
        }
        let threadID = loops[i].threadID
        // Another round (a follow-up, or another loop's round) is streaming on
        // the thread: let it finish. Its finish runs this round
        // (`runHeldRounds`); this is only the fallback if that never lands.
        // A round this manager just started counts too: it is not in the
        // chat pipeline's in-flight list until its submit has run.
        let siblingRunning = loops.contains {
            $0.threadID == threadID && $0.id != id && $0.isRunning
        }
        if siblingRunning || isThreadBusy?(threadID) == true {
            LoopLog.write("fire \(LoopLog.short(id)) held: thread busy")
            schedule(id, after: Self.firstRoundFallback)
            return
        }
        // Late enough to be the planned round itself.
        if let retry = loops[i].retry, Date() >= retry.slot.addingTimeInterval(-60) { loops[i].retry = nil }
        loops[i].rounds += 1
        loops[i].roundStartedAt = Date()
        loops[i].lastRoundStartedAt = loops[i].roundStartedAt
        loops[i].nextRoundAt = nil
        persist()
        let loop = loops[i]
        // The round answered and its answer was saved, and the app quit before
        // the round was recorded here: it is done, not run again.
        let key = ThreadTrajectory.loopSessionKey(loopID: id, round: loop.rounds)
        if ThreadTrajectory.shared.sessionState(thread: threadID, key: key) == .ended {
            LoopLog.write("fire \(LoopLog.short(id)) round #\(loop.rounds) had ended before the restart; not run again")
            roundFinished(threadID: threadID, loopID: id, loopRound: loop.rounds, failed: false)
            return
        }
        if runRound?(threadID, loop.prompt, loop.rounds, id) == true {
            LoopLog.write("fire \(LoopLog.short(id)) round #\(loop.rounds) started")
            return
        }
        // The round could not start (an answer still streaming on screen, an
        // archive that hasn't caught up). A missed round is not a dead loop:
        // give the round number back and try again shortly.
        guard let j = loops.firstIndex(where: { $0.id == id }) else { return }
        loops[j].rounds -= 1
        loops[j].roundStartedAt = nil
        LoopLog.write("fire \(LoopLog.short(id)) could not start; retry in \(Int(Self.firstRoundFallback))s")
        schedule(id, after: Self.firstRoundFallback)
    }

    private func notify(_ loop: ChatLoop, subtitle: String, silent: Bool,
                        answer: String) {
        var answer = answer
        if reportsInMainThread?(loop.threadID) == true {
            // An ordinary round: the screened report banners instead.
            if subtitle.isEmpty { return }
            // A pause or end banner names the loop's task, not the raw output.
            answer = ""
        }
        NotificationService.shared.postAnswerReady(
            threadID: loop.threadID, title: nil, question: loop.prompt,
            answer: answer, subtitle: subtitle, silent: silent)
    }
}

// MARK: - Interval card

/// The interval chip's card: a minutes field on top, then the presets, then —
/// when the compose chip opened it — a row that lifts `/loop` without wiping
/// the prompt. A menu card never takes key focus (`MenuCardPanel`), so the
/// field reads keys through a local monitor while the card is up and the
/// prompt under it never sees them.
struct LoopIntervalMenu: View {
    let selected: Int
    let onSelect: (Int) -> Void
    let onDone: () -> Void
    /// Lifts the armed loop and keeps whatever is already in the prompt. Nil
    /// on a loop already running — that one stops from its own Stop, not here.
    var onClear: (() -> Void)? = nil

    /// The number the caret sits in — digits only. The unit is its own segment
    /// at the field's trailing edge, so a Delete takes a digit, never the unit.
    @State private var digits = ""
    @State private var unit: LoopUnit = .minutes
    /// The seeded value, not yet edited: the first digit or Delete replaces it
    /// whole, the way a selected field behaves.
    @State private var pristine = true
    @State private var highlight: Int? = nil
    @State private var keyMonitor: Any? = nil
    @State private var caretOn = true

    enum LoopUnit: Character {
        case minutes = "m", hours = "h", days = "d"

        var label: String {
            switch self {
            case .minutes: return L("loop.minutes")
            case .hours:   return L("loop.hours")
            case .days:    return L("loop.days")
            }
        }

        var factor: Int {
            switch self {
            case .minutes: return 1
            case .hours:   return 60
            case .days:    return 1440
            }
        }
    }

    private var parsed: Int? {
        guard let n = Int(digits), n > 0 else { return nil }
        let minutes = n * unit.factor
        return LoopInterval.typedRange.contains(minutes) ? minutes : nil
    }
    private var valid: Bool { digits.isEmpty || parsed != nil }
    private var offIndex: Int { LoopInterval.presets.count }
    private var rowCount: Int { LoopInterval.presets.count + (onClear == nil ? 0 : 1) }

    private var matchingPreset: Int? {
        parsed.flatMap { LoopInterval.presets.firstIndex(of: $0) }
    }

    private var width: CGFloat {
        var titles: [(String, String?)] = LoopInterval.presets.map {
            (LoopInterval.short($0), String?.none)
        }
        let unitWidest = [LoopUnit.minutes, .hours, .days]
            .max(by: { $0.label.count < $1.label.count })?.label
        titles.append(("0000", unitWidest))
        if onClear != nil { titles.append((L("loop.off"), nil)) }
        return MenuCard.width(titles: titles)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
            field
                .padding(.bottom, 3)
            ForEach(Array(LoopInterval.presets.enumerated()), id: \.offset) { index, minutes in
                MenuCardRow(title: LoopInterval.short(minutes),
                            selected: rowSelected(index),
                            onHoverIn: { highlight = index },
                            action: { pick(minutes) })
            }
            if onClear != nil {
                MenuCardRow(title: L("loop.off"),
                            selected: highlight == offIndex,
                            onHoverIn: { highlight = offIndex },
                            action: { onClear?() })
                    .padding(.top, 3)
            }
        }
        .padding(MenuCard.cardPad)
        .frame(width: width, alignment: .leading)
        .onAppear {
            seedField()
            installKeyMonitor()
        }
        .onDisappear(perform: removeKeyMonitor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("loop.chip.help"))
    }

    private func rowSelected(_ index: Int) -> Bool {
        if let highlight { return highlight == index }
        return matchingPreset == index
    }

    /// Settings' recessed field (`recessedSurface`, lit — it holds the keyboard
    /// while the card is up) at the card's row height. It opens on the interval
    /// already in effect, so the field is never a blank slot: digits at the
    /// caret, unit pinned to the trailing edge, switched with m / h / d.
    private var field: some View {
        HStack(spacing: 0) {
            Text(digits)
                .font(.sf(MenuCard.fontSize))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(valid ? Tokens.text1 : Tokens.danger)
            Rectangle()
                .fill(Tokens.text1)
                .frame(width: 1.5, height: 13)
                .opacity(caretOn ? 1 : 0)
                .padding(.leading, 1)
            Spacer(minLength: 8)
            Text(unit.label)
                .font(.sf(MenuCard.fontSize))
                .foregroundStyle(Tokens.text3)
        }
        .padding(.horizontal, 10)
        .frame(height: MenuCard.rowHeight)
        .recessedSurface(in: RoundedRectangle.control, lit: true)
        .accessibilityLabel(L("loop.chip.help"))
        .accessibilityValue("\(digits) \(unit.label)")
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 530_000_000)
                caretOn.toggle()
            }
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods.isDisjoint(with: [.command, .control, .option]) else { return event }
            switch event.keyCode {
            case 51, 117:                    // Delete / Forward Delete
                if pristine { digits = "" } else if !digits.isEmpty { digits.removeLast() }
                pristine = false
                highlight = nil
                return nil
            case 36, 76: commit(); return nil // Return / keypad Enter
            case 53: onDone(); return nil     // Esc
            case 126: step(-1); return nil    // ↑
            case 125: step(1); return nil     // ↓
            default:
                guard let raw = event.charactersIgnoringModifiers, let c = raw.first, c.isASCII
                else { return event }
                if c.isNumber {
                    if pristine { digits = "" }
                    pristine = false
                    if digits.count < 4 { digits.append(c) }
                    highlight = nil
                    return nil
                }
                if let key = c.lowercased().first, let picked = LoopUnit(rawValue: key) {
                    unit = picked
                    pristine = false
                    highlight = nil
                    return nil
                }
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    private func pick(_ minutes: Int) {
        LoopInterval.remember(minutes)
        onSelect(minutes)
    }

    private func commit() {
        // A row under the pointer (or the arrow keys) is the pick; typing into
        // the field drops the highlight, so the field wins after an edit.
        if let h = highlight {
            if h == offIndex { onClear?() } else { pick(LoopInterval.presets[h]) }
            return
        }
        if let value = parsed {
            pick(value)
            return
        }
        if !digits.isEmpty {
            Haptics.alignment()
            return
        }
        onDone()
    }

    /// Arrow keys walk the presets and mirror the highlighted one into the
    /// field, so Return commits what the field reads.
    private func step(_ delta: Int) {
        MenuHoverScope.keyboardMoved()
        let current = highlight ?? matchingPreset ?? -1
        let next = min(max(current + delta, 0), rowCount - 1)
        highlight = next
        if next < LoopInterval.presets.count { setField(LoopInterval.presets[next]) }
    }

    private func seedField() { setField(selected) }

    /// Split minutes into the coarsest whole unit it fits: 1440 → `1 day`,
    /// 360 → `6 hr`, 90 → `90 min`.
    private func setField(_ minutes: Int) {
        if minutes % 1440 == 0 { digits = "\(minutes / 1440)"; unit = .days }
        else if minutes % 60 == 0 { digits = "\(minutes / 60)"; unit = .hours }
        else { digits = "\(minutes)"; unit = .minutes }
        pristine = true
    }
}

/// The compose chip's card, glass already on. Live loops reuse `LoopIntervalMenu`
/// without `onClear` — stopping is its own control.
struct LoopIntervalMenuCard: View {
    let selected: Int
    let onSelect: (Int) -> Void
    let onDone: () -> Void
    var onClear: (() -> Void)? = nil

    var body: some View {
        LoopIntervalMenu(selected: selected, onSelect: onSelect, onDone: onDone,
                         onClear: onClear)
            .preferredColorScheme(.dark)
            .menuCardBackground()
    }
}

/// Quiet header control for a loop already running. Hover brightens it so it
/// reads as a chip, not a label; the card is the compose interval menu.
struct LoopScheduleChip: View {
    let minutes: Int
    @Binding var open: Bool
    let onSelect: (Int) -> Void

    @State private var hovering = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                PhosphorIcon(mark: PhosphorIcons.loop, size: 11)
                Text(L("loop.every", LoopInterval.short(minutes)))
                    .monospacedDigit()
            }
            .font(.sf(Tokens.TypeSize.meta))
            .foregroundStyle(hovering ? Tokens.text2 : Tokens.text4)
            .lineLimit(1)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(L("loop.change"))
        .modifier(MenuCardWindow(
            open: open,
            onDismiss: { _ in open = false },
            card: {
                AnyView(LoopIntervalMenuCard(
                    selected: minutes,
                    onSelect: { value in
                        onSelect(value)
                        open = false
                    },
                    onDone: { open = false }))
            }))
    }
}

// MARK: - Round column

/// A loop record's right column: one row per round, plus any follow-up typed
/// between rounds. Each row is a `RailTick`; the round's name shows as a
/// tooltip.
///
/// The column is *sticky*: it rides the visible top of the record instead of
/// the record's layout top, so a round taller than the viewport doesn't carry
/// the round list off screen. Mount it as a `.overlay(alignment: .topTrailing)`
/// on the record body, with the body padded by `width` + its gutter — the
/// overlay's frame is the travel the column slides along. See
/// `StickyColumn`.
struct LoopRoundSidebar: View {
    struct Item: Identifiable {
        let id: Int
        let title: String
        var isFollowUp = false
        var running = false
    }

    static let width: CGFloat = RailTick.hitWidth

    let items: [Item]
    let selected: Int
    let onSelect: (Int) -> Void

    private static var rowStride: CGFloat { RailTick.rowHeight }

    /// The column's laid-out height for `rows` rounds. The record reserves this
    /// much height so a short round can't let the column hang off its bottom.
    static func height(rows: Int) -> CGFloat {
        CGFloat(max(rows, 1)) * rowStride
    }

    @Environment(\.stickyScrollTopInset) private var stickyTopInset
    /// The tick under the pointer, by index into `items`.
    @State private var hoveredIndex: Int?

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                LoopRoundSidebarRow(item: item, selected: item.id == selected,
                                    hoverDistance: hoveredIndex.map { abs($0 - index) },
                                    onHover: { inside in
                                        if inside { hoveredIndex = index }
                                        else if hoveredIndex == index { hoveredIndex = nil }
                                    }) {
                    withAnimation(.easeOut(duration: 0.16)) { onSelect(item.id) }
                }
            }
        }
        .frame(width: Self.width, alignment: .topTrailing)
        .modifier(StickyColumn(rows: items.count, topInset: stickyTopInset))
    }
}

/// Holds the round column at the visible top of the record it overlays.
/// `bounds(of: .scrollView)` hands back the thread scroller's visible rect in
/// the overlay's own coordinates, so a positive `minY` is exactly the slice of
/// the record that has scrolled up past the viewport top — push the column down
/// by that much, plus the host's dissolve band (`stickyScrollTopInset`).
///
/// Clamped at both ends: never above the record's top, and never past the point
/// where the column's own bottom reaches the record's, so it leaves with the
/// record instead of hanging off it. Returns 0 where there is no scroller —
/// then the column sits at the record's top.
private struct StickyColumn: ViewModifier {
    let rows: Int
    let topInset: CGFloat

    func body(content: Content) -> some View {
        GeometryReader { geo in
            content.offset(y: offset(in: geo))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .frame(width: LoopRoundSidebar.width)
    }

    private func offset(in geo: GeometryProxy) -> CGFloat {
        guard let visible = geo.bounds(of: .scrollView) else { return 0 }
        let travel = max(geo.size.height - LoopRoundSidebar.height(rows: rows), 0)
        return min(max(visible.minY + topInset, 0), travel)
    }
}

private struct LoopRoundSidebarRow: View {
    let item: LoopRoundSidebar.Item
    let selected: Bool
    let hoverDistance: Int?
    let onHover: (Bool) -> Void
    let action: () -> Void

    var body: some View {
        RailTick(selected: selected, hoverDistance: hoverDistance, alignment: .trailing,
                 onHover: onHover, action: action)
            .notchTooltip(item.title)
            .accessibilityLabel(item.title)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .accessibilityValue(item.running ? L("agent.thinking") : "")
            .id(item.id)
    }
}
