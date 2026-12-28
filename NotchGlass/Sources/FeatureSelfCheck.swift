#if DEBUG
import AppKit
import SwiftUI
import WebKit

/// `Notchi --check-features <folder> <port>`: retrying a question with
/// pictures, the panel's keys while an input method composes, and long
/// proactive messages. Only `scripts/feature-check.sh` runs it, on a copy of
/// the app under another name, with a model server of its own on this Mac.
@MainActor
enum FeatureSelfCheck {
    static func run(_ out: String, port: String) {
        guard Bundle.main.bundleIdentifier == "notchi-feature-check" else {
            print("run scripts/feature-check.sh")
            Foundation.exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var failed = false
            let check: (String, Bool, Any) -> Void = { name, ok, seen in
                print(ok ? "✓" : "✗", name, ok ? "" : seen)
                if !ok { failed = true }
            }
            // CHECK_ONLY="jobs,loops" runs only those.
            let only = ProcessInfo.processInfo.environment["CHECK_ONLY"]?.split(separator: ",").map(String.init) ?? []
            func on(_ name: String) -> Bool { only.isEmpty || only.contains(name) }
            if on("archive") { await archive(check) }
            if on("escape") { await escape(check) }
            if on("digest") { await digest(check) }
            if on("jobs") { await jobs(check) }
            if on("searches") { await searches(check) }
            if on("scheduled") { await scheduled(check) }
            if on("messages") { await messages(check) }
            if on("dictation") { await dictation(check) }
            if on("lid") { await lid(check) }
            if on("shellLimit") { await shellLimit(check) }
            if on("claims") { claims(check) }
            if on("pageScript") { await pageScript(check) }
            if on("pageFill") { await pageFill(check) }
            if on("telegramFiles") { await telegramFiles(check) }
            let model = NotchModel()
            if on("retry") { await retry(model, URL(fileURLWithPath: out), port, check) }
            if on("keys") { await keys(model, check) }
            if on("proactive") {
                // An open panel takes a message without a notification.
                model.open = true
                model.newChat()
                await ProactiveEngine.shared.selfCheck(model, check)
                model.open = false
            }
            if on("loops") { await loops(model, URL(fileURLWithPath: out), check) }
            if on("loopRetries") { await loopRetries(model, URL(fileURLWithPath: out), check) }
            if on("channelPosts") { await channelPosts(check) }
            if on("phoneQueue") { await phoneQueue(model, URL(fileURLWithPath: out), check) }
            if on("windowParts") { await windowParts(model, URL(fileURLWithPath: out), check) }
            Foundation.exit(failed ? 1 : 0)
        }
        app.run()
    }

    private static func wait(_ seconds: Double, until done: () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds * 20) {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return done()
    }

    // MARK: Archive

