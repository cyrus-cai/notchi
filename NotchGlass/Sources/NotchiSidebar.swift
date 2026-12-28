import AppKit
import SwiftUI

/// The sidebar's root page: who Notchi is and what it is doing now, then one
/// of three tabs. Drawn by `RoutinesPanel` on every surface: as a column in
/// the Notchi window, and as the drawer in the island and on the card.
///
/// - Activity: what runs on a schedule, then what was done, by day.
/// - Approvals: what waits for the user, then what they chose before.
/// - Tools (`.identity`): what Notchi has of its own: its email address, its phone number, the pages it
///   published, the logins saved for it.
struct SidebarHome: View {
    /// The page's spacing, one set for all three tabs.
    enum Space {
        /// From the page's edge to a row's content, a heading and the tabs.
        static let inset: CGFloat = 10
        static let rowVertical: CGFloat = 10
        static let iconGap: CGFloat = 12
        /// The column a row's icon stands in.
        static let icon: CGFloat = 18
        /// Between two tiles (`GAP` in glass-accordion.tsx).
        static let section: CGFloat = 10
    }

    enum Tab: Hashable, CaseIterable {
        case activity, approvals, identity

        var title: String {
            switch self {
            case .activity: return L("side.activity")
            case .approvals: return L("side.approvals")
            case .identity: return L("side.identity")
            }
        }
    }

    @SurfaceObserved var model: NotchModel
    @ObservedObject private var approvals = ApprovalLog.shared
    /// Kept by the panel, so coming back from a thread lands on the same tab.
    @Binding var tab: Tab
    /// A column of its own beside the conversation. Otherwise a drawer, whose
    /// top trailing corner is under the surface's header chips.
    let docked: Bool
    /// Opens an agent run in place of the drawer.
    let onClose: () -> Void
    let openScheduled: () -> Void
    let openInbox: () -> Void
    let openMail: (NotchiMailbox.InboxItem) -> Void

    /// Between the tab bar and the page's bottom edge.
    private var barInset: CGFloat { 14 }

    var body: some View {
        let waiting = model.pendingUserQuestions.count
        VStack(spacing: docked ? 24 : 18) {
            SidebarIdentityHead(model: model, docked: docked) { tab = .approvals }
            NotchScrollView(fade: .auto(start: 14, end: 18)) {
                Group {
                    switch tab {
                    case .activity:
                        SidebarActivity(model: model, onClose: onClose, openScheduled: openScheduled)
                    case .approvals:
                        SidebarApprovals(pending: model.pendingUserQuestions, entries: approvals.entries,
                                         choose: model.chooseUserOption)
                    case .identity:
                        SidebarIdentity(openInbox: openInbox, openMail: openMail)
                    }
                }
                .padding(.top, 4)
                // The last row scrolls clear of the tab bar.
                .padding(.bottom, LGTabBar.height + barInset + 24)
                .modifier(PausesPointerWhileScrolling())
            }
            // Each tab starts at its own top.
            .id(tab)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            LiquidGlassTabBar(items: Tab.allCases, selection: tab, title: \.title,
                              badge: { $0 == .approvals && waiting > 0 ? "\(waiting)" : nil },
                              onSelect: { tab = $0 })
                .padding(.bottom, barInset)
        }
    }
}

// MARK: - Head

/// Notchi's face, name and what it is doing: a question that waits for the
/// user or the newest running task. Nothing when idle: the list below has the
/// next scheduled round.
private struct SidebarIdentityHead: View {
    @SurfaceObserved var model: NotchModel
    @SurfaceObserved private var chatLoops = ChatLoopManager.shared
    @SurfaceObserved private var agentManager = AgentTaskManager.shared
    let docked: Bool
    let openApprovals: () -> Void

    private enum Now: Equatable {
        case waiting
        case working(String)
        case idle
    }

    private var now: Now {
        if !model.pendingUserQuestions.isEmpty { return .waiting }
        if let run = model.taskRuns.values.max(by: { $0.startedAt < $1.startedAt }) {
            let said = model.taskNarrations[run.threadID].map(SidebarText.oneLine) ?? ""
            return .working(said.isEmpty ? (model.subThreadTitle(for: run.threadID) ?? L("task.running")) : said)
        }
        let routines = ScheduledRoutine.all().filter(\.active)
        if let running = routines.first(where: { $0.runningSince != nil }) {
            return .working(model.subThreadTitle(for: running.threadID) ?? SidebarText.oneLine(running.prompt))
        }
        return .idle
    }

    var body: some View {
        let now = now
        VStack(spacing: 14) {
            face(now, side: 76)
            VStack(spacing: 5) {
                name
                status(now)
            }
        }
        // In the drawer the header chips have the first row to themselves.
        .padding(.top, docked ? 26 : 40)
        .padding(.horizontal, SidebarHome.Space.inset)
        .frame(maxWidth: .infinity)
    }

    private var name: some View {
        BotNameEditor(size: Tokens.TypeSize.reading)
    }

    @ViewBuilder
    private func status(_ now: Now) -> some View {
        switch now {
        case .waiting:
            Button(action: openApprovals) {
                Text(L("side.waiting"))
                    .foregroundStyle(Tokens.accent)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()
            .modifier(StatusLine())
        case .working(let text):
            Text(text).foregroundStyle(Tokens.text3).modifier(StatusLine())
        case .idle:
            EmptyView()
        }
    }

    private struct StatusLine: ViewModifier {
        func body(content: Content) -> some View {
            content
                .sfFont(Tokens.TypeSize.meta)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func face(_ now: Now, side: CGFloat) -> some View {
        var working = false
        if case .working = now { working = true }
        return BotFace(side: side, working: working, choose: model.pickBotAvatar)
    }
}

/// The bot's picture: the app icon's eyes on a round plate, or the user's own.
/// The eyes look up while work runs and straight out otherwise; a still pose,
/// so a long task costs no redraws. A click picks a picture; with one set, it
/// offers another or the eyes again.
struct BotFace: View {
    let side: CGFloat
    var working = false
    let choose: () -> Void
    @State var hovering = false
    @State private var menuOpen = false
    @ObservedObject private var avatar = BotAvatar.shared
    @ObservedObject private var loc = Localization.shared

    var body: some View {
        Button(action: press) {
            // The pencil has the eyes' place under the pointer.
            BotPicture(side: side, working: working, showsEyes: !hovering)
                // The whole face darkens under the pointer, with the pencil on it.
                .overlay {
                    if hovering {
                        Circle().fill(.black.opacity(0.36))
                            .overlay {
                                Image(icon: "pencil")
                                    .sfFont(Tokens.TypeSize.prompt)
                                    .foregroundStyle(.white)
                            }
                            .transition(.opacity)
                    }
                }
                .frame(width: side, height: side)
                .contentShape(Circle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .modifier(LGActionMenu(isOpen: $menuOpen) {
            [.item(id: "change", title: L("side.avatar.change"), systemImage: "photo", action: choose),
             .item(id: "restore", title: L("side.avatar.restore"), systemImage: "arrow.counterclockwise",
                   action: { avatar.restoreStandard() })]
        })
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
        .help(L("side.avatar.change"))
        .accessibilityLabel(L("side.avatar.change"))
    }

    private func press() {
        guard avatar.image != nil else { return choose() }
        menuOpen.toggle()
    }
}

/// The bot's picture alone, `side` across.
struct BotPicture: View {
    let side: CGFloat
    var working = false
    /// While working, the eyes play the menu bar icon's forms (`NotchiDirector
    /// .work`), in step with it, instead of holding a pose.
    var animated = false
    /// Off while something else has the eyes' place.
    var showsEyes = true
    @ObservedObject private var avatar = BotAvatar.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let image = avatar.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: side, height: side)
                .background(Tokens.recessFill)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Tokens.recessRim, lineWidth: 0.5))
        } else {
            let pose = working ? NotchiMarkPose(lookX: 0.9, lookY: -0.9) : NotchiMarkPose()
            Circle()
                .fill(Tokens.recessFill)
                .overlay(Circle().strokeBorder(Tokens.recessRim, lineWidth: 0.5))
                .overlay {
                    if animated {
                        NotchiMark(eyeHeight: side * 0.34, finale: working ? nil : .rest)
                            .opacity(showsEyes ? 1 : 0)
                    } else {
                        NotchiMarkEyes(pose: pose, eyeHeight: side * 0.34)
                            .opacity(showsEyes ? 1 : 0)
                            .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86), value: pose)
                    }
                }
        }
    }
}

