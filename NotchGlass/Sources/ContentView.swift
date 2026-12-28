import SwiftUI
import UniformTypeIdentifiers

/// The full transparent canvas. The notch island is pinned to the top-center;
/// everything else is empty space that lets clicks fall through to apps below.
struct ContentView: View {
    @IslandObserved var model: NotchModel
    /// A drag carrying a file URL is hovering the island. Drives open-on-drag:
    /// hover-to-open never fires during a drag (the tracking area sees no
    /// mouseEntered), so the drop target itself unfurls the panel.
    @State private var agentDropTargeted = false
    /// The live string store. Observing it here, at the root of every panel, plus
    /// the `.id(loc.language)` below, rebuilds the whole SwiftUI subtree when the
    /// App Language changes — so every `L(_:)` lookup re-evaluates at once, no
    /// relaunch, without each child view having to observe the store itself.
    @EnvironmentObject private var loc: Localization
    @Environment(\.notchMetrics) private var metrics
    /// Reduce-motion skips the close beat (the content pull-in), collapsing in
    /// one step — mirrors how the open spring already degrades to a plain settle.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Top centre for an island; top trailing for the floating card, so its
    /// right margin holds as the open width changes (see `NotchMetrics.floating`).
    private var islandAlignment: Alignment {
        metrics.floating ? .topTrailing : .top
    }

    var body: some View {
        ZStack(alignment: islandAlignment) {
            // No click-outside scrim: leaving the island already folds the panel
            // (see `collapseOnLeave`), and a scrim would swallow the first click
            // on whatever sits under the canvas.
            NotchIsland(model: model)
                // Rebuild the island's subtree on an App Language switch so every
                // localized string re-evaluates at once. The island is collapsed
                // (or being opened) when the user returns from a switch, so the
                // identity change never interrupts a visible animation.
                .id(loc.language)
                // Drop a project folder on the island to start composing an
                // agent task in it — the folder is
                // exactly the argument the mode needs, so one drop enters the
                // compose with it in place. Any other files attach to the next
                // ask (`handleFileDrop`). Dragging over the resting notch
                // unfurls the panel (via `agentDropTargeted` below); the drop
                // itself routes through the model, which validates what it got.
                .onDrop(of: [.fileURL], isTargeted: $agentDropTargeted) { providers in
                    guard !providers.isEmpty else { return false }
                    let group = DispatchGroup()
                    let lock = NSLock()
                    var urls: [(Int, URL)] = []
                    for (index, provider) in providers.enumerated() {
                        group.enter()
                        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier,
                                          options: nil) { item, _ in
                            let url: URL? = switch item {
                            case let data as Data: URL(dataRepresentation: data, relativeTo: nil)
                            case let u as URL:     u
                            default:               nil
                            }
                            if let url {
                                lock.lock(); urls.append((index, url)); lock.unlock()
                            }
                            group.leave()
                        }
                    }
                    group.notify(queue: .main) {
                        let dropped = urls.sorted { $0.0 < $1.0 }.map(\.1)
                        guard !dropped.isEmpty else { return }
                        model.openPanel(on: metrics.displayID)
                        model.handleFileDrop(dropped)
                    }
                    return true
                }
                .onChange(of: agentDropTargeted) { _, targeted in
                    // The drag reaching the island is the open gesture: unfurl so
                    // the drop lands on the (visible) idle prompt, exactly like a
                    // hover would have.
                    if targeted, !model.isOpen(on: metrics.displayID) {
                        model.openPanel(on: metrics.displayID)
                    }
                }
        }
        .frame(width: metrics.canvasWidth, alignment: islandAlignment)
        .ignoresSafeArea()
        // Round start/end drives the fly-into-notch exit — a snappy spring so the
        // tuck reads as one quick, intentional motion (not a slow drift). Panel
        // fold/expand keeps the gentle in-place fade (the dots and the panel are
        // handing off, not animating "into" anything).
        .animation(.spring(response: 0.34, dampingFraction: 0.78), value: model.thinking)
        .animation(.easeInOut(duration: 0.2), value: model.isOpen(on: metrics.displayID))
        .background(KeyEventCatcher { event in
            PanelKeyHandler(model: model, metrics: metrics, reduceMotion: reduceMotion).handle(event)
        })
    }

    /// True when the key window's first responder is a text field editor — i.e. the
    /// user is typing in the prompt / follow-up / history-filter field. The
    /// answer-state action keys defer to it so ⌘R keeps its normal editing
    /// meaning while a field is focused; only when nothing is being edited
    /// do they act on the answer. An `NSText` field editor is what AppKit installs
    /// as first responder for a focused `NSTextField`/`TextEditor`.
    static func fieldEditorIsFirstResponder() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSText
    }
}

extension NSWindow {
    /// An input method is composing in this window: its text is marked and not
    /// committed yet.
    var isComposingText: Bool { (firstResponder as? NSTextView)?.hasMarkedText() ?? false }
}

extension NSEvent {
    /// No modifier is held. Arrow keys carry `.numericPad` and `.function`,
    /// and Caps Lock is a state, not a chord.
    var isPlainKey: Bool {
        modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock]).isEmpty
    }
}

/// The panel's keyboard: every chord the island, the menu bar card and the
/// Notchi window answer while their window is key. One handler for every
/// surface, so a chord does the same thing wherever the conversation is.
/// `metrics.displayID` says which surface is asking.
@MainActor
struct PanelKeyHandler {
    let model: NotchModel
    let metrics: NotchMetrics
    let reduceMotion: Bool
    /// Closes the window's sidebar when it lies over the conversation.
    var closeSidebar: () -> Bool = { false }

    /// The Notchi window is asking. It keeps its conversation on Esc and has
    /// room for the thread search, like the island.
    private var inWindow: Bool { metrics.displayID == NotchModel.workspaceDisplay }

    private func fieldEditorIsFirstResponder() -> Bool {
        ContentView.fieldEditorIsFirstResponder()
    }