    /// Damages a sample archive one way at a time and starts on it.
    private static func archive(_ check: (String, Bool, Any) -> Void) async {
        typealias Item = NotchModel.HistoryItem
        typealias Turn = NotchModel.Turn
        let files = FileManager.default
        let folder = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notch", isDirectory: true)
        let index = folder.appendingPathComponent("history.json")
        let copy = folder.appendingPathComponent("history-last-good.json")
        func file(_ id: UUID) -> URL { folder.appendingPathComponent("HistoryTurns/\(id.uuidString).json") }
        let old = Date().addingTimeInterval(-2 * 86_400)

        let main = UUID(), child = UUID(), plain = UUID(), note = UUID()
        func talk(_ line: String, link: UUID? = nil) -> [Turn] {
            var asked = Turn(role: "user", text: line)
            asked.sentAt = old
            var turns = [asked, Turn(role: "assistant", text: "About \(line)"), Turn(role: "user", text: "\(line), more"),
                         Turn(role: "assistant", text: "More about \(line)")]
            if let link {
                var line = Turn(role: "assistant", text: "Child")
                line.threadLink = link
                line.isLocal = true
                turns.append(line)
            }
            return turns
        }
        let talks = [main: talk("tea", link: child), child: talk("coffee"), plain: talk("water")]
        var rows = [Item(id: main, q: "tea", a: "", t: old), Item(id: child, q: "coffee", a: "", t: old),
                    Item(id: plain, q: "water", a: "", t: old, title: "Water"),
                    Item(id: note, q: "Buy milk", a: "", t: old, source: .note, link: "x-coredata://sample")]
        for i in 0..<3 { rows[i].storedTurnsOnDisk = true }
        rows[0].mainThread = true
        rows[1].subThread = true

        func lay(copied: Bool = true) {
            try? files.removeItem(at: folder)
            try? files.createDirectory(at: folder.appendingPathComponent("HistoryTurns"), withIntermediateDirectories: true)
            for (id, turns) in talks { try? JSONEncoder().encode(turns).write(to: file(id)) }
            try? JSONEncoder().encode(rows).write(to: index)
            if copied { try? JSONEncoder().encode(rows).write(to: copy) }
            age()
        }
        /// Past the hour the sweep leaves new files alone.
        func age() {
            for id in talks.keys { try? files.setAttributes([.modificationDate: old], ofItemAtPath: file(id).path) }
        }
        func start() async -> NotchModel {
            NotchModel.checkForgetTurns()
            let model = NotchModel()
            _ = await wait(5) { model.checkHistoryLoaded }
            try? await Task.sleep(for: .seconds(1.2))
            return model
        }
        func kept() -> [String] { (try? files.contentsOfDirectory(atPath: HistoryRescue.folder.path)) ?? [] }
        func whole(_ model: NotchModel) -> Bool {
            Set(model.history.map(\.id)).isSuperset(of: [main, child, plain, note])
                && model.history.first { $0.id == main }?.mainThread == true
                && model.history.first { $0.id == child }?.subThread == true
                && model.history.first { $0.id == note }?.link == "x-coredata://sample"
                && talks.allSatisfy { id, turns in
                    files.fileExists(atPath: file(id).path)
                        && model.history.first { $0.id == id }?.conversation.map(\.text).starts(with: turns.map(\.text)) == true }
        }
        func seen(_ model: NotchModel) -> String { model.history.map { "\($0.q) \($0.mainThread) \($0.subThread)" }.joined(separator: ", ") }

        try? files.removeItem(at: folder)
        var model = await start()
        check("archive, fresh install: empty, no notice", model.history.allSatisfy { ![main, plain].contains($0.id) }
              && !HistoryRescue.hasLosses && kept().isEmpty, kept())

        lay()
        let orphan = UUID()
        try? JSONEncoder().encode(talk("orphan")).write(to: file(orphan))
        try? files.setAttributes([.modificationDate: old], ofItemAtPath: file(orphan).path)
        model = await start()
        check("archive, healthy: all there, nothing kept aside", whole(model) && kept().isEmpty, seen(model))
        check("archive, healthy: a file of no conversation is still swept", !files.fileExists(atPath: file(orphan).path), "")

        for (name, damage) in [("garbage index", { try? Data("not json \u{0}{[".utf8).write(to: index) }),
                               ("empty index", { try? Data().write(to: index) }),
                               ("deleted index", { try? files.removeItem(at: index) }),
                               ("index cut short", {
                                   let data = (try? Data(contentsOf: index)) ?? Data()
                                   try? data.prefix(data.count / 2).write(to: index) })] as [(String, () -> Void)] {
            lay()
            damage()
            let bad = try? Data(contentsOf: index)
            model = await start()
            check("archive, \(name): all there with marks and note", whole(model), seen(model))
            check("archive, \(name): no notice, original kept", !HistoryRescue.hasLosses
                  && (bad == nil ? kept().isEmpty : kept().count == 1
                      && (try? Data(contentsOf: HistoryRescue.folder.appendingPathComponent(kept()[0]))) == bad), kept())
            age()
            model = await start()
            check("archive, \(name): still there at the next start", whole(model), seen(model))
        }

        // One entry with a field that does not decode, with and without the copy.
        for copied in [true, false] {
            lay(copied: copied)
            var raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: index))) as? [[String: Any]] ?? []
            raw[0]["title"] = 5
            try? JSONSerialization.data(withJSONObject: raw).write(to: index)
            model = await start()
            check("archive, one bad entry, copy \(copied): all there", whole(model), seen(model))
            age()
            model = await start()
            check("archive, one bad entry, copy \(copied): its file stays", whole(model), seen(model))
        }

        // Both the index and its copy.
        lay()
        try? Data("bad".utf8).write(to: index)
        try? Data("bad".utf8).write(to: copy)
        model = await start()
        check("archive, both bad: rebuilt from the conversations", Set(model.history.map(\.id)).isSuperset(of: talks.keys)
              && model.history.filter(\.mainThread).map(\.id) == [main]
              && model.history.first { $0.id == child }?.subThread == true
              && model.history.first { $0.id == plain }?.conversation.count == 4, seen(model))
        check("archive, both bad: notice", HistoryRescue.hasLosses, kept())
        age()
        model = await start()
        check("archive, both bad: files stay at the next start", talks.keys.allSatisfy { files.fileExists(atPath: file($0).path) }, "")

        // A deleted conversation does not come back.
        lay()
        model = await start()
        model.deleteHistory(id: plain)
        try? await Task.sleep(for: .seconds(1.5))
        try? Data("bad".utf8).write(to: index)
        model = await start()
        check("archive: a deleted conversation stays deleted", !model.history.contains { $0.id == plain }
              && model.history.contains { $0.id == note }, seen(model))

        // One conversation file: one bad message, all of it, and one that cannot be opened.
        var broken = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(talks[plain]))) as? [[String: Any]] ?? []
        broken[1]["text"] = 7
        let oneBad = (try? JSONSerialization.data(withJSONObject: broken)) ?? Data()
        for (name, data, left) in [("one bad message", oneBad, 3), ("garbage", Data("bad".utf8), 2),
                                   ("not readable", oneBad, 2)] {
            lay()
            try? data.write(to: file(plain))
            if name == "not readable" { try? files.setAttributes([.posixPermissions: 0], ofItemAtPath: file(plain).path) }
            model = await start()
            model.checkAppend("A new line", to: plain)
            try? await Task.sleep(for: .seconds(1.2))
            NotchModel.checkForgetTurns()
            let now = model.history.first { $0.id == plain }?.conversation ?? []
            check("archive, conversation \(name): the rest and the new line", now.count == left + 1
                  && now.last?.text == "A new line", now.map(\.text))
            let aside = HistoryRescue.folder.appendingPathComponent(kept().first ?? "none")
            if name == "not readable" { try? files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: aside.path) }
            check("archive, conversation \(name): original kept, notice", kept().count == 1 && HistoryRescue.hasLosses
                  && (try? Data(contentsOf: aside)) == data, kept())
        }
        try? files.removeItem(at: folder)
        NotchModel.checkForgetTurns()
        _ = model
    }

    /// Starts on an archive that holds just these conversations; the first is
    /// the main one.
    private static func start(with talks: [(id: UUID, turns: [NotchModel.Turn])]) async -> NotchModel {
        let files = FileManager.default
        let folder = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notch", isDirectory: true)
        try? files.removeItem(at: folder)
        try? files.createDirectory(at: folder.appendingPathComponent("HistoryTurns"), withIntermediateDirectories: true)
        var rows: [NotchModel.HistoryItem] = []
        for (i, talk) in talks.enumerated() {
            try? JSONEncoder().encode(talk.turns).write(to: folder.appendingPathComponent("HistoryTurns/\(talk.id.uuidString).json"))
            var row = NotchModel.HistoryItem(id: talk.id, q: talk.turns.first?.text ?? "", a: "", t: Date())
            row.storedTurnsOnDisk = true
            row.mainThread = i == 0
            rows.append(row)
        }
        try? JSONEncoder().encode(rows).write(to: folder.appendingPathComponent("history.json"))
        return await restart()
    }

    private static func restart() async -> NotchModel {
        NotchModel.checkForgetTurns()
        let model = NotchModel()
        _ = await wait(5) { model.checkHistoryLoaded }
        try? await Task.sleep(for: .seconds(1.2))
        return model
    }

    // MARK: Summary

    /// Answers a summary request with every topic and secret it was given.
    private final class Summarizer: AIService, @unchecked Sendable {
        var prompts: [String] = []
        var delay = 0.0

        static func words(_ text: String, _ head: String) -> [String] {
            let found = (try? NSRegularExpression(pattern: "\\b\(head)[0-9]+\\b"))?
                .matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { Range($0.range, in: text).map { String(text[$0]) } } ?? []
            var seen = Set<String>()
            return found.filter { seen.insert($0).inserted }
        }

        func stream(system: String, messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
            let prompt = messages.last?.content ?? ""
            prompts.append(prompt)
            let wait = delay
            return AsyncThrowingStream { out in
                Task {
                    try? await Task.sleep(for: .seconds(wait))
                    out.yield("Topics: " + (Self.words(prompt, "topic") + Self.words(prompt, "secret")).joined(separator: " ")
                        + "\n" + ThreadDigest.endMark)
                    out.finish()
                }
            }
        }
    }

    private static func digest(_ check: (String, Bool, Any) -> Void) async {
        typealias Turn = NotchModel.Turn
        let id = UUID()
        let count = 60
        var turns: [Turn] = []
        for i in 0..<count {
            var asked = Turn(role: "user", text: "About topic\(i) and secret\(i). " + String(repeating: "more words ", count: 270))
            asked.sentAt = Date().addingTimeInterval(Double(i - count) * 600)
            turns += [asked, Turn(role: "assistant", text: "Noted. " + String(repeating: "some words ", count: 270))]
        }
        var model = await start(with: [(id, turns)])
        let fake = Summarizer()
        model.setService(fake)
        func stored() -> ThreadDigest? { ThreadDigestStore.load(id) }
        func topics() -> [Int] {
            Summarizer.words(stored()?.text ?? "", "topic").compactMap { Int($0.dropFirst(5)) }.sorted()
        }
        func settle() async { _ = await wait(20) { !NotchModel.checkDigesting(id) } }
        func wire() -> String { model.checkWire(id).messages.first?.content ?? "" }
        /// Rounds until a round has nothing left to summarize; the requests of each.
        func catchUp(restarting: Bool = false) async -> [Int] {
            var runs: [Int] = []
            for _ in 0..<12 {
                let before = fake.prompts.count
                model.checkDigest(id)
                try? await Task.sleep(for: .milliseconds(60))
                await settle()
                if fake.prompts.count == before { break }
                runs.append(fake.prompts.count - before)
                if restarting { model = await restart(); model.setService(fake) }
            }
            return runs
        }

        check("summary, none yet: the newest messages, and a note on the rest",
              model.checkWire(id).keptFrom > 0 && wire().contains(ThreadDigest.gapNote), wire().prefix(200))
        model.checkDigest(id)
        try? await Task.sleep(for: .milliseconds(60))
        await settle()
        check("summary, long thread: starts at its beginning", fake.prompts.first?.contains("topic0 ") == true
              && topics().first == 0, topics())
        check("summary, long thread: a few parts a round", fake.prompts.count == ThreadDigest.segmentsPerRun,
              fake.prompts.count)
        check("summary, half way: the rest is still noted", wire().contains(ThreadDigest.gapNote), "")
        let half = topics()
        let runs = await catchUp(restarting: true)
        check("summary: goes on where it was, also after a restart", runs.count > 1 && topics().count > half.count
              && topics() == Array(0...(topics().last ?? 0)), "\(runs) \(topics())")
        let read = fake.prompts.flatMap { prompt in
            Summarizer.words(String(prompt.components(separatedBy: "Messages after it:").last ?? ""), "topic") }
        check("summary: no part read twice", Set(read).count == read.count, read.count)
        check("summary, caught up: no note, nothing missing between", !wire().contains(ThreadDigest.gapNote)
              && wire().contains("topic0 ") && wire().contains("topic\((topics().last ?? 0) + 1) "), wire().prefix(300))

        // A line that names a sub-thread comes and goes.
        var link = Turn(role: "assistant", text: "Child")
        link.threadLink = UUID()
        link.isLocal = true
        model.checkInsert(link, at: 5, in: id)
        check("summary: a sub-thread's line does not undo it", wire().contains("topic0 "), "")
        model.checkInsert(nil, at: 5, in: id)

        // Newer than the summary.
        let kept = stored()
        var sent = fake.prompts.count
        let newest = model.history.first { $0.id == id }?.conversation.last { $0.role == "user" }
        model.deleteTurn(newest?.id ?? UUID(), threadID: id)
        try? await Task.sleep(for: .milliseconds(300))
        check("summary: stays when a newer message is deleted", stored() == kept && kept != nil
              && fake.prompts.count == sent, fake.prompts.count - sent)

        // Older: written again without it.
        func delete(_ topic: Int) {
            let turn = model.history.first { $0.id == id }?.conversation.first { $0.text.contains("topic\(topic) ") }
            model.deleteTurn(turn?.id ?? UUID(), threadID: id)
        }
        sent = fake.prompts.count
        delete(3)
        check("summary: gone at once when a covered message is deleted", stored() == nil
              && wire().contains(ThreadDigest.gapNote), "")
        try? await Task.sleep(for: .milliseconds(60))
        await settle()
        check("summary: written again from the start, a few parts at a time",
              fake.prompts.count - sent == ThreadDigest.segmentsPerRun && topics().first == 0, topics())
        let again = await catchUp()
        check("summary: the rewrite is complete", again.allSatisfy { $0 <= ThreadDigest.segmentsPerRun }
              && topics().count >= half.count * 2 && !wire().contains(ThreadDigest.gapNote), "\(again) \(topics())")
        check("summary: the deleted text is in no request and not in it", !fake.prompts[sent...].contains { $0.contains("secret3 ") || $0.contains("secret3.") }
              && !Summarizer.words(stored()?.text ?? "secret3", "secret").contains("secret3"), stored()?.text ?? "")

        // Deleted while a part that holds it is being written.
        fake.delay = 0.6
        delete(2)
        try? await Task.sleep(for: .milliseconds(200))
        sent = fake.prompts.count
        delete(1)
        await settle()
        fake.delay = 0
        _ = await catchUp()
        check("summary: a message deleted while it was being written stays out",
              !Summarizer.words(stored()?.text ?? "secret1", "secret").contains { ["secret1", "secret2", "secret3"].contains($0) }
              && topics().first == 0 && !fake.prompts[sent...].contains { $0.contains("secret1.") }, topics())
    }

    // MARK: Background commands

    private static func jobs(_ check: (String, Bool, Any) -> Void) async {
        typealias Turn = NotchModel.Turn
        let main = UUID(), other = UUID()
        func talk(_ line: String) -> [Turn] { [Turn(role: "user", text: line), Turn(role: "assistant", text: "About \(line)")] }
        let model = await start(with: [(main, talk("tea")), (other, talk("coffee"))])
        let shared = BackgroundJobs.shared
        var notices: [(UUID, String)] = []
        model.checkNotices = { notices.append(($0, $1)) }
        func lines(_ id: UUID) -> [String] {
            (model.history.first { $0.id == id }?.conversation ?? []).dropFirst(2).map(\.text)
        }
        func begin(_ command: String, in thread: UUID, run: UUID) -> Int32 {
            BackgroundJobs.$thread.withValue(thread) {
                BackgroundJobs.$owner.withValue(run) {
                    let said = ShellRunner.runInBackground(command)
                    return Int32(said.components(separatedBy: "pid ").dropFirst().first?.prefix { $0.isNumber } ?? "") ?? 0
                }
            }
        }
        func waitJob(in thread: UUID, _ input: [String: Any] = [:]) async -> String {
            await BackgroundJobs.$thread.withValue(thread) {
                await BackgroundJobs.$owner.withValue(UUID()) { (try? await WaitJobTool().execute(input)) ?? "" }
            }
        }
        func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

        var run = UUID()
        shared.runBegan(run)
        _ = begin("sleep 1; echo fine", in: other, run: run)
        shared.runEnded(run, finished: true)
        _ = await wait(8) { !lines(other).isEmpty }
        await pause(3)
        check("command: one line in its conversation when it ends", lines(other).count == 1 && lines(main).isEmpty
              && lines(other)[0].contains("sleep 1; echo fine") && !lines(other)[0].contains("\n"), lines(other))
        check("command: one notification", notices.count == 1 && notices.first?.0 == other, notices)

        shared.runBegan(run)
        _ = begin("API_KEY=abcdefghijklmnop true; echo first; echo the-reason; exit 3", in: main, run: run)
        shared.runEnded(run, finished: true)
        _ = await wait(8) { !lines(main).isEmpty }
        check("command, failed: says why, without the key", lines(main).count == 1 && lines(main)[0].contains("the-reason")
              && lines(main)[0].contains("3") && !lines(main)[0].contains("abcdefghijklmnop"), lines(main))

        // Read by the run itself, or read by a run that was then stopped.
        for finished in [true, false] {
            run = UUID()
            let before = lines(main).count
            shared.runBegan(run)
            _ = begin("echo quick\(finished)", in: main, run: run)
            await pause(1)
            let note = shared.finishedNote(owner: run)
            shared.runEnded(run, finished: finished)
            await pause(3)
            check("command: read by its own answer (\(finished ? "finished" : "stopped")): \(finished ? "no line" : "a line")",
                  note != nil && lines(main).count == before + (finished ? 0 : 1), lines(main))
        }

        run = UUID()
        var before = (lines(main).count, lines(other).count, notices.count)
        let stopped = begin("sleep 30", in: other, run: run)
        await pause(0.3)
        kill(stopped, SIGTERM)
        await pause(3)
        check("command: stopped by someone: no line", lines(other).count == before.1 && notices.count == before.2, lines(other))

        // Asked about later.
        let pid = begin("sleep 3; echo slow", in: other, run: UUID())
        check("command: the next question knows it", shared.note(thread: other).contains("pid \(pid) ")
              && shared.note(thread: other).contains("running") && !shared.note(thread: main).contains("pid \(pid) "),
              shared.note(thread: other))
        let elsewhere = await waitJob(in: UUID())
        let asked = await waitJob(in: other)
        check("command: wait_job finds it from its own conversation only", asked.contains("slow")
              && asked.contains("exit code 0") && !elsewhere.contains("slow"), asked)
        await pause(3)
        check("command: told by that answer, so no line", lines(other).count == before.1, lines(other))

        // In view.
        model.open = true
        model.checkShow(other)
        before = (lines(main).count, lines(other).count, notices.count)
        _ = begin("echo seen", in: other, run: UUID())
        _ = await wait(8) { lines(other).count > before.1 }
        check("command: in view: a line, no notification", lines(other).count == before.1 + 1
              && model.turns.last?.text == lines(other).last && notices.count == before.2, notices.count - before.2)
        model.open = false
        model.newChat()

        // Quits.
        before = (lines(main).count, lines(other).count, notices.count)
        _ = begin("sleep 3; exit 4", in: main, run: UUID())
        let lost = begin("sleep 40", in: other, run: UUID())
        let server = begin("exec /usr/bin/python3 -m http.server 0 --bind 127.0.0.1", in: other, run: UUID())
        await pause(2)
        shared.lookAtPorts()
        shared.checkForget()
        kill(lost, SIGKILL); kill(server, SIGKILL)
        await pause(0.5)
        shared.restore()
        _ = await wait(12) { lines(main).count > before.0 && lines(other).count > before.1 }
        await pause(2)
        check("command: outlived the app: its end and exit code are told", lines(main).count == before.0 + 1
              && lines(main).last?.contains("4") == true, lines(main).suffix(1))
        check("command: gone at a quit: said once, the server not", lines(other).count == before.1 + 1
              && lines(other).last == L("job.lost", "`sleep 40`"), lines(other).suffix(2))
        shared.checkForget()
        shared.restore()
        await pause(3)
        check("command: not told again at the next start", lines(other).count == before.1 + 1
              && lines(main).count == before.0 + 1, "")
        shared.checkForget()
        // The next checks start on an empty archive.
        try? await Task.sleep(for: .seconds(1))
        try? FileManager.default.removeItem(at: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Notch"))
        NotchModel.checkForgetTurns()
    }

    private static func emptyArchive() async {
        try? await Task.sleep(for: .seconds(1))
        try? FileManager.default.removeItem(at: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Notch"))
        NotchModel.checkForgetTurns()
    }

    // MARK: Searches

    /// Plays its turns in order; the last one repeats.
    private final class Script: AgentCapableService, @unchecked Sendable {
        enum Step { case call([(String, [String: Any])]), say(String), drop }
        let steps: [Step]
        var turns = 0
        var seen = "", tools: [[String]] = []
        init(_ steps: [Step]) { self.steps = steps }
        func stream(system: String, messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func streamTurn(system: String, messages: [AgentMessage], tools: [ToolSpec],
                        requiredTool: String?) -> AsyncThrowingStream<TurnEvent, Error> {
            let step = steps[min(turns, steps.count - 1)]
            turns += 1
            seen = String(describing: messages.map(\.kind))
            self.tools.append(tools.map(\.name))
            let turn = turns
            return AsyncThrowingStream { out in
                switch step {
                case .call(let calls):
                    for (i, call) in calls.enumerated() { out.yield(.toolCall(id: "\(turn)-\(i)", name: call.0, input: call.1)) }
                    out.yield(.finished(stopReason: "tool_use"))
                case .say(let text):
                    if !text.isEmpty { out.yield(.text(text)) }
                    out.yield(.finished(stopReason: "end_turn"))
                case .drop:
                    out.finish(throwing: NSError(domain: "sample", code: 1))
                    return
                }
                out.finish()
            }
        }
    }

    private final class Finder: SearchProvider, @unchecked Sendable {
        let lock = NSLock()
        var asked: [String] = []
        let down: Bool
        init(down: Bool = false) { self.down = down }
        func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
            let query = input["query"] as? String ?? ""
            lock.withLock { asked.append(query) }
            if down { throw SearchServiceError(service: "Sample", detail: "HTTP 500") }
            return query == "good" ? ("Found: the sample term is a teapot.", []) : (SearchMiss.modelText(query: query), [])
        }
    }

    private struct Reader: NotchTool {
        let name = "read_sample"
        let description = "Reads the sample."
        let schema: [String: Any] = ["type": "object", "properties": [String: Any]()]
        func execute(_ input: [String: Any]) async throws -> String { "The sample says 42." }
    }

    private static func searches(_ check: (String, Bool, Any) -> Void) async {
        func go(_ steps: [Script.Step], down: Bool = false, task: Bool = false)
            async -> (said: String, error: Error?, model: Script, finder: Finder) {
            let model = Script(steps), finder = Finder(down: down)
            var harness = AgentHarness(service: model, registry: ToolRegistry([WebSearchTool(provider: finder), Reader()]))
            harness.mustConclude = task
            var said = ""
            do {
                try await harness.run(system: "", messages: [AgentMessage(kind: .text(role: "user", text: "Sample question"))],
                                      onText: { said += $0 }, onActivity: { _, _ in }, onSources: { _ in })
                return (said, nil, model, finder)
            } catch { return (said, error, model, finder) }
        }
        let read = Script.Step.call([("read_sample", [:])])
        func find(_ words: String...) -> Script.Step { .call(words.map { ("web_search", ["query": $0]) }) }

        var r = await go([find("bad"), .say("more")])
        check("search: first step empty: ended at once as before",
              r.said == L("search.error.noResults") && r.model.turns == 1 && r.finder.asked.count == 1, (r.said, r.model.turns))
        r = await go([find("bad"), .say("more")], down: true)
        check("search: first step, service down: the same error as before",
              r.error is SearchServiceError && r.model.turns == 1, (r.said, r.model.turns))

        r = await go([read, find("bad"), .say("The sample says 42. The term was not found.")])
        check("search: after a file was read, the answer goes on",
              r.error == nil && r.said == "The sample says 42. The term was not found." && r.model.turns == 3, (r.said, r.model.turns))
        check("search: the model is told what is left", r.model.seen.contains("at most 2 more times"), r.model.seen.suffix(300))
        r = await go([.call([("read_sample", [:]), ("web_search", ["query": "bad"])]), .say("42, term not found.")])
        check("search: read and searched in one step", r.said == "42, term not found.", r.said)

        r = await go([read, find("bad"), find("good"), find("good"), find("good"), find("good"), .say("It is a teapot.")])
        check("search: found after rewording, searching is free again",
              r.said == "It is a teapot." && r.finder.asked.count == 5, (r.said, r.finder.asked))

        r = await go([read, find("a"), find("b"), find("c"), find("d"), .say("42.")])
        check("search: two more at most", r.finder.asked == ["a", "b", "c"] && r.said == "42."
              && r.model.tools.last?.contains("web_search") == false, (r.finder.asked, r.model.tools))
        r = await go([read, find("a"), find("b", "c", "d", "e"), .say("42.")])
        check("search: two more at most, asked in one step", r.finder.asked.count == 3 && r.said == "42.", r.finder.asked)

        r = await go([read, find("a"), .say("The sample says 42.")], down: true)
        check("search: service down, the finished part is told",
              r.error == nil && r.said.hasPrefix("The sample says 42.") && r.said.contains("HTTP 500"), (r.said, String(describing: r.error)))
        r = await go([read, find("a"), .say("")])
        check("search: a model that stays silent still ends", r.said == L("search.error.noResults") && r.model.turns == 4, (r.said, r.model.turns))

        r = await go([find("bad"), .say("Not found; the rest is done.")], task: true)
        check("search: a task goes on after an empty first search", r.said == "Not found; the rest is done." && r.model.turns == 2, r.said)
        r = await go([find("bad"), .say(LoopInterval.silentMarker)], down: true, task: true)
        check("search: a silent loop round stays silent", r.said == LoopInterval.silentMarker, r.said)
    }

    // MARK: Scheduled actions

    private static func scheduled(_ check: (String, Bool, Any) -> Void) async {
        for command in ["osascript -e 'set volume output volume 30'", "osascript -e \"set volume without output muted\"",
                        "osascript -e 'set volume output muted false'", "brightness 0.5", "open -a Music", "open https://example.com/a",
                        "open ~/Documents/plan.pdf", "osascript -e 'display notification \"Tea\" with title \"Notchi\"'",
                        "osascript -e 'tell application \"Reminders\" to make new reminder with properties {name:\"Tea\"}'",
                        "open -a Music && osascript -e 'set volume 3'"] {
            check("late: harmless: \(command)", ScheduledActions.isHarmless(command), "")
        }
        for command in ["sudo shutdown -h now", "osascript -e 'tell application \"System Events\" to shut down'",
                        "osascript -e 'tell application \"Finder\" to sleep'", "pmset sleepnow", "rm -f a.txt",
                        "osascript -e 'set volume 3' && rm a.txt", "osascript -e 'set volume 3'; reboot", "open $(rm a)",
                        "osascript -e 'set volume 3\ndo shell script \"rm a\"'", "open -a Music `rm a`", "open run.command",
                        "open -a Terminal --args x", "open x-sample://delete", "open http://localhost/delete", "curl https://example.com",
                        "osascript -e 'tell application \"Messages\" to send \"a\" to buddy \"b\"'", "open /Applications/Installer.pkg",
                        "osascript script.scpt", "brightness 0.5 > ~/.zshrc", "./open -a Music", "shortcuts run Leave", "FOO=1 open -a Music", ""] {
            check("late: not harmless: \(command)", !ScheduledActions.isHarmless(command), "")
        }

        let main = UUID(), other = UUID()
        typealias Turn = NotchModel.Turn
        func talk(_ line: String) -> [Turn] { [Turn(role: "user", text: line), Turn(role: "assistant", text: "About \(line)")] }
        let shared = ScheduledActions.shared
        var clock = Date(), ran: [String] = [], stored: [ScheduledActions.State] = []
        shared.now = { clock }
        shared.allowed = { true }
        func onDisk() -> [ScheduledActions.Entry] {
            ScheduledActions.checkFile.flatMap { try? Data(contentsOf: $0) }
                .flatMap { try? JSONDecoder().decode([ScheduledActions.Entry].self, from: $0) } ?? []
        }
        shared.run = { command in
            stored += onDisk().filter { $0.command == command }.map(\.state)
            ran.append(command)
            return command == "fails" ? "exit code: 1\nno" : "exit code: 0\n(no output)"
        }
        var model = await start(with: [(main, talk("tea")), (other, talk("coffee"))])
        var notices = 0
        model.checkNotices = { _, _ in notices += 1 }
        func lines(_ id: UUID) -> [String] { (model.history.first { $0.id == id }?.conversation ?? []).dropFirst(2).map(\.text) }
        /// Quits, lets `seconds` pass and starts again.
        func relaunch(after seconds: TimeInterval) async {
            shared.checkForget()
            clock = clock.addingTimeInterval(seconds)
            try? await Task.sleep(for: .seconds(1))
            model = await restart()
            model.checkNotices = { _, _ in notices += 1 }
            _ = await wait(3) { onDisk().allSatisfy { $0.state == .waiting } }
        }
        let volume = "osascript -e 'set volume 3'"

        _ = shared.add(thread: other, command: "on time", title: "Sample", due: clock.addingTimeInterval(1))
        let mode = ScheduledActions.checkFile.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions] as? Int }
        check("scheduled: saved for the user alone", onDisk().map(\.state) == [.waiting] && mode == 0o600, mode ?? 0)
        clock = clock.addingTimeInterval(1)
        _ = await wait(5) { !lines(other).isEmpty }
        check("scheduled: runs on time, marked on disk before", ran == ["on time"] && stored == [.began], (ran, stored))
        check("scheduled: one short line in its conversation", lines(other) == [L("scheduled.done", "Sample")]
              && lines(main).isEmpty && notices == 1 && onDisk().isEmpty, lines(other))

        _ = shared.add(thread: other, command: "later", title: "Later", due: clock.addingTimeInterval(1800))
        check("scheduled: an update waits only when one is near", !shared.isDue(within: 600), "")
        await relaunch(after: 1300)
        check("scheduled: kept over a restart", shared.entries.map(\.command) == ["later"] && ran.count == 1, shared.entries.count)
        check("scheduled: an update waits within 10 minutes", shared.isDue(within: 600), "")
        clock = clock.addingTimeInterval(500)
        shared.restore(reporting: true)
        _ = await wait(5) { lines(other).count == 2 }
        check("scheduled: runs after the restart", ran.last == "later" && lines(other).last == L("scheduled.done", "Later"), lines(other))

        ran = []
        _ = shared.add(thread: other, command: volume, title: "Volume", due: clock.addingTimeInterval(60))
        _ = shared.add(thread: other, command: "sudo shutdown -h now", title: "Shut down", due: clock.addingTimeInterval(60))
        await relaunch(after: 1860)
        check("scheduled: 30 minutes late: only the harmless one runs", ran == [volume], ran)
        check("scheduled: the other is told as not done", lines(other).contains { $0.contains(L("scheduled.done", "Volume")) }
              && lines(other).contains { $0.contains("Shut down") }, lines(other))
        ran = []
        _ = shared.add(thread: other, command: "sudo shutdown -h now", title: "Late quit", due: clock.addingTimeInterval(60))
        await relaunch(after: 65)
        check("scheduled: a shutdown is not made up seconds late", ran.isEmpty && lines(other).last?.contains("Late quit") == true, ran)
        _ = shared.add(thread: other, command: volume, title: "Too late", due: clock.addingTimeInterval(60))
        await relaunch(after: 3700)
        check("scheduled: over an hour late: one line, not run", ran.isEmpty && lines(other).last?.contains("Too late") == true, lines(other))
        let told = lines(other).count
        await relaunch(after: 60)
        check("scheduled: told once", lines(other).count == told, lines(other).count - told)

        // The app ended while one was running.
        shared.run = { command in ran.append(command); try? await Task.sleep(for: .seconds(600)); return "" }
        _ = shared.add(thread: other, command: volume, title: "Cut off", due: clock)
        _ = await wait(5) { !ran.isEmpty }
        ran = []
        await relaunch(after: 5)
        check("scheduled: cut off while running: not run twice", ran.isEmpty && lines(other).last == L("scheduled.unknown", "Cut off"),
              (ran, lines(other).last ?? ""))

        shared.run = { ran.append($0); return $0 == "fails" ? "exit code: 1\nno" : "exit code: 0\n" }
        _ = shared.add(thread: other, command: "fails", title: "Broken", due: clock)
        _ = await wait(5) { lines(other).last == L("scheduled.failed", "Broken") }
        check("scheduled: a failure is told", lines(other).last == L("scheduled.failed", "Broken"), lines(other).last ?? "")

        // Agreed on the card, or not kept.
        let answer = UUID()
        func schedule(_ command: String, _ pick: Int) async -> String {
            _ = await wait(10) { model.pendingQuestion(for: answer) == nil }
            async let result = try? model.scheduleAction(answerID: answer, threadID: other, command: command, minutes: 30, title: nil)
            if await wait(10, until: { model.pendingQuestion(for: answer) != nil }), let card = model.pendingQuestion(for: answer) {
                model.chooseUserOption(card.options[pick], questionID: card.id)
            }
            return await result ?? ""
        }
        _ = await schedule("diskutil eraseDisk sample", 0)
        check("scheduled: one the user declined is not kept", onDisk().isEmpty, onDisk().count)
        _ = await schedule("diskutil eraseDisk sample", 1)
        check("scheduled: one the user agreed to is", onDisk().count == 1, onDisk().count)
        check("scheduled: another conversation cannot cancel it", model.cancelScheduled(threadID: main, part: nil).hasPrefix("Nothing")
              && onDisk().count == 1, "")
        check("scheduled: cancelled", model.cancelScheduled(threadID: other, part: nil).hasPrefix("Cancelled") && onDisk().isEmpty, "")
        shared.checkForget()
        await emptyArchive()
    }

    // MARK: Loop retries

    private static func loopRetries(_ model: NotchModel, _ out: URL, _ check: (String, Bool, Any) -> Void) async {
        let now = Date()
        // The plan.
        var last: LoopRetry?
        var waits: [Double] = []
        while let next = LoopRetry.next(after: last, slot: now.addingTimeInterval(86_400), now: now) {
            last = next.retry
            waits.append(next.at.timeIntervalSince(now) / 60)
        }
        check("retry: 5, 15 and 30 minutes after the first failure", waits == [5, 15, 30], waits)
        check("retry: not into the planned round", LoopRetry.next(after: nil, slot: now.addingTimeInterval(300), now: now) == nil, "")
        check("retry: not past the end date", LoopRetry.next(after: nil, slot: now.addingTimeInterval(86_400),
                                                            endsAt: now.addingTimeInterval(60), now: now) == nil, "")
        func call(_ name: String, _ input: [String: Any] = [:]) -> ToolInvocation { .init(id: "1", name: name, input: input) }
        let execute = "mcp_gmail_COMPOSIO_MULTI_EXECUTE_TOOL"
        for (calls, reads) in [([], true), ([call("web_search")], true), ([call("read_page"), call("telegram_channel", ["only_new": true])], true),
                               ([call("run_shell", ["command": "ls"])], false), ([call("web_search"), call("send_message")], false),
                               ([call("something_new")], false), ([call("mcp_linear_list_issues")], true), ([call("mcp_linear_create_issue")], false),
                               ([call(execute, ["tools": [["tool_slug": "GMAIL_FETCH_EMAILS"]]])], true),
                               ([call(execute, ["tools": [["tool_slug": "GMAIL_SEND_EMAIL"]]])], false),
                               ([call(execute)], false)] as [([ToolInvocation], Bool)] {
            check("retry: \(calls.map(\.name).joined(separator: ", ")) \(reads ? "only reads" : "may have changed something")",
                  LoopRetry.onlyRead(calls) == reads, calls.map(\.input))
        }
        for (text, service) in [("API Error: 503 Service Unavailable", true), ("Request timed out", true), ("stream disconnected before completion", true),
                                ("429 Too Many Requests", false), ("Usage limit reached", false), ("Please log in", false),
                                ("The build failed", false)] {
            check("retry, code task: \(text)", LoopRetry.isServiceFailure(text) == service, "")
        }
        let prose = AgentLogEntry(id: UUID(), title: "Looking.", mono: false)
        check("retry, code task: only text", AgentTaskManager.usedNoTool([prose], engine: .claude)
              && !AgentTaskManager.usedNoTool([prose, AgentLogEntry(id: UUID(), title: "$ ls", mono: true)], engine: .claude)
              && !AgentTaskManager.usedNoTool([prose], engine: .grok), "")

        // Whole rounds, on a service that answers 503.
        let manager = ChatLoopManager.shared
        let reply = out.appendingPathComponent("reply.json")
        func answer(_ body: [String: Any]) { try? JSONSerialization.data(withJSONObject: body).write(to: reply) }
        defer { try? FileManager.default.removeItem(at: reply) }
        let simple = CustomProvider.simpleMode
        CustomProvider.simpleMode = false
        defer { CustomProvider.simpleMode = simple }
        var told: [Bool] = []
        var report = manager.onRoundFailed
        defer { manager.onRoundFailed = report }

        func start(_ minutes: Int, _ body: [String: Any]) async -> UUID? {
            answer(["text": "Fine."])
            let had = Set(manager.loops.map(\.id))
            model.newChat()
            model.text = "Look at the sample \(minutes)"
            model.loopIntervalMinutes = minutes
            model.submitCurrent()
            _ = await wait(30) { manager.loops.contains { !had.contains($0.id) && $0.isWaiting } }
            // Starting a loop binds the handlers again.
            report = manager.onRoundFailed
            manager.onRoundFailed = { _, _, _, _, triedOut in told.append(triedOut) }
            answer(body)
            return manager.loops.first { !had.contains($0.id) && $0.isWaiting }?.id
        }
        func round(_ id: UUID) async {
            let had = manager.loop(for: id)?.rounds ?? 0
            manager.checkFire(id)
            // A 429 is waited out four times before the round gives up.
            _ = await wait(240) { manager.loop(for: id).map { $0.rounds > had && $0.isWaiting } ?? true }
        }
        func minutes(_ id: UUID) -> Double { (manager.loop(for: id)?.nextRoundAt?.timeIntervalSince(Date()) ?? -60) / 60 }

        guard let id = await start(1440, ["text": "", "status": 503]), let slot = manager.loop(for: id)?.nextRoundAt else {
            check("retry: the loop starts", false, manager.loops.count); return
        }
        await round(id)
        check("retry: a 503 is tried again in 5 minutes, quietly", manager.loop(for: id)?.retry?.tries == 1 && told.isEmpty
              && abs(minutes(id) - 5) < 1, "\(minutes(id)) \(told)")
        manager.checkReload()
        check("retry: the count is kept over a restart", manager.loop(for: id)?.retry?.tries == 1 && abs(minutes(id) - 5) < 1,
              manager.loop(for: id)?.retry as Any)
        await round(id)
        check("retry: then 15 minutes after the first", manager.loop(for: id)?.retry?.tries == 2 && abs(minutes(id) - 15) < 2, minutes(id))
        manager.pause(id)
        check("retry: a pause ends them", manager.loop(for: id)?.retry == nil && manager.loop(for: id)?.pausedSlot.map {
            abs($0.timeIntervalSince(slot)) < 1 } == true, manager.loop(for: id)?.pausedSlot as Any)
        // Going on runs a round now.
        let before = manager.loop(for: id)?.rounds ?? 0
        manager.resume(id)
        _ = await wait(60) { manager.loop(for: id).map { $0.rounds > before && $0.isWaiting } ?? true }
        let planned = manager.loop(for: id)?.retry?.slot ?? manager.loop(for: id)?.nextRoundAt
        while let tries = manager.loop(for: id)?.retry?.tries, tries < 3 { await round(id) }
        check("retry: three tries, still quiet", manager.loop(for: id)?.retry?.tries == 3 && told.isEmpty, told)
        await round(id)
        check("retry: told once after the last", told == [true] && manager.loop(for: id)?.retry == nil, told)
        check("retry: the planned time stays", manager.loop(for: id)?.nextRoundAt.map { next in planned.map {
            abs(next.timeIntervalSince($0)) < 2 } ?? false } == true, "\(manager.loop(for: id)?.nextRoundAt as Any) \(planned as Any)")
        await round(id)
        while manager.loop(for: id)?.retry != nil { await round(id) }
        check("retry: the next day's failures are not told again", told == [true], told)
        answer(["text": "Fine."])
        await round(id)
        check("retry: a good round clears it", manager.loop(for: id)?.failingSince == nil && manager.loop(for: id)?.retry == nil, "")
        manager.stop(id)

        // A round that ran a command first.
        told = []
        if let acted = await start(1440, ["text": "", "command": "true", "status": 503]) {
            await round(acted)
            check("retry: not after a command", manager.loop(for: acted)?.retry == nil && told == [false], told)
            manager.stop(acted)
        } else { check("retry: the second loop starts", false, "") }
        // Refusals that a second try does not change.
        for status in [402, 429] {
            told = []
            guard let refused = await start(1440, ["text": "", "status": status]) else { check("retry: loop \(status)", false, ""); continue }
            await round(refused)
            check("retry: not for a \(status)", manager.loop(for: refused)?.retry == nil, manager.loop(for: refused)?.retry as Any)
            manager.stop(refused)
        }
        // A short loop.
        told = []
        if let short = await start(30, ["text": "", "status": 503]) {
            await round(short)
            check("retry: not for a 30-minute loop", manager.loop(for: short)?.retry == nil && told == [false], told)
            manager.stop(short)
        } else { check("retry: the short loop starts", false, "") }
    }

    // MARK: Channel posts

    private static func channelPosts(_ check: (String, Bool, Any) -> Void) async {
        final class Channel: @unchecked Sendable {
            var ids: [Int] = []
            var fails = false
            /// Only the newest page is given.
            var hides = false
            func page(_ before: Int?, _ after: Int?) throws -> TelegramChannelParser.PageResult {
                if fails, after != nil { throw URLError(.timedOut) }
                if hides, after != nil { return .init(title: "Sample", posts: [], hasMessagesWidget: true) }
                var some = ids
                if let before { some = some.filter { $0 < before }.suffix(20) }
                else if let after { some = Array(some.filter { $0 > after }.prefix(20)) }
                else { some = some.suffix(20) }
                return .init(title: "Sample", posts: some.map {
                    .init(channel: "samplechannel", id: $0, date: Date(), dateString: "", text: $0 % 10 == 0 ? "tea \($0)" : "post \($0)",
                          forwardedFrom: nil, mediaTags: [], views: nil) }, hasMessagesWidget: true)
            }
        }
        let channel = Channel()
        func read(_ reader: String, new: Bool = true, limit: Int = 15, query: String? = nil) async -> (ids: [Int], text: String) {
            var tool = TelegramChannelTool(reader: reader)
            tool.fetch = { _, before, after in try channel.page(before, after) }
            var input: [String: Any] = ["channel": "samplechannel", "only_new": new, "limit": limit]
            if let query { input["query"] = query }
            let text = (try? await tool.execute(input)) ?? "threw"
            let ids = text.components(separatedBy: "https://t.me/samplechannel/").dropFirst().compactMap { Int($0.prefix { $0.isNumber }) }
            return (ids, text)
        }
        let a = UUID().uuidString, b = UUID().uuidString
        channel.ids = Array(1...100)
        var r = await read(a)
        check("channel: the first check gets the newest", r.ids == Array(86...100), r.ids)
        r = await read(a)
        check("channel: then nothing", r.ids.isEmpty && r.text.hasPrefix("No new messages"), r.text)
        channel.ids = Array(1...140)
        r = await read(b, new: false)
        check("channel: a plain read gets the newest", r.ids == Array(126...140), r.ids)
        r = await read(a)
        check("channel: it moved nothing; the oldest unseen first, with the rest counted", r.ids == Array(101...115)
              && r.text.contains("25 newer posts are still waiting"), r.text.suffix(200))
        r = await read(a)
        let rest = await read(a)
        check("channel: none missed", r.ids == Array(116...130) && rest.ids == Array(131...140) && !rest.text.contains("waiting"), rest.ids)
        r = await read(b)
        check("channel: another reader has its own mark", r.ids == Array(126...140), r.ids)

        channel.ids = Array(1...175)
        r = await read(a, query: "tea")
        check("channel: with a keyword, the matches", r.ids == [150, 160, 170], r.ids)
        r = await read(a)
        check("channel: the others count as seen", r.ids.isEmpty, r.ids)
        channel.ids = Array(1...215)
        r = await read(a, limit: 2, query: "tea")
        let more = await read(a, limit: 2, query: "tea")
        check("channel: more matches than asked for wait", r.ids == [180, 190] && more.ids == [200, 210], "\(r.ids) \(more.ids)")

        channel.ids = Array(300...330)
        channel.fails = true
        r = await read(a)
        check("channel: a failed read moves nothing", r.text.contains("Error") && TelegramChannelCursorStore.lastSeen(for: "samplechannel", reader: a) == 215, r.text)
        channel.fails = false
        channel.ids = Array(400...419)
        channel.hides = true
        r = await read(a, limit: 50)
        check("channel: what cannot be reached is said", r.ids == Array(400...419) && r.text.contains("Posts 216 to 399"), r.text.prefix(200))
        channel.hides = false

        TelegramChannelCursorStore.begin(reader: a)
        channel.ids = Array(400...425)
        r = await read(a)
        TelegramChannelCursorStore.giveBack(reader: a)
        let again = await read(a)
        check("channel: a failed round gives its posts back", r.ids == Array(420...425) && again.ids == r.ids, again.ids)

        UserDefaults.standard.set(["samplechannel": 410], forKey: "telegramChannel.lastSeenMessageID") // internal-state: self-check, in its own settings
        r = await read(UUID().uuidString, limit: 50)
        check("channel: a new reader starts from the old mark", r.ids == Array(411...425), r.ids)
    }

    // MARK: Phone queue

    /// Messages from Signal and Feishu while the same thread is answering.
    /// What would be sent is only noted.
    private static func phoneQueue(_ model: NotchModel, _ out: URL, _ check: (String, Bool, Any) -> Void) async {
        let reply = out.appendingPathComponent("reply.json")
        func answer(_ text: String, delay: Double) {
            try? JSONSerialization.data(withJSONObject: ["text": text, "delay": delay]).write(to: reply)
        }
        defer { try? FileManager.default.removeItem(at: reply) }
        let service = APIKeyStore.selectedProvider
        defer { APIKeyStore.selectedProvider = service }
        let signal = SignalBridge.shared, feishu = FeishuBridge.shared
        signal.model = model
        feishu.model = model
        final class Sent { var all: [(text: String, to: String)] = [] }
        let sent = Sent()
        signal.checkSent = { sent.all.append(($0, $1.map(String.init) ?? "")) }
        feishu.checkSent = { sent.all.append(($0, $1 ?? "")) }
        defer { signal.checkSent = nil; feishu.checkSent = nil }
        func main() -> [NotchModel.Turn] { model.history.first { $0.mainThread && $0.source == .ask }?.conversation ?? [] }
        func asked(_ line: String) -> Int { main().filter { $0.role == "user" && $0.text.contains(line) }.count }
        func busy() -> Bool { model.history.first { $0.mainThread && $0.source == .ask }.map { model.liveThread($0.id) != nil } ?? false }

        model.unifiedThreadsEnabled = true
        answer("Mac answer.", delay: 4)
        model.newChat()
        for name in ["Signal", "Feishu"] {
            sent.all = []
            func receive(_ line: String, photo: Bool, _ n: Int) {
                if name == "Signal" { signal.checkReceive(line, at: Int64(n)) }
                else { feishu.checkReceive(line, images: photo ? [picture(.red)] : [], id: "\(name)-\(n)") }
            }
            answer("Mac answer.", delay: 4)
            model.text = "Question on the Mac, \(name)"
            model.submit()
            let started = await wait(5) { busy() }
            guard started else { check("\(name): the Mac's round starts", false, main().map(\.text)); continue }
            receive("Phone one \(name)", photo: false, 1)
            try? await Task.sleep(for: .seconds(2))
            check("\(name): a message waits for the Mac's round", asked("Phone one \(name)") == 0 && sent.all.isEmpty && busy(), sent.all)
            answer("Phone answer.", delay: 4)
            _ = await wait(15) { asked("Phone one \(name)") == 1 || busy() && main().last?.text != "Mac answer." && !model.isStreaming }
            _ = await wait(10) { model.history.first { $0.mainThread }.flatMap { model.liveThread($0.id) }?.contains { $0.text.contains("Phone one \(name)") } == true }
            // During its own round: a photo waits, and the text after it stays behind it.
            receive("Phone two \(name)", photo: true, 2)
            receive("Phone three \(name)", photo: false, 3)
            _ = await wait(40) { sent.all.count >= 2 && !busy() }
            try? await Task.sleep(for: .seconds(2))
            _ = await wait(30) { !busy() }
            let turns = main()
            let order = ["Question on the Mac, \(name)", "Phone one \(name)", "Phone two \(name)", "Phone three \(name)"].map { line in
                turns.firstIndex { $0.role == "user" && $0.text.contains(line) } ?? turns.count
            }
            check("\(name): answered in order, each once", order == order.sorted() && order.allSatisfy { $0 < turns.count }
                  && ["one", "two", "three"].allSatisfy { asked("Phone \($0) \(name)") == 1 }, turns.map { "\($0.role): \($0.text)" })
            check("\(name): every answer goes to the phone, no failure", !sent.all.isEmpty && sent.all.allSatisfy { $0.text.contains("Phone answer.") }
                  && sent.all.first?.to.hasSuffix("1") == true, sent.all)
            if name == "Feishu" {
                check("Feishu: the photo is there", turns.first { $0.text.contains("Phone two Feishu") }?.imageFiles.count == 1, "")
            }
        }

        // The stop command, with a message waiting.
        sent.all = []
        answer("Mac answer.", delay: 20)
        model.text = "A long one on the Mac"
        model.submit()
        _ = await wait(5) { busy() }
        signal.checkReceive("Phone after stop", at: 11)
        try? await Task.sleep(for: .seconds(1.5))
        let since = Date()
        answer("Phone answer.", delay: 0)
        signal.checkReceive("/stop", at: 12)
        _ = await wait(3) { sent.all.contains { $0.text == L("telegram.stopped") || $0.text == L("telegram.nothingToStop") } }
        check("Signal: /stop is taken at once", Date().timeIntervalSince(since) < 2, sent.all)
        let stopped = sent.all.contains { $0.text == L("telegram.stopped") }
        _ = await wait(30) { asked("Phone after stop") == 1 && !busy() }
        check("Signal: the waiting message is still answered", asked("Phone after stop") == 1, "\(stopped) \(main().suffix(3).map(\.text))")
    }

    // MARK: Messages

    /// Made-up people and numbers; the sending step only notes what it got.
    private static func messages(_ check: (String, Bool, Any) -> Void) async {
        let thread = UUID(), answer = UUID()
        let model = await start(with: [(thread, [NotchModel.Turn(role: "user", text: "tea"), NotchModel.Turn(role: "assistant", text: "About tea")])])
        model.checkRound(answer, in: thread)
        final class Sent: @unchecked Sendable { var all: [String] = []; var many = false; var asked = 0 }
        let sent = Sent()
        let number = "+1 555 010 0001"
        /// Sends through the tool; `pick` answers the card, nil leaves it.
        func send(_ to: String, name: String? = "Sample Person", unsure: Bool = false, pick: Int?) async -> (result: String, card: NotchModel.PendingUserQuestion?) {
            let tool = SendMessageTool(confirm: { to, name, text, unsure in
                try await model.confirmMessage(answerID: answer, to: to, name: name, text: text, unsure: unsure, timeout: 2,
                                               ambiguous: { _, _ in sent.asked += 1; return sent.many })
            }, deliver: { text, to in sent.all.append("\(to)|\(text)"); return nil })
            var input: [String: Any] = ["to": to, "text": "See you at 8.\nBring tea."]
            if let name { input["name"] = name }
            if unsure { input["unsure"] = true }
            let asked = input
            let running = Task { @MainActor in (try? await tool.execute(asked)) ?? "" }
            var card: NotchModel.PendingUserQuestion?
            if await wait(1, until: { model.pendingQuestion(for: answer) != nil }) {
                card = model.pendingQuestion(for: answer)
                if let card, let pick { model.chooseUserOption(card.options[pick], questionID: card.id) }
            }
            return (await running.value, card)
        }
        MessageRecipients.shared.checkForget()
        var r = await send(number, pick: 0)
        check("message: the card has name, number and text", r.card.map {
            $0.question.contains("Sample Person \(number)") && $0.question.contains("See you at 8.\nBring tea.")
                && $0.options.first == L("message.dontSend") && $0.inlineOptions && $0.options.count == 2 } ?? false, r.card?.question ?? "no card")
        check("message: declined: not sent", sent.all.isEmpty && r.result == SendMessageTool.declined, r.result)
        r = await send(number, pick: nil)
        check("message: no answer: not sent, and said so", sent.all.isEmpty && r.result == SendMessageTool.unanswered, r.result)
        let waiting = UnansweredConfirmations.shared.waiting(thread: thread)
        check("message: the confirmation is left waiting", waiting.map(\.title) == [L("message.waiting", "Sample Person \(number)")], waiting.map(\.title))
        r = await send(number, pick: 1)
        check("message: approved: sent once", sent.all == ["\(number)|See you at 8.\nBring tea."] && r.result.hasPrefix("Sent"), sent.all)
        check("message: nothing left waiting", UnansweredConfirmations.shared.waiting(thread: thread).isEmpty, "")
        MessageRecipients.shared.checkForget()
        r = await send("+15550100001", pick: nil)
        check("message: same number after a restart: sent without a card", r.card == nil && sent.all.count == 2, r.result)
        r = await send("+15550100002", pick: nil)
        check("message: another number asks", r.card != nil && sent.all.count == 2, r.result)
        sent.many = true
        r = await send(number, pick: nil)
        check("message: several contacts or numbers: asks again", r.card != nil && sent.all.count == 2, r.result)
        sent.many = false
        r = await send(number, unsure: true, pick: nil)
        check("message: the model is unsure: asks again", r.card != nil && sent.all.count == 2, r.result)
        r = await send("Sample Person", pick: nil)
        check("message: a name is no number", r.card == nil && sent.all.count == 2 && r.result.hasPrefix("Error"), r.result)

        check("message: one contact, one number twice", !MessageContacts.isAmbiguous(listing: "P\nT+1 555 010 0001\nT(555) 010-0001\nEa@example.com", handle: number), "")
        check("message: one contact, two numbers", MessageContacts.isAmbiguous(listing: "P\nT+15550100001\nT+15550100002", handle: number), "")
        check("message: two contacts", MessageContacts.isAmbiguous(listing: "P\nT+15550100001\nP", handle: number), "")
        let script = "osascript -e 'tell application \"Messages\" to send \"hi\" to participant \"%@\"'"
        check("message: a script to a new number has to ask", MessageRecipients.shared.mustAsk(script.replacingOccurrences(of: "%@", with: "+15550100009")), "")
        check("message: a script to an approved number has not", !MessageRecipients.shared.mustAsk(script.replacingOccurrences(of: "%@", with: number)), "")
        check("message: other commands are left alone", !MessageRecipients.shared.mustAsk("ls") && !MessageRecipients.shared.mustAsk("osascript -e 'beep'"), "")
        model.checkRound(answer, in: nil)
        UnansweredConfirmations.shared.forget(thread: thread)
        await emptyArchive()
    }

    // MARK: Claims

    /// A reply that says it changed something after calls that only read, and
    /// the GitHub pages `read_page` answers from the API.
    private static func claims(_ check: (String, Bool, Any) -> Void) {
        let registry = ToolRegistry([ReadPageTool()])
        func call(_ name: String) -> ToolInvocation {
            ToolInvocation(id: UUID().uuidString, name: name, input: [:], result: "ok")
        }
        let read = call("read_page"), ran = call(RunShellTool.toolName)
        check("claims: reading a page only reads, a command may act",
              registry.onlyReads(read) && !registry.onlyReads(ran), "")
        let said = "half_of_snow 已从扫描名单中移除。"
        check("claims: a change after reads alone is questioned",
              AgentHarness.unbackedClaimNote(answer: said, calls: [read], judged: true, onlyRead: true) != nil, "")
        check("claims: a change after a command that worked is kept",
              AgentHarness.unbackedClaimNote(answer: said, calls: [read, ran], judged: true) == nil, "")
        let run = ReadPageTool.githubActionsPath(URL(string: "https://github.com/a/b/actions/runs/12/job/3")!)
        check("claims: a GitHub run page is known", run?.repo == "a/b" && run?.run == "12", "\(String(describing: run))")
        check("claims: another GitHub page is not",
              ReadPageTool.githubActionsPath(URL(string: "https://github.com/a/b/issues/12")!) == nil, "")
    }

    // MARK: Command limit

    /// Which failed commands count, with real commands run in a sample folder.
    private static func shellLimit(_ check: (String, Bool, Any) -> Void) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notchi-shell-limit", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try? "tea\n".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try? "milk\n".write(to: folder.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let here = "cd '\(folder.path)'"
        func ran(_ command: String) async -> ToolInvocation {
            var call = ToolInvocation(id: UUID().uuidString, name: RunShellTool.toolName, input: ["command": command])
            call.result = await ShellRunner.run(command, timeout: 10)
            return call
        }
        func refused(_ command: String) -> ToolInvocation {
            var call = ToolInvocation(id: UUID().uuidString, name: RunShellTool.toolName, input: ["command": command])
            call.result = "The user did not approve this command. It was not run. Do not retry it."
            return call
        }

        var count = FailureCount()
        var stops: [String] = []
        for i in 0..<10 { stops += [count.note(await ran("\(here) && grep word\(i) a.txt"))].compactMap { $0 } }
        stops += [count.note(await ran("ls \(folder.path)"))].compactMap { $0 }
        check("command limit: ten searches without a match, the eleventh command goes on", stops.isEmpty, stops)

        count = FailureCount()
        stops = []
        for i in 0..<10 {
            stops += [count.note(await ran("grep word\(i) '\(folder.path)/a.txt'"))].compactMap { $0 }
            if i % 3 == 0 { stops += [count.note(await ran("echo \(i)"))].compactMap { $0 } }
        }
        for _ in 0..<4 { stops += [count.note(await ran("\(here); diff a.txt b.txt"))].compactMap { $0 } }
        check("command limit: searches and comparisons mixed with successes go on", stops.isEmpty, stops)

        count = FailureCount()
        var at: [Int] = []
        var why = ""
        for i in 1...8 { if let reason = count.note(await ran("false; ls /missing-\(i)")) { at.append(i); why = reason } }
        check("command limit: eight failures in a row stop it, with the reason", at == [8] && why == "8 commands in a row failed", "\(at) \(why)")

        count = FailureCount()
        at = []
        for i in 1...14 {
            if count.note(await ran("ls /missing-\(i)")) != nil { at.append(i) }
            if i == 7 { _ = count.note(await ran("true")) }
        }
        check("command limit: a success starts the count again", at.isEmpty, at)

        count = FailureCount()
        at = []
        for i in 1...4 { if let reason = count.note(await ran("ls /missing")) { at.append(i); why = reason } }
        check("command limit: the same failure stops it the third time", at.first == 3 && why.contains("same call failed 3 times"), "\(at) \(why)")

        count = FailureCount()
        stops = (1...8).compactMap { count.note(refused("rm -rf /sample-\($0)")) }
        let after = count.note(await ran("ls /missing"))
        check("command limit: eight declined commands do not stop it", stops.isEmpty && after == nil, stops)
        count = FailureCount()
        for i in 1...7 { _ = count.note(await ran("ls /missing-\(i)")) }
        _ = count.note(refused("rm -rf /sample"))
        check("command limit: a declined command does not reset the count", count.note(await ran("ls /missing-8")) != nil, "")

        let note = AgentHarness.withdrawnNote([(RunShellTool.toolName, "8 commands in a row failed")])
        check("command limit: the note gives the reason", note.contains("in this answer: 8 commands in a row failed.") && !note.contains("same way"), note)

        func nothing(_ command: String, _ code: Int, _ output: String = "(no output)") -> Bool {
            var call = ToolInvocation(id: "x", name: RunShellTool.toolName, input: ["command": command])
            call.result = "exit code: \(code)\n\(output)"
            return ShellExit.foundNothing(call)
        }
        let quiet: [(String, String)] = [
            ("grep -r word . 2>&1", "(no output)"), ("cat a | grep 'x && y'", "(no output)"), ("LC_ALL=C /usr/bin/grep x a", "(no output)"),
            ("git -C /x diff --exit-code", "+line"), ("git grep word", "(no output)"), ("find . -name a | xargs grep word", "(no output)"),
            ("npm test; rg word", "(no output)"), ("cmp a b", "a b differ"),
        ]
        for (command, output) in quiet { check("no match is no failure: \(command)", nothing(command, 1, output), "") }
        let real: [(String, Int, String)] = [
            ("grep word missing", 2, "grep: missing: No such file"), ("npm test && grep word a", 1, "1 failing"),
            ("grep word a; npm test", 1, "1 failing"), ("npm test", 1, "1 failing"), ("cd /missing && grep word a", 1, "zsh:cd:1: no such file or directory: /missing"),
            ("find . | xargs grep word", 1, "grep: b: Permission denied"), ("set -e; make; grep word a", 1, "make: error"),
            ("git push", 1, "rejected"), ("grep word a | python3 x.py", 1, "Traceback"), ("(grep word a && false)", 1, ""),
        ]
        for (command, code, output) in real { check("still a failure: \(command)", !nothing(command, code, output), "") }
    }

    // MARK: Page scripting

    private final class Browser: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var answers: String?
        var tries: Int { lock.withLock { count } }
        func set(_ reply: String?) { lock.withLock { answers = reply; count = 0 } }
        func run() -> String? { lock.withLock { count += 1; return answers } }
    }

    /// A browser whose scripting fails and comes back, with a stand-in for it.
    private static func pageScript(_ check: (String, Bool, Any) -> Void) async {
        let browser = Browser(), chrome = "com.google.Chrome", safari = "com.apple.Safari"
        MacControlDOM.checkBrowser = { _ in browser.run() }
        defer { MacControlDOM.checkBrowser = nil }
        func answer(_ bundle: String, steps: Int = 3) async -> [Bool] {
            await MacControlDOM.$answer.withValue(UUID()) {
                var got: [Bool] = []
                for _ in 0..<steps { got.append(await MacControlDOM.collect(bundle: bundle) != nil) }
                return got
            }
        }
        for name in ["the switch off, then on", "a slow page, then a normal one", "no window, then a window"] {
            browser.set(nil)
            let off = await answer(chrome)
            check("page scripting, \(name): one try in the answer that fails", off == [false, false, false] && browser.tries == 1, "\(off) \(browser.tries)")
            browser.set("1\tbutton\tNext")
            let on = await answer(chrome)
            check("page scripting, \(name): the next answer works", on == [true, true, true] && browser.tries == 3, "\(on) \(browser.tries)")
        }
        browser.set(nil)
        for _ in 0..<4 { _ = await answer(chrome) }
        check("page scripting, always off: one try per answer", browser.tries == 4, browser.tries)
        browser.set(nil)
        await MacControlDOM.$answer.withValue(UUID()) {
            async let a = MacControlDOM.collect(bundle: chrome)
            async let b = MacControlDOM.collect(bundle: chrome)
            _ = await (a, b)
            check("page scripting: two reads at once try once", browser.tries == 1, browser.tries)
            check("page scripting: the other browser is still tried", !MacControlDOM.supports(chrome) && MacControlDOM.supports(safari), "")
        }
    }

    /// Fills the fields of a sample page and reads them back.
    private static func pageFill(_ check: (String, Bool, Any) -> Void) async {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        web.loadHTMLString("""
        <body><script>window.log=[];</script>
        <input id=plain value=old><input id=max maxlength=5><input id=date type=date><input id=when type=datetime-local>
        <input id=time type=time><input id=month type=month><input id=number type=number value=7><input id=box type=checkbox>
        <select id=pick><option value="">Choose</option><option value=fr>France</option><option value=de>Germany</option>
        <option value=France>Other</option><option value=x disabled>Closed</option></select>
        <input id=secret type=password value=hunter2><input id=stubborn value=keep><input id=late value=keep>
        <input id=money><input id=phone><textarea id=area></textarea><input id=locked value=a readonly>
        <input id=turns value=abc><input id=gone value=abc><button id=go>Go</button><div id=rich contenteditable><b>old</b> text</div>
        <script>
        const $=i=>document.getElementById(i);
        for(const i of ['plain','pick','stubborn'])for(const t of ['input','change'])$(i).addEventListener(t,()=>log.push(i+' '+t));
        $('stubborn').addEventListener('input',()=>{$('stubborn').value='keep'});
        $('late').addEventListener('input',()=>{const e=$('late');if(e.value!=='keep')setTimeout(()=>{e.value='no'},50)});
        $('money').addEventListener('input',()=>{$('money').value=Number($('money').value).toLocaleString('en-US')});
        $('phone').addEventListener('input',()=>{$('phone').value=$('phone').value.replace(/^(\\d{3})(\\d{3})(\\d{4})$/,'($1) $2-$3')});
        $('turns').addEventListener('input',()=>{$('turns').type='password'});
        $('gone').addEventListener('change',()=>{$('gone').remove()});
        [...document.querySelectorAll('input,select,textarea,button,div')].forEach((e,i)=>e.setAttribute('data-notchi-n',i+1));
        window.ready=1;
        </script></body>
        """, baseURL: nil)
        func js(_ code: String) async -> String? {
            await withCheckedContinuation { cont in
                web.evaluateJavaScript(code) { value, _ in cont.resume(returning: value.map { "\($0)" }) }
            }
        }
        var ready = false
        for _ in 0..<100 where !ready { ready = await js("String(window.ready)") == "1"; try? await Task.sleep(for: .milliseconds(50)) }
        check("page fill: the sample page loads", ready, "")
        guard ready else { return }
        func fill(_ id: String, _ text: String) async -> MacControlDOM.Fill {
            guard let n = Int(await js("document.getElementById('\(id)').getAttribute('data-notchi-n')") ?? "") else { return .notFilled("no element") }
            return await MacControlDOM.fill(n, text: text) { await js($0) }
        }
        func value(_ id: String) async -> String { await js("document.getElementById('\(id)').value") ?? "nil" }
        func expect(_ name: String, _ id: String, _ text: String, _ holds: String, _ ok: (MacControlDOM.Fill) -> Bool) async {
            let got = await fill(id, text), now = await value(id)
            check("page fill: \(name)", ok(got) && now == holds, "\(got) holds \(now)")
        }
        func refused(_ words: String...) -> (MacControlDOM.Fill) -> Bool {
            { if case .notFilled(let why) = $0 { return words.allSatisfy(why.contains) } else { return false } }
        }
        let done: (MacControlDOM.Fill) -> Bool = { $0 == .filled(nil) }
        await expect("plain text", "plain", "it's \"new\" \\ 茶", "it's \"new\" \\ 茶", done)
        await expect("an empty text clears it", "plain", "", "", done)
        await expect("a select by its shown text", "pick", "Germany", "de", done)
        await expect("shown text goes before a value", "pick", "France", "fr", done)
        await expect("a select by its value", "pick", "de", "de", done)
        await expect("a missing option changes nothing", "pick", "Spain", "de", refused("no option", "Germany", "France"))
        await expect("a closed option is not chosen", "pick", "Closed", "de", refused("cannot be chosen"))
        for (text, holds) in [("2026-12-27", "2026-12-27"), ("2026年3月5日", "2026-03-05"), ("Dec 9, 2026", "2026-12-09"),
                              ("9 January 2027", "2027-01-09"), ("27/12/2026", "2026-12-27"), ("12/27/2026", "2026-12-27")] {
            await expect("date \(text)", "date", text, holds, done)
        }
        await expect("a date that reads two ways is refused", "date", "03/04/2026", "2026-12-27", refused("two ways", "YYYY-MM-DD"))
        await expect("a date that does not exist is refused", "date", "2026-02-30", "2026-12-27", refused("did not keep"))
        await expect("words are no date", "date", "tomorrow", "2026-12-27", refused("YYYY-MM-DD"))
        await expect("date and time", "when", "2026-12-27 3:30 pm", "2026-12-27T15:30", done)
        await expect("date and time, ISO", "when", "2026-12-28T09:05", "2026-12-28T09:05", done)
        await expect("time", "time", "下午3点", "15:00", done)
        await expect("time, 12 am", "time", "12:15 AM", "00:15", done)
        await expect("month", "month", "2026年4月", "2026-04", done)
        await expect("too long for the field", "max", "abcdefgh", "abcde") { if case .partly(let why) = $0 { return why.contains("first 5 of 8") } else { return false } }
        await expect("letters in a number field", "number", "many", "7", refused("did not keep", "“7”"))
        await expect("a page that puts its text back", "stubborn", "new", "keep", refused("did not keep", "“keep”"))
        await expect("a page that changes it a moment later", "late", "new", "keep", refused("did not keep", "“keep”"))
        await expect("thousands separators the page adds", "money", "1234567", "1,234,567") { $0 == .filled("1,234,567") }
        await expect("a phone number the page formats", "phone", "5551234567", "(555) 123-4567") { $0 == .filled("(555) 123-4567") }
        await expect("several lines", "area", "one\ntwo", "one\ntwo", done)
        await expect("a locked field", "locked", "b", "a", refused("cannot be edited"))
        await expect("a check box takes no text", "box", "yes", "on", refused("click step"))
        let box = await js("String(document.getElementById('box').checked)")
        check("page fill: the check box is left alone", box == "false", box ?? "nil")
        await expect("a button takes no text", "go", "x", "", refused("not a field"))
        await expect("a password field", "secret", "x", "hunter2") { $0 == .password }
        await expect("a field the page turns into a password", "turns", "new", "new") { $0 == .password }
        let gone = await fill("gone", "new")
        check("page fill: a field the page removes", refused("replaced the field")(gone), gone)
        let rich = await fill("rich", "new words"), richText = await js("document.getElementById('rich').innerText") ?? ""
        check("page fill: editable text", rich == .filled(nil) && richText == "new words", "\(rich) \(richText)")
        let log = await js("log.join(',')") ?? ""
        check("page fill: the page hears input and change, also when the old value goes back",
              log.contains("plain input,plain change") && log.contains("pick input,pick change")
              && log.components(separatedBy: "stubborn input").count == 3, log)
    }

    // MARK: Dictation

    /// Closing, moving and sending while dictation starts, records and
    /// finishes. The microphone and the recognizer are stand-ins.
    private static func dictation(_ check: (String, Bool, Any) -> Void) async {
        let voice = VoiceInput.shared
        let model = await start(with: [])
        let notch: CGDirectDisplayID = 1, other: CGDirectDisplayID = 2
        func begin(_ line: String = "") async -> Int {
            model.text = line
            voice.checkStart = {}
            await voice.start(into: model)
            return voice.checkDraft
        }
        /// Closes at once: the beats before it are for the eye.
        func shut() { model.fullClose() }

        model.openPanel(on: notch)
        var draft = await begin("Buy")
        check("dictation: records", voice.isRecording, "")
        voice.checkReceive(nil, "milk", draft: draft, into: model)
        check("dictation: writes into the input", model.text == "Buy milk", model.text)
        model.collapseOnResignKey(from: notch)
        model.collapseOnLeave(from: notch)
        check("dictation: a click beside the open panel does not stop it", model.open && voice.isRecording, model.open)
        shut()
        check("dictation: closing the panel stops it", !model.open && !voice.isRecording, "")
        voice.checkReceive("milk and tea", draft: draft, into: model)
        check("dictation: closed, nothing shows in the cleared field", model.text.isEmpty, model.text)
        model.openPanel(on: notch)
        check("dictation: the last phrase is in the input at the next open", model.text == "Buy milk and tea", model.text)

        draft = await begin("One")
        voice.checkReceive("two", draft: draft, into: model)
        model.text = "One two, edited"
        shut()
        voice.checkReceive("three", draft: draft, into: model)
        model.openPanel(on: notch)
        check("dictation: text edited by hand before the close stays", model.text == "One two, edited three", model.text)

        draft = await begin()
        model.collapseOnResignKey(from: notch)
        check("dictation: nothing said yet, a click beside still does not stop it", model.open && voice.isRecording, model.open)
        shut()
        model.openPanel(on: notch)
        voice.checkReceive("late", draft: draft, into: model)
        check("dictation: reopened before the last phrase: it lands in the input", model.text == "late", model.text)

        draft = await begin("Draft")
        shut()
        model.openPanel(on: notch)
        model.text = "Something else"
        voice.checkReceive("late", draft: draft, into: model)
        check("dictation: another line in the input by then is left alone", model.text == "Something else", model.text)

        // The menu bar card and the Notchi window use the same model on
        // displays of their own.
        for (name, from, to) in [("panel to window", notch, NotchModel.workspaceDisplay),
                                 ("window to panel", NotchModel.workspaceDisplay, notch),
                                 ("card to window", NotchModel.menuBarCardDisplay, NotchModel.workspaceDisplay),
                                 ("panel to another screen", notch, other)] {
            shut()
            model.openPanel(on: from)
            draft = await begin("Move")
            model.openPanel(on: from)
            check("dictation, \(name): entering the same one again changes nothing", voice.isRecording, "")
            model.openPanel(on: to)
            check("dictation, \(name): stopped, text kept", !voice.isRecording && model.open && model.text == "Move", model.text)
            voice.checkReceive("it", draft: draft, into: model)
            check("dictation, \(name): the last phrase arrives", model.text == "Move it", model.text)
        }
        shut()
        for (name, display) in [("card", NotchModel.menuBarCardDisplay), ("window", NotchModel.workspaceDisplay)] {
            model.openPanel(on: display)
            draft = await begin("Keep")
            shut()
            voice.checkReceive("this", draft: draft, into: model)
            let stopped = !voice.isRecording
            model.openPanel(on: display)
            check("dictation: closing the \(name) stops it and keeps the text", stopped && model.text == "Keep this", model.text)
            model.text = ""
            shut()
        }

        // Closed while the microphone is still starting.
        for name in ["closed", "moved", "sent"] {
            model.openPanel(on: notch)
            model.newChat()
            model.text = name == "sent" ? ":sample" : ""
            final class Gate { var open: CheckedContinuation<Void, Never>? }
            let gate = Gate()
            voice.checkStart = { await withCheckedContinuation { gate.open = $0 } }
            let starting = Task { @MainActor in await voice.start(into: model) }
            _ = await wait(2) { gate.open != nil }
            switch name {
            case "closed": shut()
            case "moved": model.openPanel(on: other)
            default: voice.lineSent(from: model)
            }
            gate.open?.resume()
            await starting.value
            check("dictation: \(name) while still starting: never records", !voice.isRecording, "")
            shut()
        }
        model.openPanel(on: notch)
        model.newChat()
        draft = await begin("Again")
        check("dictation: starts normally afterwards", voice.isRecording, "")

        // Sending. Notes go to a folder of the check's own.
        let destination = NoteDestination.current, folder = FileNotesService.folderPath
        let notes = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        NoteDestination.current = .markdownFolder
        FileNotesService.folderPath = notes.path
        model.submitNote()
        check("dictation: a note filed by code leaves it running", voice.isRecording, "")
        model.manualPanelOverride = .note
        model.text = "Send me"
        voice.checkReceive("now", draft: draft, into: model)
        model.submitCurrent()
        check("dictation: sending stops it, the input is empty", !voice.isRecording && model.text.isEmpty, model.text)
        voice.checkReceive("now please", draft: draft, into: model)
        voice.checkReceive(nil, "please", draft: draft, into: model)
        check("dictation: results after the send are dropped", model.text.isEmpty, model.text)
        draft = await begin()
        model.submitCurrent()
        check("dictation: Return on an empty input sends nothing and keeps it", voice.isRecording, "")
        voice.checkReceive("next", draft: draft, into: model)
        check("dictation: the next line takes dictation again", model.text == "next", model.text)
        let entry = (try? FileManager.default.contentsOfDirectory(at: notes, includingPropertiesForKeys: nil))?.first
        _ = await wait(2) { entry.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.contains("Send me now") ?? false }
        voice.stop()
        model.text = ""
        shut()
        NoteDestination.current = destination
        FileNotesService.folderPath = folder
        try? FileManager.default.removeItem(at: notes)
        await emptyArchive()
    }

    // MARK: Closed lid

    /// The lid setting with Feishu. `pmset`, the sudo rule and the
    /// administrator dialog are stand-ins; nothing on this Mac changes.
    private static func lid(_ check: (String, Bool, Any) -> Void) async {
        let telegram = TelegramBridge.shared, feishu = FeishuBridge.shared
        let stub = TelegramBridge.LidCheck()
        telegram.checkLid(stub)
        feishu.checkListen(paired: false, listening: false)
        if telegram.answersWithLidClosed { await telegram.setAnswersWithLidClosed(false) }
        check("lid: off without a channel: no dialog", stub.prompts == 0 && stub.disabled.isEmpty, stub.prompts)

        feishu.checkListen(paired: true, listening: true)
        telegram.checkLidSettled()
        check("lid: switch off: Feishu starting changes nothing", stub.prompts == 0 && stub.disabled.isEmpty, stub.disabled)
        feishu.checkListen(paired: true, listening: false)

        await telegram.setAnswersWithLidClosed(true)
        check("lid: turned on with only Feishu paired: one dialog", stub.prompts == 1 && stub.rule && telegram.answersWithLidClosed, stub.prompts)
        check("lid: Feishu not listening: lid sleep untouched", stub.disabled.isEmpty, stub.disabled)
        feishu.checkListen(paired: true, listening: true)
        telegram.checkLidSettled()
        check("lid: Feishu starts listening: lid sleep off", stub.disabled == [true], stub.disabled)
        feishu.checkListen(paired: true, listening: false)
        feishu.checkListen(paired: true, listening: true)
        telegram.checkLidSettled()
        check("lid: a reconnect ends with lid sleep off", stub.disabled == [true, false, true], stub.disabled)
        feishu.checkListen(paired: true, listening: false)
        telegram.checkLidSettled()
        check("lid: Feishu stops: lid sleep back on", stub.disabled.last == false, stub.disabled)
        feishu.checkListen(paired: true, listening: true)
        telegram.checkLidSettled()
        telegram.restoreLidSleep()
        check("lid: quitting turns lid sleep back on", stub.disabled.last == false, stub.disabled)
        check("lid: no further dialog", stub.prompts == 1, stub.prompts)
        await telegram.setAnswersWithLidClosed(false)
        check("lid: turned off: one dialog, rule removed", stub.prompts == 2 && !stub.rule && !telegram.answersWithLidClosed, stub.prompts)

        // The switch was left on by an earlier version, the rule never installed.
        feishu.checkListen(paired: false, listening: false)
        await telegram.setAnswersWithLidClosed(true)
        let before = stub.prompts, changes = stub.disabled.count
        feishu.checkListen(paired: true, listening: true)
        telegram.applyLidSleep()
        telegram.checkLidSettled()
        try? await Task.sleep(for: .seconds(0.3))
        check("lid: at launch, on without the rule: no dialog, no change", stub.prompts == before && stub.disabled.count == changes, stub.prompts)
        feishu.checkListen(paired: true, listening: true, justPaired: true)
        _ = await wait(2) { stub.prompts > before }
        check("lid: pairing Feishu asks once", stub.prompts == before + 1 && stub.rule && stub.disabled.last == true, stub.disabled)
        await telegram.setAnswersWithLidClosed(false)
        feishu.checkListen(paired: false, listening: false)
        await telegram.setAnswersWithLidClosed(true)
        stub.agree = false
        feishu.checkListen(paired: true, listening: true, justPaired: true)
        _ = await wait(2) { !telegram.answersWithLidClosed }
        check("lid: pairing, dialog declined: the switch goes off", !telegram.answersWithLidClosed && !stub.rule, "")
        feishu.checkListen(paired: false, listening: false)
    }

    // MARK: Telegram files

    /// Photos and files sent in answer to a code task and after `/note`. Every
    /// Bot API call is answered here; nothing is sent.
    private static func telegramFiles(_ check: (String, Bool, Any) -> Void) async {
        let telegram = TelegramBridge.shared, manager = AgentTaskManager.shared
        let model = await start(with: [])
        let before = telegram.model
        telegram.model = model
        let chat: Int64 = 4242
        final class Box { var sent: [String] = [] }
        let box = Box()
        let jpeg = NotchModel.encodeJPEGForVision(picture(.red)) ?? Data()
        telegram.checkOwner(chat)
        telegram.checkCall = { method, params in
            if method == "sendMessage" { box.sent.append(params["text"] as? String ?? "") }
            if method == "getFile" { return ["ok": true, "result": ["file_path": "photos/\(params["file_id"] as? String ?? "")"]] }
            return ["ok": true, "result": ["message_id": 900]]
        }
        TelegramBridge.checkFile = { name in
            name.hasPrefix("bad") ? nil : name.hasSuffix(".txt") ? Data("Sample file words".utf8) : jpeg
        }
        var number = 100
        func message(_ fields: [String: Any]) -> [String: Any] {
            number += 1
            return ["message_id": number, "chat": ["id": chat, "type": "private"]].merging(fields) { $1 }
        }
        func photo(_ name: String) -> [[String: Any]] { [["file_id": name, "file_unique_id": name]] }
        let document: [String: Any] = ["file_id": "a.txt", "file_unique_id": "a", "file_name": "list.txt", "mime_type": "text/plain"]

        manager._debugSeedRunning(prompt: "Sample task", activity: "", elapsed: 1)
        guard let task = manager.tasks.last?.id else { return check("telegram: a sample task", false, "") }
        telegram.checkReport(50, chat: chat, task: task)
        let reply: [String: Any] = ["message_id": 50, "chat": ["id": chat, "type": "private"], "text": "Report"]
        func answer(_ fields: [String: Any]) async -> (prompt: String, images: Int)? {
            let had = manager.checkQueued(task).count
            telegram.checkRoute(message(fields.merging(["reply_to_message": reply]) { $1 }))
            _ = await wait(8) { manager.checkQueued(task).count > had }
            return manager.checkQueued(task).count > had ? manager.checkQueued(task).last : nil
        }
        var got = await answer(["text": "Only words"])
        check("telegram, task reply: text as before", got?.prompt == "Only words" && got?.images == 0, got as Any)
        got = await answer(["photo": photo("one.jpg"), "caption": "Match this"])
        check("telegram, task reply: photo with a caption", got?.prompt == "Match this" && got?.images == 1, got as Any)
        got = await answer(["photo": photo("two.jpg")])
        check("telegram, task reply: photo alone", got.map { NotchModel.isImageOnlyPrompt($0.prompt) && $0.images == 1 } ?? false, got as Any)
        got = await answer(["document": document, "caption": "Use the list"])
        check("telegram, task reply: file with a caption", got.map { $0.prompt.hasPrefix("Use the list") && $0.prompt.contains("Sample file words") && $0.prompt.contains("list.txt") } ?? false, got as Any)
        got = await answer(["document": document])
        check("telegram, task reply: file alone", got.map { $0.prompt.hasPrefix(L("file.drop.defaultQuestion")) && $0.prompt.contains("Sample file words") } ?? false, got as Any)
        got = await answer(["photo": photo("bad.jpg"), "caption": "Look"])
        check("telegram, task reply: failed download: the task is told", got.map { $0.prompt.hasPrefix("Look") && $0.prompt.contains("could not be downloaded") && $0.images == 0 } ?? false, got as Any)
        check("telegram, task reply: no other round was started", model.history.isEmpty, model.history.count)
        manager.checkDrop(task)
        // Each of the six rounds says the task is gone; none may answer for a note below.
        let ended = await wait(6) { box.sent.filter { $0 == L("telegram.failed") }.count >= 6 }
        check("telegram, task reply: every round is followed to its end", ended, box.sent)

        // Notes, in a folder of the check's own.
        let destination = NoteDestination.current, folder = FileNotesService.folderPath
        let notes = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        NoteDestination.current = .markdownFolder
        FileNotesService.folderPath = notes.path
        func stored() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: notes.path)) ?? []).sorted() }
        func body() -> String {
            stored().first { $0.hasSuffix(".md") }.flatMap { try? String(contentsOf: notes.appendingPathComponent($0), encoding: .utf8) } ?? ""
        }
        func pictures() -> [String] { stored().filter { !$0.hasSuffix(".md") } }
        func note(_ messages: [[String: Any]], command: String = "/note") async -> String {
            telegram.checkRoute(message(["text": command]))
            _ = await wait(2) { box.sent.last.map { $0 == L("note.placeholder") || $0 == L("remind.placeholder") } ?? false }
            let had = box.sent.count
            for fields in messages { telegram.checkRoute(message(fields)) }
            _ = await wait(8) { box.sent.count > had }
            return box.sent.count > had ? box.sent[had] : ""
        }
        var said = await note([["text": "Plain words"]])
        check("telegram, note: text only as before", said == L("feedback.addedFile") && body().contains("Plain words") && pictures().isEmpty, said)
        said = await note([["photo": photo("one.jpg"), "caption": "Shelf idea"]])
        check("telegram, note: the photo is beside the note", said == L("feedback.addedFile") && pictures().count == 1
              && body().contains("Shelf idea\n\n![](\(pictures().first ?? "?"))"), body())
        check("telegram, note: the stored photo is whole", pictures().first.flatMap { try? Data(contentsOf: notes.appendingPathComponent($0)) } == jpeg, pictures())
        check("telegram, note: Recent shows the words", model.history.first?.q == "Shelf idea", model.history.first?.q ?? "")
        said = await note([["photo": photo("two.jpg")]])
        check("telegram, note: photo alone", said == L("feedback.addedFile") && pictures().count == 2, said)
        said = await note([["photo": photo("three.jpg"), "caption": "Both", "media_group_id": "g"], ["photo": photo("bad.jpg"), "media_group_id": "g"]])
        check("telegram, note: one of two fails: said so", said == L("feedback.addedFile") + "\n" + L("telegram.note.picturesLost", 1) && pictures().count == 3, said)
        said = await note([["photo": photo("bad.jpg"), "caption": "Kept words"]])
        check("telegram, note: failed download: the text is saved and said so", said == L("feedback.addedFile") + "\n" + L("telegram.note.textOnly")
              && body().contains("Kept words") && pictures().count == 3, said)
        said = await note([["photo": photo("bad.jpg")]])
        check("telegram, note: failed download, no text: only that is said", said == L("telegram.note.picturesLost", 1), said)
        // A file where the folder should be: the note cannot be written.
        let blocked = FileManager.default.temporaryDirectory.appendingPathComponent("blocked-\(UUID().uuidString)")
        try? Data().write(to: blocked)
        FileNotesService.folderPath = blocked.path
        said = await note([["photo": photo("one.jpg"), "caption": "No folder"]])
        check("telegram, note: folder gone: the error, not a false success", said == L("notes.file.error.folder"), said)
        try? FileManager.default.removeItem(at: blocked)

        NoteDestination.current = destination
        FileNotesService.folderPath = folder
        try? FileManager.default.removeItem(at: notes)
        telegram.checkCall = nil
        TelegramBridge.checkFile = nil
        telegram.model = before
        await emptyArchive()
    }

    // MARK: Loops

    private static func loops(_ model: NotchModel, _ out: URL, _ check: (String, Bool, Any) -> Void) async {
        let files = FileManager.default
        let manager = ChatLoopManager.shared
        let folder = files.temporaryDirectory.appendingPathComponent("loop-check-\(UUID().uuidString)", isDirectory: true)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let list = folder.appendingPathComponent("list.txt")
        try? Data("one".utf8).write(to: list)
        let reply = out.appendingPathComponent("reply.json")
        func answer(_ text: String, command: String? = nil) {
            var body = ["text": text]
            if let command { body["command"] = command }
            try? JSONEncoder().encode(body).write(to: reply)
        }
        defer { try? files.removeItem(at: reply) }
        /// The rounds' requests: their last message's text, and all pictures.
        func rounds() -> [(text: String, pictures: [String])] {
            ((try? files.contentsOfDirectory(atPath: out.path)) ?? []).filter { $0.hasPrefix("request-") }.sorted()
                .compactMap { name in
                    guard let data = try? Data(contentsOf: out.appendingPathComponent(name)),
                          let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          body["tools"] != nil, let messages = body["messages"] as? [[String: Any]],
                          let last = messages.last(where: { $0["role"] as? String == "user" }) else { return nil }
                    let parts = messages.flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
                    let text = (last["content"] as? String)
                        ?? ((last["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
                    guard text.contains("Check the list") else { return nil }
                    return (text, parts.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String })
                }
        }
        answer("All of it is there.")
        model.newChat()
        model.handleWindowFileDrop([list])
        model.askComposeImages = [picture(.red)]
        model.text = "Check the list"
        model.loopIntervalMinutes = 60
        model.submitCurrent()
        _ = await wait(30) { manager.loops.last?.isWaiting == true }
        guard let loop = manager.loops.last, loop.isWaiting else {
            check("loop: the first round ends", false, manager.loops.map(\.rounds)); return
        }
        func talk() -> [NotchModel.Turn] { model.history.first { $0.id == loop.threadID }?.conversation ?? [] }
        let asked = talk().first
        check("loop: file and picture under the first message",
              asked.flatMap { NotchModel.fileEnvelopeQuote(in: $0.text) }?.selection == "list.txt"
              && asked?.imageFiles.count == 1 && asked?.hidesUserBubble == false, asked?.text ?? "")
        check("loop: the prompt is the line alone", loop.prompt == "Check the list", loop.prompt)
        check("loop: the first round gets both", rounds().count == 1 && rounds()[0].text.contains(list.path)
              && rounds()[0].pictures.count == 1, rounds().map(\.pictures.count))
        check("loop: an answer without a missing file is left alone", talk().last?.text == "All of it is there.", talk().last?.text ?? "")

        func next() async {
            let had = manager.loop(for: loop.id)?.rounds ?? 0
            manager.stop(loop.id)
            manager.resume(loop.id)
            _ = await wait(30) { manager.loop(for: loop.id).map { $0.rounds > had && $0.isWaiting } ?? false }
        }
        await next()
        check("loop: stopped and continued: the same file and picture", rounds().count == 2
              && rounds()[1].text.contains(list.path) && rounds()[1].pictures == rounds()[0].pictures, rounds().last?.pictures.count ?? 0)

        // A restart, with the message's picture and the file gone.
        for name in asked?.imageFiles ?? [] { try? files.removeItem(at: NotchModel.historyImageURL(name)) }
        try? files.removeItem(at: list)
        manager.checkReload()
        check("loop: kept over a restart", manager.loop(for: loop.id)?.attached == loop.attached && loop.attached != nil, "")
        await next()
        check("loop: the picture is still sent", rounds().count == 3 && rounds()[2].pictures == rounds()[0].pictures,
              rounds().last?.pictures.count ?? 0)
        check("loop: the round names the missing file", talk().last?.text.contains(L("loop.fileMissing", "list.txt")) == true
              && rounds().last?.text.contains("Not found") == true, talk().last?.text ?? "")
        answer(LoopInterval.silentMarker)
        await next()
        check("loop: also when it had nothing else to say", talk().last?.text == L("loop.fileMissing", "list.txt"), talk().last?.text ?? "")

        // Without attachments, as before.
        answer("Fine.")
        model.newChat()
        model.text = "Check the list again"
        model.loopIntervalMinutes = 60
        model.submitCurrent()
        _ = await wait(30) { manager.loops.last?.id != loop.id && manager.loops.last?.isWaiting == true }
        check("loop, nothing attached: as before", manager.loops.last?.attached == nil
              && rounds().last?.pictures.isEmpty == true && rounds().last?.text.contains("<attached_file") == false, "")
        if let last = manager.loops.last { manager.stop(last.id) }

        let copies = LoopAttachments.folder(of: loop.id)
        let had = files.fileExists(atPath: copies.path)
        manager.stop(loop.id)
        model.newChat()
        model.deleteHistory(id: loop.threadID)
        check("loop: its picture copy goes with it", had && !files.fileExists(atPath: copies.path), had)

        // A command started by an answer that is over when it ends.
        answer("Started it.", command: "sleep 4; echo all-done")
        let simple = CustomProvider.simpleMode
        CustomProvider.simpleMode = false
        defer { CustomProvider.simpleMode = simple }
        model.newChat()
        model.checkNotices = { _, _ in }
        model.text = "Start the build"
        model.submit()
        _ = await wait(30) { !model.isStreaming && model.turns.last?.role == "assistant" }
        let thread = model.threadHistoryID
        let shown = model.turns.count
        check("command, whole round: the answer does not wait", model.turns.last?.text.contains("Started it.") == true
              && BackgroundJobs.shared.recent(thread: thread).last?.ended == nil
              && BackgroundJobs.shared.recent(thread: thread).count == 1, model.turns.map(\.text))
        _ = await wait(12) { model.turns.count > shown }
        check("command, whole round: the end is told after it", model.turns.count == shown + 1
              && model.turns.last?.text.contains("sleep 4; echo all-done") == true
              && model.history.first { $0.id == thread }?.conversation.last?.id == model.turns.last?.id, model.turns.map(\.text))
    }

    // MARK: Esc

    /// The Esc watch with a short time to disarm. Esc itself is sent through
    /// the handler: a copy of the app has no permission to watch keys.
    private static func escape(_ check: (String, Bool, Any) -> Void) async {
        let session = MacControlSession.shared
        session.linger = 0.4
        defer { session.linger = 60 }
        final class Stops: @unchecked Sendable { var ids: [UUID] = [] }
        let stops = Stops()
        func arm(_ id: UUID) async {
            await session.arm(answerID: id, app: "Sample") { await MainActor.run { stops.ids.append(id) } }
        }
        let a = UUID(), b = UUID()

        session.actionBegan(a)
        await arm(a)
        try? await Task.sleep(for: .seconds(1))
        check("Esc: on past the time limit while an action runs", session.isArmed, "")
        session.notePostedEscape()
        session.escapePressed()
        check("Esc: Notchi's own Esc stops nothing", session.isArmed && !session.isStopped(a), "")
        try? await Task.sleep(for: .seconds(0.7))
        session.escapePressed()
        try? await Task.sleep(for: .seconds(0.2))
        check("Esc: stops the run and takes the hint away", !session.isArmed && session.isStopped(a) && stops.ids == [a], stops.ids)
        session.actionEnded(a)

        let c = UUID()
        session.actionBegan(b); await arm(b)
        session.actionBegan(c); await arm(c)
        session.actionEnded(b)
        try? await Task.sleep(for: .seconds(0.7))
        check("Esc: two answers, one waiting: still on", session.isArmed, "")
        session.escapePressed()
        try? await Task.sleep(for: .seconds(0.2))
        check("Esc: stops both", session.isStopped(b) && session.isStopped(c) && Set(stops.ids) == [a, b, c], stops.ids.count)
        session.actionEnded(c)

        let d = UUID(), e = UUID()
        session.actionBegan(d); await arm(d)
        session.actionBegan(e); await arm(e)
        session.actionEnded(d)
        session.answerEnded(d)
        check("Esc: the other answer ending leaves it on", session.isArmed, "")
        session.actionEnded(e)
        check("Esc: on between two actions", session.isArmed, "")
        try? await Task.sleep(for: .seconds(0.7))
        check("Esc: goes when idle", !session.isArmed && !session.isStopped(e), "")
        session.actionBegan(e); await arm(e)
        session.actionEnded(e)
        session.answerEnded(e)
        check("Esc: goes when the answer ends", !session.isArmed, "")
    }

    // MARK: Retry

    private static func picture(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 40, height: 30), flipped: false) { color.setFill(); $0.fill(); return true }
    }

    private static func retry(_ model: NotchModel, _ out: URL, _ port: String,
                              _ check: (String, Bool, Any) -> Void) async {
        UserDefaults.standard.set("http://127.0.0.1:\(port)", forKey: "NoNoBaseURL") // internal-state: self-check, in its own settings
        CustomProvider.baseURL = "http://127.0.0.1:\(port)/v1"
        APIKeyStore.save("sample", for: .custom)
        APIKeyStore.saveModel("sample-model", for: .custom)
        APIKeyStore.save("sample", for: .nono)
        APIKeyStore.selectedProvider = .custom
        model.setService(AppDelegate.makeService(provider: .custom, apiKey: "sample", model: "sample-model"))
        // Each question starts a thread of its own.
        model.unifiedThreadsEnabled = false
        defer { model.unifiedThreadsEnabled = true }

        /// The pictures of each request that carried any, in order.
        func requests() -> [[String]] {
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? [])
                .filter { $0.hasPrefix("request-") }.sorted()
            return files.compactMap { name in
                guard let data = try? Data(contentsOf: out.appendingPathComponent(name)),
                      let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let messages = body["messages"] as? [[String: Any]] else { return nil }
                let pictures = messages.flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
                    .compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String }
                    .map { String($0.split(separator: ",").last ?? "") }
                return pictures.isEmpty ? nil : pictures
            }
        }
        func failedRound(_ line: String, _ pictures: [NSImage]) async -> NotchModel.Turn? {
            model.newChat()
            model.text = line
            model.askComposeImages = pictures
            model.submit()
            _ = await wait(30) { model.visibleAskError != nil }
            return model.turns.last { $0.role == "user" }
        }

        for (name, line) in [("caption", "Which one is red?"), ("pictures only", "")] {
            let asked = await failedRound(line, [picture(.red), picture(.blue)])
            check("\(name): the round failed", model.visibleAskError != nil && asked?.imageFiles.count == 2,
                  model.turns.map(\.text))
            guard let asked, model.visibleAskError != nil else { continue }
            let saved = asked.imageFiles.compactMap { try? Data(contentsOf: NotchModel.historyImageURL($0)).base64EncodedString() }
            check("\(name): two different pictures", Set(saved).count == 2, saved.count)

            for way in ["retry", "retry with Notchi"] {
                let sent = requests().count
                let new = picture(.green)
                model.text = "a new line"
                model.askComposeImages = [new]
                if way == "retry" { model.retryLastAsk() } else { model.retryLastAskOnNotchi() }
                let bubble = model.turns.last { $0.role == "user" }
                check("\(name), \(way): the bubble keeps text and pictures",
                      bubble?.text == asked.text && bubble?.imageFiles == asked.imageFiles && bubble?.id != asked.id
                        && model.turns.count == 2, bubble?.text ?? "")
                check("\(name), \(way): the draft stays", model.text == "a new line"
                      && model.askComposeImages.count == 1 && model.askComposeImages.first === new, model.text)
                _ = await wait(30) { model.visibleAskError != nil && !model.isStreaming }
                let now = requests()
                check("\(name), \(way): same pictures, same order", now.count > sent && now.last == saved,
                      "\(now.count - sent) requests, \(now.last?.count ?? 0) pictures")
                check("\(name), \(way): files unchanged on disk", asked.imageFiles
                    .compactMap { try? Data(contentsOf: NotchModel.historyImageURL($0)).base64EncodedString() } == saved, "")
            }
            if line.isEmpty {
                check("pictures only: no stand-in line in the bubble",
                      model.turns.first.map { NotchModel.isImageOnlyPrompt($0.text) } == true, model.turns.first?.text ?? "")
            }
        }

        // A phone's "try again".
        let thread = model.threadHistoryID
        let files = model.turns.first?.imageFiles ?? []
        var sent = requests().count
        model.newChat()
        _ = model.retryTelegramRound(threadID: thread)
        _ = await wait(30) { requests().count > sent }
        check("phone: same pictures", requests().count > sent && requests().last == files
            .compactMap { try? Data(contentsOf: NotchModel.historyImageURL($0)).base64EncodedString() }, requests().count - sent)

        // One file gone.
        let asked = await failedRound("Compare them", [picture(.red), picture(.blue)])
        model.text = "a new line"
        try? FileManager.default.removeItem(at: NotchModel.historyImageURL(asked?.imageFiles.last ?? "none"))
        sent = requests().count
        model.retryLastAsk()
        try? await Task.sleep(for: .seconds(2))
        check("missing file: nothing sent", requests().count == sent && !model.isStreaming, requests().count - sent)
        check("missing file: said so, input back", model.turns.last?.text == L("ask.retryImagesGone")
              && model.visibleAskError == nil && model.text == "a new line", model.turns.last?.text ?? "")
        check("missing file: the question stays", model.turns.first?.id == asked?.id, model.turns.count)
        model.text = ""
    }

    // MARK: Keys

    private static func field(in view: NSView) -> PromptTextView? {
        (view as? PromptTextView) ?? view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static func keys(_ model: NotchModel, _ check: (String, Bool, Any) -> Void) async {
        let window = OffscreenSettingsShot.ParkedWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 760, height: 560),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = StandaloneWindowStyle.content(
            WorkspaceRootView(model: model, sidePage: model.sidePage).environmentObject(Localization.shared), sizing: [])
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))

        func show() {
            var answer = NotchModel.Turn(role: "assistant", text: "The first half")
            answer.streaming = true
            model.debugShow([NotchModel.Turn(role: "user", text: "Tell me about tea"), answer], asMain: false)
            model.cancelReply()
            model.beginReply(quote: "The first half")
            model.text = ""
        }
        show()
        _ = await wait(5) { window.contentView.flatMap { field(in: $0) } != nil }
        guard let input = window.contentView.flatMap({ field(in: $0) }) else { check("keys: field found", false, ""); return }
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                             charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: code)!
        }
        let surfaces: [(String, NotchMetrics)] = [
            ("notch", NotchMetrics(canvasWidth: 760, displayID: 1)),
            ("card", NotchMetrics(canvasWidth: 760, displayID: 1, floating: true)),
            ("window", NotchMetrics(canvasWidth: 760, displayID: NotchModel.workspaceDisplay)),
        ]
        for (name, metrics) in surfaces {
            show()
            model.open = true
            try? await Task.sleep(for: .milliseconds(300))
            let handler = PanelKeyHandler(model: model, metrics: metrics, reduceMotion: true)
            window.makeFirstResponder(input)
            input.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0),
                                replacementRange: NSRange(location: NSNotFound, length: 0))
            check("\(name): composing", window.isComposingText && press(53).window === window, input.string)
            let plain = [53, 123, 124, 125, 126, 48].map { handler.handle(press($0)) }
            check("\(name): Esc, arrows and Tab go to the input method", !plain.contains(true), plain)
            check("\(name): arrow flags and Caps Lock too", !handler.handle(press(126, [.numericPad, .function]))
                  && !handler.handle(press(53, .capsLock)), "")
            check("\(name): ⌘↑ and ⌘↓ leave the reply alone", !handler.handle(press(126, .command))
                  && !handler.handle(press(125, .command)), "")
            check("\(name): answer, quote and panel stay", model.isStreaming && model.open
                  && model.activeReplyQuote == "The first half", "")
            input.unmarkText()
            input.string = ""
            model.text = ""
            check("\(name): without composing Esc stops the answer", handler.handle(press(53)) && !model.isStreaming, "")
        }
        window.orderOut(nil)
    }

    // MARK: The Notchi window

    /// The window as the window server has it, off every screen.
    private static func save(_ window: NSWindow, _ name: String, _ out: URL) {
        typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        window.displayIfNeeded()
        CATransaction.flush()
        guard let image = unsafeBitCast(symbol, to: Create.self)(.null, 1 << 3, UInt32(window.windowNumber), 1 << 3)?.takeRetainedValue(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: out.appendingPathComponent(name + ".png"))
    }

    private static func parked(_ size: NSSize) -> KeyWindow {
        let window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                               styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private static func windowParts(_ model: NotchModel, _ out: URL, _ check: (String, Bool, Any) -> Void) async {
        // The shortcut.
        let taken = AppShortcutStore.conflictOwner(for: AppShortcutAction.sidebar.defaultChord)
        check("sidebar: ⌘B is taken for another action", taken == L("shortcuts.sidebar"), taken as Any)
        check("sidebar: its default collides with nothing",
              AppShortcutStore.conflictOwner(for: AppShortcutAction.sidebar.defaultChord, editingAction: .sidebar) == nil, "")

        let name = "notchi-feature-check-window"
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
        let side = WorkspaceSidebar()
        let window = parked(NSSize(width: 1080, height: 700))
        StandaloneWindowStyle.apply(to: window, toolbar: "NotchiCheckToolbar")
        window.contentView = StandaloneWindowStyle.content(
            WorkspaceRootView(model: model, sidePage: model.sidePage, store: store, side: side)
                .environmentObject(Localization.shared), sizing: [])
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ text: String = "\u{1B}") {
            NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: text,
                                             charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
        }
        func settle(_ ms: Int = 700) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func docked() -> Bool { store.object(forKey: "workspaceSidebarShown") as? Bool ?? true }
        func show() {
            var answer = NotchModel.Turn(role: "assistant", text: "The first half of a sample answer about tea.")
            answer.streaming = true
            model.debugShow([NotchModel.Turn(role: "user", text: "Tell me about tea"), answer], asMain: false)
            model.cancelReply()
            model.beginReply(quote: "The first half")
        }
        show()
        _ = await wait(5) { window.contentView.flatMap { field(in: $0) } != nil }
        await settle()
        guard let input = window.contentView.flatMap({ field(in: $0) }) else { check("window: field found", false, ""); return }
        window.makeFirstResponder(input)
        model.text = "A draft"
        press(11, .command, "b")
        await settle()
        check("sidebar: ⌘B closes the docked one", !docked() && !side.over, docked())
        press(11, .command, "b")
        await settle()
        check("sidebar: ⌘B opens it again", docked(), docked())
        save(window, "window-docked", out)
        for shown in [false, true] {
            NotificationCenter.default.post(name: .sidebarToggleRequested, object: nil)
            await settle()
            check("sidebar: the menu item switches it to \(shown)", docked() == shown, docked())
        }
        for x in [700.0, 738.0] {
            OffscreenSettingsShot.perform("hover", ["x": "\(x)", "y": "26"], in: window)
            await settle(900)
            save(window, "window-hint-\(Int(x))", out)
            OffscreenSettingsShot.perform("click", ["x": "300", "y": "20"], in: window)
            await settle(300)
        }

        window.setContentSize(NSSize(width: 640, height: 620))
        await settle()
        check("sidebar: too narrow to dock", !side.fits && !side.over, side.fits)
        window.makeFirstResponder(input)
        press(11, .command, "b")
        await settle()
        check("sidebar: ⌘B lays it over the conversation", side.over, "")
        save(window, "window-over", out)
        check("sidebar: the draft and the caret stay", model.text == "A draft" && window.firstResponder === input, window.firstResponder as Any)
        input.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        press(53)
        check("sidebar: Esc while composing is the input method's", side.over && model.isStreaming, "")
        input.unmarkText()
        input.string = "A draft"
        model.text = "A draft"
        press(53)
        check("sidebar: Esc closes it, the answer goes on", !side.over && model.isStreaming, "")
        await settle()
        press(53)
        check("sidebar: the next Esc stops the answer", !model.isStreaming, "")
        show()
        model.text = "A draft"
        side.over = true
        await settle()
        window.makeFirstResponder(input)
        let turns = model.turns.count
        // The window is not the active app's, and a first click only brings a
        // window forward: the view under the pointer is pressed itself.
        let spot = NSPoint(x: 120, y: window.frame.height - 300)
        let under = window.contentView.flatMap { $0.hitTest($0.superview?.convert(spot, from: nil) ?? spot) }
        under?.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: spot, modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        await settle()
        check("sidebar: a click beside it closes it", !side.over, under as Any)
        let bare = window.contentView.flatMap { $0.hitTest($0.superview?.convert(spot, from: nil) ?? spot) }
        check("sidebar: closed, the conversation has the clicks again", bare !== under, bare as Any)
        check("sidebar: and does nothing else", model.text == "A draft" && model.turns.count == turns && model.isStreaming
              && model.activeReplyQuote == "The first half" && window.firstResponder === input, window.firstResponder as Any)
        // Someone's own ⌘B.
        AppShortcutStore.set(AppShortcutAction.sidebar.defaultChord, for: .dictate)
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                     characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11)!
        check("sidebar: a ⌘B set up earlier stays the user's", !AppShortcutStore.matchesSidebar(event), "")
        AppShortcutStore.reset(.dictate)
        check("sidebar: ⌘B is its own again", AppShortcutStore.matchesSidebar(event), "")

        // ← in an empty field.
        model.stopStreaming()
        model.text = ""
        model.beginReply(quote: "The first half")
        let thread = model.threadHistoryID
        press(123, [.numericPad, .function])
        await settle(200)
        check("window: ← in an empty field keeps the conversation and the quote",
              model.threadHistoryID == thread && !model.turns.isEmpty && model.activeReplyQuote == "The first half", model.turns.count)
        check("window: after a conversation, the prompt goes on", model.windowPlaceholderKey == "result.followUp", model.windowPlaceholderKey)
        let kept = model.history
        model.debugHistory([])
        model.newChat()
        model.debugHistory([])
        await settle()
        side.over = false
        await settle()
        check("window: before one, it asks", model.windowPlaceholderKey == "window.placeholder.first", model.windowPlaceholderKey)
        save(window, "window-empty", out)
        model.debugHistory(kept)
        window.orderOut(nil)
        window.contentView = nil

        print("menus:", NSApp.mainMenu?.items.map { $0.submenu?.title ?? $0.title } ?? [])

        // ⌘F in Settings, twice.
        let settings = parked(NSSize(width: 760, height: 640))
        model.settingsSection = InlineSettingsView.Section.shortcuts.rawValue
        settings.contentView = WorkspacePageContent.settings(model: model)
        settings.orderFrontRegardless()
        settings.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        await settle(1500)
        for turn in ["", " again"] {
            settings.makeFirstResponder(nil)
            NotificationCenter.default.post(name: .settingsSearchRequested, object: nil)
            _ = await wait(3) { settings.firstResponder is NSTextView }
            check("settings: ⌘F puts the caret in its search\(turn)", settings.firstResponder is NSTextView, settings.firstResponder as Any)
        }
        save(settings, "settings-shortcuts", out)
        settings.orderOut(nil)
        settings.contentView = nil

        // History.
        func item(_ q: String, _ ago: Double) -> NotchModel.HistoryItem { .init(id: UUID(), q: q, a: "A sample answer.", t: Date().addingTimeInterval(-ago)) }
        let items = [item("Newest sample", 60), item("Middle sample", 7200), item("Oldest sample", 90_000)]
        let ids = items.map(\.id)
        check("history: a deleted row hands over to the next, the last to the one before",
              HistoryArchiveView.neighbour(of: ids[0], in: ids) == ids[1] && HistoryArchiveView.neighbour(of: ids[2], in: ids) == ids[1]
              && HistoryArchiveView.neighbour(of: ids[0], in: [ids[0]]) == nil, "")
        model.debugHistory(items)
        let search = HistoryArchiveSearch()
        let archive = parked(NSSize(width: 760, height: 560))
        archive.contentView = WorkspacePageContent.history(model: model, search: search)
        archive.orderFrontRegardless()
        archive.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        search.focusRequest += 1
        _ = await wait(3) { archive.firstResponder is NSTextView }
        await settle()
        check("history: opened by ⌘F, the caret is in the search", archive.firstResponder is NSTextView, archive.firstResponder as Any)
        save(archive, "history-first", out)
        archive.orderOut(nil)
        archive.contentView = nil
        model.debugHistory(kept)

        await pageChanges(out, check)
    }

    /// Removing and switching a page, with nothing sent.
    private static func pageChanges(_ out: URL, _ check: (String, Bool, Any) -> Void) async {
        final class Server {
            var pages: [PagesService.PageSummary]
            var fails = false, late = false, away = false
            var calls = 0
            init(_ pages: [PagesService.PageSummary]) { self.pages = pages }
        }
        let page = PagesService.PageSummary(slug: "sample", url: "https://sample.notch.website", title: "Sample page", visibility: "public",
                                            createdAt: 0, updatedAt: 0)
        let server = Server([page])
        let change = PageChange()
        change.pages = { if server.away { throw URLError(.notConnectedToInternet) }; return server.pages }
        change.change = { kind, slug in
            server.calls += 1
            try? await Task.sleep(for: .milliseconds(200))
            if server.fails, !server.late { throw URLError(.timedOut) }
            switch kind {
            case .delete: server.pages.removeAll { $0.slug == slug }
            case .show(let isPublic):
                server.pages = [.init(slug: slug, url: page.url, title: page.title, visibility: isPublic ? "public" : "private", createdAt: 0, updatedAt: 0)]
            }
            if server.late { throw URLError(.timedOut) }
        }
        let window = parked(NSSize(width: 320, height: 130))
        window.contentView = StandaloneWindowStyle.content(PageChangeStrip(change: change).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environmentObject(Localization.shared), sizing: [])
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        func picture(_ name: String) async { try? await Task.sleep(for: .milliseconds(300)); save(window, name, out) }

        change.ask(toDelete: page)
        check("page: a removal asks first", server.calls == 0 && change.step == .asking && change.message == L("pages.delete.confirm"), "")
        await picture("page-ask")
        change.cancel()
        check("page: cancelled, nothing is sent", change.page == nil && server.calls == 0, "")
        change.ask(toDelete: page)
        async let one: Void = change.go()
        async let two: Void = change.go()
        try? await Task.sleep(for: .milliseconds(60))
        change.cancel()
        check("page: busy, and cannot be called off", change.isWorking, "")
        _ = await (one, two)
        check("page: a second click sends nothing", server.calls == 1 && server.pages.isEmpty && change.page == nil, server.calls)

        server.pages = [page]; server.fails = true; server.calls = 0
        change.ask(toDelete: page)
        await change.go()
        check("page: a failed removal says the page is there", change.step == .failed && change.message == L("pages.delete.failed"), change.message)
        await picture("page-failed")
        server.fails = false
        await change.go()
        check("page: tried again", server.pages.isEmpty && change.page == nil && server.calls == 2, server.calls)

        server.pages = [page]; server.late = true; server.calls = 0
        change.ask(toDelete: page)
        await change.go()
        check("page: timed out but done counts as done", change.page == nil && server.pages.isEmpty, change.step)

        server.pages = [page]; server.late = false; server.fails = true; server.calls = 0
        await change.show(page, isPublic: false)
        check("page: a failed switch says how it is now", change.message == L("pages.change.failed.public"), change.message)
        server.away = true
        await change.go()
        check("page: not readable: no claim either way", change.step == .unknown && server.calls == 1, change.message)
        server.away = false
        server.pages = [.init(slug: "sample", url: page.url, title: page.title, visibility: "private", createdAt: 0, updatedAt: 0)]
        await change.go()
        check("page: the retry reads it first", change.page == nil && server.calls == 1, server.calls)
        window.orderOut(nil)
        window.contentView = nil
    }
}
#endif