/// A conversation's header row: what is at its two ends, and one view in the
/// middle of the whole row. When the middle one would touch an end it moves
/// over, and it is made narrower only when there is no room left for it.
struct CenteredHeaderRow: Layout {
    var spacing: CGFloat = 8

    /// Always three subviews: leading, middle, trailing. An empty end takes no
    /// gap.
    private func widths(_ total: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        let trailing = subviews[2].sizeThatFits(ProposedViewSize(width: total, height: nil)).width
        let leadingRoom = max(0, total - trailing - gap(trailing))
        let leading = min(leadingRoom, subviews[0].sizeThatFits(ProposedViewSize(width: leadingRoom, height: nil)).width)
        let room = max(0, leadingRoom - leading - gap(leading))
        let middle = min(room, subviews[1].sizeThatFits(ProposedViewSize(width: room, height: nil)).width)
        return [leading, middle, trailing]
    }

    private func gap(_ width: CGFloat) -> CGFloat { width > 0 ? spacing : 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(0, +) + spacing * 2
        let total = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        let widths = widths(total, subviews)
        let height = zip(subviews, widths)
            .map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = widths(bounds.width, subviews)
        let first = widths[0] + gap(widths[0])
        let last = bounds.width - widths[2] - gap(widths[2]) - widths[1]
        let middle = max(first, min(last, (bounds.width - widths[1]) / 2))
        for (subview, (x, width)) in zip(subviews, zip([0, middle, bounds.width - widths[2]], widths)) {
            subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: nil))
        }
    }
}

/// The bot's picture and name in the middle of a conversation's header,
/// in the glass of the chips at the other end and as tall as they are. It stays
/// there while the messages scroll under it. While the bot thinks, a short
/// status picked by Jev has the name's place (`StatusWords`).
struct BotIdentityChip: View {
    /// `NotchModel.headerStatus`: nil at rest.
    var status: HeaderStatus?
    /// Poses the pointer over it, for the off-screen pictures.
    var hovering = false
    /// A rename redraws through the catalog.
    @ObservedObject private var loc = Localization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The status on screen; nil is the name. It follows `status` at the pace
    /// of `settle`.
    @State private var shown: String?
    @State private var changedAt = Date.distantPast
    /// The width of the line on screen; nil until it is first measured.
    @State private var lineWidth: CGFloat?

    /// The shortest time a status stays: a tool that takes 100 ms would only
    /// flash its line.
    private static let dwell: TimeInterval = 0.8
    /// Between two steps of one answer the status is briefly off. The name
    /// comes back only after this long.
    private static let grace: TimeInterval = 0.4
    /// The capsule's edge follows the line without passing it.
    private static let resize = Animation.spring(response: 0.42, dampingFraction: 0.92)
    private static let fadeEdge: CGFloat = 10
    /// The size of an answer's wait line (`AssistantTurnView.waitFont`).
    private static let font = Tokens.TypeSize.meta
    private static let maxLine: CGFloat = 170

    private var line: String { shown ?? BotName.current }

    var body: some View {
        // The glass itself holds back the message text under it, so the body is
        // one shape when it swells under the pointer.
        LiquidGlassButtonGroup(hovered: hovering, darkFill: 0.09, coverage: 0.86) {
            HStack(spacing: 7) {
                // The eyes start with the answer and stop when the name is back.
                BotPicture(side: 26, working: status != nil || shown != nil, animated: true)
                    .frame(width: 26, height: 26)
                words
            }
            .padding(.trailing, 9)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: BotName.current))
        .accessibilityValue(Text(verbatim: shown ?? ""))
        .task(id: status) { await settle() }
    }

    /// The line sits in a box of its own width, which moves on `resize`; the
    /// two lines of a change dissolve inside it and never push the capsule.
    private var words: some View {
        Text(verbatim: " ")
            .sfFont(Self.font)
            .frame(maxWidth: lineWidth.map { min($0, Self.maxLine) }, alignment: .leading)
            .fixedSize(horizontal: lineWidth == nil, vertical: false)
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    text(line)
                        .foregroundStyle(shown == nil ? Tokens.text1 : Tokens.text2)
                        .waitShimmer(active: shown != nil && !reduceMotion)
                        .id(line)
                        .transition(change)
                }
                .fixedSize()
            }
            // A line wider than the box, for good or while the box still
            // grows, runs out softly at the edge.
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Self.fadeEdge)
                }
                // The fade starts where the line ends. Room above and below
                // for the letters on their way in and out.
                .padding(.trailing, -Self.fadeEdge)
                .padding(.vertical, -6)
            }
            // What is coming, measured before it shows.
            .background {
                text(line)
                    .fixedSize()
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.width) } action: { width in
                        guard width != lineWidth else { return }
                        if lineWidth == nil || reduceMotion {
                            lineWidth = width
                        } else {
                            withAnimation(Self.resize) { lineWidth = width }
                        }
                    }
            }
    }

    private func text(_ line: String) -> some View {
        Text(verbatim: line)
            .sfFont(Self.font)
            .lineLimit(1)
    }

    /// The old line lifts away; the new one settles from below once the old
    /// one is half gone, so the two are never read on top of each other.
    private var change: AnyTransition {
        guard !reduceMotion else { return .opacity.animation(.easeInOut(duration: 0.2)) }
        return .asymmetric(
            insertion: .modifier(active: DissolvePhase(opacity: 0, blur: 3, y: 5),
                                 identity: DissolvePhase(opacity: 1, blur: 0, y: 0))
                .animation(.spring(response: 0.40, dampingFraction: 0.9).delay(0.09)),
            removal: .modifier(active: DissolvePhase(opacity: 0, blur: 3, y: -5),
                               identity: DissolvePhase(opacity: 1, blur: 0, y: 0))
                .animation(.easeIn(duration: 0.17)))
    }

    /// Brings `shown` to `status`. The first word shows as soon as Jev has
    /// picked it, the next ones after `dwell`, the name after `grace`. A status
    /// that changes meanwhile starts this over with the time already spent.
    private func settle() async {
        var next: String?
        if let status {
            // Steps that follow each other quickly ask once, for the last.
            if shown != nil {
                try? await Task.sleep(for: .seconds(Self.grace))
                guard !Task.isCancelled else { return }
            }
            next = await StatusWords.shared.word(for: status)
            guard !Task.isCancelled else { return }
        }
        guard next != shown else { return }
        if shown != nil {
            let wait = max(next == nil ? Self.grace : 0, Self.dwell - Date().timeIntervalSince(changedAt))
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
        }
        changedAt = Date()
        withAnimation(reduceMotion ? nil : Self.resize) { shown = next }
    }
}

