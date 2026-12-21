import AppKit
import SwiftUI

/// The top-right card as a chat that hangs under the menu bar icon: no panel
/// around it, each message its own bubble of the floating card's glass, and under them
/// the island's own prompt in the same glass, with its bottom row under the pointer
/// (`NotchBody` with `composerOnly`). The conversation on screen is the thread being
/// read, or on the idle page the main thread, so a line sent from here lands
/// under the messages already showing. Older messages scroll up and fade out at
/// the top edge.
///
/// Agent compose draws here too, as the prompt alone. An agent task's detail
/// page keeps the card's panel (see `takesOver`).
struct MenuBarChat: View {
    @ObservedObject var model: NotchModel
    let isOpen: Bool
    /// Where the chat is drawn. One list and one composer for both, so a
    /// message, a menu or a fix looks and works the same in each.
    var surface: Surface = .card

    enum Surface: Equatable {
        /// Hanging under the menu bar icon, at `NotchMetrics.chatWidth`.
        case card
        /// The Notchi window's conversation column, `width` across and
        /// `height` tall. The messages fill it above the composer, and the
        /// window draws the header row itself.
        case window(width: CGFloat, height: CGFloat)
    }

    private var inWindow: Bool { surface != .card }

    /// The column the messages and the composer stand in.
    private var columnWidth: CGFloat {
        switch surface {
        case .card: return NotchMetrics.chatWidth
        case .window(let width, _): return width
        }
    }

    /// The composer's width, and the header row's: the bubbles' widest, so the
    /// column has one right edge in both the card and the window.
    private var composerWidth: CGFloat {
        let target = columnWidth * bubbleFraction
        return inWindow
            ? min(columnWidth, max(NotchMetrics.chatWidth * Self.bubbleWidthFraction, target))
            : target
    }

    /// The widest a bubble gets, as a share of the column.
    private var bubbleFraction: CGFloat {
        inWindow ? Self.windowBubbleWidthFraction : Self.bubbleWidthFraction
    }

    /// In the window a line of text would run past what reads comfortably at
    /// the card's share, so bubbles stop at a little over three quarters of
    /// the column, as in Messages.
    static let windowBubbleWidthFraction: CGFloat = 0.78
    /// In the window the messages scroll under the titlebar, which holds the
    /// traffic lights and the header chips.
    static let windowTopInset: CGFloat = 52

    /// Whether this view draws the card for what the model shows now. Recent
    /// and What's New open in their own windows from here (`openPagesInWindows`),
    /// and so does Settings (`openSettings`), so none of them take the card.
    static func takesOver(_ model: NotchModel) -> Bool {
        model.agentDetailTaskID == nil
    }

    /// The messages scroll past this height.
    static let maxMessagesHeight: CGFloat = 220
    /// The messages' second height. A pull down at the end of the list opens
    /// it, a swipe up at the end closes it (`ChatHeightPull`). At rest the
    /// messages take one of the two heights, never one in between.
    static let expandedMessagesHeight: CGFloat = 440
    /// The fade older messages scroll into, under the menu bar.
    private static let topFade: CGFloat = 36
    /// While the messages scroll they show under the header row and fade
    /// out only over the top `scrollEdgeFade` points. The scroll content
    /// starts below the header row (10pt inset + 32pt chips), so the first
    /// message at the top of the list is clear of the chips.
    private static let headerRowBottom: CGFloat = 42
    private static let scrollEdgeFade: CGFloat = 22
    private static var scrollTopInset: CGFloat { headerRowBottom }
    /// Room under the last message while the messages scroll. None: the
    /// column's own 10pt gap is the only space above the composer.
    private static let bottomFade: CGFloat = 0
    /// How far the scrolling messages run on under the composer: the gap
    /// above it plus the depth of its rounded corners, so no strip of
    /// backdrop shows between the two and a message fades on behind it.
    private static let composerOverlap: CGFloat = 10 + 24
    /// Between messages: the gap between two bubbles of one answer
    /// (`AssistantTurnView`'s 6pt), so a question and its answer sit as
    /// close as the answer's own bubbles.
    private static let bubbleGap: CGFloat = 6
    /// Space kept around the bubbles inside the scroll view for the glass's
    /// edge to draw into.
    static let glassGutter: CGFloat = 6
    private static let bottomID = "menuBarChat.bottom"
    private static let topID = "menuBarChat.top"
    /// The widest a bubble gets, as a share of the column. The composer is as
    /// wide, so the column has one right edge.
    private static let bubbleWidthFraction: CGFloat = 0.86
    /// The column's width right of the bubbles.
    static var trailingSlack: CGFloat { NotchMetrics.chatWidth * (1 - bubbleWidthFraction) }
    /// The chat sets its messages one size under the panel's (`baseFont`).
    static let baseFont: CGFloat = Tokens.TypeSize.form
    /// NOTCH_NO_NATIVE_ROWS=1: every message is a SwiftUI row (to compare
    /// against `NativeMessageRow`).
    static var nativeRowsOff = ProcessInfo.processInfo.environment["NOTCH_NO_NATIVE_ROWS"] == "1"
    /// NOTCH_NO_TABLE=1: the messages in a SwiftUI stack (`VirtualStack`)
    /// instead of an `NSTableView` (`MessageTable`), to compare.
    static var tableOff = ProcessInfo.processInfo.environment["NOTCH_NO_TABLE"] == "1"
    /// The size message text ends up in, and the prompt with it.
    static let answerFont: CGFloat = Tokens.TypeSize.stepDown(baseFont)
    /// An answer paragraph's line spacing (`baseFont * 0.6` in the markdown view).
    static let answerLineSpacing: CGFloat = answerFont * 0.6

    /// The messages' height, unpadded.
    @State private var contentHeight: CGFloat = 0
    /// The composer's height, so the messages leave it room in the canvas.
    @State private var composerHeight: CGFloat = 0

    /// The messages' cap: `maxMessagesHeight`, or less when a tall composer
    /// would otherwise push the card past the canvas's bottom edge.
    private var messagesCap: CGFloat {
        if case .window(_, let height) = surface {
            // The column's height above the composer, less the gap between
            // them and the window's bottom margin.
            return max(120, height - 10 - composerHeight - Self.windowBottomMargin)
        }
        let room = NotchMetrics.canvasHeight - NotchMetrics.chatTopGap - 10 - composerHeight - 12
        return max(120, min(Self.maxMessagesHeight, room))
    }
    /// Under the composer, to the window's bottom edge.
    static let windowBottomMargin: CGFloat = 16
    /// The messages' taller height (`expandedMessagesHeight`).
    private var expandedCap: CGFloat {
        if inWindow { return messagesCap }
        let room = NotchMetrics.canvasHeight - NotchMetrics.chatTopGap - 10 - composerHeight - 12
        return max(messagesCap, min(Self.expandedMessagesHeight, room))
    }
    /// How much further the list runs on under the composer than
    /// `composerOverlap`: down to the capsule's top, so folding the composer
    /// shows the messages behind it (as Safari's page sits behind its
    /// toolbar) without changing any frame. An inset of the same size keeps
    /// the last message resting above the open composer.
    private var tuckGain: CGFloat { overflows ? max(composerHeight - Self.tuckedHeight, 0) : 0 }
    /// The messages have outgrown `maxMessagesHeight` for this thread. Held
    /// once true, so the lazy list's height estimates, which shift as rows
    /// scroll into view, stop resizing the scroll view and re-rendering the
    /// card mid-scroll.
    @State private var overflowLatched = false
    /// Between the two heights: 0 `messagesCap`, 1 `expandedCap`.
    @StateObject private var heightPull = ChatHeightPull()
    /// Drives the AppKit-scrolled message list (`AppKitScrollView`).
    @State private var scrollController = NotchScrollController()
    /// The messages' AppKit scroll view, held at its end while the height
    /// moves.
    @State private var scrollRef = MessagesScrollRef()
    /// Bumped on each open, to put the messages back at their end.
    @State private var endRequest = 0
    /// The messages are scrolled to their end. A streaming answer keeps them
    /// there only while they are.
    @State private var scroll = ChatScrollEnd()
    /// `scroll.atBottom` as view state, for the size-change anchor. It changes
    /// only when the reader leaves or returns to the end.
    @State private var followsEnd = true
    /// How far the composer has folded into its capsule, following the
    /// reader's scroll (`ComposerTuck`).
    /// Held as plain state, not `@StateObject`: an observed object here
    /// rebuilt the whole card (and its message table) on every fold frame.
    /// Only the fold's own views (`TuckingComposer`, `TuckFadeMask`,
    /// `TuckFade`) observe it.
    @State private var tuck = ComposerTuck()
    @State private var recentCardsCache = RecentCardsCache()
    /// Each message's native row, worked out once per state of the row
    /// (`NativeRowCache`).
    @State private var nativeRows = NativeRowCache()
    /// Shows the expanded "Pinned by Jev" pill briefly when Jev auto-pins,
    /// then folds back into the engaged pin icon inside the cluster.
    @State private var jevPinLabelVisible = false
    @State private var jevPinCollapseTask: Task<Void, Never>?
    /// The card is drawn. False while it is closed, so the window comes up
    /// empty and `fold` unfolds the card into it.
    @State private var revealed = false
    /// The fold down out of the menu bar icon and back up into it.
    @State private var fold = CardFold()
    /// Heights of the messages under the line in flight (Notchi's wait
    /// bubble), by id. The line lands above them, so it rides up with the list
    /// as they come in: one motion from the composer to its slot.
    @State private var flightBelow: [UUID: CGFloat] = [:]
    /// Redraws the header when the cloud machine turns on or off (its ⋯).
    @ObservedObject private var cloudAccount = CloudMachineAccount.shared
    /// Coordinates staggered IM turn arrivals so the user's bubble lands before
    /// Notchi's thinking bubble rises underneath it.
    @ObservedObject private var arrivalPacer = MessageArrivalPacer.shared
    /// When the card was last opened, so arrivals from while it was closed
    /// don't replay on unfold.
    @State private var openedAt: Date = .distantPast
    /// The header's side-page mark has its menu down.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.textScale) private var textScale

    // MARK: - What is shown

    /// Sub-thread is open: the copy thread takes the messages' place and is
    /// drawn by the same `messages`.
    private var showsCopies: Bool { false }

    /// The thread on screen, else the main thread; the copy thread while
    /// Sub-thread is open.
    private var thread: [NotchModel.Turn] {
        if showsCopies { return model.copyThreadConversation }
        if !model.turns.isEmpty { return model.turns }
        guard let peek = model.mainThreadPeek else { return [] }
        return peek.live ?? peek.item.conversation
    }

    /// The messages to draw: the whole thread, without the turns the panel
    /// does not draw as bubbles either.
    private var shownTurns: [NotchModel.Turn] {
        // An agent task runs on its own, not in this thread, so the agent
        // prompt shows no messages above it.
        if model.agentComposeActive, !showsCopies { return [] }
        if showsCopies { return thread.filter(\.isDrawn) }
        return thread.filter { turn in
            !(turn.role == "user" && turn.hidesUserBubble)
                && !arrivalPacer.isHeld(turn.id)
        }
    }

    /// The thread ID currently displayed by `messages` — either the live
    /// on-screen thread or the main thread's peek while `model.turns` is empty.
    private var activeThreadID: UUID? {
        if showsCopies { return nil }
        if !model.turns.isEmpty { return model.threadHistoryID }
        return model.mainThreadPeek?.item.id
    }

    /// The thread is the one `model.turns` holds, so its messages take actions.
    private var onScreen: Bool { !showsCopies && !model.turns.isEmpty }

    /// In the window the messages always take the column's height and
    /// scroll in it.
    private var overflows: Bool { inWindow || overflowLatched || contentHeight > messagesCap }

    /// The space the scrolling messages leave above their first bubble.
    private var scrollTopInset: CGFloat { inWindow ? Self.windowTopInset : Self.scrollTopInset }

    // MARK: - Body

