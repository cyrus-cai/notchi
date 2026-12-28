// Fixed-time loops on a simulated clock (`LoopInterval.nextRound`). Not part of
// the app target; see run.sh. The time zone is New York, for its clock changes.
import Foundation

enum Clock { nonisolated(unsafe) static var now = Date(); nonisolated(unsafe) static var online = true }
func L(_ key: String, _ args: CVarArg...) -> String { key }
enum NotchModel {
    struct Turn { var role = "user"; var text = ""; var loopRound: Int? }
    static func readAhead(_ thread: UUID) {}
}
enum PagesService { static let domain = "example.test" }
enum OpenAICompatAIService {
    struct ServiceError: Error { var isOutOfCredit = false, isLicenseRequired = false; var httpStatus: Int? }
}
final class ThreadTrajectory: Sendable {
    enum State { case none, ended }
    static let shared = ThreadTrajectory()
    static func loopSessionKey(loopID: UUID, round: Int) -> String { "" }
    func sessionState(thread: UUID, key: String) -> State { .none }
}
@MainActor final class NotificationService {
    static let shared = NotificationService()
    func postAnswerReady(threadID: UUID, title: String?, question: String, answer: String, subtitle: String, silent: Bool) {}
}

var bad = 0
let f = DateFormatter()
f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE MM-dd HH:mm"
func at(_ s: String) -> Date {
    let p = DateFormatter(); p.locale = f.locale; p.dateFormat = "yyyy-MM-dd HH:mm"; return p.date(from: s)!
}
func check(_ what: String, _ got: [Date?], _ want: [String]) {
    let g = got.map { $0.map(f.string) ?? "nil" }
    print(g == want ? "ok    \(what)" : "FAIL  \(what)\n      got  \(g)\n      want \(want)")
    if g != want { bad += 1 }
}

@MainActor final class Sim {
    let m = ChatLoopManager(); let id = UUID()
    var ran: [Date] = []; var busy = false; var told: Date?
    init() {
        m.runRound = { [unowned self] _, _, _, _ in ran.append(Clock.now); return true }
        m.isThreadBusy = { [unowned self] _ in busy }
        m.onRoundFailed = { [unowned self] _, _, _, next in told = next }
        m.restore()
    }
    var next: Date? { m.loop(for: id)?.nextRoundAt }
    func start(_ first: String, _ minutes: Int, weekdays: Bool = false, ends: Date? = nil) {
        m.register(id: id, threadID: id, prompt: "p", minutes: minutes, firstRoundAt: at(first), endsAt: ends, weekdaysOnly: weekdays)
    }
    /// The round runs when due (or at `late`) and takes `minutes`.
    func round(_ minutes: Double = 3, late: String? = nil, failed: Bool = false, why: LoopFailure? = nil) {
        Clock.now = max(Clock.now, late.map(at) ?? next!)
        m.fire(id); finish(minutes, failed: failed, why: why)
    }
    func finish(_ minutes: Double, failed: Bool = false, why: LoopFailure? = nil) {
        Clock.now += minutes * 60
        m.roundFinished(threadID: id, loopID: id, loopRound: m.loop(for: id)?.rounds, failed: failed, failure: why)
    }
}
func days(_ from: String, _ n: Int) -> [String] {
    (0..<n).map { f.string(from: Calendar.current.date(byAdding: .day, value: $0, to: at(from))!) }
}