/// What the bot is doing for one answer on its way.
struct HeaderStatus: Equatable {
    let answerID: UUID
    /// The message being answered.
    let question: String
    /// The wait line's words, empty when it has none. The header does not
    /// repeat them: Jev reads them to pick its own word.
    let step: String
}

/// The short words the header shows while the bot works. Jev picks one for the
/// message and the step; without Jev the pick is made here.
@MainActor
final class StatusWords {
    static let shared = StatusWords()

    /// The names `backend/src/statusword.ts` returns; the words are `status.*`.
    static let all: Set<String> = [
        "greeting", "comforting", "thinking", "ideas", "searching", "reading",
        "comparing", "checking", "calculating", "planning", "schedule", "writing",
        "editing", "translating", "summarizing", "coding", "debugging", "files",
        "mail", "recalling", "saving", "operating", "looking", "weather",
        "travel", "food", "fun",
    ]

    /// One answer asks at most this often: a long agent run changes its step
    /// dozens of times.
    private static let askLimit = 6

    private var answerID: UUID?
    private var asked = 0
    /// The picks of `answerID`, by step. The card, the island and the window
    /// show the same answer and share them.
    private var picks: [String: Task<String, Never>] = [:]
    private var last: String?

    func word(for status: HeaderStatus) async -> String {
        if answerID != status.answerID {
            answerID = status.answerID
            asked = 0
            picks = [:]
            last = nil
        }
        let name: String
        if let pick = picks[status.step] {
            name = await pick.value
        } else if status.step.isEmpty, let last {
            // Thinking between two steps: the last word stays.
            name = last
        } else if asked >= Self.askLimit, let last {
            name = last
        } else {
            asked += 1
            let fallback = last ?? Self.unaided(status)
            let pick = Task { await Self.ask(status) ?? fallback }
            picks[status.step] = pick
            name = await pick.value
        }
        if answerID == status.answerID { last = name }
        return L("status." + name)
    }

    private static func ask(_ status: HeaderStatus) async -> String? {
        guard NoNoAccount.shared.canDecide else { return nil }
        let message = String(status.question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
        guard !message.isEmpty, !ClipPrivacy.containsSecret(message) else { return nil }
        let step = ClipPrivacy.containsSecret(status.step) ? "" : String(status.step.prefix(200))
        guard let pick = await NoNoAccount.shared.statusWord(message: message, step: step),
              all.contains(pick.word) else { return nil }
        return pick.word
    }

    /// The word when Jev did not answer.
    private static func unaided(_ status: HeaderStatus) -> String {
        status.step.isEmpty ? "thinking" : "operating"
    }
}

extension NotchModel {
    /// The thread the card and the window draw: the one on screen, else the
    /// main thread.
    var headerThread: [Turn] {
        if !turns.isEmpty { return turns }
        guard let peek = mainThreadPeek else { return [] }
        return peek.live ?? peek.item.conversation
    }

    /// What the bot is doing in `thread` while an answer is on its way. Nil
    /// when nothing is on its way, when the answer's text is arriving, and when
    /// the user is asked something.
    func headerStatus(in thread: [Turn]) -> HeaderStatus? {
        guard let i = thread.indices.last(where: { thread[$0].streaming && thread[$0].role == "assistant" }),
              thread[i].pendingQuestion == nil
        else { return nil }
        let turn = thread[i]
        var step = turn.toolActivity ?? currentActivity ?? ""
        if step.isEmpty {
            let text = liveAnswer.id == turn.id ? liveAnswer.text : turn.text
            guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            step = turn.thinkingWord ?? currentThinkingWord
        }
        return HeaderStatus(answerID: turn.id,
                            question: thread[..<i].last { $0.role == "user" }?.text ?? "",
                            step: step)
    }
}

/// The bot's name. A click turns it into a field; Return saves, Esc or a click
/// elsewhere drops the edit, an empty field saved goes back to "Notchi".
struct BotNameEditor: View {
    let size: CGFloat
    /// A rename redraws through the catalog.
    @ObservedObject private var loc = Localization.shared
    @State var editing = false
    @State var draft = ""
    @State var hovering = false
    @Environment(\.textScale) private var textScale

    private static let fieldHeight = 32.0
    private static let hoverOutset: CGFloat = 6

    /// Ends the edit in progress. The panel's own Esc handling runs before the
    /// field sees the key, so it asks here first.
    private static var cancelEdit: (() -> Void)?

    static func cancel() -> Bool {
        guard let cancelEdit else { return false }
        cancelEdit()
        return true
    }

    var body: some View {
        if editing {
            // glass-input.tsx, size sm: the clear button pinches off the
            // field's end while there is text. One line of the name's own text
            // holds the height, and the field stands over it, so nothing
            // around the name moves.
            Text(verbatim: " ")
                .sfFont(size)
                .frame(minWidth: 0, maxWidth: 220)
                .overlay {
                    ZStack {
                        LiquidGlassFieldChrome(hasText: !draft.isEmpty, isFocused: true, height: Self.fieldHeight,
                                               onClear: { draft = "" })
                        HistorySearchField(text: $draft, placeholder: BotName.standard, fontSize: size * textScale,
                                           focusTrigger: editing, onSubmit: save, onCancel: stop, onEnd: stop,
                                           color: Tokens.text1, selectsAll: true)
                            .padding(.leading, 12)
                            // The droplet and its gap: 1.25 of the height.
                            .padding(.trailing, draft.isEmpty ? 12 : Self.fieldHeight * 1.25 + 6)
                    }
                    .frame(height: Self.fieldHeight)
                    .background(ClickElsewhere(action: stop))
                }
                .accessibilityLabel(L("general.botName"))
                .onDisappear { Self.cancelEdit = nil }
        } else {
            Button(action: start) {
                Text(verbatim: BotName.current)
                    .sfFont(size)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // The same room on both sides keeps the name centered,
                    // with the pencil in the trailing one.
                    .padding(.horizontal, 34)
                    .overlay(alignment: .trailing) {
                        Image(icon: "pencil")
                            .sfFont(Tokens.TypeSize.meta)
                            .foregroundStyle(Tokens.text3)
                            .opacity(hovering ? 1 : 0)
                            .padding(.trailing, 13)
                    }
                    .padding(.vertical, Self.hoverOutset)
            }
            .buttonStyle(HistoryRowStyle(selected: hovering, capsule: true))
            // The wash stands over the space around the name and takes none.
            .padding(.vertical, -Self.hoverOutset)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
            .help(L("side.rename"))
            .accessibilityHint(L("side.rename"))
        }
    }

