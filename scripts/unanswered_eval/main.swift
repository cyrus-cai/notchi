import Foundation

// The store of unanswered confirmations (UnansweredConfirmations.swift):
// expiry, restart, double click, deletion.
// swiftc -swift-version 5 -o /tmp/x scripts/unanswered_eval/main.swift NotchGlass/Sources/UnansweredConfirmations.swift

@MainActor func run() {
    var failed = 0
    func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { failed += 1 } }
    typealias Store = UnansweredConfirmations
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("unanswered-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let now = Date(), day: TimeInterval = 24 * 60 * 60
    let thread = UUID(), turn = UUID()

    var store = Store(file: file)
    let a = UUID()
    store.add(id: a, threadID: thread, turnID: turn, question: "\n  rm -rf old \nsecond", isTask: false)
    check("first line is the title", store.waiting(turn: turn).map(\.title) == ["rm -rf old"])
    check("a long title is cut", Store.title(String(repeating: "x", count: 200))?.count == 81)
    check("an empty question leaves nothing", Store.title(" \n ") == nil)

    // Restart.
    store = Store(file: file)
    check("kept across a restart", store.waiting(thread: thread).map(\.id) == [a])

    // Double click, and a click from inside the start.
    var started = 0
    store.start = { entry in started += 1; check("no second start while starting", !store.resume(entry.id)); return true }
    check("first click starts", store.resume(a))
    check("second click does not", !store.resume(a))
    check("one round", started == 1)
    check("the line is gone", store.waiting().isEmpty)
    check("state kept for the Approvals tab", store.state(a) == .continued)
    store.dismiss(a)
    check("a continued one cannot be dismissed", store.state(a) == .continued)
    store = Store(file: file)
    store.start = { _ in started += 1; return true }
    check("not offered again after a restart", !store.resume(a) && started == 1)

    // Busy, and a round that did not start.
    let b = UUID()
    store.add(id: b, threadID: thread, turnID: turn, question: "b", isTask: true)
    store.busy = { $0 == thread }
    check("nothing starts while the thread is busy", !store.resume(b) && started == 1 && store.state(b) == .waiting)
    store.busy = { _ in false }
    store.start = { _ in false }
    check("put back when no round started", !store.resume(b) && store.state(b) == .waiting)
    store.start = { _ in store.forget(thread: thread); return false }
    check("thread gone: the line goes", !store.resume(b) && store.state(b) == nil)

    // Expiry.
    store.start = { _ in started += 1; return true }
    let c = UUID()
    store.add(id: c, threadID: thread, turnID: turn, question: "c", isTask: false, now: now)
    check("waits just under a day", store.waiting(now: now.addingTimeInterval(day - 1)).map(\.id) == [c])
    check("gone after a day", store.waiting(now: now.addingTimeInterval(day)).isEmpty)
    check("an expired one does not start", !store.resume(c, now: now.addingTimeInterval(day)) && started == 1)
    check("an expired one is not loaded", Store(file: file, now: now.addingTimeInterval(day)).entries.isEmpty)

    // The same thing twice, answered, dismissed, moved, cleared.
    let d = UUID(), other = UUID()
    store.add(id: d, threadID: thread, turnID: other, question: "c", isTask: false)
    check("the same question twice is one line", store.waiting(thread: thread).map(\.id) == [d])
    var redraws = 0
    store.moved = { redraws += 1; check("the rows see the line where it went", store.lines(under: turn) == [d]) }
    let rowBefore = store.lines(under: turn)
    store.move(from: other, to: turn)
    check("the row it moved to is told to draw again", redraws == 1 && rowBefore != store.lines(under: turn))
    check("the row it left has none", store.lines(under: other).isEmpty)
    store.move(from: UUID(), to: turn)
    check("a silent round without a line redraws nothing", redraws == 1)
    check("moved to the answer before", store.waiting(turn: turn).map(\.id) == [d])
    store.answered(threadID: UUID(), question: "c")
    check("an answer in another thread changes nothing", store.waiting().count == 1)
    store.answered(threadID: thread, question: "c")
    check("answered later: the line goes", store.waiting().isEmpty)
    let e = UUID()
    store.add(id: e, threadID: thread, turnID: turn, question: "e", isTask: false)
    store.dismiss(e)
    check("dismissed", store.waiting().isEmpty && store.state(e) == .dismissed && !store.resume(e))
    store.clear(since: now.addingTimeInterval(-3600))
    check("cleared with history", store.entries.isEmpty && Store(file: file).entries.isEmpty)
    let text = Store.instruction("rm")
    check("the instruction is no approval", text.hasPrefix("[Not from the user.") && text.contains("does not approve") && text.contains("was not run"))
    print(failed == 0 ? "all passed" : "\(failed) FAILED")
    exit(failed == 0 ? 0 : 1)
}
MainActor.assumeIsolated { run() }