    func handle(_ event: NSEvent) -> Bool {
        // This catcher is installed when the panel is built, so it runs ahead
        // of the Shortcuts recorder's monitor and any chord it consumes never
        // reaches the recorder. While a chord is being recorded the panel
        // ignores the keyboard entirely — including Esc, which the recorder
        // uses to cancel.
        if ShortcutRecording.isActive { return false }
        // A plain key pressed while an input method is composing belongs to the
        // input method: Esc drops the syllables, the arrows and Tab walk its
        // candidates. This catcher runs before the field, so it has to let go.
        let composing = (event.window ?? NSApp.keyWindow)?.isComposingText ?? false
        if composing, event.isPlainKey { return false }
        // The thread search (⌘F on a conversation) owns Esc and ↑/↓ while
        // it is open; Return in its field steps forward on its own.
        if model.threadSearchOpen {
            switch event.keyCode {
            case 53: withAnimation(.easeOut(duration: Tokens.hoverFade)) { model.closeThreadSearch() }; return true
            case 126: model.stepThreadSearch(-1); return true
            case 125: model.stepThreadSearch(1); return true
            default: break
            }
        }
        if NotchModel.threadSearchEnabled,
           AppShortcutStore.matches(.filter, event: event),
           model.mode == .result, !model.turns.isEmpty,
           inWindow || !(metrics.floating && MenuBarChat.takesOver(model)),
           !model.showSettings, !model.showHistory, !model.showWhatsNew {
            withAnimation(.easeOut(duration: Tokens.hoverFade)) { model.openThreadSearch() }
            return true
        }
        // ⌘F in the menu bar card opens the history page with the caret in
        // its search field. A search bar inside the card was too cramped.
        if metrics.floating, !inWindow, MenuBarChat.takesOver(model),
           AppShortcutStore.matches(.filter, event: event) {
            model.presentPage(.history, focusSearch: true)
            return true
        }
        // In Agent, ⌘↵ starts this task and opens its live detail page.
        // Outside Agent it sends the line as ↵ does and pins the panel.
        if ReservedAppShortcut.sendPin.matches(event),
           model.mode == .idle,
           !model.showSettings, !model.showWhatsNew, !model.showHistory,
           model.agentDetailTaskID == nil {
            if model.agentComposeActive {
                return model.submitAgentAndOpenDetail()
            }
            if model.hasText || !model.askComposeImages.isEmpty {
                model.submitAndPin(followUp: false)
                return true
            }
        }
        if ReservedAppShortcut.sendPin.matches(event),
           model.mode == .result, model.hasText || !model.askComposeImages.isEmpty,
           !model.showSettings, !model.showWhatsNew, !model.showHistory,
           model.agentDetailTaskID == nil {
            model.submitAndPin(followUp: true)
            return true
        }
        // ⌥↵ saves the line into the thread without a reply and leaves
        // the prompt on screen (`submitAndStay`). With nothing to save it
        // falls through to the field, where ⌥↵ breaks the line.
        if ReservedAppShortcut.sendOther.matches(event),
           model.mode == .idle, !model.agentComposeActive,
           !model.showSettings, !model.showWhatsNew, !model.showHistory,
           model.agentDetailTaskID == nil,
           model.hasText || !model.askComposeImages.isEmpty {
            model.submitAndStay()
            return true
        }
        // In the follow-up field, ⌥↵ adds the line to the thread on screen
        // without a reply.
        if ReservedAppShortcut.sendOther.matches(event),
           model.mode == .result, model.hasText || !model.askComposeImages.isEmpty,
           !model.threadIsAgentRun,
           !model.showSettings, !model.showWhatsNew, !model.showHistory,
           model.agentDetailTaskID == nil,
           model.saveFollowUpWithoutReply() {
            return true
        }
        // The prompt's two destination switches are customizable too. They
        // stay scoped to the live composer so the same chord remains free in
        // settings, history search, and detached task detail fields.
        if ReservedAppShortcut.cycleIntent.matches(event),
           !model.showSettings, !model.showWhatsNew,
           !model.showHistory, model.agentDetailTaskID == nil,
           fieldEditorIsFirstResponder() {
            if model.mode == .idle {
                if withAnimation(.spring(response: 0.34, dampingFraction: 0.82), {
                    model.confirmSlashCommand()
                }) { return true }
                model.toggleSubmitPanel()
                return true
            }
            if model.mode == .result {
                // Empty follow-up field with a predicted next question:
                // Tab puts it in the field.
                if model.acceptFollowUpSuggestion() { return true }
                if model.hasText { model.toggleSubmitPanel() }
                return true
            }
        }
        if ReservedAppShortcut.bucket.matches(event),
           model.mode == .idle, !model.showSettings, !model.showWhatsNew,
           !model.showHistory, model.agentDetailTaskID == nil,
           fieldEditorIsFirstResponder() {
            model.toggleAgentBucket()
            return true
        }
        // ⌘F opens the history page of the Notchi window with its search field
        // focused (same as the menu bar card). The legacy in-notch
        // immersive Recent list has no filter field, so opening `showHistory`
        // here only stranded the user in the old list view. The debug
        // split-history experiment still hosts its own inline search field.
        if AppShortcutStore.matches(.filter, event: event),
           !model.showSettings, !model.showWhatsNew {
            if DebugFeatureFlags.historySplitView {
                if model.unifiedHistoryCount > 6 {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        if !model.showHistory { model.showHistory = true }
                        model.showHistoryFilter = true
                    }
                    return true
                }
            } else {
                if model.showHistory {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                        _ = model.collapseHistory()
                    }
                }
                model.presentPage(.history, focusSearch: true)
                return true
            }
        }
        // ⌘⇧I summons the agent's quick picker — model + reasoning effort, the
        // compose chip's menu unfolded into a card. It is *not* the model-config
        // card: this chord is the fast dial for the two knobs you actually turn
        // between runs, wherever you are (idle prompt, a settled answer, bucket
        // armed or not). In-app only: a global chord would take ⌘⇧I from every
        // other app. Suppressed over onboarding / what's new / settings — the
        // first two own the body, and settings already carries the chip.
        // keyCode 34 is I.
        //
        // With no agent CLI installed there are no dials to show, so the chord
        // falls back to the cross-provider chat picker rather than opening an
        // empty card.
        if AppShortcutStore.matches(.picker, event: event),
           !model.showSettings, !model.showWhatsNew {
            if model.agentAvailable {
                model.showAgentPicker = true
            } else {
                model.showModelPicker = true
            }
            return true
        }
        // ⌃⇧= splits whatever the panel is showing into its own window —
        // the keyboard twin of the tear-off drag and of the header's
        // `macwindow.on.rectangle` chip. It works on all three detachable
        // faces (a draft prompt, a settled thread, an agent run) because
        // `detachableSession` is the single gate for every route out; when
        // it says nil (settings, what's new, an open recent list) the chord
        // falls through to the system rather than fizzling.
        //
        // Deliberately NOT ⌘-based: the panel's ⌘ chords are all in-place
        // actions on the current answer, and every ⌘⇧ letter is spoken for
        // by the frontmost app underneath. ⌃⇧ is free, and it never
        // collides with text editing in the prompt field — which matters,
        // because pulling out a half-typed draft is this chord's main use.
        // keyCode 24 is `=`.
        if AppShortcutStore.matches(.detach, event: event), !inWindow,
           model.detachableSession != nil {
            model.openDetachedWindow()
            return true
        }
        // ⌘N starts a fresh conversation from anywhere in a thread — the
        // keyboard twin of the ← back chevron, but it fires even mid-typing
        // a follow-up (the ⌘ modifier means it never collides with caret
        // movement or text entry, so unlike bare ← it needn't gate on an
        // empty field). No-op on the idle prompt — already a fresh chat.
        // keyCode 45 is N.
        if AppShortcutStore.matches(.newChat, event: event),
           model.mode != .idle, !model.showSettings, !model.showWhatsNew {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.newChat()
            }
            return true
        }
        // ⌘⇧S captures an interactive screenshot into the active composer.
        if AppShortcutStore.matches(.askScreen, event: event),
           !model.showSettings, !model.showWhatsNew {
            model.captureScreenshotForCurrentComposer()
            return true
        }
        // ⌘D toggles voice dictation into the active composer.
        if AppShortcutStore.matches(.dictate, event: event),
           !model.showSettings, !model.showWhatsNew {
            VoiceInput.shared.toggle(into: model)
            return true
        }
        // ⌘⇧L quotes the selected message text in the next reply.
        if AppShortcutStore.matches(.quote, event: event),
           !model.showSettings, !model.showWhatsNew, !model.showHistory,
           let window = NSApp.keyWindow, SelectionQuote.quoteSelection(in: window) {
            return true
        }
        // ⌘P (and ⌘D) pins/unpins the panel — the keyboard twin of the pin
        // button, which the result header, the idle prompt and the Settings
        // header all carry. Pinned → the panel stays open when the pointer
        // leaves (see NotchModel.collapseOnLeave). Not over What's New (it owns
        // no pin), so that one falls through to the system. keyCode 35 is P, 2 is D.
        if AppShortcutStore.matches(.pin, event: event), !inWindow, model.canTogglePin {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                model.toggleAnswerPin()
            }
            return true
        }
        // ⌘↑ / ⌘↓ on an empty field move the reply to an older or newer message.
        // Marked text is not in `hasText` yet, and the field is not empty then.
        if event.keyCode == 126 || event.keyCode == 125, !composing,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           !model.showSettings, !model.showWhatsNew, !model.showHistory,
           model.agentDetailTaskID == nil, !model.hasText, !model.guideLocksInput {
            if withAnimation(.spring(response: 0.34, dampingFraction: 0.82), {
                model.stepReply(event.keyCode == 126 ? -1 : 1)
            }) { return true }
        }
        // ← / → walk an opened image's pile (see `ImageLightbox`). Consumed
        // only while one is open, so the arrows stay the field editor's
        // everywhere else.
        if event.keyCode == 123, ImageLightboxCenter.shared.step(-1, in: event.window) { return true }
        if event.keyCode == 124, ImageLightboxCenter.shared.step(1, in: event.window) { return true }
        // Esc: if the recent list is open, fold just that back to the input
        // first (one step "out"); only a second Esc closes the whole panel.
        // Mid-request the first Esc stops the reply (below).
        if event.keyCode == 53 {
            // The bot's name is being typed → Esc drops the edit.
            if BotNameEditor.cancel() { return true }
            // An opened image is the topmost thing on the glass → first Esc
            // just puts it back down, before any panel-level step-out.
            if ImageLightboxCenter.shared.dismiss(in: event.window) { return true }
            // A flagged link's confirmation is up → first Esc cancels it.
            if LinkGate.shared.cancel(in: event.window) { return true }
            // Clear confirmation armed → first Esc dismisses just the dialog,
            // before any panel-level step-out / close.
            if model.confirmingClear {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.confirmingClear = false
                }
                return true
            }
            if model.confirmingDisconnect {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.confirmingDisconnect = false
                }
                return true
            }
            if MCPConnectorAuth.shared.pendingThirdPartyConsent != nil {
                withAnimation(.easeOut(duration: 0.16)) {
                    MCPConnectorAuth.shared.pendingThirdPartyConsent = nil
                }
                return true
            }
            // `/` menu up → first Esc drops the command word and the menu with
            // it, landing back on the blank prompt. One step out, like folding
            // the recent list, not a panel close.
            if withAnimation(.spring(response: 0.34, dampingFraction: 0.82), {
                model.dismissSlashMenu()
            }) { return true }
            // The sidebar over the conversation: the first Esc closes it, and
            // an answer being written goes on.
            if closeSidebar() { return true }
            // A reply streaming, or the open agent run working → first Esc
            // stops it; the next one steps out as usual.
            if !model.showSettings {
                if model.isStreaming {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        model.stopStreaming()
                    }
                    return true
                }
                if let id = model.agentDetailTaskID,
                   AgentTaskManager.shared.tasks.first(where: { $0.id == id })?.isRunning == true {
                    _ = AgentTaskManager.shared.cancel(taskID: id)
                    return true
                }
            }
            // A reply or an edit on the composer → first Esc drops it.
            if !model.showSettings, !model.showWhatsNew, !model.showHistory,
               model.activeEditOriginal != nil || model.activeReplyQuote != nil {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                    if model.activeEditOriginal != nil { model.cancelEdit() } else { model.cancelReply() }
                }
                return true
            }
            // Settings open → first Esc folds back to the prompt, not a full
            // close (mirrors the recent-list step-out below). A pushed
            // sub-page (Shortcuts, under About) gets its own step first, so
            // Esc walks the same floors as the header's back pill.
            if model.showSettings {
                if let parent = InlineSettingsView.Section(rawValue: model.settingsSection)?.parent {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.settingsSection = parent.rawValue
                    }
                    return true
                }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.closeSettings()
                }
                return true
            }
            // What's New open → same step-out: first Esc returns to the prompt.
            if model.showWhatsNew {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.closeWhatsNew()
                }
                return true
            }
            if model.showHistory {
                // Stepped Esc while filtering, unwinding the ⌘F summon in reverse:
                //   1. non-empty query  → clear the query (keep the field open)
                //   2. empty query, field up → close just the filter field
                //   3. field down        → fold the list back to the prompt
                // Must run before collapseHistory() — this catcher fires ahead of
                // SwiftUI's own exit handling.
                if !model.historySearchQuery.isEmpty {
                    model.historySearchQuery = ""
                    return true
                }
                if model.showHistoryFilter {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.showHistoryFilter = false
                    }
                    return true
                }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.collapseHistory()
                }
                return true
            }
            // The window keeps its conversation: Esc has nothing left to
            // close there.
            if inWindow { return false }
            // Esc never stops a run or a streaming answer: it closes. The
            // in-flight round finishes detached and lands in Recent.
            model.beginClose(sequenced: !reduceMotion)
            return true
        }
        // ← goes "back" to a fresh conversation from the thread view — also
        // while the answer is still loading/streaming (the back chevron is
        // visible then, and the round finishes detached into Recent). Only
        // when the follow-up field is empty, so a left-arrow while editing
        // still just moves the caret instead of leaving the thread. The
        // agent-detail page renders in `.idle` mode, so admit it explicitly
        // (via agentDetailTaskID) — otherwise ← is dead there and only the
        // header chevron backs out.
        // Not in the Notchi window: it has one conversation to stay in, and
        // there the key threw away the quote being replied to.
        // A *bare* ← only: ⌥←/⌃← are ordinary editing (and recordable) chords,
        // and the settings / what's new pages own no thread to back out of.
        if event.keyCode == 123,
           SummonHotKey.carbonModifiers(from: event.modifierFlags) == 0,
           !model.showSettings, !model.showWhatsNew,
           (model.mode != .idle && !inWindow) || model.agentDetailTaskID != nil,
           !model.hasText {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.newChat()
            }
            return true
        }
        return false
    }
}

/// The measured natural widths of the copy-sense EARS — the content on each
/// side of the hardware notch. Reported up to `NotchIsland`, which adds the ear
/// insets and sizes/slides the island so each shoulder hugs its own content
/// (a different length in every language and stage) while the black center
/// stays fused to the physical camera housing.
struct SenseEarWidths: Equatable {
    var left: CGFloat = 0
    var right: CGFloat = 0
}

private struct SenseEarWidthsKey: PreferenceKey {
    static let defaultValue = SenseEarWidths()
    static func reduce(value: inout SenseEarWidths, nextValue: () -> SenseEarWidths) {
        let next = nextValue()
        value = SenseEarWidths(left: max(value.left, next.left),
                               right: max(value.right, next.right))
    }
}