    private func start() {
        draft = BotName.current
        hovering = false
        editing = true
        Self.cancelEdit = stop
    }

    private func stop() {
        editing = false
        Self.cancelEdit = nil
    }

    private func save() {
        guard editing else { return }
        stop()
        BotName.set(draft)
    }
}

/// Runs `action` on a press outside the view it is the background of, in this
/// app or another. AppKit keeps the caret in a field when the press lands on
/// SwiftUI content, so the field's own end of editing does not report it. The
/// press still reaches what is under it.
private struct ClickElsewhere: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.action = action
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) { probe.action = action }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.watch(false) }

    final class Probe: NSView {
        var action: () -> Void = {}
        private var monitors: [Any] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            watch(window != nil)
        }

        func watch(_ on: Bool) {
            monitors.forEach(NSEvent.removeMonitor)
            monitors = []
            guard on else { return }
            let presses: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
            if let local = NSEvent.addLocalMonitorForEvents(matching: presses, handler: { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let inside = event.window === self.window
                        && self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                    if !inside { self.action() }
                }
                return event
            }) { monitors.append(local) }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: presses, handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.action() }
            }) { monitors.append(global) }
        }

        deinit { monitors.forEach(NSEvent.removeMonitor) }
    }
}

// MARK: - Activity

/// The scheduled tasks, then the history: the other threads by the day they
/// last worked. A thread is in one of the two. A stopped task is history.
private struct SidebarActivity: View {
    @SurfaceObserved var model: NotchModel
    @SurfaceObserved private var chatLoops = ChatLoopManager.shared
    @SurfaceObserved private var agentManager = AgentTaskManager.shared
    let onClose: () -> Void
    let openScheduled: () -> Void

    private static let scheduledPreview = 3

    var body: some View {
        let routines = ScheduledRoutine.all()
        let active = ScheduledRoutine.soonestFirst(routines)
        let scheduled = Set(active.map(\.threadID))
        let threads = model.subThreads.filter { !scheduled.contains($0.id) }
        var running: [NotchModel.HistoryItem] = []
        var settled: [NotchModel.HistoryItem] = []
        settled.reserveCapacity(threads.count)
        for item in threads {
            if model.isTaskRunning(item.id) {
                running.append(item)
            } else {
                settled.append(item)
            }
        }
        settled.sort { $0.t > $1.t }
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        var today = running
        var yesterday: [NotchModel.HistoryItem] = []
        var earlier: [NotchModel.HistoryItem] = []
        for item in settled {
            if item.t >= startOfToday {
                today.append(item)
            } else if item.t >= startOfYesterday {
                yesterday.append(item)
            } else {
                earlier.append(item)
            }
        }

        return LazyVStack(alignment: .leading, spacing: SidebarHome.Space.section) {
            if !routines.isEmpty {
                SidebarSection(title: L("threads.scheduled"), count: active.count, id: "scheduled") {
                    ForEach(active.prefix(Self.scheduledPreview)) { routine in
                        ScheduledTaskRow(model: model, routine: routine, brief: true, onClose: onClose)
                    }
                    // The switches are on that page, so it is always offered.
                    SidebarMoreRow(title: L("side.allScheduled"), action: openScheduled)
                }
                // Further from the history than its days are from each other.
                .padding(.bottom, 16)
            }
            section("today", L("side.today"), today, startOfYesterday: startOfYesterday)
            section("yesterday", L("time.yesterday"), yesterday, startOfYesterday: startOfYesterday)
            // Until the user folds it: open only when nothing is newer.
            section("earlier", L("stats.earlier"), earlier,
                    startsOpen: today.isEmpty && yesterday.isEmpty,
                    startOfYesterday: startOfYesterday)
            if routines.isEmpty && threads.isEmpty {
                SidebarEmpty(text: L("subThread.empty"))
            }
        }
    }

    @ViewBuilder
    private func section(_ id: String, _ title: String, _ items: [NotchModel.HistoryItem],
                         startsOpen: Bool = true, startOfYesterday: Date) -> some View {
        if !items.isEmpty {
            SidebarSection(title: title, count: items.count, id: id, startsOpen: startsOpen) {
                ForEach(items) { item in row(item, startOfYesterday: startOfYesterday) }
            }
        }
    }

    private func row(_ item: NotchModel.HistoryItem, startOfYesterday: Date) -> some View {
        let running = model.isTaskRunning(item.id)
        let incomplete = !running && model.isTaskIncomplete(item)
        return SidebarActivityRow(
            title: SidebarText.oneLine(item.displayTitle),
            time: running ? L("task.running") : SidebarText.stamp(item.t, startOfYesterday: startOfYesterday),
            incomplete: incomplete,
            running: running
        ) {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                _ = model.openSubThread(item.id)
            }
        }
        .equatable()
    }
}

private struct SidebarActivityRow: View, Equatable {
    let title: String
    let time: String
    let incomplete: Bool
    let running: Bool
    let open: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.time == rhs.time
            && lhs.incomplete == rhs.incomplete && lhs.running == rhs.running
    }

    var body: some View {
        Button(action: open) {
            // No icon on a finished one: every row would carry the same.
            SidebarRow(title: title,
                       time: time,
                       timeIcon: incomplete ? "stop.circle" : nil,
                       timeTint: running ? Tokens.accent : Tokens.text4)
        }
        .buttonStyle(HistoryRowStyle(cornerRadius: 14))
    }
}

/// Every scheduled task, the stopped ones under the running ones: the page
/// behind "See all scheduled".
struct SidebarScheduledList: View {
    @SurfaceObserved var model: NotchModel
    @SurfaceObserved private var chatLoops = ChatLoopManager.shared
    @SurfaceObserved private var agentManager = AgentTaskManager.shared
    let onClose: () -> Void