    var body: some View {
        let _ = RenderCounter.tick("MenuBarChat.body")
        let turns = shownTurns
        VStack(alignment: .leading, spacing: 10) {
            if !turns.isEmpty {
                messages(turns)
                    // Messages that don't scroll start under the header row;
                    // scrolling ones already leave it `topFade`.
                    .padding(.top, overflows ? 0 : Self.topFade)
                    // Over the messages' top, ending at the bubbles' right
                    // edge.
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 6) {
                            // The computer pointers: blue for this Mac, green
                            // for the cloud computer. The notch keeps its own.
                            if !inWindow, !showsCopies, !model.threadSearchOpen {
                                ComputerPointerBadges(isOpen: isOpen && revealed)
                            }
                            if showsCopies { subThreadTitle }
                            // ⌘F: the notch's thread search bar, in the
                            // chips' place while it is up.
                            if model.threadSearchOpen, !showsCopies {
                                ThreadSearchBar(search: model.threadSearch,
                                                position: model.threadSearch.position) {
                                    model.closeThreadSearch()
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                            Spacer(minLength: 0)
                            // The window draws its chips in its titlebar.
                            if !inWindow, !(model.threadSearchOpen && !showsCopies) {
                                MenuBarHeaderChipsHost(sidePage: model.sidePage) {
                                    headerChips()
                                }
                            }
                        }
                        .frame(width: composerWidth)
                        // Toasts stand under this row (`GlassToastCenter`).
                        // The window's stand under its titlebar's chips.
                        .background { if !inWindow { GlassToastAnchor() } }
                        .padding(.top, inWindow ? 12 : 10)
                    }
                    .padding(.bottom, overflows ? -(Self.composerOverlap + tuckGain) : 0)
                    .transition(.opacity)
                    .transaction(stillWhileClosed)
            } else if inWindow {
                // No messages yet: the composer still sits at the window's
                // bottom, where it is in every other state.
                Color.clear.frame(height: messagesCap)
            }
            if let feedback = noteFeedback {
                feedbackBubble(feedback)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading)))
                    .transaction(stillWhileClosed)
            }
            composer
                .transaction(stillWhileClosed)
        }
        .padding(.bottom, inWindow ? Self.windowBottomMargin : 0)
        .frame(width: columnWidth)
        // Folding is allowed only while the box holds nothing of the reader's.
        .onChange(of: tuckAllowed, initial: true) { _, allowed in
            tuck.enabled = allowed
            if !allowed { tuck.unfold() }
        }
        // Unclipped composer-to-thread launch overlay (iMessage / Telegram
        // `ChatMessageTransitionNode` pattern): the sent user bubble visibly
        // flies out of the composer box across the gap into its landing slot
        // while the scroll view's 120Hz spring glides older messages upward.
        .overlay(alignment: .bottomLeading) {
            if isOpen, !reduceMotion, noteFeedback == nil,
               composerHeight > 0,
               let flying = arrivalPacer.flyingUserMessage,
               // Not only as the last message: Notchi's wait bubble comes in
               // under it while it is still rising. Requiring the last
               // message took the line off screen at that moment, while its
               // row was still hidden, and the row then appeared at once.
               turns.suffix(4).contains(where: { $0.id == flying.id }) {
                FlyingUserBubbleOverlay(message: flying, composerHeight: composerHeight,
                                        below: flightBelow.values.reduce(0) { $0 + $1 + Self.bubbleGap },
                                        width: columnWidth,
                                        bottomInset: inWindow ? Self.windowBottomMargin : 0,
                                        trailing: false)
                    .id(flying.id)
                    .allowsHitTesting(false)
            }
        }
        // Unified right-side translucent overlay covering BOTH messages and
        // composer underneath (without removing the composer or re-rendering
        // MenuBarChat), matching NotchBody's SidePageOverlay.
        // The window docks the side page beside the conversation instead.
        .overlay(alignment: .topLeading) {
            if !inWindow {
                MenuBarSidePageOverlay(
                    model: model,
                    sidePage: model.sidePage,
                    disabled: showsCopies,
                    width: composerWidth,
                    copies: { AnyView(copyThreadTab) },
                    subThread: { id in AnyView(subThreadTab(id)) }
                )
                .transaction(stillWhileClosed)
            }
        }
        // Keep the existing pin + sidebar cluster in its exact top-right slot
        // above the open side drawer, so there is no separate × button.
        .overlay(alignment: .topLeading) {
            if !inWindow, !turns.isEmpty, !(model.threadSearchOpen && !showsCopies) {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    MenuBarHeaderChipsHost(sidePage: model.sidePage, forOpenSidePage: true) {
                        headerChips(sidePageOpen: true)
                    }
                }
                .frame(width: composerWidth)
                .padding(.top, 10)
            }
        }
        .opacity(revealed || inWindow ? 1 : 0)
        .background(CardFoldAnchor(fold: fold))
        .padding(.top, inWindow ? 0 : NotchMetrics.chatTopGap)
        .environment(\.chatBubbleGlass, true)
        .environment(\.cardWidthFraction, bubbleFraction)
        .environment(\.ownMessagesTrailing, false)
        .animation(!reduceMotion && !overflows ? MessageArrivalPacer.pushUpSpring : nil, value: turns.count)
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: noteFeedback)
        .onChange(of: arrivalPacer.flyingUserMessage?.id) { _, _ in flightBelow = [:] }
        .onAppear {
            scroll.isOpen = isOpen
            if isOpen { opened() }
            if model.isAnswerPinned && model.pinIsAuto {
                updateJevPinLabel(active: true)
            }
        }
        .onChange(of: model.isAnswerPinned && model.pinIsAuto) { _, active in
            updateJevPinLabel(active: active)
        }
        .onDisappear {
            jevPinCollapseTask?.cancel()
            jevPinCollapseTask = nil
        }
        .onChange(of: isOpen) { _, open in
            scroll.isOpen = open
            if open {
                // What's New shown by the first open after an auto update
                // moves to the Settings window like one asked for here.
                openPagesInWindows(whatsNew: model.autoUpdateNotesThisOpen)
                opened()
            } else {
                let handoffToWorkspace = !inWindow
                    && model.activeDisplay == NotchModel.workspaceDisplay
                    && !reduceMotion
                let finishClose = {
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) {
                        revealed = false
                        heightPull.uninstall()
                        heightPull.reset()
                        // Like leaving the thread in the panel: the next open
                        // shows the chat, not the side page.
                        model.showRoutines = false
                        model.closeThreadSearch()
                    }
                    arrivalPacer.clearFlyingUserMessage()
                    fold.reset()
                }
                if handoffToWorkspace {
                    // Keep the card visible while `AppDelegate` fades the
                    // panel out into the opening workspace window.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                        guard !isOpen else { return }
                        finishClose()
                    }
                } else {
                    finishClose()
                }
            }
        }
        .onAppear { openPagesInWindows(whatsNew: false) }
        .onChange(of: model.showHistory) { _, _ in openPagesInWindows() }
        .onChange(of: model.showWhatsNew) { _, _ in openPagesInWindows() }
        .onChange(of: model.cardRetracting) { _, retracting in
            guard !inWindow else { return }
            if retracting {
                fold.fold(duration: NotchModel.cardFlightDuration * 0.9, reduceMotion: reduceMotion)
            } else if isOpen, fold.isFolding {
                // A reopen turned the fold back: unfold from where it is.
                show()
                fold.unfold(fromCurrent: true, reduceMotion: reduceMotion)
            }
        }
    }

    /// The last answer has just settled after being held while it streamed,
    /// and the growth now under way is its reveal. Called from the messages'
    /// geometry and from the clip view's document-frame change, whichever runs
    /// first in the layout pass.
    private func revealInProgress() -> Bool {
        guard isOpen, !reduceMotion else { return false }
        if let last = thread.last, last.role == "assistant" {
            if last.streaming {
                scroll.streamingID = last.id
            } else if scroll.streamingID == last.id {
                scroll.streamingID = nil
                scroll.revealUntil = Date().addingTimeInterval(1.2)
            }
        }
        // A bubble growing the select menu's way (a question's Show more):
        // the list moves with it as with a reveal.
        return Date() < scroll.revealUntil || LGGrow.laysOut
    }

    /// While the card is closed the thread under it can change (a new chat,
    /// the main thread taking over). Those changes land without animation: a
    /// fade-in started in a hidden window can stay at its first frame, and the
    /// messages then open laid out but invisible.
    private func stillWhileClosed(_ transaction: inout Transaction) {
        guard !isOpen else { return }
        transaction.animation = nil
        transaction.disablesAnimations = true
    }

    private func opened() {
        openedAt = Date()
        scrollRef.resetArrivalPush()
        if model.mode == .idle, model.turns.isEmpty {
            model.attachLiveMainThreadRound()
        }
        scroll.atBottom = true
        if !inWindow && model.openedFromNotification {
            heightPull.expand(animated: false)
        } else {
            heightPull.reset()
        }
        // The window's messages already take its height, and it stays open
        // whatever the pointer does: no pull, no pin, no fold out of the icon.
        if !inWindow {
            installHeightPull()
            model.judgeCardPinOnOpen(thread: thread)
        }
        // The open scrolls to the end after the first layout; until then the
        // top of the list is in view, and must not read as a reader there.
        scroll.pinnedUntil = Date().addingTimeInterval(0.6)
        endRequest += 1
        if inWindow { show() } else { unfold() }
    }

    /// Recent, asked for from the card (its ⋯ menu, ↓ on the prompt, the menu bar
    /// menu), opens in its own window; What's New is a page of the Settings
    /// window, which is the only window that reads release notes now.
    /// `whatsNew` false: the card is opening. A What's New page left up in
    /// the notch stays there; only a request made from the card moves it.
    private func openPagesInWindows(whatsNew: Bool = true) {
        // The card's view stays mounted while the card is closed; the island's
        // own Recent and What's New pages are not this view's to move. The
        // window's stays mounted while the island holds the conversation.
        guard isOpen, !inWindow || model.holdsWorkspace else { return }
        if model.showHistory {
            model.showHistory = false
            HistoryArchiveWindowController.shared.present(model: model)
        }
        if whatsNew, model.showWhatsNew {
            model.showWhatsNew = false
            model.settingsSection = InlineSettingsView.Section.whatsNew.rawValue
            SettingsWindowController.shared.present(model: model)
        }
    }

    /// Unfold down out of the menu bar icon, from folded.
    private func unfold() {
        // Hold the layer folded while SwiftUI commits the card for the first
        // time since it was hidden, then start the spring on the very next
        // turn once the draw finishes (no extra timer hop).
        fold.holdFolded()
        show()
        DispatchQueue.main.async {
            guard isOpen else { return }
            fold.unfold(fromCurrent: false, reduceMotion: reduceMotion)
        }
    }

    /// Draw the card at its rest size, without animation: `fold` moves it.
    private func show() {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { revealed = true }
    }


    private func updateJevPinLabel(active: Bool) {
        jevPinCollapseTask?.cancel()
        jevPinCollapseTask = nil
        guard active else {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                jevPinLabelVisible = false
            }
            return
        }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            jevPinLabelVisible = true
        }
        jevPinCollapseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                jevPinLabelVisible = false
            }
        }
    }

    // MARK: - Header chips

    /// The panel's header chips on this card: ⋯ and one glass cluster for
    /// maximize, pin and sidebar. When Jev auto-pins, the "Pinned by Jev" pill
    /// peeks out briefly then folds back into the cluster's engaged pin icon.
    private func headerChips(sidePageOpen: Bool = false) -> some View {
        let jevPinned = model.isAnswerPinned && model.pinIsAuto && jevPinLabelVisible && !sidePageOpen
        return HStack(spacing: 6) {
            // History, Release notes and Settings are in the composer's ⋯.
            // Jev set the pin (`NotchModel.judgeCardPin`): briefly shows the
            // label pill, then folds back into the cluster's engaged pin icon.
            if jevPinned {
                JevPinnedChip {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        model.toggleAnswerPin()
                    }
                }
                // Unfolds leftward out of the pin's slot, and folds back
                // into it.
                .transition(.scale(scale: 0.3, anchor: .trailing).combined(with: .opacity))
            }
            GlassSegmentCluster(segments: {
                var segs: [GlassSegmentCluster.Segment] = []
                if NotchModel.workspaceEnabled {
                    segs.append(.init(id: "maximize",
                                      engaged: false,
                                      tooltip: shortcutHelp("detached.open", action: .detach),
                                      action: {
                                          #if DEBUG
                                          TMPClickProbe.log("maximize tapped")
                                          #endif
                                          model.openWorkspace()
                                      }) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .medium))
                    })
                }
                if !jevPinned {
                    segs.append(.init(id: "pin",
                                      engaged: model.isAnswerPinned,
                                      tooltip: model.isAnswerPinned && model.pinIsAuto
                                          ? L("result.jevPinned")
                                          : shortcutHelp(model.isAnswerPinned ? "result.unpin" : "result.pin",
                                                         action: .pin),
                                      action: {
                                          withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                              model.toggleAnswerPin()
                                          }
                                      }) {
                        PinStateGlyph(pinned: model.isAnswerPinned, size: 12, weight: .light)
                    })
                }
                segs.append(.init(id: "sidebar",
                                  engaged: false,
                                  tooltip: L("copyThread.tab"),
                                  action: {
                                      withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                                          if model.sidePage.isOpen {
                                              model.sidePage.isOpen = false
                                          } else {
                                              if model.sidePage.tab == .websites { model.sidePage.tab = .copies }
                                              model.sidePage.isOpen = true
                                          }
                                      }
                                  }) {
                    SidebarGlyph(open: false, size: 12.5)
                })
                return segs
            }(), glass: true)
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.82),
                   value: jevPinned)
        .padding(.horizontal, 4)
    }

    /// Open the side page on `tab`, or close it when that tab already shows.
    /// The ⋯ menu: Routines and Sub-thread open the side page on their tab, and
    /// the cloud machine's row follows while it is on. Same rows as the
    /// notch's ⋯ menu (`ResultTrailingCluster.cloudMenu`).
    /// The ⋯ menu's list; `LiquidGlassGrowMenu` draws the glass under it.
    /// The ⋯ menu's rows, shared by the card and the Notchi window's
    /// titlebar: the window, History, Release notes and Settings.
    static func moreMenuEntries(model: NotchModel, opensWindow: Bool) -> [LGDropdownEntry] {
        var entries: [LGDropdownEntry] = []
        if opensWindow, NotchModel.workspaceEnabled {
            entries.append(.item(title: bare(L("detached.open")), systemImage: "ph.browsers", action: {
                model.openWorkspace()
            }))
        }
        entries += [
            .item(title: L("history.window.title"), systemImage: "ph.clock", action: {
                HistoryArchiveWindowController.shared.present(model: model)
            }),
            .item(title: L("recent.menu.releaseNotes"), systemImage: "ph.calendar-star", action: {
                if model.holdsWorkspace {
                    model.settingsSection = InlineSettingsView.Section.whatsNew.rawValue
                    SettingsWindowController.shared.present(model: model)
                } else {
                    model.showWhatsNew = true
                }
            }),
            .item(title: L("recent.menu.settings"), systemImage: "ph.gear-six", action: {
                model.openSettings()
            }),
        ]
        return entries
    }

    private func openSidePage(_ tab: NotchModel.SidePageTab) {
        if model.showRoutines, model.sidePageTab == tab, model.activeSubThreadID == nil {
            model.showRoutines = false
        } else {
            model.activeSubThreadID = nil
            model.sidePageTab = tab
            model.showRoutines = true
        }
    }

    // MARK: - Side page

    /// Unified sidebar overlay covering the right side of the messages column
    /// in Menu Bar Chat, matching NotchBody's translucent fade-in chrome.
    private var sidePageView: some View {
        RoutinesPanel(
            tab: model.sidePage.tab,
            model: model,
            sidePage: model.sidePage,
            onClose: {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                    model.sidePage.isOpen = false
                }
            },
            copies: { AnyView(copyThreadTab) },
            subThread: { id in AnyView(subThreadTab(id)) },
            onCard: true
        )
        .frame(width: NotchMetrics.chatWidth * Self.bubbleWidthFraction * 0.90,
               height: sidePageHeight)
    }

    private func subThreadTab(_ id: UUID) -> some View {
        SubThreadMessages(model: model, id: id)
    }

    /// The messages' own height, so opening the page moves neither the card
    /// nor the composer: the pulled height while they overflow, else their
    /// natural height, and at least room for the page's header.
    private var sidePageHeight: CGFloat {
        let messages = overflows
            ? messagesCap + (expandedCap - messagesCap) * heightPull.progress
            : contentHeight + Self.glassGutter * 2
        return max(messages, 160)
    }

    /// The Sub-thread page with no copies yet. With copies, Sub-thread is
    /// drawn by `messages`, exactly as the thread is.
    private var copyThreadTab: some View {
        VStack(spacing: 0) {
            Text(L("copyThread.empty"))
                .sfFont(Tokens.TypeSize.label)
                .foregroundStyle(Tokens.text4)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Spacer(minLength: 0)
        }
    }

    /// Sub-thread's name and its ×, at the top left of the messages, on the
    /// soft blur.
    private var subThreadTitle: some View {
        HStack(spacing: 6) {
            Text(L("copyThread.tab")).captionLabel()
            SidePageCloseButton { model.showRoutines = false }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .background {
            Capsule(style: .continuous)
                .fill(colorScheme == .light ? Color.white.opacity(0.92) : Color.black.opacity(0.7))
                .padding(-4)
                .blur(radius: 8)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Messages

    private func messages(_ turns: [NotchModel.Turn]) -> some View {
        #if DEBUG
        BenchCount.hit("chatBody")
        #endif
        let proxy = scrollController
        // Box `thread`, `byID`, and `index` in a non-Equatable class so
        // SwiftUI's AttributeGraph does not deep-compare `[UUID: Turn]` inside
        // `MessageTable`'s closure capture boxes on every render.
        let lookup = TurnTableLookup(thread: self.thread, turns: turns)
        let lastID = turns.last?.id
        let grouped = Self.groupTaskLinks(in: turns[...])
        let shown = grouped.ids
        let flyingIndex = arrivalPacer.flyingUserMessage.flatMap { shown.firstIndex(of: $0.id) }
        // Read once for the whole list, not once a row: the list runs
        // this closure for every built row on each change, and the
        // thread ID walks the history (`mainThreadPeek`) while the
        // window shows the main thread, the agent check the whole
        // conversation.
        let threadID = activeThreadID
        let busy = model.isStreaming || model.threadIsAgentRun
        let streaming = model.isStreaming
        let askError = model.visibleAskError != nil
        let editable = !showsCopies && !model.turns.isEmpty
        let lastThreadID = lookup.thread.last?.id
        // The SwiftUI row of message `id`.
        let makeRow: (UUID) -> ChatRow? = { id in
            guard let turn = lookup.byID[id] else { return nil }
            let rowIndex = lookup.index[id]
            return ChatRow(turn: turn, model: model,
                    isLast: id == lastThreadID,
                    question: rowIndex.map { lookup.thread.question(at: $0) } ?? "",
                    recentCards: turn.role == "assistant"
                        ? recentCardsCache.cards(for: turn, at: rowIndex, in: lookup.thread,
                                                 fresh: id == lastID)
                        : [],
                    timestamp: rowIndex.flatMap { lookup.thread.timestamp(at: $0) } ?? turn.sentAt,
                    onScreen: onScreen,
                    live: turn.streaming && !showsCopies ? model.chatLiveStatus : nil,
                    streamingNow: !showsCopies && id == lastID && streaming,
                    askFailed: !showsCopies && id == lastID && askError,
                    holdsAnswer: model.welcomeHeldAnswers.contains(id),
                    holdsLink: model.welcomeHeldLinks.contains(id),
                    editable: editable,
                    quotable: !showsCopies,
                    threadID: threadID,
                    attachedTaskLinks: grouped.attached[id] ?? [],
                    tightTop: grouped.tightTop.contains(id),
                    threadBusy: busy)
        }
        // A settled message of plain text is one AppKit view
        // (`NativeMessageRow`). The newest message, and one still arriving,
        // keep the SwiftUI row and its motion.
        let nativeContent: (UUID) -> NativeMessageRow.Content? = { id in
            guard !Self.nativeRowsOff, id != lastID, let row = makeRow(id) else { return nil }
            let arriving = flyingIndex != nil || arrivalPacer.flyingUserMessage?.id == id
                || (arrivalPacer.freshArrival(for: id).map { $0.arrivedAt >= openedAt } ?? false)
            return arriving ? nil : nativeRows.content(for: row)
        }
        let swiftUIRow: (UUID) -> AnyView = { id in
            guard let row = makeRow(id) else { return AnyView(EmptyView()) }
            return AnyView(
                row
                    .equatable()
                    .modifier(ThreadSearchMark(search: model.threadSearch, turnID: id))
                    .modifier(MessageFlyIn(
                        turnID: id,
                        enabled: isOpen && arrivalPacer.flyingUserMessage?.id != id,
                        openedAt: openedAt,
                        translatesUpward: !overflows))
                    .opacity(isOpen && !reduceMotion && noteFeedback == nil
                             && composerHeight > 0 && arrivalPacer.flyingUserMessage?.id == id
                             ? 0 : 1)
                    .background {
                        if let flyingIndex, let at = shown.firstIndex(of: id), at > flyingIndex {
                            Color.clear
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                    flightBelow[id] = $0
                                }
                        }
                    }
            )
        }
        // The rows' height, as they lay out: keeps the end in view while it
        // grows, and sizes the card around a thread that fits.
        let rowsHeightChanged: (CGFloat) -> Void = { height in
            let previousHeight = scroll.measured
            scroll.measured = height
            let revealing = revealInProgress()
            let delta = height - previousHeight
            let freshTurnPush: Bool = {
                guard let lastID, lastID != scroll.lastPushedTurnID,
                      let arrival = arrivalPacer.freshArrival(for: lastID),
                      arrival.arrivedAt >= openedAt else { return false }
                return Date().timeIntervalSince(arrival.arrivedAt) < 0.6
            }()
            let pacerPush = Date() < scroll.pendingPushUntil
            let shouldPush = isOpen && !reduceMotion && delta > 4 && (freshTurnPush || pacerPush)
            if shouldPush, freshTurnPush {
                scroll.lastPushedTurnID = lastID
            }
            // Any growth (streamed text, a settled answer's layout,
            // cards) keeps the end in view while the reader is there.
            if overflowLatched || inWindow {
                if scroll.atBottom, turns.last?.isReactionReply != true {
                    if shouldPush {
                        scrollRef.armArrivalPush()
                    }
                    // A held answer being shown: the clip view glides
                    // to the new end on the reveal's curve
                    // (`MessagesScrollRef.documentFrameChanged`).
                    if !scrollRef.isAnimatingArrival && !revealing {
                        scrollToEnd(proxy, animated: false)
                    }
                }
                return
            }
            if height > messagesCap {
                if revealing {
                    let pace = LGGrow.laysOut ? LGGrow.activePace : LGGrow.pace(forHeight: max(0, height - contentHeight))
                    withAnimation(.lgGrow(.lead, pace: pace)) { overflowLatched = true }
                } else {
                    overflowLatched = true
                }
                // The scroll view just took its capped height: put the
                // end back in view.
                if scroll.atBottom { endRequest += 1 }
            } else if height != contentHeight {
                if revealing {
                    // The scroll view grows with the bubble. Its
                    // content stays pinned at the top meanwhile, so the
                    // bubble opens downward from where the wait bubble
                    // was; anchored at the bottom, the whole list
                    // shifted up by the answer's height and slid back.
                    let pace = LGGrow.laysOut ? LGGrow.activePace : LGGrow.pace(forHeight: max(0, height - contentHeight))
                    scrollRef.pinTop(for: 0.7 * pace)
                    withAnimation(.lgGrow(.lead, pace: pace)) { contentHeight = height }
                } else if shouldPush {
                    withAnimation(MessageArrivalPacer.pushUpSpring) {
                        contentHeight = height
                    }
                } else {
                    contentHeight = height
                }
            }
        }
        let scrollViewReady: (NSScrollView) -> Void = { [scrollRef, scrollController] view in
            scrollRef.canAnimateArrival = { scroll.isOpen && !reduceMotion && (overflowLatched || inWindow) && scroll.atBottom }
            scrollRef.isRevealing = { revealInProgress() }
            scrollController.suppressesEndSnap = { [weak scrollRef] in
                scrollRef?.isAnimatingArrival == true
            }
            scrollRef.view = view
        }
        // The window's long column moves farther per stroke; the card keeps
        // the system's distance.
        let list = Group {
          if Self.tableOff {
            AppKitScrollView(controller: scrollController, scrollEnabled: overflows,
                                trackpadGain: inWindow ? 1.5 : 1) {
              VStack(spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topID)
                // Every message is in the stack; only the ones near the
                // viewport are built (`VirtualStack`), the others stand in at
                // their measured height.
                VirtualStack(ids: shown, spacing: Self.bubbleGap, startsAtEnd: true,
                             estimate: { lookup.byID[$0].map(Self.estimatedHeight) }) { id in
                    if let native = nativeContent(id) {
                        NativeRowSearch(search: model.threadSearch, content: native)
                    } else {
                        swiftUIRow(id)
                    }
                }
                .modifier(PausesPointerWhileScrolling())
                .background(EnclosingScrollViewReporter(report: scrollViewReady))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeightChanged($0) }
                .padding(.top, overflows ? scrollTopInset : 0)
                .padding(.bottom, overflows ? Self.bottomFade + Self.composerOverlap + tuckGain : 0)
                Color.clear.frame(height: 0).id(Self.bottomID)
              }
              // In the window a short thread sits on the composer, as in a
              // chat app, and grows up from it.
              .frame(minHeight: inWindow ? messagesCap + Self.composerOverlap + tuckGain : nil, alignment: .bottom)
              // Room for the glass's lit edge, which the scroll view would
              // otherwise cut flat at the column's sides.
              .padding(.horizontal, Self.glassGutter)
              .padding(.vertical, overflows ? 0 : Self.glassGutter)
            }
          } else {
            // The same rows in an `NSTableView` (`MessageTable`).
            MessageTable(controller: scrollController, ids: shown, gap: Self.bubbleGap,
                         topInset: overflows ? scrollTopInset : Self.glassGutter,
                         bottomInset: overflows ? Self.bottomFade + Self.composerOverlap + tuckGain : Self.glassGutter,
                         sideInset: Self.glassGutter,
                         minHeight: inWindow ? messagesCap + Self.composerOverlap + tuckGain : nil,
                         scrollEnabled: overflows, trackpadGain: inWindow ? 1.5 : 1,
                         search: model.threadSearch,
                         estimate: { lookup.byID[$0].map(Self.estimatedHeight) ?? 80 },
                         native: nativeContent, row: swiftUIRow,
                         rowsHeightChanged: rowsHeightChanged, scrollViewReady: scrollViewReady)
          }
        }
            // Bubbles wear a fixed fill instead of system glass while in a
            // scrolling list (`ChatGlassStatic`).
            .environment(\.chatGlassStatic, inWindow ? .window : .card)
            // A new thread gets a new scroll view, so no offset from the last
            // one carries over.
            .id(turns.first?.id)
            // Opens at the end; a reply to a reaction lands below without
            // moving the list.
            .onAppear {
                scrollController.opensAtEnd = true
                scrollController.keepsEndOnResize = followsEnd && turns.last?.isReactionReply != true
            }
            .onChange(of: followsEnd && turns.last?.isReactionReply != true) { _, keeps in
                scrollController.keepsEndOnResize = keeps
            }
            .modifier(TrackScrollEnd(position: scroll, controller: scrollController, changed: { end in
                if followsEnd != end { followsEnd = end }
            }, tuck: tuck, userScrolled: {
                scrollRef.cancelArrivalSpring()
            }))
            .modifier(PulledHeight(
                pull: heightPull,
                overflows: overflows,
                collapsed: messagesCap + Self.composerOverlap + tuckGain,
                expanded: expandedCap + Self.composerOverlap + tuckGain,
                natural: contentHeight + Self.glassGutter * 2,
                mask: AnyView(fadeMask),
                // The height moves only with the list at its end: keep it
                // there through every frame of the move. Not gated on
                // `scroll.atBottom`: the shrinking frame itself, under fingers
                // on the trackpad, reads as the reader leaving the end.
                resized: {
                    scrollRef.holdEnd()
                    scroll.atBottom = true
                }))
            .padding(.horizontal, -Self.glassGutter)
            .padding(.vertical, overflows ? 0 : -Self.glassGutter)
            // The gaps between bubbles take the wheel too, instead of passing
            // it to the window underneath, and a right-click.
            .background(Color.black.opacity(0.001)
                .liquidGlassContextMenu(entries: { chatMenuEntries }, fallback: { EmptyView() }))
        return attachMessageObservers(list, turns: turns, proxy: proxy)
    }

    private func attachMessageObservers<Content: View>(
        _ content: Content,
        turns: [NotchModel.Turn],
        proxy: NotchScrollController
    ) -> some View {
        content
            // A new message (one sent, or the answer starting) always brings
            // the end into view, even after a scroll up.
            .onChange(of: turns.last?.id) { _, newID in
                handleLastTurnChange(newID, turns: turns, proxy: proxy)
            }
            // A streaming answer and a settled one that changed keep the end
            // in view, unless the reader has scrolled up.
            .onReceive(BubblePacer.shared.$revision.dropFirst()) { _ in
                handleBubblePacerRevision()
            }
            .onReceive(model.liveAnswer.$text) { _ in
                if scroll.atBottom, !scrollRef.isAnimatingArrival { scrollToEnd(proxy, animated: false) }
            }
            .onChange(of: turns.last?.text) { _, _ in
                if scroll.atBottom, !scrollRef.isAnimatingArrival { scrollToEnd(proxy, animated: false) }
            }
            .onChange(of: endRequest) { _, _ in scrollToEnd(proxy, animated: false) }
            // ⌘F: bring the current match into view, building its row
            // first when it stands in.
            // "Made 1 response": bring Notchi's reply into view.
            .onReceive(model.jumpToTurn) { target in
                handleJumpToTurn(target, turns: turns, proxy: proxy)
            }
            .onReceive(model.threadSearch.position.$target.removeDuplicates()) { target in
                guard let target else { return }
                handleJumpToTurn(target, turns: turns, proxy: proxy)
            }
            // Another thread on screen: measure it afresh.
            // Not zeroed here: the new list may already have reported its
            // height, and a zero would then stick and hide every message.
            // Re-judged on the next turn of the run loop, from the last report.
            .onChange(of: turns.first?.id) { _, _ in handleThreadSwitch(turns) }
            .onChange(of: model.notificationExpandToken) { _, _ in
                guard !inWindow, isOpen else { return }
                heightPull.expand(animated: !reduceMotion)
            }
            .onChange(of: turns.count) { _, _ in prefetchText(turns) }
            .onAppear { handleMessagesAppear(proxy, turns: turns) }
    }

    private func handleLastTurnChange(
        _ newID: UUID?,
        turns: [NotchModel.Turn],
        proxy: NotchScrollController
    ) {
        // A reply to a reaction stays put: "Made 1 response" leads to it.
        if turns.last?.isReactionReply == true { return }
        let isFreshArrival = isOpen && !reduceMotion && (overflowLatched || inWindow)
            && (newID.flatMap { arrivalPacer.freshArrival(for: $0) }.map { $0.arrivedAt >= openedAt } ?? false)
        ScrollJumpLog.write("lastTurnChange fresh=\(isFreshArrival) followsEnd=\(followsEnd) atBottom=\(scroll.atBottom) overflows=\(overflows)")
        if isFreshArrival {
            scrollRef.armArrivalPush()
        }
        let wasAtBottom = scroll.atBottom
        scroll.atBottom = true
        scroll.pinnedUntil = Date().addingTimeInterval(0.8)
        if isFreshArrival {
            // If the reader was scrolled up when sending, `documentFrameChanged`
            // ran while `scroll.atBottom` was still false and skipped the glide.
            if !wasAtBottom, !scrollRef.isAnimatingArrival {
                DispatchQueue.main.async {
                    if !scrollRef.isAnimatingArrival { scrollRef.glideToEnd() }
                }
            }
            return
        }
        // Not animated. The new message's own spring (`turns.count`,
        // on the card) already moves the list, and the end stays in
        // view through it by the size-change anchor. An animated
        // scroll on top of that put the list 291 pt short of its end
        // for a frame, which showed as every message jumping away.
        scrollToEnd(proxy, animated: false)
        // Again once the new message has laid out: the lazy list's
        // estimate of its height stops the first scroll short.
        for delay in [0.15, 0.4, 0.75] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !scrollRef.isAnimatingArrival else { return }
                scrollToEnd(proxy, animated: false)
            }
        }
    }

    private func handleBubblePacerRevision() {
        if scroll.atBottom {
            scroll.pendingPushUntil = Date().addingTimeInterval(0.45)
            if isOpen, !reduceMotion, overflowLatched || inWindow {
                scrollRef.armArrivalPush()
            }
        }
    }

    private func handleJumpToTurn(
        _ target: UUID,
        turns: [NotchModel.Turn],
        proxy: NotchScrollController
    ) {
        guard !showsCopies, turns.contains(where: { $0.id == target }) else { return }
        scroll.atBottom = false
        scroll.pinnedUntil = .distantPast
        jump(to: target, proxy)
    }

    private func handleThreadSwitch(_ turns: [NotchModel.Turn]) {
        ScrollJumpLog.write("threadSwitch first=\(turns.first?.id.uuidString.prefix(8) ?? "nil")")
        arrivalPacer.clearFlyingUserMessage()
        scrollRef.resetArrivalPush()
        scroll.pendingPushUntil = .distantPast
        scroll.lastPushedTurnID = nil
        DispatchQueue.main.async {
            overflowLatched = scroll.measured > messagesCap
            contentHeight = scroll.measured
        }
        recentCardsCache.clear()
        if !inWindow && model.openedFromNotification {
            heightPull.expand(animated: false)
        } else {
            heightPull.reset()
        }
        prefetchText(turns)
        scroll.atBottom = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { endRequest += 1 }
    }

    private func handleMessagesAppear(_ proxy: NotchScrollController, turns: [NotchModel.Turn]) {
        prefetchText(turns)
        // Once the first rows have laid out text, its width is known.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { prefetchText(turns) }
        scrollToEnd(proxy, animated: false)
        // Again once the answers' text has laid out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            scrollToEnd(proxy, animated: false)
        }
    }

    /// Hands the pull what it judges a gesture by. Reads the view's state
    /// through its storage, so the closures see current values.
    private func installHeightPull() {
        heightPull.span = { expandedCap - messagesCap }
        heightPull.accepts = { [scrollRef] event in
            overflows && (!model.showRoutines || showsCopies) && model.isPointerOverIsland()
                && event.window != nil && event.window === scrollRef.view?.window
        }
        heightPull.atEnd = { [scrollRef] in scrollRef.isAtBottom }
        heightPull.acceptsDismiss = { [scrollRef] event in
            (!model.showRoutines || showsCopies) && model.isPointerOverIsland()
                && !model.isFloatingCardOpen
                && event.window != nil && event.window === scrollRef.view?.window
        }
        heightPull.dismiss = { model.fullClose() }
        heightPull.observed = { [scroll, scrollRef] event in
            if event.window != nil, event.window === scrollRef.view?.window {
                scroll.lastWheelAt = Date()
            }
        }
        heightPull.install()
    }

    /// Back to the newest message from the history: the list glides there
    /// (`MessagesScrollRef.glideToEnd`) and follows the end again.
    private func jumpToLatest() {
        scroll.atBottom = true
        scroll.pinnedUntil = .distantPast
        followsEnd = true
        tuck.unfold()
        if reduceMotion {
            scrollRef.scrollToEnd()
        } else {
            scrollRef.glideToEnd()
        }
    }

    /// Brings message `target` to the middle of the list: builds the rows
    /// around it first when it stands in (`VirtualStack`), then scrolls again
    /// once they have their own heights.
    private func jump(to target: UUID, _ proxy: NotchScrollController) {
        proxy.reveal(target)
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                proxy.scrollTo(target, anchor: .center)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }

    /// Lays out the answers' text on a background queue
    /// (`MessageTextCache.prefetchMarkdown`), so a row built as the list
    /// scrolls only draws it.
    private func prefetchText(_ turns: [NotchModel.Turn]) {
        // Newest first: the reader is at the end, and scrolls up from it.
        let sources = turns.reversed().lazy.filter { $0.role == "assistant" && !$0.streaming }.map(\.displayText)
        MessageTextCache.shared.prefetchMarkdown(Array(sources),
                                                 baseFont: Tokens.TypeSize.stepDown(Self.baseFont),
                                                 scale: textScale)
    }

    /// A message's height before it was ever built, from its length. Built
    /// once, it stands in at its measured height instead.
    static func estimatedHeight(_ turn: NotchModel.Turn) -> CGFloat {
        // UTF-8 bytes, not characters: counting characters walks grapheme
        // breaks. A CJK character is three bytes and about two Latin widths.
        var bytes = 0, breaks = 0
        for byte in turn.text.utf8 {
            bytes += 1
            if byte == 10 { breaks += 1 }
        }
        let lines = bytes / 90 + breaks + 1
        return min(40 + CGFloat(lines) * 20, 4000)
    }

    /// Messages that fit are not scrolled: the scroll view is disabled then,
    /// so an offset it was given would never be taken back, and the messages
    /// would sit out of view. They are held at the top instead.
    private func scrollToEnd(_ proxy: NotchScrollController, animated: Bool) {
        DispatchQueue.main.async {
            guard !scrollRef.isAnimatingArrival else { return }
            guard overflows else {
                ScrollJumpLog.write("scrollToEnd→scrollToTop (not overflowing) content=\(Int(contentHeight)) cap=\(Int(messagesCap)) latched=\(overflowLatched)")
                proxy.scrollToTop()
                return
            }
            proxy.scrollToEnd(animated: animated)
        }
    }

    @ViewBuilder
    private var fadeMask: some View {
        if overflows {
            // The bottom fades out behind the composer, so a message is never
            // cut off by the column's edge. Open, the fade ends on the
            // composer's top; folded, it is longer and ends on the capsule's
            // bottom edge.
            TuckFadeMask(tuck: tuck,
                         topFade: inWindow ? Self.windowTopInset - 8 : Self.scrollEdgeFade,
                         open: (lift: tuckGain, fade: Self.composerOverlap),
                         folded: (lift: Self.composerOverlap - Self.tuckedHeight,
                                  fade: Self.foldedFade))
        } else {
            Color.black
        }
    }

    // MARK: - Note feedback

    /// What a line sent to Notes or Reminders did, as a message from Notchi.
    private var noteFeedback: String? {
        if let error = model.noteError { return error }
        if let cue = model.lastSavedNote { return cue }
        if model.noteSaving { return L("input.saving") }
        return nil
    }

    private func feedbackBubble(_ text: String) -> some View {
        AnswerCard {
            Text(text)
                .sfFont(Self.answerFont)
                .foregroundStyle(model.noteError != nil ? Tokens.text1 : Tokens.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Composer

    /// The island's prompt and bottom row, in the floating card's glass.
    ///
    /// The pin holds the CARD open, not this row: a pinned answer keeps the
    /// bottom row hover-only like every other state, so pinning doesn't grow
    /// the composer by a row height.
    private var composer: some View {
        let radius = Self.composerRadius(composerHeight)
        let shape = NotchShape(bottomRadius: radius, topCornerRadius: radius)
        // The window has the room to keep the bottom row (model, attach)
        // in view, as a chat app's field keeps its buttons.
        return NotchBody(model: model, composerOnly: true, showsBottomRow: true,
                         composerHasMore: !inWindow)
            .clipShape(shape)
            .contentShape(shape)
            .contextMenu { chatMenu }
            .frame(width: composerWidth)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                composerHeight = $0
            }
            .modifier(TuckingComposer(tuck: tuck, width: composerWidth, height: composerHeight,
                                      label: (model.threadIsAgentRun ? nil : model.followUpSuggestion)
                                          ?? L("composer.continue"),
                                      reduceMotion: reduceMotion,
                                      inWindow: inWindow,
                                      showsJump: overflows && !followsEnd && !showsCopies,
                                      jump: { jumpToLatest() }))
    }

    /// Folded, how far up from the capsule's bottom the messages fade out.
    static let foldedFade: CGFloat = 64

    /// The composer's corners: match the desktop chat bubbles above it — a full
    /// capsule on one line, growing up to `ChatBubbleChrome.glassCardRadius`
    /// (26pt) once the prompt wraps taller.
    static func composerRadius(_ height: CGFloat) -> CGFloat {
        ChatBubbleChrome.glassRadius(forHeight: height)
    }

    /// The folded composer's text size: one step under the messages'.
    static let tuckedFont: CGFloat = Tokens.TypeSize.stepDown(answerFont)

    /// The folded composer's height.
    static let tuckedHeight: CGFloat = 32

    /// Attaches background-task link turns directly following an assistant
    /// message onto that message's bubble so they don't float bare over the
    /// desktop in menu mode. Also skips non-drawn turns (such as unstarted
    /// queued assistant slots) and flags consecutive user bubbles for tight spacing.
    static func groupTaskLinks(
        in slice: ArraySlice<NotchModel.Turn>
    ) -> (ids: [UUID], attached: [UUID: [AttachedTaskLink]], tightTop: Set<UUID>) {
        var ids: [UUID] = []
        ids.reserveCapacity(slice.count)
        var attached: [UUID: [AttachedTaskLink]] = [:]
        var tightTop: Set<UUID> = []
        var lastHostID: UUID? = nil
        var previousWasUser = false
        for turn in slice {
            guard turn.isDrawn else { continue }
            if let target = turn.threadLink, !turn.threadReport {
                if let host = lastHostID {
                    attached[host, default: []].append(
                        AttachedTaskLink(id: turn.id, target: target, title: turn.text)
                    )
                    continue
                }
                ids.append(turn.id)
                previousWasUser = false
            } else {
                ids.append(turn.id)
                let isUser = turn.role == "user" && turn.example == nil && !turn.licenseCard && turn.settingsCard == nil && turn.media == nil
                if isUser && previousWasUser { tightTop.insert(turn.id) }
                previousWasUser = isUser
                lastHostID = (turn.role != "user" && turn.example == nil && !turn.licenseCard && turn.settingsCard == nil && turn.media == nil)
                    ? turn.id : nil
            }
        }
        return (ids, attached, tightTop)
    }

    /// The composer may fold: the list overflows and the box holds nothing of
    /// the reader's.
    private var tuckAllowed: Bool {
        // The Notchi window has the room for its composer: it never folds.
        !inWindow && overflows && !showsCopies
            && model.text.isEmpty && model.askComposeImages.isEmpty
            && model.activeReplyQuote == nil && model.activeEditOriginal == nil
            && !bottomRowMenuOpen
    }


    /// A menu opened from the bottom row is up. The pointer has left the
    /// composer for the menu, and the row (the menu's anchor) has to stay.
    private var bottomRowMenuOpen: Bool {
        model.showModelPicker || model.showAskModelPicker || model.showAgentPicker
            || model.showAgentFolderPicker || model.showLoopIntervalPicker
            || model.isAttachMenuOpen || model.isFolderPickerOpen || model.isScreenCaptureOpen
    }
}

// MARK: - Menu

extension MenuBarChat {
    /// Right-click on the chat (between the messages, or on the composer's
    /// edge): what the island's header and its ⋯ cluster hold, which this card
    /// draws no chrome for.
    @ViewBuilder
    var chatMenu: some View {
        Button(L("shortcuts.newChat")) {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { model.newChat() }
        }
        .disabled(model.turns.isEmpty)
        Button(Self.bare(L("menuBar.history"))) { model.showHistory = true }
        if !model.turns.isEmpty {
            Button(Self.bare(L(model.isAnswerPinned ? "result.unpin" : "result.pin"))) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.toggleAnswerPin()
                }
            }
            if NotchModel.popOutEnabled, !inWindow {
                Button(Self.bare(L("detached.open"))) { model.openDetachedWindow() }
            }
        }
        Divider()
        Button(Self.bare(L("menuBar.settings"))) { model.openSettings() }
        Button(L("menuBar.whatsNew")) { model.showWhatsNew = true }
    }

    /// `chatMenu` for the liquid-glass context menu. The composer keeps the
    /// native `chatMenu`: a right-click catcher over it would take the text
    /// field's own Cut / Copy / Paste menu away.
    var chatMenuEntries: [LGDropdownEntry] {
        var list: [LGDropdownEntry] = [
            .item(title: L("shortcuts.newChat"), disabled: model.turns.isEmpty) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { model.newChat() }
            },
            .item(title: Self.bare(L("menuBar.history"))) { model.showHistory = true },
        ]
        if !model.turns.isEmpty {
            list.append(.item(title: Self.bare(L(model.isAnswerPinned ? "result.unpin" : "result.pin"))) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.toggleAnswerPin()
                }
            })
            if NotchModel.popOutEnabled, !inWindow {
                list.append(.item(title: Self.bare(L("detached.open"))) { model.openDetachedWindow() })
            }
        }
        list.append(.separator())
        list.append(.item(title: Self.bare(L("menuBar.settings"))) { model.openSettings() })
        list.append(.item(title: L("menuBar.whatsNew")) { model.showWhatsNew = true })
        return list
    }

    /// A menu title without its trailing "…" or "(⌘P)" shortcut note.
    static func bare(_ title: String) -> String {
        var base = title
        for (open, close) in [("(", ")"), ("（", "）")] where base.hasSuffix(close) {
            if let i = base.range(of: open, options: .backwards) {
                base = String(base[..<i.lowerBound])
            }
        }
        base = base.trimmingCharacters(in: .whitespaces)
        if base.hasSuffix("…") { base.removeLast() }
        return base
    }
}