/// The copy-sense rest content, in the two-eared compact idiom (the Dynamic
/// Island's): nothing can sit ON the camera housing — on a notched Mac those
/// pixels physically don't exist — so the hint splits across the shoulders the
/// flex opens on each side of it. Left ear: what will happen ("设提醒" / "Set
/// Reminder"), then the write's dots, then the one-word verdict — the same slot
/// the busy dots use, so "working" always lives left of the notch. Right ear:
/// the key to press ("⌘C"), following the macOS menu convention of label left,
/// shortcut right; it folds shut the moment the offer is consumed. Each ear is
/// a pinned slot — content can never slide under the camera by construction.
private struct ClipboardSenseEars: View {
    let sense: NotchModel.ClipboardSense
    /// The drawn hardware-notch width the ears flank (content-free gap).
    let notchWidth: CGFloat
    /// The island's current ear slots (content + insets, animated by the
    /// island's own settle) — the ears lay out inside exactly these.
    let earLeft: CGFloat
    let earRight: CGFloat

    private var isHinting: Bool { sense.isOffer }

    /// A stable identity per visual stage, so SwiftUI transitions between stages
    /// (and not between, say, a note hint and a reminder hint's shared text).
    private var stageKey: String {
        switch sense {
        case .idle: return "idle"
        case .hinting(let p): return "hint-\(p.rawValue)"
        case .saving: return "saving"
        case .saved: return "saved"
        case .done(let emoji): return "done-\(emoji)"
        case .failed: return "failed"
        }
    }

    /// The destination's colour, read straight off the stage — Ask blue, Note
    /// yellow, Remind orange, the same faces the Recent chips and the composer
    /// wear (`Panel.leafInk`). A failure has no destination left to name, so it
    /// falls back to plain ink.
    private var ink: Color {
        sense.destinationInk ?? Tokens.text3
    }

    private var isDone: Bool {
        if case .done = sense { return true }
        return false
    }

    /// Eyes on the offer while it stands, busy while the write runs, then the
    /// write's verdict.
    private var faceExpression: NotchiFace.Expression {
        switch sense {
        case .saving: return .think
        case .saved: return .saved
        case .failed: return .alert
        default: return .offer
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left ear — Notchi's face at the outer edge, then the outcome
            // phrase, the dots, the verdict.
            HStack(spacing: 0) {
                // A handled copy: the model's emoji answers in the eyes' place.
                // The eyes close, and the emoji grows in where they were; going
                // back, it fades and the eyes open.
                ZStack {
                    if case .done(let emoji) = sense {
                        // Eye-sized, with the ear's own margin around it.
                        Text(emoji)
                            .font(.system(size: 11))
                            .frame(width: NotchiFace.slotWidth)
                            .transition(.asymmetric(
                                insertion: .modifier(active: SoftResolve(progress: 1),
                                                     identity: SoftResolve(progress: 0))
                                    .animation(.smooth(duration: 0.34).delay(0.1)),
                                removal: .modifier(active: SoftResolve(progress: 1),
                                                   identity: SoftResolve(progress: 0))
                                    .animation(.smooth(duration: 0.22))))
                    } else {
                        NotchiFace(expression: faceExpression)
                            .transition(.asymmetric(
                                insertion: .modifier(active: LidShut(progress: 1),
                                                     identity: LidShut(progress: 0))
                                    .animation(.smooth(duration: 0.3).delay(0.12)),
                                removal: .modifier(active: LidShut(progress: 1),
                                                   identity: LidShut(progress: 0))
                                    .animation(.smooth(duration: 0.14))))
                    }
                }
                .animation(.smooth(duration: 0.3), value: isDone)
                ZStack {
                    leftStage
                        .id(stageKey)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
                .animation(.easeInOut(duration: 0.22), value: stageKey)
                .padding(.leading, NotchIsland.faceTextGap)
                .padding(.trailing, NotchIsland.earTextPad)
            }
            .frame(width: earLeft, alignment: .leading)

            // The camera gap — content-free by construction.
            Color.clear.frame(width: notchWidth)

            // Right ear — the key to press, only while the offer stands.
            ZStack {
                if isHinting {
                    // The key stays a step behind the phrase it belongs to —
                    // same hue, less of it, so the shortcut reads as the
                    // footnote and not a second announcement.
                    earText("⌘C", color: ink.opacity(0.55))
                        .background(GeometryReader { proxy in
                            Color.clear.preference(
                                key: SenseEarWidthsKey.self,
                                value: SenseEarWidths(right: proxy.size.width))
                        })
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: isHinting)
            .frame(width: earRight)
        }
        .frame(minHeight: 22)
    }

    @ViewBuilder
    private var leftStage: some View {
        Group {
            switch sense {
            case .hinting(let panel):
                earText(panel == .chat ? L("sense.ask")
                        : panel == .reminder ? L("sense.reminder") : L("sense.note"),
                        color: ink)
            case .saving, .saved, .done, .failed, .idle:
                // The write is told by the eyes alone: thinking, a nod, a shake.
                EmptyView()
            }
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key: SenseEarWidthsKey.self,
                                   value: SenseEarWidths(left: proxy.size.width))
        })
    }

    /// Deliberately faint — a hint, not an announcement. `fixedSize` so the
    /// text NEVER truncates: while its slot is still settling it overflows
    /// (hidden by the island's clip) instead of drawing half a line.
    private func earText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.sf(Tokens.TypeSize.meta, weight: .regular))
            .tracking(0.3)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
    }
}

/// A finished background task, shown on the resting notch for a few seconds
/// in place of the system banner: an Ask round that finished after the panel
/// folded, or an agent run. `show` returns false when the notch can't show it
/// (panel open, live activity off, screen locked), and the caller posts the
/// banner instead.
@MainActor
final class RestingResult: ObservableObject {
    static let shared = RestingResult()

    struct Item: Equatable {
        let id = UUID()
        let text: String
        let failed: Bool
        var kind: Kind = .task
    }

    /// `.license`: a license landed (`LicensePrompt`). The ear carries a line
    /// next to Notchi's nod instead of the nod alone. `.message`: Notchi wrote
    /// to the user on its own (`ProactiveEngine`); the ear carries the item's
    /// title next to the eyes, and stays longer.
    enum Kind: Equatable { case task, license, message }

    @Published private(set) var item: Item?
    weak var model: NotchModel?

    /// How long the result stays on the notch.
    private static let hold: TimeInterval = 3
    /// A message is read, not glanced at.
    private static let messageHold: TimeInterval = 6
    private var clearWork: DispatchWorkItem?

    @discardableResult
    func show(_ text: String, failed: Bool, kind: Kind = .task) -> Bool {
        guard let model, !model.open, model.liveActivityEnabled, !Self.screenLocked,
              NotchMode.isEnabled, !PrimaryMode.resolvesToMenuBar
        else { return false }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty else { return false }
        item = Item(text: line, failed: failed, kind: kind)
        clearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.item = nil }
        clearWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (kind == .message ? Self.messageHold : Self.hold), execute: work)
        return true
    }

    func dismiss() {
        clearWork?.cancel()
        item = nil
    }

    static var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }
}

/// The resting notch's background-work readout: Notchi alone, no text.
/// Running: NotchiMark on the left shoulder, playing the same mood as the
/// panel's wait line. Finished: the eyes' verdict for a few seconds
/// (`RestingResult`), then the ears fold flat.
private struct BackgroundWorkEars: View {
    enum Stage: Equatable {
        case running(mood: NotchiMark.Mood)
        case finished(failed: Bool)
        case licensed
        case message(String)
    }
    let stage: Stage
    /// The drawn hardware-notch width the ears flank (content-free gap).
    let notchWidth: CGFloat
    /// The island's current ear slots (content + insets, animated by the
    /// island's own settle) — the ears lay out inside exactly these.
    let earLeft: CGFloat
    let earRight: CGFloat

    private var isFinished: Bool {
        if case .running = stage { return false }
        return true
    }

    private var markMood: NotchiMark.Mood {
        if case .running(let mood) = stage { return mood }
        return .composing
    }

    private var markFinale: NotchiFinale? {
        if case .finished(let failed) = stage { return failed ? .alert : .saved }
        return nil
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left ear — NotchiMark, or the finished verdict, at the outer edge.
            HStack(spacing: 0) {
                ZStack {
                    switch stage {
                    case .running, .finished:
                        // One mark for both: when the work ends, the shapes
                        // flow from the form they are in into the verdict.
                        NotchiMark(mood: markMood, eyeHeight: 8, finale: markFinale)
                            .transition(.opacity)
                    case .licensed:
                        RestingLicenseEar()
                            .transition(.opacity)
                    case .message(let text):
                        RestingMessageEar(text: text)
                            .transition(.opacity)
                    }
                }
                .frame(minWidth: NotchiFace.slotWidth, alignment: .leading)
                .animation(.smooth(duration: 0.3), value: isFinished)
            }
            .frame(width: earLeft, alignment: .leading)

            // The camera gap — content-free by construction.
            Color.clear.frame(width: notchWidth)

            Color.clear.frame(width: earRight)
        }
        .frame(minHeight: 22)
    }
}