    var body: some View {
        let routines = ScheduledRoutine.all()
        let active = ScheduledRoutine.soonestFirst(routines)
        let stopped = routines.filter { !$0.active }
        NotchScrollView(fade: .auto(start: 14, end: 18)) {
            LazyVStack(alignment: .leading, spacing: SidebarHome.Space.section) {
                if !active.isEmpty {
                    SidebarSection(title: L("threads.scheduled"), count: active.count, id: "allScheduled") {
                        ForEach(active) { ScheduledTaskRow(model: model, routine: $0, onClose: onClose) }
                    }
                }
                if !stopped.isEmpty {
                    SidebarSection(title: L("threads.stopped"), count: stopped.count, id: "stopped") {
                        ForEach(stopped) { ScheduledTaskRow(model: model, routine: $0, onClose: onClose) }
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 24)
            .modifier(PausesPointerWhileScrolling())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A scheduled task: when it runs next and, on the page of all of them, how
/// often, with its switch. The row opens its thread; the switch stops or
/// resumes it.
private struct ScheduledTaskRow: View {
    @SurfaceObserved var model: NotchModel
    let routine: ScheduledRoutine
    /// The title and the next run only.
    var brief = false
    let onClose: () -> Void

    var body: some View {
        let item = model.history.first { $0.id == routine.threadID }
        let title = SidebarText.oneLine(item.map(\.displayTitle).flatMap { $0.isEmpty ? nil : $0 } ?? routine.prompt)
        HStack(spacing: 8) {
            Button {
                if let item { open(item) }
            } label: {
                // "in 12 min" counts down.
                TimelineView(.everyMinute) { context in
                    let next = routine.active ? next(from: context.date) : ""
                    if brief {
                        SidebarRow(title: title, time: next)
                    } else {
                        SidebarRow(title: title, dimmed: !routine.active,
                                   meta: (next.isEmpty ? [] : [next]) + routine.ruleParts)
                    }
                }
            }
            .buttonStyle(HistoryRowStyle(cornerRadius: 14))
            .disabled(item == nil)
            if !brief {
                ScheduledRoutine.Switch(routine: routine)
                    .padding(.trailing, SidebarHome.Space.inset)
            }
        }
    }

    private func next(from now: Date) -> String {
        if routine.runningSince != nil { return L("task.running") }
        guard let next = routine.nextRoundAt else { return "" }
        let left = next.timeIntervalSince(now)
        guard left < 24 * 60 * 60 else { return ScheduledRoutine.moment(next) }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = NotchModel.localeForInterfaceLanguage()
        // `.short` ends English units with a period ("in 3 hr.").
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(fromTimeInterval: max(left, 60))
    }

    /// An agent loop opens its code thread in place of the drawer; an Ask
    /// loop opens its sub-thread in it.
    private func open(_ item: NotchModel.HistoryItem) {
        if routine.agent {
            onClose()
            model.openHistory(item)
        } else {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                _ = model.openSubThread(item.id)
            }
        }
    }
}

// MARK: - Approvals

/// The questions that wait for the user, answerable here, then what the user
/// chose on the ones before, then the sensitive things done without asking.
private struct SidebarApprovals: View {
    let pending: [NotchModel.PendingUserQuestion]
    let entries: [ApprovalLog.Entry]
    let choose: (_ option: String, _ questionID: UUID) -> Void
    @ObservedObject var unanswered = UnansweredConfirmations.shared
    @State private var unfolded: Set<UUID> = []
    @State private var allAnswers = false
    @State private var allUses = false

    private static let preview = 6

    var body: some View {
        let open = unanswered.waiting()
        let openIDs = Set(open.map(\.id))
        LazyVStack(alignment: .leading, spacing: SidebarHome.Space.section) {
            if !pending.isEmpty || !open.isEmpty {
                // Not kept: a new question must not arrive folded away.
                SidebarSection(title: L("side.waiting"), count: pending.count + open.count) {
                    ForEach(pending) { question in
                        card(question)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, SidebarHome.Space.inset)
                            .padding(.bottom, 14)
                    }
                    ForEach(open) { entry in
                        UnansweredLine(title: entry.title, font: Tokens.TypeSize.label, bare: true,
                                       busy: unanswered.busy(entry.threadID),
                                       onContinue: { unanswered.resume(entry.id) },
                                       onDismiss: { unanswered.dismiss(entry.id) })
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, SidebarHome.Space.inset)
                            .padding(.bottom, 14)
                    }
                }
            }
            section("answered", L("side.approvals.answered"),
                    entries.filter { $0.outcome != .used && !openIDs.contains($0.id) }, all: $allAnswers)
            section("unasked", L("side.approvals.unasked"), ApprovalLog.usesByDay(entries), all: $allUses)
            if entries.isEmpty && pending.isEmpty && open.isEmpty {
                SidebarEmpty(text: L("side.approvals.empty"))
            }
        }
    }

    @ViewBuilder
    private func section(_ id: String, _ title: String, _ items: [ApprovalLog.Entry], all: Binding<Bool>) -> some View {
        if !items.isEmpty {
            SidebarSection(title: title, count: items.count, id: id) {
                ForEach(all.wrappedValue ? items : Array(items.prefix(Self.preview))) { row($0) }
                if !all.wrappedValue, items.count > Self.preview {
                    SidebarMoreRow(title: L("mail.viewAll")) { all.wrappedValue = true }
                }
            }
        }
    }

    /// The conversation's own card, so a choice made here is the same choice.
    @ViewBuilder
    private func card(_ question: NotchModel.PendingUserQuestion) -> some View {
        if question.accessCard == MessagesAccessCard.id {
            MessagesAccessCard(reason: question.question) {
                choose(MessagesAccessCard.grantedOption, question.id)
            }
        } else {
            UserQuestionCard(question: question, font: Tokens.TypeSize.label, flat: true) { option in
                choose(option, question.id)
            }
        }
    }

    @ViewBuilder
    private func row(_ entry: ApprovalLog.Entry) -> some View {
        if let lines = entry.memory {
            RememberedRow(at: entry.at, lines: lines, open: unfolded.contains(entry.id)) { unfold(entry.id) }
        } else {
            plainRow(entry)
        }
    }

    private func unfold(_ id: UUID) {
        withAnimation(.easeOut(duration: 0.16)) {
            if unfolded.remove(id) == nil { unfolded.insert(id) }
        }
    }

    private func plainRow(_ entry: ApprovalLog.Entry) -> some View {
        let open = unfolded.contains(entry.id)
        return Button {
            unfold(entry.id)
        } label: {
            if let kind = entry.kind {
                SidebarRow(icon: icon(kind), title: L("side.use.\(kind.rawValue)"), note: place(entry),
                           time: SidebarText.when(entry.at),
                           more: open ? [place(entry), times(entry)] : nil)
            } else {
                SidebarRow(icon: icon(entry.outcome), title: entry.title,
                           time: SidebarText.when(entry.at),
                           more: open ? [entry.detail ?? "", outcome(entry)] : nil)
            }
        }
        .buttonStyle(HistoryRowStyle(cornerRadius: 14))
        .accessibilityValue(entry.kind == nil ? outcome(entry) : "")
    }

    private func icon(_ outcome: ApprovalLog.Outcome) -> String {
        switch outcome {
        case .allowed, .used: return "checkmark"
        case .declined: return "xmark"
        case .answered: return "bubble.left"
        case .unanswered: return "minus"
        }
    }

    /// What was touched, from the app's own icon set.
    private func icon(_ kind: SensitiveUse.Kind) -> String {
        switch kind {
        case .readMail: return "envelope"
        case .readMessages: return "text.bubble"
        case .readPhotos: return "photo"
        case .readClipboard: return "clipboard"
        case .sawScreen: return "camera.viewfinder"
        case .controlledApp: return "macwindow.on.rectangle"
        case .changedApp: return "pencil"
        case .shared: return "link"
        case .deleted: return "trash"
        case .sent: return PhosphorIcons.paperPlane.asset
        case .published: return "network"
        case .uploaded: return "cloud"
        case .usedLogin: return "key"
        case .command: return PhosphorIcons.terminal.asset
        }
    }

    private func place(_ entry: ApprovalLog.Entry) -> String {
        guard entry.kind == .deleted else { return entry.title }
        return L("permissions.\(entry.title.lowercased())")
    }

    private func times(_ entry: ApprovalLog.Entry) -> String {
        guard let count = entry.count, count > 1 else { return "" }
        return L("side.approvals.times", count)
    }

    private func outcome(_ entry: ApprovalLog.Entry) -> String {
        switch entry.outcome {
        case .allowed: return L("side.approvals.allowed")
        case .declined: return L("side.approvals.declined")
        case .answered: return entry.choice ?? ""
        case .unanswered:
            switch unanswered.state(entry.id) {
            case .continued: return L("unanswered.continued")
            case .dismissed: return L("unanswered.dismiss")
            case .waiting, nil: return L("side.approvals.unanswered")
            }
        case .used: return ""
        }
    }
}

/// What one background check added to memory. Open, it shows each line as it is
/// in the file now, and each can be taken out.
private struct RememberedRow: View {
    @ObservedObject private var memory = UserMemory.shared
    let at: Date
    let lines: [ApprovalLog.MemoryLine]
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                SidebarRow(icon: PhosphorIcons.brain.asset,
                           title: lines.count == 1 ? L("side.remembered.one") : L("side.remembered", lines.count),
                           time: SidebarText.when(at))
            }
            .buttonStyle(HistoryRowStyle(cornerRadius: 14))
            if open {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lines, id: \.self) { line($0) }
                }
                .padding(.leading, SidebarHome.Space.inset + SidebarHome.Space.icon + SidebarHome.Space.iconGap)
                .padding(.trailing, SidebarHome.Space.inset)
                .padding(.top, 2)
                .padding(.bottom, 10)
            }
        }
    }

    private func line(_ item: ApprovalLog.MemoryLine) -> some View {
        let text = memory.line(item.line, in: item.file)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(text.map(Self.sentence) ?? L("side.remembered.gone"))
                    .sfFont(Tokens.TypeSize.meta)
                    .lineSpacing(3)
                    .foregroundStyle(text == nil ? Tokens.text4 : Tokens.text2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.file)
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(Tokens.text4)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if text != nil {
                Button { memory.removeLine(item.line, in: item.file) } label: {
                    Image(icon: "trash")
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                        .frame(width: 22, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("side.remembered.delete"))
                .accessibilityLabel(L("side.remembered.delete"))
            }
        }
    }

    private static func sentence(_ line: String) -> String {
        let body = line.trimmingCharacters(in: .whitespaces)
        return body.hasPrefix("- ") ? String(body.dropFirst(2)) : body
    }
}