// MARK: - Pieces

/// A freshly sent line moving from the composer into its slot at the bottom of
/// the messages, as one motion. It starts where the line was typed: the bubble
/// is laid over the composer with its text on the composer's text (same font,
/// same inset within 2pt), its glass clear. While it rises to its slot the
/// glass fades in around the text and the plain copy of the text fades out,
/// so the line the user typed is what becomes the bubble.
/// A sub-thread's messages, drawn by the thread's own rows (`ChatRow`). The
/// card's side page and the Notchi window's Threads column both show it.
struct SubThreadMessages: View {
    @ObservedObject var model: NotchModel
    let id: UUID

    var body: some View {
        let subTurns = model.subThreadConversation(for: id).filter(\.isDrawn)
        if subTurns.isEmpty {
            VStack(spacing: 0) {
                Text(L("subThread.empty"))
                    .sfFont(Tokens.TypeSize.label)
                    .foregroundStyle(Tokens.text4)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                Spacer(minLength: 0)
            }
        } else {
            let grouped = MenuBarChat.groupTaskLinks(in: subTurns[...])
            let byID = Dictionary(subTurns.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let index = Dictionary(subTurns.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, b in b })
            NotchScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(grouped.ids, id: \.self) { id in
                        if let turn = byID[id], let i = index[id] {
                            ChatRow(turn: turn, model: model,
                                    isLast: i == subTurns.count - 1,
                                    question: subTurns.question(at: i),
                                    recentCards: subTurns.recentCards(at: i),
                                    timestamp: subTurns.timestamp(at: i),
                                    onScreen: false,
                                    live: nil, streamingNow: false, askFailed: false,
                                    editable: false, quotable: false,
                                    attachedTaskLinks: grouped.attached[id] ?? [],
                                    tightTop: grouped.tightTop.contains(id),
                                    threadBusy: model.isStreaming || model.threadIsAgentRun)
                                .equatable()
                        }
                    }
                }
                .padding(.bottom, 12)
            }
            // The gaps between bubbles take the wheel, as in `messages`.
            .background(Color.black.opacity(0.001))
        }
    }
}