/// The continuous black→glass island that grows out of the notch.
struct NotchIsland: View {
    /// Folded, only the changes in `NotchModel.foldedIslandChanges` redraw it.
    /// A model value read below that shows on the folded island, or keys one of
    /// its animations, belongs in that list.
    @IslandObserved var model: NotchModel
    /// Agent runs, read for the running work's mood. Not observed: the ears
    /// show for a finished result only (`busy`), and a run's progress changes
    /// nothing here.
    private var agentManager: AgentTaskManager { .shared }
    /// The update card the resting notch unfolds into (`UpdatePrompt`).
    @ObservedObject private var updatePrompt = UpdatePrompt.shared
    /// The license card the resting notch unfolds into (`LicensePrompt`).
    @ObservedObject private var licensePrompt = LicensePrompt.shared
    /// A finished task the resting notch shows for a few seconds.
    @ObservedObject private var restingResult = RestingResult.shared
    @Environment(\.notchMetrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The floating card follows the system into light mode; the island stays dark.
    @ObservedObject private var systemAppearance = SystemAppearance.shared
    @ObservedObject private var look = AppearanceStore.shared

    /// How far the black bleeds above the screen's top edge, guaranteeing no gap.
    /// None on the floating card, which does not touch the edge.
    private var topBleed: CGFloat { metrics.floating || capsule ? 0 : 6 }

    /// The notch-less style, read live so a Settings change redraws every panel.
    @AppStorage("notchlessStyle") private var notchlessStyleRaw = NotchlessStyle.capsule.rawValue

    /// Whether this screen uses the floating capsule style at rest.
    private var usesCapsuleStyle: Bool {
        !metrics.hasHardwareNotch && !metrics.floating
            && (NotchlessStyle(rawValue: notchlessStyleRaw) ?? .capsule) == .capsule
    }

    /// The glass capsule (`NotchlessStyle.capsule`): on a screen with no
    /// camera housing, the island floats `capsuleGap` below the top edge as a
    /// capsule instead of hanging from it as a black notch.
    /// Idle rest only: open, unfolded into a prompt card, or showing ears
    /// (work, copy sense), it morphs directly into the notch in one continuous
    /// spring with no two-stage pause.
    private var capsule: Bool {
        if let held = derived.held { return held.capsule }
        return usesCapsuleStyle && !isOpen && !showsPrompt && !busy && !sensing
    }

    /// The resting zone's height: the capsule's own, or the black zone's.
    private var zoneHeight: CGFloat {
        capsule ? NotchMetrics.capsuleHeight : metrics.restHeight
    }

    /// The resting capsule on a screen whose menu bar is hidden, with the
    /// pointer away from it.
    private var capsuleHidden: Bool {
        guard capsule, let id = metrics.displayID else { return false }
        return model.menuBarHiddenDisplays.contains(id) && !peeking
    }

    /// The capsule's hover and click area: wider than the capsule, from the
    /// screen's top edge (above the capsule's gap) down the menu bar's height.
    private var capsuleHitArea: CapsuleHitArea {
        CapsuleHitArea(width: NotchMetrics.capsuleHoverWidth,
                       top: -NotchMetrics.capsuleGap,
                       height: max(metrics.restHeight, NotchMetrics.capsuleGap + NotchMetrics.capsuleHeight))
    }

    /// The resting width: the capsule's own, or the notch's.
    private var restWidth: CGFloat {
        capsule ? NotchMetrics.capsuleWidth : metrics.restWidth
    }

    /// The peek dilates the capsule about its centre; the notch hinges off
    /// the bezel.
    private var peekAnchor: UnitPoint { capsule ? .center : .top }

    /// The copy-sense ears' measured content widths (via `SenseEarWidthsKey`),
    /// so each shoulder of the flex fits its own content — the phrase/dots/
    /// verdict on the left, the ⌘C key on the right — in whatever language and
    /// stage is showing.
    @State private var senseEarContent = SenseEarWidths()

    /// Breathing room on each side of an ear's content.
    private let senseEarPad: CGFloat = 11

    /// The left ear's text sits between Notchi's face and the camera: this far
    /// from the face, `earTextPad` from the housing.
    static let faceTextGap: CGFloat = 4
    static let earTextPad: CGFloat = 11

    /// The left ear's width around `content`: face, gap, text, pad.
    private func faceEar(_ content: CGFloat) -> CGFloat {
        NotchiFace.slotWidth + Self.faceTextGap + content + Self.earTextPad
    }

    /// The transient "entry kick" — the cursor's momentum, absorbed by the
    /// glass. Set to a small displacement in the direction of approach the
    /// instant the island opens, then released to zero on an underdamped
    /// spring, so the form gets gently shoved and settles back. Deliberately
    /// subtle: the island is hinged to the bezel, so this reads as the material
    /// giving, never as the island flying around.
    @State private var kick = EntryKick.zero

    /// THIS screen's open state — gated on `activeDisplay` so hovering one
    /// screen's notch never unfurls the islands on the others. Read this, not
    /// `model.open` (including the animation `value:`s — a display *switch* flips this while `model.open` stays true,
    /// and the fold/unfurl must still animate).
    private var isOpen: Bool {
        derived.held?.isOpen ?? model.isOpen(on: metrics.displayID)
    }

    /// The states the island's sizes, corners, ears and scales all read, some
    /// of them dozens of times in one evaluation of `body`, and each out of the
    /// ones before it. Worked out once as `body` begins and dropped when it
    /// ends: a gesture's or a layout's closure, which runs later, reads the
    /// model as it is then.
    private final class Derived {
        struct Held {
            let isOpen, showsPrompt, busy, sensing, capsule: Bool
        }
        var held: Held?
    }
    @State private var derived = Derived()

    /// The update card, when it is up on THIS screen's resting notch.
    private var promptShowing: UpdatePrompt.Showing? {
        guard !isOpen, let showing = updatePrompt.showing,
              showing.display == metrics.displayID else { return nil }
        return showing
    }

    /// The license offer, when it is up on THIS screen's resting notch.
    private var licenseShowing: CGDirectDisplayID? {
        guard !isOpen, promptShowing == nil, let display = licensePrompt.offerDisplay,
              display == metrics.displayID else { return nil }
        return display
    }

    /// The "license is active" strip, when it is up on THIS screen's resting notch.
    private var activatedShowing: Bool {
        !isOpen && promptShowing == nil && licenseShowing == nil
            && licensePrompt.activatedDisplay == metrics.displayID
    }

    /// Any card. All are drawn at the same width on the same glass.
    private var showsPrompt: Bool {
        if let held = derived.held { return held.showsPrompt }
        return promptShowing != nil || licenseShowing != nil || activatedShowing
    }

    /// True when the panel is fully closed (on every display) and background
    /// work has just finished — a detached Ask round, or an agent run. The
    /// resting notch flexes into the work ears to show the verdict. Running
    /// work shows nothing on the resting notch. Gated on the GLOBAL `open`, not this display's `isOpen`: while the
    /// panel is open anywhere the work is on screen there, and the other
    /// displays' resting notches shouldn't claim it.
    private var busy: Bool {
        if let held = derived.held { return held.busy }
        return !model.open && !showsPrompt && model.liveActivityEnabled
            && restingResult.item != nil
    }

    /// An agent run the resting notch reports. Whether it shows AT ALL is
    /// `busy`'s call — Settings → Appearance ("Live activity") mutes every
    /// background flex globally; the run keeps going, the card and the finish
    /// notification are untouched, the collapsed notch just doesn't flex.
    private var agentRunning: Bool {
        agentManager.isRunning
    }

    /// What the work ears show. A finished result outranks running work for
    /// its few seconds, so a run that ends while another continues still
    /// reports itself.
    private var workStage: BackgroundWorkEars.Stage {
        if let item = restingResult.item {
            switch item.kind {
            case .license: return .licensed
            case .message: return .message(item.text)
            case .task: return .finished(failed: item.failed)
            }
        }
        return .running(mood: busyMood)
    }

    /// NotchiMark's mood for the running work: the same mood the panel's wait
    /// line plays. An agent run outranks the chat round (the longer, heavier
    /// task defines the notch's mood).
    private var busyMood: NotchiMark.Mood {
        if agentRunning {
            let running = agentManager.runningTasks
            let activity = (running.last(where: { $0.activity != nil }) ?? running.first)?.activity
            return Self.agentMood(for: activity)
        }
        return NotchiMark.Mood(model.backgroundOrb)
    }

    /// Map the agent's activity line to a mood by the kind of action.
    static func agentMood(for activity: String?) -> NotchiMark.Mood {
        guard let activity, !activity.isEmpty else { return .working }
        if activity.hasPrefix("Searching ") || activity.hasPrefix("Reading ") { return .searching }
        if activity == L("agent.thinking") { return .composing }
        return .working
    }

    /// True when the resting notch is offering (or narrating) a clipboard
    /// capture. Gated on the GLOBAL `open` like `busy`, and yields to the busy
    /// ears — an in-flight answer outranks a copy hint for the one strip.
    private var sensing: Bool {
        if let held = derived.held { return held.sensing }
        return !model.open && !showsPrompt && !busy && model.clipboardSense != .idle
    }

    /// The resting notch's LEFT flex — the busy verb, or the copy-sense left ear
    /// (phrase → dots → verdict), sized to its measured content. The occupants
    /// never coexist (`sensing` yields to `busy`).
    private var earLeft: CGFloat {
        let content = earLeftContent
        return content > 0 ? content + drawnEdgeInset : 0
    }

    private var earRight: CGFloat {
        let content = earRightContent
        return content > 0 ? content + drawnEdgeInset : 0
    }

    /// On a screen without a camera housing the island draws its own shoulder
    /// flares, which pull each straight side in by `topFlare` at the top. The
    /// ears get that much extra room, padded on the outer edge, so their
    /// content keeps the same margin it has inside a hardware notch instead of
    /// running up against the curve.
    private var drawnEdgeInset: CGFloat {
        metrics.hasHardwareNotch ? 0 : min(Tokens.notchShoulderFlare, zoneHeight / 2)
    }

    private var earLeftContent: CGFloat {
        if busy {
            if restingResult.item?.kind == .license {
                return faceEar(RestingLicenseEar.textWidth)
            }
            if let item = restingResult.item, item.kind == .message {
                return faceEar(RestingMessageEar.textWidth(item.text))
            }
            // The ear is just the mark.
            return NotchiFace.slotWidth + 6
        }
        if sensing {
            // A write narrated by the eyes alone carries no text: the ear is
            // just the face.
            return senseEarContent.left > 0
                ? faceEar(senseEarContent.left) : NotchiFace.slotWidth + 6
        }
        return 0
    }

    /// The resting notch's RIGHT flex — nothing while work runs, or the
    /// copy-sense ⌘C ear while the offer stands (it folds shut on
    /// confirm).
    private var earRightContent: CGFloat {
        if busy { return 0 }
        guard sensing, senseEarContent.right > 0 else { return 0 }
        return senseEarContent.right + senseEarPad * 2
    }

    /// Whether the click level's flex is raised for THIS island (scoped to this
    /// display so the pointer on one screen doesn't nudge the others). Deliberately
    /// free of `isOpen`: it is the key the peek animation is scoped to, and if it
    /// flipped on the open edge the peek's own spring would fire on that
    /// transaction and take the unfurl with it. The rendered swell is what
    /// collapses on the open (`peekScaleX`/`peekScaleY` read `isOpen`), so it
    /// merges into the expansion on the open spring; the flag itself is retired a
    /// tick later by the peek watch, with nothing left on screen to move.
    private var peeking: Bool {
        model.isPeeking(on: metrics.displayID)
    }

    /// The click level's acknowledgement, as a scale on the composited island —
    /// deliberately NOT a layout change. Growing the frame and the corner radius
    /// re-laid out the island and rebuilt the whole glass stack (native glass
    /// region, the blurred shadow's cached texture, the rim stroke, the
    /// compositing group) on every frame — for a move of a few points, which
    /// layout then quantizes to whole pixels, so the flex crept across three or
    /// four pixel steps instead of gliding. A scale is a GPU transform:
    /// sub-pixel, no relayout, nothing re-rendered.
    ///
    /// The two axes are scaled SEPARATELY, and neither is `hoverPeekOut / width`.
    /// A single uniform scale grows a wide, flat shape almost entirely sideways —
    /// 10pt across, 4pt down — which reads as the notch stretching into its busy
    /// ears, not as it leaning out toward you. These two put the same `hoverPeekOut`
    /// on every exposed edge instead: the island dilates, so the gesture has no
    /// direction of its own beyond "out".
    private var peekScaleX: CGFloat {
        guard peeking, !isOpen, !showsPrompt else { return 1 }
        let w = max(width, 1)
        if capsule { return (w + 8) / w }
        // Measured at the body's STRAIGHT sides, not at its top edge. The peek
        // flare carves `topFlare` off each side of the drawn form, so the plain
        // `(width + out * 2) / width` scale landed those sides back exactly
        // where they rested — every point of the dilation went into the
        // shoulders and the island read as growing straight down. Scaling
        // against the flared body puts the real `hoverPeekOut` on each side;
        // the shoulders reach a touch further and taper back in, which is the
        // bezel transition they exist for.
        return (w + NotchModel.hoverPeekOut * 2) / max(w - topFlare * 2, 1)
    }

    private var peekScaleY: CGFloat {
        guard peeking, !isOpen, !showsPrompt else { return 1 }
        let h = max(zoneHeight, 1)
        // The thin capsule dilates about its centre by 1.5pt top and bottom so
        // it stays comfortably inside the menu bar without looking puffy.
        if capsule { return (h + 3) / h }
        return (h + NotchModel.hoverPeekOut) / h
    }

    /// Where the island's top-center scale anchor falls inside the resting zone's
    /// own box — the zone is `topBleed` taller than the island it sits in, and its
    /// top hangs that far above the screen edge the outer scale hinges on. The
    /// camera dot and the ears counter-scale about THIS point, which is what keeps
    /// the drawn lens on the physical camera while the shell dilates around it.
    private var peekContentAnchor: UnitPoint {
        if capsule { return .center }
        return UnitPoint(x: 0.5, y: topBleed / max(metrics.restHeight + topBleed, 1))
    }

    /// True when a click on the resting island is the open gesture. Only then is
    /// the tap target armed: mounting it unconditionally would make the resting
    /// notch swallow clicks on every level, and on a virtual notch (drawn over an
    /// external screen's menu bar) those clicks belong to the menu bar.
    private var clickToOpenArmed: Bool {
        !isOpen && !showsPrompt && model.hoverSensitivity.opensOnClickOnly
    }

    /// `openWidth` for this panel. Settings keeps its full width on the floating
    /// card: its category column and fixed-width dialogs are laid out for it.
    private var panelWidth: CGFloat {
        if model.showSettings { return model.openWidth }
        // The floating card: a narrow idle prompt, a wider thread page.
        if metrics.floating, !model.showWhatsNew {
            return model.mode == .idle ? NotchMetrics.floatingIdleWidth : NotchMetrics.floatingWidth
        }
        return model.openWidth * metrics.widthScale
    }

    private var width: CGFloat {
        // The floating card has no resting form. Holding the open width at rest
        // makes the open grow it downward only.
        if metrics.floating { return panelWidth }
        // Open: the body keeps `openWidth`; the frame carries the two shoulder
        // flares on top of it, so the form's straight sides land exactly where
        // they always did and only the top edge reaches wider (see `topFlare`).
        if isOpen { return model.openWidth + topFlare * 2 }
        if showsPrompt { return UpdatePromptCard.width + topFlare * 2 }
        return restWidth + earLeft + earRight
    }

    /// The expanded panel keeps its own round corner; the notch keeps the
    /// hardware's. The peek's dilation is a non-uniform scale that stretches the
    /// drawn corner along with everything else, so the resting radius is passed
    /// pre-shrunk by the mean of the two axes — the *rendered* corner then holds
    /// at `notchRestRadius` through the flex instead of fattening a point.
    private var bottomRadius: CGFloat {
        if isOpen || showsPrompt || metrics.floating { return Tokens.Radius.shell }
        let rest = capsule ? NotchMetrics.capsuleHeight / 2 : Tokens.notchRestRadius
        return rest / ((peekScaleX + peekScaleY) / 2)
    }

    /// The concave shoulders the expanded panel melts into the menu bar with —
    /// the hardware cutout's own transition, which the resting island gets for
    /// free by sitting inside it but the expanded form has to draw for itself.
    /// Zero at rest: there the island IS the cutout, so nothing should reach
    /// past it (see `NotchMetrics.restWidth`).
    /// Clamped to the black zone's own height so the curve always lives inside
    /// it: the resting height varies by machine and by screen (a 33pt cutout on
    /// this Mac, a taller one on a 16", a 24pt menu bar on an external display).
    private var topFlare: CGFloat {
        let cap = metrics.restHeight / 2          // never eat the black zone
        // The floating card and the capsule meet no screen edge, so they have
        // no shoulder to draw.
        if metrics.floating || capsule { return 0 }
        if isOpen || showsPrompt { return min(Tokens.notchShoulderFlare, cap) }
        // No cutout on this screen (external display, non-notched Mac): the drawn
        // island IS the notch, so it has to carry the transition itself — always,
        // not just while dilating. There's no hardware curve here to inherit.
        if !metrics.hasHardwareNotch { return min(Tokens.notchShoulderFlare, cap) }
        // The click level's hover dilation pushes the island past the cutout on
        // both sides, so it stops inheriting the hardware's transition and owes
        // one of its own — the SAME shoulder the expanded panel draws, not a
        // smaller one. A shoulder scaled down to the peek's own 5pt of travel
        // has nothing to sweep through and reads as a little black tab stuck on
        // each top corner; at full size it's the curve the panel melts into the
        // menu bar with, just on a smaller form. `peekScaleX` scales against the
        // flared body, so the straight sides still land exactly `hoverPeekOut`
        // out and only the shoulders reach further.
        if peeking { return min(Tokens.notchShoulderFlare, cap) }
        return 0
    }

    /// The island's shape at this instant. Built in one place so the clip, the
    /// rim, the glass material and the hit area can never disagree — and so the
    /// flare animates on the open spring with the bottom radius.
    private var islandShape: NotchShape {
        NotchShape(bottomRadius: bottomRadius, topRadius: topFlare,
                   topCornerRadius: topCornerRadius)
    }

    /// The floating card rounds its top corners as much as its bottom ones.
    private var topCornerRadius: CGFloat {
        // The capsule's top corners follow its bottom ones: round ends at rest,
        // the shell's radius open.
        if capsule { return bottomRadius }
        return metrics.floating ? Tokens.Radius.shell : 0
    }

    /// The body's exit on close. It shrinks toward the notch, anchored at its top
    /// edge, down to the resting notch's width, on the same transaction as the
    /// shell's retract, so its width follows the shell's width through the whole
    /// spring. Blur and fade lag the shrink (see `FoldIntoNotch`), so the content
    /// stays readable for most of the retract and is gone by the time the shell
    /// reaches rest. Reduce Motion keeps a plain fade.
    private var foldIntoNotch: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let scale = min(1, restWidth / max(panelWidth, 1))
        return .modifier(active: FoldIntoNotch(progress: 1, endScale: scale),
                         identity: FoldIntoNotch(progress: 0, endScale: scale))
    }

