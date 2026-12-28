import AppKit
import UserNotifications

/// Posts a native macOS notification when an Ask finishes *after the user has
/// walked away* — i.e. the panel folded back to the resting notch (the three
/// thinking dots) while the round kept streaming detached. Tapping the
/// notification reopens that exact conversation in the panel.
///
/// Why this exists: the whole point of Notch is "ask and walk away." When the
/// answer lands and you're no longer looking at the panel, there's otherwise no
/// signal it's ready — the dots just quietly go out. A native banner closes that
/// loop without the app having to steal focus or pop a window on its own.
///
/// Scope is deliberately narrow: it ONLY fires for the detached case. If the
/// panel is still on screen showing the answer stream, the user is already
/// watching — no notification. (The trigger is `NotchModel.notifyAnswerReady`,
/// gated on `walkedAway` at its call sites.)
@MainActor
final class NotificationService: NSObject {
    static let shared = NotificationService()

    /// `userInfo` key carrying the finished thread's history id, so the tap
    /// handler can reopen the right conversation.
    static let threadIDKey = "threadID"
    /// Notification category — lets the tap route through one identifiable path.
    private static let answerCategory = "answerReady"

    /// Posted (via `NotificationCenter.default`) when the user taps an answer
    /// banner, carrying the thread id string in `userInfo[threadIDKey]`.
    /// `AppDelegate` observes it, summons the panel, and reopens the thread.
    static let answerTapped = Notification.Name("notchAnswerNotificationTapped")

    /// Category for a finished agent task's banner, so its tap routes
    /// to the panel's idle view (where the result card lives) instead of a thread.
    private static let agentCategory = "agentDone"

    /// Category for a calendar event's reminder that carries its meeting's
    /// link: the banner has a Join button.
    private static let meetingCategory = "meetingReminder"
    private static let joinAction = "join"
    private static let joinURLKey = "joinURL"
    private static let joinUntilKey = "joinUntil"

    /// Posted when the user taps an agent-task banner. `AppDelegate` observes
    /// it and summons the panel on its idle prompt, where the result card shows.
    static let agentTapped = Notification.Name("notchAgentNotificationTapped")

    /// Whether we've already asked the system for authorization this launch — we
    /// request lazily on the first answer-ready post, never at launch (an
    /// accessory app popping a permission prompt the moment it starts is noise;
    /// the user has to actually use Ask-and-walk-away before it's relevant).
    private var didRequestAuthorization = false

    private var center: UNUserNotificationCenter { .current() }

    private override init() {
        super.init()
    }

    /// Distributed notification carrying a banner tap from a copy of the app
    /// that macOS launched for the tap to the copy that is already running.
    /// LaunchServices can pick another registered Notchi.app (for example the
    /// Xcode DerivedData build) for a tap; that copy must not replace the
    /// running one.
    private static let forwardedTap = Notification.Name("com.notchglass.app.forwardedNotificationTap")
    private static let forwardedCategoryKey = "category"

    /// Set when this process was launched only to deliver a banner tap while
    /// another copy is running: the tap is forwarded, then this process quits.
    private(set) var forwardsTaps = false

    /// Wire the delegate so taps route back into the app. Call once at launch.
    func configure() {
        center.delegate = self
        DistributedNotificationCenter.default().addObserver(
            forName: Self.forwardedTap, object: nil, queue: .main
        ) { note in
            let info = note.userInfo ?? [:]
            let category = info[Self.forwardedCategoryKey] as? String
            let raw = info[Self.threadIDKey] as? String
            let join = Self.join(info)
            Task { @MainActor in
                if let join { return Self.open(join, threadID: raw) }
                Self.route(category: category, threadID: raw)
            }
        }
    }