/// Non-Equatable reference box for the current turn lookup tables so SwiftUI's
/// AttributeGraph compares closure captures by reference instead of running
/// `Dictionary<UUID, Turn>.==` across every turn on each render.
private final class TurnTableLookup {
    let thread: [NotchModel.Turn]
    let byID: [UUID: NotchModel.Turn]
    let index: [UUID: Int]

    init(thread: [NotchModel.Turn], turns: [NotchModel.Turn]) {
        self.thread = thread
        self.byID = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.index = Dictionary(thread.enumerated().map { ($1.id, $0) },
                                uniquingKeysWith: { _, b in b })
    }
}

private struct FlyingUserBubbleOverlay: View {
    let message: MessageArrivalPacer.FlyingUserMessage
    let composerHeight: CGFloat
    /// The messages under its slot, with their gaps: Notchi's wait bubble,
    /// which comes in while the line is still rising. A change moves the
    /// landing point, and the motion carries on to it without a stop.
    var below: CGFloat = 0
    /// The chat column's width.
    var width: CGFloat = NotchMetrics.chatWidth
    /// Room under the composer, to the column's bottom edge.
    var bottomInset: CGFloat = 0
    /// The line lands on the trailing side (`ownMessagesTrailing`): it also
    /// glides across from where it was typed.
    var trailing = false
    @State private var height: CGFloat = 0
    @State private var bubbleWidth: CGFloat = 0
    /// The composer's height at launch, held fixed for the start box so
    /// clearing a multiline draft doesn't snap the origin mid-flight.
    @State private var startComposerHeight: CGFloat? = nil
    /// The grow's spring, 0 at the composer, 1 at the line's place.
    @State private var p: Double = 0
    /// The bubble itself: the row it sits in runs the column's width.
    @State private var bubble: CGSize = .zero

    /// Where the glass ends: the bubble, at its side of the row.
    private var card: CGRect {
        CGRect(x: trailing ? bubbleWidth - bubble.width : 0, y: 0,
               width: bubble.width, height: bubble.height)
    }

    /// The list making room, on the grow's curve (`MessageArrivalPacer.userFlyInSpring`).
    static let flight: Animation = MessageArrivalPacer.userFlyInSpring

    /// The composer, in the bubble's own coordinates: the bubble grows out of
    /// it the way a select's menu grows out of its chip (`LGGrow`).
    private var composer: CGRect {
        CGRect(x: 0, y: height + 10 + below, width: bubbleWidth, height: startComposerHeight ?? composerHeight)
    }

    var body: some View {
        UserQuestionBubble(
            text: message.text,
            baseFont: MenuBarChat.baseFont,
            isAgent: message.isAgent,
            savedOnly: message.savedOnly,
            glassOpacity: 0,
            onBubbleSize: { bubble = $0 }
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: {
            height = $0.height
            bubbleWidth = $0.width
        }
        .modifier(GrowingGlass(p: p, start: composer, card: card,
                               tint: message.isAgent ? Tokens.agentTint : NotchModel.Panel.chat.intentTint))
        // Not drawn until measured: the composer's place depends on the height.
        .opacity(height > 0 ? 1 : 0)
        .frame(width: width, alignment: trailing ? .trailing : .leading)
        .offset(y: -(composerHeight + 10 + below) - bottomInset)
        .animation(Self.flight, value: below)
        .animation(Self.flight, value: composerHeight)
        .onChange(of: height > 0) { _, measured in
            guard measured, p == 0 else { return }
            startComposerHeight = composerHeight
            let pace = LGGrow.pace(forHeight: height)
            MessageArrivalPacer.shared.extendFlyingHandoff(id: message.id,
                                                           delay: LGGrow.openDuration * pace + 0.05)
            LGFrameWait.after(frames: 2) {
                withAnimation(.lgGrow(.raw, pace: pace)) { p = 1 }
            }
        }
    }
}

/// The sent line's glass growing out of the composer (`LGGrow`): the glass
/// is the growing shape itself, from the composer's box to the bubble's; the
/// text, already in its place, comes in from 40% to 90% of the way, as a
/// select menu's rows do.
private struct GrowingGlass: ViewModifier, Animatable {
    var p: Double
    var start: CGRect
    var card: CGRect
    var tint: Color

    var animatableData: Double {
        get { p }
        set { p = newValue }
    }