    var body: some View {
        derived.held = nil
        derived.held = .init(isOpen: isOpen, showsPrompt: showsPrompt, busy: busy, sensing: sensing, capsule: capsule)
        defer { derived.held = nil }
        return surface
    }

    @ViewBuilder
    private var surface: some View {
        if metrics.floating, MenuBarChat.takesOver(model) {
            menuBarChat
        } else {
            // Pin SwiftUI's colorScheme explicitly alongside `NotchPanel`'s
            // `.darkAqua` appearance: in system Light Mode, `NSHostingView` can
            // momentarily or persistently re-seed `\.colorScheme` from
            // `NSApp.effectiveAppearance` (`.aqua`), flipping `Tokens.adaptive`
            // ink to dark charcoal and `IslandRim` to `lightRim` over dark glass.
            islandBody
                .environment(\.colorScheme, .dark)
        }
    }

    /// The card's chat (`MenuBarChat`): no panel of its own, pinned to the
    /// canvas's trailing edge like the card, with the island's frame and hover
    /// bookkeeping.
    private var menuBarChat: some View {
        MenuBarChat(model: model, isOpen: isOpen)
            .environment(\.surfaceAsleep, !isOpen)
            .environment(\.colorScheme, systemAppearance.colorScheme)
            .environment(\.menuCardLight, !systemAppearance.isDark)
            .environment(\.textScale, look.textScale)
            .linkGateHost(active: isOpen, floating: true)
            .thirdPartyConsentHost(active: isOpen, floating: true, trailingInset: MenuBarChat.trailingSlack)
            .imageLightboxHost(floating: true)
            .notchTooltipClipBox()
            .background(GeometryReader { proxy in
                Color.clear
                    .onAppear { model.registerIslandFrame(proxy.frame(in: .global), for: metrics.displayID) }
                    .onChange(of: proxy.frame(in: .global)) { _, frame in
                        model.registerIslandFrame(frame, for: metrics.displayID)
                    }
            })
            .onHover { inside in
                model.pointerInside = inside
                if inside {
                    model.hoverEntered(on: metrics.displayID,
                                       velocity: MouseVelocityTracker.shared.entryVelocity())
                } else {
                    model.collapseOnLeave(from: metrics.displayID, sequenced: !reduceMotion)
                }
            }
            .padding(.trailing, menuBarChatTrailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// The chat column is wider than its bubbles, which are leading-aligned.
    /// With the card set to the right (`MenuBarCardPlacement.right`) the
    /// column's empty trailing part goes past the canvas edge, so the bubbles
    /// end `floatingInset` from the screen's right edge.
    private var menuBarChatTrailing: CGFloat {
        // The side pages sit in the bubbles' column too, so the card keeps one
        // right edge whichever page shows.
        guard metrics.displayID == NotchModel.menuBarCardDisplay,
              MenuBarCardPlacement.current == .right else {
            return NotchMetrics.floatingInset
        }
        return NotchMetrics.floatingInset - MenuBarChat.trailingSlack
    }

    private var islandBody: some View {
        // The island sizes its HEIGHT to its content (the constant black zone +,
        // when open, the glass body). We deliberately do NOT pin height to a
        // measured value — that creates a clip↔measure deadlock. Width is the
        // only explicit dimension; height follows the VStack intrinsically, and
        // the layout `.animation` springs the grow/shrink.
        VStack(spacing: 0) {
            // Constant black "hardware" zone with the camera dot. It overshoots
            // the screen's top edge by `topBleed` so the black always reaches the
            // very top — no sliver of wallpaper between the bezel and the form.
            ZStack {
                // No camera dot on screens without a real camera housing — a
                // fake lens on an external monitor reads as a smudge, not charm.
                if !isOpen, !showsPrompt, metrics.hasHardwareNotch {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color(white: 0.17), Color(white: 0.02)],
                                center: UnitPoint(x: 0.35, y: 0.30),
                                startRadius: 0, endRadius: 5
                            )
                        )
                        .frame(width: 7, height: 7)
                        // Uneven ears shift the island's center off the notch
                        // zone's center by (L−R)/2 — push the lens dot back by
                        // exactly that so it never drifts off the physical
                        // camera, whatever mix of ears is out.
                        .offset(x: (earLeft - earRight) / 2, y: topBleed / 2)
                }

                // The background-work readout, in the two-eared idiom: while
                // work runs, NotchiMark on the left shoulder and, after a
                // while, the clock or task count on the right; when a task
                // finishes, its verdict and title for a few seconds, then the
                // ears fold flat again. It all lives inside the island's own black
                // zone — one material, one form — which is what makes the flex
                // read as the notch working, not as a badge stuck beside it.
                if busy {
                    BackgroundWorkEars(
                        stage: workStage,
                        notchWidth: restWidth,
                        earLeft: max(0, earLeft - drawnEdgeInset),
                        earRight: max(0, earRight - drawnEdgeInset))
                        .padding(.leading, earLeft > 0 ? drawnEdgeInset : 0)
                        .padding(.trailing, earRight > 0 ? drawnEdgeInset : 0)
                        .offset(y: topBleed / 2)
                        .transition(.opacity)
                }

                // The copy-sense ears: the copied text read as a note/reminder,
                // and the notch is offering to file it. Both shoulders extend at
                // once — the outcome phrase on the left, the ⌘C key on the right
                // (menu convention: label left, shortcut right) — and the camera
                // gap between them is content-free by construction, so text can
                // never slide under the housing and render half-hidden.
                if sensing {
                    ClipboardSenseEars(sense: model.clipboardSense,
                                       notchWidth: restWidth,
                                       earLeft: max(0, earLeft - drawnEdgeInset),
                                       earRight: max(0, earRight - drawnEdgeInset))
                        .padding(.leading, earLeft > 0 ? drawnEdgeInset : 0)
                        .padding(.trailing, earRight > 0 ? drawnEdgeInset : 0)
                        .offset(y: topBleed / 2)
                        .transition(.opacity)
                }
            }
            .frame(height: zoneHeight + topBleed)
            // Undo the click level's dilation for the zone's *contents*: the shell
            // grows, the camera lens and the ears hold still. Exact inverse about
            // the same point in space, on the same transaction as the outer scale.
            .scaleEffect(x: 1 / peekScaleX, y: 1 / peekScaleY, anchor: peekContentAnchor)

            // The glass body unfurls below the notch zone when open. On the way out
            // the content stays on screen and shrinks into the notch together with
            // the shell: `model.closing` first pulls it in a few percent (the
            // close has visibly started), then `beginClose` drops `open` and the
            // removal transition scales it toward the notch on the shell's own
            // retract spring, blurring and fading as it goes, so the retract never
            // plays as an empty black slab.
            if isOpen {
                NotchBody(model: model)
                    // The shoulders widen the FRAME, not the content box — pad
                    // them back off so the body lays out in exactly `openWidth`,
                    // flush with the form's straight sides.
                    .padding(.horizontal, topFlare)
                    .modifier(LayerScale(to: model.closing && !reduceMotion ? 0.97 : 1).ignoredByLayout())
                    .animation(.easeOut(duration: NotchModel.closeAnticipation), value: model.closing)
                    // The pre-tear feel: the body gives a few points toward the
                    // pull (tanh-saturated), so the glass reads as grabbed
                    // before the window tears free. Release springs it home on
                    // `detachDragEnded`'s transaction.
                    .offset(detachLean)
                    .opacity(model.detachDrag == nil ? 1 : 0.94)
                    .transition(.asymmetric(insertion: .opacity, removal: foldIntoNotch))
            }

            // The update card, unfolded from the resting notch without opening
            // the panel: no focus is taken and the app stays in the background.
            if let showing = promptShowing {
                UpdatePromptCard(showing: showing)
                    .padding(.horizontal, topFlare)
                    .transition(.asymmetric(
                        insertion: .opacity,
                        removal: .opacity.combined(with: .scale(scale: 0.92, anchor: .top))))
            } else if let display = licenseShowing {
                LicensePromptCard(display: display, model: model)
                    .padding(.horizontal, topFlare)
                    .transition(.asymmetric(
                        insertion: .opacity,
                        removal: .opacity.combined(with: .scale(scale: 0.92, anchor: .top))))
            } else if activatedShowing {
                LicenseActivatedStrip()
                    .padding(.horizontal, topFlare)
                    .transition(.asymmetric(
                        insertion: .opacity,
                        removal: .opacity.combined(with: .scale(scale: 0.92, anchor: .top))))
            }
        }
        // During a thread pull the width comes from the pull's progress frame by
        // frame, as the reveal's heights do. Left to the implicit `openWidth`
        // spring below, layout took the final width at once and the window
        // server animated the glass layer on its own, so the glass drew at a
        // stale width and snapped to the real one on the last frame.
        .modifier(PullWidthFrame(live: model.threadPullLive,
                                 pulling: isOpen && model.threadPulling,
                                 width: width, flare: topFlare,
                                 from: metrics.floating ? NotchMetrics.floatingIdleWidth
                                     : Tokens.openWidthIdle,
                                 to: metrics.floating ? NotchMetrics.floatingWidth
                                     : Tokens.openWidthResult))
        .padding(.top, -topBleed)   // pull the form up so it bleeds off the top
        // The hidden capsule drops its material outright: the system glass
        // ignores SwiftUI opacity, so fading the island left it on screen.
        .background {
            if !capsuleHidden {
                GlassMaterial(bottomRadius: bottomRadius,
                                          topRadius: topFlare,
                                          topCornerRadius: topCornerRadius,
                                          expanded: isOpen || showsPrompt,
                                          cameraZone: metrics.restHeight,
                                          sweepsOnOpen: !metrics.floating,
                                          floating: metrics.floating,
                                          capsuleAmount: capsule ? 1 : 0)
            }
        }
        // The destructive "Clear recent history?" confirmation floats centered over
        // the whole island (scrim + card). Mounted here so it centers in the full
        // glass body; clipped to the island shape below.
        //
        // Gated on THIS display's `isOpen`: `confirmingClear` is one flag on the
        // shared model, but every screen in `.all` mode hosts its own panel — so
        // without the gate the card also rendered inside the *resting* notch on the
        // other screens, where the shape clipped it down to one stray button peeking
        // out of the black zone.
        .thirdPartyConsentHost(active: isOpen, floating: metrics.floating)
        .overlay {
            if model.confirmingClear, isOpen {
                ClearHistoryConfirm(
                    lastDayCount: model.historyCountWithinLastDay,
                    totalCount: model.historyClearTotalCount,
                    agentOnly: model.agentComposeActive,
                    onCancel: {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            model.confirmingClear = false
                        }
                    },
                    onConfirm: { scope in
                        // Two beats, not one: the card leaves first while the
                        // island holds its height, THEN the emptied recent list
                        // collapses on the panel's standard module spring. Clearing
                        // immediately (and outside the transaction) yanked the
                        // island short mid-dismiss, re-centering and clipping the
                        // still-fading card — a visible jump.
                        //
                        // The confirm exit is a short ease-out, NOT the spring the
                        // Cancel path uses, and beat two is chained off a matching
                        // delay rather than the spring's completion: waiting for a
                        // 0.34-response spring to settle put ~half a second of dead
                        // air between the click and anything moving, so the list
                        // looked like it cleared on a delayed hard cut. You clicked;
                        // the card should be gone and the rows already going.
                        model.bulkClearing = true      // arms the rows' dissolve —
                        // recorded a full render BEFORE the removal below, because a
                        // removal transition comes from the view's last render.
                        withAnimation(.easeOut(duration: 0.16)) {
                            model.confirmingClear = false
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                                model.clearHistory(scope: scope)
                            } completion: {
                                model.bulkClearing = false
                            }
                        }
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        // The Force Click gate, mounted on the island for the same reason as the
        // Clear card above: its scrim has to reach the glass edges. Inside
        // Settings it only covered the settings body, leaving the panel's padding
        // showing as pale strips down both sides and along the bottom.
        .overlay {
            if model.forceClickLookupConflict != nil, isOpen, model.showSettings {
                ForceClickLookupDialog(
                    onOpenSettings: {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    },
                    onCancel: {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            model.forceClickLookupConflict = nil
                        }
                    }
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: model.forceClickLookupConflict)
        // Link clicks on this surface go through the pre-check, and its
        // confirmation card is drawn here, inside the clip (see `LinkGate`).
        .linkGateHost(active: isOpen)
        // Coming back from System Settings is the answer: if the lookup gesture is
        // off now, the held rung arms itself and the dialog leaves — nothing left
        // to confirm, so asking again would just be a second click.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard let held = model.forceClickLookupConflict,
                  !SystemLookupGesture.usesForceClick else { return }
            model.applyForceClickPressure(held)
            Haptics.levelChange()
            withAnimation(.easeOut(duration: 0.16)) { model.forceClickLookupConflict = nil }
        }
        // An opened image (see `ImageLightbox`) covers the panel it came from:
        // hosted here, above the body but inside the island's own clip, so the
        // backdrop blur stops at the glass edge like every other overlay.
        .imageLightboxHost(topInset: zoneHeight)
        .clipShape(islandShape)
        // The launch warm-up (`NotchModel.prewarmPanel`): the open content at
        // its real width, invisible and untouchable, for a moment. Outside the
        // island's clip, which at rest would cut it away before it is drawn;
        // an overlay, so the resting form keeps its own size.
        .overlay(alignment: .top) {
            if !isOpen, let id = metrics.displayID, model.prewarmDisplay == id {
                NotchBody(model: model)
                    .frame(width: panelWidth)
                    .padding(.top, zoneHeight)
                    // Not 0: SwiftUI skips drawing fully transparent content,
                    // and the drawing is most of what needs warming.
                    .opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // The "slab of glass" look (per the reference): the dark body holds and
        // stays readable, the top reads near-solid and the lower body eases more
        // translucent (that vertical gradient lives in GlassMaterial's veil), and
        // the EDGES are defined by a lit beveled rim — bright along the bottom and
        // sides, brightest at the rounded corners. Stamped on top of the composited
        // island so the highlight traces the edge crisply instead of being clipped.
        // Hidden at rest, shown on hover (the click level's peek) and when open:
        // on the idle notch the rim showed as a white outline under the hardware
        // cutout. Kept mounted (opacity, not `if`) so the open doesn't allocate
        // its offscreen layer on the first frame.
        //
        // The fade has its own short ease, scoped to the opacity alone (the rim's
        // shape still rides the open/close spring). On the underdamped close
        // spring the opacity overshot below zero and came back, so the rim
        // flashed in again as the shell settled; this fade is done in the first
        // part of the motion.
        .overlay(Group {
            if metrics.floating || usesCapsuleStyle {
                IslandRim(shape: islandShape, fullRing: capsule ? 1 : 0,
                          inStrips: !metrics.floating)
            } else {
                IslandRimLayers(shape: islandShape, lit: isOpen || peeking)
            }
        }
            // No `.animation(_:value:)` on the rim: it would carry the rim's size
            // too, and the light would reach the open size ahead of the glass.
            .animation(.easeOut(duration: IslandRimLayers.fade)) {
            $0.opacity(isOpen || peeking || metrics.floating ? 1 : (capsule ? 0.5 : 0))
        })
        .overlay(alignment: .top) {
            if metrics.floating, isOpen, !model.showSettings, !model.cardAnchored() {
                CardGrabber(model: model)
                    .padding(.top, 2)
            }
        }
        // The island's hover hints, drawn here — OUTSIDE the clip above, so the
        // `NotchShape` can never slice a capsule, and after the rim so nothing
        // paints over one. `inset` is the shoulder flare: the frame carries it,
        // the drawn body doesn't, so the glass wall runs `topFlare` inside this
        // box on both sides. Clamping to the frame instead would leave a
        // right-edge hint hanging over the shoulder and chopped.
        .notchTooltipClipBox(inset: topFlare)
        // A settled detached window dragged over the notch: the island swells a
        // touch to say it'll take the session back on release.
        .scaleEffect(model.detachMergeHint ? 1.02 : 1, anchor: .top)
        .animation(.spring(response: 0.32, dampingFraction: 0.7), value: model.detachMergeHint)
        // The click level's hover acknowledgement — the resting notch dilating a
        // few points under the pointer. Top-anchored so it hinges off the bezel
        // and the black stays fused to the housing. This one `.animation` carries
        // the counter-scale inside the resting zone too (same subtree, same
        // transaction), which is why the lens never wobbles against the shell.
        .scaleEffect(x: peekScaleX, y: peekScaleY, anchor: peekAnchor)
        .animation(peekSettle, value: peeking)
        // The entry kick deforms the whole composited island — anchored at the
        // top edge so it hinges off the bezel. The system glass backdrop does
        // NOT ride along with SwiftUI render transforms, so the deform briefly
        // desyncs the veil/rim from the glass region — but with the panel's
        // base darkening baked into the glass material itself (see
        // `nativeGlass(in:)`), the slivers that escape on either side read as
        // the same smoked glass / dark veil, not a bright band. That's what
        // makes the whole-island lean safe; on the content alone the kick was
        // imperceptible (it plays out while the body is still fading in).
        // `ignoredByLayout()` keeps the deform render-only: nothing reads the
        // island's transformed frame, and letting layout see it would force
        // anchor/geometry recomputation on every frame of the kick — right on
        // top of the open spring's own per-frame layout work.
        .modifier(EntryKickEffect(tx: kick.tx, shear: kick.shear, squash: kick.squash).ignoredByLayout())
        // Where the menu bar hides, the capsule hides with it and shows when
        // the pointer reaches it. The hit area below stays, so hover still finds it.
        .opacity(capsuleHidden ? 0 : 1)
        .animation(.easeOut(duration: 0.2), value: capsuleHidden)
        .contentShape(capsule ? AnyShape(capsuleHitArea) : AnyShape(islandShape))
        // The click level's target: at rest, on that level only, the island IS a
        // button. Masked rather than conditionally mounted so the shape stops
        // claiming clicks the moment the level changes back.
        //
        // A zero-distance drag, NOT a tap: `TapGesture` resolves on mouse-UP, so
        // the panel sat still for however long the press lasted and then unfurled
        // — the click read as laggy against a hover-open, which fires the instant
        // the pointer arrives. This opens on the press itself. (`notchClicked`
        // ignores the rest of the drag's ticks.)
        .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in model.notchClicked(on: metrics.displayID) },
                 including: clickToOpenArmed ? .gesture : .none)

        // Tear-off lives on the header strip only (the grips in NotchBody's
        // resultHeader / agentDetailHeader) — dragging the body or free glass
        // must never split the session by accident.
        // Slide the whole form so its black CENTER (not its geometric center)
        // stays fused to the hardware notch: the island is centered in the
        // canvas, so uneven ears would otherwise drag the camera zone off the
        // physical housing. (R−L)/2 is exactly that correction — for busy
        // (L=48, R=0) it reduces to the familiar −24pt right-edge pin; for even
        // ears it's zero and the form blooms symmetrically. Sits BEFORE the
        // isOpen animation so an open/close morph carries the slide on the
        // same spring as the width.
        .offset(x: (earRight - earLeft) / 2)
        // The capsule floats below the top edge. An offset inside the open
        // spring's scope, so the drop back to the edge rides the same motion.
        .offset(y: capsule ? NotchMetrics.capsuleGap : 0)
        // Spring expand (eased by how hard the cursor arrived — see `openSpring`);
        // the collapse settles on `closeSpring`.
        // The floating card opens and closes at full size; its window moves it
        // (see `AppDelegate.slideCorner`).
        .animation(metrics.floating ? nil : (isOpen ? openSpring : closeSpring).benchSlowed, value: isOpen)
        .animation(metrics.floating ? nil : (capsule ? closeSpring : openSpring), value: capsule)
        // The busy/sense extension's own grow/retract (no open/close involved —
        // e.g. the detached answer lands while the notch rests) must NOT bounce:
        // an underdamped settle undershoots the rest width, and for a beat the
        // drawn island is NARROWER than the hardware notch it's impersonating —
        // physically impossible, and exactly the tell that breaks the illusion.
        // A near-critically-damped, unhurried ease reads as the notch quietly
        // relaxing back into the bezel.
        .animation(busySettle, value: earLeft)
        .animation(busySettle, value: earRight)
        // The kick fires on the open *edge*, reading the entry vector the hover
        // just recorded. Closing lets any residual kick decay on its own.
        .onChange(of: isOpen) { _, nowOpen in
            if nowOpen { applyEntryKick() }
        }
        // The ears' measured content widths feed `earLeft`/`earRight`; the flex
        // then re-settles (on the same `busySettle` keyed below) whenever a
        // stage's content changes size — hint phrase → dots → verdict, and the
        // ⌘C ear folding shut on confirm.
        .onPreferenceChange(SenseEarWidthsKey.self) { senseEarContent = $0 }
                // Keep the model's resting-notch hover rect in step with the ears —
        // hovering the verb/clock or the copy hint must
        // count as hovering the notch (see `pointerInsideRestingNotch`).
        .onAppear { model.registerRestingEars(left: earLeft, right: earRight) }
        .onChange(of: earLeft) { _, _ in
            model.registerRestingEars(left: earLeft, right: earRight)
        }
        .onChange(of: earRight) { _, _ in
            model.registerRestingEars(left: earLeft, right: earRight)
        }
        // Keyed off during a pull: the pull's own animation carries the width
        // (see `PullWidthFrame`), and this spring would replace it.
        .animation(.spring(response: 0.42, dampingFraction: 0.72),
                   value: !model.threadPulling ? model.openWidth : -1)
        // The floating card is short at rest, so the island's bounce on the way
        // back to it reads as a squash; it settles with less.
        .animation(.spring(response: 0.42, dampingFraction: metrics.floating ? 0.88 : 0.78),
                   value: model.mode)
        // The note-save feedback line (Saving… → Added to Notes → gone) changes the
        // body's intrinsic height. Without these, only the inner idleView spring
        // governed that change — it animates the line's own fade/scale but does NOT
        // propagate up to this island's frame, glass background, or clip shape, so
        // the outer form resized on a mismatched (or no) transaction while the inner
        // text eased out. Keying the island's grow/shrink on the same note states,
        // with the SAME spring idleView uses (response 0.42, damping 0.82), makes the
        // whole island — content and glass shell — settle as one smooth motion.
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.noteSaving)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.lastSavedNote)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.noteError)
        // Expanding / collapsing the Recent list changes the body's intrinsic
        // height. Like the note-save line above, that height change must drive the
        // island's frame, glass background AND clip shape on ONE spring — otherwise
        // the inner `moduleTransition` animates the list's own fade/slide while the
        // outer shell resizes on a mismatched (or no) transaction. The visible
        // symptom was exactly that desync: the black notch cap and the glass veil
        // (whose gradient stops are derived from the live, animating height) redrew
        // out of step with the growing form, so the black zone and frost appeared to
        // "jump" as the list opened. Keying the island here — same spring the clock
        // toggle uses — makes the whole form grow as one piece, so the glass reads
        // as one continuous surface unfurling rather than a stack snapping open.
        // `showHistoryFilter` is included because revealing the ⌘F field also nudges
        // the height, and it should ride the same coherent motion.
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: model.showHistory)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: model.showHistoryFilter)
        // NOT keyed here: the prompt box growing a line. That one is owned at its
        // source instead — `PromptField`'s height report writes `inputHeight` inside
        // an explicit `withAnimation` (see `NotchBody.promptGrowth`), so the row, the
        // chrome laid out under it AND this island's frame / glass / clip all ride one
        // transaction. Keying it here as well was tried and does nothing: a
        // `.animation(…, value:)` at this level only governs changes SwiftUI already
        // decided to animate, and an un-transacted state write out of an AppKit
        // callback isn't one of them.
        // Publish the island's live frame (canvas-window space) so the model can
        // verify hover events against the pointer's real position — the raw
        // enter/exit stream includes artifacts synthesized by this very frame
        // animating (see `NotchModel.pointerInsideIsland`). A plain var write on
        // the model, deliberately not @Published: this fires per frame during
        // the open/close springs.
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { model.registerIslandFrame(proxy.frame(in: .global), for: metrics.displayID) }
                .onChange(of: proxy.frame(in: .global)) { _, frame in
                    model.registerIslandFrame(frame, for: metrics.displayID)
                }
        })
        .onHover { inside in
            // Hover-only chrome (the result header's trailing chips) reads this.
            model.pointerInside = inside
            if inside {
                model.hoverEntered(on: metrics.displayID,
                                   velocity: MouseVelocityTracker.shared.entryVelocity())
            } else {
                model.collapseOnLeave(from: metrics.displayID, sequenced: !reduceMotion)
            }
        }
        .padding(.trailing, metrics.floating ? NotchMetrics.floatingInset : 0)
        // Center within the canvas; the floating card pins to its right edge.
        .frame(maxWidth: .infinity, alignment: metrics.floating ? .trailing : .center)
    }

    // MARK: - Tear-off (detach drag)

    /// How far the body leans with a live pre-tear pull: a few points, heavily
    /// saturated — a grabbed slab of glass giving, not content sliding away.
    private var detachLean: CGSize {
        guard let drag = model.detachDrag else { return .zero }
        let lean = NotchModel.detachRubberized(drag.translation, limit: 16)
        return CGSize(width: lean.width, height: max(lean.height, -6))
    }

    // MARK: - Entry physics

    /// 0…1 measure of how energetically the cursor arrived. √-compressed so the
    /// difference between a lazy drift and a normal move reads, while slamming
    /// the mouse can't push past the cap.
    private var entryEnergy: CGFloat {
        let v = model.entryVelocity
        let speed = (v.dx * v.dx + v.dy * v.dy).squareRoot()
        return min(speed / 2500, 1).squareRoot()
    }

    /// The unfurl spring, eased by approach speed. The resting end is calm
    /// (longer response, more damping — an unhurried bloom); a fast entry only
    /// tightens it a little, so momentum shows up as the energetic end of the
    /// range, never as haste.
    private var openSpring: Animation {
        guard !reduceMotion else {
            return .spring(response: 0.50, dampingFraction: 0.85)
        }
        let s = entryEnergy
        if usesCapsuleStyle {
            return .spring(response: 0.46 - 0.06 * s,
                           dampingFraction: 0.82 - 0.08 * s)
        }
        return .spring(response: 0.50 - 0.06 * s,
                       dampingFraction: 0.82 - 0.10 * s)
    }

    /// The busy extension's grow/retract at rest: gentle and, crucially,
    /// overshoot-free (dampingFraction ≥ 0.95 keeps the width from ever dipping
    /// below the hardware notch — see the comment at the use site).
    private var busySettle: Animation {
        guard !reduceMotion else { return .easeOut(duration: 0.30) }
        return .spring(response: 0.50, dampingFraction: 0.95)
    }

    /// The click level's swell, in and out: quick — it is an acknowledgement, and
    /// a leisurely one reads as the panel starting to open — and overshoot-free
    /// on a hardware notch so the retract can never render narrower than the
    /// cutout. The floating capsule gets a touch more elastic give.
    private var peekSettle: Animation {
        guard !reduceMotion else { return .easeOut(duration: 0.16) }
        if capsule { return .spring(response: 0.28, dampingFraction: 0.82) }
        return .spring(response: 0.26, dampingFraction: 0.95)
    }

    /// The retract animation. Paced to breathe with the open: leave-to-fold makes
    /// the close a constant companion, and a much faster retract reads as a harsh
    /// clamp. Critically damped on notched screens so it never dips narrower than
    /// the cutout; on capsule screens a slightly livelier settle gives the pill a
    /// natural Dynamic Island landing without bouncing.
    private var closeSpring: Animation {
        guard !reduceMotion else { return .easeOut(duration: 0.30) }
        if usesCapsuleStyle { return .spring(response: 0.42, dampingFraction: 0.92) }
        return .spring(response: 0.46, dampingFraction: 1.0)
    }

    /// Seed the kick from the entry vector, then release it. Two writes on
    /// purpose: the displacement lands in a no-animation transaction (one
    /// imperceptible frame — it reads as the island being struck), and the
    /// release to zero rides a soft underdamped spring, giving one gentle
    /// wobble that settles. All gains are deliberately small — a hint of give,
    /// not a stunt.
    private func applyEntryKick() {
        guard !reduceMotion, !metrics.floating else { return }
        let v = model.entryVelocity
        let speed = (v.dx * v.dx + v.dy * v.dy).squareRoot()
        // A slow deliberate approach gets no kick at all — the physics only
        // wakes up once there's real momentum to absorb.
        guard speed > 250 else { return }

        var seeded = EntryKick.zero
        // Sideways momentum: a slight nudge plus a top-hinged lean (shear), the
        // bottom edge trailing in the direction of travel.
        seeded.tx = max(-5, min(5, v.dx * 0.003))
        seeded.shear = max(-0.025, min(0.025, v.dx * 0.000015))
        // Upward momentum (dy < 0): the glass compresses a touch, absorbing the
        // hit. The clamp is asymmetric — compression reads as material give,
        // but there's almost no stretch case (you can't approach from above).
        seeded.squash = max(-0.030, min(0.010, v.dy * 0.000020))

        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { kick = seeded }
        withAnimation(.spring(response: 0.60, dampingFraction: 0.62)) {
            kick = .zero
        }
    }
}