    /// Configure for a launch that only delivers a banner tap to the running
    /// copy. Quits after forwarding, or after `timeout` if no tap arrives.
    func configureAsTapForwarder(timeout: TimeInterval = 3) {
        forwardsTaps = true
        center.delegate = self
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            NSApp.terminate(nil)
        }
    }

    /// The meeting a banner's Join was pressed for, from its `userInfo`.
    private nonisolated static func join(_ info: [AnyHashable: Any]) -> MeetingJoin? {
        guard let url = (info[joinURLKey] as? String).flatMap(URL.init(string:)),
              let until = (info[joinUntilKey] as? String).flatMap(Double.init) else { return nil }
        return MeetingJoin(url: url, until: Date(timeIntervalSince1970: until))
    }

    /// Join on a banner still in Notification Center after the meeting began
    /// opens the conversation, like the banner itself.
    private static func open(_ join: MeetingJoin, threadID: String?) {
        if !join.start() { route(category: meetingCategory, threadID: threadID) }
    }

    /// Post the local tap notification that `AppDelegate` observes.
    private static func route(category: String?, threadID raw: String?) {
        let id = raw.flatMap(UUID.init(uuidString:))
        if category == agentCategory {
            NotificationCenter.default.post(
                name: agentTapped, object: nil,
                userInfo: id.map { [threadIDKey: $0] } ?? [:])
        } else if let id {
            NotificationCenter.default.post(
                name: answerTapped, object: nil, userInfo: [threadIDKey: id])
        }
    }

    /// Post an "answer ready" banner for a finished, walked-away Ask. Requests
    /// authorization on first use; if the user has denied it, this is a quiet
    /// no-op (the answer is already saved to Recent either way).
    ///
    /// - Parameters:
    ///   - threadID: the history id of the finished conversation (the tap target).
    ///   - title: a short summary of the round, when one is ready, else nil.
    ///   - question: the user's question. A loop banner uses it as the subtitle.
    ///   - answer: the round's reply — a loop banner's body.
    ///   - subtitle: a loop round's "Loop Round 4 ready" / "Loop ended · 7 rounds",
    ///     used as the banner title so the round number is the first line.
    ///   - silent: a loop's in-between rounds replace their banner without a sound.
    ///   - proactive: a message Notchi wrote on its own (a reminder, an event).
    ///     No title, so the banner's first line is the app name. macOS takes
    ///     that from the bundle, so a renamed bot is the title instead.
    func postAnswerReady(threadID: UUID, title: String?, question: String,
                         answer: String? = nil,
                         subtitle: String? = nil, silent: Bool = false,
                         proactive: Bool = false, join: MeetingJoin? = nil) {
        ensureAuthorization { [weak self] granted in
            guard granted, let self else { return }
            let content = UNMutableNotificationContent()
            if let subtitle {
                if !subtitle.isEmpty { content.title = subtitle }
                let reply = (answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                content.body = reply.isEmpty ? question : reply
            } else {
                let reply = MarkdownParser.plainText(answer ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let asked = Self.oneLine(title?.isEmpty == false ? title! : question)
                if proactive {
                    if BotName.isCustom { content.title = BotName.current }
                    content.body = reply.isEmpty ? asked : reply
                } else {
                    // Title: the round's summary, or the question. Body: the reply.
                    content.title = asked.isEmpty ? L("notify.answerReady.title") : asked
                    content.body = reply.isEmpty ? asked : reply
                }
            }
            content.categoryIdentifier = Self.answerCategory
            content.userInfo = [Self.threadIDKey: threadID.uuidString]
            if let join, join.open() {
                content.categoryIdentifier = Self.meetingCategory
                content.userInfo[Self.joinURLKey] = join.url.absoluteString
                content.userInfo[Self.joinUntilKey] = String(join.until.timeIntervalSince1970)
                // Now, so the button is in the app's current language.
                self.center.setNotificationCategories([UNNotificationCategory(
                    identifier: Self.meetingCategory,
                    actions: [UNNotificationAction(identifier: Self.joinAction, title: L("meeting.join"))],
                    intentIdentifiers: [])])
            }
            content.sound = silent ? nil : .default

            // Immediate delivery (nil trigger). The id is the thread id so a
            // follow-up that finishes detached replaces its own prior banner
            // rather than stacking a second one for the same conversation.
            let request = UNNotificationRequest(
                identifier: threadID.uuidString,
                content: content,
                trigger: nil)
            self.center.add(request, withCompletionHandler: nil)
        }
    }

    /// Post an "agent task finished" banner. An
    /// agent run takes minutes, so the user has almost certainly walked away;
    /// this closes the loop the same way the answer-ready banner does. Tapping it
    /// summons the panel and reopens the run's Recent record (`threadID` — the
    /// history row `recordAgentHistory` filed just before this posts).
    ///
    /// - Parameters:
    ///   - prompt: the task the run started with — the body, because with
    ///     parallel runs the title's engine name alone doesn't say *which* task
    ///     just landed, and the prompt is what the user actually remembers.
    ///   - failureReason: takes the body's place on a failure: once it went
    ///     wrong, "why" beats "which".
    ///   - subtitle: a loop round's "Loop Round 4 ready" / "Loop ended · 7 rounds".
    ///     When set, that line is the title; the prompt and answer fill the rest.
    ///   - silent: a loop's in-between rounds replace their banner without a sound.
    func postAgentFinished(engineName: String, prompt: String,
                              failureReason: String?,
                              success: Bool, threadID: UUID,
                              subtitle: String? = nil, silent: Bool = false,
                              answer: String? = nil) {
        ensureAuthorization { [weak self] granted in
            guard granted, let self else { return }
            let content = UNMutableNotificationContent()
            let reason = (failureReason ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let reply = (answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let subtitle {
                if !subtitle.isEmpty { content.title = subtitle }
                content.body = (!success && !reason.isEmpty) ? reason
                    : (reply.isEmpty ? prompt : reply)
            } else if success, !reply.isEmpty {
                // Title: the task. Body: the result.
                let task = Self.oneLine(prompt)
                content.title = task.isEmpty ? L("notify.agent.done", engineName) : task
                content.body = MarkdownParser.plainText(reply)
            } else {
                content.title = L(success ? "notify.agent.done" : "notify.agent.failed",
                                  engineName)
                // A failure with no reason still names its task rather than going blank.
                content.body = (!success && !reason.isEmpty) ? reason : prompt
            }
            content.categoryIdentifier = Self.agentCategory
            content.userInfo = [Self.threadIDKey: threadID.uuidString]
            content.sound = silent ? nil : .default
            // One stable id, so a newer run's banner replaces the prior one
            // instead of stacking.
            let request = UNNotificationRequest(
                identifier: "agentTask", content: content, trigger: nil)
            self.center.add(request, withCompletionHandler: nil)
        }
    }

    /// First line of `text`, whitespace collapsed, for a banner title.
    private static func oneLine(_ text: String) -> String {
        let plain = MarkdownParser.plainText(text)
        let first = plain.split(whereSeparator: \.isNewline)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        return first.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Request authorization the first time we need it, then run `completion`
    /// with whether we may post. On later calls we read the live settings instead
    /// of re-prompting (the system only shows the prompt once anyway).
    private func ensureAuthorization(_ completion: @escaping (Bool) -> Void) {
        let center = self.center
        if !didRequestAuthorization {
            didRequestAuthorization = true
            PermissionPromptGate.enter()
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                PermissionPromptGate.exit()
                Task { @MainActor in completion(granted) }
            }
            return
        }
        center.getNotificationSettings { settings in
            let ok = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            Task { @MainActor in completion(ok) }
        }
    }
}

extension NotificationService: UNUserNotificationCenterDelegate {
    /// A tap on the banner: pull the thread id and hand it to `AppDelegate` (via
    /// `NotificationCenter`) to summon the panel and reopen the conversation.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        let raw = content.userInfo[Self.threadIDKey] as? String
        let join = response.actionIdentifier == Self.joinAction ? Self.join(content.userInfo) : nil
        Task { @MainActor in
            if self.forwardsTaps {
                // Hand the tap to the running copy, then quit this one.
                var info: [String: String] = [Self.forwardedCategoryKey: category]
                if let raw { info[Self.threadIDKey] = raw }
                if let join {
                    info[Self.joinURLKey] = join.url.absoluteString
                    info[Self.joinUntilKey] = String(join.until.timeIntervalSince1970)
                }
                DistributedNotificationCenter.default().postNotificationName(
                    Self.forwardedTap, object: nil, userInfo: info,
                    deliverImmediately: true)
                completionHandler()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    NSApp.terminate(nil)
                }
                return
            }
            if let join {
                Self.open(join, threadID: raw)
                completionHandler()
                return
            }
            // Agent-task banner: summon the panel and reopen the run's Recent
            // record when one was filed. Answer banner: reopen the thread.
            Self.route(category: category, threadID: raw)
            completionHandler()
        }
    }

    /// Show the banner even while Notch is the frontmost app — it's an accessory
    /// overlay, so "frontmost" doesn't mean the user is looking at the answer; the
    /// detached-round gate already guaranteed they've walked away from the panel.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