    func body(content: Content) -> some View {
        content
            .opacity(LGGrow.content(p))
            .background(alignment: .topLeading) {
                if card.width > 0 {
                    let (r, cr) = LGGrowShape.shape(p: p, start: start, in: card)
                    SmokedGlassDrawing(radius: cr, tint: tint)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// One message. Equatable on what it draws, so a model update elsewhere (the
/// pointer entering, a clipboard read) does not rebuild every answer's text,
/// which is what stalled the first frame of a scroll. Its closures reach the
/// model by reference and need no comparing.
private struct ChatRow: View, Equatable {
    let turn: NotchModel.Turn
    let model: NotchModel
    /// The thread's last message.
    let isLast: Bool
    /// The user's words this answer replies to, and the link cards shown just
    /// before it (`AssistantTurnView.question`, `.recentCards`).
    let question: String
    let recentCards: Set<String>
    let timestamp: Date?
    let onScreen: Bool
    /// The round's wait state, for the answer still streaming only.
    let live: ChatLiveStatus?
    /// For the last message: an answer is streaming, or the round failed.
    let streamingNow: Bool
    let askFailed: Bool
    /// The welcome guide's example card still holds back its answer, or its
    /// link card (`NotchModel.welcomeHeldAnswers`, `.welcomeHeldLinks`).
    var holdsAnswer = false
    var holdsLink = false
    /// The thread is the one on screen (`model.turns`), not the main thread's
    /// peek or the copy thread: Reply, Edit and Delete act on it, as in the
    /// notch.
    var editable = false
    /// Quote works on the main thread's peek too: the prompt continues it.
    var quotable = false
    /// The thread this row belongs to — live on-screen thread or main thread
    /// peek — so reactions and delete work even before `model.turns` is loaded.
    var threadID: UUID? = nil
    /// Background-task links attached to this assistant message's bubble.
    var attachedTaskLinks: [AttachedTaskLink] = []
    /// True when this user bubble immediately follows another visible user bubble.
    var tightTop = false
    /// The thread is streaming or is an agent run's record. Reactions, Edit
    /// and Delete are off then. Part of `==` so a row drawn while an answer
    /// streamed is drawn again when it ends; `model` is not observed here.
    var threadBusy = false
    /// The user's own messages stand on the trailing side (the window).
    @Environment(\.ownMessagesTrailing) private var ownTrailing

    static func == (a: ChatRow, b: ChatRow) -> Bool {
        a.turn == b.turn && a.onScreen == b.onScreen && a.live == b.live
            && a.editable == b.editable && a.quotable == b.quotable
            && a.threadID == b.threadID
            && a.holdsAnswer == b.holdsAnswer && a.holdsLink == b.holdsLink
            && a.streamingNow == b.streamingNow && a.askFailed == b.askFailed
            && a.isLast == b.isLast && a.question == b.question
            && a.recentCards == b.recentCards && a.timestamp == b.timestamp
            && a.attachedTaskLinks == b.attachedTaskLinks
            && a.tightTop == b.tightTop
            && a.threadBusy == b.threadBusy
    }

    var body: some View {
        let _ = RenderCounter.tick("ChatRow.body")
        content
    }

    @ViewBuilder
    private var content: some View {
        if let target = turn.threadLink, !turn.threadReport {
            TaskLinkLine(model: model, target: target, title: turn.text)
        } else if let example = turn.example {
            WelcomeExampleCard(example: example, showsAnswer: !holdsAnswer, showsLink: !holdsLink)
        } else if turn.licenseCard {
            WelcomeLicenseCard(model: model)
        } else if let settingsCard = turn.settingsCard {
            WelcomeSettingsLinkCard(model: model, card: settingsCard)
        } else if let media = turn.media {
            WelcomeMediaCard(media: media)
        } else if turn.role == "user" {
            VStack(alignment: ownTrailing ? .trailing : .leading, spacing: 5) {
                if !turn.imageFiles.isEmpty {
                    SavedTurnImages(files: turn.imageFiles, menu: { url in
                        QuestionTurnMenu.entries(onReply: onReply, onDelete: onDelete,
                                                 reactions: turn.messageReactions, onToggleReaction: ReactionChips.whole(onReact, turn),
                                                 image: url, messageText: turn.displayText,
                                                 sentAt: timestamp)
                    }, quickReactions: turn.messageReactions, onQuickReact: ReactionChips.whole(onReact, turn))
                } else if turn.usedClipboard {
                    // The notch's line over a question asked with the clipboard.
                    Text(L("result.basedOnCopied"))
                        .sfFont(Tokens.TypeSize.meta)
                        .tracking(0.2)
                        .foregroundStyle(Tokens.text4)
                        .padding(.leading, 12)
                }
                UserQuestionBubble(text: turn.displayText, baseFont: MenuBarChat.baseFont,
                                   isAgent: turn.isAgent,
                                   fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu,
                                   savedOnly: turn.savedOnly,
                                   sentAt: timestamp, showsChannelChip: false,
                                   reactions: turn.messageReactions, onQuickReact: ReactionChips.whole(onReact, turn))
                    .liquidGlassContextMenu(
                        entries: { QuestionTurnMenu.entries(onReply: onReply, onEdit: onEdit, onDelete: onDelete,
                                                            reactions: turn.messageReactions, onToggleReaction: ReactionChips.whole(onReact, turn),
                                                            sentAt: timestamp) },
                        fallback: { QuestionTurnMenu(onReply: onReply, onEdit: onEdit, onDelete: onDelete, sentAt: timestamp) }
                    )
                // The channel mark and the reactions share one line.
                if MessageChannelChip.shows(fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu)
                    || !turn.notchiMessageReactions.isEmpty || !turn.messageReactions.isEmpty {
                    HStack(spacing: 6) {
                        MessageChannelChip(fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu)
                        if !turn.notchiMessageReactions.isEmpty || !turn.messageReactions.isEmpty {
                            ReactionChips(reactions: turn.messageReactions, modelReactions: turn.notchiMessageReactions,
                                          userTint: ReactionChips.userTint(isAgent: turn.isAgent), toggle: ReactionChips.whole(onReact, turn))
                                .transition(ReactionChips.appear)
                        }
                    }
                    .padding(.top, ReactionChips.gap - 5)
                }
            }
            .animation(ReactionChips.spring, value: turn.userReactions)
            .animation(ReactionChips.spring, value: turn.reaction)
            .animation(ReactionChips.spring, value: turn.modelReactions)
            .frame(maxWidth: .infinity, alignment: ownTrailing ? .trailing : .leading)
            .padding(.top, tightTop ? -2 : 0)
        } else {
            assistantRow
        }
    }

    /// Right-click on a message, as in the notch (`NotchBody.turnView`).
    private var onReply: (() -> Void)? {
        editable ? { model.beginReply(to: turn) } : nil
    }
    private var onEdit: (() -> Void)? {
        editable && model.canEdit(turn) ? { model.beginEdit(of: turn) } : nil
    }
    private var onReact: ReactionToggle? {
        guard let targetID = threadID, !turn.streaming else { return nil }
        return { emoji, segment, excerpt in
            model.toggleUserReaction(emoji, segment: segment, excerpt: excerpt, turnID: turn.id, threadID: targetID)
        }
    }
    /// Read off the thread this card shows. `model.isStreaming` and
    /// `model.threadIsAgentRun` describe the notch's on-screen conversation,
    /// which can be another thread: a round running there, or an agent turn
    /// anywhere in it, took Delete off every message here.
    private var onDelete: (() -> Void)? {
        guard let targetID = threadID, model.canDeleteTurns(in: targetID) else { return nil }
        let thread = model.turnsOfThread(targetID)
        // An agent run's record is rebuilt from its exchanges (`NotchBody.turnView`).
        guard !thread.contains(where: { $0.streaming || $0.isAgent }) else { return nil }
        return {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                model.deleteTurn(turn.id, threadID: targetID)
            }
        }
    }

    private var assistantRow: some View {
        let subReportTarget = turn.threadReport ? turn.threadLink : nil
        let subReportTitle = subReportTarget.flatMap { model.subThreadTitle(for: $0) }
        let pending = turn.streaming ? (turn.pendingQuestion ?? model.pendingQuestion(for: turn.id)) : nil
        // A chat answer is held back while it streams: the bubble keeps the
        // wait line until the whole answer is in, then shows it at its full
        // height in one motion (`AssistantTurnView.reveal`). Words arriving a few at a time
        // regrew the bubble and pushed the thread on every chunk. An agent
        // run's work trail, and an answer paused on a question to the user,
        // still show as they come.
        let holdsText = AssistantTurnView.holdsText(streaming: turn.streaming, isAgent: turn.isAgent,
                                                    pendingQuestion: pending)
        return LiveText(live: turn.streaming && !holdsText ? model.liveAnswer : .inert,
                        id: turn.id, fallback: holdsText ? "" : turn.displayText) { text in
            assistantTurn(text, pending: pending, subReportTarget: subReportTarget, subReportTitle: subReportTitle)
        }
    }

    /// This message as an AppKit row (`NativeMessageRow`): a settled answer
    /// that is one bubble of text, or a plain question. Nil for every other
    /// message, which the SwiftUI row draws.
    func nativeRow() -> NativeMessageRow.Content? {
        guard turn.threadLink == nil || turn.threadReport, turn.example == nil, !turn.licenseCard,
              turn.settingsCard == nil, turn.media == nil,
              !turn.streaming, !streamingNow, !askFailed, live == nil, !holdsAnswer, !holdsLink
        else { return nil }
        if turn.role == "user" {
            guard turn.imageFiles.isEmpty, !turn.usedClipboard,
                  !MessageChannelChip.shows(fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu),
                  turn.notchiMessageReactions.isEmpty, turn.messageReactions.isEmpty else { return nil }
            let bubble = UserQuestionBubble(text: turn.displayText, baseFont: MenuBarChat.baseFont,
                                            isAgent: turn.isAgent,
                                            fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu,
                                            savedOnly: turn.savedOnly,
                                            sentAt: timestamp, showsChannelChip: false)
            guard let look = bubble.nativeLook else { return nil }
            // The menu's actions are read when it opens.
            let row = self
            return .init(id: turn.id,
                         kind: .question(text: look.text, radius: look.radius, tint: look.tint),
                         font: look.font, color: Tokens.text2, sentAt: timestamp, tightTop: tightTop,
                         menu: {
                             QuestionTurnMenu.entries(onReply: row.onReply, onEdit: row.onEdit, onDelete: row.onDelete,
                                                      reactions: row.turn.messageReactions,
                                                      onToggleReaction: ReactionChips.whole(row.onReact, row.turn),
                                                      sentAt: row.timestamp)
                         },
                         reactions: turn.messageReactions,
                         onQuickReact: ReactionChips.whole(row.onReact, row.turn))
        }
        guard turn.role == "assistant" else { return nil }
        let subReportTarget = turn.threadReport ? turn.threadLink : nil
        let subReportTitle = subReportTarget.flatMap { model.subThreadTitle(for: $0) }
        let view = assistantTurn(turn.displayText, pending: nil, subReportTarget: subReportTarget,
                                 subReportTitle: subReportTitle, withActions: false)
        guard let blocks = view.nativeBlocks else { return nil }
        let row = self
        let excerpt = view.nativeSource
        return .init(id: turn.id,
                     kind: .answer(blocks: blocks, source: excerpt),
                     font: view.nativeFont, color: view.nativeColor, sentAt: timestamp, tightTop: false,
                     menu: {
                         row.assistantTurn(row.turn.displayText, pending: nil, subReportTarget: subReportTarget,
                                           subReportTitle: subReportTitle).nativeMenuEntries()
                     },
                     reactions: [],
                     onQuickReact: row.onReact.map { react in { emoji in react(emoji, "lead", excerpt) } })
    }

    /// The answer view for `text`: drawn by the row, and asked by
    /// `nativeRow` whether it is plain text and for its menu.
    /// `withActions` false leaves out the menu's actions (Reply, Quote,
    /// Delete, reactions): `onDelete` reads the whole thread, and the native
    /// row only asks the view what it draws until its menu opens.
    private func assistantTurn(_ text: String, pending: NotchModel.PendingUserQuestion?,
                               subReportTarget: UUID?, subReportTitle: String?,
                               withActions: Bool = true) -> AssistantTurnView {
        return AssistantTurnView(
            text: text,
            streaming: turn.streaming,
            activity: turn.streaming ? (turn.toolActivity ?? live?.activity) : nil,
            orbState: turn.streaming
                ? (turn.thinkingOrbState ?? live?.orb ?? .composing) : .composing,
            thinkingWord: turn.thinkingWord ?? live?.word ?? "",
            thinkingSince: turn.streaming
                ? (turn.thinkingStartedAt ?? live?.since) : nil,
            sources: turn.sources,
            baseFont: MenuBarChat.baseFont,
            isAgent: turn.isAgent,
            completedAt: turn.isAgent && isLast && editable ? model.currentThreadCompletedAt : nil,
            showsFooterMetadata: !turn.isAgent,
            onInAppCopy: { model.rebaselineClipboardAfterInAppWrite() },
            onReply: withActions ? onReply : nil,
            onQuote: withActions && quotable ? { quote in model.beginReply(quote: quote) } : nil,
            onDelete: withActions ? onDelete : nil,
            userReactions: turn.userReactions,
            modelReactions: turn.modelReactions,
            replyQuote: turn.replyQuote,
            onToggleReaction: withActions ? onReact : nil,
            regenModel: turn.regenModel,
            answerModel: turn.answerModel,
            agentTrail: turn.isAgent
                ? (turn.agentLog?.droppingTrailingAnswer(text) ?? []) : [],
            pendingQuestion: pending,
            onChooseOption: { questionID, option in
                model.chooseUserOption(option, questionID: questionID)
            },
            onContinue: onScreen && turn.interrupted && isLast && !streamingNow
                ? { model.continueAnswer(turnID: turn.id) } : nil,
            question: question,
            sharedLinks: turn.sharedLinks,
            recentCards: recentCards,
            captures: turn.captures,
            usedCloudMachine: turn.usedCloudMachine,
            folders: turn.folders,
            subThreadTitle: subReportTitle,
            onOpenSubThread: subReportTarget.map { target in { model.openSubThread(target) } },
            onOpenCapture: { model.openTurnCapture($0) },
            onUndoCapture: { model.undoTurnCapture($0) },
            mailSetupAction: NotchModel.isMailIntroTurn(turn) ? { model.openMailSettings() } : nil,
            turnID: turn.id,
            sentAt: timestamp,
            attachedTaskLinks: attachedTaskLinks,
            taskLinkRow: attachedTaskLinks.isEmpty ? nil : { link in
                AnyView(TaskLinkLine(model: model, target: link.target, title: link.title, inBubble: true))
            },
            lastProgressAt: turn.streaming ? (turn.lastProgressAt ?? turn.thinkingStartedAt ?? live?.since) : nil,
            waitingOnBackgroundJob: turn.streaming && BackgroundJobs.shared.isWaiting,
            onStopStalled: turn.streaming && editable ? { model.stopAnswer(answerID: turn.id) } : nil)
    }
}

/// The chat unfolding down out of the menu bar icon: it grows down from its
/// top edge while it drops into place and fades in. The spring overshoots, so
/// the card stretches past its height and springs back. Reduce Motion fades
/// instead.
///
/// The motion runs on the window's content layer, in the render server. As a
/// SwiftUI scale on the card it was laid out and drawn again on the main
/// thread for every frame, each bubble's glass included, at 80 to 100 ms a
/// frame on a long thread. SwiftUI now draws the card once, at rest.
final class CardFold {
    /// A view with the card's frame (`CardFoldAnchor`).
    weak var anchor: NSView?
    /// A fold back into the icon is running or held.
    private(set) var isFolding = false

    private static let key = "menuBarChat.fold"
    /// Underdamped, so the card overshoots its rest size and settles back.
    private static let response: Double = 0.5
    private static let dampingFraction: Double = 0.6
    private static let frame: Double = 1.0 / 120

    /// Unfold to rest: from folded, or with `fromCurrent` from wherever a fold
    /// under way has got to.
    func unfold(fromCurrent: Bool, reduceMotion: Bool) {
        guard let layer else { return }
        isFolding = false
        let start = fromCurrent ? currentProgress(of: layer) : 0
        guard start < 1 else { return }
        let omega = 2 * Double.pi / Self.response
        let zeta = Self.dampingFraction
        let damped = omega * (1 - zeta * zeta).squareRoot()
        // Until the spring is within a thousandth of rest.
        let duration = log(1000) / (zeta * omega)
        var samples: [CGFloat] = []
        var t = 0.0
        while t < duration {
            let spring = 1 - exp(-zeta * omega * t)
                * (cos(damped * t) + zeta * omega / damped * sin(damped * t))
            samples.append(start + (1 - start) * CGFloat(spring))
            t += Self.frame
        }
        samples.append(1)
        run(samples, duration: duration, on: layer, holds: false, reduceMotion: reduceMotion)
    }

    /// Fold back up into the icon, easing in, and stay folded until `reset`.
    func fold(duration: Double, reduceMotion: Bool) {
        guard let layer else { return }
        isFolding = true
        let start = currentProgress(of: layer)
        let ease = CAMediaTimingFunction(name: .easeIn)
        var c1: [Float] = [0, 0], c2: [Float] = [0, 0]
        ease.getControlPoint(at: 1, values: &c1)
        ease.getControlPoint(at: 2, values: &c2)
        let count = max(2, Int(duration / Self.frame))
        let samples = (0...count).map { i -> CGFloat in
            let eased = Self.bezier(Double(i) / Double(count),
                                    Double(c1[0]), Double(c1[1]), Double(c2[0]), Double(c2[1]))
            return start * CGFloat(1 - eased)
        }
        run(samples, duration: duration, on: layer, holds: true, reduceMotion: reduceMotion)
    }

    /// Drop a held fold: the card is closed and SwiftUI no longer draws it.
    func reset() {
        isFolding = false
        layer?.removeAnimation(forKey: Self.key)
    }

    /// Keep the card folded and clear until `unfold` replaces this.
    func holdFolded() {
        guard let layer else { return }
        run([0, 0], duration: 1, on: layer, holds: true, reduceMotion: false)
    }

    private var layer: CALayer? { anchor?.window?.contentView?.layer }

    private func currentProgress(of layer: CALayer) -> CGFloat {
        guard layer.animation(forKey: Self.key) != nil,
              let shown = layer.presentation() else { return 1 }
        // Opacity is `min(1, 1.6 p)`, so it gives p below 0.625; the y scale,
        // `0.55 + 0.45 p`, gives it above (and under Reduce Motion is 1).
        let opacity = CGFloat(shown.opacity)
        if opacity < 1 { return opacity / 1.6 }
        return min(1, max(0.625, (shown.transform.m22 - 0.55) / 0.45))
    }

    private func run(_ samples: [CGFloat], duration: Double, on layer: CALayer,
                     holds: Bool, reduceMotion: Bool) {
        guard let anchor, let content = anchor.window?.contentView else { return }
        // The card's top centre, which the scale holds still, and the layer's
        // own centre, which the layer's transform is taken about.
        let top = NSPoint(x: anchor.bounds.midX,
                          y: anchor.isFlipped ? anchor.bounds.minY : anchor.bounds.maxY)
        let pivot = content.convert(top, from: anchor)
        let centre = CGPoint(x: layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x,
                             y: layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y)
        // The layer's transform has y up from the bottom edge, whichever way
        // the view's own coordinates run.
        let pivotY = content.isFlipped ? layer.bounds.height - pivot.y : pivot.y
        let up: CGFloat = 1
        let transforms = samples.map { raw -> CATransform3D in
            let p = max(0, raw)
            guard !reduceMotion else { return CATransform3DIdentity }
            let dx = pivot.x - centre.x, dy = pivotY - centre.y
            let affine = CGAffineTransform(translationX: -dx, y: -dy)
                .concatenating(CGAffineTransform(scaleX: 0.92 + 0.08 * p, y: 0.55 + 0.45 * p))
                .concatenating(CGAffineTransform(translationX: dx, y: dy + up * 30 * (1 - p)))
            return CATransform3DMakeAffineTransform(affine)
        }
        let scale = CAKeyframeAnimation(keyPath: "transform")
        scale.values = transforms.map { NSValue(caTransform3D: $0) }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = samples.map { Float(min(1, max(0, $0) * 1.6)) }
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = duration
        if holds {
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
        }
        layer.add(group, forKey: Self.key)
    }

    /// y of the cubic Bézier through (0,0), (x1,y1), (x2,y2), (1,1) at `x`.
    private static func bezier(_ x: Double, _ x1: Double, _ y1: Double,
                               _ x2: Double, _ y2: Double) -> Double {
        func at(_ t: Double, _ a: Double, _ b: Double) -> Double {
            3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t
        }
        var low = 0.0, high = 1.0
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if at(mid, x1, x2) < x { low = mid } else { high = mid }
        }
        return at((low + high) / 2, y1, y2)
    }
}

/// Gives `CardFold` a view with the card's frame, to find the card's window
/// and its top centre by.
private struct CardFoldAnchor: NSViewRepresentable {
    let fold: CardFold

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        fold.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        fold.anchor = view
    }
}

/// An answer's text: the live store's while it streams, else the turn's own.
private struct LiveText<Content: View>: View {
    @ObservedObject var live: LiveAnswerText
    let id: UUID
    let fallback: String
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        content(live.id == id ? live.text : fallback)
    }
}

/// The messages open at their end, and while the reader is at the end every
/// size change (an answer streaming, a tool's results, a settled answer's
/// layout) keeps the bottom in place. Once the reader scrolls up, size changes
/// keep the top in place instead, so a scroll up is not pushed back. macOS 14
/// has no per-role anchor.
/// The menu bar chat's message scroll view, for `ChatHeightPull`.
@MainActor
final class MessagesScrollRef {
    weak var view: NSScrollView? {
        didSet {
            guard view !== oldValue else { return }
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
            if let docFrameObserver { NotificationCenter.default.removeObserver(docFrameObserver) }
            if let clipBoundsObserver { NotificationCenter.default.removeObserver(clipBoundsObserver) }
            frameObserver = nil
            docFrameObserver = nil
            clipBoundsObserver = nil
            cancelArrivalSpring()
            guard let view else { return }
            view.postsFrameChangedNotifications = true
            // In the layout pass that resizes the scroll view, before it
            // draws: the list never shows a frame away from its end.
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: view, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.pinsTop { self.holdTop(in: view) }
                    else if self.holdsEnd { self.scrollToEnd() }
                }
            }
            let clip = view.contentView
            clip.postsBoundsChangedNotifications = true
            lastRestingClipY = clip.bounds.minY
            clipBoundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.pinsTop {
                        guard !self.isApplyingSpringBounds else { return }
                        self.holdTop(in: view)
                        return
                    }
                    if self.isAnimatingArrival {
                        // Prevent SwiftUI's `defaultScrollAnchor(.bottom, for: .sizeChanges)`
                        // from snapping the clip origin to the bottom for 1 frame mid-spring.
                        guard !self.isApplyingSpringBounds else { return }
                        let expected = CGFloat(self.arrivalExpectedY)
                        if abs(clip.bounds.minY - expected) > 0.5 {
                            self.applyClipY(expected, in: view)
                        }
                        return
                    }
                    // Track the idle/user scroll position only when no fresh arrival
                    // is in the middle of laying out, so `defaultScrollAnchor` cannot
                    // overwrite `lastRestingClipY` before `documentFrameChanged` runs.
                    if !self.hasPendingArrival {
                        self.lastRestingClipY = clip.bounds.minY
                    }
                }
            }
            if let doc = view.documentView {
                doc.postsFrameChangedNotifications = true
                lastDocHeight = doc.frame.height
                // Runs synchronously in the exact AppKit layout pass that grows
                // `documentView.frame.height` when a new bubble arrives, so we
                // animate `NSClipView.bounds.origin.y` directly at 120Hz with a
                // real Spring (Telegram `TableAnimationInterface` pattern).
                docFrameObserver = NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: doc, queue: nil
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.documentFrameChanged()
                    }
                }
            }
        }
    }
    var canAnimateArrival: () -> Bool = { true }
    /// A held answer is being shown whole (`MenuBarChat.revealInProgress`):
    /// its growth glides the clip to the end however tall it is.
    var isRevealing: () -> Bool = { false }
    private var frameObserver: NSObjectProtocol?
    private var docFrameObserver: NSObjectProtocol?
    private var clipBoundsObserver: NSObjectProtocol?
    private var release: DispatchWorkItem?
    private var lastDocHeight: CGFloat = 0
    private var lastRestingClipY: CGFloat = 0
    private var pushArmedUntil: Date = .distantPast
    private var lastConsumedArrivalToken: Int = 0
    private var arrivalTicker: ThreadPullDisplayLink?
    private var arrivalGeneration = 0
    private var arrivalFromY: Double = 0
    private var arrivalToY: Double = 0
    private var arrivalVelocity: Double = 0
    private var arrivalStartTime: CFTimeInterval = 0
    private var arrivalExpectedY: Double = 0
    private var arrivalLastY: Double = 0
    private var arrivalDuration: TimeInterval = 0
    private var arrivalSpring = Spring(duration: 0.5, bounce: 0)
    /// The clip view's glide to the new end. No bounce: the list stops at
    /// its end without passing it. The same durations as the bubbles' own
    /// springs (`MessageArrivalPacer`, `AssistantTurnView.reveal`), so the
    /// list and the bubble move together.
    static let revealSpring = Spring(duration: 0.55, bounce: 0)
    /// A new message's glide: the send or receive curve and duration
    /// (`MessageArrivalPacer`), the same the bubble moves on. Nil: the
    /// reveal spring.
    private var arrivalCurve: (curve: UnitBezier, duration: TimeInterval)?
    private static func curve(for role: MessageArrivalPacer.Role) -> (curve: UnitBezier, duration: TimeInterval) {
        role == .user
            ? (MessageArrivalPacer.sendCurve, MessageArrivalPacer.sendDuration)
            : (MessageArrivalPacer.receiveCurve, MessageArrivalPacer.receiveDuration)
    }
    /// The glide is a reveal's: the grow's leading curve (`LGGrow`), the
    /// curve the bubble's bottom edge moves on.
    private var arrivalGrows = false
    /// The running glide is `glideToEnd`'s: growth under it does not restart
    /// it on an arrival curve.
    private var arrivalIsJump = false
    private var arrivalGrowPace: Double = 1
    /// The normalized progress in `[0, 1]` at `t` seconds into a curved/grow glide.
    private func arrivalFraction(at t: Double) -> Double? {
        if arrivalGrows {
            let p = min(LGGrow.progress(at: t / max(arrivalGrowPace, 0.01)) ?? 1, 1)
            return LGGrow.ease(p, leads: true)
        }
        if let arrivalCurve {
            return arrivalCurve.curve.value(at: t / arrivalCurve.duration)
        }
        return nil
    }
    /// The clip's position `t` seconds into the running glide.
    private func arrivalY(at t: Double, to target: Double) -> Double {
        if let f = arrivalFraction(at: t) {
            return arrivalFromY + (target - arrivalFromY) * f
        }
        return arrivalSpring.value(fromValue: arrivalFromY, toValue: target,
                                   initialVelocity: arrivalVelocity, time: t)
    }
    private var isApplyingSpringBounds = false
    /// True while the 120Hz NSClipView spring is gliding to the new bottom.
    private(set) var isAnimatingArrival = false
    /// The height is moving: every resize puts the list back at its end.
    private(set) var holdsEnd = false

    private var hasPendingArrival: Bool {
        let pacer = MessageArrivalPacer.shared
        let hasFreshToken = pacer.lastArrivalToken != lastConsumedArrivalToken
            && Date().timeIntervalSince(pacer.lastArrivalTime) < 0.6
        return hasFreshToken || Date() < pushArmedUntil
    }

    /// Arms the next discrete document-height growth (a newly arrived bubble)
    /// to glide `NSClipView.bounds.origin.y` smoothly to the new bottom.
    func armArrivalPush() {
        if !isAnimatingArrival, !hasPendingArrival, let clip = view?.contentView {
            lastRestingClipY = clip.bounds.minY
        }
        pushArmedUntil = Date().addingTimeInterval(0.45)
    }

    func resetArrivalPush() {
        cancelArrivalSpring()
        pushArmedUntil = .distantPast
        lastConsumedArrivalToken = MessageArrivalPacer.shared.lastArrivalToken
        lastDocHeight = view?.documentView?.frame.height ?? 0
        lastRestingClipY = view?.contentView.bounds.minY ?? 0
    }

    /// The "Jump to latest" button: glides the clip from where the reader is
    /// to the live end of the list, on the reveal spring, slower the farther
    /// it goes. Rows built on the way change the end; it is read every frame.
    func glideToEnd() {
        guard let view, let doc = view.documentView, doc.isFlipped else {
            scrollToEnd()
            return
        }
        let clip = view.contentView
        let from = Double(clip.bounds.minY)
        let to = Double(max(0, doc.frame.height - clip.bounds.height))
        guard to - from > 2 else { return }
        let distance = to - from
        let duration = 0.5 + min(0.35, distance / 12_000)
        startArrivalSpring(from: from, to: to, initialVelocity: 0,
                           spring: Spring(duration: duration, bounce: 0))
        arrivalIsJump = true
    }

    func cancelArrivalSpring() {
        arrivalIsJump = false
        arrivalGeneration += 1
        arrivalTicker?.invalidate()
        arrivalTicker = nil
        isAnimatingArrival = false
        arrivalVelocity = 0
        if let clip = view?.contentView {
            lastRestingClipY = clip.bounds.minY
        }
    }

    private func applyClipY(_ y: CGFloat, in view: NSScrollView) {
        let clip = view.contentView
        if y < 40, clip.bounds.minY > 300 {
            ScrollJumpLog.write("applyClipY to \(Int(y)) from \(Int(clip.bounds.minY)) doc=\(Int(view.documentView?.frame.height ?? 0))", stack: true)
        }
        isApplyingSpringBounds = true
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
        view.reflectScrolledClipView(clip)
        isApplyingSpringBounds = false
    }

    private func documentFrameChanged() {
        guard let view, let doc = view.documentView else { return }
        let newHeight = doc.frame.height
        let delta = newHeight - lastDocHeight
        lastDocHeight = newHeight
        guard doc.isFlipped else { return }
        let clip = view.contentView
        let targetY = max(0, newHeight - clip.bounds.height)
        let pacer = MessageArrivalPacer.shared

        // If an arrival spring is already running and another bubble arrives
        // (or the bubble finishes laying out), smoothly retarget from the live
        // position and velocity without restarting or jumping.
        if isAnimatingArrival {
            lastConsumedArrivalToken = pacer.lastArrivalToken
            // A reveal's or grow's glide reads the live end every frame and
            // re-anchors continuously in the ticker: do not overwrite
            // `arrivalToY` here so the ticker detects the shift and avoids a jump.
            if arrivalGrows || arrivalIsJump {
                return
            }
            let now = CACurrentMediaTime()
            let elapsed = now - arrivalStartTime
            let currentY = arrivalY(at: elapsed, to: arrivalToY)
            let currentV = arrivalCurve == nil && !arrivalGrows
                ? arrivalSpring.velocity(fromValue: arrivalFromY, toValue: arrivalToY,
                                         initialVelocity: arrivalVelocity, time: elapsed)
                : 0
            if isRevealing() {
                // Retargeted mid-glide: carries on from here on the reveal's spring.
                startArrivalSpring(from: currentY, to: Double(targetY),
                                   initialVelocity: currentV, spring: Self.revealSpring)
            } else {
                startArrivalSpring(from: currentY, to: Double(targetY), initialVelocity: 0,
                                   spring: Self.revealSpring,
                                   curve: Self.curve(for: pacer.lastArrivalRole))
            }
            return
        }

        let revealing = isRevealing()
        // Any length: a long message moves the list on the same grow as a short one.
        guard hasPendingArrival || revealing, canAnimateArrival(), delta > 4 else {
            lastRestingClipY = clip.bounds.minY
            return
        }
        lastConsumedArrivalToken = pacer.lastArrivalToken
        pushArmedUntil = .distantPast
        let startY = Double(lastRestingClipY)
        ScrollJumpLog.write("arrival spring start=\(Int(startY)) target=\(Int(targetY)) clip=\(Int(clip.bounds.minY)) doc=\(Int(newHeight)) delta=\(Int(delta)) revealing=\(revealing)")
        guard Double(targetY) - startY > 2 else {
            lastRestingClipY = clip.bounds.minY
            return
        }
        // Hold the exact previous scroll origin on frame 0 before paint so
        // `defaultScrollAnchor` never flashes the new bottom for a frame.
        arrivalExpectedY = startY
        applyClipY(CGFloat(startY), in: view)
        startArrivalSpring(from: startY, to: Double(targetY), initialVelocity: 0,
                           spring: Self.revealSpring,
                           curve: revealing ? nil : Self.curve(for: pacer.lastArrivalRole),
                           // Every message moves the list on the select menu's grow.
                           grows: true)
    }

    private func startArrivalSpring(from: Double, to: Double, initialVelocity: Double, spring: Spring,
                                    curve: (curve: UnitBezier, duration: TimeInterval)? = nil,
                                    grows: Bool = false) {
        arrivalGeneration += 1
        let gen = arrivalGeneration
        arrivalTicker?.invalidate()
        arrivalFromY = from
        arrivalToY = to
        arrivalVelocity = initialVelocity
        arrivalExpectedY = from
        arrivalLastY = from
        arrivalSpring = spring
        arrivalCurve = curve
        arrivalGrows = grows
        let pace = grows
            ? (LGGrow.laysOut ? LGGrow.activePace : LGGrow.pace(forHeight: CGFloat(abs(to - from))))
            : 1
        arrivalGrowPace = pace
        arrivalStartTime = CACurrentMediaTime()
        isAnimatingArrival = true

        arrivalDuration = grows ? LGGrow.openDuration * pace : curve?.duration
            ?? spring.settlingDuration(fromValue: from, toValue: to,
                                       initialVelocity: initialVelocity, epsilon: 0.25)
        // On the display's own frame clock. A free-running 120 Hz `Timer`
        // drifted against the refresh: some frames got two clip moves and some
        // none, so the list stepped while the bubble above it, animated by
        // SwiftUI on the display clock, moved smoothly.
        arrivalTicker = ThreadPullDisplayLink(screen: view?.window?.screen ?? NSScreen.main) { [weak self] now in
                guard let self, self.arrivalGeneration == gen,
                      let view = self.view, let doc = view.documentView else {
                    return false
                }
                let clip = view.contentView
                let t = now - self.arrivalStartTime
                let liveTarget = Double(max(0, doc.frame.height - clip.bounds.height))
                // If `liveTarget` shifts mid-flight (e.g. a multiline composer
                // shrinks after clearing, or a newly measured row refines its
                // height), re-anchor `arrivalFromY` so the clip stays
                // continuous at `arrivalLastY` instead of jumping.
                if abs(liveTarget - self.arrivalToY) > 0.25 {
                    if let f = self.arrivalFraction(at: t) {
                        if f < 0.92 {
                            self.arrivalFromY = (self.arrivalLastY - liveTarget * f) / (1 - f)
                        } else if abs(liveTarget - self.arrivalLastY) > 1 {
                            self.arrivalFromY = self.arrivalLastY
                            self.arrivalStartTime = now
                            self.arrivalGrowPace = 0.45
                            self.arrivalDuration = LGGrow.openDuration * 0.45
                        }
                    }
                    self.arrivalToY = liveTarget
                }
                let effectiveT = now - self.arrivalStartTime
                let y = self.arrivalY(at: effectiveT, to: liveTarget)
                self.arrivalLastY = y
                self.arrivalExpectedY = y
                if effectiveT >= self.arrivalDuration || (self.arrivalCurve == nil && !self.arrivalGrows
                                     && abs(y - liveTarget) < 0.35 && effectiveT > 0.24) {
                    self.arrivalTicker = nil
                    self.isAnimatingArrival = false
                    self.arrivalIsJump = false
                    self.arrivalVelocity = 0
                    self.isApplyingSpringBounds = true
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: CGFloat(liveTarget)))
                    view.reflectScrolledClipView(clip)
                    self.isApplyingSpringBounds = false
                    self.lastRestingClipY = CGFloat(liveTarget)
                    return false
                }
                // `setBoundsOrigin`, unlike `scroll(to:)`, is not clamped
                // while the document is still growing under the spring.
                self.applyClipY(CGFloat(y), in: view)
                return true
        }
    }

    /// Until this time the clip stays at the top of the list, whatever the
    /// bottom anchor or `holdsEnd` would do (`pinTop`).
    private var pinsTopUntil = Date.distantPast
    private var pinsTop: Bool { Date() < pinsTopUntil }

    /// Keep the list at its top while the scroll view grows to fit it: an
    /// answer shown whole in a thread that does not scroll opens downward.
    func pinTop(for duration: TimeInterval) {
        ScrollJumpLog.write("pinTop \(duration) clip=\(Int(view?.contentView.bounds.minY ?? -1))", stack: true)
        cancelArrivalSpring()
        pinsTopUntil = Date().addingTimeInterval(duration)
        if let view { holdTop(in: view) }
    }

    private func holdTop(in view: NSScrollView) {
        guard let doc = view.documentView else { return }
        let clip = view.contentView
        let top: CGFloat = doc.isFlipped ? 0 : max(0, doc.frame.height - clip.bounds.height)
        if abs(clip.bounds.minY - top) > 0.5 { applyClipY(top, in: view) }
    }

    /// Holds the end through the resizes of the next moment.
    func holdEnd() {
        cancelArrivalSpring()
        holdsEnd = true
        scrollToEnd()
        release?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.holdsEnd = false }
        release = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    deinit {
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        if let docFrameObserver { NotificationCenter.default.removeObserver(docFrameObserver) }
        if let clipBoundsObserver { NotificationCenter.default.removeObserver(clipBoundsObserver) }
        // The frame driver stops itself on its next frame: `self` is gone.
    }

    /// Whether the scroll view is physically at its bottom right now.
    /// `ChatScrollEnd.atBottom` is the auto-follow flag and can stay `true`
    /// while content has outgrown the viewport, during `pinnedUntil`, or when
    /// scroll phases lag behind geometry updates; gesture interception must
    /// read the live clip/document geometry so upward scrolls can still reveal
    /// remaining content.
    var isAtBottom: Bool {
        guard let view, view.window != nil, let doc = view.documentView else { return true }
        let clip = view.contentView
        let tolerance: CGFloat = 12
        if doc.isFlipped {
            return clip.bounds.maxY >= doc.frame.maxY - tolerance
        } else {
            return clip.bounds.minY <= tolerance
        }
    }

    /// Puts the list's end at the bottom of the scroll view now, in the
    /// layout pass that changed its height.
    func scrollToEnd() {
        guard let view, let doc = view.documentView else { return }
        let clip = view.contentView
        let height = clip.bounds.height
        let y = doc.isFlipped ? max(0, doc.frame.height - height) : 0
        guard abs(clip.bounds.minY - y) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        view.reflectScrolledClipView(clip)
    }
}