#if DEBUG
/// `scripts/scroll-bench.sh island` with SPEED: the close, slowed.
enum IslandMotionTrial { nonisolated(unsafe) static var speed = 1.0 }
#endif

private extension Animation {
    /// Slower while the bench takes pictures of the motion.
    var benchSlowed: Animation {
        #if DEBUG
        IslandMotionTrial.speed == 1 ? self : speed(IslandMotionTrial.speed)
        #else
        self
        #endif
    }
}

/// `foldIntoNotch`'s render, driven by one animated `progress` (0 = open,
/// 1 = folded). The scale is linear in progress so the content's width tracks the
/// shell's; opacity falls as 1 − p³ and blur grows as p², so both stay near zero
/// through the first half of the retract. The close spring overshoots, so
/// progress is clamped.
private struct FoldIntoNotch: ViewModifier, Animatable {
    var progress: CGFloat
    let endScale: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(max(progress, 0), 1)
        // Height shrinks half as far as width, so the content isn't flattened
        // on its way into the notch.
        let x = 1 - (1 - endScale) * p, y = 1 - (1 - endScale) * p * 0.5
        // The blur is scaled along with the content: 6 p² on screen.
        content
            .blur(radius: 6 * p * p / ((x + y) / 2))
            .opacity(1 - p * p * p)
            .modifier(LayerScale(x: x, y: y).ignoredByLayout())
    }
}