MainActor.assumeIsolated {
    @MainActor func sim(_ now: String) -> Sim { Clock.now = at(now); Clock.online = true
        UserDefaults.standard.removeObject(forKey: "notch_chat_loops"); return Sim() }

    var s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440)
    for _ in 0..<7 { s.round() }
    check("7 days of 3-minute rounds stay at 09:00", s.ran, days("2026-06-01 09:00", 7))

    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440)
    s.round(); s.round(late: "2026-06-02 11:00"); s.round()
    check("woken at 11:00: one catch-up, then 09:00", s.ran, ["Mon 06-01 09:00", "Tue 06-02 11:00", "Wed 06-03 09:00"])
    s.round(late: "2026-06-07 11:00")
    check("asleep for days: one catch-up", [s.ran.last!, s.next], ["Sun 06-07 11:00", "Mon 06-08 09:00"])

    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 60)
    s.round(150); s.round(5)
    check("a 150-minute round in an hourly loop: no burst", s.ran + [s.next!], ["Mon 06-01 09:00", "Mon 06-01 12:00", "Mon 06-01 13:00"])

    s = sim("2026-06-04 08:00"); s.start("2026-06-04 09:00", 1440, weekdays: true)
    for _ in 0..<4 { s.round() }
    check("weekdays: Friday to Monday, same time", s.ran, ["Thu 06-04 09:00", "Fri 06-05 09:00", "Mon 06-08 09:00", "Tue 06-09 09:00"])

    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440); s.round()
    Clock.now = at("2026-06-03 14:00"); s.m.pause(s.id); Clock.now = at("2026-06-05 15:20"); s.m.unpause(s.id)
    check("off for two days, on again", [s.next], ["Sat 06-06 09:00"])
    s.m.pause(s.id); Clock.now = at("2026-06-05 16:00"); s.m.resume(s.id); s.round()
    check("Continue runs now, then 09:00", [s.ran.last!, s.next], ["Fri 06-05 16:00", "Sat 06-06 09:00"])
    Clock.now = at("2026-06-06 09:00"); s.m.fire(s.id); Clock.now += 120
    let again = ChatLoopManager(); again.restore()
    check("quit mid-round: that round again, slot kept", [again.loop(for: s.id)?.nextRoundAt, again.loop(for: s.id)?.slot], ["Sat 06-06 09:00", "Mon 06-01 09:00"])

    s = sim("2026-03-06 08:00"); s.start("2026-03-06 09:00", 1440)
    for _ in 0..<4 { s.round() }
    check("clocks go forward: still 09:00", s.ran, days("2026-03-06 09:00", 4))
    s = sim("2026-10-30 08:00"); s.start("2026-10-30 09:00", 1440)
    for _ in 0..<4 { s.round() }
    check("clocks go back: still 09:00", s.ran, days("2026-10-30 09:00", 4))
    s = sim("2026-03-07 02:00"); s.start("2026-03-07 02:30", 1440)
    for _ in 0..<3 { s.round() }
    check("a time the clocks skip moves for one day", s.ran, ["Sat 03-07 02:30", "Sun 03-08 03:30", "Mon 03-09 02:30"])

    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440)
    s.round(failed: true, why: .upstream)
    check("failed: the next one is the slot, and the user is told so", [s.next, s.told], ["Tue 06-02 09:00", "Tue 06-02 09:00"])
    Clock.online = false; s.round(failed: true, why: .network); Clock.online = true
    check("failed offline: again at once", [s.next], ["Tue 06-02 09:03"])
    s.round(); check("then the slot", [s.next], ["Wed 06-03 09:00"])
    s.round(failed: true, why: .license); Clock.now = at("2026-06-04 12:00"); s.m.licenseUnlocked()
    check("paid later: goes on at the slot", [s.next], ["Fri 06-05 09:00"])

    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440)
    s.busy = true; Clock.now = s.next!; s.m.fire(s.id)
    check("thread busy: a minute later", [s.next], ["Mon 06-01 09:01"])
    s.busy = false; s.round(); check("then the slot", [s.next], ["Tue 06-02 09:00"])
    Clock.now = at("2026-06-02 08:59") + 20; s.m.roundFinished(threadID: s.id, loopID: s.id, loopRound: nil, failed: false)
    s.m.fire(s.id); s.finish(0.2)
    check("run just before its slot: not run again in it", [s.next], ["Wed 06-03 09:00"])

    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440); s.round()
    s.m.setInterval(s.id, minutes: 360); check("daily to 6 hours", [s.next], ["Mon 06-01 15:00"])
    s.m.setInterval(s.id, minutes: 10); check("to 10 minutes: from now", [s.next], ["Mon 06-01 09:13"])
    s.round(); check("a short loop counts from the round's end", [s.next], ["Mon 06-01 09:26"])
    s.m.setInterval(s.id, minutes: 1440); check("back to daily", [s.next], ["Tue 06-02 09:00"])

    s = sim("2026-06-01 15:20"); s.m.register(id: s.id, threadID: s.id, prompt: "p", minutes: 1440); s.finish(3)
    check("daily, started now", [s.next], ["Tue 06-02 15:20"])
    s = sim("2026-06-01 15:20"); s.m.register(id: s.id, threadID: s.id, prompt: "p", minutes: 60); s.finish(3)
    check("hourly, started now: as before", [s.next], ["Mon 06-01 16:23"])
    s = sim("2026-06-01 08:00"); s.start("2026-06-01 09:00", 1440, ends: at("2026-06-03 09:00"))
    s.round(); s.round(); s.round()
    check("an end date on a slot: that round runs, then it ends", s.ran + [s.next], days("2026-06-01 09:00", 3) + ["nil"])

    func older(_ first: String, _ rounds: Int, _ next: String?, now: String) -> [Date?] {
        let slot = LoopInterval.slotOfOlderLoop(minutes: 1440, first: at(first), rounds: rounds, next: next.map(at), now: at(now))
        return [slot, next.map { LoopInterval.nextOfOlderLoop(slot: slot, minutes: 1440, next: at($0), now: at(now)) }]
    }
    check("older loop: back to its first time", older("2026-06-01 18:47", 18, "2026-06-19 20:06", now: "2026-06-19 06:00"), ["Mon 06-01 18:47", "Fri 06-19 18:47"])
    check("older loop between the two times: today's is not skipped", older("2026-06-01 18:47", 18, "2026-06-19 20:06", now: "2026-06-19 19:00"), ["Mon 06-01 18:47", "Fri 06-19 20:06"])
    check("older loop turned on again since: its time now", older("2026-06-15 14:10", 18, "2026-06-19 09:20", now: "2026-06-19 06:00"), ["Fri 06-19 09:20", "Fri 06-19 09:20"])
    check("older loop, off, no next time", older("2026-06-01 09:00", 1, nil, now: "2026-06-19 06:00"), ["Mon 06-01 09:00", nil].map { $0 ?? "nil" })
}
print(bad == 0 ? "all passed" : "\(bad) failed")
exit(bad == 0 ? 0 : 1)