/// The messages' frame in the menu bar chat: as tall as they are while they
/// fit, else between the two heights by `ChatHeightPull.progress`. Observes
/// the pull itself, so a pull frame re-runs this and not the whole chat.
private struct PulledHeight: ViewModifier {
    @ObservedObject var pull: ChatHeightPull
    let overflows: Bool
    let collapsed: CGFloat
    let expanded: CGFloat
    let natural: CGFloat
    let mask: AnyView
    let resized: () -> Void

    func body(content: Content) -> some View {
        let height = overflows
            ? collapsed + (max(expanded, collapsed) - collapsed) * pull.progress
            : natural
        content
            .frame(height: height)
            .mask(mask)
            .onChange(of: pull.progress) { _, _ in resized() }
    }
}

/// The menu bar chat's two heights, moved the way the notch's thread pull
/// moves (`NotchModel.handleThreadPullScroll`): at the end of the list a
/// two-finger pull down grows the messages point for point with the
/// fingers, and a swipe up shrinks them. Lifted mid-way, the height
/// settles on one of the two by distance and speed. A gesture that starts
/// anywhere else, or that goes the other way, scrolls the list.
final class ChatHeightPull: ObservableObject {
    /// 0 is the short height, 1 the tall one.
    @Published private(set) var progress: CGFloat = 0