/// `scaleEffect(x:y:anchor: .top)` for a whole page in motion. SwiftUI hands an
/// affine scale down to every view inside, and each is placed, scaled and its
/// text drawn again on every frame: 11 ms a frame for a conversation. A
/// transform with any perspective in it stays on one layer around them all.
struct LayerScale: GeometryEffect {
    var x: CGFloat
    var y: CGFloat

    init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y }
    init(to scale: CGFloat) { self.init(x: scale, y: scale) }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(x, y) }
        set { x = newValue.first; y = newValue.second }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        guard x != 1 || y != 1 else { return ProjectionTransform() }
        var t = CATransform3DMakeTranslation(-size.width / 2, 0, 0)
        t = CATransform3DConcat(t, CATransform3DMakeScale(x, y, 1))
        t = CATransform3DConcat(t, CATransform3DMakeTranslation(size.width / 2, 0, 0))
        // Under a hundredth of a point across a page: not visible.
        t.m24 = 1e-7
        return ProjectionTransform(t)
    }
}

extension AnyTransition {
    /// `.scale(scale:anchor: .top)` on one layer (`LayerScale`).
    static func layerScale(_ scale: CGFloat) -> AnyTransition {
        .modifier(active: LayerScale(to: scale).ignoredByLayout(), identity: LayerScale(to: 1).ignoredByLayout())
    }
}