/// Reports whether the window that holds it can be seen: on screen, not
/// minimized and not fully covered. SwiftUI keeps a view alive, and its tasks
/// running, in a window nobody can see.
struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onChange = { visible = $0 }
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {}

    final class Probe: NSView {
        var onChange: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        /// After the current update: SwiftUI drops state set during one.
        private func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onChange?(self.window?.occlusionState.contains(.visible) == true)
            }
        }
    }
}

// MARK: - Identity

/// The question before a page is removed, its progress and its failure, under
/// the cards of the pages.
struct PageChangeStrip: View {
    @ObservedObject var change: PageChange

    var body: some View {
        if let page = change.page { strip(page) }
    }

    private func strip(_ page: PagesService.PageSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(page.title)
                .sfFont(Tokens.TypeSize.label)
                .foregroundStyle(Tokens.text1)
                .lineLimit(1)
            Text(change.message)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(change.step == .failed || change.step == .unknown ? Tokens.danger : Tokens.text3)
                .fixedSize(horizontal: false, vertical: true)
            if change.step != .working {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    GlassTextButton(title: L("clear.cancel")) { change.cancel() }
                    GlassTextButton(title: L(change.step == .asking ? "recent.delete" : "error.retry"),
                                    tint: change.kind == .delete ? Tokens.danger : nil) {
                        Task { await change.go() }
                    }
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SidebarHome.Space.inset)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }
}

/// Notchi's email address with its newest mail, its phone number with its
/// newest texts, its published pages, and the
/// sites it has a saved login for (never the login itself).
private struct SidebarIdentity: View {
    @ObservedObject private var pages = PagesService.shared
    @ObservedObject private var mailbox = NotchiMailbox.shared
    @ObservedObject private var phone = NotchiPhone.shared
    let openInbox: () -> Void
    let openMail: (NotchiMailbox.InboxItem) -> Void
    @State private var logins: [CredentialVault.Login] = []
    /// Whether any part of the window this is in can be seen.
    @State private var onScreen = false
    @State private var inboxCheckedAt: Date?
    @State private var copiedAddress = false
    @State private var copiedNumber = false
    @State private var showsAllTexts = false
    @State private var copiedPageSlug: String?
    @StateObject private var change = PageChange()

    private static let mailPreview = 3