    /// Points between the two heights.
    var span: () -> CGFloat = { 0 }
    /// The event is over the chat and the messages overflow.
    var accepts: (NSEvent) -> Bool = { _ in false }
    /// The list is scrolled to its end.
    var atEnd: () -> Bool = { true }
    /// The event is over the chat and a swipe up may close the card, whether
    /// or not the messages overflow.
    var acceptsDismiss: (NSEvent) -> Bool = { _ in false }
    /// Closes the card: a swipe up at the short height, at the end of the list.
    var dismiss: () -> Void = {}
    /// Every scroll event the pull leaves to the list.
    var observed: (NSEvent) -> Void = { _ in }

    /// Points a swipe up travels at the short height before it closes the card.
    private static let dismissDistance: CGFloat = 24

    private enum Gesture { case none, pendingOpen, pendingOpenScrolled, pendingClose, pendingDismiss, tracking, ignoring, coasting }
    private var gesture: Gesture = .none
    /// The list was given this gesture's start (`pendingOpenScrolled`), so it
    /// is given the end too.
    private var listHasGesture = false
    private var closing = false
    private var distance: CGFloat = 0
    private var samples: [(time: TimeInterval, delta: CGFloat)] = []
    private var monitor: Any?
    private var ticker: Timer?
    private var settleID = 0

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            if self.handle(event) { return nil }
            // Not taken by the pull: it scrolls the list.
            self.observed(event)
            return event
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Back to the short height at once.
    func reset() {
        pendingProgress = nil
        settleID += 1
        ticker?.invalidate()
        ticker = nil
        gesture = .none
        set(0)
    }

    /// Opens to the tall height (e.g. when the card unfolds for a notification).
    func expand(animated: Bool = false) {
        pendingProgress = nil
        gesture = .none
        if animated {
            settle(open: true, velocity: 0)
        } else {
            settleID += 1
            ticker?.invalidate()
            ticker = nil
            set(1)
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        ticker?.invalidate()
    }

    private var room: CGFloat { max(span(), 0) }

    /// Positive `scrollingDeltaY` moves content down (fingers down, with
    /// natural scrolling): the pull that opens.
    private func handle(_ event: NSEvent) -> Bool {
        // The coast after the fingers lift belongs to the gesture that ended.
        if event.momentumPhase != [] {
            guard gesture == .coasting else { return false }
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                gesture = .none
            }
            return true
        }
        let dy = event.scrollingDeltaY
        // A mouse wheel has no phases: one notch plays the whole move.
        if event.phase == [] {
            guard ticker == nil, room > 1, accepts(event) else { return false }
            // Down at the short height opens, wherever the list is scrolled.
            if dy > 0, progress == 0 { settle(open: true, velocity: 0); return true }
            if dy < 0, progress == 1, atEnd() { settle(open: false, velocity: 0); return true }
            return false
        }
        switch event.phase {
        case .began:
            samples = []
            distance = 0
            listHasGesture = false
            // A height left between the two (a gesture whose end never came
            // here) would ignore every later pull: settle it first.
            if ticker == nil, progress > 0, progress < 1 {
                settle(open: progress > 0.5, velocity: 0)
                gesture = .ignoring
                return false
            }
            guard ticker == nil, room > 1, accepts(event), progress == 0 || atEnd() else {
                // No room to grow, or not over the messages: only the close.
                if ticker == nil, progress == 0, acceptsDismiss(event), atEnd() {
                    gesture = .pendingDismiss
                } else {
                    gesture = .ignoring
                }
                return false
            }
            if progress == 0 {
                // Scrolled back from the end: a pull down still opens, but
                // until it turns out to be one, it may be a scroll, and the
                // list needs its start.
                guard atEnd() else {
                    gesture = .pendingOpenScrolled
                    listHasGesture = true
                    return false
                }
                gesture = .pendingOpen
                return true
            }
            if progress == 1 {
                // Not consumed: until it turns out to be a swipe up, it may be
                // a scroll, and the list needs its start.
                gesture = .pendingClose
                return false
            }
            gesture = .ignoring
            return false
        case .changed:
            switch gesture {
            case .pendingOpen:
                // Up, at the short height, is the close.
                if dy < 0, abs(event.scrollingDeltaX) <= 2 * abs(dy), acceptsDismiss(event) {
                    gesture = .pendingDismiss
                    return trackDismiss(dy)
                }
                // Up, or mostly sideways, isn't a pull.
                if dy < 0 || (dy != 0 && abs(event.scrollingDeltaX) > 2 * abs(dy)) {
                    gesture = .ignoring
                    return false
                }
                guard dy > 0 else { return true }
                closing = false
                gesture = .tracking
                track(dy)
                return true
            case .pendingOpenScrolled:
                if dy < 0 || (dy != 0 && abs(event.scrollingDeltaX) > 2 * abs(dy)) {
                    gesture = .ignoring
                    return false
                }
                guard dy > 0 else { return false }
                closing = false
                gesture = .tracking
                track(dy)
                return true
            case .pendingClose:
                if dy > 0 || abs(event.scrollingDeltaX) > 2 * abs(dy) && dy != 0 {
                    gesture = .ignoring
                    return false
                }
                guard dy < 0 else { return false }
                closing = true
                gesture = .tracking
                track(dy)
                return true
            case .pendingDismiss:
                if dy > 0 || abs(event.scrollingDeltaX) > 2 * abs(dy) && dy != 0 {
                    gesture = .ignoring
                    return false
                }
                guard dy < 0 else { return false }
                return trackDismiss(dy)
            case .tracking:
                track(dy)
                return true
            case .coasting:
                return true
            case .none, .ignoring:
                return false
            }
        case .ended, .cancelled:
            switch gesture {
            case .tracking:
                gesture = .coasting
                release()
                return !listHasGesture
            case .pendingOpen, .coasting:
                gesture = .coasting
                return !listHasGesture
            case .pendingOpenScrolled, .pendingClose, .pendingDismiss, .none, .ignoring:
                gesture = .none
                return false
            }
        default:
            return gesture == .tracking
        }
    }

    /// Counts the swipe up; past `dismissDistance` the card closes and the
    /// rest of the gesture is consumed.
    private func trackDismiss(_ dy: CGFloat) -> Bool {
        distance += -dy
        guard distance >= Self.dismissDistance else { return true }
        gesture = .coasting
        let dismiss = dismiss
        DispatchQueue.main.async { dismiss() }
        return true
    }

    private var pendingProgress: CGFloat?

    /// The height follows the fingers point for point. Reaching either
    /// height ends the move without waiting for the fingers to lift.
    private func track(_ dy: CGFloat) {
        let step = closing ? -dy : dy
        distance = max(0, distance + step)
        let now = ProcessInfo.processInfo.systemUptime
        samples.append((now, step))
        samples.removeAll { now - $0.time > 0.08 }
        let travelled = min(distance / max(room, 1), 1)
        let target: CGFloat = closing ? 1 - travelled : travelled
        if travelled >= 1 {
            pendingProgress = nil
            set(target)
            gesture = .coasting
            return
        }
        let shouldSchedule = pendingProgress == nil
        pendingProgress = target
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingProgress()
        }
    }

    private func flushPendingProgress() {
        guard let target = pendingProgress else { return }
        pendingProgress = nil
        set(target)
    }

    /// Fingers lifted mid-way: the same thresholds as the notch's thread pull.
    private func release() {
        flushPendingProgress()
        let times = samples.map(\.time)
        let elapsed = max((times.max() ?? 0) - (times.min() ?? 0), 1.0 / 120)
        let velocity = samples.reduce(0) { $0 + $1.delta } / elapsed
        let speed = velocity / max(room, 1)
        if closing {
            let travelled = 1 - progress
            let closes = (travelled > 0.2 && velocity > -250) || (travelled > 0.1 && velocity > 400)
            settle(open: !closes, velocity: -speed)
        } else {
            let opens = velocity > 500 || (progress > 0.33 && velocity > -250)
            settle(open: opens, velocity: speed)
        }
    }

    /// Written one un-animated value per frame, like the thread pull's
    /// settle (`NotchModel.settleThreadPull`).
    private func settle(open opens: Bool, velocity: CGFloat) {
        let from = Double(progress)
        let to: Double = opens ? 1 : 0
        let remaining = to - from
        guard abs(remaining) > 0.0005 else { set(CGFloat(to)); return }
        let initial = abs(remaining) > 0.01
            ? min(max(Double(velocity) / remaining, -10), 10) * remaining : 0
        let spring = Spring(duration: 0.42, bounce: 0)
        let duration = spring.settlingDuration(fromValue: from, toValue: to,
                                               initialVelocity: initial, epsilon: 0.001)
        settleID += 1
        let id = settleID
        let start = CACurrentMediaTime()
        ticker?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] timer in
            guard let self, self.settleID == id else {
                timer.invalidate()
                return
            }
            let t = CACurrentMediaTime() - start
            let value = spring.value(fromValue: from, toValue: to, initialVelocity: initial, time: t)
            // Done once within half a point of the end: the spring's tail
            // moves nothing on screen, and a new gesture waits for it.
            if t >= duration || abs(value - to) * Double(max(self.room, 1)) < 0.5 {
                timer.invalidate()
                self.ticker = nil
                self.set(CGFloat(to))
                return
            }
            self.set(CGFloat(value))
        }
        ticker = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func set(_ value: CGFloat) {
        guard progress != value else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { progress = value }
    }
}

/// The card header's pin while Jev holds it: "Jev pinned" and the tack in
/// one glass capsule, drawn like the Recent chip's "N running" capsule
/// (`IdleTrailingCluster.runningRecentChip`). A click takes the pin off.
/// Over the messages' bottom while the reader is up in the history.
private struct JumpToLatestButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(icon: "chevron.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(hovering ? 1 : 0.72))
                .frame(width: 32, height: 32)
                .background {
                    GlassMaterial(bottomRadius: 16, topCornerRadius: 16,
                                  expanded: true, cameraZone: 0,
                                  sweepsOnOpen: false, floating: true)
                        .clipShape(Circle())
                        .overlay { IslandRim(shape: Circle()) }
                        .background(LightGlassShadow(shape: Circle()))
                }
                .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
        .scaleEffect(hovering ? 1.04 : 1)
        .onHover { hovering = $0 }
        .animation(.spring(response: 0.32, dampingFraction: 0.62), value: hovering)
        .help(L("result.jumpToLatest"))
        .accessibilityLabel(L("result.jumpToLatest"))
    }
}

private struct JevPinnedChip: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(L("result.jevPinned"))
                    .sfFont(Tokens.TypeSize.label, weight: .medium)
                PinStateGlyph(pinned: true, size: 11, weight: .regular)
            }
            .foregroundStyle(Color.primary.opacity(hovering ? 1 : 0.82))
            .padding(.horizontal, 10)
            .frame(height: 32)
            .glassCapsule(in: Capsule(style: .continuous), brighter: hovering)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(L("result.unpin"))
    }
}

/// Each answer's `recentCards`, kept per message. Working them out parses the
/// links of the messages before it, and doing that for every row on every
/// rebuild of the list was most of the time a scroll froze for. A settled
/// answer's set does not change; the last one is worked out afresh.
private final class RecentCardsCache {
    private var cards: [UUID: Set<String>] = [:]

    func cards(for turn: NotchModel.Turn, at index: Int?, in thread: [NotchModel.Turn],
               fresh: Bool) -> Set<String> {
        guard let index else { return [] }
        if !fresh, let known = cards[turn.id] { return known }
        let value = thread.recentCards(at: index)
        cards[turn.id] = value
        return value
    }

    func clear() { cards = [:] }
}

/// Whether the messages sit at their end. A plain reference, not view state:
/// it flips each time a scroll turns from up to down, and as state that
/// re-rendered the whole card at that moment.
private final class ChatScrollEnd {
    var atBottom = true
    /// The card is open (or the view is the window's). Kept here because
    /// the scroll callbacks hold a copy of the view from when they were
    /// installed, and a copy's `isOpen` does not change.
    var isOpen = false
    /// The last message, while it was an answer still streaming. When it
    /// settles, the growth that follows is its reveal (`revealUntil`).
    var streamingID: UUID?
    /// Until this time, growth of the messages is a held answer being shown
    /// whole: the card's height follows on the reveal's curve instead of
    /// jumping to the new height under the bubble.
    var revealUntil = Date.distantPast
    /// The messages' last measured height, kept even while the scroll view is
    /// capped, so a thread change can re-judge overflow without a fresh report.
    var measured: CGFloat = 0
    /// Until this time, the messages are held at their end whatever the
    /// geometry reports: a new message grows the content before the scroll to
    /// it runs, and that growth reads as "scrolled up".
    var pinnedUntil = Date.distantPast
    var pinned: Bool { Date() < pinnedUntil }
    /// The reader's finger or wheel is moving the messages.
    var userScrolling = false
    /// The last scroll event over the messages, from the pull's event
    /// monitor. A mouse wheel has no scroll phase; this tells its moves from
    /// the ones the app makes.
    var lastWheelAt = Date.distantPast
    /// Window during which a height increase comes from a discrete bubble
    /// landing (`BubblePacer`) and should animate as a physical push-up.
    var pendingPushUntil = Date.distantPast
    /// Last freshly arrived turn ID that already triggered a push-up, so
    /// subsequent token streaming in that same turn does not bounce per flush.
    var lastPushedTurnID: UUID? = nil
}

private struct ScrollSample: Equatable {
    var offset: CGFloat
    var end: Bool
}

/// Keeps `ChatScrollEnd` current, so a growing answer only follows when the
/// reader has not scrolled up. Reads the AppKit list's controller: every
/// offset change, trackpad strokes (live scroll) and mouse-wheel events.
private struct TrackScrollEnd: ViewModifier {
    let position: ChatScrollEnd
    let controller: NotchScrollController
    var changed: (Bool) -> Void = { _ in }
    /// The composer's fold, moved by the reader's scroll.
    var tuck: ComposerTuck? = nil
    /// A scroll by the reader ended: a trackpad stroke's momentum stopped,
    /// or a mouse wheel went quiet.
    var settled: () -> Void = {}
    /// The reader began an active scroll gesture.
    var userScrolled: () -> Void = {}

    func body(content: Content) -> some View {
        content.onAppear { install() }
    }

    private func install() {
        var last = controller.geometry.map { ScrollSample(offset: $0.offset, end: $0.atEnd) }
        var reported: Bool?
        var wheelGeneration = 0
        let position = position
        let controller = controller
        let changed = changed
        let tuck = tuck
        let settled = settled
        let userScrolled = userScrolled
        controller.liveScrollChanged = { live in
            position.userScrolling = live
            if live { userScrolled() } else { DispatchQueue.main.async { settled() } }
        }
        if let tuck {
            controller.readerScrolled = { [weak controller] delta in
                guard tuck.enabled, let geo = controller?.geometry else { return }
                tuck.scrolled(by: delta, below: geo.content - (geo.offset + geo.viewport))
            }
        }
        controller.wheeled = {
            position.lastWheelAt = Date()
            userScrolled()
            // A wheel has no end: quiet for 0.3 s is the end.
            wheelGeneration += 1
            let generation = wheelGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if generation == wheelGeneration, !controller.isLiveScrolling { settled() }
            }
        }
        controller.geometryChanged = { geo in
            let new = ScrollSample(offset: geo.offset, end: geo.atEnd)
            let old = last ?? new
            last = new
            guard new != old || reported == nil else { return }
            let byReader = position.userScrolling
                || Date().timeIntervalSince(position.lastWheelAt) < 0.4
            // Only the reader's own scroll lets go of the end. Content
            // growing or shrinking under the offset (an answer streaming,
            // settling, a message laying out) is not the reader leaving.
            if new.end {
                position.atBottom = true
            } else if byReader, new.offset < old.offset - 0.5 || position.userScrolling {
                position.atBottom = false
            } else if position.pinned {
                position.atBottom = true
            }
            let atBottom = position.atBottom
            // The composer unfolds at the list's real end. Its folding
            // follows the reader's scroll input (`readerScrolled`, set above),
            // not offset changes, which rows settling also make.
            if new.end { tuck?.unfold() }
            guard atBottom != reported else { return }
            reported = atBottom
            // Out of AppKit's scroll pass, as a state write.
            DispatchQueue.main.async { changed(atBottom) }
        }
    }
}