/// The components of the entry kick, in render terms: a horizontal nudge (pt),
/// a top-hinged x-shear (x shift per pt of y), and a vertical squash (scaleY
/// delta, negative = compressed).
struct EntryKick: Equatable {
    var tx: CGFloat = 0
    var shear: CGFloat = 0
    var squash: CGFloat = 0
    static let zero = EntryKick()
}

/// Renders the entry kick as one affine transform anchored at the island's
/// top-center — the point where the glass meets the bezel, which must never
/// move. Volume is loosely conserved: vertical squash buys a little horizontal
/// spread, which is what sells the jelly read over a flat scale.
struct EntryKickEffect: GeometryEffect {
    var tx: CGFloat
    var shear: CGFloat
    var squash: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(tx, AnimatablePair(shear, squash)) }
        set {
            tx = newValue.first
            shear = newValue.second.first
            squash = newValue.second.second
        }
    }


    func effectValue(size: CGSize) -> ProjectionTransform {
        let sy = 1 + squash
        let sx = 1 - squash * 0.5
        let recenter = CGAffineTransform(translationX: -size.width / 2, y: 0)
        let deform = CGAffineTransform(a: sx, b: 0, c: shear, d: sy, tx: 0, ty: 0)
        let back = CGAffineTransform(translationX: size.width / 2 + tx, y: 0)
        return ProjectionTransform(recenter.concatenating(deform).concatenating(back))
    }
}

/// Bridges global key events (Esc) into SwiftUI without stealing focus.
struct KeyEventCatcher: NSViewRepresentable {
    var handler: (NSEvent) -> Bool

    func makeNSView(context: Context) -> NSView {
        let v = CatcherView()
        v.handler = handler
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CatcherView)?.handler = handler
    }

    final class CatcherView: NSView {
        var handler: ((NSEvent) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    // One catcher lives in every per-screen panel, and local
                    // monitors all see every app key event — only the panel that
                    // actually holds the keyboard may act, or N panels would each
                    // consume/act on the same Esc.
                    guard let self, self.window?.isKeyWindow == true else { return event }
                    if self.handler?(event) == true { return nil }
                    return event
                }
            }
        }
        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}

/// The island's width. While a thread pull runs it is interpolated from the
/// pull's progress on every frame; otherwise it is `width` as given.
private struct PullWidthFrame: ViewModifier {
    @ObservedObject var live: ThreadPullLive
    let pulling: Bool
    let width: CGFloat
    let flare: CGFloat
    /// The idle page's width and the result page's.
    let from: CGFloat
    let to: CGFloat

    func body(content: Content) -> some View {
        let p = min(max(live.progress, 0), 1)
        let pulled = from + (to - from) * p
        return content.frame(width: pulling ? pulled + flare * 2 : width)
    }
}

/// The emoji's way in and out of the ear: from clear and a touch small to full
/// size. Opacity and scale only, both composited, so the notch never redraws
/// a blur per frame (which stuttered).
private struct SoftResolve: ViewModifier, Animatable {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        let p = min(max(progress, 0), 1)
        content
            .scaleEffect(1 - 0.14 * p)
            .opacity(1 - p)
    }
}

/// The eyes' way out and back: the lids close to a line and fade, as a blink
/// that stays shut.
private struct LidShut: ViewModifier, Animatable {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        let p = min(max(progress, 0), 1)
        content
            .scaleEffect(x: 1, y: 1 - 0.9 * p, anchor: .center)
            .opacity(1 - p * p)
    }
}

/// A rect centred on the resting capsule that may reach past its frame: the
/// capsule's hit area (see `NotchIsland.capsuleHitArea`).
private struct CapsuleHitArea: Shape {
    var width: CGFloat
    var top: CGFloat
    var height: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.midX - width / 2, y: rect.minY + top,
                    width: width, height: height))
    }
}