    var body: some View {
        let address = mailbox.status?.address
        let number = phone.status?.number
        VStack(alignment: .leading, spacing: SidebarHome.Space.section) {
            if address != nil || !mailbox.inbox.isEmpty { mail(address) }
            if let number { texts(number) }
            if !pages.pages.isEmpty { webPages }
            if !logins.isEmpty { savedLogins }
            if address == nil && number == nil && mailbox.inbox.isEmpty && pages.pages.isEmpty && logins.isEmpty {
                SidebarEmpty(text: L("side.identity.empty"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { logins = CredentialVault.logins() }
        .task { await pages.refreshList() }
        .background(WindowVisibility(visible: $onScreen))
        // Runs again when the window comes back into view, and stops while it
        // is covered, minimized or closed.
        .task(id: onScreen) {
            guard onScreen else { return }
            // A window that is covered and uncovered again and again does not
            // ask each time.
            if let last = inboxCheckedAt {
                try? await Task.sleep(nanoseconds: UInt64(max(0, 30 + last.timeIntervalSinceNow) * 1_000_000_000))
            }
            while !Task.isCancelled {
                inboxCheckedAt = Date()
                await mailbox.refreshInbox()
                await phone.refresh()
                await phone.refreshTexts()
                try? await Task.sleep(nanoseconds: 120_000_000_000)
            }
        }
    }

    private func mail(_ address: String?) -> some View {
        SidebarSection(title: L("mail.title"), id: "mail") {
            if let address {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                    copiedAddress = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedAddress = false }
                } label: {
                    HStack(spacing: SidebarHome.Space.iconGap) {
                        SidebarRowIcon(icon: "envelope")
                        Text(address)
                            .sfFont(Tokens.TypeSize.label)
                            .foregroundStyle(Tokens.text1)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Image(icon: copiedAddress ? "checkmark" : "doc.on.doc")
                            .sfFont(Tokens.TypeSize.meta)
                            .foregroundStyle(Tokens.text3)
                    }
                    .padding(.horizontal, SidebarHome.Space.inset)
                    .padding(.vertical, SidebarHome.Space.rowVertical)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HistoryRowStyle(cornerRadius: 14))
                .accessibilityLabel(L("mail.copy"))
            }
            ForEach(mailbox.inbox.prefix(Self.mailPreview)) { item in
                MailboxRow(item: item, dateLabel: relativeTime(SidebarText.date(item.receivedAt)),
                           grouped: false) { openMail(item) }
            }
            if mailbox.inbox.count > Self.mailPreview {
                SidebarMoreRow(title: L("mail.viewAll"), action: openInbox)
            }
        }
    }

    private func texts(_ number: String) -> some View {
        SidebarSection(title: L("phone.title"), id: "phone") {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(number, forType: .string)
                copiedNumber = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedNumber = false }
            } label: {
                HStack(spacing: SidebarHome.Space.iconGap) {
                    SidebarRowIcon(icon: "text.bubble")
                    Text(number)
                        .sfFont(Tokens.TypeSize.label)
                        .foregroundStyle(Tokens.text1)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(icon: copiedNumber ? "checkmark" : "doc.on.doc")
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                }
                .padding(.horizontal, SidebarHome.Space.inset)
                .padding(.vertical, SidebarHome.Space.rowVertical)
                .contentShape(Rectangle())
            }
            .buttonStyle(HistoryRowStyle(cornerRadius: 14))
            .accessibilityLabel(L("mail.copy"))
            ForEach(phone.texts.prefix(showsAllTexts ? phone.texts.count : Self.mailPreview)) { textRow($0) }
            if !showsAllTexts, phone.texts.count > Self.mailPreview {
                SidebarMoreRow(title: L("mail.viewAll")) { showsAllTexts = true }
            }
        }
    }

    /// One text, laid out as `MailboxRow`. Nothing opens: the row holds it all.
    private func textRow(_ item: NotchiPhone.Text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.direction == "out" ? "→ " + item.peer : item.peer)
                    .sfFont(Tokens.TypeSize.caption)
                    .foregroundStyle(Tokens.text3)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(relativeTime(item.date))
                    .font(.sf(Tokens.TypeSize.caption).monospacedDigit())
                    .foregroundStyle(Tokens.text4)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(item.text)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(Tokens.text1)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var webPages: some View {
        SidebarSection(title: L("pages.title"), count: pages.pages.count, id: "pages") {
            NotchScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(pages.pages) { pageCard($0) }
                }
                .padding(.horizontal, SidebarHome.Space.inset)
            }
            .frame(height: 102)
            PageChangeStrip(change: change)
        }
    }

    private func pageCard(_ page: PagesService.PageSummary) -> some View {
        PagesLibraryCard(
            page: page,
            dateLabel: relativeTime(SidebarText.date(page.updatedAt)),
            isCopied: copiedPageSlug == page.slug,
            isBusy: change.isWorking,
            compact: true,
            onOpen: { if let url = page.pageURL { pages.open(url) } },
            onCopyLink: {
                Task { await pages.copyLink(page) }
                copiedPageSlug = page.slug
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if copiedPageSlug == page.slug { copiedPageSlug = nil }
                }
            },
            onToggleVisibility: { isPublic in Task { await change.show(page, isPublic: isPublic) } },
            // The card's trash asks where the right-click menu does.
            onDelete: { change.ask(toDelete: page) },
            asksItself: false
        )
        .frame(width: 142)
        .liquidGlassContextMenu(entries: { menu(page) }, fallback: { EmptyView() })
    }

    private func menu(_ page: PagesService.PageSummary) -> [LGDropdownEntry] {
        [
            .item(title: L("pages.open"), systemImage: "ph.browser", action: {
                if let url = page.pageURL { pages.open(url) }
            }),
            .item(title: L("pages.copyLink"), systemImage: "doc.on.doc", action: {
                Task { await pages.copyLink(page) }
            }),
            .separator(),
            .item(title: L(page.isPublic ? "pages.makePrivate" : "pages.makePublic"),
                  systemImage: page.isPublic ? "ph.shield-check" : "ph.globe", disabled: change.isWorking, action: {
                Task { await change.show(page, isPublic: !page.isPublic) }
            }),
            .separator(),
            .item(title: L("recent.delete"), systemImage: "trash", destructive: true, disabled: change.isWorking, action: {
                change.ask(toDelete: page)
            }),
        ]
    }

    private var savedLogins: some View {
        SidebarSection(title: L("side.logins"), count: logins.count, id: "logins") {
            ForEach(logins) { login in
                SidebarRow(icon: "key", title: login.site, time: relativeTime(login.savedAt))
            }
        }
    }
}

// MARK: - Parts

/// Which sections the user folded or opened, kept across launches and shared by
/// the sidebar of every surface.
@MainActor
private final class SidebarFolds: ObservableObject {
    static let shared = SidebarFolds()
    private static let key = "SidebarSectionsOpen"

    @Published var open: [String: Bool] {
        didSet { UserDefaults.standard.set(open, forKey: Self.key) } // internal-state: sidebar folds
    }

    private init() {
        open = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Bool] ?? [:] // internal-state: sidebar folds
    }
}

/// A section: one glass tile (glass-accordion.tsx, `variant="tiles"`). Its head
/// has the title, the count and a chevron at the trailing edge, and folds it.
private struct SidebarSection<Content: View>: View {
    let title: String
    var count: Int? = nil
    /// The fold's name in `SidebarFolds`; nil keeps it for this view only.
    var id: String? = nil
    /// Until the user folds or opens it.
    var startsOpen = true
    @ViewBuilder let content: () -> Content
    @ObservedObject private var folds = SidebarFolds.shared
    @State private var ownOpen = true
    @State private var hovering = false

    var body: some View {
        let open = id.map { id in
            Binding(get: { folds.open[id] ?? startsOpen }, set: { folds.open[id] = $0 })
        } ?? $ownOpen
        LiquidGlassAccordion(variant: .tiles, horizontalPadding: 4,
                             castsShadow: false, blursContent: false,
                             isOpen: open, onHover: { hovering = $0 }) {
            HStack(spacing: 5) {
                // Set apart from the rows by size and ink, not weight.
                Text(title)
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                if let count, count > 0 {
                    Text("\(count)")
                        .sfFont(Tokens.TypeSize.meta).monospacedDigit()
                        .foregroundStyle(Tokens.text4)
                }
                Spacer(minLength: 0)
                Image(icon: "chevron.down")
                    .sfFont(Tokens.TypeSize.caption)
                    .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                    .rotationEffect(.degrees(open.wrappedValue ? 180 : 0))
            }
            .padding(.horizontal, SidebarHome.Space.inset)
            .frame(minHeight: 20)
            .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
        } content: {
            // Lazy: "Earlier" holds every older thread.
            LazyVStack(alignment: .leading, spacing: 0) { content() }
                .padding(.bottom, -8)
        }
    }
}

