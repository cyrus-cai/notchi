// Checks for loops that go on by themselves after a license or credit lands
// (`LoopResume`, `ChatLoopManager.goOn`). Not part of the app target; run.sh
// compiles the real loop manager with the stubs below, in a throwaway home.
//
//   scripts/loop_resume_eval/run.sh

import Foundation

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
    func postAnswerReady(threadID: UUID, title: String?, question: String, answer: String,
                         subtitle: String, silent: Bool) {}
}

var bad = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok    \(what)" : "FAIL  \(what)")
    if !ok { bad += 1 }
}

// The rule alone.
let soon = Date().addingTimeInterval(3600), past = Date().addingTimeInterval(-1)
check(LoopResume.waits(for: .license, active: false, pausedFor: .license, endsAt: soon), "waits for its own cause")
check(!LoopResume.waits(for: .license, active: false, pausedFor: .noCredit, endsAt: nil), "a license does not start a credit loop")
check(!LoopResume.waits(for: .noCredit, active: false, pausedFor: .license, endsAt: nil), "credit does not start a license loop")
check(!LoopResume.waits(for: .license, active: false, pausedFor: nil, endsAt: nil), "no recorded cause: left alone")
check(!LoopResume.waits(for: .license, active: false, pausedFor: .license, endsAt: past), "past its end date: left alone")
func f(_ remaining: Double, _ bought: Double = 10) -> LoopResume.Floor { .init(remaining: remaining, bought: bought) }
check(!LoopResume.credit(f(0), floor: nil).resumes, "never read before: the first balance only sets the floor")
check(LoopResume.credit(f(5, 15), floor: f(0)).resumes, "0 to 5 goes on")
check(!LoopResume.credit(f(0.002), floor: f(0.002)).resumes, "the same small balance does not")
check(!LoopResume.credit(f(0), floor: f(-1)).resumes, "a debt repaid to 0 does not")
check(LoopResume.credit(f(3, 13), floor: f(4)).resumes, "bought 3 after a last reading of 4 goes on")
check(!LoopResume.credit(f(3), floor: f(4)).resumes, "spent from 4 to 3 does not")
check(LoopResume.credit(f(0.001), floor: f(0.002)).floor.remaining == 0.001, "the floor follows the balance down")

// The manager.
let all = (0..<6).map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }
let (license, credit, hand, ended, plain, held) = (all[0], all[1], all[2], all[3], all[4], all[5])

@MainActor func run(_ phase: String) {
    let m = ChatLoopManager.shared
    var ran = 0, resumed: [Int] = [], asked = 0
    m.runRound = { _, _, _, _ in ran += 1; return true }
    m.onResumed = { resumed.append($0) }
    m.onCreditNeeded = { asked += 1 }
    func see(_ remaining: Double, bought: Double = 10) { m.creditSeen(remaining: remaining, bought: bought) }
    func on(_ id: UUID) -> Bool { m.isActive(id) }

    if phase == "one" {
        m.restore()
        for id in all { m.register(id: id, threadID: id, prompt: "p", minutes: id == ended ? 0 : 60,
                                      endsAt: id == ended ? Date().addingTimeInterval(1.5) : nil) }
        func fail(_ id: UUID, _ why: LoopFailure) {
            m.roundFinished(threadID: id, loopID: id, loopRound: 1, failed: true, failure: why)
        }
        fail(license, .license); fail(credit, .noCredit); fail(ended, .license); fail(held, .license)
        m.pause(hand)
        fail(plain, .upstream)
        check(![license, credit, hand, ended, held].contains(where: on), "the failed and the hand-paused loops are off")
        check(on(plain), "an upstream failure does not pause a loop")
        check(asked == 1, "a loop out of credit asks for the balance once")
        see(0.002); see(0.002)
        check(!on(credit), "a balance too small for a round starts nothing")
        // Turned on by hand, then off again: the cause is gone.
        m.unpause(held); m.pause(held)
        check(m.loop(for: held)?.pauseCause == nil, "switching it by hand clears the cause")
    } else {
        // After a restart: a license and a top-up before the loops are armed.
        m.licenseUnlocked()
        check(!on(license), "nothing starts before the loops are restored")
        m.restore()
        check(on(license), "the license loop goes on after a restart")
        check(!on(credit), "the credit loop does not")
        check(!on(hand) && !on(held), "loops switched off by hand stay off")
        check(!on(ended), "the loop past its end date stays off")
        check(resumed == [1], "one line, for one loop")
        let next = m.loop(for: license)?.nextRoundAt ?? .distantPast
        check(next.timeIntervalSinceNow > 60, "its next round is its next slot, not now")
        m.licenseUnlocked()
        check(resumed == [1], "a second unlock starts nothing")
        see(0.002)
        check(!on(credit), "the floor survived the restart")
        see(5, bought: 15)
        check(on(credit) && resumed == [1, 1], "a top-up turns the credit loop on")
        see(9, bought: 15)
        check(resumed == [1, 1], "a second balance starts nothing")
        // Fails again at once: stays off until the balance rises again.
        m.roundFinished(threadID: credit, loopID: credit, loopRound: 2, failed: true, failure: .noCredit)
        see(9, bought: 15); see(9, bought: 15); see(8, bought: 15)
        check(!on(credit), "no flapping while the balance stays too low")
        // Paid before the account was read again.
        see(12, bought: 20)
        check(on(credit), "the next payment turns it on")
        see(4, bought: 20)
        m.roundFinished(threadID: credit, loopID: credit, loopRound: 3, failed: true, failure: .noCredit)
        see(3, bought: 23)
        check(on(credit), "a payment already in the first reading after the pause turns it on")
        m.roundFinished(threadID: credit, loopID: credit, loopRound: 4, failed: true, failure: .noCredit)
        see(0.002, bought: 23); see(0.002, bought: 23)
        check(!on(credit), "and still no flapping when that is too low")
        check(ran == 0, "no round ran at once")
    }
}

let phase = CommandLine.arguments.dropFirst().first ?? "one"
MainActor.assumeIsolated { run(phase) }
UserDefaults.standard.synchronize()
print(bad == 0 ? "\(phase): all passed" : "\(phase): \(bad) failed")
exit(bad == 0 ? 0 : 1)