/// The wait line's state for the answer still streaming (`ChatRow.live`).
struct ChatLiveStatus: Equatable {
    var activity: String?
    var orb: OrbState
    var word: String
    var since: Date?
}

extension NotchModel {
    var chatLiveStatus: ChatLiveStatus {
        ChatLiveStatus(activity: currentActivity, orb: thinkingOrbState,
                       word: currentThinkingWord, since: thinkingStartedAt)
    }
}

/// Hands `headerChips` off between the messages layer (closed) and the overlay
/// above `MenuBarSidePageOverlay` (open) without making `MenuBarChat` observe
/// `SidePageStore`.
private struct MenuBarHeaderChipsHost<Content: View>: View {
    @ObservedObject var sidePage: NotchModel.SidePageStore
    var forOpenSidePage: Bool = false
    @ViewBuilder var content: () -> Content

    private var isShown: Bool { forOpenSidePage ? sidePage.isOpen : !sidePage.isOpen }

    var body: some View {
        content()
            // The hidden copy's ⋯ must not run its own grow menu off the shared flag.
            .environment(\.lgGrowMenuInactive, !isShown)
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .animation(nil, value: sidePage.isOpen)
    }
}

/// Owns the side-page drawer's observation of `SidePageStore` on `MenuBarChat`
/// so opening or closing the sidebar never re-evaluates `MenuBarChat`, its
/// messages, or its composer.
private struct MenuBarSidePageOverlay: View {
    let model: NotchModel
    @ObservedObject var sidePage: NotchModel.SidePageStore
    let disabled: Bool
    let width: CGFloat
    let copies: () -> AnyView
    let subThread: (UUID) -> AnyView

    @State private var mounted = false
    @State private var presented = false
    @State private var unmountGeneration = 0

    private static let openSpring = Animation.spring(response: 0.38, dampingFraction: 0.90)
    private static let closeSpring = Animation.spring(response: 0.34, dampingFraction: 0.92)

    private var shown: Bool { sidePage.isOpen && !disabled }

    var body: some View {
        GeometryReader { geo in
            if mounted {
                let drawerWidth = geo.size.width * 0.90
                let drawerHeight = max(geo.size.height, 260)
                ZStack(alignment: .trailing) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            sidePage.isOpen = false
                        }
                    RoutinesPanel(
                        tab: sidePage.tab,
                        model: model,
                        sidePage: sidePage,
                        onClose: {
                            sidePage.isOpen = false
                        },
                        copies: copies,
                        subThread: subThread,
                        onCard: true
                    )
                    .frame(width: drawerWidth, height: drawerHeight)
                    .offset(x: presented ? 0 : drawerWidth + SidePageChrome.edgeFade)
                    .opacity(presented ? 1 : 0)
                }
                .frame(width: geo.size.width, height: drawerHeight)
            }
        }
        .frame(width: width)
        .clipped()
        .allowsHitTesting(shown)
        .onAppear {
            if shown {
                mounted = true
                presented = true
            }
        }
        .onChange(of: shown) { _, open in
            unmountGeneration += 1
            let gen = unmountGeneration
            if open {
                if !mounted {
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) {
                        mounted = true
                        presented = false
                    }
                }
                DispatchQueue.main.async {
                    guard unmountGeneration == gen, shown else { return }
                    withAnimation(Self.openSpring) {
                        presented = true
                    }
                }
            } else {
                withAnimation(Self.closeSpring) {
                    presented = false
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                    guard unmountGeneration == gen, !shown else { return }
                    mounted = false
                }
            }
        }
    }
}


/// A native row's ⌘F highlight: the query where the row is a match
/// (`ThreadSearchMark` for the SwiftUI row).
private struct NativeRowSearch: View {
    @ObservedObject var search: ThreadSearchState
    let content: NativeMessageRow.Content

    var body: some View {
        NativeMessageRow(content: content,
                         highlight: search.matchSet.contains(content.id) ? search.query : "")
    }
}

/// `ChatRow.nativeRow()` for each message, kept while the row is equal: every
/// change to the built rows runs the list's row closure for all of them, and
/// working out a native row reads the answer's layout each time.
final class NativeRowCache {
    private var entries: [UUID: (row: ChatRow, content: NativeMessageRow.Content?)] = [:]

    fileprivate func content(for row: ChatRow) -> NativeMessageRow.Content? {
        if let hit = entries[row.turn.id], hit.row == row { return hit.content }
        let content = row.nativeRow()
        if entries.count > 2000 { entries.removeAll() }
        entries[row.turn.id] = (row, content)
        return content
    }
}

/// Temporary: traces where the message list jumps to its top.
/// Writes /tmp/notch-scroll-jump.log.
enum ScrollJumpLog {
    static func write(_ line: String, stack: Bool = false) {
        var text = "\(Date().formatted(date: .omitted, time: .standard)) \(line)\n"
        if stack {
            text += Thread.callStackSymbols.dropFirst().prefix(10).joined(separator: "\n") + "\n"
        }
        let url = URL(fileURLWithPath: "/tmp/notch-scroll-jump.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }
}


/// How far the card composer has folded into its capsule: 0 open, 1 folded.
/// The reader's scroll picks open or folded (`ComposerTuck.scrolled`), and
/// one eased move goes between them. Only the views that move with it
/// observe it, so a fold frame does not rebuild the card.
final class ComposerTuck: ObservableObject {
    /// What is drawn, 0 open to 1 folded. Between the two only while it
    /// moves from one to the other: the fold has two states, and the scroll
    /// picks one; it never holds the fold part way.
    @Published private(set) var progress: CGFloat = 0
    /// The state the fold is in or on its way to.
    private(set) var folded = false
    /// The capsule's width: its label's, measured.
    @Published var capsuleWidth: CGFloat = 120
    /// The box holds nothing of the reader's and the list overflows.
    var enabled = false
    /// `scripts/scroll-bench.sh` with TUCK=0: the fold stays open, to compare.
    static var off = false

    /// Points scrolled toward older messages before the composer folds, and
    /// toward newer ones before it unfolds.
    private static let foldTravel: CGFloat = 48
    private static let unfoldTravel: CGFloat = 24
    /// It folds only with at least this much below the view.
    private static let foldBelow: CGFloat = 80
    /// Native `Spring` matching `ChatHeightPull.settle`: snappy arrival with a
    /// bouncy settle (`bounce: 0.42`), preserving velocity on mid-flight reversal.
    private static let spring = Spring(duration: 0.34, bounce: 0.42)

    /// Points scrolled in the current direction: + toward the end.
    private var travel: CGFloat = 0
    private var from: Double = 0
    private var initialVelocity: Double = 0
    private var startedAt: CFTimeInterval = 0
    private var settlingDuration: TimeInterval = 0
    private var timer: Timer?

    /// A reader's scroll of `delta` points (+ toward the end), with `below`
    /// points of list left under the view.
    func scrolled(by delta: CGFloat, below: CGFloat) {
        guard delta != 0 else { return }
        if (delta > 0) != (travel > 0) { travel = 0 }
        travel += delta
        if !folded, travel < -Self.foldTravel, below > Self.foldBelow {
            move(to: true)
        } else if folded, travel > Self.unfoldTravel {
            move(to: false)
        }
    }

    func unfold() {
        travel = 0
        if folded || progress > 0 { move(to: false) }
    }

    private func move(to fold: Bool) {
        let fold = fold && !Self.off
        let target: Double = fold ? 1 : 0
        guard fold != folded || progress != CGFloat(target) else { return }
        let now = CACurrentMediaTime()
        if timer != nil {
            let prevTo: Double = folded ? 1 : 0
            initialVelocity = Self.spring.velocity(fromValue: from, toValue: prevTo,
                                                   initialVelocity: initialVelocity,
                                                   time: now - startedAt)
        } else {
            initialVelocity = 0
        }
        folded = fold
        travel = 0
        from = Double(progress)
        startedAt = now
        settlingDuration = Self.spring.settlingDuration(fromValue: from, toValue: target,
                                                        initialVelocity: initialVelocity,
                                                        epsilon: 0.001)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let to: Double = folded ? 1 : 0
        let t = CACurrentMediaTime() - startedAt
        if t >= settlingDuration {
            timer?.invalidate()
            timer = nil
            initialVelocity = 0
            write(CGFloat(to))
            return
        }
        let value = Self.spring.value(fromValue: from, toValue: to,
                                      initialVelocity: initialVelocity, time: t)
        write(CGFloat(value))
    }

    private func write(_ value: CGFloat) {
        guard value != progress else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { progress = value }
    }
}

private func tuckLerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

/// The list's fade mask, moving with the fold: top fade, then the bottom
/// fade of `fade` points ending `lift` points above the list's bottom.
private struct TuckFadeMask: View {
    @ObservedObject var tuck: ComposerTuck
    let topFade: CGFloat
    let open: (lift: CGFloat, fade: CGFloat)
    let folded: (lift: CGFloat, fade: CGFloat)

    var body: some View {
        GeometryReader { geo in
            let h = max(geo.size.height, 1)
            let p = min(max(tuck.progress, 0), 1)
            let lift = tuckLerp(open.lift, folded.lift, p)
            let fade = tuckLerp(open.fade, folded.fade, p)
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: topFade / h),
                    .init(color: .black, location: max(1 - (lift + fade) / h, topFade / h)),
                    .init(color: .clear, location: 1 - lift / h),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top, endPoint: .bottom)
        }
    }
}

/// A rounded rect of `size`, centered on its frame's bottom edge: the composer's
/// glass as it folds. Only the path changes, so the native glass under it is
/// never resized.
private struct TuckShape: InsettableShape {
    var progress: CGFloat
    var capsuleWidth: CGFloat
    var capsuleHeight: CGFloat
    var capsuleShiftX: CGFloat = 0
    var inset: CGFloat = 0

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // Use the live `rect` geometry rather than a snapped `onGeometryChange`
        // height so `GlassMaterial`, `IslandRim`, and `LightGlassShadow` grow
        // and shrink in lockstep when pasting an image or typing multiple lines.
        let w = tuckLerp(rect.width, capsuleWidth, progress)
        let h = tuckLerp(rect.height, capsuleHeight, progress)
        let shiftX = tuckLerp(0, capsuleShiftX, progress)
        let openRadius = MenuBarChat.composerRadius(rect.height)
        let radius = tuckLerp(openRadius, capsuleHeight / 2, progress)
        let r = CGRect(x: rect.midX + shiftX - w / 2, y: rect.maxY - h,
                       width: w, height: h).insetBy(dx: inset, dy: inset)
        guard r.width > 0, r.height > 0 else { return Path() }
        return Path(roundedRect: r, cornerRadius: max(min(radius - inset, r.height / 2), 0),
                    style: .continuous)
    }
    func inset(by amount: CGFloat) -> TuckShape {
        var s = self
        s.inset += amount
        return s
    }
}

/// The card composer and its fold. The glass keeps its material, rim and
/// shadow; its outline goes from the box to a capsule on the box's bottom
/// edge, and the box's contents are cut to that outline and fade out in the
/// first half. The placeholder comes back in the capsule a size smaller. The
/// box keeps its frame and stays mounted, so it keeps the caret (typing
/// unfolds it); the list already runs on behind it, and shows as it folds.
/// The ↓ sits 8pt right of the folded capsule (or right of the open composer
/// in the window) on the same row.
/// A modifier, not a container: a fold frame re-runs this body, while the
/// composer it wraps (`content`) is not rebuilt or re-diffed.
private struct TuckingComposer: ViewModifier {
    @ObservedObject var tuck: ComposerTuck
    let width: CGFloat
    let height: CGFloat
    let label: String
    let reduceMotion: Bool
    let inWindow: Bool
    let showsJump: Bool
    let jump: () -> Void
    /// The pointer is on the folded capsule.
    @State private var capsuleHovered = false

    func body(content: Content) -> some View {
        let raw = tuck.progress
        let p = min(max(raw, 0), 1)
        let overshoot = reduceMotion ? 0 : (raw - p)
        let bounceScale = 1 - overshoot * 0.75
        let capsule = MenuBarChat.tuckedHeight
        let jumpSize: CGFloat = 32
        let jumpGap: CGFloat = 8
        // On the card, folding shifts the capsule left by half of (gap + ↓) so
        // the [Continue…] [↓] pair centers in `width` without ever resizing
        // `NotchBody` or `GlassMaterial`.
        let capsuleShiftX: CGFloat = inWindow ? 0 : -(jumpGap + jumpSize) / 2
        let shiftX = tuckLerp(0, capsuleShiftX, p)
        let h = max(height, capsule)
        let shape = TuckShape(progress: p,
                              capsuleWidth: tuck.capsuleWidth,
                              capsuleHeight: capsule,
                              capsuleShiftX: capsuleShiftX)
        let folded = p >= 0.5
        let foldedReveal = Double(max(p * 2 - 1, 0))
        content
            .opacity(Double(1 - min(p * 2, 1)))
            .clipShape(shape)
            .allowsHitTesting(!folded)
            .accessibilityHidden(folded)
            .background {
                GlassMaterial(bottomRadius: MenuBarChat.composerRadius(height),
                              topCornerRadius: MenuBarChat.composerRadius(height),
                              expanded: true,
                              cameraZone: 0,
                              sweepsOnOpen: false,
                              floating: true)
                    .clipShape(shape)
                    .overlay {
                        IslandRim(shape: shape)
                    }
                    .background(LightGlassShadow(shape: shape))
            }
            .overlay(alignment: .bottom) {
                Button {
                    tuck.unfold()
                } label: {
                    CappedLabelWidth(maxWidth: min(220, max(80, width - 64 - jumpGap - jumpSize))) {
                        Text(label)
                            .sfFont(MenuBarChat.tuckedFont)
                            .foregroundStyle(Tokens.text4)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                        .padding(.horizontal, 14)
                        .frame(height: capsule)
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    if tuck.capsuleWidth != $0 { tuck.capsuleWidth = $0 }
                }
                .scaleEffect(reduceMotion ? 1
                             : tuckLerp(MenuBarChat.answerFont / MenuBarChat.tuckedFont, 1, p),
                             anchor: .center)
                // Held at the middle of the glass as it shrinks, both ways,
                // instead of waiting at the bottom for the glass to arrive.
                .offset(x: shiftX, y: -(tuckLerp(h, capsule, p) - capsule) / 2)
                .opacity(foldedReveal)
                .allowsHitTesting(folded)
                .accessibilityHidden(!folded)
                .onHover { capsuleHovered = $0 }
            }
            // Pointing at the folded capsule swells it, glass and text, as
            // the ↓'s liquid glass does (`LiquidGlassButtonGroup.hoverScale`).
            .scaleEffect((folded && capsuleHovered && !reduceMotion ? 1.04 : 1) * bounceScale,
                         anchor: UnitPoint(x: 0.5 + shiftX / max(width, 1),
                                           y: 1 - capsule / 2 / max(h, 1)))
            .animation(.spring(response: 0.32, dampingFraction: 0.62), value: capsuleHovered)
            // The ↓ stands 8pt right of the glass on the same row. On the card
            // it rides the fold's single spring alongside the capsule (no
            // second width-resize transition); in the window it sits in the
            // trailing margin beside the open composer.
            .overlay(alignment: .bottom) {
                if inWindow {
                    let openY = -max(min(h, 40) - jumpSize, 0) / 2
                    ZStack {
                        if showsJump {
                            JumpToLatestButton(action: jump)
                                .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .leading)))
                        }
                    }
                    .frame(width: jumpSize, height: jumpSize)
                    .offset(x: width / 2 + jumpGap + jumpSize / 2, y: openY)
                    .animation(.spring(duration: 0.28, bounce: 0), value: showsJump)
                } else {
                    let visibleWidth = tuckLerp(width, tuck.capsuleWidth, p)
                    JumpToLatestButton(action: jump)
                        .scaleEffect(reduceMotion ? 1 : tuckLerp(0.8, 1, CGFloat(foldedReveal)) * bounceScale,
                                     anchor: .leading)
                        .opacity(foldedReveal)
                        .allowsHitTesting(folded)
                        .accessibilityHidden(!folded)
                        .frame(width: jumpSize, height: jumpSize)
                        .offset(x: shiftX + visibleWidth / 2 + jumpGap + jumpSize / 2)
                }
            }
    }
}

/// One line of text that hugs its content up to `maxWidth`; past that it
/// truncates with an ellipsis.
private struct CappedLabelWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let ideal = label.sizeThatFits(.unspecified)
        let width = min(ceil(ideal.width), maxWidth)
        let fitted = label.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        guard let label = subviews.first else { return }
        label.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                    proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// Fades a view out with the first half of the composer's fold.
private struct TuckFade: ViewModifier {
    @ObservedObject var tuck: ComposerTuck
    func body(content: Content) -> some View {
        let p = min(max(tuck.progress, 0), 1)
        content
            .opacity(Double(1 - min(p * 2, 1)))
            .allowsHitTesting(p < 0.5)
    }
}