/// A row's icon. A row has one only when it says something the title does not.
private struct SidebarRowIcon: View {
    let icon: String

    var body: some View {
        Image(icon: icon)
            .sfFont(Tokens.TypeSize.reading)
            .foregroundStyle(Tokens.text3)
            // One height for every glyph, under a line of the title's text.
            .frame(width: SidebarHome.Space.icon, height: 15)
    }
}

/// One row of the sidebar, on one line: icon, title, where, and the time at the
/// trailing edge. `more` is the rest, shown once the row is tapped open.
private struct SidebarRow: View {
    var icon: String? = nil
    let title: String
    var note = ""
    var time = ""
    var timeIcon: String? = nil
    var timeTint: Color = Tokens.text4
    var dimmed = false
    /// Small facts under the title, set apart by space.
    var meta: [String] = []
    var more: [String]? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                if let icon {
                    SidebarRowIcon(icon: icon)
                        .padding(.trailing, SidebarHome.Space.iconGap)
                }
                Text(title)
                    .sfFont(Tokens.TypeSize.label)
                    .foregroundStyle(dimmed ? Tokens.text3 : Tokens.text1)
                    .lineLimit(more == nil ? 1 : nil)
                    .layoutPriority(1)
                if !note.isEmpty, more == nil {
                    Text(SidebarText.oneLine(note))
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                        .padding(.leading, 8)
                }
                Spacer(minLength: 12)
                if let timeIcon {
                    Image(icon: timeIcon)
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(timeTint)
                        .padding(.trailing, 4)
                }
                if !time.isEmpty {
                    Text(time)
                        .sfFont(Tokens.TypeSize.meta).monospacedDigit()
                        .foregroundStyle(timeTint)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            if !meta.isEmpty {
                HStack(spacing: 10) {
                    ForEach(Array(meta.enumerated()), id: \.offset) { _, text in
                        Text(text).lineLimit(1)
                    }
                }
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(Tokens.text4)
            }
            if let more {
                ForEach(Array(more.filter { !$0.isEmpty }.enumerated()), id: \.offset) { _, text in
                    Text(text)
                        .sfFont(Tokens.TypeSize.meta)
                        .lineSpacing(3)
                        .foregroundStyle(Tokens.text3)
                }
                .padding(.leading, icon == nil ? 0 : SidebarHome.Space.icon + SidebarHome.Space.iconGap)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SidebarHome.Space.inset)
        .padding(.vertical, SidebarHome.Space.rowVertical)
        .contentShape(Rectangle())
    }
}

/// "View all" under a section's first rows.
private struct SidebarMoreRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(Tokens.text2)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(HistoryRowStyle(cornerRadius: 14))
    }
}

private struct SidebarEmpty: View {
    let text: String

    var body: some View {
        Text(text)
            .sfFont(Tokens.TypeSize.label)
            .foregroundStyle(Tokens.text4)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
    }
}

@MainActor
enum SidebarText {
    static func oneLine(_ text: String) -> String {
        var needsCollapse = false
        var prevSpace = true
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if scalar != " " || prevSpace {
                    needsCollapse = true
                    break
                }
                prevSpace = true
            } else {
                prevSpace = false
            }
        }
        if !needsCollapse && !prevSpace { return text }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The time today, "Yesterday", or the date.
    static func when(_ date: Date) -> String {
        Calendar.current.isDateInYesterday(date) ? L("time.yesterday") : stamp(date)
    }

    /// The time today and yesterday, whose section names the day; the date
    /// before that.
    static func stamp(_ date: Date) -> String {
        let calendar = Calendar.current
        return formatter(calendar.isDateInToday(date) || calendar.isDateInYesterday(date) ? "jmm" : "MMMd")
            .string(from: date)
    }

    /// Faster overload when the caller already computed `startOfYesterday`.
    static func stamp(_ date: Date, startOfYesterday: Date) -> String {
        formatter(date >= startOfYesterday ? "jmm" : "MMMd").string(from: date)
    }

    /// One formatter a language and template. Making one loads the locale's
    /// patterns, and every row of the sidebar made its own on each redraw.
    /// Dropped with the system's locale, for its clock and time zone.
    private static func formatter(_ template: String) -> DateFormatter {
        let locale = NotchModel.localeForInterfaceLanguage()
        let key = locale.identifier + template as NSString
        if let made = formatters.object(forKey: key) { return made }
        _ = dropsFormatters
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        formatters.setObject(formatter, forKey: key)
        return formatter
    }

    nonisolated(unsafe) private static let formatters = NSCache<NSString, DateFormatter>()
    private static let dropsFormatters: Void = {
        for name in [NSLocale.currentLocaleDidChangeNotification, .NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                formatters.removeAllObjects()
            }
        }
    }()

    static func date(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }
}

#if DEBUG
/// The Approvals tab with made-up questions, for `scripts/settings-shot.sh`.
/// Nothing in it reaches the model or the log.
struct SidebarApprovalsSheet: View {
    var body: some View {
        let now = Date()
        func use(_ kind: SensitiveUse.Kind, _ target: String, _ count: Int, ago: TimeInterval) -> ApprovalLog.Entry {
            .init(id: UUID(), at: now.addingTimeInterval(-ago), threadID: nil, title: target,
                  detail: nil, outcome: .used, choice: nil, kind: kind, count: count)
        }
        func entry(_ title: String, _ detail: String?, _ outcome: ApprovalLog.Outcome,
                   _ choice: String? = nil, ago: TimeInterval) -> ApprovalLog.Entry {
            .init(id: UUID(), at: now.addingTimeInterval(-ago), threadID: nil, title: title,
                  detail: detail, outcome: outcome, choice: choice)
        }
        let open = UnansweredConfirmations(file: nil)
        open.add(id: UUID(), threadID: UUID(), turnID: UUID(), question: "rm -rf ~/Downloads/old-builds", isTask: false)
        return SidebarApprovals(
            pending: [.init(id: UUID(), answerID: UUID(),
                            question: "Run this command?\nrm -rf ~/Downloads/old-builds",
                            options: ["Cancel", "Run"], inlineOptions: true)],
            entries: [
                entry("Let Notchi control Safari?", nil, .allowed, ago: 300),
                entry("Run this command?", "git push origin main\ngit tag -a v1.0.0 -m \"Release\"\ngit push origin v1.0.0",
                      .declined, ago: 4000),
                entry("Which calendar should this go in?", nil, .answered, "Work", ago: 60000),
                entry("Turn on Notchi's email address?", nil, .unanswered, ago: 200000),
                use(.controlledApp, "Safari", 12, ago: 600),
                use(.command, "git push origin main", 1, ago: 5000),
                use(.usedLogin, "github.com", 2, ago: 9000),
                use(.deleted, "Reminders", 3, ago: 90000),
                use(.sent, "amy@example.com", 1, ago: 300000),
            ],
            choose: { _, _ in }, unanswered: open)
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
#endif
