import SwiftUI
import AppKit
import AVFoundation
import os

/// The content that lives inside the glass, below the constant black notch zone.
/// Switches between idle / load / result exactly like the prototype's modes.
struct NotchBody: View {
    @ObservedObject var model: NotchModel
    /// The conversation store, observed SEPARATELY from the model: `turns` no
    /// longer publishes through `model.objectWillChange` (see `ConversationStore`),
    /// so this wrapper is what re-evaluates this body as an answer streams in.
    /// Reads stay `model.turns` — the model forwards to the same store.
    @ObservedObject private var conversation: ConversationStore
    /// Self-update state — read here only to badge the settings gear with a dot
    /// when a newer release is available (the action itself lives in settings).
    @ObservedObject private var updater = UpdaterService.shared
    /// The agent-Codex run (XII: agent-to-Codex) — observed so the idle
    /// view's task card tracks progress live and flips to the result on finish.
    @ObservedObject private var agentManager = AgentTaskManager.shared
    /// Past the trial with no license the prompt takes no input and the bucket
    /// row carries a License chip (`licenseCue`).
    @ObservedObject private var license = NotchiLicense.shared
    @ObservedObject private var chatLoops = ChatLoopManager.shared
    /// The model catalog behind the ⌘⇧I picker — the same store Settings' chip reads,
    /// so a list fetched on one surface is already warm on the other.
    @ObservedObject private var catalog = ModelCatalogStore.shared
    /// The nono account — read here for one thing: whether the wallet can spend
    /// right now, which is what pins our own models into the Ask chip's quick menu. Observed
    /// so the answer landing while the menu is open fills the section in.
    @ObservedObject private var nono = NoNoAccount.shared
    @ObservedObject private var voiceInput = VoiceInput.shared
    /// Two-step cancel for an agent status row: the ✕ arms this with its task's
    /// id, and only the armed "cancel?" chip actually terminates that run.
    /// Auto-disarms after a beat. One slot on purpose — arming a second row
    /// relaxes the first.
    /// The round a loop record's round column has picked; nil follows the newest.
    @State private var loopRoundSelection: Int? = nil
    /// The compact Recent list's measured content height (`historyList`).
    @State private var compactContentHeight: CGFloat? = nil
    /// When a control on the thread last opened or switched the side page, so
    /// the click on the thread that closes the page leaves that click alone.
    @State private var sidePageToggledAt: Date = .distantPast
    /// The oldest turn the side page's thread tab mounts; nil for the newest
    /// page. Mounting all of a long copy thread on open held the main thread
    /// for half a second.
    @State private var copyWindowStartID: UUID? = nil
    /// Which agent status row the pointer is over. The row's trailing slot rests
    /// as an elapsed clock and only becomes the ✕ under the pointer, so a list of
    /// runs reads as durations at a glance and never as a row of close buttons.
    @State private var hoveredAgentRowID: UUID? = nil
    /// Where the agent model+effort card hangs from: half the chip's width, i.e.
    /// the point under its centre — **frozen for as long as the card is up**.
    /// The chip re-titles live while you pick ("Opus 5 medium" → "Sonnet 5
    /// high"), so its width moves underneath; the card must not slide with it.
    /// The chips row is leading-packed, so the chip's leading edge stays put and
    /// a held offset from it is a genuinely static anchor. Nil = not measured
    /// yet (the card can be armed by ⌘⇧I before the chip ever mounts).
    @State private var agentChipAnchorX: CGFloat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchMetrics) private var metrics
    @ObservedObject private var arrivalPacer = MessageArrivalPacer.shared

    /// The picker flags (`showAskModelPicker`, `showAgentPicker`, …) live on the
    /// shared model, and the island and the top-right card each draw a
    /// `NotchBody` that reads them. Only the one on the display in use opens a
    /// menu from them; the other copy's menu would take the pick's click as a
    /// click outside it and close both before the row's action runs.
    private var ownsSharedMenus: Bool {
        guard let active = model.activeDisplay, let mine = metrics.displayID else { return true }
        return active == mine
    }

    /// `flag` as this copy's menu should see it: down unless this copy owns
    /// the shared menus. Writes go straight through to the model.
    private func sharedMenu(_ flag: ReferenceWritableKeyPath<NotchModel, Bool>) -> Binding<Bool> {
        Binding(get: { model[keyPath: flag] && ownsSharedMenus },
                set: { model[keyPath: flag] = $0 })
    }
    /// Drives the custom field's first-responder. Set shortly after the panel
    /// opens so the caret lands without a click (the AppDelegate has just made
    /// the panel key; a tiny delay lets that settle first).
    @State private var focused = false
    /// Natural (intrinsic) height of the answer text, reported by a preference
    /// reader. Used ONLY to decide whether the thread has outgrown `answerMaxHeight`
    /// and must switch to the clipped+scrolling layout — it does NOT drive the
    /// height of the un-clipped layout: the measurement lags the content by a layout
    /// pass, so a frame tracking it nudges a beat late on every streamed line and the
    /// spring overshoots. A short answer sizes to its own content instead.
    @State private var measuredAnswerHeight: CGFloat = 0
    /// The oldest turn the result page mounts (see `threadWindowStart(of:)`).
    /// Pinned when the page opens, so a streaming answer can't move it; moved
    /// earlier by `loadOlderTurns`. Nil: not pinned yet.
    @State private var threadWindowStartID: UUID? = nil
    /// The newest turn the result page mounts. Nil: the thread's newest. Set
    /// only when ⌘F jumps to a match far above the window
    /// (`mountSearchMatch`); newer turns then mount as the reader scrolls
    /// down to them (`loadNewerTurns`).
    @State private var threadWindowEndID: UUID? = nil
    /// The main-thread reveal's measurements (see `mainThreadReveal`): the turn
    /// stack a pull lays out, the result header it fades in, and the idle
    /// prompt + bucket row at rest, which the pull folds into the follow-up row.
    @State private var revealThreadHeight: CGFloat = 0
    /// Whether the thread a pull lays out has older turns than the ones it
    /// draws. The result page scrolls such a thread however short the drawn
    /// turns are (see `isAnswerClipped`), so the pull opens to that layout.
    @State private var revealThreadPartial = false
    /// The height a copy mark under the newest turn adds to the thread: the
    /// stack's spacing and the line. Measured from the reveal's tail.
    @State private var copyMarkTailHeight: CGFloat = 0
    @State private var revealHeaderHeight: CGFloat = 26
    @State private var idleBottomHeight: CGFloat = 0
    /// The idle prompt + bucket row's latest height, read during a pull too.
    @State private var idleBottomLatest: CGFloat = 0
    /// The floating follow-up row's height in the clipped result layout. More
    /// than one line of draft (or an attached image) makes it taller.
    @State private var floatingFollowUpHeight: CGFloat = 0
    /// Width (pt) of everything the prompt field is currently showing — committed
    /// text plus any in-progress IME composition (pinyin) — reported live by the
    /// field via `onCaretWidth`. It's how the placeholder knows to get out of the
    /// way the moment the editor shows anything, including pinyin that hasn't
    /// committed to `model.text` yet (which lags a whole composition behind).
    @State private var caretWidth: CGFloat = 0
    /// Vertical position of the prompt's last visible line, used by the
    /// punctuation-mode explanation that trails the caret.
    @State private var caretY: CGFloat = 0
    /// The height the prompt box is asking for: one line at rest, growing with the
    /// wrapped text up to `NotchBody.promptMaxLines`, after which it scrolls inside
    /// itself. The input rows size themselves off these.
    @State private var inputHeight: CGFloat
    /// True once the `composerOnly` prompt has wrapped past one line: the input
    /// takes full width and the action chips move onto their own row below it.
    @State private var composerStacked = false
    /// Measured width of the `composerOnly` input while single-line inline,
    /// used as a hysteresis threshold so widening on wrap never snaps right back.
    @State private var composerInlineFieldWidth: CGFloat = 0
    /// Cursor over the bucket row's grant chip (see `giftCue`).
    @State private var giftCueHovered = false
    @State private var licenseCueHovered = false
    /// The passport (`LicenseOfferWindow`) is up over this panel.
    @State private var licenseOfferOpen = false
    /// The window this body is drawn in: the passport opens over it.
    @State private var hostWindow = HostWindowBox()
    /// A thread opened by a prompt shortcut keeps its follow-up input folded into a
    /// small floating button (see `followUpChip`) until this flips — the run is a
    /// one-shot on a selection, so an always-open composer would cost a row of
    /// height nobody asked for. Reset whenever the thread changes underneath it.
    @State private var followUpExpanded = false
    /// Pointer over the result follow-up box. Stop is drawn only while a round
    /// is streaming and the pointer is here; Esc still stops the round.
    /// The live agent-detail page's own follow-up line — kept separate from the
    /// idle prompt's `model.text` so a line typed while watching a run doesn't
    /// leak into the fresh-chat box the page falls back to when the task ends.
    /// Enter queues it as the run's next instruction (`AgentTaskManager.followUp`),
    /// exactly like the detached agent window's field; the box stays put after
    /// send so more can be lined up.
    @State private var agentDetailFollowUp: String = ""
    /// Images pasted into the live agent detail's follow-up box. They belong to
    /// that one queued/resumed round and clear as soon as it is handed off.
    @State private var agentDetailFollowUpImages: [NSImage] = []
    /// Tail ownership for the split browser's live Agent detail. Separate from the
    /// full-page detail because the two scroll views have different viewports.
    @State private var splitAgentFollowsTail = true
    /// The detail page's own ⌘ metadata menu (engine / folder / completion) —
    /// the same chip a reopened record's follow-up row carries. Local state, not
    /// `model.isResultMetadataMenuOpen`: the two surfaces never coexist, but the
    /// page owns its own chip and shouldn't leave the record's flag flipped.
    @State private var agentDetailMetadataOpen = false
    /// Interval card hung off a running loop's header chip (detail page or
    /// chat thread). Separate from the compose chip's picker: those two
    /// surfaces never share a screen, but each owns its own open flag.
    @State private var showLiveLoopIntervalPicker = false
    /// The loop the ⌘ card's interval row picked; nil uses the headline loop.
    @State private var liveLoopIntervalTarget: UUID? = nil
    /// Whether the agent detail page is still pinned to the tail. The page
    /// follows the newest line like a terminal — but only while the reader is
    /// AT the tail: scroll up to read an earlier tool output and the follow
    /// releases, instead of yanking the page back down on every 250ms tick.
    /// Re-arms when the reader returns to the bottom (or sends a follow-up).
    @State private var agentDetailFollowsTail = true
    /// The clipped result thread is at its newest message; off it, the ↓
    /// button shows over the follow-up box.
    @State private var resultFollowsTail = true
    /// Small directional slide-in for the idle prompt as ↑/↓ recall swaps a past
    /// question in: set to a nonzero offset (with the step's direction) the instant
    /// a recall fires, then animated back to rest. See `model.recallPulse`.
    @State private var recallSlide: CGFloat = 0
    /// Drives the compact history filter field's first-responder. Set when the
    /// filter icon is tapped so the caret lands in the expanded field without a
    /// second click; reset when the filter collapses so it can re-arm next time.
    @State private var filterFocused = false
    /// Measured height of the immersive floating header (input, plus the copied-
    /// image preview when one is pending). The list's top
    /// runway and frost band are derived from this so the first row always rests
    /// clear of the header no matter how tall it gets — a plain input is short, a
    /// header with a preview is taller. Seeded to the plain-input baseline so the
    /// first frame (before the preference lands) already clears a bare-input header.
    @State private var measuredImmersiveHeaderHeight: CGFloat = NotchBody.immersiveHeaderBaseline
    /// Whether the immersive header height has been measured at least once this open.
    /// The FIRST measurement (baseline → real height) must land silently — animating
    /// it forces a second, animated layout pass before the expand can even start,
    /// which read as a ~0.5s stall before the list moved. Only LATER changes (a preview
    /// appearing/clearing while open) animate, so those still slide. Reset on close.
    @State private var didMeasureImmersiveHeader = false
    /// Whether the manage bar's secondary controls (Settings + Clear) are revealed.
    /// The first level is a single ⋯ chip; tapping it unfurls the two actions to its
    /// right. Local presentational state — collapses on selection or a second tap.
    @State private var manageExpanded = false
    /// Selection owned by the Debug-only split Recent experiment. Kept separate
    /// from `highlightedHistoryIndex`: that value is the input field's temporary
    /// keyboard cursor, while this one is the conversation whose detail stays open
    /// in the right column. It is normalized to the first visible row whenever the
    /// experiment mounts or its filtered/bucketed list changes.
    @State private var splitHistorySelection: UUID? = nil
    /// Whether the selected record's transcript is parked at its end. The floating
    /// follow-up composer rides this: reading is the default posture, so the box
    /// stays folded away over the tail runway until you actually arrive at the end
    /// of the record — scroll down to the last line and it rises into place. A
    /// record too short to scroll is already at its end, so it opens with the box
    /// up and never traps the reply behind a scroll that can't happen.
    @State private var splitRecordAtTail = false
    /// Set by tapping the folded composer's Ask chip: the box opens (and takes the
    /// caret) even though the transcript isn't at its end, so a reply is always one
    /// click away instead of a scroll away. Cleared whenever the tail state
    /// actually changes or another record is selected — never mid-typing.
    @State private var splitComposerForced = false
    /// The split experiment's own follow-up draft. It cannot share `model.text`
    /// with the prompt floating above it — one string behind two visible fields
    /// would type into both — so the record's continuation gets its own buffer,
    /// handed to the model only at submit.
    @State private var splitFollowUp: String = ""
    @State private var splitFollowUpImages: [NSImage] = []
    @State private var splitAgentMetadataOpen = false

    /// Seed `measuredAnswerHeight` from the model's parked measurement, so a
    /// hover-reopen into a long answer mounts DIRECTLY in the clipped layout.
    /// NotchBody unmounts on every close (`if isOpen` in ContentView), resetting
    /// all @State — without the seed the thread re-mounted unclipped at full
    /// intrinsic height and flipped to the clipped scroller one preference pass
    /// later, mid-open-spring: a structural swap (new ScrollView, header →
    /// overlay, follow-up → float, scroll snapped to bottom) stacked on top of
    /// the unfurl, which is what made reopening an answer visibly rougher than
    /// opening the idle prompt. Seeded, the first frame is already the final
    /// layout and the open rides one clean spring — same as idle. The model zeros
    /// the seed on every close after parking it, so a non-restore open (fresh
    /// idle, settings, another thread) still mounts "unmeasured" as before.
    /// Draw only the prompt and its bottom row (the Chat pill, the model chip,
    /// the Recent and ⋯ cluster), whatever page the model is on. The menu bar
    /// chat (`MenuBarChat`) draws the conversation itself and hosts this as its
    /// composer.
    private let composerOnly: Bool
    /// The composer-only body draws its bottom row (`composerOnly`). The menu
    /// bar chat shows it only while the pointer is over the composer.
    private let showsBottomRow: Bool
    /// The composer-only body has its own ⋯ menu (the card). The Notchi
    /// window keeps its ⋯ in its titlebar and shows the model on the
    /// prompt line instead.
    private let composerHasMore: Bool

    init(model: NotchModel, composerOnly: Bool = false, showsBottomRow: Bool = true,
         composerHasMore: Bool = true) {
        self.model = model
        self.composerOnly = composerOnly
        self.showsBottomRow = showsBottomRow
        self.composerHasMore = composerHasMore
        _conversation = ObservedObject(wrappedValue: model.conversation)
        _inputHeight = State(initialValue: PromptField.lineHeight(
            for: composerOnly ? MenuBarChat.answerFont : NotchBody.idleFontSize))
        _measuredAnswerHeight = State(initialValue: model.lastMeasuredAnswerHeight)
        _idleBottomHeight = State(initialValue: model.idleBottomRestHeight)
    }

    /// The panel's content inset — the SAME on all four sides, so the follow-up
    /// input (and every other edge-hugging row) sits as far from the bottom as it
    /// does from the sides. 15 also reads as concentric against the open island's
    /// 30pt bottom corner radius.
    static let panelPadding: CGFloat = 15

    /// Extra side inset for the ANSWER panel only. Its prose column is the widest
    /// thing the app draws, and at the bare 15 the text ran close to the glass
    /// edge. Applied inside `resultView`, so idle, settings and every other page
    /// keeps the uniform 15.
    static let resultSideInset: CGFloat = 4

    /// Runway under the panel's tail row: the uniform inset, except for the bare
    /// first-question wait line, which gets extra room so the lone thinking state
    /// doesn't crowd the rounded bottom edge.
    /// The composer-only body's inset (`composerOnly`): tighter than the
    /// panel's, since it frames one prompt and one row.
    static let composerPadding: CGFloat = 12

    private var panelBottomPadding: CGFloat {
        if composerOnly { return NotchBody.composerPadding }
        return model.mode == .load && model.turns.isEmpty ? 42 : NotchBody.panelPadding
    }

    /// The composer-only body (`composerOnly`): what the user is attaching, the
    /// prompt, and the bottom row.
    private var composerContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Reply / Edit picked on a message above: the same chips the
            // notch's follow-up field shows (`followUpRow`).
            if let quote = model.activeReplyQuote {
                SelectionContextChip(selection: quote, isReply: true, embedded: true) {
                    withAnimation(.easeOut(duration: Tokens.hoverFade)) { model.cancelReply() }
                }
                .padding(.bottom, 6)
                .transition(moduleTransition)
            }
            if let original = model.activeEditOriginal {
                SelectionContextChip(selection: original, icon: "pencil", label: L("message.editing")) {
                    withAnimation(.easeOut(duration: Tokens.hoverFade)) { model.cancelEdit() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
                .transition(moduleTransition)
            }
            // A failed Ask: the island's capsule (Open Settings, Try again with
            // its model list, Retry on Notchi, Add credit) over the prompt.
            if !model.agentComposeActive, let askError = model.visibleAskError {
                errorActionRow(askError)
                    .padding(.bottom, 10)
                    .transition(moduleTransition)
            }
            if model.agentComposeActive {
                if !model.agentComposeImages.isEmpty {
                    ComposeImagesAttachedLine(images: model.agentComposeImages) {
                        model.removeAgentComposeImage(at: $0)
                    }
                    .padding(.leading, 4 + PromptField.textInset)
                    .padding(.bottom, 8)
                    .transition(moduleTransition)
                }
            } else if !model.askComposeImages.isEmpty {
                ComposeImagesAttachedLine(images: model.askComposeImages) {
                    model.removeAskComposeImage(at: $0)
                }
                .padding(.leading, 4 + PromptField.textInset)
                .padding(.bottom, 8)
                .transition(moduleTransition)
            }
            if !model.droppedFiles.isEmpty {
                droppedFilesLine
                    .padding(.bottom, 8)
                    .transition(moduleTransition)
            }
            // On a settled answer the placeholder is the suggested next
            // question, as on the result page; Tab or Enter takes it.
            // Single line: +/mic on the left of the prompt and ⋯ on its right.
            // Once the text wraps, the input takes full width and the buttons
            // drop onto their own row below it. Keeping `inputRow` in the same
            // structural slot inside `HStack` preserves focus and IME state.
            VStack(alignment: .leading, spacing: composerStacked ? 8 : 0) {
                HStack(alignment: .top, spacing: 6) {
                    if !composerStacked {
                        composerLeadingChips
                    }
                    inputRow(placeholder: model.agentComposeActive
                                || (model.mode == .idle && model.turns.isEmpty)
                                // The plain chat prompt reads "Continue…" here,
                                // as it does with a thread on screen.
                                ? L(model.idlePlaceholderKey == "input.placeholder"
                                    ? "composer.continue" : model.idlePlaceholderKey)
                                : (model.threadIsAgentRun ? nil : model.followUpSuggestion)
                                    ?? L("composer.continue"),
                             followUp: false)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                            if !composerStacked, width > 0 {
                                composerInlineFieldWidth = width
                            }
                        }
                        .onChange(of: model.text) { _, _ in
                            if model.noteError != nil { model.noteError = nil }
                            updateComposerStacked()
                        }
                        .onChange(of: inputHeight) { _, _ in
                            updateComposerStacked()
                        }
                        .onChange(of: caretWidth) { _, _ in
                            if composerStacked { updateComposerStacked() }
                        }
                    if !composerStacked {
                        composerTrailingChip
                    }
                }
                if composerStacked {
                    HStack(spacing: 6) {
                        composerLeadingChips
                        Spacer(minLength: 8)
                        composerTrailingChip
                    }
                    .transition(.opacity)
                }
            }
            // The same inset on both ends, so the ⋯ sits as far from the
            // right edge as the + from the left.
            .padding(.horizontal, 4)
            if showsBottomRow, composerBottomRowHasContent {
                bucketRow
                    .transition(.opacity)
            }
        }
        // Reply / Edit from a message's menu puts the caret here.
        .onChange(of: model.replyTarget) { _, target in if target != nil { refocusInput() } }
        .onChange(of: model.editTarget) { _, target in if target != nil { refocusInput() } }
        // The ⌘F bar took the caret; closing it gives it back to the prompt.
        .onChange(of: model.threadSearchOpen) { _, open in if !open { refocusInput() } }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if composerOnly {
                composerContent
            } else
            // The idle page also stays up through a main-thread reveal — a pull,
            // or a line sent from the prompt (whose round has already moved
            // `mode` on) — until it hands over to the result page. Same branch
            // either way, so the prompt isn't rebuilt when the send starts it.
            if model.mode == .idle || model.threadPulling {
                // An open agent detail page owns the idle slot: the run's full
                // work trail, live while it works. Falls back to the idle panel
                // by itself once the task is dismissed (the lookup fails).
                if let task = agentDetailTask {
                    agentDetailView(task)
                } else {
                    idleView
                }
            } else if model.mode == .load && model.turns.isEmpty {
                // Only the very first question, with nothing on screen yet, gets
                // the bare centered load view.
                loadView
            } else {
                // A follow-up already has the thread on screen — keep showing the
                // conversation (its last bubble renders the thinking dots) so the
                // prior turns don't vanish while the answer is in flight. One
                // branch for `.load` and `.result`: as two `switch` cases they were
                // two view identities, so every round tore the whole thread down
                // and rebuilt it when its first text flipped `.load` → `.result`
                // (and a follow-up's `.result` → `.load` did it once more).
                // The side page (Routines, and the copy thread in its second
                // tab) covers the right of the thread, edge to edge of the
                // glass, and closes from its own ×. It never widens
                // or heightens the panel. A click on the thread to its left
                // closes it too.
                resultView
                    .overlay {
                        SidePageOverlay(
                            model: model,
                            sidePage: model.sidePage,
                            floating: metrics.floating,
                            trailingPad: NotchBody.panelPadding,
                            topPad: NotchBody.panelPadding,
                            bottomPad: panelBottomPadding,
                            copies: { AnyView(copyThreadTab) },
                            subThread: { id in AnyView(subThreadTab(id)) }
                        )
                    }
                    .overlay(alignment: .topTrailing) {
                        ResultTrailingCluster(
                            pinned: model.isAnswerPinned,
                            moreOpen: $model.isResultMoreMenuOpen,
                            sidePage: model.sidePage,
                            togglePin: {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                    model.toggleAnswerPin()
                                }
                            },
                            toggleSidebar: { toggleSidebar() },
                            detach: NotchModel.popOutEnabled
                                ? {
                                    model.isResultMoreMenuOpen = false
                                    model.openDetachedWindow()
                                }
                                : nil as (() -> Void)?,
                            openCloud: {
                                model.isResultMoreMenuOpen = false
                                model.settingsSection = InlineSettingsView.Section.chat.rawValue
                                model.openSettings()
                            },
                            forOpenSidePage: true
                        )
                        .padding(.trailing, NotchBody.resultSideInset)
                    }
            }
        }
        .padding(.horizontal, composerOnly ? NotchBody.composerPadding : NotchBody.panelPadding)
        .padding(.top, composerOnly ? NotchBody.composerPadding : NotchBody.panelPadding)
        // The first-question wait line sits at the panel's visual tail. Give that
        // bare thinking state a little more runway so the activity doesn't crowd
        // the rounded bottom edge; follow-up waits keep the result layout unchanged.
        .padding(.bottom, panelBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The cross-provider model chooser — opened by the Ask bucket's model chip
        // (`askModelChip`), the settings chip, and ⌘⇧I's fallback when no agent CLI is
        // installed. It hangs under the panel body rather than off the chip so all three
        // front doors land it right below the island, where the eye already is.
        //
        // The rows are built only while the menu is actually up: `rows` walks every
        // provider (each one's `ready` check, then the whole catalog's fold and sort),
        // and this modifier sits on the panel body — so building them eagerly makes
        // every unfurl pay for a menu nobody asked for. The body re-runs when `showModelPicker` flips, which
        // is before the presenter reads them.
        .modelMenu(isPresented: sharedMenu(\.showModelPicker),
                   models: model.showModelPicker ? catalog.rows(selected: selectedProvider) : [],
                   selectedProvider: selectedProvider,
                   selectedID: selectedModelID,
                   centered: true,
                   onSelect: { prov, id in
                       ModelCatalogStore.select(provider: prov, model: id)
                   },
                   onConfigure: { m in
                       // "Add key" on a keyless model: the menu can't take a key, so
                       // hand the pick to Settings — it opens on that provider's key
                       // row and commits the model the moment the key lands. The active
                       // backend stays untouched until then.
                       model.pendingModelSetup = .init(provider: m.provider, id: m.info.id)
                       withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                           model.openSettings()
                       }
                   })
    }

    private var panelWithPickerState: some View {
        panelContent
        .onChange(of: model.showModelPicker) { _, open in
            // A menu is a snapshot of the catalog it was built from — refresh the live
            // models on open so the *next* one is current (the bundled list shows now).
            if open { Task { await catalog.loadAll() } }
            // The menu is its own window, outside the island's tracking area —
            // suspend the leave-collapse while it's up, exactly as the settings
            // picker does, or moving the pointer into the card folds the panel away.
            model.isModelPickerOpen = open
        }
        // The agent's model+effort picker (⌘⇧I / the compose chip tap) hangs off
        // the model chip itself — see `agentComposeChips` — not the body, so it
        // pops from the control that opened it exactly like the Ask chip's menu.
        .onChange(of: model.showAgentPicker) { _, open in
            model.isModelPickerOpen = open
        }
        .onChange(of: model.showAskModelPicker) { _, open in
            // Same refresh the Settings chip pays for: Notchi's named entries
            // only exist on the live `/v1/models` list, and this menu is that
            // list — waiting until Settings has been opened would leave it as
            // the bundled row plus whatever the user has already asked through.
            if open { Task { await catalog.loadAll() } }
            model.isModelPickerOpen = open
        }
        .onChange(of: model.showAgentFolderPicker) { _, open in
            model.isModelPickerOpen = open
        }
        .onChange(of: model.showLoopIntervalPicker) { _, open in
            model.isModelPickerOpen = open
        }
        .onChange(of: model.agentDetailTaskID) { _, _ in
            showLiveLoopIntervalPicker = false
        }
        .onChange(of: model.threadHistoryID) { _, _ in
            showLiveLoopIntervalPicker = false
        }
        .onChange(of: showLiveLoopIntervalPicker) { _, open in
            if !open { liveLoopIntervalTarget = nil }
            if open { model.isModelPickerOpen = true }
            else if !model.showLoopIntervalPicker
                      && !model.showAskModelPicker
                      && !model.showAgentPicker
                      && !model.showAgentFolderPicker
                      && !model.showModelPicker {
                model.isModelPickerOpen = false
            }
        }
    }

    // The panel, its pickers' open-state wiring, and its focus handling are three
    // properties rather than one modifier chain: as one chain the Release build
    // could not type-check `body` in reasonable time.
    var body: some View {
        let _ = RenderCounter.tick("NotchBody.body")
        return panelWithPickerState
        .environment(\.textScale, textScale)
        .background(HostWindowProbe(box: hostWindow))
        // The passport is in its own window; here only the dim behind it, as
        // in Settings.
        .overlay {
            if licenseOfferOpen {
                Color.black.opacity(0.45)
                    .contentShape(Rectangle())
                    .onTapGesture { closeLicenseOffer() }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: licenseOfferOpen)
        .onChange(of: model.open) { _, isOpen in
            if !isOpen, licenseOfferOpen { closeLicenseOffer() }
        }
        .onChange(of: model.open) { _, isOpen in
            if isOpen {
                refocusInput()
            } else {
                focused = false
                model.showLoopIntervalPicker = false
                showLiveLoopIntervalPicker = false
            }
        }
        // Returning to the idle prompt (← / back button / Enter-submit-then-finish)
        // tears down the result/follow-up field and builds a fresh idle PromptField,
        // which has never held focus — so its ↓/↑ history-nav keys went dead. Re-arm
        // the focus latch on every switch *into* idle while open, so the caret (and
        // the keyboard history nav that rides on it) always lands back in the prompt.
        // The same crossover in the other direction: submitting tears down the idle
        // PromptField and mounts the follow-up box, again with no false→true edge on
        // `focused` — so the caret would be left nowhere and the user would have to
        // click before typing the next line. Re-arm on the way into a result too.
        .onChange(of: model.mode) { _, newMode in
            // Skip focus handoff while a thread pull/collapse animation is in
            // flight — `makeFirstResponder` + IME activation mid-motion stalls
            // the collapse spring. Focus is armed cleanly once the pull settles.
            if model.open, !model.threadPulling, newMode == .idle || newMode == .result {
                refocusInput()
            }
        }
        .onChange(of: model.threadPulling) { wasPulling, isPulling in
            if wasPulling, !isPulling, model.open,
               model.mode == .idle || model.mode == .result {
                refocusInput()
            }
        }
        // A settled answer hands the caret back to the follow-up field, so the next
        // question can be typed straight away. The round's own layout churn (the
        // streaming turn's footer appearing, the composer moving between sibling and
        // overlay) can drop first-responder mid-write; this re-arms it the moment the
        // last streaming turn settles.
        .onChange(of: model.turns.contains { $0.streaming }) { _, isStreaming in
            if !isStreaming, model.open, model.mode == .result {
                refocusInput()
            }
        }
        // Collapsing the recent list returns the caret to the prompt. Without this, a
        // user who clicked into the new HistorySearchField (taking first-responder off
        // the prompt) and then pressed Esc to fold the list would be left in focus
        // limbo on the now-removed filter field — unable to type until they click.
        .onChange(of: model.showHistory) { _, isShowing in
            if model.open, !isShowing, model.mode == .idle {
                refocusInput()
            }
            // Closing the list tears down the immersive layout, so re-arm the
            // "first measurement lands silently" latch for the next open — otherwise
            // the next open's baseline→real jump would animate (and stall) again.
            if !isShowing { didMeasureImmersiveHeader = false }
        }
        // When the answer grows past `answerMaxHeight` and the clipped layout mounts,
        // followUpRow moves from a VStack sibling to a ZStack child in a new structural
        // position — SwiftUI recreates the NSTextField underneath, and the `focused`
        // Bool has no false→true edge to re-grab first-responder. refocusInput() drops
        // then re-raises `focused` next runloop, so the follow-up caret survives the
        // crossover without a click. Only the false→true edge of `isAnswerClipped`
        // matters (the moment the answer first crosses the ceiling this session).
        .onChange(of: isAnswerClipped) { _, nowClipped in
            if nowClipped, model.open {
                refocusInput()
            }
        }
        // Leaving a thread (← / ⌘N new-chat, tearing it off into a window) empties
        // `turns` while the panel — and this view — stay mounted, so neither init's
        // seed nor the measurement probe runs again: the OLD thread's measurement
        // would survive into the next one. If that thread was long (>300), a fresh
        // short question mounts straight into the full-height clipped scroller and
        // — because the probe deliberately stays down while streaming — holds full
        // height for the entire answer. Zero the measurement (and its model mirror,
        // which seeds the next mount) the moment the thread leaves the screen, so
        // every new chat starts unclipped and sizes to its content. Close is
        // unaffected: `fullClose` parks the measurement before it empties `turns`.
        .onChange(of: model.turns.isEmpty) { _, isEmpty in
            if isEmpty {
                measuredAnswerHeight = 0
                model.lastMeasuredAnswerHeight = 0
                // A thread leaving the screen re-folds the shortcut follow-up, so the
                // next shortcut run opens on its button rather than an unfolded field
                // it inherited from the previous answer.
                followUpExpanded = false
            }
        }
        // A fresh prompt-shortcut run (hotkey pressed again while the panel is up)
        // re-folds too — same reason, without waiting for `turns` to empty.
        .onChange(of: model.fromPromptShortcut) { _, isShortcut in
            if isShortcut { followUpExpanded = false }
        }
        .onChange(of: model.pendingFollowUpScreenshot?.id) { _, _ in
            guard let payload = model.pendingFollowUpScreenshot else { return }
            model.pendingFollowUpScreenshot = nil
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                if model.agentDetailTaskID != nil {
                    if agentDetailFollowUpImages.count < NotchModel.composeImageLimit {
                        agentDetailFollowUpImages.append(payload.image)
                    }
                } else if model.isSplitFollowUpActive {
                    if splitFollowUpImages.count < NotchModel.composeImageLimit {
                        splitFollowUpImages.append(payload.image)
                    }
                } else {
                    model.attachCapturedScreenshot(image: payload.image, fallbackText: nil)
                }
                if model.open { refocusInput() }
            }
        }
        .onChange(of: model.inputFocusNonce) { _, _ in
            if model.open {
                refocusInput()
            }
        }
        .onChange(of: model.showSettings) { wasOpen, isOpen in
            if wasOpen && !isOpen && model.open {
                refocusInput()
            }
        }
        .onChange(of: model.isScreenCaptureOpen) { wasCapturing, nowCapturing in
            if wasCapturing && !nowCapturing && model.open {
                refocusInput()
            }
        }
        .onAppear {
            if model.open {
                refocusInput()
            }
        }
    }

    /// The provider and model in effect — what the ⌘⇧I picker opens on. Read straight
    /// from the store rather than mirrored into state: a pick closes the popover, so the
    /// body re-reads on the next summon and can never show a stale selection.
    private var selectedProvider: Provider { APIKeyStore.selectedProvider }

    /// The wire id in effect, with the sentinels resolved (an empty override, or a CLI
    /// backend's legacy "codex" / "grok" / "claude", all mean "this provider's
    /// default") — mirrors the settings chip.
    private var selectedModelID: String { Self.resolvedModelID(selectedProvider) }

    static func resolvedModelID(_ p: Provider) -> String {
        let id = APIKeyStore.storedModel(for: p)
        if p == .codex, id.isEmpty || id == "codex" { return p.defaultModel }
        if p == .grokCode, id.isEmpty || id == "grok" { return p.defaultModel }
        if p == .copilotCode, id.isEmpty || id == CopilotCLIService.defaultSentinel {
            return p.defaultModel
        }
        if p == .claudeCode, id.isEmpty || id == "claude" { return p.defaultModel }
        if p == .commandCode, id.isEmpty || id == CommandCodeCLIService.defaultSentinel {
            return p.defaultModel
        }
        if p == .piCode, id.isEmpty || id == PiCLIService.defaultSentinel {
            return p.defaultModel
        }
        if p == .dshCode, !DshCLIService.models.contains(id) { return p.defaultModel }
        if p == .cursorCode, id.isEmpty || id == CursorCLIService.defaultSentinel {
            return p.defaultModel
        }
        return id.isEmpty ? p.defaultModel : id
    }

    /// Re-arm the PromptField's first-responder latch. `focusTrigger` only fires on
    /// a false→true edge, so when `focused` is already true (e.g. coming back to
    /// idle without the panel ever closing) we must drop it first, then raise it
    /// next runloop — otherwise there's no edge and the new field never grabs focus.
    /// The small delay also lets SwiftUI finish swapping the field in.
    private func refocusInput() {
        // The ⌘F bar holds the caret while it is open. A turn that finishes
        // streaming, or any other re-arm here, must not take it back; closing
        // the bar refocuses the prompt (see `threadSearchOpen` above).
        guard !model.threadSearchOpen else { return }
        focused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { focused = true }
    }

    // MARK: - Idle

    private var idleView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.showSettings {
                // Settings owns the whole body when open — the "Ask anything" prompt is
                // hidden, since you're configuring the app, not asking a question. Its
                // own "‹ SETTINGS" header carries the way back (gear / Esc / chevron).
                InlineSettingsView(model: model)
                    // Settings is a full-height, text-heavy two-column surface. The
                    // shared module transition also scales and spring-slides its
                    // sidebar while the island widens from idle → settings, so the
                    // two spatial animations compound into a visible rebound across
                    // every sidebar label on first open. Mount it at its final
                    // geometry and only dissolve the pixels; the island itself still
                    // carries the open/width motion.
                    .transition(.opacity)
            } else if model.showWhatsNew {
                // What's New owns the whole body, like settings — the idle prompt is
                // hidden while the user reads the release notes. Its own back chevron
                // (and Esc) carries the way home.
                WhatsNewView(model: model)
                    .transition(moduleTransition)
            } else if DebugFeatureFlags.historySplitView, recentListShown {
                splitHistoryView
                    .transition(moduleTransition)
            } else if useImmersiveHistory {
                // Immersive recent list: the input floats as a translucent header
                // over a tall scroll surface that reaches UP behind it. Rows scroll
                // under the input and frost + fade out — present but pushed back —
                // so the panel reads as one continuous surface, not a stack of
                // blocks. Only taken once the list overflows (`useImmersiveHistory`);
                // a short list keeps the calm compact layout below.
                immersiveHistoryView
            } else {
                // While ↑/↓ recall is walking the history, the slot above the input
                // shows a "which of how many" counter instead of the copied-image
                // preview — the preview is irrelevant to a recalled question, and the
                // counter tells you how far back you've stepped. An active agent
                // compose repurposes the slot: the ambient clipboard preview is
                // suppressed (its context chips live *below* the input), but an image
                // the user explicitly ⌘V-pasted into the task shows here — that's
                // part of the task being written, not noise over it.
                // The selection carried in from the app the user came from gets a
                // row of its own rather than a turn in the slot below: an image
                // pasted onto the same prompt must not hide the fact that a
                // selection is riding along too.
                // Unified threads (Settings → Chat): the end of the main thread's
                // newest answer, above the prompt, while Enter would continue it.
                // A two-finger pull (or a click) opens it into the thread's
                // result page — see `mainThreadReveal`.
                // The unified threads guide's invitation holds the peek's slot
                // until Start, or until a question goes to the main thread.
                if showsLicenseThanks {
                    // The thanks is the main thread's newest message: its peek,
                    // so opening it into the thread changes nothing on screen.
                    // Without unified threads there is no peek; the line alone.
                    if let peek = model.mainThreadPeek,
                       peek.answer.text == L("license.thread.thanks") {
                        mainThreadReveal(peek.item, answer: peek.answer, live: peek.live)
                            .transition(moduleTransition)
                    } else {
                        LicenseThanksInvite()
                            .transition(moduleTransition)
                    }
                } else if showsWelcomeInvite {
                    WelcomeGuideInvite(model: model)
                        .transition(moduleTransition)
                } else if showsUnifiedIntroInvite {
                    UnifiedIntroInvite(model: model)
                        .transition(moduleTransition)
                } else if showsAutoRetireInvite {
                    AutoRetireInvite(model: model)
                        .transition(moduleTransition)
                } else if let nudge = featureNudgeInvite {
                    FeatureNudgeInvite(model: model, nudge: nudge)
                        .transition(moduleTransition)
                } else if showsMainThreadPeek, let peek = model.mainThreadPeek {
                    mainThreadReveal(peek.item, answer: peek.answer, live: peek.live)
                        .transition(moduleTransition)
                }
                if !model.droppedFiles.isEmpty {
                    droppedFilesLine
                        .padding(.bottom, 8)
                        .transition(moduleTransition)
                }
                if !model.agentComposeActive {
                    if let recall = model.recallPosition {
                        recallCounterLine(recall)
                            .transition(moduleTransition)
                    } else if !model.askComposeImages.isEmpty {
                        ComposeImagesAttachedLine(images: model.askComposeImages) {
                            model.removeAskComposeImage(at: $0)
                        }
                        .padding(.bottom, 8)
                        .transition(moduleTransition)
                    }
                } else if !model.agentComposeImages.isEmpty {
                    ComposeImagesAttachedLine(images: model.agentComposeImages) {
                        model.removeAgentComposeImage(at: $0)
                    }
                    .padding(.bottom, 8)
                    .transition(moduleTransition)
                }

                // The prompt and the bucket row share one box, so a thread pull
                // can fold them into the follow-up row as a unit (see
                // `ThreadRevealBottom`); at rest the box adds nothing.
                VStack(alignment: .leading, spacing: 0) {
                    // The invitation takes the prompt's place until Start or ×.
                    if !showsWelcomeInvite && !showsUnifiedIntroInvite
                        && !showsAutoRetireInvite && featureNudgeInvite == nil {
                        idleInputRow
                    }

                    // (The `/` command menu is NOT in this stack — it lives in its own
                    // borderless window, hung under the input by `MenuCardWindow`. It
                    // takes no space here, moves nothing, and is free to overhang the
                    // island's edge.)

                    // The bucket row (XII: agent-to-Codex): the destination pill as
                    // fixed chrome below the input, with the folder / model / effort
                    // chips unfurling beside it while Agent is armed — same slot and
                    // glass language as the one-tap presets. It rides the panel even
                    // with no agent CLI installed: the pill is now where the routing
                    // (Ask / Note / Remind) shows itself, so it can't be optional.
                    // (Both the pill and the Recent chevron leave the row while
                    // Recent is expanded — the chevron moves to the manage bar's
                    // bottom-right — so the row itself drops out when nothing is left.)
                    if bucketRowHasContent {
                        bucketRow
                            .transition(moduleTransition)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // The rest height holds still once a pull is moving. A
                    // reading before the first step still counts: a line sent
                    // from the prompt empties the field as its reveal starts.
                    // Unmeasured, a collapse that started before the idle page
                    // ever showed takes its first reading.
                    idleBottomLatest = height
                    guard !model.threadPulling || idleBottomHeight == 0
                            || model.threadPullLive.progress == 0 else { return }
                    idleBottomHeight = height
                    model.idleBottomRestHeight = height
                }
                // A reading held back during a pull is taken when it ends.
                // Without this, a box that changed mid-pull (a long line sent,
                // the prompt back to one row) kept the old height, and every
                // later pull settled that far too tall, then dropped.
                .onChange(of: model.threadPulling) { _, pulling in
                    guard !pulling, idleBottomLatest > 0,
                          idleBottomLatest != idleBottomHeight else { return }
                    idleBottomHeight = idleBottomLatest
                    model.idleBottomRestHeight = idleBottomLatest
                }
                .modifier(ThreadRevealBottom(live: model.threadPullLive,
                                             active: model.threadPulling,
                                             restHeight: idleBottomHeight,
                                             targetHeight: Self.composerRowHeight,
                                             sideInset: NotchBody.resultSideInset,
                                             standIn: RevealStill(key: [model.text, focused ? "focused" : ""]) {
                                                 followUpStandIn
                                             }
                                             .equatable()))

                // Agent runs' presence (XII: agent-to-Codex): one status line per
                // task — the live activity while it works, the outcome once it
                // settles. These live ONLY inside the opened Recent list (they ride
                // the TOP of `historyList`), never as a standalone strip in this
                // resting compact view — tap the Recent chevron to see them. While a
                // run is live the chevron carries the "N running" count as the sole
                // resting cue; the rows themselves stay behind that disclosure.

                // The recent list expands below the prompt once the clock is tapped.
                // (The immersive variant above handles the overflowing case.)
                if recentHasContent && model.showHistory {
                    historySection
                        // An overflowing list carries a 12pt fade reserve of its
                        // own (`compactTopFade`), which takes the place of this gap.
                        .padding(.top, compactListOverflows ? 0 : 12)
                        .transition(moduleTransition)
                }

                // The note-save feedback line (Saving… / Added to Notes / error).
                // Only present when there's something to say — when there's nothing it
                // takes ZERO height, so the resting prompt is just the 48pt input. A
                // line classified as a note routes to Apple Notes without changing the
                // surface, and this quiet cue is the only sign it landed there.
                if let feedback = noteFeedbackContent {
                    feedback
                        .padding(.top, 8)
                        .transition(moduleTransition)
                }
            }
        }
        // The note-save feedback unfurls/fades on the panel's standard module spring,
        // matching the recent list right above it.
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.noteSaving)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.lastSavedNote)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.noteError)
        // Typing folds the recent list from `text.didSet` (showHistory = false) —
        // a model-side write with NO withAnimation around it, so without these keys
        // the fold (and the immersive⇄flat layout swap that rides on hasText /
        // showHistory) was a hard pop instead of the module spring every *other*
        // open/close path plays. Same spring as those withAnimation call sites.
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: model.showHistory)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: model.hasText)
    }

    /// The main-thread peek shows only while the line in the prompt would join
    /// the main thread: not over an agent task, a prompt shortcut (chord or `/`),
    /// a carried-in selection, or an armed `/loop`, which all start threads of
    /// their own. A pasted image takes the peek's slot: the thumbnail strip
    /// sits where the peek was instead of stacking under it.
    /// The unified threads guide's invitation, in the peek's slot and in place
    /// of the prompt.
    private var showsUnifiedIntroInvite: Bool {
        guard showsMainThreadPeek, !showsLicenseThanks, !showsWelcomeInvite,
              let intro = model.unifiedIntro else { return false }
        return intro.threadID == nil
    }

    /// A license that just landed: its thanks, in the same slot, ahead of
    /// every invitation, until the panel next closes.
    private var showsLicenseThanks: Bool {
        showsMainThreadPeek && model.licenseThanksShowing
    }

    /// The first-run guide's invitation, in the same slot, after the license
    /// thanks and ahead of the others.
    private var showsWelcomeInvite: Bool {
        guard showsMainThreadPeek, !model.licenseThanksShowing,
              let guide = model.welcomeGuide else { return false }
        return guide.threadID == nil
    }

    /// Tap-to-send answers to a decision the last answer waits on
/// (`NotchModel.quickReplies`), under that answer once its last bubble has
/// landed. Drawn like `WelcomeGuideChoices`.
private struct QuickReplyChoices: View {
    @ObservedObject var model: NotchModel
    let answerID: UUID
    let replies: [String]
    @ObservedObject private var pacer = BubblePacer.shared

    var body: some View {
        if !pacer.typing(answerID) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
        }
    }

    @ViewBuilder private var buttons: some View {
        ForEach(replies, id: \.self) { reply in
            GlassTextButton(title: reply, fontSize: Tokens.TypeSize.form) {
                model.sendQuickReply(reply)
            }
        }
    }
}

/// The Auto retirement guide's invitation, in the same slot.
    private var showsAutoRetireInvite: Bool {
        guard showsMainThreadPeek, !showsLicenseThanks, !showsWelcomeInvite, !showsUnifiedIntroInvite,
              let guide = model.autoRetire else { return false }
        return guide.threadID == nil
    }

    /// A feature nudge's invitation, in the same slot, after the unified
    /// threads guide's.
    private var featureNudgeInvite: NotchModel.FeatureNudge? {
        guard showsMainThreadPeek, !showsLicenseThanks, !showsWelcomeInvite, !showsUnifiedIntroInvite,
              !showsAutoRetireInvite,
              let nudge = model.featureNudge, nudge.threadID == nil else { return nil }
        return nudge
    }

    private var showsMainThreadPeek: Bool {
        !model.agentComposeActive
            && model.promptShortcutMode == nil
            && model.loopIntervalMinutes == nil
            && model.askComposeImages.isEmpty
            && model.droppedFiles.isEmpty
    }

    // MARK: - Main-thread reveal (Unified threads)

    /// Visible height of the peek at rest: the bottom edge of the newest
    /// answer's last card and a sliver above it — and the gap under it.
    /// None on the floating card: its prompt shows no peek, and a pull still
    /// opens the thread from there.
    private var peekHeight: CGFloat { metrics.floating ? 0 : 30 }
    private var peekGap: CGFloat { metrics.floating ? 0 : 6 }
    /// The follow-up row on one line: `ComposerBox`'s resting height.
    private static let composerRowHeight: CGFloat = Tokens.Control.rail
    /// The result page's text column plus the turn stack's 8pt trailing inset.
    /// The reveal lays the thread out at this width at every progress, so no
    /// line re-wraps while the panel widens under it.
    private var resultStackWidth: CGFloat {
        metrics.resultWidth - (Self.panelPadding + Self.resultSideInset) * 2
    }

    /// Where a thread pull ends: the result page's geometry for the thread it
    /// opens, from the same constants `resultView` is built on. Short thread:
    /// header row + 18pt gap, the whole stack, the 12pt gap, the follow-up row.
    /// Long thread: the 407pt scroller pinned to its bottom — the last turn
    /// rests 64pt (runway + anchor) above the frame's bottom, where the
    /// follow-up floats — with the top fade and frost under the header.
    ///
    /// Before `onGeometryChange` reports the live height of a pull's turn
    /// stack, falls back to the cached measurement for this exact thread or a
    /// synchronous estimate so frame 0 never targets a 0pt viewport.
    private func revealTargets(for thread: [NotchModel.Turn], itemID: UUID) -> ThreadRevealTargets {
        let drawn = thread.filter(\.isDrawn)
        let drawnCount = drawn.count
        let shownPartial = Self.revealTurns(of: thread).count < drawnCount
        let effectiveHeight: CGFloat
        let effectivePartial: Bool
        if revealThreadHeight > 0 {
            effectiveHeight = revealThreadHeight
            effectivePartial = revealThreadPartial || shownPartial
        } else if let cache = model.mainThreadRevealCache,
                  cache.itemID == itemID,
                  cache.drawnCount == drawnCount,
                  cache.lastTurnID == drawn.last?.id,
                  cache.lastTurnLength == (drawn.last?.text.count ?? 0),
                  abs(cache.width - resultStackWidth) < 0.5 {
            effectiveHeight = cache.height
            effectivePartial = cache.partial || shownPartial
        } else {
            let estimated = Self.estimatedThreadHeight(thread, ceiling: answerMaxHeight,
                                                       width: metrics.resultWidth)
            effectiveHeight = max(estimated, peekHeight)
            effectivePartial = shownPartial
        }
        guard effectiveHeight > answerMaxHeight || effectivePartial else {
            return ThreadRevealTargets(headerSlot: revealHeaderHeight + 18,
                                       viewport: effectiveHeight, gap: 12, fade: 0)
        }
        let tail = clippedBottomRunway + 2
        return ThreadRevealTargets(headerSlot: 0,
                                   viewport: clippedAnswerMaxHeight + resultHeaderReach - tail,
                                   gap: tail - Self.composerRowHeight,
                                   fade: resultHeaderReach)
    }

    /// The main thread above the idle prompt. At rest it is the peek: the
    /// newest answer, drawn by `turnView` exactly as the thread draws it,
    /// clipped to `peekHeight`, faded and frosted toward the top. During a pull
    /// (`NotchModel.threadPullProgress`) it lays out the thread's recent turns
    /// and opens toward the result page — see `ThreadRevealTop`. A click plays
    /// the same open.
    private func mainThreadReveal(_ item: NotchModel.HistoryItem,
                                  answer: NotchModel.Turn,
                                  live: [NotchModel.Turn]?) -> some View {
        let pulling = model.threadPulling
        // A sent line's reveal draws the live thread — its new question and the
        // answer on the way; a pull draws the saved row. A round still streaming
        // on the main thread is not on the row yet: the peek draws its question
        // and answer from the round's mirror.
        let thread = model.threadPullSubmitting ? model.turns : (live ?? item.conversation)
        let resting = live.map { turns in
            Array(turns.filter { $0.isDrawn || $0.id == answer.id }.suffix(2))
        } ?? [answer]
        let shown = pulling ? Self.revealTurns(of: thread) : resting
        let targets = revealTargets(for: thread, itemID: item.id)
        // The three drawn parts are frozen on their data (`RevealStill`): the
        // reveal re-runs its layout every animation frame, and without the
        // freeze every turn's body — markdown, link cards — re-ran with it.
        return ThreadRevealTop(
            live: model.threadPullLive,
            active: pulling,
            targets: targets,
            peekHeight: peekHeight,
            peekGap: peekGap,
            floating: metrics.floating,
            sideInset: NotchBody.resultSideInset,
            showsHeader: pulling,
            header: RevealStill(key: [model.isAnswerPinned, headerChipsShown]) {
                resultHeader()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        revealHeaderHeight = $0
                    }
            }
            .equatable(),
            thread: RevealStill(key: RevealThreadKey(turns: shown, measures: pulling)) {
                revealThread(shown, in: thread, itemID: item.id, measures: pulling)
                    .frame(width: resultStackWidth, alignment: .leading)
            }
            .equatable())
        .contentShape(Rectangle())
        .onTapGesture { model.animateThreadPullOpen() }
        .exemptsDoubleClickPin()
        .onAppear {
            model.installThreadPullMonitor()
            syncThreadPullSpan(for: targets)
        }
        .onChange(of: targets) { _, next in syncThreadPullSpan(for: next) }
        .onChange(of: idleBottomHeight) { _, _ in syncThreadPullSpan(for: targets) }
        .onChange(of: pulling) { _, isPulling in
            // A pull that settled back leaves nothing measured behind: the next
            // result page (a new question) must size itself from scratch.
            guard !isPulling, model.mode == .idle else { return }
            revealThreadHeight = 0
            revealThreadPartial = false
            measuredAnswerHeight = 0
            model.lastMeasuredAnswerHeight = 0
        }
    }

    /// The turn stack the reveal draws — the same views and spacing as the
    /// result page's (`growingConversation` / `clippedConversation`). While a
    /// pull is under way its height is the thread's measured height: it sets
    /// the reveal's target and seeds `measuredAnswerHeight`, so the result page
    /// the pull hands over to mounts in the same layout.
    private func revealThread(_ turns: [NotchModel.Turn], in thread: [NotchModel.Turn],
                              itemID: UUID, measures: Bool) -> some View {
        let drawnThread = thread.filter(\.isDrawn)
        let drawnCount = drawnThread.count
        let lastTurn = drawnThread.last
        let partial = turns.count < drawnCount
        let stackWidth = resultStackWidth
        let record = { (height: CGFloat) in
            guard height > 0 else { return }
            revealThreadPartial = partial
            revealThreadHeight = height
            measuredAnswerHeight = height
            model.lastMeasuredAnswerHeight = height
            model.mainThreadRevealCache = NotchModel.MainThreadRevealCache(
                itemID: itemID,
                drawnCount: drawnCount,
                lastTurnID: lastTurn?.id,
                lastTurnLength: lastTurn?.text.count ?? 0,
                width: stackWidth,
                height: height,
                partial: partial
            )
            model.threadPullMeasured()
        }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(turns) { turn in
                    turnView(turn, thread: thread, threadID: itemID, peek: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(turn.id)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: RevealMeasure.self) {
                RevealMeasure(height: $0.size.height, measures: measures)
            } action: { m in
                guard m.measures else { return }
                record(m.height)
            }
        }
        .padding(.trailing, 8)
    }

    /// The turns a pull/collapse lays out: only enough newest turns to safely
    /// fill the non-scrolling reveal viewport (~343pt max, budgeted to ~520pt).
    /// Building 10 turns / 3000 chars of offscreen markdown + LinkCards on the
    /// first frame of `beginThreadCollapse()` stalled the main thread for ~0.5s
    /// even though everything above the top ~343pt is clipped out of sight.
    private static func revealTurns(of thread: [NotchModel.Turn]) -> [NotchModel.Turn] {
        let visible = thread.filter(\.isDrawn)
        guard !visible.isEmpty else { return [] }
        var start = visible.endIndex
        var estimatedHeight: CGFloat = 0
        var count = 0
        while start > 0 {
            start -= 1
            count += 1
            let turn = visible[start]
            let charBudget = turn.role == "user"
                ? min(turn.text.count, foldedQuestionCharacters) : turn.text.count
            // Conservative lower-bound height per turn: bubble chrome + spacing (~48pt),
            // wrapped lines (~20pt per 28 chars), plus any embedded link/card chrome.
            let lines = CGFloat(max(1, (charBudget + 27) / 28))
            let hasLink = turn.text.contains("http://") || turn.text.contains("https://")
            estimatedHeight += 36 + lines * 18 + (hasLink ? 64 : 0)
            if count >= 8 || estimatedHeight >= 540 { break }
        }
        return Array(visible[start...])
    }

    /// The pull follows the fingers point for point: the distance that reaches
    /// progress 1 is how much the panel grows, held to a range a trackpad
    /// stroke covers comfortably.
    private func syncThreadPullSpan(for targets: ThreadRevealTargets) {
        let opened = targets.headerSlot + targets.viewport + targets.gap + Self.composerRowHeight
        let rest = peekHeight + peekGap + idleBottomHeight
        model.updateThreadPullSpan(min(max(opened - rest, 160), 420))
    }

    /// Lightweight visual twin of the follow-up `ComposerBox` for the second half
    /// of a pull. Avoids mounting a second AppKit `PromptField` (`NSTextView`)
    /// during gesture tracking while matching the exact pill geometry, fill, rim,
    /// and text/placeholder styling.
    private var followUpStandIn: some View {
        let slotFloor = Self.splitRailChip - 12
        let fieldHeight = PromptField.lineHeight(for: Self.followUpFontSize)
        let rowHeight = max(slotFloor, fieldHeight)
        let shape = NotchBody.composerShape(height: rowHeight + 12)
        return HStack(alignment: .bottom, spacing: 6) {
            if !license.locked {
                HStack(spacing: 4) {
                    AttachPlusChip(flat: false, action: {}, chipSize: Self.splitRailChip)
                    ComposerRoundChip(mark: PhosphorIcons.microphone, flat: false, chipSize: Self.splitRailChip) {}
                }
            }
            HStack(alignment: .bottom, spacing: 6) {
                ZStack(alignment: .leading) {
                    if model.text.isEmpty {
                        followUpPlaceholderLabel
                            .sfFont(Self.followUpFontSize)
                            .foregroundStyle(Tokens.placeholder)
                            .lineLimit(1)
                            .padding(.leading, PromptField.textInset)
                    } else {
                        Text(model.text)
                            .sfFont(Self.followUpFontSize)
                            .foregroundStyle(Tokens.text1)
                            .lineLimit(1)
                            .padding(.leading, PromptField.textInset)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)

                if followUpHasDraft {
                    SendButton(compact: true) {}
                        .frame(height: slotFloor)
                }
            }
            .padding(.leading, 13)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background {
                LiquidGlassFieldChrome(
                    hasText: followUpHasDraft,
                    isFocused: focused,
                    invalid: false,
                    height: Double(rowHeight + 12),
                    showClearButton: false,
                    showsDroplet: false,
                    onClear: {}
                )
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// The idle prompt field, with the live note-error reset wired in. Shared by
    /// the flat idle layout and the immersive history header so the field — and
    /// all its focus/IME plumbing — exists exactly once, never duplicated.
    /// An armed agent folder swaps the placeholder: the same field is now
    /// composing Codex's task, and the ghost text should say so. A mode pinned by
    /// `/` swaps it the same way ("Write a note…"), since an empty field has no
    /// glyphs for the inline ghost to trail — see `idlePlaceholderKey`.
    private var idleInputRow: some View {
        inputRow(
            placeholder: L(model.idlePlaceholderKey),
            followUp: false)
            .onChange(of: model.text) { _, _ in
                // Editing the field clears a stale note-save error so the cue
                // doesn't linger over a line the user is actively rewriting.
                if model.noteError != nil { model.noteError = nil }
            }
            // The floating card's corners are too round for the 15pt inset alone.
            .padding(.leading, metrics.floating ? 6 : 0)
            // The idle page has no header, so the input row's free strip is its
            // tear-off grip — see `detachGrip`.
            .background(detachGrip)
    }

    /// The idle page's tear-off grip: a transparent sheet laid BEHIND the row,
    /// so dragging its free strip pulls the prompt out into its own composer
    /// window (`DetachedSession.compose`) while everything drawn on top keeps
    /// its own mouse. That layering is the point — a grip wrapped *around* the
    /// row would be an ancestor of the prompt field, and dragging to select text
    /// would tear the panel off the bezel. Behind it, the field (and every chip)
    /// hit-tests first and the grip only ever sees the empty space beside them.
    ///
    /// That invisibility is also why it carries `grabCursor()`: the hand is the
    /// only thing telling you the strip is grabbable at all.
    @ViewBuilder
    private var detachGrip: some View {
        if NotchModel.popOutEnabled, !metrics.floating {
            Color.clear
                .contentShape(Rectangle())
                .grabCursor()
                .gesture(detachDragGesture)
        }
    }

    /// Take the immersive (input-floats-over-scroll) layout only when the recent
    /// list is both open and long enough to scroll. A short list that fits has
    /// nothing to flow under the input, so it keeps the calm compact layout —
    /// matching the same `> 6` overflow calibration the list itself uses.
    ///
    /// A pending copied-image preview doesn't force the compact fallback: it rides
    /// inside the immersive floating header above the input, and the runway grows to
    /// clear that taller header — so the frosted immersive surface stays consistent
    /// whether or not a preview is present.
    private var useImmersiveHistory: Bool {
        model.showHistory
            && noteFeedbackContent == nil
            && recentBucketsNeedImmersiveLayout
    }

    /// Whether the open bucket has more than 6 rows. Only the bucket on screen
    /// counts: a Chat page with one row stays compact and as tall as that row,
    /// even when Agent has 20.
    private var recentBucketsNeedImmersiveLayout: Bool {
        let rows = model.recentScopeHistoryCount
            + (model.agentComposeActive ? agentManager.tasks.count : 0)
        return rows > 6
    }

    /// Whether the active bucket has anything to disclose. Agent tasks belong only
    /// to Agent's Recent surface; Chat is Ask / Notes / Reminders history alone.
    private var recentHasContent: Bool {
        // The split experiment is one conversation browser, not a compose-bucket
        // page. Keep its disclosure available for every saved conversation and for
        // live Agent tasks that do not have a history row yet.
        if DebugFeatureFlags.historySplitView {
            return model.unifiedHistoryCount > 0
        }
        return model.recentScopeHistoryCount > 0
            || (model.agentComposeActive && !agentManager.tasks.isEmpty)
    }

    /// True while the Recent list is on screen (flat `historySection` or its
    /// immersive variant). The Ask|Agent bucket pill hides in this state — an
    /// expanded Recent view shouldn't also carry the compose-family switch.
    private var recentListShown: Bool {
        recentHasContent && model.showHistory
    }

    // MARK: - Immersive history

    /// The immersive recent layout: a tall scroll surface with the prompt floating
    /// over its top as a translucent header. The list's content reaches up behind
    /// the header (`immersiveTopReach`), so rows scroll under the input and frost +
    /// fade out rather than ending on a hard cut — the panel reads as one
    /// continuous surface. The manage bar (the ⋯ chip at bottom-left, the Recent
    /// chevron at bottom-right) FLOATS across the bottom as fixed chrome: the list
    /// runs full-height *behind* it, so rows can scroll down past the buttons and
    /// stay partly visible through/around the glass.
    private var immersiveHistoryView: some View {
        ZStack(alignment: .top) {
            historyList(immersive: true)
        }
            .overlay(alignment: .top) {
                // Front: the floating header — NO background of its own. The glass
                // shell must read identically whether the panel is collapsed or
                // expanded, so the prompt sits directly on the same translucent
                // material as the resting state. Legibility of the rows passing
                // behind comes entirely from the list's own top fade + blur (see
                // `historyList(immersive:)`).
                VStack(alignment: .leading, spacing: 0) {
                    // A pending copied-image preview rides INSIDE the floating
                    // header, above the prompt. The runway (`immersiveTopReach`,
                    // measured from this header's real height) grows to keep the
                    // first row clear. Same slot swap as the flat layout: an
                    // active agent compose shows its pasted attachment instead.
                    if !model.droppedFiles.isEmpty {
                        droppedFilesLine
                            .padding(.bottom, 8)
                    }
                    if model.agentComposeActive {
                        if !model.agentComposeImages.isEmpty {
                            ComposeImagesAttachedLine(images: model.agentComposeImages) {
                                model.removeAgentComposeImage(at: $0)
                            }
                            .padding(.bottom, 8)
                        }
                    } else if !model.askComposeImages.isEmpty {
                        ComposeImagesAttachedLine(images: model.askComposeImages) {
                            model.removeAskComposeImage(at: $0)
                        }
                        .padding(.bottom, 8)
                    }
                    idleInputRow
                    // The bucket row rides the immersive header too — but only while
                    // it still carries something (an active compose). The destination
                    // pill and the Recent chevron both leave it once the list is up,
                    // and an empty row would just pad the header.
                    if bucketRowHasContent {
                        bucketRow
                    }
                    // Agent status rows do NOT ride the header — they scroll with the
                    // recent list as its newest rows (see `historyList(immersive:)`),
                    // so a running task isn't pinned over the top of the scroll.
                }
                .padding(.bottom, 6)
                // Measure the header's real height so runway/frost track it.
                // A header with a preview is taller than a bare input; the preference feeds
                // measuredImmersiveHeaderHeight so immersiveTopReach adapts.
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: ImmersiveHeaderHeightKey.self, value: geo.size.height
                        )
                    }
                )
            }
            .onPreferenceChange(ImmersiveHeaderHeightKey.self) { h in
                let measured = max(h, NotchBody.immersiveHeaderBaseline)
                if didMeasureImmersiveHeader {
                    // A later change (preview appearing/clearing) slides the runway
                    // so the list shifts smoothly rather than snapping.
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                        measuredImmersiveHeaderHeight = measured
                    }
                } else {
                    // First measurement of this open: land it silently. Animating
                    // here forces an animated second layout pass that stalls the
                    // expand start.
                    didMeasureImmersiveHeader = true
                    measuredImmersiveHeaderHeight = measured
                }
            }
            // Fixed bottom chrome: the ⋯ chip and the Recent chevron, FLOATING over the
            // bottom corners of the full-height list. Because it's an overlay (not a sibling), the list runs
            // its whole height behind it — rows scroll down past the buttons and stay
            // partly visible through/around the translucent glass capsules. The glass
            // material gives the buttons enough body to stay legible over moving rows.
            .overlay(alignment: .bottom) {
                // Pull the bar tighter into the bottom corners than the body's
                // uniform 15pt inset would leave it: negative padding lands it 10pt
                // from each edge — the same 10 left and right, so the ⋯ and the
                // Recent chevron end up equidistant from their own panel edge —
                // still clear of the 30pt NotchShape corner arc at the bar's height.
                manageBar
                    .padding(.horizontal, -5)
                    .padding(.bottom, -5)
            }
            .transition(moduleTransition)
    }

    // MARK: - Note save feedback

    /// The line under the input after a note save — `nil` when there's nothing to
    /// report, so the row simply doesn't exist (zero height) and the resting prompt
    /// is just the input.
    ///
    /// Deliberately quiet: no icons, no colour, no echo of what was typed — just one
    /// small line in the same `text4` grey as RECENT and the timestamps, so a save
    /// confirms without ever shouting. The success path settles to "Added to Notes";
    /// "Saving…" reads the same grey while the write is in flight. The error path is
    /// the one exception — it's actionable (usually "grant permission"), so it gets
    /// a touch more presence (text2, still no loud icon/colour) to make sure it's
    /// seen, since silently failing to save would be worse than a quiet cue.
    private var noteFeedbackContent: AnyView? {
        if let err = model.noteError {
            return AnyView(
                Text(err)
                    .sfFont(Tokens.TypeSize.label)
                    .foregroundStyle(Tokens.text2)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            )
        }
        // Both save paths now store their full display string (e.g.
        // "Added to Reminders · Daily" / "Added to Notes") in lastSavedNote,
        // so the cue text is whatever the model put there — no binary rebuild here.
        if let cue = model.lastSavedNote {
            return AnyView(feedbackLine(cue))
        }
        if model.noteSaving {
            return AnyView(feedbackLine(L("input.saving")))
        }
        return nil
    }

    /// One line of the calm note-save feedback: small, `text4` grey, no icon —
    /// the same whisper as the RECENT label.
    private func feedbackLine(_ text: String) -> some View {
        Text(text)
            .sfFont(Tokens.TypeSize.label)
            .tracking(0.2)
            .foregroundStyle(Tokens.text4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One chip per file dropped on the island (`NotchModel.handleFileDrop`),
    /// in the selection chip's slot and face, each with its own ×.
    private var droppedFilesLine: some View {
        HStack(spacing: 6) {
            ForEach(Array(model.droppedFiles.enumerated()), id: \.offset) { index, file in
                SelectionContextChip(selection: file.text,
                                     icon: file.isFolder ? "folder" : "doc.text",
                                     label: file.name) {
                    model.removeDroppedFile(at: index)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The ↑/↓ recall counter shown above the input while walking history: a small
    /// clock glyph + "pos / total" (newest = 1), so you can see
    /// how far back the current recalled question sits.
    private func recallCounterLine(_ recall: (pos: Int, total: Int)) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(icon: "clock.arrow.circlepath")
                .sfFont(Tokens.TypeSize.caption, weight: .semibold)
                .foregroundStyle(Tokens.text4)
                .baselineOffset(-1)
            Text("\(recall.pos) / \(recall.total)")
                .sfFont(Tokens.TypeSize.meta, weight: .medium)
                .monospacedDigit()
                .tracking(0.3)
                .contentTransition(.numericText(value: Double(recall.pos)))
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: recall.pos)
                .foregroundStyle(Tokens.text4)
                .lineLimit(1)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 8)
    }

    // MARK: - Agent to Codex (XII: agent-to-Codex)

    /// An engine's real brand mark, tinted like the surrounding text — the vendors'
    /// own glyphs, never an SF-symbol stand-in. Shared with the ⌘⇧I agent picker
    /// (`AgentEngineMark`), which lists the same engines' models.
    private func agentEngineMark(_ engine: AgentEngine, size: CGFloat,
                                    tint: Color) -> some View {
        AgentEngineMark(engine: engine, size: size, tint: tint)
    }

    /// The bucket row under the idle prompt — fixed chrome once a local agent
    /// CLI is installed: the Ask|Agent pill, and (while Agent is armed) the
    /// compose chips unfurled beside it. The pill is the panel's one explicit
    /// top-level choice; everything the classifier does (note/remind routing)
    /// happens invisibly inside its Ask half.
    private var bucketRow: some View {
        HStack(spacing: 6) {
            // The Ask|Agent switch — and the compose chips that unfurl beside it —
            // drop out while the Recent list is expanded: the recall view shouldn't
            // also carry the compose-family chrome.
            if !recentListShown {
                // Trial ended: the mode switch and the model chips hide; only
                // the way to a license stays on this row.
                if !license.locked {
                    if !composerOnly,
                       model.agentComposeActive || model.effectiveSubmitPanel == .chat {
                        HStack(spacing: model.unifiedThreadsEnabled ? 0 : 4) {
                            attachChip
                            VoiceInputChip(model: model, flat: model.unifiedThreadsEnabled)
                        }
                        .transition(.opacity)
                    }
                    if composerOnly {
                        // The menu bar chat has no button into Agent. While Agent
                        // is on (Shift-Tab), the label stays so a click leaves it.
                        if model.agentComposeActive {
                            UnifiedComposeModeControl(model: model)
                        }
                    } else if model.unifiedThreadsEnabled {
                        UnifiedComposeModeControl(model: model)
                    } else {
                        BucketTogglePill(model: model)
                    }
                    if model.agentComposeActive {
                        agentComposeChips
                            .transition(.opacity)
                    } else if !composerOnly, model.effectiveSubmitPanel == .chat {
                        // Notes and reminders never invoke an AI model, so their
                        // compose row should not advertise or offer one. The chip
                        // belongs only to Ask; switching back brings it back.
                        // (The card composer has it in its ⋯ menu.)
                        askModelChip
                            .transition(.opacity)
                    }
                    // `/loop` adds one chip after the model, on either side.
                    if model.loopIntervalMinutes != nil,
                       model.agentComposeActive || model.effectiveSubmitPanel == .chat {
                        loopIntervalChip
                            .transition(.opacity)
                    }
                }
                // The menu bar chat: a granted gift and a waiting build sit
                // after the model, the ⋯ group on the right edge.
                if composerOnly {
                    if !model.hasText && nono.justGrantedUSD > 0.0000005 {
                        giftCue
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                    // The island's ⋯ group: Release notes, History and
                    // Settings, each opening in its own window from the card.
                    // The pin sits here too, beside the header chips' one. In
                    // Agent, live runs show as "N running", which opens Recent.
                    let running = model.agentComposeActive ? agentManager.runningTasks.count : 0
                    Spacer(minLength: 8)
                    if showsLicenseCue {
                        licenseCue
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                    if !model.hasText && nono.justGrantedUSD <= 0.0000005 {
                        UpdatePill(flat: model.unifiedThreadsEnabled, compact: true)
                    }
                    // With messages on the card, its top right holds the pin,
                    // the sidebar and the ⋯ menu (History, Release notes,
                    // Settings) — `MenuBarChat.headerChips`, shown under the
                    // same rule — so this edge keeps only what has no place
                    // there: live Agent runs ("N running"). The gift, update
                    // and license chips above stay either way.
                    let headerShown = !model.agentComposeActive
                        && (!model.turns.isEmpty || model.mainThreadPeek != nil)
                    if !headerShown || running > 0 {
                        IdleTrailingCluster(
                            pinned: model.isAnswerPinned, recentOpen: false,
                            showsRecent: headerShown ? false : recentHasContent,
                            runningCount: running,
                            flat: model.unifiedThreadsEnabled,
                            alwaysShowsPin: !headerShown,
                            togglePin: {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                    model.toggleAnswerPin()
                                }
                            },
                            toggleRecent: { model.showHistory = true },
                            openSettings: headerShown ? nil : { model.openSettings() },
                            openReleaseNotes: headerShown ? nil : { model.showWhatsNew = true },
                            openHistory: headerShown ? nil : { HistoryArchiveWindowController.shared.present(model: model) })
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
            }
            // The Recent (+ pin) cluster rides this row's trailing edge — on the
            // same line as the Ask|Agent pill, pushed right by the spacer — instead
            // of hovering a row up in the input's trailing slot. It STAYS while
            // typing: the input's trailing slot carries no send hint any more, so
            // hiding the chevron mid-sentence only dropped the way into Recent and
            // left a hole on that edge. Handed over to the manage bar's trailing edge
            // once Recent is up (see `manageBar`), so the way out of the list sits in
            // the bottom-right corner. The menu bar chat's composer
            // (`composerOnly`) has nothing on this edge.
            if !recentListShown, !composerOnly {
                let cluster = idleTrailingCluster(flat: model.unifiedThreadsEnabled)
                // A grant that landed this launch holds the edge until it is tapped.
                let showsGift = !model.hasText && nono.justGrantedUSD > 0.0000005
                // A downloaded build: "New Version Available" + auto update.
                let showsUpdate = !model.hasText && !showsGift && UpdatePill.face(updater) != nil
                if !cluster.isEmpty || showsGift || showsLicenseCue || showsUpdate {
                    Spacer(minLength: 8)
                    // No license yet: the way to one, where the gift chip sits.
                    if showsLicenseCue {
                        licenseCue
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                    if showsGift {
                        giftCue
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                    if showsUpdate { UpdatePill(flat: model.unifiedThreadsEnabled) }
                    if !cluster.isEmpty { cluster }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.spring(response: 0.38, dampingFraction: 0.86),
                   value: nono.justGrantedUSD > 0.0000005)
        .padding(.top, 10)
        // The second grip on the idle page (see `detachGrip`): the bucket row's
        // free strip between the pill and the Recent cluster pulls the whole
        // prompt out into its own window.
        .background(detachGrip)
    }

    /// Whether the bucket row still has anything to draw. With Recent expanded the
    /// Ask|Agent pill and its compose chips hide, and the Recent cluster moves down
    /// to the manage bar, so the row can end up empty — and an empty row would still
    /// spend its 10pt top padding, padding out the immersive header for nothing.
    private var bucketRowHasContent: Bool {
        !recentListShown && !metrics.floating
    }

    /// The idle prompt's Recent-list disclosure (and, once pinned, the tack) as a
    /// glass cluster, configured against the model. Built here once and hosted in
    /// one of two places: the bucket row's trailing edge when a local agent CLI
    /// gives us that row, else the input row's own trailing slot.
    private func idleTrailingCluster(chipSize: CGFloat = Tokens.Control.chip,
                                     flat: Bool = false,
                                     moreMenu: Bool? = nil) -> IdleTrailingCluster {
        let moreMenu = moreMenu ?? flat
        return IdleTrailingCluster(
            pinned: model.isAnswerPinned,
            recentOpen: model.showHistory,
            showsRecent: recentHasContent,
            runningCount: DebugFeatureFlags.historySplitView
                ? agentManager.runningTasks.count
                : (model.agentComposeActive ? agentManager.runningTasks.count : 0),
            chipSize: chipSize,
            flat: flat,
            togglePin: {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.toggleAnswerPin()
                }
            },
            toggleRecent: {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.showHistory.toggle()
                    // Closing via the chevron drops any keyboard highlight; opening
                    // starts un-highlighted (the caret stays in the input).
                    model.highlightedHistoryIndex = nil
                }
            },
            openSettings: moreMenu ? {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.openSettings()
                }
            } : nil,
            openReleaseNotes: moreMenu ? {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.openWhatsNew(on: nil)
                }
            } : nil,
            openHistory: moreMenu ? {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    _ = model.collapseHistory()
                }
                HistoryArchiveWindowController.shared.present(model: model)
            } : nil
        )
    }

    /// `/loop`'s interval chip. Its card hangs off the chip like the folder
    /// chip's: a minutes field, then the presets.
    private var loopIntervalChip: some View {
        let minutes = model.loopIntervalMinutes ?? LoopInterval.lastMinutes
        return AgentComposeChip(title: L("loop.every", LoopInterval.short(minutes)),
                                flat: model.unifiedThreadsEnabled,
                                action: { model.showLoopIntervalPicker.toggle() },
                                icon: {
            PhosphorIcon(mark: PhosphorIcons.loop, size: 11)
        })
            .accessibilityLabel(L("loop.chip.help"))
            .fixedSize()
            .modifier(MenuCardWindow(
                open: model.showLoopIntervalPicker && ownsSharedMenus,
                onDismiss: { _ in model.showLoopIntervalPicker = false },
                card: {
                    AnyView(LoopIntervalMenuCard(
                        selected: minutes,
                        onSelect: { value in
                            model.loopIntervalMinutes = value
                            model.showLoopIntervalPicker = false
                        },
                        onDone: { model.showLoopIntervalPicker = false },
                        onClear: { model.clearLoop() }))
                }))
    }

    /// The Ask bucket's model chip — the Ask-side twin of the agent compose chips,
    /// riding the same slot beside the pill. It names the model in effect and, on
    /// tap, opens the Ask recents quick menu (`AskRecentModelPickerView`) — the
    /// agent card's little glass sibling, switching BYOK recents and Notchi's
    /// lineup from the same bottom-row menu the agent card uses for engines.
    /// The full cross-provider catalog stays reachable from Settings via
    /// "More models…". The popover hangs off the chip itself — a menu should pop
    /// from the control that opened it, not float detached under the island the
    /// way the keyboard-summoned pickers do. Reads the selection straight from
    /// the store like the settings chip, so the chip can never show a stale model.
    ///
    /// With nothing configured it names the gap instead — "Choose model…" in the
    /// danger ink, the one chip in the row that is reporting a problem rather than
    /// a setting. Not the selected provider's *default* model: a fresh install
    /// would then advertise a model with no key behind it.
    ///
    /// Where the tap goes then depends on what's already on the machine. A signed-in
    /// `codex` / `claude` / `grok` / `cmd` / `pi` CLI is a *working backend that
    /// needs no key* — so
    /// if any are there, the menu lists them (tagged CLI) and one click is the whole
    /// setup. Only with none of them does it fall through to Settings.
    private var askModelChip: some View {
        AgentComposeChip(title: model.isConfigured
                            ? ModelRatings.prettyName(for: selectedModelID,
                                                      provider: selectedProvider)
                            : L("model.choose"),
                         tint: model.isConfigured ? nil : Tokens.danger.opacity(0.62),
                         fontSize: composeChipFontSize,
                         fontWeight: composeChipFontWeight,
                         // Chat is the only mode that shows this chip. Its old
                         // 6pt vertical padding sat above the 22pt mode word and
                         // ⋯, so leaving Chat for Capture shortened the panel.
                         flat: model.unifiedThreadsEnabled,
                         action: { openAskModelPicker() }, icon: { EmptyView() })
        .fixedSize()
        // Hung in its own clear panel, exactly like the `/` card — the chip's
        // screen rect is re-read on every layout pass, so a pick that re-titles
        // (and resizes) the chip carries the card with it instead of stranding it.
        .modifier(MenuCardWindow(
            open: model.showAskModelPicker && ownsSharedMenus,
            onDismiss: { _ in model.showAskModelPicker = false },
            card: { askModelPickerCard }))
    }

    /// The model chip's click: the model menu, or Settings when there is no
    /// model to choose yet.
    private func openAskModelPicker() {
            if canPickAskModel {
                prepareAskModels()
                model.showAskModelPicker.toggle()
            } else {
                model.settingsSection = "Model"
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.openSettings()
                }
            }
    }

    /// There is a model to choose: a key, or a signed-in CLI. Otherwise the
    /// model's place opens Settings.
    private var canPickAskModel: Bool {
        model.isConfigured || !availableCLIProviders.isEmpty
    }

    /// What the model menu lists, fetched as it opens.
    private func prepareAskModels() {
        // The menu pins our own models for a subscriber, and nothing else
        // on this surface ever asks the gateway — so ask on open. A no-op
        // once a token exists and a snapshot has landed.
        if NoNoAccount.shared.snapshot == nil {
            Task { await NoNoAccount.shared.load() }
        }
        // The keyed providers' live catalogs, cached for an hour. Not
        // `loadAll`: the CLI probes it also runs list nothing here.
        Task { await catalog.loadKeyed() }
    }

    private var askModelPickerCard: AnyView {
        askModelPickerCard(onDone: { model.showAskModelPicker = false })
    }

    private func askModelPickerCard(onDone: @escaping () -> Void) -> AnyView {
                AnyView(AskRecentModelPickerView(
                    sections: askModelSections,
                    selectedProvider: selectedProvider,
                    selectedModelID: selectedModelID,
                    onSelect: { row in
                        ModelCatalogStore.select(provider: row.provider, model: row.id)
                    },
                    onDone: onDone)
                    .menuCardBackground())
    }

    /// The card composer's ⋯ on the right of its line, the +'s twin: the model
    /// first, then History, Release notes and Settings. Its menu is a card in
    /// its own window (`MenuCardWindow`), so it grows downward out of the
    /// button even where the card's own window ends under the composer. The
    /// model row opens the model menu beside it on hover, as a submenu.
    private var composerMoreChip: some View {
        ComposerRoundChip(mark: PhosphorIcons.Mark(asset: "ph.dots-three"),
                          flat: model.unifiedThreadsEnabled) {
            model.isCardMoreMenuOpen.toggle()
        }
        .accessibilityLabel(L("recent.manage"))
        // Pointing at it looks for a build, which then shows as the
        // composer's update chip.
        .onHover { if $0 { UpdaterService.shared.check(ifOlderThan: 60) } }
        .modifier(MenuCardWindow(
            open: model.isCardMoreMenuOpen && ownsSharedMenus,
            lowerTrailing: true,
            onDismiss: { _ in model.isCardMoreMenuOpen = false },
            card: {
                let close = { model.isCardMoreMenuOpen = false }
                let showsModel = !license.locked && !model.agentComposeActive
                    && model.effectiveSubmitPanel == .chat
                return AnyView(ComposerMoreCard(
                    modelTitle: showsModel
                        ? (model.isConfigured
                           ? ModelRatings.prettyName(for: selectedModelID, provider: selectedProvider)
                           : L("model.choose"))
                        : nil,
                    canPickModel: canPickAskModel,
                    entries: MenuBarChat.moreMenuEntries(model: model, opensWindow: false),
                    prepareModels: { prepareAskModels() },
                    modelCard: { askModelPickerCard(onDone: close) },
                    openModelSettings: {
                        close()
                        DispatchQueue.main.async { openAskModelPicker() }
                    },
                    close: close)
                    .manageMenuCardBackground())
            }))
    }

    /// The prompt's first line, which the + and ⋯ center on.
    private var composerChipLine: CGFloat {
        PromptField.lineHeight(for: MenuBarChat.answerFont)
    }

    @ViewBuilder
    private var composerLeadingChips: some View {
        if !license.locked,
           model.agentComposeActive || model.effectiveSubmitPanel == .chat {
            HStack(spacing: model.unifiedThreadsEnabled ? 0 : 4) {
                attachChip
                    .frame(height: composerChipLine)
                VoiceInputChip(model: model, flat: model.unifiedThreadsEnabled)
                    .frame(height: composerChipLine)
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var composerTrailingChip: some View {
        if composerHasMore {
            composerMoreChip
                .frame(height: composerChipLine)
        } else if !license.locked, !model.agentComposeActive,
                  model.effectiveSubmitPanel == .chat {
            askModelChip
                .frame(height: composerChipLine)
        }
    }

    private func updateComposerStacked() {
        guard composerOnly else { return }
        let wrapped = inputHeight > composerChipLine + 2 || model.text.contains("\n")
        if !composerStacked {
            if wrapped {
                withAnimation(NotchBody.promptGrowth) { composerStacked = true }
            }
            return
        }
        if model.text.isEmpty && caretWidth == 0 {
            withAnimation(NotchBody.promptGrowth) { composerStacked = false }
            return
        }
        guard !wrapped else { return }
        let limit = composerInlineFieldWidth
        guard limit > 0 else { return }
        let singleLineWidth = (model.text as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: MenuBarChat.answerFont)]
        ).width
        let effectiveWidth = max(singleLineWidth, caretWidth)
        if effectiveWidth + PromptField.textInset * 2 + 12 < limit {
            withAnimation(NotchBody.promptGrowth) { composerStacked = false }
        }
    }

    /// The card composer's bottom row holds something besides the + and the
    /// model, which sit on the prompt's line (+ left, ⋯ right). Shown only
    /// then: the row never appears on hover alone.
    private var composerBottomRowHasContent: Bool {
        let headerShown = !model.agentComposeActive
            && (!model.turns.isEmpty || model.mainThreadPeek != nil)
        let running = model.agentComposeActive ? agentManager.runningTasks.count : 0
        return model.agentComposeActive
            || model.loopIntervalMinutes != nil
            || nono.justGrantedUSD > 0.0000005
            || showsLicenseCue
            || (!model.hasText && UpdatePill.face(updater) != nil)
            || !headerShown || running > 0
    }

    /// + on the left of the bottom row: attach files or photos, or a folder
    /// (`NotchModel.pickAttachmentFiles` / `pickAttachmentFolder`).
    private var attachChip: some View { attachChip(flat: model.unifiedThreadsEnabled) }

    private func attachChip(flat: Bool, chipSize: CGFloat = Tokens.Control.chip) -> some View {
        AttachPlusChip(flat: flat, action: {
            model.isAttachMenuOpen.toggle()
        }, chipSize: chipSize)
        .modifier(MenuCardWindow(
            open: model.isAttachMenuOpen && ownsSharedMenus,
            onDismiss: { _ in model.isAttachMenuOpen = false },
            card: {
                AnyView(AttachMenuCard(
                    filesTitle: L(model.agentComposeActive ? "attach.photos" : "attach.files"),
                    onScreenshot: {
                        model.isAttachMenuOpen = false
                        model.captureScreenshotForCurrentComposer()
                    },
                    onFiles: {
                        model.isAttachMenuOpen = false
                        model.pickAttachmentFiles()
                    },
                    onFolder: {
                        model.isAttachMenuOpen = false
                        model.pickAttachmentFolder()
                    })
                    .menuCardBackground())
            }))
    }

    /// The Ask chip's quick menu, in three captioned sections: Notchi's free
    /// models, Notchi's pay-as-you-go models, then the user's own keys and
    /// signed-in CLIs. Within each section: an Auto router first, then the
    /// selection in effect and the most recently asked-through models
    /// (`AskModelMRU`), then (Notchi) the featured models and the rest of the
    /// lineup, or (own keys) every model of each provider the user has a key
    /// for (`askBYOKRows`). Recents skip keyed/CLI providers that can't serve
    /// right now and Notchi ids the gateway no longer lists. The same model on
    /// Notchi and on the user's key is two rows.
    ///
    /// With nothing configured there are no recents worth listing — the "selection
    /// in effect" is a provider default nobody chose and every MRU slot is empty —
    /// so the own section becomes the CLI offer instead: whichever of the local
    /// agent CLIs is installed and signed in, ready to use as-is.
    private var askModelSections: [AskRecentModelPickerView.Section] {
        typealias Row = AskRecentModelPickerView.Row
        typealias Section = AskRecentModelPickerView.Section
        let lineup = askNotchiLineup
        var recents: [Row] = []
        if model.isConfigured {
            func add(_ r: Row) {
                guard !recents.contains(r) else { return }
                if r.provider.isFirstParty {
                    guard lineup.contains(r) else { return }
                } else {
                    guard ModelCatalogStore.ready(r.provider) else { return }
                }
                recents.append(r)
            }
            add(Row(provider: selectedProvider, id: selectedModelID))
            for e in AskModelMRU.entries { add(Row(provider: e.provider, id: e.model)) }
            recents = Array(recents.prefix(AskModelMRU.capacity))
        } else {
            recents = availableCLIProviders.map {
                Row(provider: $0, id: APIKeyStore.effectiveModel(for: $0) ?? $0.defaultModel)
            }
        }
        let auto = lineup.filter(AskRecentModelPickerView.isAuto)
        let featured = AskRecentModelPickerView.featuredNotchiIDs.compactMap { id in
            lineup.first { $0.id == id }
        }
        var notchi: [Row] = []
        for r in auto + recents.filter(\.provider.isFirstParty) + featured + lineup
        where !notchi.contains(r) {
            notchi.append(r)
        }
        let free = notchi.filter(Self.isFreeNotchiRow)
        let paid = Self.byVendor(notchi.filter { !Self.isFreeNotchiRow($0) })
        var own = recents.filter { !$0.provider.isFirstParty }
        own += askBYOKRows.filter { !own.contains($0) }
        var ownProviders: [Provider] = []
        var ownByProvider: [Provider: [Row]] = [:]
        for r in own {
            if ownByProvider[r.provider] == nil { ownProviders.append(r.provider) }
            ownByProvider[r.provider, default: []].append(r)
        }
        var result: [Section] = [
            Section(title: L("nono.pricing.freeModels"), rows: free, folded: true, tag: "Notchi"),
            Section(title: L("nono.pricing.payAsYouGo"), rows: paid, folded: true, tag: "Notchi"),
        ]
        for p in ownProviders {
            if let rows = ownByProvider[p], !rows.isEmpty {
                result.append(Section(
                    title: p.displayName,
                    rows: rows,
                    folded: true,
                    group: L("model.picker.ownKeys")
                ))
            }
        }
        return result
    }

    /// Auto first, then OpenAI, Anthropic, Google and every other vendor.
    /// Rows of one vendor keep the order they came in.
    private static func byVendor(_ rows: [AskRecentModelPickerView.Row]) -> [AskRecentModelPickerView.Row] {
        let order = ["OpenAI", "Anthropic", "Google"]
        func rank(_ r: AskRecentModelPickerView.Row) -> Int {
            if AskRecentModelPickerView.isAuto(r) { return -1 }
            let vendor = AskRecentModelPickerView.detailModel(for: r).info.vendor
            return order.firstIndex(of: vendor) ?? order.count
        }
        return rows.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// Input and output both $0 in the live lineup. A row whose rates have not
    /// loaded is not free.
    private static func isFreeNotchiRow(_ r: AskRecentModelPickerView.Row) -> Bool {
        guard let pricing = AskRecentModelPickerView.detailModel(for: r).info.notchiPricing
        else { return false }
        return pricing.inputPerMTok == 0 && pricing.outputPerMTok == 0
            && (pricing.cachedInputPerMTok ?? 0) == 0
    }

    /// Every model of every configured third-party provider (keyed, custom, or
    /// signed-in CLI), in the provider's own catalog order: the live list once
    /// fetched, the bundled/CLI catalog before. Read straight from the catalog —
    /// `rows(selected:)` sorts and folds every provider, which on a gateway is
    /// hundreds of rows per open.
    private var askBYOKRows: [AskRecentModelPickerView.Row] {
        guard model.isConfigured else { return [] }
        return Provider.offered
            .filter { !$0.isFirstParty && ModelCatalogStore.ready($0) }
            .flatMap { p -> [AskRecentModelPickerView.Row] in
                let live = catalog.liveByProvider[p]?.map(\.id) ?? []
                let ids = live.isEmpty ? p.availableModels : live
                return ids.map { AskRecentModelPickerView.Row(provider: p, id: $0) }
            }
    }

    /// Notchi's lineup for the Ask chip's menu: every model the gateway
    /// currently serves, whether or not this account has asked through it.
    /// Listed even when the balance is empty or capped — the menu grays those
    /// rows (`AskRecentModelPickerView.unavailable`) instead of dropping them.
    /// Free models switched off in Settings are left out (`NotchiModelVisibility`).
    ///
    /// The lineup is the live `/v1/models` snapshot (`liveByProvider`).
    /// Until that fetch lands, the bundled `auto-us` row keeps the section
    /// from being empty — never a remembered id, which would turn this
    /// into a recents list of models already used.
    private var askNotchiLineup: [AskRecentModelPickerView.Row] {
        guard ModelCatalogStore.ready(.nono) else { return [] }
        let live = catalog.liveByProvider[.nono]?.map(\.id) ?? []
        let ids = live.isEmpty ? Provider.nono.availableModels : live
        return NotchiModelVisibility.ordered(ids, id: { $0 })
            .map { AskRecentModelPickerView.Row(provider: .nono, id: $0) }
    }

    /// The agent CLIs that are installed *and* signed in right now — real backends
    /// that need no key, so with nothing else configured they are the shortest way
    /// out of an unusable Ask. Each service's `isAvailable` is a warm cache after
    /// the launch warm-up, so reading it during a render costs nothing.
    private var availableCLIProviders: [Provider] {
        var out: [Provider] = []
        if ClaudeCLIService.isAvailable { out.append(.claudeCode) }
        if CodexCLIService.isAvailable { out.append(.codex) }
        if GrokCLIService.isAvailable { out.append(.grokCode) }
        if CopilotCLIService.isAvailable { out.append(.copilotCode) }
        if CursorCLIService.isAvailable { out.append(.cursorCode) }
        if CommandCodeCLIService.isAvailable { out.append(.commandCode) }
        if PiCLIService.isAvailable { out.append(.piCode) }
        if DshCLIService.isAvailable { out.append(.dshCode) }
        return out
    }

    /// The folder chip menu's rows: the project in effect first, then the other
    /// recently worked-in ones (`AgentFolderMRU`, dead paths already dropped). No
    /// padding — every row is a project the user actually worked in.
    private var agentFolderRows: [URL] {
        var rows: [URL] = []
        if let current = model.agentComposeFolder { rows.append(current) }
        for f in AgentFolderMRU.entries where !rows.contains(f) { rows.append(f) }
        return Array(rows.prefix(AgentFolderMRU.capacity))
    }

    /// The agent compose chips beside the pill: the task's three facts as glass
    /// chips in the clipboard presets' own language — the folder the agent will
    /// work in (tap to re-pick; "choose" until one has ever been picked), the
    /// model (one menu mixing every engine's entries; picking a model picks its
    /// engine), and the reasoning effort. The way out is the pill's Ask half.
    /// The input above is composing the task description; Enter starts the run.
    /// The compose chips' type, shared by Chat's model chip and Agent's
    /// folder + model chips so switching modes keeps the row's text size.
    private var composeChipFontSize: CGFloat {
        model.unifiedThreadsEnabled ? UnifiedComposeModeControl.fontSize : Tokens.TypeSize.label
    }

    private var composeChipFontWeight: Font.Weight {
        model.unifiedThreadsEnabled ? .regular : .light
    }

    private var agentComposeChips: some View {
        HStack(spacing: 6) {
            AgentComposeChip(title: Self.compactFolderTitle(
                                        model.agentComposeFolder?.lastPathComponent)
                                    ?? L("agent.folder.choose"),
                                fontSize: composeChipFontSize,
                                fontWeight: composeChipFontWeight,
                                flat: model.unifiedThreadsEnabled,
                                action: {
                // With projects to switch between, the chip is a menu like its
                // model neighbours; with nothing to list (first-ever agent, or a
                // single remembered project) a one-row menu would be theatre —
                // go straight to the file panel.
                if agentFolderRows.count > 1 {
                    model.showAgentFolderPicker = true
                } else {
                    model.pickAgentFolder()
                }
            }, icon: { EmptyView() })
            .fixedSize()
            // Same chip-hung card as the model menus, in its own clear panel.
            .modifier(MenuCardWindow(
                open: model.showAgentFolderPicker && ownsSharedMenus,
                onDismiss: { _ in model.showAgentFolderPicker = false },
                card: {
                    AnyView(AgentFolderPickerView(
                        folders: agentFolderRows,
                        selected: model.agentComposeFolder,
                        onSelect: { model.selectAgentFolder($0) },
                        onBrowse: { model.pickAgentFolder() },
                        onDone: { model.showAgentFolderPicker = false })
                        .menuCardBackground())
                }))

            // Model + reasoning effort read as ONE chip — "Claude Opus xhigh".
            // Clicking it opens the same model+effort quick picker ⌘⇧I summons,
            // not an NSMenu — so both front doors land on one card and behave
            // identically.
            // The title tracks the armed pick LIVE — a model or effort chosen in
            // the open card re-titles the chip on the spot, no waiting for the
            // card to close. The card itself stays exactly where it opened: it
            // doesn't hang off the chip (whose width moves with the title) but
            // off the frozen point below — see `agentChipAnchorX`.
            AgentComposeChip(title: agentModelEffortTitle,
                             fontSize: composeChipFontSize,
                             fontWeight: composeChipFontWeight,
                             flat: model.unifiedThreadsEnabled,
                             action: {
                model.showAgentPicker = true
            }, icon: { EmptyView() })
            .fixedSize()
            // The card hangs off a 1pt probe pinned under the chip's centre —
            // a point, not the chip's own frame. Same place the card has always
            // opened (bottom edge, centred), but re-titling the chip can't drag
            // it sideways mid-pick. Placed with `.position` (a real layout
            // placement, which is what the probe reports as its screen rect) —
            // `.offset` is a render-time transform the probe's own frame ignores,
            // which would land the card at the chip's leading edge instead. In
            // the background, so the chip's own button keeps every click.
            .background {
                GeometryReader { g in
                    Color.clear
                        .frame(width: 1, height: 1)
                        .modifier(MenuCardWindow(
                            open: model.showAgentPicker && ownsSharedMenus,
                            centered: true,
                            onDismiss: { _ in model.showAgentPicker = false },
                            card: {
                                AnyView(AgentModelPickerView(
                                    choices: AgentEngine.available.flatMap(\.modelChoices),
                                    selectedEngine: model.agentArmedEngine,
                                    selectedModelID: model.agentModelID,
                                    selectedEffort: model.agentEffort,
                                    onSelectModel: { choice in
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                            model.selectAgentModel(choice)
                                        }
                                    },
                                    // Same spring as the model pick, so the chip's title
                                    // (and width) catches the new effort as a glide
                                    // rather than a jump.
                                    onSelectEffort: { effort in
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                            model.agentEffort = effort
                                        }
                                    },
                                    onDone: { model.showAgentPicker = false })
                                    // Resolve the Claude aliases to concrete model names ("opus" →
                                    // "Claude Opus 4.8") so the rows can say what they actually run;
                                    // cached + TTL'd, so this is usually a no-op, and the labels fill
                                    // in reactively when a real probe lands.
                                    .task { catalog.resolveClaudeAliases() }
                                    .menuCardBackground())
                            }))
                        // The chip's bottom-centre — where the card has always
                        // hung from — held at the width the chip had when it opened.
                        .position(x: agentChipAnchorX ?? g.size.width / 2,
                                  y: g.size.height)
                        // Track the centre while the card is down; hold it still
                        // for as long as the card is up.
                        .onChange(of: g.size.width, initial: true) { _, w in
                            guard !model.showAgentPicker || agentChipAnchorX == nil
                            else { return }
                            agentChipAnchorX = w / 2
                        }
                        // Catch up once the card is gone: the title (and with it
                        // the chip's width) may well have changed under it, and
                        // the next open has to hang off the NEW centre.
                        .onChange(of: model.showAgentPicker) { _, open in
                            if !open { agentChipAnchorX = g.size.width / 2 }
                        }
                }
            }
        }
    }

    /// The folder chip's title, middle-truncated in the STRING rather than by
    /// the Text: the chip is `.fixedSize()` (without it the row's fixed-size
    /// menu chips squeeze it and SwiftUI trims even a short name to "not…"),
    /// so a pathological folder name must be bounded here instead.
    private static func compactFolderTitle(_ name: String?) -> String? {
        guard let name else { return nil }
        guard name.count > 22 else { return name }
        return name.prefix(12) + "…" + name.suffix(9)
    }

    /// The model chip's title: the explicit pick's label, or the engine's plain
    /// name when the run rides the CLI-config default. The vendor family word is
    /// dropped the same way the picker's rows drop it — "Claude Opus 4.8" reads
    /// as "Opus 4.8", "GPT-5.1-Codex" as "5.1-Codex" — so the merged chip stays a
    /// tight "Opus 4.8 xhigh" instead of restating the vendor on every run.
    private var agentModelTitle: String {
        let engine = model.agentArmedEngine
        if let id = model.agentModelID,
           let choice = engine.modelChoices.first(where: { $0.id == id }) {
            if engine == .pi {
                return PiCLIService.shortDisplayName(forID: id)
            }
            return Self.strippingModelFamily(choice.label, engine: engine)
        }
        return engine.displayName
    }

    /// Drop the leading vendor family word from a model label — codex labels are
    /// "GPT-…", claude labels "Claude …", so the chip shows only the model. Mirrors
    /// `AgentModelPickerView.shortLabel`; labels without the prefix pass through.
    private static func strippingModelFamily(_ label: String, engine: AgentEngine) -> String {
        let family: String
        switch engine {
        case .codex:  family = "gpt"
        case .claude: family = "claude"
        case .grok:   family = "grok"
        // Command Code fronts a dozen labs — there is no one family word to drop,
        // and the vendor is exactly what tells its models apart. PI reaches this
        // fallback only for labels without a concrete catalog id; concrete PI ids
        // use `shortDisplayName` above so the provider stays in the picker only.
        // Cursor is the third of that kind: its rows are Codex, Claude, Gemini,
        // Composer — no single family word to drop.
        case .commandCode, .pi, .cursor, .dsh: return label
        }
        for sep in ["-", " "] {
            let p = family + sep
            if label.lowercased().hasPrefix(p), label.count > p.count {
                return String(label.dropFirst(p.count))
            }
        }
        return label
    }

    /// The merged model+effort chip's title: the model on its own while effort
    /// rides its CLI default, or "model effort" once a level is picked — the
    /// effort trails as the bare lowercase level (`xhigh`), no separator, no
    /// dash, so the line stays quiet and only names the effort when it's set.
    private var agentModelEffortTitle: String {
        guard let effort = model.agentEffort else { return agentModelTitle }
        return "\(agentModelTitle) \(effort.rawValue)"
    }

    /// The panel presence of agent runs — one quiet line per task, never a card.
    /// Presence and reading are separate things: a bead and one phrase, nothing
    /// else. While a run works the line is the live activity and the leading slot
    /// breathes a soft tint pulse; once it settles a glass bead lights the slot and the line
    /// falls back to the task's own name. A tap opens the run's Recent record in the result view — the
    /// same conversation surface every other thread reads in. Outcome prose,
    /// clocks, file counts and the work trail all belong in that record, not
    /// here: this is a glance surface.
    private var agentStatusRows: some View {
        // spacing 0 so a stack of agent rows keeps the SAME vertical rhythm as the
        // Recent rows below (each row carries its own 9pt vertical pad — see
        // `agentStatusRow`), instead of an airier gap that reads as "bigger padding".
        VStack(alignment: .leading, spacing: 0) {
            // `tasks` is stored in spawn order; show it newest-first so the most
            // recently started run sits at the top of the list.
            if model.agentComposeActive {
                ForEach(agentManager.tasks.reversed()) { task in
                    agentStatusRow(task)
                }
            } else {
                // Ask loops live here; Agent already has its own loop rows.
                ForEach(chatLoops.listed.reversed()) { loop in
                    chatLoopRow(loop)
                }
            }
        }
    }

    private func agentStatusRow(_ task: AgentTaskManager.AgentTask) -> some View {
        agentListRow(id: task.id) {
            if task.isRunning || task.isLoopWaiting {
                // A live run opens its detail page — the full work trail,
                // streaming — instead of waiting for the record to exist. So
                // does a loop between rounds: it is still going, and the ⌘
                // card there can end it.
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    model.agentDetailTaskID = task.id
                }
            } else {
                openAgentRecord(task)
            }
        } label: {
            agentStatusRowLabel(task)
        }
    }

    /// The shell an agent line and a chat-loop line share: a Recent row. Same
    /// hover wash, press and fade (`HistoryRowStyle`). A control inside `label`
    /// (the ✕) is its own button and does not open the row.
    private func agentListRow<Label: View>(
        id: UUID,
        open: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: open) {
            label()
                .padding(.leading, 10)
                .padding(.trailing, 6)
                // Match the Recent rows' 9pt vertical pad so an agent line sits in
                // the same rhythm as the history below it.
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(HistoryRowStyle())
        // The row under the pointer swaps its clock for the ✕.
        .onHover { inside in
            withAnimation(.easeOut(duration: Tokens.rowFade)) {
                if inside { hoveredAgentRowID = id }
                else if hoveredAgentRowID == id { hoveredAgentRowID = nil }
            }
        }
    }

    private func agentStatusRowLabel(_ task: AgentTaskManager.AgentTask) -> some View {
        HStack(spacing: 8) {
            // A settled run marks its slot with a glass bead (blue done, red
            // failed, grey cancelled); a working one breathes a soft tint pulse.
            AgentStatusDot(running: task.isRunning, outcome: task.outcome)
            if task.isRunning {
                // What the run is doing right now, crossfading as the CLI reports
                // each step — the panel twin of the resting notch's ticker. The
                // changing words and the ticking clock are the "it's alive" signal.
                CrossfadeText(text: task.activity ?? L("agent.thinking"),
                              font: Tokens.TypeSize.form, color: Tokens.text3)
                    .tracking(-0.1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if task.loop != nil { loopTag }
                Spacer(minLength: 8)
                // No stop on the row: a run is stopped from its detail page,
                // where what it is doing is on screen.
                agentRowTrailing(task) { EmptyView() }
            } else {
                // Settled: just the task's own name — what was asked, not a
                // report of what came back. The dot already says how it went, and
                // the record behind the tap says the rest. The row body is the tap
                // target that opens it; the ✕ throws the row away without opening
                // (the record stays in Recent either way).
                Text(task.prompt)
                    .sfFont(Tokens.TypeSize.form)
                    .tracking(-0.1)
                    .foregroundStyle(task.outcome == .failure
                        ? Tokens.danger.opacity(0.9)
                        : (task.outcome == .cancelled ? Tokens.text3 : Tokens.text2))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if task.loop != nil { loopTag }
                Spacer(minLength: 8)
                if task.isLoopWaiting {
                    // Between loop rounds: when the next one starts. Nothing to
                    // throw away — the loop is still going.
                    loopCountdown(task.loop?.nextRoundAt)
                } else {
                    agentRowTrailing(task) {
                        agentCardButton("xmark", help: L("agent.dismiss")) {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                                agentManager.dismissFinished(taskID: task.id)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Loops in the task list

    /// The Loop label a loop's row carries after its name — the model card's
    /// `Tag`, as is.
    private var loopTag: some View {
        ModelDetailCard.Tag(text: L("hint.loop"))
            .fixedSize()
    }

    /// Interval chip on a running loop's header — quiet type, same card the
    /// compose chip opens, so the schedule can change without leaving the record.
    private func loopScheduleChip(minutes: Int,
                                  onSelect: @escaping (Int) -> Void) -> some View {
        LoopScheduleChip(minutes: minutes, open: $showLiveLoopIntervalPicker,
                         onSelect: onSelect)
    }

    /// When a waiting loop's next round starts, in the slot the elapsed clock
    /// holds on every other row.
    private func loopCountdown(_ next: Date?) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(((next ?? context.date)
                .timeIntervalSince(context.date)).rounded(.up)))
            HStack(spacing: 4) {
                PhosphorIcon(mark: PhosphorIcons.clock, size: 11)
                // Rolls like the elapsed clock (`agentElapsedLabel`); the
                // animation has to ride the Text for `numericText` to fire.
                Text(LoopInterval.countdown(TimeInterval(seconds)))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(seconds)))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: seconds)
            }
            .sfFont(Tokens.TypeSize.meta)
            .foregroundStyle(Tokens.text4)
            .lineLimit(1)
            .fixedSize()
        }
        .frame(minWidth: 18, minHeight: 18, alignment: .trailing)
    }

    /// A chat loop's line — the agent row's shape: bead, the loop's prompt, the
    /// Loop label, then the round's clock or the countdown to the next. A tap
    /// opens the thread; a finished loop leaves the list with that tap.
    private func chatLoopRow(_ loop: ChatLoopManager.ChatLoop) -> some View {
        agentListRow(id: loop.id) {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                model.openLoopThread(id: loop.threadID)
                if !loop.active { chatLoops.dismiss(loop.id) }
            }
        } label: {
            chatLoopRowLabel(loop)
        }
    }

    /// Whether the loop started its thread. A loop running in a conversation
    /// carries no Loop tag. A loop whose first round has not run has no thread
    /// yet, and will start one.
    private func loopStartedThread(_ id: UUID) -> Bool {
        model.history.first(where: { $0.id == id })?.loopBorn ?? true
    }

    private func chatLoopRowLabel(_ loop: ChatLoopManager.ChatLoop) -> some View {
        HStack(spacing: 8) {
            AgentStatusDot(running: loop.isRunning,
                           outcome: loop.isRunning ? nil : (loop.failed ? .failure : .success))
            Text(loop.prompt)
                .sfFont(Tokens.TypeSize.form)
                .tracking(-0.1)
                .foregroundStyle(loop.isRunning ? Tokens.text3
                                 : (loop.failed ? Tokens.danger.opacity(0.9) : Tokens.text2))
                .lineLimit(1)
                .truncationMode(.tail)
            if loopStartedThread(loop.threadID) { loopTag }
            Spacer(minLength: 8)
            if loop.roundStartedAt != nil {
                agentElapsedLabel(0)
            } else if loop.active {
                loopCountdown(loop.nextRoundAt)
            } else {
                ZStack(alignment: .trailing) {
                    if hoveredAgentRowID == loop.id {
                        agentCardButton("xmark", help: L("agent.dismiss")) {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                                chatLoops.dismiss(loop.id)
                            }
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    } else {
                        agentElapsedLabel(loop.lastRoundDuration)
                            .transition(.opacity)
                    }
                }
                .frame(minWidth: 18, minHeight: 18, alignment: .trailing)
            }
        }
    }

    /// The row's trailing slot. At rest it's the run's clock — ticking while the
    /// run works, frozen at its final duration once it settles — because that's
    /// what a glance wants to know. Only under the pointer does it become the ✕
    /// (`control`): the close affordance appears on the row you're aiming at,
    /// instead of a column of ✕s shouting at you down the whole list.
    private func agentRowTrailing<Control: View>(
        _ task: AgentTaskManager.AgentTask,
        @ViewBuilder control: () -> Control
    ) -> some View {
        ZStack(alignment: .trailing) {
            if hoveredAgentRowID == task.id, !task.isRunning {
                control()
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
            } else if task.isRunning {
                agentElapsedLabel(0)
                    .transition(.opacity)
            } else {
                // Settled: `elapsed` is pinned by `finishedAt`, so this is the
                // round's final duration, not a clock that keeps running.
                agentElapsedLabel(task.elapsed)
                    .transition(.opacity)
            }
        }
        // Hold the ✕'s width so swapping between clock and button can't shove
        // the line beside it around.
        .frame(minWidth: 18, minHeight: 18, alignment: .trailing)
    }

    /// The elapsed clock itself, in the same language as the collapsed notch's
    /// right ear: monospaced digits that roll rather than hard-cut on each tick.
    private func agentElapsedLabel(_ elapsed: TimeInterval) -> some View {
        EmptyView()
    }

    /// Open a settled run where it's actually read: its Recent record, in the
    /// result view. The row's job is done once the record is open, so it leaves
    /// the tray with the tap (the record itself stays in Recent regardless).
    /// While the run is live there's nothing filed yet — the tap waits.
    private func openAgentRecord(_ task: AgentTaskManager.AgentTask) {
        guard !task.isRunning else { return }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
            model.openThread(id: task.id)
            agentManager.dismissFinished(taskID: task.id)
        }
    }

    // MARK: - Agent run detail page

    /// The task behind the open agent detail page, if any — nil once the task
    /// leaves the tray (dismissed), which drops the page back to idle by itself.
    private var agentDetailTask: AgentTaskManager.AgentTask? {
        model.agentDetailTaskID.flatMap { id in
            agentManager.tasks.first { $0.id == id }
        }
    }

    /// Stable id for the tail spacer the detail scroll follows while streaming.
    private static let agentDetailBottomID = "agent-detail-bottom"
    /// The detail scroll's own coordinate space, and how far the content's end
    /// may sit below the viewport before the page stops chasing the tail.
    private static let agentDetailSpace = "agent-detail-scroll"
    private static let agentDetailTailSlack: CGFloat = 28
    private static let resultThreadSpace = "result-thread-scroll"

    /// Whether the trail's last entry is a paragraph the agent is writing right
    /// now. When it is, the trail already shows the words arriving and the
    /// one-line ticker under it would just repeat their tail; a folded reasoning
    /// block or a tool row shows no motion, so there the ticker still earns its
    /// place. Shared by the panel page and its torn-off twin.
    static func trailTailIsStreamingProse(_ log: [AgentLogEntry]) -> Bool {
        guard let last = log.last else { return false }
        return !last.mono && last.kind == .plain && !last.title.hasPrefix("› ")
    }

    /// Scroll to the newest line — but only while the reader is still at the
    /// tail. Shared by the two things that move it (a new row, and the trailing
    /// block growing token by token).
    private func followAgentDetailTail(_ proxy: ScrollViewProxy) {
        guard agentDetailFollowsTail else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(Self.agentDetailBottomID, anchor: .bottom)
        }
    }

    /// The detail scroll's height. Tuned so the whole page (26pt header + 10 gap
    /// + this + 10 gap + 34pt follow-up row = 320pt) matches the immersive
    /// history layout, whose 320pt list is the only thing that opens the island
    /// (its input header floats as an overlay, taking no layout height) — the
    /// agent page must never make the island taller than the recent list does.
    private let agentDetailScrollHeight: CGFloat = 240

    /// The gap under the scroll, and the runway the trail travels down into
    /// behind the floating composer. The composer's own 34pt box plus this gap
    /// is what the scroll's viewport absorbs (`agentDetailScrollViewport`).
    private let agentDetailFollowUpGap: CGFloat = 10
    private var agentDetailFollowUpReach: CGFloat {
        agentDetailFollowUpGap + NotchBody.followUpRowHeight
    }
    /// The scroll's real viewport height with the composer floating over it. The
    /// tail-follow test compares the content's bottom against this, so the two
    /// must be the same number.
    private var agentDetailScrollViewport: CGFloat {
        agentDetailScrollHeight + agentDetailFollowUpReach
    }

    /// A live run's detail page: the task prompt, then the full work trail —
    /// the agent's narration as prose, each tool call a collapsible mono row —
    /// with the activity ticker at the tail while it works, and the final
    /// report once it settles. Same information structure as the record a
    /// settled row opens; this is the during-the-run way in.
    private func agentDetailView(_ task: AgentTaskManager.AgentTask) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            agentDetailHeader(task)
            ZStack(alignment: .bottom) {
                ScrollViewReader { proxy in
                    NotchScrollView(
                        fade: .custom(start: true, end: true,
                                      startFade: ThreadScroll.runway,
                                      endFade: agentDetailFollowUpReach)
                    ) {
                        // What the record is made of — shared with the torn-off
                        // window so the page reads identically on both sides of a
                        // tear (`AgentRecordBody`).
                        agentDetailRecord(task)
                        // Runway: the trail rests below the header, then scrolls up into
                        // this empty band to fade + frost out — the same soft top edge
                        // the detached agent window wears (`ThreadScroll`), so the page
                        // reads identically on both sides of a tear.
                        .padding(.top, ThreadScroll.runway)
                        // Where the content's bottom edge currently sits inside the
                        // viewport — the one measurement that says whether the reader
                        // is at the tail. (macOS 14 is the floor here, so this is the
                        // GeometryReader form rather than `onScrollGeometryChange`.)
                        .background(GeometryReader { geo in
                            Color.clear.preference(
                                key: AgentDetailContentBottomKey.self,
                                value: geo.frame(in: .named(Self.agentDetailSpace)).maxY)
                        })
                    }
                    .coordinateSpace(name: Self.agentDetailSpace)
                    .onPreferenceChange(AgentDetailContentBottomKey.self) { bottom in
                        // Slack = how far the content's end sits BELOW the viewport's
                        // bottom edge. A screenful of tolerance, so the animated
                        // tail-follow's own intermediate frames never read as "the
                        // user scrolled away".
                        let atTail = bottom - agentDetailScrollViewport
                            <= Self.agentDetailTailSlack
                        if atTail != agentDetailFollowsTail { agentDetailFollowsTail = atTail }
                    }
                    // The round column parks below the top dissolve, not under
                    // it (same reach the detached window hands its sticky
                    // affordances).
                    .environment(\.stickyScrollTopInset, ThreadScroll.runway)
                    // Frost rests while the run streams (same discipline as the result
                    // view's ConditionalTopBlur): the blurred copy re-rasterizes on
                    // every content change, and a live trail changes constantly.
                    // Bands kept 4pt shorter than their runways so each tapers to
                    // clear before it reaches the nearest resting row.
                    .modifier(ConditionalEdgeBlur(
                        active: !task.isRunning,
                        topHeight: ThreadScroll.band,
                        bottomHeight: max(agentDetailFollowUpReach - 4, 0),
                        topRadius: ThreadScroll.blurRadius))
                    // Follow the tail while entries stream in, like a terminal —
                    // unless the reader has scrolled up, in which case the page
                    // stays where they put it (`agentDetailFollowsTail`).
                    .onChange(of: task.log.count) { _, _ in
                        followAgentDetailTail(proxy)
                    }
                    // The trailing block GROWS token by token now, which moves the
                    // tail without changing the row count.
                    .onChange(of: task.log.last?.title) { _, _ in
                        followAgentDetailTail(proxy)
                    }
                    .onAppear {
                        agentDetailFollowsTail = true
                        proxy.scrollTo(Self.agentDetailBottomID, anchor: .bottom)
                    }
                    // The way back down, offered only once the follow has released —
                    // otherwise the page is already there and the chip is noise.
                    .overlay(alignment: .bottom) {
                        if !agentDetailFollowsTail {
                            GlassIconButton(systemName: "chevron.down",
                                            help: L("agent.trail.toBottom"),
                                            size: Tokens.Control.header, glyphSize: 11,
                                            showsTooltip: false) {
                                agentDetailFollowsTail = true
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(Self.agentDetailBottomID, anchor: .bottom)
                                }
                            }
                            // Above the floating composer, not behind it.
                            .padding(.bottom, agentDetailFollowUpReach)
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                        }
                    }
                    .animation(.spring(response: 0.3, dampingFraction: 0.85),
                               value: agentDetailFollowsTail)
                }
                .frame(height: agentDetailScrollViewport)

                // A live follow-up box, same as the detached agent window carries. The
                // run is mid-reply, so Enter can't interrupt it — the line queues and
                // the manager dispatches it as the next round on settle (its "› "
                // marker joins the trail above the moment it lands). The box stays after
                // send, so several instructions can be lined up. It stays after the
                // run settles too, including a run stopped before it reported a
                // session id: that follow-up starts a fresh session in the folder.
                //
                // It FLOATS over the scroll's bottom rather than sitting under it —
                // the same one design the result view's follow-up wears, so the trail
                // dissolves behind the box instead of hard-cutting above a sibling row.
                agentDetailFollowUpRow(task)
            }
        }
    }

    /// The agent-detail page's follow-up input. Wired straight to the task's queue
    /// (`AgentTaskManager.followUp`) rather than the panel's submit routing — the
    /// page renders in `.idle` mode with empty `turns`, so `submitCurrent` would
    /// mis-route the line to the chat model. Placeholder says "queue" while a round
    /// is in flight, "ask a follow-up" once it settles.
    /// The page's follow-up box plus the ⌘ metadata chip beside it — the same
    /// pairing a reopened record wears (`followUpRow`). The chip is permanent
    /// here rather than earned: a live run always has an engine and a folder to
    /// name, and a chip that appeared only at settle would move the send button
    /// mid-run.
    /// `chipSize` is the ⌘ chip's diameter, the composer box's own height.
    /// The detail page's record. A loop reads one round at a time: the loop's
    /// prompt once at the top, then the chosen round and the round column beside
    /// it on the right (the newest, until another is picked).
    @ViewBuilder
    private func agentDetailRecord(_ task: AgentTaskManager.AgentTask) -> some View {
        if task.loop != nil {
            let items = loopRoundItems(task)
            let selected = selectedLoopRound(in: items)
            VStack(alignment: .leading, spacing: 14) {
                UserQuestionBubble(text: task.prompt, baseFont: Tokens.TypeSize.reading,
                                   isAgent: true)
                // The round column OVERLAYS the record rather than sitting
                // beside it in an HStack: the overlay's frame is the travel it
                // slides along to hold the visible top while the round scrolls
                // (see `LoopRoundSidebar`). The record keeps the same 104pt
                // gutter + 12pt gap the HStack gave it.
                VStack(alignment: .leading, spacing: 10) {
                    if let meta = agentRoundMeta(task, round: selected) {
                        Text(meta)
                            .sfFont(Tokens.TypeSize.meta)
                            .monospacedDigit()
                            .foregroundStyle(Tokens.text4)
                            .lineLimit(1)
                    }
                    // The trail scrolls DOWN into the runway, behind the
                    // floating composer, instead of ending on a hard cut.
                    AgentRecordBody(task: task,
                                    bottomID: Self.agentDetailBottomID,
                                    tailRunway: agentDetailFollowUpReach,
                                    onlyRound: selected,
                                    hidesLoopPrompts: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, LoopRoundSidebar.width + 12)
                .frame(minHeight: LoopRoundSidebar.height(rows: items.count),
                       alignment: .top)
                .overlay(alignment: .topTrailing) {
                    LoopRoundSidebar(items: items, selected: selected) {
                        pickLoopRound($0, in: items)
                    }
                }
            }
            .onChange(of: task.id) { _, _ in loopRoundSelection = nil }
        } else {
            // The trail scrolls DOWN into this, behind the floating composer,
            // instead of ending on a hard cut above a sibling row.
            AgentRecordBody(task: task,
                            bottomID: Self.agentDetailBottomID,
                            tailRunway: agentDetailFollowUpReach)
        }
    }

    /// A loop task's round column: every settled round (a typed follow-up named
    /// by its own words), then the round in flight.
    private func loopRoundItems(_ task: AgentTaskManager.AgentTask) -> [LoopRoundSidebar.Item] {
        var items = task.exchanges.enumerated().map { index, exchange in
            LoopRoundSidebar.Item(id: index,
                                  title: exchange.loopRound.map { L("loop.round", $0) }
                                      ?? exchange.prompt,
                                  isFollowUp: exchange.loopRound == nil)
        }
        if task.isRunning {
            let typed = task.log.last(where: { $0.title.hasPrefix("› ") })
                .map { String($0.title.dropFirst(2)) }
            items.append(LoopRoundSidebar.Item(
                id: task.exchanges.count,
                title: task.liveLoopRound.map { L("loop.round", $0) } ?? typed ?? task.prompt,
                isFollowUp: task.liveLoopRound == nil,
                running: true))
        }
        return items
    }

    /// The picked round, or the newest when none is picked (or the pick is gone).
    private func selectedLoopRound(in items: [LoopRoundSidebar.Item]) -> Int {
        if let picked = loopRoundSelection, items.contains(where: { $0.id == picked }) {
            return picked
        }
        return items.last?.id ?? 0
    }

    /// Picking the newest round goes back to following the newest.
    private func pickLoopRound(_ id: Int, in items: [LoopRoundSidebar.Item]) {
        loopRoundSelection = id == items.last?.id ? nil : id
    }

    /// "Round 3 · 14:25 · 1m 52s" above the chosen round.
    private func agentRoundMeta(_ task: AgentTaskManager.AgentTask, round: Int) -> String? {
        var parts: [String] = []
        if task.exchanges.indices.contains(round) {
            let exchange = task.exchanges[round]
            if let n = exchange.loopRound { parts.append(L("loop.round", n)) }
            if let start = exchange.startedAt {
                parts.append(start.formatted(date: .omitted, time: .shortened))
                if let end = exchange.finishedAt {
                    parts.append(NotchModel.formatAgentElapsed(end.timeIntervalSince(start)))
                }
            }
        } else if task.isRunning {
            if let n = task.liveLoopRound { parts.append(L("loop.round", n)) }
            parts.append(task.startedAt.formatted(date: .omitted, time: .shortened))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func agentDetailFollowUpRow(
        _ task: AgentTaskManager.AgentTask,
        requestsFocus: Bool = true,
        chipSize: CGFloat = Tokens.Control.rail
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 6) {
                // The box is exactly as tall as the chip beside it (the chip's
                // diameter less the box's own 12pt of padding), so the rail reads
                // as one line of controls rather than a tall box with small
                // buttons parked against it.
                agentDetailComposer(task, requestsFocus: requestsFocus,
                                    slotFloor: chipSize - 12)
                    .frame(maxWidth: .infinity)

                GlassIconButton(systemName: "command",
                                help: L("agent.detail"),
                                size: chipSize,
                                glyphSize: chipSize * (11.5 / 30),
                                showsTooltip: false) {
                    agentDetailMetadataOpen.toggle()
                }
                .modifier(MenuCardWindow(
                    open: agentDetailMetadataOpen,
                    upperLeading: true,
                    onDismiss: { _ in agentDetailMetadataOpen = false },
                    card: {
                        AnyView(AgentRunMetadataMenu(
                            engine: task.engine.displayName,
                            folderPath: task.folder.path,
                            completedAt: task.finishedAt,
                            onOpenFolder: {
                                agentDetailMetadataOpen = false
                                NSWorkspace.shared.open(task.folder)
                            },
                            loops: task.loop.map {
                                [LoopMenuInfo(id: task.id, prompt: task.prompt,
                                              intervalMinutes: $0.intervalMinutes,
                                              rounds: $0.rounds,
                                              nextRoundAt: $0.nextRoundAt,
                                              active: $0.active,
                                              endReason: $0.active ? nil : $0.endReason)]
                            } ?? [],
                            onStopLoop: { _ in
                                agentDetailMetadataOpen = false
                                AgentTaskManager.shared.stopLoop(taskID: task.id)
                            },
                            onContinueLoop: { _ in
                                agentDetailMetadataOpen = false
                                AgentTaskManager.shared.resumeLoop(taskID: task.id)
                            },
                            onChangeInterval: { _ in
                                agentDetailMetadataOpen = false
                                showLiveLoopIntervalPicker = true
                            })
                            .manageMenuCardBackground())
                    }))
            }
        }
    }

    private func agentDetailComposer(
        _ task: AgentTaskManager.AgentTask,
        requestsFocus: Bool = true,
        slotFloor: CGFloat = Tokens.Control.composerSlot
    ) -> some View {
        // The shared box (`ComposerBox`) — the same control the chat follow-up
        // is, and the same one this page's torn-off window carries.
        ComposerBox(
            text: $agentDetailFollowUp,
            focusTrigger: requestsFocus && focused,
            focused: requestsFocus && focused,
            slotFloor: slotFloor,
            editable: !license.locked,
            onSubmit: { submitAgentDetailFollowUp(task) },
            onPasteImage: { pasteAgentDetailFollowUpImage(task) },
            // ⌘⏎ is the accelerator for the chip below: stop the round in
            // flight and hand the agent this line right now.
            onCommandSubmit: {
                guard !license.locked, task.isRunning, task.sessionID != nil,
                      hasAgentDetailFollowUpInput
                else { return false }
                submitAgentDetailFollowUp(task, interrupting: true)
                return true
            },
            header: {
                if !agentDetailFollowUpImages.isEmpty {
                    ComposeImagesAttachedLine(images: agentDetailFollowUpImages) { index in
                        guard agentDetailFollowUpImages.indices.contains(index) else { return }
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            agentDetailFollowUpImages.remove(at: index)
                        }
                    }
                    .padding(.leading, 13)
                    .padding(.trailing, 10)
                    .padding(.top, 9)
                    .padding(.bottom, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            },
            placeholder: {
                if license.locked {
                    lockedPromptCue(fontSize: NotchBody.followUpFontSize)
                } else if task.isRunning {
                    Text(L("agent.followUp.queue"))
                } else if task.isLoopWaiting, let next = task.loop?.nextRoundAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(L("loop.waiting",
                               LoopInterval.countdown(next.timeIntervalSince(context.date))))
                    }
                } else {
                    Text(L("agent.followUp.placeholder"))
                }
            },
            trailing: {
                if hasAgentDetailFollowUpInput {
                    // The field already owns both verbs: ⏎ sends/queues and ⌘⏎
                    // interrupts the live round. State them plainly instead of
                    // repeating them as an interrupt pill plus glass arrow.
                    AgentFollowUpKeyHints(
                        showsInterrupt: task.isRunning && task.sessionID != nil)
                        .transition(.opacity)
                }
            })
        .animation(.spring(response: 0.3, dampingFraction: 0.78),
                   value: task.isRunning)
        .animation(.spring(response: 0.3, dampingFraction: 0.78),
                   value: task.loopActive)
    }

    /// Queue the line as the run's next instruction and clear the field — the box
    /// itself stays so more can follow. While the round is in flight the manager
    /// holds it and dispatches on settle; a settled-but-resumable task spawns it
    /// straight away. Never dismisses the page.
    ///
    /// `interrupting` is the ⌘⏎ / chip path: stop the round in flight and open
    /// the next one with this line immediately, instead of waiting the current
    /// one out (`AgentTaskManager.interrupt`).
    private func submitAgentDetailFollowUp(_ task: AgentTaskManager.AgentTask,
                                           interrupting: Bool = false) {
        var line = agentDetailFollowUp.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = agentDetailFollowUpImages
        if line.isEmpty {
            guard !images.isEmpty else { return }
            line = NotchModel.agentImageOnlyPrompt(count: images.count)
        }
        agentDetailFollowUp = ""
        agentDetailFollowUpImages = []
        // Sending is a statement that you want to watch what happens next, so it
        // re-arms the tail follow however far up the page had been scrolled.
        agentDetailFollowsTail = true
        Task {
            let jpegs = await Task.detached(priority: .userInitiated) {
                images.compactMap { NotchModel.encodeJPEGForVision($0) }
            }.value
            if interrupting {
                AgentTaskManager.shared.interrupt(taskID: task.id, prompt: line,
                                                  imagesJPEG: jpegs)
            } else {
                AgentTaskManager.shared.followUp(taskID: task.id, prompt: line,
                                                 imagesJPEG: jpegs)
            }
        }
    }

    private var hasAgentDetailFollowUpInput: Bool {
        !agentDetailFollowUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !agentDetailFollowUpImages.isEmpty
    }

    private func pasteAgentDetailFollowUpImage(
        _ task: AgentTaskManager.AgentTask
    ) -> Bool {
        guard task.engine.supportsImageInput,
              let image = NotchModel.pasteboardImage() else { return false }
        guard agentDetailFollowUpImages.count < NotchModel.composeImageLimit else {
            return true
        }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            agentDetailFollowUpImages.append(image)
        }
        return true
    }

    /// The detail page's top bar: back chevron (the page is a peek, not a mode —
    /// backing out never touches the run), status dot + engine·folder title,
    /// then the same elapsed clock the collapsed row shows and the open-folder
    /// jump the settled record offers.
    private func agentDetailHeader(_ task: AgentTaskManager.AgentTask) -> some View {
        HStack(spacing: 10) {
            // Back chevron: the page renders in `.idle` mode, so the bare-← key
            // handler (which gates on `mode != .idle`) can't reach it — a visible
            // button is the only reliable way out (Esc closes the whole panel).
            // Same chevron the result header carries; taps `newChat()`, which
            // drops `agentDetailTaskID` and falls back to the idle prompt.
            backButton()
            Spacer(minLength: 0)
            if let loop = task.loop, loop.active {
                loopScheduleChip(minutes: loop.intervalMinutes) { minutes in
                    AgentTaskManager.shared.setLoopInterval(taskID: task.id, minutes: minutes)
                }
            }
            if task.isRunning {
                agentElapsedLabel(0)
            } else if task.isLoopWaiting {
                loopCountdown(task.loop?.nextRoundAt)
            } else {
                agentElapsedLabel(task.elapsed)
            }
            // Folder access already lives in the metadata menu beside the
            // follow-up field. The detach action is the only header control,
            // and it is off while separate windows are parked.
            if NotchModel.popOutEnabled, !model.holdsWorkspace {
                GlassSegmentCluster(segments: [
                    .init(tooltip: shortcutHelp("detached.open", action: .detach),
                          action: { model.openDetachedWindow() }) {
                        Image(icon: "macwindow.on.rectangle")
                            .sfFont(Tokens.TypeSize.label, weight: .semibold)
                    },
                ])
            }
        }
        // The detail header is also the run's tear-off grip — drag the page out
        // and the task splits into its own window. The hand cursor rides the
        // WHOLE strip, buttons included, because the whole strip really is
        // draggable: the icons win the tap, the drag arms past its minimum.
        .tearOffGrip(NotchModel.popOutEnabled, gesture: detachDragGesture)
    }

    /// A small quiet icon button for the agent card's corner actions — a bare
    /// glyph, no drawn backing: the card already carries enough chrome, so the
    /// buttons read as marks, not more boxes. The 18pt frame keeps the target.
    private func agentCardButton(_ systemName: String, help: String,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(icon: systemName)
                .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                .foregroundStyle(Tokens.text4)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .accessibilityLabel(help)
    }


    /// Shared open/close feel for the modules that unfurl below the prompt
    /// (recent list, inline settings): the whole block grows in from the top and
    /// fades, rather than popping in instantly.
    private var moduleTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .top)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.97, anchor: .top)),
            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
        )
    }

    /// The manage bar: the recent panel's bottom chrome, in both the compact and
    /// immersive layouts. The ⋯ chip holds the BOTTOM-LEFT corner and pops the manage
    /// MENU upward (filter by source, Settings) — see `manageMenu`. While a
    /// source filter is active and the menu is closed, a small tinted chip beside
    /// the ⋯ names the filter and clears it on tap, so the narrowed list never
    /// reads as "history lost". The Recent chevron (and the pin, once ⌘P holds the
    /// panel) holds the BOTTOM-RIGHT corner opposite it — while the list is up, the
    /// way out of it belongs on the same baseline as the ⋯, not up in the header.
    /// Always visible — fixed chrome below the list.
    ///
    /// Used by `historySection` (compact) as a VStack sibling below the list, and by
    /// `immersiveHistoryView` as an overlay across the bottom of the scroll frame.
    private var manageBar: some View {
        HStack(spacing: 6) {
            // The single ⋯ chip. It only toggles the menu. Unified threads drop it:
            // their prompt row's ⋯ hover group carries Release notes, History and
            // Settings instead.
            if !model.unifiedThreadsEnabled {
                moreEntry
            }


            // Active-filter chip: visible while a source filter narrows the list
            // and the menu is folded away. Tinted with the source's colour; the ×
            // makes "tap to clear" legible without a tooltip.
            if !model.agentComposeActive,
               !manageExpanded,
               let source = model.historySourceFilter {
                activeFilterChip(source)
                    .transition(
                        .move(edge: .leading)
                            .combined(with: .opacity)
                            .combined(with: .scale(scale: 0.9, anchor: .leading))
                    )
            }

            Spacer(minLength: 8)   // hold the two clusters apart, one per corner

            // The Recent (+ pin) cluster, handed over from the header for as long as
            // the list is up (see `bucketRow` / `inputRow`).
            // Drawn flat, like the home row's chips. No ⋯ menu here: with the list
            // open the chip is the Recent toggle.
            let cluster = idleTrailingCluster(flat: true, moreMenu: false)
            if !cluster.isEmpty {
                cluster
            }
        }
        // The menu floats ABOVE the chip, anchored to its bottom-left, and grows
        // upward out of it. An overlay (not a sibling) so opening it never
        // relayouts the list — it draws over the rows like a real popup menu.
        .overlay(alignment: .bottomLeading) {
            if manageExpanded {
                manageMenu
                    // Lift the menu's bottom edge just above the ⋯ chip.
                    .offset(y: -(Tokens.Control.rail + 8))
                    // Unfurl UP and OUT of the ⋯ chip: grow from its top-left
                    // corner with a small rise, rather than popping in place —
                    // the upward mirror of how the island's other modules move.
                    .transition(
                        .scale(scale: 0.86, anchor: .bottomLeading)
                            .combined(with: .offset(y: 6))
                            .combined(with: .opacity)
                    )
            }
        }
        // Collapse the menu whenever the panel itself closes, so the next open
        // starts back at the bare ⋯ rather than a stale open menu.
        .onChange(of: model.showHistory) { _, showing in
            if !showing { manageExpanded = false }
        }
        // Chat and Agent own separate Recent pages. If the bucket changes while
        // this popup is open, fold it before the other page slides into place.
        .onChange(of: model.agentComposeActive) { _, _ in
            collapseManageMenu()
        }
        // One inset, both sides: the ⋯ and the Recent chevron sit the same distance
        // from their own edge, so the bar's two corners read as a matched pair. The
        // call site supplies the outward pull (the body's own 15pt is too generous
        // for corner chrome) and the bottom placement.
        .padding(.horizontal, 2)
    }

    /// The version of a build that's downloaded and waiting, if any. Nil at every
    /// other phase.
    private var pendingUpdateVersion: String? {
        if case .available(let v) = updater.phase { return v }
        return nil
    }

    /// What the update pill (`UpdatePill`) is showing, if anything. It stays through
    /// the whole story — waiting, downloading, installing, failed — and changes
    /// face in place, so taking the update never leaves the download running with
    /// nothing on screen.
    enum UpdateChipFace: Equatable {
        case ready(String)      // a newer build is published
        case downloading(Double) // fetching the zip; 0…1 of the bytes
        case installing         // unpacking and swapping the bundle
        case failed             // it didn't take — tapping tries the same build again
    }

    private var updateChipFace: UpdateChipFace? {
        switch updater.phase {
        // Shown only once the zip is downloaded, so the tap goes straight to
        // the swap and relaunch.
        case .available(let v): return updater.prefetchedVersion == v ? .ready(v) : nil
        case .updating:
            if case .downloading(let f) = updater.stage { return .downloading(f) }
            return .installing
        case .failed: return .failed
        case .unknown, .upToDate: return nil
        }
    }

    /// The ⋯ entry: a single Liquid Glass chip that pops the manage menu up above
    /// itself. No update badge — a waiting build shows as `UpdatePill`
    /// on the bottom row.
    private var moreEntry: some View {
        // ⋯ when closed; × once the menu is up, so the chip reads as "dismiss"
        // while the popup is showing.
        GlassIconButton(
            systemName: manageExpanded ? "xmark" : "ellipsis",
            help: L(manageExpanded ? "recent.collapse" : "recent.manage"),
            size: 34,
            showsTooltip: false
        ) {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                manageExpanded.toggle()
            }
        }
    }

    /// Fold the manage popup with the same response as its explicit close button.
    /// Scroll and Recent-page navigation both use this path, so the menu never
    /// hangs over content that has moved or been replaced underneath it.
    private func collapseManageMenu() {
        guard manageExpanded else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
            manageExpanded = false
        }
    }

    /// The upward manage menu: one small glass card holding the update action,
    /// release notes, and Settings — the two update entries pulled out here so
    /// they're one tap away instead of buried in Settings → About. "See all history" and
    /// Clear deliberately do NOT live here — they sit at the very END of the recent
    /// list (see `historyFooterActions`), so they're reached by scrolling the list
    /// to its bottom.
    private var manageMenu: some View {
        return VStack(alignment: .leading, spacing: ManageMenuMetrics.rowSpacing) {
            // Update action: "Update to X" once a newer build is ready, otherwise a
            // manual freshness check that reports its result in place. Same
            // behaviour as the About version row.
            updateMenuRow
            // Release notes: the What's New panel, without a detour through Settings.
            manageMenuRow(icon: PhosphorIcons.calendarStar, title: L("recent.menu.releaseNotes")) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    manageExpanded = false
                    model.openWhatsNew(on: nil)
                }
            }
            // The keyboard reference. It lands in Settings → Shortcuts rather than
            // popping a card of its own: the list is long enough to want the
            // settings pane's room, and the summon chord it leads with is
            // *editable* in the section right above it (General), so the two
            // belong under one roof. Same jump the update row makes to About.
            manageMenuRow(icon: PhosphorIcons.command, title: L("recent.menu.shortcuts")) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    manageExpanded = false
                    model.settingsSection = "Shortcuts"
                    model.toggleSettings()
                }
            }
            // What the archive adds up to. Like the shortcuts row it hands off to
            // its settings pane rather than popping a card here — the digest is a
            // grid of tiles, far more than this menu's width, and it sits next to
            // Shortcuts in the sidebar too.
            manageMenuRow(icon: PhosphorIcons.shieldCheck, title: L("nono.privacy.title")) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    manageExpanded = false
                    model.settingsSection = "Privacy"
                    model.toggleSettings()
                }
            }
            manageMenuRow(icon: PhosphorIcons.settings, title: L("recent.menu.settings"), shortcut: "⌘,") {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    manageExpanded = false
                    model.toggleSettings()
                }
            }
        }
        .padding(ManageMenuMetrics.cardPadding)
        .frame(minWidth: 176, alignment: .leading)
        .fixedSize()
        .manageMenuCardBackground()
    }

    /// The update row of the manage menu — "Check for updates", a tap jumps to
    /// Settings → About with a user-initiated check already running (the same path
    /// as the app menu's "Check for Updates…"), so the spinner, the "up to date"
    /// note, or the Update button land in the About slot built to show them instead
    /// of the menu pantomiming the check in place.
    ///
    /// Once a build IS waiting the row drops out entirely: the "Update to X" pill
    /// on the bottom row owns that action (`UpdatePill`), and repeating it in here
    /// would be the same tap twice.
    @ViewBuilder
    private var updateMenuRow: some View {
        // A failure keeps the row: the chip beside it retries the same build, but
        // "check again" is a different thing to want, and it must not vanish just
        // because the last attempt didn't take.
        if updateChipFace != nil, updateChipFace != .failed {
            EmptyView()
        } else {
            manageMenuRow(icon: PhosphorIcons.circleFadingArrowUp,
                          title: L("recent.menu.checkForUpdates")) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    manageExpanded = false
                    model.settingsSection = "About"
                    model.toggleSettings()
                }
                updater.checkManually()
            }
        }
    }

    /// One full-width action row of the manage menu: icon, label, optional
    /// trailing shortcut hint, hover from `ManageMenuRowStyle`.
    private func manageMenuRow(
        icon: PhosphorIcons.Mark, title: String, shortcut: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: ManageMenuMetrics.rowContentSpacing) {
                // A step quieter than the label it leads — the word is the thing being
                // read, the glyph only marks the row.
                PhosphorIcon(mark: icon)
                    .foregroundStyle(Tokens.text3)
                Text(title)
                    .sfFont(ManageMenuMetrics.fontSize, weight: .medium)
                    .foregroundStyle(Tokens.text2)
                Spacer(minLength: 16)
                if let shortcut {
                    Text(shortcut)
                        .sfFont(ManageMenuMetrics.accessoryFontSize)
                        .foregroundStyle(Tokens.text4)
                }
            }
            .padding(.horizontal, ManageMenuMetrics.rowHorizontalPadding)
            .padding(.vertical, ManageMenuMetrics.rowVerticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(ManageMenuRowStyle())
        .onHover { inside in
            if inside { Haptics.alignment() }
        }
    }

    /// The collapsed-state reminder that a source filter is narrowing the list:
    /// a small tinted capsule beside the ⋯ naming the filter, with an × — tap
    /// anywhere on it to clear the filter and show everything again.
    private func activeFilterChip(_ source: NotchModel.HistoryItem.Source) -> some View {
        ActiveFilterChip(model: model, source: source)
    }

    /// The two end-of-list actions — "See all history" (the standalone archive
    /// window, holding everything past `NotchModel.notchRecentCap`) and the
    /// destructive Clear. They live at the tail of the scroll content, not in the ⋯
    /// menu: you meet them only after scrolling past the oldest row, which is
    /// precisely the moment "show me everything" or "wipe this" becomes the next
    /// move. A fading hairline above them marks where the list ends.
    ///
    /// Agent mode drops Clear entirely — an agent row is a run's only record
    /// (its folder, its log, its resume handle), so a one-tap wipe at the end of
    /// the task list isn't an action that belongs there.
    ///
    /// `ruled` draws the faint gradient rule above the pills. The split experiment
    /// passes false: that layout carries no rules anywhere, and its footer is
    /// already set apart by the end of the rows above it. `compact` shrinks the
    /// pair to fit that layout's narrow master column on one row.
    @ViewBuilder
    private func historyFooterActions(
        ruled: Bool = true,
        compact: Bool = false,
        unified: Bool = false
    ) -> some View {
        // The archive holds every row, the threads from before sub-threads
        // included, so it is always offered. Clear is gone: the list shows
        // sub-threads, not a log to wipe.
        let showsSeeAll = !model.history.isEmpty
        let showsClear = false
        if showsSeeAll || showsClear {
        VStack(alignment: .leading, spacing: 10) {
            if ruled {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0), .white.opacity(0.12), .white.opacity(0)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .frame(height: 0.5)
            }

            HStack(spacing: 8) {
                // "See all history" earns its place only once the archive holds MORE
                // than the notch list can show — i.e. older items have been truncated
                // past `notchRecentCap`. When everything still fits, the archive window
                // would open onto the exact same rows already on screen, so the button
                // is pure redundancy and we drop it (Clear stays — it's always apt).
                if showsSeeAll {
                    HistoryFooterButton(
                        icon: "clock.arrow.circlepath",
                        title: L("recent.menu.seeAll"),
                        compact: compact
                    ) {
                        // Fold the expanded recent list back to the compact prompt as
                        // the standalone archive takes over. Otherwise the still-open
                        // list floats above the newly centered History window and its
                        // top gets covered — and it's redundant, since the archive now
                        // holds everything. Same spring as the list's open/close.
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            _ = model.collapseHistory()
                        }
                        NotificationCenter.default.post(
                            name: .openHistoryArchiveRequested,
                            object: nil,
                            userInfo: ["scope": HistoryArchiveScope.all.rawValue]
                        )
                    }
                }
                // Destructive, so it arms the confirmation instead of wiping on the
                // first tap. The confirm card renders centered over the whole island
                // (see NotchIsland), not anchored to this pill.
                if showsClear {
                    HistoryFooterButton(
                        icon: "trash",
                        title: L("recent.clear"),
                        compact: compact
                    ) {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            model.confirmingClear = true
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 10)
        .padding(.horizontal, ruled ? 8 : 0)
        }
    }

    /// The compact recent list (≤6 visible rows) with the manage bar (the ⋯ chip)
    /// pinned at the BOTTOM-LEFT below the list rows — matching the immersive layout.
    /// The open animation moves the whole block together via the moduleTransition at
    /// the call site (which also supplies the 12pt gap above the list).
    private var historySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Live filter — hidden behind the filter icon by default. Only shown
            // once the list is long enough to be worth searching (matches historyList's
            // own > 6 overflow calibration) AND the user has explicitly expanded it.
            // The field spans the section width so its text aligns with the list rows
            // below, and its vertical padding is kept tight since it's a revealed
            // secondary control.
            if model.recentScopeHistoryCount > 6, model.showHistoryFilter {
                // The settings search box's field: liquid-glass chrome with
                // its clear droplet, the text inset clear of it.
                ZStack(alignment: .leading) {
                    LiquidGlassFieldChrome(
                        hasText: !model.historySearchQuery.isEmpty,
                        isFocused: filterFocused,
                        invalid: false,
                        height: 28,
                        onClear: { model.historySearchQuery = "" }
                    )
                    HistorySearchField(
                        text: $model.historySearchQuery,
                        placeholder: L("recent.filter"),
                        fontSize: 12,
                        focusTrigger: filterFocused
                    )
                    .frame(height: 18)
                    .padding(.leading, 11)
                    .padding(.trailing, model.historySearchQuery.isEmpty ? 11 : 42)
                }
                .frame(height: 28)
                .padding(.bottom, 4)
                .transition(.opacity)
                .onAppear {
                    // The field is summoned with ⌘F (ContentView's key catcher flips
                    // showHistoryFilter). It only mounts once that's true, so grabbing
                    // focus on appear lands the caret without a click. The tiny delay
                    // lets SwiftUI finish inserting the field before the focus grab.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        filterFocused = true
                    }
                }
                .onChange(of: model.showHistoryFilter) { _, showing in
                    if !showing { filterFocused = false }
                }
            }

            historyList()

            // Manage bar below the list rows — bottom-left, matching the immersive
            // layout. The .padding(.top, 12) at the historySection call site in
            // idleView supplies the gap above the list; this bar closes the section.
            // No bottom inset: the body's own 15pt bottom padding is the breathing
            // room, and this keeps the bar low like the immersive variant.
            manageBar
                .padding(.top, 6)
                // Keep the popped-up manage menu (an overlay reaching UP over the
                // rows) drawing above the ScrollView sibling during transitions.
                .zIndex(1)
        }
    }

    // MARK: - Debug split history experiment

    /// Debug-only alternative to the Recent ledger: a narrow master list on the
    /// left and the selected record's saved thread on the right, both reaching UP
    /// behind the same floating prompt the immersive list uses. The outer geometry
    /// is deliberately identical to `immersiveHistoryView` — one
    /// `immersiveListHeight` band with the header and the manage bar overlaid — so
    /// switching the experiment on never changes the island's height.
    ///
    /// No rules anywhere: the two columns are separated by empty space and the detail
    /// pane carries no title bar of its own. The master row already names the
    /// conversation, so repeating it above the transcript would be the loudest
    /// thing on screen for no information.
    private var splitHistoryView: some View {
        let tasks = model.unifiedRecentAgentTasks
        let items = model.unifiedRecentVisible
        let visibleIDs = tasks.map(\.id) + items.map(\.id)
        let selectedID = splitHistorySelection.flatMap { selection in
            visibleIDs.contains(selection) ? selection : nil
        } ?? visibleIDs.first
        let selectedTask = selectedID.flatMap { id in tasks.first { $0.id == id } }
        let selected = selectedID.flatMap { id in items.first { $0.id == id } }

        return HStack(alignment: .top, spacing: 12) {
            splitHistoryMaster(tasks: tasks, items: items, selectedID: selectedID)
                .frame(width: Self.splitMasterWidth)

            if let selectedTask {
                splitAgentTaskDetail(selectedTask)
            } else {
                splitHistoryDetail(selected)
            }
        }
        .frame(height: Self.immersiveListHeight)
        // Front: the same bare floating prompt the immersive list carries — no
        // background of its own, so the glass reads identically either way. Its
        // height matches `immersiveHeaderBaseline`, which is what both columns
        // reserve as their top runway.
        .overlay(alignment: .top) {
            idleInputRow
                .padding(.bottom, 6)
        }
        .overlay(alignment: .bottom) {
            manageBar
                .padding(.horizontal, -5)
                .padding(.bottom, -5)
        }
        .onAppear {
            model.isSplitFollowUpActive = true
            normalizeSplitHistorySelection()
            model.markAgentSeen(id: selectedID)
        }
        .onDisappear {
            model.isSplitFollowUpActive = false
        }
        .onChange(of: visibleIDs) { _, ids in
            normalizeSplitHistorySelection(visibleIDs: ids)
        }
        // The detail pane, not the click, is what reads a record: the list opens
        // with a row already selected, and arrow keys move that selection without
        // any tap at all.
        .onChange(of: selectedID) { _, id in
            model.markAgentSeen(id: id)
        }
        .onChange(of: model.highlightedHistoryIndex) { _, index in
            guard let index, model.unifiedRecentIDs.indices.contains(index) else { return }
            splitHistorySelection = model.unifiedRecentIDs[index]
        }
        .onChange(of: splitHistorySelection) { oldID, newID in
            guard oldID != newID else { return }
            // Drafts belong to the conversation they were written under. Dropping
            // them on selection change is safer than carrying a hidden instruction
            // or image into another task.
            splitFollowUp = ""
            splitFollowUpImages = []
            agentDetailFollowUp = ""
            agentDetailFollowUpImages = []
            agentDetailMetadataOpen = false
            splitAgentMetadataOpen = false
            splitAgentFollowsTail = true
            // Another record opens at its top: back to reading posture.
            splitRecordAtTail = false
            splitComposerForced = false
        }
    }

    /// The master column deliberately carries only enough chrome to identify and
    /// choose a conversation: the title, nothing else. The per-row timestamp that
    /// the single-column ledger shows in its trailing slot is dropped here — a
    /// narrow column of stacked "29m ago" reads as a time ruler running down the
    /// panel's edge, which is noise next to the thread you're actually reading.
    private func splitHistoryMaster(
        tasks: [AgentTaskManager.AgentTask],
        items: [NotchModel.HistoryItem],
        selectedID: UUID?
    ) -> some View {
        NotchScrollView(
            fade: .custom(start: true, end: true,
                          startFade: immersiveTopReach,
                          endFade: immersiveBottomReach)
        ) {
            LazyVStack(alignment: .leading, spacing: 2) {
                if model.unifiedHistoryCount > 6, model.showHistoryFilter {
                    // The settings search box's field: liquid-glass chrome with
                    // its clear droplet, the text inset clear of it.
                    ZStack(alignment: .leading) {
                        LiquidGlassFieldChrome(
                            hasText: !model.historySearchQuery.isEmpty,
                            isFocused: filterFocused,
                            invalid: false,
                            height: 28,
                            onClear: { model.historySearchQuery = "" }
                        )
                        HistorySearchField(
                            text: $model.historySearchQuery,
                            placeholder: L("recent.filter"),
                            fontSize: 12,
                            focusTrigger: filterFocused
                        )
                        .frame(height: 18)
                        .padding(.leading, 11)
                        .padding(.trailing, model.historySearchQuery.isEmpty ? 11 : 42)
                    }
                    .frame(height: 28)
                    .padding(.bottom, 4)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            filterFocused = true
                        }
                    }
                    .onChange(of: model.showHistoryFilter) { _, showing in
                        if !showing { filterFocused = false }
                    }
                }

                ForEach(tasks) { task in
                    Button {
                        splitHistorySelection = task.id
                        collapseManageMenu()
                        // A finished task already has a filed Recent record with
                        // the same id. Once it has been opened, retire the transient
                        // status row so it becomes that ordinary history row and
                        // the settled outcome bead does not stay beside it.
                        if !task.isRunning {
                            agentManager.dismissFinished(taskID: task.id)
                            model.markAgentSeen(id: task.id)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(task.prompt)
                                .sfFont(Tokens.TypeSize.form)
                                .foregroundStyle(selectedID == task.id ? Tokens.text1 : Tokens.text2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            // Trailing, like every other row's bead — the titles
                            // in this column all start at the same x.
                            AgentStatusDot(running: task.isRunning, outcome: task.outcome)
                                .frame(width: Self.splitBeadSlot)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HistoryRowStyle(selected: selectedID == task.id, capsule: true))
                }

                ForEach(items) { item in
                    Button {
                        collapseManageMenu()
                        if item.pending {
                            // Pending Ask rows own a live detached stream. Reattach
                            // that stream instead of showing a stale saved snapshot.
                            model.openHistory(item)
                        } else {
                            splitHistorySelection = item.id
                        }
                    } label: {
                        HStack(spacing: 6) {
                            // Selection changes the row's WASH, never its type: a
                            // weight or size that shifts under the pointer makes
                            // the whole column twitch as you move down it.
                            Text(item.displayTitle)
                                .sfFont(Tokens.TypeSize.form)
                                .foregroundStyle(selectedID == item.id ? Tokens.text1 : Tokens.text2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            // The only tags that survive the trim: a round that
                            // produced no answer, and a capture that lives in
                            // another app. Both change what the row IS; the clock
                            // does not.
                            if item.pending {
                                RecentPendingDots()
                            } else if item.failed {
                                Text(L(item.outOfCredit ? "recent.badge.outOfCredit" : item.licenseRequired ? "recent.badge.licenseRequired" : "recent.badge.failed"))
                                    .sfFont(Tokens.TypeSize.caption, weight: .medium)
                                    .foregroundStyle(Tokens.danger.opacity(0.9))
                            } else if !item.source.isThread {
                                Text(item.source == .note
                                     ? L("recent.badge.notes")
                                     : L("recent.badge.reminders"))
                                    .sfFont(Tokens.TypeSize.caption, weight: .medium)
                                    .foregroundStyle(Tokens.text4)
                            }
                            // The bead rides the row's TRAILING edge. On the
                            // leading edge it was a gutter: every title had to
                            // either clear it or not, so the column's left edge
                            // stepped in and out by row type and the narrow master
                            // column paid 13pt for a mark most rows don't carry.
                            // Trailing, the titles all start flush at the same x
                            // and only a row that actually has a bead gives up any
                            // width for it.
                            //
                            // The fade waits a beat first (so it reads as the row
                            // settling rather than as a click side-effect), then
                            // dims and shrinks away over half a second, handing the
                            // width back to the title.
                            if item.source == .agent,
                               let outcome = splitAgentOutcome(item.agentOutcome) {
                                // A read success drops its bead (see
                                // `markAgentSeen`); a failed or cancelled run keeps
                                // its mark for good — that one is state, not news.
                                let consumed = outcome == .success && item.agentSeen
                                AgentStatusDot(running: false, outcome: outcome)
                                    .scaleEffect(consumed ? 0.5 : 1)
                                    .opacity(consumed ? 0 : 1)
                                    .frame(width: consumed ? 0 : Self.splitBeadSlot)
                                    .padding(.leading, consumed ? -6 : 0)
                                    .animation(reduceMotion ? nil
                                               : .easeInOut(duration: 0.55).delay(0.35),
                                               value: consumed)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HistoryRowStyle(selected: selectedID == item.id, capsule: true))
                    .liquidGlassContextMenu(
                        entries: {
                            [.item(title: L("recent.delete"), systemImage: "trash", destructive: true) {
                                withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                                    model.deleteHistory(id: item.id)
                                }
                            }]
                        },
                        fallback: { EmptyView() })
                }

                if !tasks.isEmpty || !items.isEmpty {
                    historyFooterActions(ruled: false, compact: true, unified: true)
                }
            }
            .padding(.bottom, immersiveBottomReach)
            .onScrollOffsetChange { _ in collapseManageMenu() }
        }
        // Same runway discipline as `historyListPage`: an inset, not padding, so
        // the scroll view can't steal it and park the first row under the prompt.
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: immersiveTopReach)
        }
        // Nothing in the column may reach into the thread beside it: a long title
        // and the footer pills both size from their own content, and without this
        // they spill across the gap onto the transcript.
        .clipped()
    }

    /// The split page's live Agent detail. A running task has no `HistoryItem` yet,
    /// so its task snapshot is rendered directly; when it settles the same id moves
    /// into the filed-history path without changing the selected conversation.
    private func splitAgentTaskDetail(_ task: AgentTaskManager.AgentTask) -> some View {
        let bottomID = "split-agent-detail-bottom-\(task.id.uuidString)"
        let attachmentReach: CGFloat = agentDetailFollowUpImages.isEmpty ? 0 : 40
        let bottomReach = splitDetailBottomReach + attachmentReach
        return ScrollViewReader { proxy in
            NotchScrollView(
                fade: .custom(start: true, end: true,
                              startFade: immersiveTopReach,
                              endFade: bottomReach)
            ) {
                AgentRecordBody(
                    task: task,
                    bottomID: bottomID,
                    tailRunway: bottomReach,
                    questionFont: Tokens.TypeSize.reading,
                    answerFont: Tokens.TypeSize.reading
                )
                .padding(.trailing, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { geo in
                    Color.clear.preference(
                        key: AgentDetailContentBottomKey.self,
                        value: geo.frame(in: .named("split-agent-detail-scroll")).maxY
                    )
                })
            }
            .coordinateSpace(name: "split-agent-detail-scroll")
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: immersiveTopReach)
            }
            .onPreferenceChange(AgentDetailContentBottomKey.self) { bottom in
                let atTail = bottom - Self.immersiveListHeight
                    <= Self.agentDetailTailSlack
                if atTail != splitAgentFollowsTail {
                    splitAgentFollowsTail = atTail
                    splitComposerForced = false
                }
            }
            .onChange(of: task.log.count) { _, _ in
                followSplitAgentTail(proxy, bottomID: bottomID)
            }
            .onChange(of: task.log.last?.title) { _, _ in
                followSplitAgentTail(proxy, bottomID: bottomID)
            }
            .onChange(of: task.exchanges.count) { _, _ in
                followSplitAgentTail(proxy, bottomID: bottomID)
            }
            .onAppear {
                splitAgentFollowsTail = true
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 6) {
                    if !splitAgentFollowsTail {
                        GlassIconButton(systemName: "chevron.down",
                                        help: L("agent.trail.toBottom"),
                                        size: Tokens.Control.header, glyphSize: 11,
                                        showsTooltip: false) {
                            splitAgentFollowsTail = true
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(bottomID, anchor: .bottom)
                            }
                        }
                    }
                    // Reading posture here too: scrolled back into the trail the
                    // box folds down to its Ask chip, and the ↓ above returns to
                    // the tail. Tapping the chip opens the box on the spot.
                    if splitAgentFollowsTail || splitComposerForced {
                        agentDetailFollowUpRow(
                            task,
                            requestsFocus: splitComposerForced,
                            chipSize: Self.splitRailChip)
                            .transition(Self.followUpRise)
                    } else {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            splitAskChip()
                                .transition(Self.followUpRise)
                        }
                    }
                }
                .padding(.trailing, Self.splitRailTrailing)
                .padding(.bottom, Self.splitRailDrop)
                .animation(reduceMotion ? nil : Self.followUpRiseSpring,
                           value: splitAgentFollowsTail)
                .animation(reduceMotion ? nil : Self.followUpRiseSpring,
                           value: splitComposerForced)
            }
        }
        .id(task.id)
    }

    private func followSplitAgentTail(_ proxy: ScrollViewProxy, bottomID: String) {
        guard splitAgentFollowsTail else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
    }

    /// The detail column reads in the PANEL's own answer language — the same
    /// `UserQuestionBubble` / `AssistantTurnView` pair the result view uses — not
    /// the standalone archive window's labelled transcript. This surface is a
    /// detail page inside the island, so it should be indistinguishable from one.
    @ViewBuilder
    private func splitHistoryDetail(_ item: NotchModel.HistoryItem?) -> some View {
        if let item {
            if item.pending {
                VStack(alignment: .leading, spacing: 14) {
                    UserQuestionBubble(text: item.q, baseFont: Tokens.TypeSize.reading,
                                       isAgent: item.source == .agent)
                    HStack(spacing: 8) {
                        RecentPendingDots()
                        Text(L("recent.answering"))
                            .sfFont(Tokens.TypeSize.form)
                            .foregroundStyle(Tokens.text3)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, immersiveTopReach)
                .padding(.trailing, 8)
                .padding(.bottom, immersiveBottomReach)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(item.id)
            } else if item.source.isThread {
                let showsResume = item.agentInterrupted && item.agentResume != nil
                let detailBottomReach = splitDetailBottomReach
                    + (splitFollowUpImages.isEmpty ? 0 : 40)
                    + (showsResume ? 47 : 0)
                NotchScrollView(
                    fade: .custom(start: true, end: true,
                                  startFade: immersiveTopReach,
                                  endFade: detailBottomReach)
                ) {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(item.conversation.filter(\.isDrawn)) { turn in
                            savedTurnView(turn, item: item)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        // A follow-up still being answered: the record holds the
                        // question but not the answer yet, so show the same
                        // waiting bubble the live thread shows under it.
                        if item.conversation.last(where: \.isDrawn)?.role == "user",
                           model.isAnswering(threadID: item.id) {
                            AssistantTurnView(text: "", streaming: true,
                                              baseFont: Tokens.TypeSize.reading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.opacity)
                        }
                    }
                    .environment(\.answerMediaBaseDirectory,
                                 item.source == .agent
                                 ? item.link.map { URL(fileURLWithPath: $0) } : nil)
                    .padding(.trailing, 8)
                    .padding(.bottom, detailBottomReach)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(GeometryReader { geo in
                        Color.clear.preference(
                            key: AgentDetailContentBottomKey.self,
                            value: geo.frame(in: .named("split-record-scroll")).maxY
                        )
                    })
                }
                .coordinateSpace(name: "split-record-scroll")
                .safeAreaInset(edge: .top, spacing: 0) {
                    Color.clear.frame(height: immersiveTopReach)
                }
                // Same tail test the agent record uses: how far the content's end
                // sits below the viewport, with a little slack so a settling scroll
                // never flickers the composer.
                .onPreferenceChange(AgentDetailContentBottomKey.self) { bottom in
                    let atTail = bottom - Self.immersiveListHeight
                        <= Self.agentDetailTailSlack
                    if atTail != splitRecordAtTail {
                        splitRecordAtTail = atTail
                        splitComposerForced = false
                    }
                }
                // The record's continuation, floating over the transcript's tail
                // the way the result view's own follow-up floats over a clipped
                // answer. Inset past the collapse chevron in the manage bar, which
                // shares this bottom edge.
                .overlay(alignment: .bottom) {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if splitRecordAtTail || splitComposerForced {
                            splitFollowUpRow(item)
                                .transition(Self.followUpRise)
                        } else {
                            splitAskChip()
                                .transition(Self.followUpRise)
                        }
                    }
                    .padding(.trailing, Self.splitRailTrailing)
                    .padding(.bottom, Self.splitRailDrop)
                    .animation(reduceMotion ? nil : Self.followUpRiseSpring,
                               value: splitRecordAtTail)
                    .animation(reduceMotion ? nil : Self.followUpRiseSpring,
                               value: splitComposerForced)
                }
                .id(item.id)
            } else {
                // A Note/Reminder capture has no thread — the saved text and the
                // jump to the app that owns it are the whole record.
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.q)
                        .sfFont(Tokens.TypeSize.form)
                        .foregroundStyle(Tokens.text1)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CaptureJumpButton(
                        title: item.source == .note
                            ? L("recent.badge.notes")
                            : L("recent.badge.reminders"),
                        tint: item.source.tint
                    ) { model.openCaptureInApp(item) }
                    Spacer(minLength: 0)
                }
                .padding(.top, immersiveTopReach)
                .padding(.bottom, immersiveBottomReach)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(item.id)
            }
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// One saved turn, rendered exactly the way the live result view renders its
    /// own (`turnView`) — minus everything that only makes sense on a thread you
    /// can still talk to: no regenerate, no pending question, no streaming state.
    private func savedTurnView(
        _ turn: NotchModel.Turn,
        item: NotchModel.HistoryItem
    ) -> some View {
        savedTurnContent(turn, item: item)
    }

    @ViewBuilder
    private func savedTurnContent(
        _ turn: NotchModel.Turn,
        item: NotchModel.HistoryItem
    ) -> some View {
        let savedReact: ReactionToggle = { emoji, segment, excerpt in
            model.toggleUserReaction(emoji, segment: segment, excerpt: excerpt, turnID: turn.id, threadID: item.id)
        }
        if turn.role == "user" {
            VStack(alignment: .leading, spacing: 8) {
                let turnSentAt = item.conversation.timestamp(for: turn.id)
                if !turn.imageFiles.isEmpty {
                    SavedTurnImages(files: turn.imageFiles, menu: { url in
                        QuestionTurnMenu.entries(onReply: nil, onDelete: nil,
                                                 reactions: turn.messageReactions, onToggleReaction: ReactionChips.whole(savedReact, turn),
                                                 image: url, messageText: turn.displayText,
                                                 sentAt: turnSentAt)
                    }, quickReactions: turn.messageReactions, onQuickReact: ReactionChips.whole(savedReact, turn))
                        .padding(.leading, 12)
                } else if turn.usedClipboard {
                    Text(L("result.basedOnCopied"))
                        .sfFont(Tokens.TypeSize.meta)
                        .tracking(0.2)
                        .foregroundStyle(Tokens.text4)
                        .padding(.leading, 12)
                }
                UserQuestionBubble(text: turn.displayText, baseFont: Tokens.TypeSize.reading,
                                   isAgent: turn.isAgent,
                                   fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu, savedOnly: turn.savedOnly,
                                   sentAt: turnSentAt, showsChannelChip: false,
                                   reactions: turn.messageReactions, onQuickReact: ReactionChips.whole(savedReact, turn))
                    .liquidGlassContextMenu(
                        entries: { QuestionTurnMenu.entries(onReply: nil, onDelete: nil,
                                                            reactions: turn.messageReactions, onToggleReaction: ReactionChips.whole(savedReact, turn),
                                                            sentAt: turnSentAt) },
                        fallback: { EmptyView() }
                    )
                // The channel mark and the reactions share one line.
                if MessageChannelChip.shows(fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu)
                    || !turn.notchiMessageReactions.isEmpty || !turn.messageReactions.isEmpty {
                    HStack(spacing: 6) {
                        MessageChannelChip(fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu)
                        if !turn.notchiMessageReactions.isEmpty || !turn.messageReactions.isEmpty {
                            ReactionChips(reactions: turn.messageReactions, modelReactions: turn.notchiMessageReactions,
                                          userTint: ReactionChips.userTint(isAgent: turn.isAgent), toggle: ReactionChips.whole(savedReact, turn))
                                .transition(ReactionChips.appear)
                        }
                    }
                    .padding(.top, ReactionChips.gap - 8)
                }
            }
            .animation(ReactionChips.spring, value: turn.userReactions)
            .animation(ReactionChips.spring, value: turn.reaction)
            .animation(ReactionChips.spring, value: turn.modelReactions)
        } else {
            let subReportTarget = turn.threadReport ? turn.threadLink : nil
            let subReportTitle = subReportTarget.flatMap { model.subThreadTitle(for: $0) }
            VStack(alignment: .leading, spacing: 14) {
                AssistantTurnView(
                    text: turn.displayText,
                    sources: turn.sources,
                    baseFont: Tokens.TypeSize.reading,
                    isAgent: turn.isAgent,
                    completedAt: turn.isAgent && item.conversation.last?.id == turn.id
                        ? item.t : nil,
                    onInAppCopy: { model.rebaselineClipboardAfterInAppWrite() },
                    // Quote on a saved record opens it as the live thread, as
                    // its follow-up field does, and replies quoting the text.
                    onQuote: { quote in
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            model.openHistory(item)
                            model.beginReply(quote: quote)
                        }
                    },
                    userReactions: turn.userReactions,
                    modelReactions: turn.modelReactions,
                    replyQuote: turn.replyQuote,
                    onToggleReaction: savedReact,
                    answerModel: turn.answerModel,
                    agentTrail: turn.isAgent
                        ? (turn.agentLog?.droppingTrailingAnswer(turn.text) ?? []) : [],
                    question: item.conversation.question(before: turn.id),
                    sharedLinks: turn.sharedLinks,
                    recentCards: item.conversation.recentCards(before: turn.id),
                    captures: turn.captures,
                    usedCloudMachine: turn.usedCloudMachine,
                    folders: turn.folders,
                    subThreadTitle: subReportTitle,
                    onOpenSubThread: subReportTarget.map { target in {
                        sidePageToggledAt = Date()
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                            model.openSubThread(target)
                        }
                    } },
                    onOpenCapture: { model.openTurnCapture($0) },
                    onUndoCapture: { model.undoTurnCapture($0) },
                    mailSetupAction: NotchModel.isMailIntroTurn(turn) ? { model.openMailSettings() } : nil,
                    sentAt: item.conversation.timestamp(for: turn.id)
                )
            }
        }
    }

    /// The record's follow-up field. Submitting it adopts the record as the live
    /// thread and sends the line into it. The split layout hands off there, which is where a conversation you're still
    /// talking to belongs.
    private func splitFollowUpRow(_ item: NotchModel.HistoryItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.agentInterrupted,
               let raw = item.agentResume?.engine,
               let engine = AgentEngine(rawValue: raw) {
                Button {
                    model.openHistory(item)
                    model.resumeAgentThread()
                } label: {
                    HStack(spacing: 8) {
                        Image(icon: "arrow.clockwise")
                            .sfFont(Tokens.TypeSize.label, weight: .medium)
                        Text(L("agent.resume", engine.displayName))
                            .sfFont(Tokens.TypeSize.form, weight: .medium)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Tokens.text1)
                    .padding(.horizontal, 12)
                    .frame(height: Tokens.Control.rail)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SetupModelButtonStyle())
                .disabled(!engine.isAvailable)
            }
            HStack(alignment: .bottom, spacing: 6) {
                ComposerBox(
                    text: $splitFollowUp,
                    focusTrigger: splitComposerForced,
                    slotFloor: Self.splitRailChip - 12,
                    editable: !license.locked,
                    onSubmit: { submitSplitFollowUp(item) },
                    onPasteImage: { pasteSplitFollowUpImage(item) },
                    header: {
                        if !splitFollowUpImages.isEmpty {
                            ComposeImagesAttachedLine(images: splitFollowUpImages) { index in
                                guard splitFollowUpImages.indices.contains(index) else { return }
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                    _ = splitFollowUpImages.remove(at: index)
                                }
                            }
                            .padding(.leading, 13)
                            .padding(.trailing, 10)
                            .padding(.top, 9)
                            .padding(.bottom, 2)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    },
                    placeholder: {
                        if license.locked {
                            lockedPromptCue(fontSize: NotchBody.followUpFontSize)
                        } else {
                            Text(L("result.followUp"))
                        }
                    },
                    trailing: {
                        if !license.locked,
                           !splitFollowUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !splitFollowUpImages.isEmpty {
                            SendButton(compact: true) { submitSplitFollowUp(item) }
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    })
                    .frame(maxWidth: .infinity)

                if item.source == .agent {
                    GlassIconButton(systemName: "command",
                                    help: L("agent.detail"),
                                    size: Self.splitRailChip,
                                    glyphSize: Self.splitRailChip * (11.5 / 30),
                                    showsTooltip: false) {
                        splitAgentMetadataOpen.toggle()
                    }
                    .modifier(MenuCardWindow(
                        open: splitAgentMetadataOpen,
                        upperLeading: true,
                        onDismiss: { _ in splitAgentMetadataOpen = false },
                        card: {
                            AnyView(AgentRunMetadataMenu(
                                engine: item.agentResume
                                    .flatMap { AgentEngine(rawValue: $0.engine)?.displayName },
                                folderPath: item.link,
                                completedAt: item.t,
                                onOpenFolder: {
                                    splitAgentMetadataOpen = false
                                    if let path = item.link {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                                    }
                                })
                                .manageMenuCardBackground())
                        }))
                }
            }
        }
    }

    /// The folded composer. Reading a record shouldn't carry a text box across the
    /// whole foot of the panel, but it must never hide the reply either — so the
    /// box folds down to one chip on the same rail as the ⋯ and the chevron, and a
    /// click unfolds it (with the caret already in it). Same glass, same 34pt, same
    /// line: the rail keeps its shape whichever state it's in.
    private func splitAskChip() -> some View {
        GlassIconButton(systemName: "bubble.left",
                        help: L("result.followUp"),
                        size: Self.splitRailChip,
                        glyphSize: Self.splitRailChip * (11.5 / 30),
                        showsTooltip: false) {
            splitComposerForced = true
        }
    }

    private func submitSplitFollowUp(_ item: NotchModel.HistoryItem) {
        var line = splitFollowUp.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = splitFollowUpImages
        if line.isEmpty {
            guard !images.isEmpty else { return }
            line = NotchModel.agentImageOnlyPrompt(count: images.count)
        }
        splitFollowUp = ""
        splitFollowUpImages = []
        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
            model.openHistory(item)
        }
        model.text = line
        model.askComposeImages = images
        model.submitCurrent()
    }

    private func pasteSplitFollowUpImage(_ item: NotchModel.HistoryItem) -> Bool {
        guard model.historyThreadSupportsImages(item),
              let image = NotchModel.pasteboardImage() else { return false }
        guard splitFollowUpImages.count < NotchModel.composeImageLimit else { return true }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            splitFollowUpImages.append(image)
        }
        return true
    }

    /// How far the detail column's transcript reaches DOWN behind its floating
    /// follow-up field — the composer's own height plus the runway the rest of the
    /// panel uses, so the last bubble dissolves behind the field instead of
    /// stopping on top of it.
    private var splitDetailBottomReach: CGFloat {
        immersiveBottomReach + NotchBody.followUpRowHeight
    }

    /// Width of the split experiment's master column. Narrow on purpose: the
    /// column only has to carry a one-line title, and every point it gives up
    /// goes to the thread being read beside it. The end-of-list footer stays on
    /// ONE row at this width because both pills drop to their glyphs there
    /// (see `HistoryFooterButton.compact`).
    private static let splitMasterWidth: CGFloat = 96

    /// The split view's bottom rail: the ⋯ chip, the follow-up composer with its ⌘
    /// chip, and the collapse chevron all sit on ONE line across the island's foot.
    /// The manage bar hangs 5pt below the layout's bottom edge (`manageBar`'s own
    /// -5), so the floating follow-up row drops the same 5 to land on that line
    /// instead of floating a chip's-worth above it. `splitRailChip` is the bar's
    /// own chip diameter — the ⌘ has to be the chevron's twin, not a size of its
    /// own — and `splitRailTrailing` clears the chevron by the bar's 6pt spacing
    /// (chevron: 34 wide, sitting 5 past the edge → 34 - 5 + 6).
    private static let splitRailChip: CGFloat = Tokens.Control.rail
    private static let splitRailDrop: CGFloat = -5
    private static let splitRailTrailing: CGFloat = 35

    /// How the follow-up box arrives and leaves: it rises out of the bottom rail
    /// and settles, rather than blinking on. Kept as an offset + scale + fade
    /// instead of a `.move(edge:)` slide because this overlay isn't clipped — a
    /// real slide would show the box outside the island on its way in.
    private static let followUpRise: AnyTransition = .offset(y: 10)
        .combined(with: .scale(scale: 0.94, anchor: .bottom))
        .combined(with: .opacity)
    private static let followUpRiseSpring: Animation = .spring(response: 0.42,
                                                               dampingFraction: 0.86)

    /// The outcome bead's own width, as the master column's rows lay it out on
    /// their trailing edge.
    private static let splitBeadSlot: CGFloat = 7

    private func normalizeSplitHistorySelection(visibleIDs: [UUID]? = nil) {
        let ids = visibleIDs ?? model.unifiedRecentIDs
        if let selection = splitHistorySelection,
           ids.contains(selection) {
            return
        }
        splitHistorySelection = ids.first
    }

    private func splitAgentOutcome(
        _ raw: String?
    ) -> AgentTaskManager.Outcome? {
        switch raw {
        case "success":   return .success
        case "failure":   return .failure
        case "cancelled": return .cancelled
        default:           return nil
        }
    }

    /// Plain-input header baseline: the height the floating header now measures with
    /// just the input (the manage bar moved to the bottom, out of the header). The
    /// `inputRow` carries `.frame(height: 48)` and the floating-header VStack wraps it
    /// with `.padding(.bottom, 6)` → 54pt measured for the bare-input case. The seed is
    /// set to exactly 54 so the `max(h, baseline)` clamp matches the real first-frame
    /// measurement and never over-reserves runway.
    private static let immersiveHeaderBaseline: CGFloat = 54

    /// Breathing room between the bottom of the floating header and the first row's
    /// resting top. `baseline (54) + gap (12) = 66`, the runway the bare-input layout
    /// uses; a header with a preview measures taller and the runway grows with it.
    private let immersiveHeaderGap: CGFloat = 12

    /// How far the immersive list's content reaches UP behind the floating header so
    /// the first row rests just clear of it. Derived from the *measured* header height
    /// (`measuredImmersiveHeaderHeight`) rather than a constant, because the header is
    /// not fixed: a plain input is short, but a pending copied-image preview adds a
    /// line above the input. Tracking the real
    /// height keeps the first row clear whether or not a preview is present.
    private var immersiveTopReach: CGFloat { measuredImmersiveHeaderHeight + immersiveHeaderGap }

    /// Height of the top frost band, in points. Kept SHORTER than the layout runway
    /// (`immersiveTopReach`) on purpose: the band must taper fully to clear before it
    /// reaches the first row's resting position, or the blurred light-grey glyphs of
    /// that row stack into a bright halo (see `ProgressiveTopBlur`). A 4pt margin under
    /// the runway is the tuned ceiling — over the 320pt viewport the deepest frost layer
    /// is also the faintest, so its tail grazing the runway edge stays imperceptible
    /// while the opaque bulk of the frost sits above. Derived from the runway (not a
    /// constant) so the band tracks the header: it grows when a preview raises the header
    /// and shrinks back for a plain input, always ending just above the first row.
    private var immersiveBlurReach: CGFloat { max(immersiveTopReach - 4, 0) }

    /// How far the immersive list's content reaches DOWN behind the floating manage
    /// bar — the bottom mirror of `immersiveTopReach`. It's the runway the last rows
    /// scroll down into and dissolve (fade + frost) behind the ⋯ chrome, so
    /// reaching the very bottom of the list reads as rows sliding under the buttons,
    /// not stopping above them. Sized to clear the bar (gear 30 + 4pt bottom pad ≈
    /// 34) plus a little headroom so a row can travel fully behind it.
    private let immersiveBottomReach: CGFloat = 44

    /// Height of the bottom frost band — the mirror of `immersiveBlurReach`. Kept
    /// SHORTER than the bottom runway so the band tapers to clear before it reaches
    /// the last row's resting position (no blurred-glyph halo at rest); only rows
    /// travelling down into the runway behind the bar frost out.
    private var immersiveBottomBlurReach: CGFloat { max(immersiveBottomReach - 4, 0) }

    /// Total height of the immersive scroll region — deliberately taller than the
    /// compact 220 so the recent list fills the panel and reads as one continuous
    /// surface flowing under the header. The manage bar floats over its bottom-left;
    /// rows run their whole height behind it. Older rows are a scroll (or ↓) away.
    static let immersiveListHeight: CGFloat = 320

    /// A long thread's body height: `clippedAnswerMaxHeight` (351) plus
    /// `resultHeaderReach` (44). Settings sizes its body to this, so it is as
    /// tall as a chat thread.
    static let threadPageHeight: CGFloat = 351 + 44

    /// Height of the compact scroll region, and the two content measurements the
    /// compact overflow test weighs against it: one recent row (9pt padding on each
    /// side of a 13pt line) and the end-of-list footer (hairline + gap + one 25pt
    /// glass pill, plus its 10pt lead-in). Estimates, not measurements — they only
    /// decide whether the bottom taper is worth drawing.
    private let compactListHeight: CGFloat = 220
    private let compactRowHeight: CGFloat = 34
    private let historyFooterHeight: CGFloat = 50

    /// The compact list's height before any row is measured.
    /// `historyFooterActions` rides at the tail of that content, so its height counts
    /// here too — otherwise a 5-row list would quietly scroll its footer off a hard,
    /// un-faded edge.
    private var compactEstimatedContentHeight: CGFloat {
        CGFloat(model.recentVisible.count) * compactRowHeight
            + (model.recentVisible.isEmpty ? 0 : historyFooterHeight)
    }

    /// Whether the compact list outgrows its frame and scrolls. The measured height
    /// wins once it exists: the estimate leaves out the agent status rows at the head
    /// of the list, so a list they push past the frame would scroll with no taper and
    /// end on a hard cut.
    private var compactListOverflows: Bool {
        (compactContentHeight ?? compactEstimatedContentHeight) > compactListHeight
    }

    /// The recent list. `immersive` swaps the compact, below-the-header list for
    /// the tall variant whose content scrolls UP behind the floating input —
    /// frosting and fading as it goes (see `immersiveTopReach`). Only used once
    /// the list overflows; a short list stays compact under the header.
    /// The two bucket ledgers are spatial siblings: Chat is fixed on the left,
    /// Agent on the right. Replacing the whole scroll page (rather than diffing
    /// every unrelated row) gives Shift-Tab one unambiguous horizontal move.
    @ViewBuilder
    private func historyList(immersive: Bool = false) -> some View {
        ZStack(alignment: .topLeading) {
            if model.agentComposeActive {
                historyListPage(immersive: immersive)
                    .id("agent-recent")
                    .transition(
                        .move(edge: .trailing)
                            .combined(with: .opacity)
                    )
            } else {
                historyListPage(immersive: immersive)
                    .id("chat-recent")
                    .transition(
                        .move(edge: .leading)
                            .combined(with: .opacity)
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
    }

    private func historyListPage(immersive: Bool) -> some View {
        // More content than fits the window → the list scrolls. In the compact layout
        // the first row sits right under the (non-scrolling) RECENT header, so the
        // TOP never needs a fade — a fixed top pad there would just open a dead gap
        // below the header. The immersive layout is the opposite: its top reaches
        // up behind the floating input, so it DOES taper (fade + frost) there.
        //
        // The compact bottom taper turns on exactly when the content outgrows the
        // 220pt frame (see `compactListOverflows`).
        let contentHeight = compactEstimatedContentHeight
        let overflowing = compactListOverflows
        return ScrollViewReader { proxy in
        NotchScrollView(
            fade: .custom(
                start: immersive ? true : overflowing,
                end: immersive ? true : overflowing,
                startFade: immersive ? immersiveTopReach : compactTopFade,
                endFade: immersive ? immersiveBottomReach : edgeFade
            )
        ) {
            // Lazy: the data holds up to `notchRecentCap` (100) rows but only ~6–9
            // fit the frame — no need to build and lay out the off-screen ones.
            LazyVStack(alignment: .leading, spacing: 0) {
                // Agent runs ride the TOP of the scroll — the newest rows, scrolling
                // with the recent list like everything else — instead of pinned above
                // it (immersive: in the floating header; compact: a fixed sibling). So
                // a live task scrolls away normally rather than fixed over the top.
                // A chat loop has no row of its own: its thread's row shows
                // the next round.
                if model.agentComposeActive && !agentManager.tasks.isEmpty {
                    // No extra gap here: each agent row already carries the same 9pt
                    // vertical pad as a Recent row, so the last agent row meets the
                    // first history row on the same 18pt rhythm as any two rows.
                    agentStatusRows
                }
                // Index into the SAME slice the model navigates (`recentVisible`),
                // so the keyboard highlight and the rendered rows can't drift.
                ForEach(Array(model.recentVisible.enumerated()), id: \.element.id) { index, item in
                    Button { model.openHistory(item) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(item.displayTitle)
                                .sfFont(Tokens.TypeSize.form)
                                .tracking(-0.1)
                                .foregroundStyle(Tokens.text2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(-1)
                            // A loop thread shows its next round in the trailing slot.
                            Spacer(minLength: 0)
                            // Ask rows show how long ago; Note/Reminder captures
                            // show where tapping goes, in the same trailing slot —
                            // so the Recent list reads as one ledger of everything
                            // the notch did, not just AI answers. The capture badge
                            // pairs the destination with an up-right arrow (the same
                            // "opens elsewhere" glyph the footer uses) so the row
                            // reads as a live jump into Notes/Reminders, not a dead
                            // label — tapping it lands on that exact note/reminder.
                            if item.pending {
                                // Still answering: the question is already in the list,
                                // and this small three-dot wave sits where the timestamp
                                // will land once the answer settles in place.
                                RecentPendingDots()
                            } else if item.source.isThread {
                                HStack(spacing: 6) {
                                    // A round that produced no answer keeps its row
                                    // (the question is the user's), so the row has to
                                    // say so — otherwise it reads as an ordinary
                                    // answer until you open it.
                                    if item.failed {
                                        Text(L(item.outOfCredit ? "recent.badge.outOfCredit" : item.licenseRequired ? "recent.badge.licenseRequired" : "recent.badge.failed"))
                                            .sfFont(Tokens.TypeSize.meta, weight: .medium)
                                            .foregroundStyle(Tokens.danger.opacity(0.9))
                                    }
                                    if let next = chatLoops.loops
                                        .filter({ $0.threadID == item.id && $0.active })
                                        .compactMap(\.nextRoundAt).min() {
                                        HStack(spacing: 4) {
                                            Image(icon: "repeat")
                                                .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                                            Text(SubThreadList.nextRun(next))
                                        }
                                        .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                                        .foregroundStyle(Tokens.text4)
                                    } else {
                                        Text(relativeTime(item.t))
                                            .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                                            .tracking(0.2)
                                            .foregroundStyle(Tokens.text4)
                                    }
                                }
                            } else {
                                // The jump to Notes/Reminders lives on its OWN button,
                                // not the row body — tapping the row must never yank the
                                // user out to another app they didn't ask to open. Only
                                // this trailing pill switches apps. `.plain` + its own
                                // `contentShape` isolate the hit region so a tap here
                                // fires the jump and doesn't bubble to the row's Ask path.
                                CaptureJumpButton(
                                    title: item.source == .note ? L("recent.badge.notes") : L("recent.badge.reminders"),
                                    tint: item.source.tint
                                ) { model.openCaptureInApp(item) }
                                // VoiceOver: this control is the jump; name it by
                                // destination so it reads distinctly from the row.
                                .accessibilityLabel(
                                    item.source == .note ? L("recent.hint.note") : L("recent.hint.reminder")
                                )
                            }
                        }
                        .padding(.vertical, 9)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HistoryRowStyle(selected: model.highlightedHistoryIndex == index))
                    // VoiceOver: an Ask row IS its action — combine title + timestamp
                    // into one element that reopens the thread. A capture row's action
                    // lives on the SEPARATE trailing jump button, so keep it a container
                    // (`.contain`) whose jump button stays independently focusable
                    // rather than folding it into the row.
                    .modifier(RecentRowAccessibility(item: item))
                    // A deleted row collapses up and fades rather than vanishing on a
                    // hard cut — the rows below slide into the gap on the same spring
                    // that drives the list's other module motion. Paired with the
                    // `withAnimation` around the delete below; the removal edge is what
                    // SwiftUI plays this transition against.
                    //
                    // …except during a bulk Clear (`bulkClearing`), where the sideways
                    // slide is the wrong verb: it says "this one row, swept out", and a
                    // whole 24-hour window playing it at once read as a curtain wiping
                    // across the list. A clear isn't per-row — the rows just stop
                    // existing — so they dissolve in place and only the gap closing
                    // carries the motion.
                    .transition(
                        model.bulkClearing
                            ? .opacity.combined(with: .scale(scale: 0.97))
                            : .move(edge: .leading)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.96, anchor: .leading))
                    )
                    // Right-click a row to drop just that entry (Clear still wipes
                    // the whole list). Single-item delete needs no confirmation —
                    // one row is cheap to retype, unlike the destructive Clear-all.
                    .liquidGlassContextMenu(
                        entries: {
                            [.item(title: L("recent.delete"), systemImage: "trash", destructive: true) {
                                withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                                    model.deleteHistory(id: item.id)
                                }
                            }]
                        },
                        fallback: { EmptyView() })
                    // Target for keyboard-follow scrolling: ↓/↑ moves the highlight,
                    // and the onChange below scrolls that row's id into view.
                    .id(item.id)
                }

                // End-of-list actions. They ride at the BOTTOM of the scroll content,
                // so a long list only reveals them once it's dragged all the way down —
                // past the oldest row, where "see everything" and "wipe everything"
                // are what's left to do. A short list that doesn't scroll shows them
                // right away, since it's already at its bottom.
                if !model.recentVisible.isEmpty {
                    historyFooterActions()
                }
            }
            // The immersive TOP runway is NOT padding — it's a safe-area inset on the
            // ScrollView itself (see `.safeAreaInset` below), because a runway made of
            // content is a runway SwiftUI can scroll away. The compact layout takes a
            // short content reserve of its own (only when the list actually scrolls) so
            // its top taper falls over empty space under the (non-floating) RECENT
            // header rather than dimming the first row at idle.
            // The bottom inset differs by layout: the immersive list runs its
            // rows full-height behind the floating manage bar (so the last rows stay
            // visible through/around the buttons) and only needs a little clearance
            // off the rounded corner; the compact list reserves the full edgeFade so
            // its bottom taper falls over empty space, not a row.
            // The rows' real height, before the fade reserves below are added, so
            // turning the tapers on can't feed back into whether they're on.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if !immersive { compactContentHeight = height }
            }
            .padding(.top, immersive ? 0 : (overflowing ? compactTopFade : 0))
            // Immersive: a bottom runway rows scroll DOWN into behind the manage bar
            // (always present — the immersive layout only mounts for an overflowing
            // list). Compact: the edgeFade reserve, only when actually overflowing.
            .padding(.bottom, immersive ? immersiveBottomReach : (overflowing ? edgeFade : 0))
            // A real AppKit scroll-offset observer catches trackpad and mouse-wheel
            // scrolling on macOS 14. As soon as the Recent content moves under the
            // popup, fold the popup out of the way.
            .onScrollOffsetChange { _ in
                collapseManageMenu()
            }
        }
        #if DEBUG
        .coordinateSpace(name: "immScroll")
        #endif
        // The immersive top runway (`immersiveTopReach`): the strip the first row
        // rests below, and that rows travel up into behind the floating input. It is
        // a SAFE-AREA INSET rather than `.padding(.top)` on the stack, and that
        // distinction is the whole fix for a bug that made the list open "covering"
        // the prompt: as an inset the runway lives OUTSIDE the scrollable content,
        // so there is nothing there for the scroll view to scroll away.
        //
        // As content it was stealable, and got stolen intermittently. A LazyVStack's
        // content height keeps settling for a second or so after the list opens (rows
        // materialise and re-measure: 1688 → 1697 → 1703 → 1730pt in a measured
        // trace), and on every content-size change SwiftUI re-anchors the scroll to
        // the first *item*. Padding is not an item, so the anchor snapped row 0 to the
        // very top of the viewport — the offset jumped 0 → 66 in a single frame, with
        // no scroll gesture anywhere near it — and the top rows came to rest under the
        // "Type anything…" header. Whether it hit depended on whether one of those
        // height changes happened to land while the list sat still, which is exactly
        // why it looked random. Rows still scroll under the header as before: the
        // inset moves where the content RESTS, not how far it can travel.
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: immersive ? immersiveTopReach : 0)
        }
        // Immersive: a tall surface that fills the whole panel; the manage bar floats
        // over its bottom-left. Compact: as tall as its rows, up to ~6 before the
        // list scrolls. A ScrollView fills whatever height it is offered, so the
        // cap alone left a short list a band of empty space under its rows. Until
        // the rows are measured, the estimate above stands in. The max-height frame
        // is immersive only: a frame with a max takes the height it is offered, so
        // in compact it grew back to 220 and centred the short list inside it.
        .frame(height: immersive ? nil
               : min(compactContentHeight ?? contentHeight, compactListHeight))
        .frame(maxHeight: immersive ? Self.immersiveListHeight : nil)
        // Immersive only: frost the rows as they scroll UP into the runway behind the
        // floating input, so they read as pushed back — present but soft — not
        // hard-clipped. The band is kept SHORTER than the runway (`immersiveBlurReach`
        // < `immersiveTopReach`) so it tapers out before the first resting row: idle
        // rows stay crisp (no blurred-glyph halo), only rows travelling up under
        // "Type anything…" frost. Decoupled from `immersiveTopReach` (which is layout:
        // where rows rest) so tuning the blur never shifts the list. Glass translucency
        // is untouched — this only softens focus, never darkens.
        //
        // …and the mirror at the BOTTOM — frost rows scrolling DOWN into the runway
        // behind the manage bar, so they dissolve under the buttons the same way the
        // top dissolves them under the input. Band kept shorter than the bottom
        // runway (`immersiveBottomBlurReach` < `immersiveBottomReach`) so it clears
        // the last resting row (no halo at rest). A lighter peak radius than the top
        // (the bar is shorter than the input header, so less depth to hide).
        //
        // The two radii differ, so this can't collapse to one blurred copy — but it
        // still goes through the merged modifier, which lays the two layers as
        // SIBLINGS over the same list instead of nesting them. Stacked, the bottom
        // modifier's content was already `list + top-blur copy`, so the pair built
        // the scroll surface four times over on every open; sibling, it's three.
        .modifier(ConditionalEdgeBlur(active: immersive,
                                      topHeight: immersiveBlurReach,
                                      bottomHeight: immersiveBottomBlurReach,
                                      topRadius: 36,
                                      bottomRadius: 22))
        // Keep the keyboard-highlighted row visible: stepping ↓/↑ past the visible
        // window would otherwise leave the selection offscreen. Mirrors the
        // streaming tail-follow in `conversationScroll` — a reactive scroll in its
        // OWN transaction, separate from the highlight mutation, so SwiftUI doesn't
        // silently drop the `scrollTo` mid-reconciliation.
        .onChange(of: model.highlightedHistoryIndex) { _, newIndex in
            // Keyboard ↑/↓ navigation is a Recent selection change even when
            // the newly highlighted row is already visible and no scroll is needed.
            collapseManageMenu()
            guard let i = newIndex, model.recentVisible.indices.contains(i) else { return }
            let id = model.recentVisible[i].id
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(id, anchor: .center)
            }
        }
        }
    }

    // MARK: - Load

    private var loadView: some View {
        VStack(alignment: .leading, spacing: 0) {
            resultHeader()
            // No drawn rule here — the gap alone separates the chevron from the
            // content below. Roughly the rhythm the old Divider held (its 9pt
            // top/bottom pad plus the hairline) so the spacing reads the same.
            Spacer().frame(height: 18)
            // Text-only wait line — no animated dots. Before any tool runs the
            // status is empty, so fall back to the rotating mood word — the same
            // opening a follow-up turn shows — instead of a static "Thinking…".
            // The elapsed suffix is a sibling, not part of the
            // dissolving word, so the ticking seconds never ride the word swap.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                let label = model.thinkingStatus.isEmpty ? model.currentThinkingWord : model.thinkingStatus
                ThinkingOrb(state: model.thinkingOrbState)
                    .centeredOnTextGlyphs(fontSize: 15)
                // Word and timer share ONE baseline — centering text of two
                // different sizes floats the smaller suffix ~0.5pt high. Same
                // pairing as `AssistantTurnView.waitRow`, so the pre-answer wait
                // and the mid-answer one read identically.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    CrossfadeText(text: label, font: 15, color: Tokens.text2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    WaitElapsedSuffix(since: model.thinkingStartedAt, font: 15)
                        .fixedSize()
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Result

    /// Folder Grok (and other agents) write generated images into — relative
    /// markdown paths like `images/1.jpg` resolve against this.
    private var answerMediaBase: URL? {
        model.currentThreadAgentFolder.map { URL(fileURLWithPath: $0) }
    }

    /// The tallest the answer area is ever allowed to grow. Short answers size to
    /// their own content (below this); only long ones clip + scroll at the ceiling.
    /// This value is ALSO the threshold that flips `isAnswerClipped` — do NOT change
    /// it to match the clipped frame height; those are intentionally different.
    private let answerMaxHeight: CGFloat = 300

    /// Fixed frame height for `clippedConversation` when the follow-up input floats
    /// over its bottom. = answerMaxHeight (300) + the .padding(.top, 12) gap that
    /// today separates the scroll from the follow-up row (12) + followUpRow's own
    /// rendered height (27pt content + 6+6 vertical padding = 39pt) = 351pt.
    /// Absorbing those 51pt into the scroll frame keeps `resultView`'s total height
    /// identical to today — the panel never resizes at the short↔long crossover,
    /// which also keeps the source-popup y-offset formula (`rect.minY - geo.size.height`)
    /// correct without needing to account for the shift.
    private let clippedAnswerMaxHeight: CGFloat = 351

    /// Height of the floating header block the clipped thread reaches UP behind:
    /// the 26pt back/pin row plus the 18pt gap the short layout keeps below it.
    /// When clipped, that block leaves the VStack flow and floats over the scroll's
    /// top, and the scroll frame grows by exactly this much — so the panel's total
    /// height never changes at the crossover, and the header renders at the same
    /// spot in both layouts. It doubles as the top runway: the fade taper length
    /// and the first row's resting inset when scrolled fully up (the result-view
    /// mirror of `immersiveTopReach`).
    private let resultHeaderReach: CGFloat = 44

    /// Height of the top frost band — kept 4pt SHORTER than the top runway, the
    /// same convention as `immersiveBlurReach` / `clippedBottomBlurReach`, so the
    /// band tapers fully to clear at the runway's lower edge. Text scrolling up
    /// behind the back/pin chrome frosts + fades on its way out instead of ending
    /// on a hard cut under the header.
    private var clippedTopBlurReach: CGFloat { max(resultHeaderReach - 4, 0) }

    /// Bottom runway inside `clippedConversation`: empty scroll space the last turn
    /// scrolls DOWN into, behind the floating follow-up input. = the input's reach
    /// from the viewport bottom (the 39pt box, no lift) + 11pt breathing room = 50pt.
    /// It lives
    /// ABOVE the `scrollBottomID` anchor in the VStack (not in `.padding(.bottom)`),
    /// so `scrollTo(anchor:.bottom)` pins the anchor's bottom to the viewport bottom
    /// while the last real turn rests ~52pt above it — 13pt above the input's top
    /// edge, entirely within the dissolve zone.
    private let clippedBottomRunway: CGFloat = 50

    /// Height of the bottom blur band — kept 4pt SHORTER than the runway so the band
    /// tapers fully to clear before it touches the last resting row (mirrors the
    /// `immersiveBottomBlurReach = immersiveBottomReach - 4` convention). At idle the
    /// last row sits ~64pt above the viewport bottom and the band reaches 58pt up —
    /// 6pt of clearance, so nothing haloes at rest.
    private var clippedBottomBlurReach: CGFloat { max(clippedBottomTail - 4, 0) }

    /// How far the floating follow-up row stands above its one-line height.
    private var clippedComposerGrowth: CGFloat {
        max(floatingFollowUpHeight - Self.followUpRowHeight, 0)
    }

    /// The bottom runway plus the follow-up row's growth, so a draft that wraps
    /// pushes the last turn up instead of covering it.
    private var clippedBottomTail: CGFloat { clippedBottomRunway + clippedComposerGrowth }

    /// True when the thread's intrinsic height exceeds `answerMaxHeight` and the
    /// clipped+scrolling layout is active. Derived from the same @State that
    /// `conversationScroll` already reads — promoted here so `resultView`, `body`,
    /// and `conversationScroll` all share the identical boolean without duplication.
    ///
    /// Unmeasured (0) means a whole thread just arrived while the panel was
    /// already mounted — reopening a record from Recent, where neither `init`'s
    /// parked seed nor a previous measurement applies. Falling through to a
    /// measurement that can only land a layout pass LATER meant a long record
    /// mounted in the growing layout at its full natural height (a 40-turn agent
    /// run unfurling top-to-bottom, panel and all) and then sprang back to the
    /// 407pt scroller — the crossover `.animation(value: clipped)` animating a
    /// two-thousand-point collapse right through the open. The estimate below
    /// costs no layout, so the first frame is already the final one.
    private var isAnswerClipped: Bool {
        let tall = measuredAnswerHeight > 0
            ? measuredAnswerHeight > answerMaxHeight
            : Self.estimatedThreadExceeds(model.turns, answerMaxHeight, width: metrics.resultWidth)
        // Older turns not mounted yet mount from the scroller
        // (`OlderTurnsLoader`), so a thread that has some scrolls even when the
        // mounted turns are short — a long question folded behind Show more
        // fills the window's character budget in a few lines.
        // The floating card's thread page always opens at its full height.
        return tall || hasOlderTurns || hasNewerTurns || metrics.floating
    }

    /// Whether a thread's natural height clears `ceiling`, estimated from its text
    /// alone — no view build, no text layout. Deliberately a *boolean* with an
    /// early-out rather than a height: it only ever feeds `isAnswerClipped`, and
    /// bailing the moment the running total crosses the ceiling means a long
    /// thread is settled after a dozen lines instead of walking a 50k-character
    /// transcript. Accuracy only matters near the boundary, where being wrong
    /// costs exactly what the old behaviour cost everywhere: one crossover.
    private static func estimatedThreadExceeds(_ turns: [NotchModel.Turn],
                                               _ ceiling: CGFloat,
                                               width: CGFloat) -> Bool {
        estimatedThreadHeight(turns, ceiling: ceiling, width: width) > ceiling
    }

    private static func estimatedThreadHeight(_ turns: [NotchModel.Turn],
                                              ceiling: CGFloat,
                                              width: CGFloat) -> CGFloat {
        // The thread's text column: the result panel less its padding and the
        // turn stack's own trailing inset.
        let column = width - (panelPadding + resultSideInset) * 2 - 8
        // Wrapped height of one run of text. A CJK glyph takes about a full em,
        // latin about half — precise enough to tell a two-line question from a
        // forty-line report.
        func height(_ text: String, _ em: CGFloat) -> CGFloat {
            var lines = 0
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                var advance: CGFloat = 0
                for ch in line { advance += ch.isASCII ? em * 0.5 : em }
                lines += max(1, Int(ceil(advance / column)))
            }
            return CGFloat(lines) * em * 1.45
        }

        // Bubbles and answer cards both set one step under the reading size.
        let card = Tokens.TypeSize.stepDown(Tokens.TypeSize.reading)
        var total: CGFloat = 0
        for turn in turns where !turn.hidesUserBubble {
            if turn.role == "user" {
                total += height(turn.text, card) + 26        // bubble padding
                if !turn.imageFiles.isEmpty { total += 30 }  // the image strip
            } else {
                // An agent turn stacks its work trail above the report. Folded
                // (the default), one round's tool calls are a single summary
                // row; narration between rounds reads as prose.
                if turn.isAgent,
                   let trail = turn.agentLog?.droppingTrailingAnswer(turn.text) {
                    var inToolRun = false
                    var inThinking = false
                    for entry in trail {
                        if entry.kind == .thinking {
                            if !inThinking { total += 22 }
                            inThinking = true
                        } else if entry.mono {
                            inThinking = false
                            if !inToolRun { total += 20 }
                            inToolRun = true
                        } else {
                            inThinking = false
                            inToolRun = false
                            total += height(entry.title, card) + 7
                        }
                        if total > ceiling { return total }
                    }
                }
                total += height(turn.text, card) + 16
                if let r = turn.reasoning, !r.isEmpty { total += 22 }
            }
            total += 16                                      // the stack's turn spacing
            if total > ceiling { return total }
        }
        return total
    }

    /// True while the follow-up input is folded into a glyph on the header's glass
    /// pill — a thread the user landed on by hitting a prompt shortcut on a
    /// selection (translate this, explain this), where the answer is the whole
    /// point and a standing composer is just a row of empty height. One tap on the
    /// pill's speech-bubble unfolds the real field
    /// (`followUpExpanded`), and typing a line at all retires the fold for good
    /// (`NotchModel.submit` clears `fromPromptShortcut`).
    private var followUpIsFolded: Bool {
        model.fromPromptShortcut && !followUpExpanded && !model.hasText
            && !model.isStreaming
            && model.visibleAskError == nil && model.isConfigured
    }

    private var resultView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Short layout only: the header sits as a sibling above the thread.
            // When clipped, it FLOATS over the scroll's top instead (the overlay on
            // the ZStack below), so the thread can travel up behind it and dissolve
            // — mirroring how the immersive recent list runs under the input header.
            if !isAnswerClipped {
                resultHeader()
                // No drawn rule between the chevron and the thread — a quiet gap does
                // the separating instead. Matches the rhythm the old Divider held (its
                // 9pt top/bottom pad plus the hairline) so the layout doesn't shift.
                Spacer().frame(height: 18)
            }

            // When the answer is clipped (long, scrolling), the follow-up input
            // FLOATS over the scroll's bottom (ZStack child, alignment .bottom)
            // rather than sitting as a VStack sibling below — so content scrolls
            // down behind it and dissolves (fade + blur), mirroring the recent list
            // behind the manage bar. The scroll frame is `clippedAnswerMaxHeight`
            // (363 = 300 + the 24pt gap + the 39pt input that the sibling layout
            // used), so the resultView's total height is identical in both layouts
            // — the panel never resizes at the crossover, which also keeps the
            // source-popup y-offset (`rect.minY - geo.size.height`) correct.
            //
            // When short (not clipped), the ZStack just wraps `conversationScroll`
            // transparently (one child → passthrough size) and the input renders as
            // a sibling below, exactly as before. The AnswerHeightKey probe lives in
            // `conversationScroll`'s .background and is always mounted regardless.
            ZStack(alignment: .bottom) {
                conversationScroll

                // Floating follow-up: only the clipped + configured + no-error case.
                // Error / unconfigured states keep their rows as siblings below (an
                // actionable error must never be hidden behind the scroll). A folded
                // shortcut thread renders no composer at all here — its entry is the
                // glyph on the header's glass pill (see `resultHeader`).
                if isAnswerClipped && !followUpIsFolded
                    && model.visibleAskError == nil && model.isConfigured {
                    followUpRow
                        // No lift: the body's uniform inset is the only gap under
                        // the box, so the floating input rests exactly as far from
                        // the bottom edge as it does from the sides — same as the
                        // sibling layout.
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            floatingFollowUpHeight = $0
                        }
                        .onDisappear { floatingFollowUpHeight = 0 }
                        .transition(.opacity)
                }

                // Clipped + failed: the error row takes the input's place over the
                // scroll's bottom runway. As a sibling below it stacked under that
                // empty runway and made the panel taller by the runway's height.
                if isAnswerClipped, let askError = model.visibleAskError {
                    errorActionRow(askError)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                }
            }
            // Clipped layout: the header floats over the scroll's TOP as fixed
            // chrome (no background of its own — legibility of the text passing
            // behind comes from the thread's top fade + frost, exactly like the
            // immersive input header). The scroll frame absorbed the header block's
            // 44pt (see `resultHeaderReach`), so the panel height is unchanged and
            // the header renders at the same spot as the sibling it replaces.
            .overlay(alignment: .top) {
                if isAnswerClipped {
                    resultHeader()
                        .transition(.opacity)
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 1.0), value: isAnswerClipped)

            // Row slot BELOW the ZStack. The error / "set up a model" rows always
            // live here as siblings (in both layouts) so they push the panel taller
            // when they appear — intentional, an actionable row must stay visible.
            // The normal follow-up input renders here ONLY in the short layout; when
            // clipped it floats inside the ZStack above and must NOT also render here
            // (two NSTextFields would fight for first-responder).
            //
            // An agent run the app died in the middle of gets its own actionable
            // capsule under the answer: one tap re-issues the cut-off round in the
            // CLI session it left behind. It sits ABOVE the follow-up input, which
            // still does its usual thing (ask the chat model about this thread).
            if let resume = model.openAgentResume {
                agentResumeRow(engine: resume.engine, resume: resume.resume)
                    .padding(.top, isAnswerClipped ? 8 : 24)
                    .transition(.opacity)
            }

            // A failed Ask gets an actionable capsule right under the answer (XII-85):
            // "Open Settings" when there's no key to retry with, "Try again" otherwise.
            // Scoped to the round that failed (`visibleAskError`) — a failure in one
            // conversation must not replace another conversation's follow-up input.
            // Short layout only; clipped, it floats in the ZStack above.
            if let askError = model.visibleAskError {
                if !isAnswerClipped {
                    errorActionRow(askError)
                        .padding(.top, 24)
                        .transition(.opacity)
                }
            } else if !isAnswerClipped && !followUpIsFolded {
                // Short layout: follow-up input (or setup CTA) as a sibling, as before.
                // (Folded shortcut button excluded — it floats inside the ZStack so
                // it never pushes the panel taller.)
                Group {
                    if model.isConfigured {
                        followUpRow
                    } else {
                        setupModelRow
                    }
                }
                // The resume capsule already spends the 24pt gap under the answer;
                // the input just needs to clear the capsule, not repeat that gap.
                .padding(.top, model.openAgentResume == nil ? 12 : 10)
                .transition(.opacity)
            } else if !model.isConfigured {
                // Clipped + unconfigured: the setup CTA stays a sibling (it's a
                // one-time prompt, not the live input, so floating it makes no sense).
                setupModelRow
                    .padding(.top, 8)
                    .transition(.opacity)
            }
            // (Clipped + configured + no error: followUpRow is inside the ZStack;
            //  nothing renders here — the gap+row were absorbed into the scroll frame.)

            // Note/Reminder save feedback for lines filed FROM the result view (now
            // that the follow-up field routes by intent). The idle prompt shows this
            // same calm cue via `noteFeedbackContent`, but that path never renders in
            // `.result` — so mirror it here: "Saving…" in flight, then the model's
            // "Added to Reminders · Daily" / "Added to Notes" cue, which the model
            // auto-clears after ~1.7s. The error slot above owns the failure case.
            if model.noteSaving {
                feedbackLine(L("input.saving"))
                    .padding(.top, 6)
                    .transition(.opacity)
            } else if let cue = model.lastSavedNote {
                feedbackLine(cue)
                    .padding(.top, 6)
                    .transition(.opacity)
            }
        }
        // The short↔long crossover moves the follow-up between sibling and overlay;
        // animate the sibling-slot changes on the same spring the ZStack uses so the
        // whole transition reads as one motion.
        .animation(.spring(response: 0.3, dampingFraction: 1.0), value: isAnswerClipped)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.lastSavedNote)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.noteSaving)
        // Only the answer panel takes the wider side inset (see `resultSideInset`);
        // it rides on top of the body's uniform 15.
        .padding(.horizontal, NotchBody.resultSideInset)
    }

    /// Stand-in for the follow-up field while on the offline stub: a full-width
    /// button that opens Settings (same path as the gear / ⌘,) so the user can
    /// paste an API key and get live answers. Styled like the follow-up box it
    /// replaces, so the result view's footprint doesn't jump.
    private var setupModelRow: some View {
        Button {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.openSettings()
            }
        } label: {
            HStack(spacing: 8) {
                Image(icon: "slider.horizontal.3")
                    .sfFont(Tokens.TypeSize.form, weight: .medium)
                Text(L("result.setUpModel"))
                    .sfFont(Tokens.TypeSize.form, weight: .medium)
                Spacer(minLength: 0)
                Image(icon: "arrow.up.right")
                    .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                    .foregroundStyle(Tokens.text3)
            }
            .foregroundStyle(Tokens.text1)
            .padding(.leading, 13)
            .padding(.trailing, 12)
            .frame(height: Tokens.Control.rail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SetupModelButtonStyle())
    }

    /// The resume footer under an interrupted agent run's answer — the GUI half of
    /// `AgentEngine.resumeCommand`. One tap hands the round the app died in the
    /// middle of straight back to the CLI session it left behind; the run picks up
    /// as a live task and re-files this same Recent row when it settles. Styled as
    /// a full-width capsule matching `setupModelRow`.
    ///
    /// The engine can be gone by now (uninstalled since the run), and then there's
    /// nothing to press — so the row degrades to naming the terminal command.
    @ViewBuilder
    private func agentResumeRow(engine: AgentEngine,
                                resume: NotchModel.HistoryItem.AgentResume) -> some View {
        if engine.isAvailable {
            Button {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.resumeAgentThread()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(icon: "arrow.clockwise")
                        .sfFont(Tokens.TypeSize.form, weight: .medium)
                    Text(L("agent.resume", engine.displayName))
                        .sfFont(Tokens.TypeSize.form, weight: .medium)
                    Spacer(minLength: 0)
                    Image(icon: "chevron.right")
                        .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                        .foregroundStyle(Tokens.text3)
                }
                .foregroundStyle(Tokens.text1)
                .padding(.leading, 13)
                .padding(.trailing, 12)
                .frame(height: Tokens.Control.rail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SetupModelButtonStyle())
        } else {
            Text(L("agent.interrupted.resume",
                   engine.resumeCommand(session: resume.session)))
                .sfFont(Tokens.TypeSize.meta)
                .monospaced()
                .foregroundStyle(Tokens.text4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The actionable error footer for a failed Ask (XII-85): a content-sized
    /// capsule — "Open Settings" when no key is configured (retrying can't help),
    /// "Add credit" when the Notchi balance is empty (opens Notchi's pane, where
    /// the balance and its Add button are), else "Try again", which re-runs the
    /// same question.
    private func errorActionRow(_ askError: NotchModel.AskError) -> some View {
        let action: ErrorActionRow.Action = askError.needsSetup || askError.needsSearchSwitch
            ? .openSettings
            : askError.needsCredit ? .addCredit
            : .retry
        // A round that failed on another backend also offers Notchi, beside the
        // first action and in the same capsule style.
        return HStack(spacing: 6) {
            errorActionCapsule(askError, action: action)
            if model.canRetryOnNotchi {
                ErrorActionRow(
                    action: .retryNotchi,
                    primary: {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                            model.retryLastAskOnNotchi()
                        }
                    })
            }
        }
    }

    private func errorActionCapsule(_ askError: NotchModel.AskError,
                                    action: ErrorActionRow.Action) -> some View {
        ErrorActionRow(
            action: action,
            primary: {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    switch action {
                    case .openSettings:
                        if askError.needsSearchSwitch {
                            model.openSearchSettings()
                        } else {
                            model.openSettings()
                        }
                    case .addCredit: model.openProviderSettings(.nono)
                    case .retry: model.retryLastAsk()
                    case .retryNotchi: model.retryLastAskOnNotchi()
                    }
                }
            }
        )
    }

    /// The whole conversation, scrolling: every user/assistant turn stacked, the
    /// newest at the bottom. Sizes to its content up to `answerMaxHeight`, then
    /// clips + scrolls; a `ScrollViewReader` keeps the latest turn pinned in view
    /// as a follow-up streams in. The bottom fade is the "more below" cue.
    private var conversationScroll: some View {
        let clipped = isAnswerClipped
        return Group {
            if clipped {
                clippedConversation
            } else {
                // Unclipped, the thread IS its intrinsic height — this layout has
                // no ceiling anywhere (see `growingConversation`) — so the visible
                // tree doubles as the measurement and the hidden probe below stays
                // unmounted. This is the common case (most answers fit under
                // `answerMaxHeight`), so this spares a second full text layout of
                // the whole thread on every streamed flush.
                growingConversation
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(key: AnswerHeightKey.self, value: geo.size.height)
                        }
                    )
            }
        }
        // Measure the thread's INTRINSIC height — what it wants to be with no ceiling
        // — to drive ONLY the `clipped` switch above. Each layout reports it from
        // the tree that's already on screen: unclipped, that's the visible stack
        // (above); clipped, it's the turn stack *inside* the ScrollView, which a
        // ScrollView already lays out at its full unconstrained height (see
        // `clippedConversation`). Measuring the clipped view from the OUTSIDE would
        // report the pinned 300 and flip-flop the switch on the boundary, and a
        // hidden `fixedSize`d second copy of the turn stack would double the cost
        // of opening a long agent record.
        .onPreferenceChange(AnswerHeightKey.self) {
            // 0 means "the probe is unmounted" (suspended above, or a transient
            // empty pass) — never "the content shrank to nothing". Keep the last
            // real measurement so the clipped layout holds while suspended.
            guard $0 > 0 else { return }
            measuredAnswerHeight = $0
            // A collapse swaps this page for the reveal at progress 1, whose
            // geometry comes from this height on its first frame.
            revealThreadHeight = $0
            // Mirror to the model (a plain var — no invalidation) so `fullClose`
            // can park the measurement with the session; the next mount seeds its
            // layout decision from it (see `init`).
            model.lastMeasuredAnswerHeight = $0
            // Also seed the main-thread reveal cache so the next pull starts
            // with this thread's exact measured height on frame 0.
            if model.mainThreadPeek?.item.id == model.threadHistoryID {
                let drawn = model.turns.filter(\.isDrawn)
                let shownCount = Self.revealTurns(of: model.turns).count
                model.mainThreadRevealCache = NotchModel.MainThreadRevealCache(
                    itemID: model.threadHistoryID,
                    drawnCount: drawn.count,
                    lastTurnID: drawn.last?.id,
                    lastTurnLength: drawn.last?.text.count ?? 0,
                    width: resultStackWidth,
                    height: $0,
                    partial: shownCount < drawn.count
                )
            }
        }
        // The ONE place a height change is animated: the cross-over between the two
        // layouts (a short answer growing past the 300pt ceiling into the clipped
        // scroller). Critically damped (1.0) so it settles without the overshoot that
        // produced the per-line bounce; short so it stays tight. Within a single
        // layout there's no `.frame(height:)` to animate, so day-to-day streaming
        // growth carries no animation here at all — it just reflows.
        .animation(.spring(response: 0.3, dampingFraction: 1.0), value: clipped)
        // ⌘F: the thread search bar. Matches are highlighted per turn
        // (`ThreadSearchMark`).
        .overlay(alignment: .top) {
            if model.threadSearchOpen {
                ThreadSearchBar(search: model.threadSearch, position: model.threadSearch.position) {
                    model.closeThreadSearch()
                }
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        // The page mounts the newest turns of the thread it opens on and keeps
        // that window while it is up (see `threadWindowStart`).
        .onAppear { pinThreadWindow() }
        .onChange(of: model.threadHistoryID) { _, _ in pinThreadWindow() }
        // A new turn while the window stops short of the newest: the page
        // follows the new turn to the bottom, so it goes back to the newest
        // window.
        .onChange(of: model.turns.last?.id) { _, _ in
            if threadWindowEndID != nil { pinThreadWindow() }
        }
        .onChange(of: threadWindowEndID) { _, end in model.threadWindowStopsShort = end != nil }
        .onDisappear {
            threadWindowStartID = nil
            threadWindowEndID = nil
            model.threadWindowStopsShort = false
        }
    }

    /// The thread's turns, as both conversation layouts stack them. A loop
    /// thread reads by round instead (`loopConversation`).
    @ViewBuilder
    private var conversationTurns: some View {
        if let segments = loopSegments {
            loopConversation(segments)
        } else {
            let lastID = model.turns.last?.id
            let visible = model.conversation.drawnTurns.filter { !arrivalPacer.isHeld($0.id) }
            let end = mountedEnd(of: visible)
            // What copies did in the copy thread, under the round they came
            // after. Off during a pull: the peek it folds into doesn't draw it.
            ForEach(visible[min(mountedStart(of: visible), end)..<end]) { turn in
                let live = turn.streaming || turn.id == lastID
                FarTurnStandIn(id: turn.id, keepsContent: live,
                               heights: turnHeights) {
                    SettledTurn(turn: turn, live: live,
                                busy: model.isStreaming || model.threadIsAgentRun) {
                        turnView(turn)
                    }
                    .equatable()
                    .modifier(ThreadSearchMark(search: model.threadSearch, turnID: turn.id))
                }
                .modifier(MessageFlyIn(turnID: turn.id, enabled: model.open))
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(turn.id)
            }
            // The unified threads guide's ending, under its answer.
            if let intro = model.unifiedIntro, let answerID = intro.answerID,
               intro.threadID == model.threadHistoryID {
                UnifiedIntroEnd(model: model, answerID: answerID,
                                offersSeparate: model.unifiedThreadsEnabled,
                                previousName: intro.previous?.name)
            }
            // The Auto retirement guide's choices, under its answer.
            if let guide = model.autoRetire, let answerID = guide.answerID,
               guide.threadID == model.threadHistoryID {
                AutoRetireEnd(model: model, answerID: answerID)
            }
            // The first-run guide's choices, under its newest answer.
            if let guide = model.welcomeGuide, let answerID = guide.answerID,
               guide.threadID == model.threadHistoryID {
                WelcomeGuideChoices(model: model, answerID: answerID)
            }
            // Quick replies to the last answer, drawn like the guides' choices.
            if showsQuickReplies, let last = model.turns.last {
                QuickReplyChoices(model: model, answerID: last.id,
                                  replies: model.followUpQuickReplies)
            }
        }
    }

    private func toggleSidebar() {
        if !model.sidePage.isOpen { copyWindowStartID = nil }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            if model.sidePage.isOpen {
                model.sidePage.isOpen = false
            } else {
                if model.sidePage.tab == .websites { model.sidePage.tab = .copies }
                model.sidePage.isOpen = true
            }
        }
    }

    /// The ⋯ menu's Routines and From copies rows: open the side page on
    /// that tab, switch to it, or close the page when it is already showing.
    private func toggleSidePage(_ tab: NotchModel.SidePageTab) {
        sidePageToggledAt = Date()
        if !model.showRoutines { copyWindowStartID = nil }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            if model.showRoutines, model.sidePageTab == tab, model.activeSubThreadID == nil {
                model.showRoutines = false
            } else {
                model.activeSubThreadID = nil
                model.sidePageTab = tab
                model.showRoutines = true
            }
        }
    }

    /// The side page's From copies tab: the one thread everything a copy
    /// triggers goes into, read like any thread. Each copy with its emoji,
    /// then the reply with the lines for the reminder, event or memory it
    /// filed, or the answer to a copied question as it is written.
    /// A single sub-thread's conversation, drawn inside the right-side drawer
    /// (`RoutinesPanel`) so the main thread stays underneath.
    @ViewBuilder
    private func subThreadTab(_ id: UUID) -> some View {
        let turns = model.subThreadConversation(for: id).filter(\.isDrawn)
        if turns.isEmpty {
            Text(L("subThread.empty"))
                .sfFont(Tokens.TypeSize.label)
                .foregroundStyle(Tokens.text4)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Spacer(minLength: 0)
        } else {
            let start = copyWindowStart(of: turns)
            NotchScrollView(fade: .auto(start: 16, end: 18)) {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(turns[start...]) { turn in
                        turnView(turn, thread: turns)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, NotchBody.panelPadding)
                .background(OlderTurnsLoader(hasOlder: start > 0, load: {
                    let current = copyWindowStart(of: turns)
                    guard current > 0 else { return }
                    copyWindowStartID = turns[Self.threadWindowStart(of: turns, before: current)].id
                }))
            }
            .modifier(SidePageScrollAnchor())
            .environment(\.cardWidthFraction, 1)
            .onChange(of: id) { _, _ in copyWindowStartID = nil }
        }
    }

    @ViewBuilder
    private var copyThreadTab: some View {
        let turns = model.copyThreadConversation.filter(\.isDrawn)
        if turns.isEmpty {
            Text(L("copyThread.empty"))
                .sfFont(Tokens.TypeSize.label)
                .foregroundStyle(Tokens.text4)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Spacer(minLength: 0)
        } else {
            let start = copyWindowStart(of: turns)
            NotchScrollView(fade: .auto(start: 16, end: 18)) {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(turns[start...]) { turn in
                        turnView(turn, thread: turns)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, NotchBody.panelPadding)
                .background(OlderTurnsLoader(hasOlder: start > 0, load: {
                    let current = copyWindowStart(of: turns)
                    guard current > 0 else { return }
                    copyWindowStartID = turns[Self.threadWindowStart(of: turns, before: current)].id
                }))
            }
            .modifier(SidePageScrollAnchor())
            // The column is narrow: bubbles and cards run to its right edge.
            .environment(\.cardWidthFraction, 1)
        }
    }

    /// The index in `turns` of the oldest turn the copy thread tab mounts.
    private func copyWindowStart(of turns: [NotchModel.Turn]) -> Int {
        if let id = copyWindowStartID, let i = turns.firstIndex(where: { $0.id == id }) { return i }
        return Self.threadWindowStart(of: turns, before: turns.endIndex)
    }

    /// The copy thread tab's scroll: a short thread sits under the tabs; a
    /// long one opens at its newest copy and follows an answer as it is
    /// written.
    private struct SidePageScrollAnchor: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 15.0, *) {
                content
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .defaultScrollAnchor(.bottom, for: .sizeChanges)
            } else {
                content
            }
        }
    }

    // MARK: - Turn window

    /// How much of a thread the result page mounts at a time, counted back from
    /// the newest turn. Every mounted turn is laid out on every streaming flush,
    /// and a unified main thread never starts over, so mounting all of it made
    /// each question typed on the idle prompt slower than the last. This is
    /// two to three screens of the scroller, more than `OlderTurnsLoader`'s
    /// reach, so opening a thread does not mount a second page at once; the
    /// rest mounts a page at a time as the reader scrolls up to it
    /// (`loadOlderTurns`). A pull mounts this window twice (the reveal, then
    /// the result page), so its size is what each pull costs.
    private static let windowTurns = 10
    /// See `FarTurnStandIn`. Kept for the page's life; a turn's id never
    /// names another turn.
    @State private var turnHeights = TurnHeights()
    private static let windowCharacters = 3000
    /// What a question counts toward `windowCharacters`: a long one folds to
    /// six lines behind Show more (`UserQuestionBubble`), so a pasted wall of
    /// text counted in full filled the window with two short turns and left
    /// the scroller empty above them until the next page came in.
    private static let foldedQuestionCharacters = 300

    /// The index in `turns` of the oldest turn of the page that ends just before
    /// `end`: turns are taken newest first until `windowTurns` of them, or
    /// `windowCharacters` of text, are in. 0 when the rest of the thread fits.
    private static func threadWindowStart(of turns: [NotchModel.Turn], before end: Int) -> Int {
        var start = end
        var characters = 0
        while start > 0 {
            start -= 1
            let count = turns[start].text.count
            characters += turns[start].role == "user" ? min(count, foldedQuestionCharacters) : count
            if end - start >= windowTurns || characters >= windowCharacters { break }
        }
        return start
    }

    /// The index just past the end of the page that starts at `start`: turns are
    /// taken oldest first, with the budget of `threadWindowStart`.
    private static func threadWindowEnd(of turns: [NotchModel.Turn], from start: Int) -> Int {
        var end = start
        var characters = 0
        while end < turns.endIndex {
            let count = turns[end].text.count
            characters += turns[end].role == "user" ? min(count, foldedQuestionCharacters) : count
            end += 1
            if end - start >= windowTurns || characters >= windowCharacters { break }
        }
        return end
    }

    /// The index just past the newest mounted turn in `visible`.
    private func mountedEnd(of visible: [NotchModel.Turn]) -> Int {
        if let id = threadWindowEndID, let i = visible.lastIndex(where: { $0.id == id }) {
            return i + 1
        }
        return visible.endIndex
    }

    /// The index of the oldest mounted turn in `visible`: the pinned one, or,
    /// before the page has pinned one (its first frame), the opening window.
    private func mountedStart(of visible: [NotchModel.Turn]) -> Int {
        if let id = threadWindowStartID, let i = visible.lastIndex(where: { $0.id == id }) {
            return i
        }
        return Self.threadWindowStart(of: visible, before: visible.endIndex)
    }

    /// Pin the window the page opened on. Called when the page mounts and when
    /// another thread replaces the one on screen.
    private func pinThreadWindow() {
        let visible = model.conversation.drawnTurns
        threadWindowEndID = nil
        guard !visible.isEmpty else { threadWindowStartID = nil; return }
        threadWindowStartID = visible[Self.threadWindowStart(of: visible, before: visible.endIndex)].id
    }

    /// Mount the next page of older turns above the window.
    private func loadOlderTurns() {
        let visible = model.conversation.drawnTurns
        let current = mountedStart(of: visible)
        guard current > 0 else { return }
        threadWindowStartID = visible[Self.threadWindowStart(of: visible, before: current)].id
    }

    /// Mount the next page of newer turns below the window.
    private func loadNewerTurns() {
        let visible = model.conversation.drawnTurns
        let current = mountedEnd(of: visible)
        guard current < visible.endIndex else { threadWindowEndID = nil; return }
        let end = Self.threadWindowEnd(of: visible, from: current)
        threadWindowEndID = end >= visible.endIndex ? nil : visible[end - 1].id
    }

    /// Whether turns newer than the window are still unmounted.
    private var hasNewerTurns: Bool {
        guard threadWindowEndID != nil, loopSegments == nil else { return false }
        let visible = model.conversation.drawnTurns
        return mountedEnd(of: visible) < visible.endIndex
    }

    /// Mount the turns around a ⌘F match. A match inside the window, or just
    /// below it, grows the window to a page above it, so centring it never
    /// meets the top of the window, where `OlderTurnsLoader` would mount a
    /// page in the middle of the scroll; below it the window keeps at most
    /// three pages, so stepping up a long thread does not keep every turn it
    /// passed mounted. A match farther off replaces the window with those two pages:
    /// growing it there would mount every turn in between (the first Return
    /// after typing goes from the newest match to the oldest). Returns whether
    /// the window was replaced.
    private func mountSearchMatch(_ target: UUID) -> Bool {
        let visible = model.conversation.drawnTurns
        guard let index = visible.lastIndex(where: { $0.id == target }) else { return false }
        let start = mountedStart(of: visible)
        let end = mountedEnd(of: visible)
        let pageStart = Self.threadWindowStart(of: visible, before: index)
        let pageEnd = Self.threadWindowEnd(of: visible, from: index + 1)
        let newEndID = pageEnd >= visible.endIndex ? nil : visible[pageEnd - 1].id
        if index >= start, index < end + Self.windowTurns {
            if pageStart < start { threadWindowStartID = visible[pageStart].id }
            if pageEnd > end {
                threadWindowEndID = newEndID
            } else {
                // Cut back to two pages below once three are mounted. One
                // page can be shorter than the reach of the loader, which
                // would mount the cut turns again.
                let keep = Self.threadWindowEnd(of: visible, from: pageEnd)
                if end > Self.threadWindowEnd(of: visible, from: keep) {
                    threadWindowEndID = visible[keep - 1].id
                }
            }
            return false
        }
        threadWindowStartID = visible[pageStart].id
        threadWindowEndID = newEndID
        return true
    }

    /// Whether turns older than the window are still unmounted.
    private var hasOlderTurns: Bool {
        guard loopSegments == nil else { return false }
        return mountedStart(of: model.conversation.drawnTurns) > 0
    }

    /// Mounts older turns when the reader scrolls near the top of the thread,
    /// and keeps the text they are reading where it is while those turns are
    /// inserted above it. Newer turns, when the window stops short of them
    /// (`threadWindowEndID`), mount the same way near the bottom. Works on the real clip view, like
    /// `ScrollOffsetObserver`: on macOS 14 SwiftUI reports no reliable scroll
    /// offset, and inserting content above the viewport moves what is on
    /// screen unless the offset grows by the inserted height.
    private struct OlderTurnsLoader: NSViewRepresentable {
        var hasOlder: Bool
        var hasNewer = false
        var load: () -> Void
        var loadNewer: () -> Void = {}

        /// How close to the top, in points, the viewport gets before the next
        /// page mounts — about one screen, so the page is in before the top is
        /// reached.
        private static let reach: CGFloat = 600

        final class Host: NSView {
            var attach: ((NSView) -> Void)?
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if window != nil { attach?(self) }
            }
        }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> Host {
            let host = Host(frame: .zero)
            context.coordinator.parent = self
            let coordinator = context.coordinator
            host.attach = { [weak coordinator] view in coordinator?.attach(from: view) }
            return host
        }

        func updateNSView(_ nsView: Host, context: Context) {
            context.coordinator.parent = self
        }

        static func dismantleNSView(_ nsView: Host, coordinator: Coordinator) {
            coordinator.detach()
        }

        final class Coordinator {
            var parent: OlderTurnsLoader?
            weak var clipView: NSClipView?
            weak var documentView: NSView?
            /// Distance from the viewport's top to the content's bottom when a
            /// page was asked for. Nil while no page is on its way.
            var distanceFromBottom: CGFloat?
            /// The viewport's top when a page of newer turns was asked for.
            /// Turns added below move nothing on screen; this puts the
            /// viewport back if the scroller moves it anyway.
            var keptTop: CGFloat?
            private var request = 0

            func attach(from view: NSView) {
                guard clipView == nil, let scrollView = view.enclosingScrollView,
                      let document = scrollView.documentView else { return }
                clipView = scrollView.contentView
                documentView = document
                scrollView.contentView.postsBoundsChangedNotifications = true
                document.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(boundsChanged),
                    name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
                NotificationCenter.default.addObserver(
                    self, selector: #selector(documentResized),
                    name: NSView.frameDidChangeNotification, object: document)
                // A window shorter than the viewport never scrolls, so no
                // bounds change would ever ask for the page above it.
                checkSoon()
            }

            func detach() {
                NotificationCenter.default.removeObserver(self)
                clipView = nil
                documentView = nil
            }

            @objc private func boundsChanged() { checkSoon() }

            /// Asks for the next page on the next turn of the run loop. The
            /// bounds change often arrives inside SwiftUI's layout — the
            /// scroll `documentResized` makes below is one — and a state
            /// write made there is dropped, which left the reader at the top
            /// with no page coming.
            private func checkSoon() {
                guard !checkQueued else { return }
                checkQueued = true
                DispatchQueue.main.async { [weak self] in
                    self?.checkQueued = false
                    self?.check()
                }
            }
            private var checkQueued = false

            private func check() {
                guard let clipView, let documentView,
                      distanceFromBottom == nil, keptTop == nil else { return }
                let top = clipView.bounds.origin.y
                if parent?.hasOlder == true, top < OlderTurnsLoader.reach {
                    distanceFromBottom = documentView.frame.height - top
                    parent?.load()
                } else if parent?.hasNewer == true,
                          documentView.frame.height - clipView.bounds.maxY < OlderTurnsLoader.reach {
                    keptTop = top
                    parent?.loadNewer()
                } else {
                    return
                }
                request += 1
                let sent = request
                // A page that changed nothing never resizes the content.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.request == sent else { return }
                    self.distanceFromBottom = nil
                    self.keptTop = nil
                }
            }

            @objc private func documentResized() {
                guard let clipView, let documentView else { return }
                if let top = keptTop {
                    keptTop = nil
                    if clipView.bounds.origin.y != top {
                        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: top))
                        clipView.enclosingScrollView?.reflectScrolledClipView(clipView)
                    }
                    checkSoon()
                    return
                }
                guard let distance = distanceFromBottom else { return }
                distanceFromBottom = nil
                clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x,
                                            y: max(0, documentView.frame.height - distance)))
                clipView.enclosingScrollView?.reflectScrolledClipView(clipView)
                // The page may leave the reader within reach without moving
                // the bounds (a page shorter than the viewport).
                checkSoon()
            }
        }
    }

    /// One turn of the thread, redrawn only when the turn itself changes. Every
    /// write to `turns` — each ~33ms streaming flush — re-runs this body, and
    /// `AssistantTurnView` carries closures, so SwiftUI can't tell a settled
    /// turn is unchanged and re-ran every turn in the thread with it: on a long
    /// thread the flushes alone kept the main thread busy. A settled turn's view
    /// reads nothing but the turn; the last turn (regenerate, the error row,
    /// the completion stamp) and a streaming turn (the wait line, activity)
    /// also read model state, so those two always redraw.
    /// Measured heights of the thread's turns, for `FarTurnStandIn`. A class,
    /// so recording a height redraws nothing.
    final class TurnHeights {
        private var heights: [UUID: CGFloat] = [:]
        subscript(id: UUID) -> CGFloat? {
            get { heights[id] }
            set { heights[id] = newValue }
        }
    }

    /// `.defaultScrollAnchor(.bottom)`, except that while the window stops
    /// short of the newest turn a size change keeps the top of the viewport
    /// where it is. Anchored at the bottom, a reader at the bottom of the
    /// window was carried down with every page `OlderTurnsLoader` mounted
    /// below, which left them at the bottom again for the next one.
    private struct ThreadScrollAnchor: ViewModifier {
        let pinsBottom: Bool

        func body(content: Content) -> some View {
            if #available(macOS 15.0, *) {
                content
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .defaultScrollAnchor(.bottom, for: .alignment)
                    .defaultScrollAnchor(pinsBottom ? .bottom : nil, for: .sizeChanges)
            } else {
                content.defaultScrollAnchor(.bottom)
            }
        }
    }

    /// One turn of the thread. Far outside the scroller's viewport (more than
    /// `reach` above or below it) it is drawn as empty space of the height it
    /// last measured, so a long thread lays out and updates only the turns
    /// near what is on screen; the content height, and so the scroll position,
    /// stay the same. Whether the turn is near is re-decided as it scrolls,
    /// but only a crossing redraws this row. Outside a scroller (the short
    /// unclipped thread) every turn is near.
    private struct FarTurnStandIn<Content: View>: View {
        let id: UUID
        /// The streaming answer and the thread's last turn always keep theirs.
        let keepsContent: Bool
        let heights: TurnHeights
        @ViewBuilder let content: () -> Content
        @State private var near = true
        /// The newest answer of the near test, written as it is computed.
        @State private var latest = LatestNear()

        final class LatestNear { var value = true }

        enum Zone: Equatable { case near, between, far }

        /// How long a turn must stay far before it is swapped for its stand-in.
        private static var farDelay: TimeInterval { 0.2 }

        /// How far past the viewport's top and bottom edges a turn is drawn,
        /// in viewport heights.
        private var reach: CGFloat { 1.5 }
        /// How far past them a drawn turn has to go before it is swapped for
        /// its stand-in. Wider than `reach`, so a turn the reader scrolls past
        /// and back to is not built again: each rebuild lays out the whole
        /// answer in one frame, which showed as a stutter every screen.
        private var keepReach: CGFloat { 4 }

        var body: some View {
            let latest = latest
            Group {
                if near || keepsContent || heights[id] == nil {
                    content()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[id] = $0 }
                } else {
                    Color.clear.frame(height: heights[id] ?? 0)
                }
            }
            .onGeometryChange(for: Zone.self) { geo in
                guard let viewport = geo.bounds(of: .scrollView) else { return .near }
                let unit = max(viewport.height, 300)
                let frame = CGRect(origin: .zero, size: geo.size)
                let zone: Zone
                if viewport.insetBy(dx: 0, dy: -unit * reach).intersects(frame) {
                    zone = .near
                } else if viewport.insetBy(dx: 0, dy: -unit * keepReach).intersects(frame) {
                    zone = .between
                } else {
                    zone = .far
                }
                latest.value = zone != .far
                return zone
            } action: { zone in
                // Between the two reaches a turn keeps whatever it shows.
                if zone == .between { return }
                let isNear = zone == .near
                // Inserting a page of older turns moves every row by the page's
                // height for one layout pass, before `OlderTurnsLoader` moves
                // the scroll offset by the same amount. A turn on screen reads
                // far, then near again, and SwiftUI can drop the action for the
                // second change, which left the turn blank on screen. So a turn
                // goes far only if the newest test still says far a moment later.
                if isNear { near = true; return }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.farDelay) {
                    if !latest.value { near = false }
                }
            }
        }
    }

    private struct SettledTurn<Content: View>: View, Equatable {
        let turn: NotchModel.Turn
        let live: Bool
        /// The thread is streaming or is an agent run's record: the turn's
        /// menu leaves out Reactions, Edit and Delete. A turn drawn while an
        /// answer streamed is drawn again when it ends.
        let busy: Bool
        @ViewBuilder let content: () -> Content

        static func == (lhs: Self, rhs: Self) -> Bool {
            !lhs.live && !rhs.live && lhs.turn == rhs.turn && lhs.busy == rhs.busy
        }

        var body: some View {
            let _ = RenderCounter.tick("SettledTurn.body")
            return content()
        }
    }

    /// One round of a loop thread, or a follow-up typed between rounds.
    private struct LoopSegment {
        let title: String
        let isFollowUp: Bool
        let turns: [NotchModel.Turn]
        var running: Bool { turns.contains { $0.streaming } }
    }

    /// The thread on screen split by round — nil for every thread that isn't a
    /// loop. The first question (the loop's prompt) heads the record and is in
    /// no segment; a later round's question is hidden, a typed follow-up's shows.
    private var loopSegments: [LoopSegment]? {
        // A loop thread reads like any thread: its rounds' answers in order,
        // with no round column.
        return nil
        guard model.conversation.hasLoopRound else { return nil }
        let turns = model.turns
        let threadID = model.threadHistoryID
        // A thread holding rounds of more than one loop names each round's loop.
        let multiLoop = Set(turns.compactMap { turn in
            turn.loopRound == nil ? nil : (turn.loopID ?? threadID)
        }).count > 1
        var segments: [LoopSegment] = []
        var title = ""
        var followUp = false
        var members: [NotchModel.Turn] = []
        var open = false
        // A scheduled round still running gets no segment until it finishes.
        var inFlight = false
        for (index, turn) in turns.enumerated() {
            if turn.role == "user" {
                if open, !inFlight {
                    segments.append(LoopSegment(title: title, isFollowUp: followUp, turns: members))
                }
                inFlight = false
                title = turn.loopRound.map { roundTitle($0, loopID: turn.loopID,
                                                        multiLoop: multiLoop) } ?? turn.text
                followUp = turn.loopRound == nil
                members = index == 0 || turn.hidesUserBubble ? [] : [turn]
                open = true
            } else if open, turn.isScheduledRoundInFlight {
                inFlight = true
            } else if open, turn.isDrawn {
                members.append(turn)
            }
        }
        if open, !inFlight {
            segments.append(LoopSegment(title: title, isFollowUp: followUp, turns: members))
        }
        return segments
    }

    /// A round's name in the round column: "Round n", headed by its loop's
    /// prompt when the thread holds more than one loop.
    private func roundTitle(_ round: Int, loopID: UUID?, multiLoop: Bool) -> String {
        let name = L("loop.round", round)
        guard multiLoop else { return name }
        let id = loopID ?? model.threadHistoryID
        guard let prompt = chatLoops.loop(for: id)?.prompt else { return name }
        return String(prompt.prefix(40)) + "\n" + name
    }

    /// A loop thread: its prompt once, then the chosen round and the round
    /// column on the right (the newest, until another is picked).
    private func loopConversation(_ segments: [LoopSegment]) -> some View {
        let items = segments.enumerated().map { index, segment in
            LoopRoundSidebar.Item(id: index, title: segment.title,
                                  isFollowUp: segment.isFollowUp, running: segment.running)
        }
        let selected = selectedLoopRound(in: items)
        // The column shows at most `railCap` rounds around the chosen one, so a
        // loop with many rounds does not stretch the record past its content.
        let railCap = 10
        let lo = max(0, min(selected - railCap / 2, items.count - railCap))
        let railItems = Array(items[lo..<min(items.count, lo + railCap)])
        return VStack(alignment: .leading, spacing: 16) {
            if let first = model.turns.first(where: { $0.role == "user" }) {
                turnView(first)
                    .modifier(ThreadSearchMark(search: model.threadSearch, turnID: first.id))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(first.id)
            }
            // Overlaid, not beside — the column holds the visible top while a
            // long round scrolls under it (see `LoopRoundSidebar`).
            VStack(alignment: .leading, spacing: 16) {
                if segments.indices.contains(selected) {
                    ForEach(segments[selected].turns) { turn in
                        turnView(turn)
                            .modifier(ThreadSearchMark(search: model.threadSearch, turnID: turn.id))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(turn.id)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, LoopRoundSidebar.width + 12)
            .frame(minHeight: LoopRoundSidebar.height(rows: railItems.count),
                   alignment: .top)
            .overlay(alignment: .topTrailing) {
                LoopRoundSidebar(items: railItems, selected: selected) {
                    pickLoopRound($0, in: items)
                }
            }
        }
        .onChange(of: model.threadHistoryID) { _, _ in loopRoundSelection = nil }
    }

    /// The loops behind the thread on screen, for its ⌘ card — empty when the
    /// thread holds no loop this app instance is running (or ran).
    private var threadLoops: [LoopMenuInfo] {
        let id = model.threadHistoryID
        if let task = agentManager.tasks.first(where: { $0.id == id }), let loop = task.loop {
            return [LoopMenuInfo(id: id, prompt: task.prompt,
                                 intervalMinutes: loop.intervalMinutes, rounds: loop.rounds,
                                 nextRoundAt: loop.nextRoundAt, active: loop.active,
                                 endReason: loop.active ? nil : loop.endReason)]
        }
        if let info = model.dismissedAgentLoopInfo(id) { return [info] }
        return chatLoops.menuInfo(forThread: id, turns: chatLoopTurns)
    }

    /// The loop the header chip and the placeholder speak for: the running
    /// one whose next round comes first.
    private var headlineLoop: LoopMenuInfo? {
        threadLoops.filter(\.active).min {
            ($0.nextRoundAt ?? .distantFuture) < ($1.nextRoundAt ?? .distantFuture)
        }
    }

    /// The loop the header chip's interval card changes: the one picked in the
    /// ⌘ card, else the headline loop.
    private var intervalLoop: LoopMenuInfo? {
        liveLoopIntervalTarget.flatMap { id in threadLoops.first { $0.id == id } } ?? headlineLoop
    }

    /// The thread's turns when it is an Ask thread — what a chat loop with no
    /// record is rebuilt from. Empty for an agent thread, whose loop is the
    /// agent manager's.
    private var chatLoopTurns: [NotchModel.Turn] {
        let id = model.threadHistoryID
        return model.history.first(where: { $0.id == id })?.source == .agent ? [] : model.turns
    }

    /// Whether the thread on screen is a loop still going — the follow-up
    /// placeholder counts down to the next round, and the ⌘ card can end it.
    private var threadLoopActive: Bool {
        let id = model.threadHistoryID
        return chatLoops.hasActiveLoop(onThread: id)
            || agentManager.tasks.contains { $0.id == id && $0.loopActive }
    }

    /// A running loop's thread that the loop started. A loop running in a
    /// conversation keeps the conversation's header and placeholder.
    private var loopThreadOnScreen: Bool {
        threadLoopActive && model.conversation.hasLoopRound
    }

    /// Whether the follow-up field holds something to send. Stop takes the slot
    /// from Send only while a round is streaming.
    private var followUpHasDraft: Bool {
        model.hasText || !model.askComposeImages.isEmpty
    }

    private func continueThreadLoop(_ loopID: UUID) {
        let id = model.threadHistoryID
        if agentManager.tasks.first(where: { $0.id == id })?.loop != nil {
            agentManager.resumeLoop(taskID: id)
        } else if !(loopID == id && model.reviveAgentLoop(id)) {
            chatLoops.resume(loopID, threadID: id, turns: chatLoopTurns)
        }
    }

    private func stopThreadLoop(_ loopID: UUID) {
        let id = model.threadHistoryID
        chatLoops.stop(loopID)
        if loopID == id, agentManager.tasks.contains(where: { $0.id == id && $0.loopActive }) {
            agentManager.stopLoop(taskID: id)
        }
    }

    /// Short-answer layout: the thread sizes to its own content, NO ScrollView, NO
    /// fixed frame height. New lines extend the stack in the same layout pass they
    /// land — the height *is* the content height, so there's nothing lagging behind
    /// to jump. This is the common case (most answers fit under `answerMaxHeight`).
    private var growingConversation: some View {
        VStack(alignment: .leading, spacing: 16) {
            conversationTurns
        }
        .environment(\.answerMediaBaseDirectory, answerMediaBase)
        .padding(.trailing, 8)
        // Always the content's own height. Offered less, the answer cards
        // compress (a card squeezed to just its Thinking row hid the answer
        // under it), and the island's measure and placement passes then
        // disagree on its height: the canvas centers the shorter island in
        // the taller slot and a strip of wallpaper opens above the notch.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Long-answer layout: once the thread outgrows `answerMaxHeight` it pins to
    /// `clippedAnswerMaxHeight` (363pt) and scrolls, with the follow-up input floating
    /// over the bottom. The taller frame absorbs the 24pt gap + 39pt input the sibling
    /// layout used, so the panel's total height is unchanged at the crossover.
    ///
    /// **Tail-follow geometry (why the runway sits ABOVE the anchor):**
    /// `scrollTo(scrollBottomID, anchor: .bottom)` aligns the anchor's BOTTOM edge with
    /// the viewport's bottom. If the runway were `.padding(.bottom)` (below the anchor),
    /// the anchor would land at the viewport bottom and the last turn would sit right
    /// at the bottom — hidden behind the floating input. Instead the runway is a Spacer
    /// placed IN the VStack ABOVE the anchor:
    ///     [last turn] [Spacer 62pt] [Color.clear 2pt .id(scrollBottomID)]
    /// so `anchor:.bottom` puts the anchor at the viewport bottom, the 62pt runway sits
    /// just above it, and the last turn rests ~64pt above the viewport bottom — 13pt
    /// above the input's top edge, entirely in the dissolve zone.
    private var clippedConversation: some View {
        ScrollViewReader { proxy in
            NotchScrollView(
                fade: .custom(start: true, end: true,
                              startFade: resultHeaderReach,
                              endFade: clippedBottomTail)
            ) {
                // Keep the conversation's inter-turn rhythm separate from the tail
                // geometry. If the runway and anchor live in the 16pt-spaced stack,
                // SwiftUI inserts spacing on BOTH sides of the runway, turning the
                // intended 64pt tail into 96pt and leaving an oversized blank band
                // above the composer when the reader pins to the bottom.
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 16) {
                        conversationTurns
                    }
                    .environment(\.answerMediaBaseDirectory, answerMediaBase)
                    // The thread's intrinsic height, read off the live scroll
                    // content — a ScrollView proposes an unbounded height to its
                    // content, so this stack is already laid out at its full size
                    // and the `clipped` switch can be fed straight from it (no
                    // hidden second copy; see `conversationScroll`).
                    //
                    // Mounted only once the stream settles, same discipline the
                    // hidden probe kept: within one round the content only grows,
                    // so past the ceiling it can't change the decision, and the
                    // per-flush preference churn would be pure waste. It returns
                    // for the next change that CAN shrink the thread (a regenerate
                    // replacing a long answer, opening a shorter history thread).
                    .background(alignment: .top) {
                        if !model.isStreaming {
                            GeometryReader { geo in
                                Color.clear.preference(key: AnswerHeightKey.self,
                                                       value: geo.size.height)
                            }
                        }
                    }
                    // The bottom runway: empty scroll space the last turn slides DOWN
                    // into behind the floating follow-up input. Positioned HERE — above
                    // the anchor — so `scrollTo(anchor:.bottom)` leaves the last turn
                    // ~64pt above the viewport bottom (see the doc comment's geometry).
                    Spacer(minLength: 0)
                        .frame(height: clippedBottomTail)
                    // The anchor the reader scrolls to so new turns always land in view.
                    // Sits at the very end of the runway, so anchor:.bottom clears the
                    // runway above it for the dissolve.
                    Color.clear.frame(height: 2).id(scrollBottomID)
                }
                .padding(.trailing, 8)
                // Top runway: the inset the first line rests at when scrolled fully
                // up, sized to the floating header block (`resultHeaderReach`) so it
                // sits just clear of the back/pin chrome — and the space mid-thread
                // text travels up into, dissolving (fade + frost) behind the header
                // instead of hard-cutting below it. The bottom has its own runway
                // Spacer inside the VStack (above), so no .padding(.bottom) is needed.
                .padding(.top, resultHeaderReach)
                // A long thread mounts only its newest turns; older ones mount as
                // the reader scrolls up to them (see `OlderTurnsLoader`).
                .background(OlderTurnsLoader(hasOlder: hasOlderTurns, hasNewer: hasNewerTurns,
                                             load: { loadOlderTurns() },
                                             loadNewer: { loadNewerTurns() }))
                // The model asks this scroller whether the thread is at its
                // bottom before an upward swipe folds it into the peek.
                .background(EnclosingScrollViewReporter {
                    model.threadScrollView = $0
                })
                .background(GeometryReader { geo in
                    Color.clear.preference(
                        key: ResultContentBottomKey.self,
                        value: geo.frame(in: .named(Self.resultThreadSpace)).maxY)
                })
            }
            // Taller than `answerMaxHeight` (300): absorbs the 24pt gap + 39pt
            // follow-up row that don't sit as VStack siblings, PLUS the floating
            // header block (`resultHeaderReach`, 44pt) the clipped layout lifts out
            // of the VStack flow — keeping the panel the same total height. The
            // `isAnswerClipped` threshold stays at 300.
            // Mounts at the bottom, where the `onAppear` scroll below takes it
            // anyway. Mounted at the top, the page showed the oldest turns of
            // its window, link cards and all, for a frame before that scroll —
            // and the top of the window is within `OlderTurnsLoader`'s reach,
            // so it also mounted a page of older turns nobody asked for.
            .modifier(ThreadScrollAnchor(pinsBottom: !hasNewerTurns
                                         && model.turns.last?.isReactionReply != true))
            .frame(height: clippedAnswerMaxHeight + resultHeaderReach)
            .coordinateSpace(name: Self.resultThreadSpace)
            .onPreferenceChange(ResultContentBottomKey.self) { bottom in
                let atTail = bottom - (clippedAnswerMaxHeight + resultHeaderReach)
                    <= Self.agentDetailTailSlack
                if atTail != resultFollowsTail { resultFollowsTail = atTail }
            }
            // Scrolled up into the thread: a button back to the newest message,
            // centered horizontally in the panel.
            .overlay(alignment: .bottom) {
                ZStack {
                    if (!resultFollowsTail || hasNewerTurns) && !followUpIsFolded
                        && model.visibleAskError == nil && model.isConfigured {
                        GlassIconButton(systemName: "chevron.down",
                                        help: L("agent.trail.toBottom"),
                                        size: Tokens.Control.header, glyphSize: 11,
                                        showsTooltip: false) {
                            if hasNewerTurns { pinThreadWindow() }
                            resultFollowsTail = true
                            DispatchQueue.main.async {
                                withAnimation(.easeOut(duration: 0.25)) {
                                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                                }
                            }
                        }
                        .padding(.bottom, max(floatingFollowUpHeight, Self.followUpRowHeight) + 6)
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: resultFollowsTail)
            }
            // Sticky affordances inside the thread (a code block's copy button)
            // park below the floating header block instead of at the bare viewport
            // top, where the header and its dissolve would swallow them.
            .environment(\.stickyScrollTopInset, resultHeaderReach)
            .scrollIndicators(.never)
            // Submitting a follow-up appends two turns below the fold. Snap
            // straight to the bottom (no animation) so the new question is in
            // view at once — the streaming tail-follow below is what gets the
            // smooth motion.
            //
            // TWICE, on purpose. `onChange` runs while SwiftUI is still updating:
            // the ScrollView's content at that instant is the OLD, shorter thread,
            // so this first `scrollTo` clamps at the old maximum offset and stops
            // short of the real bottom. Normally the streaming tail-follow below
            // covers for it — but between submitting a follow-up and the first
            // token there IS no text change to fire it, so the clamp is exactly
            // what the reader is left staring at: the new question and its wait
            // row sitting half below the fold, with the thread refusing to scroll
            // down. The deferred pass runs after the appended turns have been laid
            // out, when the anchor can actually be reached.
            .onChange(of: model.turns.count) { _, _ in
                // A reply to a reaction stays put: "Made 1 response" leads to it.
                if model.turns.last?.isReactionReply == true { return }
                proxy.scrollTo(scrollBottomID, anchor: .bottom)
                DispatchQueue.main.async {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // Follow the tail smoothly as the answer streams in, so the freshest
            // text stays in view without the user scrolling by hand.
            .onChange(of: model.turns.last?.text) { _, _ in
                if model.turns.last?.isReactionReply == true { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // Streaming flushes write the turn silently (`LiveAnswerText`), so
            // the follow above doesn't hear them; this does.
            .onReceive(model.liveAnswer.$text.dropFirst()) { _ in
                guard model.turns.last?.streaming == true else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // ⌘F: bring the current match into view, mounting older turns
            // first when it lies above the window.
            // "Made 1 response" under a reacted message: scroll to the reply.
            .onReceive(model.jumpToTurn) { target in
                guard model.conversation.drawnTurns.contains(where: { $0.id == target }) else { return }
                let replaced = mountSearchMatch(target)
                DispatchQueue.main.async {
                    if replaced {
                        proxy.scrollTo(target, anchor: .center)
                    } else {
                        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(target, anchor: .center) }
                    }
                }
            }
            .onReceive(model.threadSearch.position.$target.removeDuplicates()) { target in
                guard let target else { return }
                // A replaced window has nothing on screen to travel through,
                // so the scroll lands on the match without the animation.
                let replaced = mountSearchMatch(target)
                DispatchQueue.main.async {
                    if replaced {
                        proxy.scrollTo(target, anchor: .center)
                    } else {
                        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(target, anchor: .center) }
                    }
                }
            }
            // An agent turn grows its work trail with the answer text still empty,
            // so the text-keyed follow above never fires for it — the trail would
            // extend down behind the composer unseen. Same tail, keyed on the log.
            .onChange(of: model.turns.last?.agentLog?.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // The bubbles after an answer's first land one at a time, some after
            // the stream has ended (`BubblePacer`). Follow each one.
            .onReceive(BubblePacer.shared.$revision.dropFirst()) { _ in
                withAnimation(AssistantTurnView.landingSpring) {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // A staggered assistant thinking bubble just entered after the
            // user's question landed; glide the scroll view to keep it in view.
            .onReceive(MessageArrivalPacer.shared.$revision.dropFirst()) { _ in
                withAnimation(MessageArrivalPacer.pushUpSpring) {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // Entering the clipped layout (just crossed the ceiling) lands at the top
            // by default; pin to the bottom so the newest text stays in view. Same
            // pre-layout caveat as the turn-count follow above — a ScrollView on its
            // first appearance has no content height yet, so the immediate call can
            // only clamp; the deferred one lands it on the anchor.
            .onAppear {
                proxy.scrollTo(scrollBottomID, anchor: .bottom)
                DispatchQueue.main.async {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
            // The follow-up row grew or shrank with its draft. A reader at the
            // bottom stays there, so the last turn keeps its place above the
            // row. The check allows for the runway having changed by `delta`
            // before this runs.
            .onChange(of: clippedComposerGrowth) { old, new in
                guard let scroll = model.threadScrollView,
                      let document = scroll.documentView else { return }
                let delta = new - old
                let bottomGap = document.frame.height - scroll.contentView.bounds.maxY
                guard bottomGap <= max(delta, 0) + 2 else { return }
                // Again once the new runway is laid out (see the turn-count follow).
                proxy.scrollTo(scrollBottomID, anchor: .bottom)
                DispatchQueue.main.async {
                    proxy.scrollTo(scrollBottomID, anchor: .bottom)
                }
            }
        }
        // Progressive blur on the top runway, mirroring the immersive input header:
        // text scrolling up behind the back/pin chrome frosts out as it goes, so the
        // header zone reads as one continuous surface, not a hard cut. Band kept 4pt
        // shorter than the runway (`clippedTopBlurReach` = 40pt); maxRadius 22
        // matches the bottom band (comparably thin chrome, unlike the deep 36 the
        // immersive input header needs).
        //
        // …and the mirrored band on the bottom runway, so rows scrolling down
        // behind the input frost out the same way. Kept 4pt shorter than each
        // runway (`clippedTopBlurReach` = 40, `clippedBottomBlurReach` = 58) so a
        // band clears the nearest resting row — no halo at rest. maxRadius 22
        // matches the manage bar's chrome.
        //
        // ONE merged modifier, not `ConditionalTopBlur` + `ConditionalBottomBlur`
        // stacked: a progressive blur overlays a rebuilt copy of its content, so
        // the stacked pair instantiated the entire thread FOUR times (the bottom
        // one's content already being original + top-blur copy). On a long agent
        // record that quadrupled view build + text layout on the tap that opens
        // it — the stall. Merged, it's one copy, drawn identically. See
        // `ProgressiveEdgeBlur`.
        //
        // Both bands rest while the answer is still STREAMING: the copy is
        // `drawingGroup`-flattened and re-rasterizes whenever its content changes
        // — and a streaming thread changes on every ~33ms flush AND every frame of
        // the tail-follow scroll. The `scrollEdgeFade` opacity taper above stays on
        // throughout, so text still dissolves at both runways; the frost simply
        // joins when the stream settles and the content goes static.
        .modifier(ConditionalEdgeBlur(active: !model.isStreaming,
                                      topHeight: clippedTopBlurReach,
                                      bottomHeight: clippedBottomBlurReach,
                                      topRadius: 22))
    }

    /// Height of the taper at each scroll edge, in points. Generous on purpose so
    /// the dissolve is a long, gentle gradient — not a thin line that still reads
    /// as a cut. The scroll content carries matching top/bottom padding, so the
    /// fade falls across that breathing room rather than over live text.
    private let edgeFade: CGFloat = 64

    /// The compact RECENT list's TOP taper — deliberately shorter than `edgeFade`.
    /// The compact list is only ~6 rows tall, so mirroring the full 64pt reserve up
    /// top would spend two rows of the viewport on empty runway. This is just enough
    /// to swallow a row on its way out under the prompt instead of cutting it
    /// mid-glyph, and the scroll content carries a matching top inset so the first
    /// row still rests below the gradient at full strength. Equal to the 12pt gap a
    /// short list keeps under the prompt, so both lists start at the same height.
    private let compactTopFade: CGFloat = 12

    /// Stable id for the invisible spacer at the very bottom of the thread; the
    /// `ScrollViewReader` scrolls to it to keep the newest text in view.
    private let scrollBottomID = "conversation-bottom"

    /// One bubble in the thread. A user turn reads as a quiet, dimmer line tagged
    /// "You"; an assistant turn renders full markdown at body weight. A streaming
    /// assistant turn with no text yet shows the thinking dots, so the wait reads
    /// the same in a follow-up as it does on the first question.
    /// `thread` is the conversation the turn belongs to — the one on screen
    /// unless given (the idle page's main-thread reveal draws a saved row).
    @ViewBuilder
    private func turnView(_ turn: NotchModel.Turn,
                          thread: [NotchModel.Turn]? = nil,
                          threadID: UUID? = nil,
                          peek: Bool = false) -> some View {
        turnContent(turn, thread: thread, threadID: threadID, peek: peek)
    }

    @ViewBuilder
    private func turnContent(_ turn: NotchModel.Turn,
                             thread: [NotchModel.Turn]?,
                             threadID: UUID?,
                             peek: Bool) -> some View {
        // Reply and Edit act on the live conversation on screen; Reactions and
        // Delete also work on the main thread's peek via its explicit `threadID`.
        // Delete stays off an agent run's record, which is rebuilt from exchanges.
        let targetThreadID = threadID ?? (thread == nil ? model.threadHistoryID : nil)
        let onReply: (() -> Void)? = thread != nil ? nil : { replyToTurn(turn) }
        let onDelete: (() -> Void)? = targetThreadID == nil || model.threadIsAgentRun
            || model.isStreaming ? nil : {
                if let targetThreadID, thread != nil {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                        model.deleteTurn(turn.id, threadID: targetThreadID)
                    }
                } else {
                    deleteTurn(turn)
                }
            }
        let onEdit: (() -> Void)? = thread == nil && model.canEdit(turn) ? { editTurn(turn) } : nil
        let onReact: ReactionToggle? = targetThreadID == nil || turn.streaming ? nil : { emoji, segment, excerpt in
            guard let targetThreadID else { return }
            model.toggleUserReaction(emoji, segment: segment, excerpt: excerpt, turnID: turn.id, threadID: targetThreadID)
        }
        // Continue sits under a cut-off answer on the result page. The idle
        // page's peek is the bottom of this same turn, so the button would be
        // the only line on the home page.
        let showsContinue = thread == nil
        // The turn's place in its thread, for the lookups below that walk back
        // from it.
        let index = thread == nil ? model.conversation.index(of: turn.id)
            : thread?.lastIndex(where: { $0.id == turn.id })
        let thread = thread ?? model.turns
        let turnTime = index.flatMap { thread.timestamp(at: $0) } ?? turn.sentAt
        if let target = turn.threadLink, !turn.threadReport {
            TaskLinkLine(model: model, target: target, title: turn.text)
        } else if let example = turn.example {
            WelcomeExampleCard(example: example,
                               showsAnswer: !model.welcomeHeldAnswers.contains(turn.id),
                               showsLink: !model.welcomeHeldLinks.contains(turn.id))
        } else if turn.licenseCard {
            WelcomeLicenseCard(model: model)
        } else if let settingsCard = turn.settingsCard {
            WelcomeSettingsLinkCard(model: model, card: settingsCard)
        } else if let media = turn.media {
            WelcomeMediaCard(media: media)
        } else if turn.role == "user" {
            let followsUser: Bool = {
                guard let idx = index, idx > 0 else { return false }
                return thread[..<idx].last(where: \.isDrawn)?.role == "user"
            }()
            VStack(alignment: .leading, spacing: 5) {
                // Permanent clipboard trace: when this question's message was enriched
                // with what the user copied, a quiet line says so — sitting right above
                // the question bubble and staying for the life of the answer (unlike the
                // load-only "Using clipboard" cue). Indented to line up with the bubble's
                // text inset so it reads as a caption on this turn. `paperclip`-free on
                // purpose: one small grey line, same whisper as the note-save cue.
                // An image the turn rode in with outranks that line: the picture IS
                // the trace, and says what "based on what you copied" only describes.
                // Persisted with the thread, so a row reopened from Recent shows the
                // same screenshot the question was asked about.
                if !turn.imageFiles.isEmpty {
                    SavedTurnImages(files: turn.imageFiles, menu: { url in
                        QuestionTurnMenu.entries(onReply: onReply, onDelete: onDelete,
                                                 reactions: turn.messageReactions, onToggleReaction: ReactionChips.whole(onReact, turn),
                                                 image: url, messageText: turn.displayText,
                                                 sentAt: turnTime)
                    }, quickReactions: turn.messageReactions, onQuickReact: ReactionChips.whole(onReact, turn))
                        .padding(.leading, 12)   // matches the bubble's horizontal inset
                } else if turn.usedClipboard {
                    Text(L("result.basedOnCopied"))
                        .sfFont(Tokens.TypeSize.meta)
                        .tracking(0.2)
                        .foregroundStyle(Tokens.text4)
                        .padding(.leading, 12)   // matches the bubble's horizontal inset
                }
                // The user's question rides in a quiet chat bubble — a barely-there
                // tint with a hairline border — instead of a "You" label. The bubble
                // itself says "this is what you asked", so no tag is needed and the
                // thread reads cleaner. It hugs its content (not full width) and
                // left-aligns with the answer below. Regenerate lives on the
                // answer's right-click menu.
                UserQuestionBubble(text: turn.displayText, isAgent: turn.isAgent,
                                   fromTelegram: turn.fromTelegram, fromSignal: turn.fromSignal, fromFeishu: turn.fromFeishu,
                                   savedOnly: turn.savedOnly,
                                   sentAt: turnTime, showsChannelChip: false,
                                   reactions: turn.messageReactions, onQuickReact: ReactionChips.whole(onReact, turn))
                    .liquidGlassContextMenu(
                        entries: { QuestionTurnMenu.entries(onReply: onReply, onEdit: onEdit, onDelete: onDelete,
                                                            reactions: turn.messageReactions, onToggleReaction: ReactionChips.whole(onReact, turn),
                                                            sentAt: turnTime) },
                        fallback: { QuestionTurnMenu(onReply: onReply, onEdit: onEdit, onDelete: onDelete, sentAt: turnTime) }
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
            .padding(.top, followsUser ? -8 : 0)
        } else {
            // Assistant turn — streaming AND settled share ONE view tree, so the
            // moment the stream ends there's no structural swap to a different
            // renderer (that swap is what hard-cut the answer ~2pt up-left at
            // completion — the "突然跳掉位移"). `AssistantTurnView` always lays the
            // answer out through the same `MarkdownBlocks`, and only fades a
            // thinking/activity overlay on top while the text is still empty; the
            // overlay never participates in the answer's layout, so it can't shift
            // it, and `textSelection` just toggles on the unchanged tree.
            let isLastTurn = thread.last?.id == turn.id
            // The panel's wait state (timer, word, activity) is one value, reset by
            // each new question, so it belongs to the active (non-queued) streaming
            // answer only.
            let ownsPanelWait = thread.last(where: { $0.role == "assistant" && $0.streaming })?.id == turn.id
            let subReportTarget = turn.threadReport ? turn.threadLink : nil
            let subReportTitle = subReportTarget.flatMap { model.subThreadTitle(for: $0) }
            let pending = turn.streaming
                ? (turn.pendingQuestion ?? model.pendingQuestion(for: turn.id)) : nil
            let holdsText = AssistantTurnView.holdsText(streaming: turn.streaming, isAgent: turn.isAgent,
                                                        pendingQuestion: pending)
            VStack(alignment: .leading, spacing: 14) {
              LiveTurnText(live: turn.streaming && !holdsText ? model.liveAnswer : .inert,
                           id: turn.id, fallback: holdsText ? "" : turn.displayText) { text in
                AssistantTurnView(
                    text: text,
                    streaming: turn.streaming,
                    activity: turn.streaming
                        ? (turn.toolActivity ?? (ownsPanelWait ? model.currentActivity : nil)) : nil,
                    orbState: turn.streaming
                        ? (turn.thinkingOrbState ?? (ownsPanelWait ? model.thinkingOrbState : .composing))
                        : .composing,
                    thinkingWord: turn.thinkingWord ?? (ownsPanelWait ? model.currentThinkingWord : ""),
                    thinkingSince: turn.streaming
                        ? (turn.thinkingStartedAt ?? (ownsPanelWait ? model.thinkingStartedAt : nil)) : nil,
                    sources: turn.sources,
                    isAgent: turn.isAgent,
                    // The record's completion time, shown as the report footer's
                    // stamp — only on the last agent turn, so the single stored
                    // timestamp maps to exactly one report (a follow-up chat turn,
                    // being non-agent, never carries it).
                    completedAt: (turn.isAgent && isLastTurn) ? model.currentThreadCompletedAt : nil,
                    // The agent report's model + completion time live in the
                    // command chip beside the follow-up composer now, not in a
                    // second metadata line under the report.
                    showsFooterMetadata: !turn.isAgent,
                    onInAppCopy: { model.rebaselineClipboardAfterInAppWrite() },
                    onReply: onReply,
                    // On the idle page's peek, Quote opens the thread first
                    // (`quoteFromPeek`).
                    onQuote: peek ? { quote in model.quoteFromPeek(quote) }
                        : thread != nil ? nil : { quote in
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            model.beginReply(quote: quote)
                            followUpExpanded = true
                        }
                        refocusInput()
                    },
                    onDelete: onDelete,
                    userReactions: turn.userReactions,
                    modelReactions: turn.modelReactions,
                    replyQuote: turn.replyQuote,
                    onToggleReaction: onReact,
                    regenModel: turn.regenModel,
                    answerModel: turn.answerModel,
                    // An agent answer carries its round's work trail inside its
                    // card — the record's copy of the live detail page, so a
                    // reopened run reads the way the run looked while it worked.
                    agentTrail: turn.isAgent
                        ? (turn.agentLog?.droppingTrailingAnswer(text) ?? []) : [],
                    // The `ask_user` question card, when the model has paused this
                    // still-streaming answer on a choice only the user can make.
                    pendingQuestion: pending,
                    onChooseOption: { questionID, option in
                        model.chooseUserOption(option, questionID: questionID)
                    },
                    onContinue: showsContinue && turn.interrupted && isLastTurn && !model.isStreaming
                        ? { model.continueAnswer(turnID: turn.id) } : nil,
                    question: index.map { thread.question(at: $0) } ?? "",
                    sharedLinks: turn.sharedLinks,
                    recentCards: index.map { thread.recentCards(at: $0) } ?? [],
                    captures: turn.captures,
                    usedCloudMachine: turn.usedCloudMachine,
                    folders: turn.folders,
                    subThreadTitle: subReportTitle,
                    onOpenSubThread: subReportTarget.map { target in {
                        sidePageToggledAt = Date()
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                            model.openSubThread(target)
                        }
                    } },
                    onOpenCapture: { model.openTurnCapture($0) },
                    onUndoCapture: { model.undoTurnCapture($0) },
                    mailSetupAction: NotchModel.isMailIntroTurn(turn) ? { model.openMailSettings() } : nil,
                    turnID: turn.id,
                    sentAt: turnTime,
                    lastProgressAt: turn.streaming
                        ? (turn.lastProgressAt ?? turn.thinkingStartedAt ?? (ownsPanelWait ? model.thinkingStartedAt : nil))
                        : nil,
                    waitingOnBackgroundJob: turn.streaming && BackgroundJobs.shared.isWaiting,
                    onStopStalled: turn.streaming && showsContinue
                        ? { model.stopAnswer(answerID: turn.id) } : nil
                )
              }
            }
        }
    }

    /// An answer's text: the live store's while it streams (so a flush redraws
    /// this answer only), else the turn's own. One view type either way, so the
    /// end of the stream swaps nothing.
    private struct LiveTurnText<Content: View>: View {
        @ObservedObject var live: LiveAnswerText
        let id: UUID
        let fallback: String
        @ViewBuilder let content: (String) -> Content

        var body: some View {
            content(live.id == id ? live.text : fallback)
        }
    }

    /// Right-click → Reply: the follow-up field opens (a shortcut thread keeps
    /// it folded) with the quoted message above it and the caret in it.
    private func replyToTurn(_ turn: NotchModel.Turn) {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            model.beginReply(to: turn)
            followUpExpanded = true
        }
        refocusInput()
    }

    /// Right-click → Edit: the question's line goes into the follow-up field,
    /// with the edit chip above it and the caret in it.
    private func editTurn(_ turn: NotchModel.Turn) {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            model.beginEdit(of: turn)
            followUpExpanded = true
        }
        refocusInput()
    }

    private func deleteTurn(_ turn: NotchModel.Turn) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
            model.deleteTurn(turn.id, threadID: model.threadHistoryID)
        }
    }

    // Trailing chips sit top-right. Pinning holds the panel open when the
    // pointer leaves, so the answer can be read without hovering it (see
    // `NotchModel.collapseOnLeave`).
    /// Whether the result header's trailing chips (follow-up / detach / pin) are
    /// showing: only under the pointer, while the answer is pinned, or while a
    /// card in its own window (the ⌘ menu, pickers) is open — the pointer on that
    /// card reads as outside the island. See the note at their use site.
    private var headerChipsShown: Bool {
        true
    }

    private func resultHeader() -> some View {
        HStack(spacing: 10) {
            // The floating card goes back with a swipe up or Esc.
            if !metrics.floating { backButton() }
            Spacer(minLength: 0)
            // Only a thread the loop started shows its schedule here. A loop
            // running in a conversation is managed from the task list.
            if loopThreadOnScreen, let info = intervalLoop {
                loopScheduleChip(minutes: info.intervalMinutes) { minutes in
                    chatLoops.setInterval(info.id, minutes: minutes)
                    AgentTaskManager.shared.setLoopInterval(taskID: info.id, minutes: minutes)
                }
                .arrowCursor()
                if let next = info.nextRoundAt {
                    loopCountdown(next)
                }
            }
            // A folded shortcut thread's follow-up entry: its own module, set
            // apart from the pin/more pair by the header's wider 10pt gap.
            // Same species (one-segment `GlassSegmentCluster`), separate group —
            // it's a composer, not a view action, so it doesn't join their pair.
            Group {
                if followUpIsFolded {
                    followUpChip
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                ResultTrailingCluster(
                    pinned: model.isAnswerPinned,
                    moreOpen: $model.isResultMoreMenuOpen,
                    sidePage: model.sidePage,
                    togglePin: {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            model.toggleAnswerPin()
                        }
                    },
                    toggleSidebar: { toggleSidebar() },
                    detach: NotchModel.popOutEnabled
                        ? {
                            model.isResultMoreMenuOpen = false
                            model.openDetachedWindow()
                        }
                        : nil as (() -> Void)?,
                    openCloud: {
                        model.isResultMoreMenuOpen = false
                        model.settingsSection = InlineSettingsView.Section.chat.rawValue
                        model.openSettings()
                    }
                )
            }
            // These are buttons sitting on the header's tear-off grip, which pushes
            // the open-hand cursor for the whole strip — take the plain arrow back
            // over the glyphs so they say "click" rather than "pull".
            .arrowCursor()
            // Hover-only chrome: at rest the header carries nothing but the back
            // chevron, so an answer read from across the desk is just the answer.
            // The chips fade in the moment the pointer is on the island and fade
            // back out when it leaves. They keep their slot either way (opacity,
            // not removal), so nothing shifts as they appear.
            // A PINNED answer is the exception — the tack is the only thing saying
            // "this is staying open", and it earns its place with the pointer away.
            .opacity(headerChipsShown ? 1 : 0)
            .allowsHitTesting(headerChipsShown)
            .animation(.easeOut(duration: Tokens.hoverFade), value: headerChipsShown)
        }
        // The header's free strip doubles as the tear-off grip: drag the thread
        // out of the notch and it splits into its own window (see
        // `NotchModel.detachDragChanged`). Buttons keep their taps — the drag
        // only arms past its minimum distance — so the hand cursor covers the
        // whole strip, which is exactly how far the drag reaches.
        .tearOffGrip(NotchModel.popOutEnabled && !metrics.floating,
                     gesture: detachDragGesture)

    }

    /// The folded follow-up's entry point (shortcut threads only): one speech
    /// bubble in the header, standing apart from the detach/pin pair. Tapping it unfolds the real composer below, with the
    /// caret already in it.
    private var followUpChip: some View {
        GlassSegmentCluster(segments: [
            .init(tooltip: L("result.followUp"), action: {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    followUpExpanded = true
                }
                // The field mounts with this tap; give it the caret without a
                // second click (the same drop-then-raise the clipped crossover
                // uses).
                refocusInput()
            }) {
                Image(icon: "bubble.left")
                    .sfFont(Tokens.TypeSize.meta, weight: .medium)
            }
        ], glass: false)
    }

    /// The tear-off drag: raw translation goes to the model, which arms the
    /// ghost card, stretches the membrane, and fires the split at the
    /// threshold. The gesture keeps delivering after the hand-off — the model
    /// ignores those ticks (`detachHandedOff`).
    private var detachDragGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                model.detachDragChanged(value.translation)
            }
            .onEnded { _ in
                model.detachDragEnded()
            }
    }

    /// Back to a fresh conversation: clears this Q&A off the screen and returns to
    /// the idle prompt (panel stays open). Safe mid-answer — an in-flight stream
    /// finishes detached and lands in Recent (see `NotchModel.newChat`). Also bound
    /// to the ← arrow key (see ContentView's key handler), so a glance-and-go feels
    /// keyboard-native.
    /// Default size matches the glass trailing cluster opposite it: a 26pt
    /// segment plus the cluster's 3pt glass padding on each side.
    private func backButton(size: CGFloat = Tokens.Control.header + 6) -> some View {
        GlassBackButton(size: size) {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.newChat()
            }
        }
    }

    // MARK: - Inputs

    /// The floating card's text scale (`NotchMetrics.floatingTextScale`).
    private var textScale: CGFloat { metrics.floating ? NotchMetrics.floatingTextScale : 1 }

    /// The prompt's type size, and the follow-up field's — shared by the field, its
    /// inline hint and the row metrics, so a one-line box and its row agree.
    static let idleFontSize: CGFloat = Tokens.TypeSize.reading
    static let followUpFontSize: CGFloat = Tokens.TypeSize.form
    /// How far a prompt grows before it stops growing and scrolls inside itself. A
    /// pasted paragraph unfolds the box downward — five lines of it — rather than
    /// scrolling off to the right where all but the tail is invisible.
    static let promptMaxLines = 5
    /// The idle row at rest: a one-line prompt in a 48pt row. As the box grows the
    /// row keeps exactly that breathing room above and below.
    static let idleRowHeight: CGFloat = 48
    /// The one curve a prompt wrap moves on — box, the chrome below it, and the
    /// island's shell/glass/clip, all from the single `withAnimation` in
    /// `onHeightChange`. Quicker than the panel's module spring (0.42), since a
    /// wrap fires mid-keystroke; 0.22 was abrupt on a pasted paragraph. Critically
    /// damped: an overshoot and settle back would clip a line already on screen.
    static let promptGrowth: Animation = .spring(response: 0.3, dampingFraction: 1)
    /// A follow-up box at rest: one 27pt line in 6pt of padding.
    static let followUpRowHeight: CGFloat = Tokens.Control.rail
    /// A composer box's silhouette at a given height — a true pill on its resting
    /// line, and *the same corner* once the draft wraps.
    ///
    /// It cannot stay a `Capsule`. A capsule's radius is half its height, so a
    /// five-line box rounds at ~53pt while its text sits 15pt off the leading
    /// edge — the corner curve then bites through the first and last lines and
    /// `clipShape` cuts their opening glyphs away. Freezing the radius at the
    /// resting half-height leaves the one-line box pixel-identical and keeps
    /// every wrapped line clear of the curve.
    static func composerShape(height: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: min(height, followUpRowHeight) / 2,
                         style: .continuous)
    }
    private var idleRowVerticalPadding: CGFloat {
        NotchBody.idleRowHeight - PromptField.lineHeight(for: NotchBody.idleFontSize)
    }

    /// What trails the caret in the idle prompt — one slot, two tenants.
    ///
    /// A capture line names its leaf as you type: the same date read that decides
    /// whether Enter files this into Notes or Reminders (`captureLeaf`), spelled
    /// out beside the text, so typing a time into a line visibly turns it into a
    /// reminder instead of that split happening in silence. Before there is a line
    /// to read, a hand-typed `:` still explains the mode it pinned. Ask carries
    /// nothing — the pill on the row below already says Ask.
    private var trailingModeHint: (text: String, tint: Color)? {
        if let leaf = model.captureLeaf, let word = model.captureLeafLabel {
            return (word, leaf == .reminder ? Tokens.reminderInk : Tokens.noteInk)
        }
        if model.typedNoteModeActive {
            return ("You are using Note mode", Tokens.noteInk)
        }
        return nil
    }

    private func inputRow(placeholder: String, followUp: Bool) -> some View {
        // The menu bar chat sets its prompt in its answers' size and spacing.
        let fontSize: CGFloat = composerOnly
            ? MenuBarChat.answerFont
            : (followUp ? NotchBody.followUpFontSize : NotchBody.idleFontSize) * textScale
        let trailingHint = followUp ? nil : trailingModeHint
        let rowHeight: CGFloat = followUp ? 30
            : composerOnly ? inputHeight
            : metrics.floating ? inputHeight + 14
            : max(NotchBody.idleRowHeight, inputHeight + idleRowVerticalPadding)
        let topPad: CGFloat = followUp ? 0
            : composerOnly ? 0
            : metrics.floating ? 7
            : idleRowVerticalPadding / 2
        return HStack(spacing: 12) {
            // The field and its fading placeholder. Where Enter sends the line is
            // spelled out by the destination pill on the row below, not by anything
            // trailing the caret.
            ZStack(alignment: .leading) {
                PromptField(
                    text: $model.text,
                    // Idle prompt: the native NSTextField placeholder HARD-SWAPS
                    // (zero animation) — deleting the last character popped
                    // "Type anything…" in on a cut. Keep it empty and draw the
                    // placeholder as the SwiftUI label below, which fades — the
                    // same ownership trick `followUpRow` uses. The defensive
                    // followUp branch keeps the native one (that path is unused).
                    placeholder: followUp ? placeholder : "",
                    fontSize: fontSize,
                    focusTrigger: focused,
                    maxVisibleLines: NotchBody.promptMaxLines,
                    lineSpacing: composerOnly ? MenuBarChat.answerLineSpacing : 0,
                    // Enter routes by intent (ask / note / remind) from the idle
                    // prompt. The real mid-thread field is `followUpRow`, which now
                    // also routes by intent; this `followUp` branch is only the
                    // defensive path if `inputRow` is ever reused with `followUp: true`,
                    // and it keeps the plain-ask behaviour for that unused case.
                    onSubmit: { followUp ? model.submit() : model.submitFromPrompt() },
                    editable: !license.locked,
                    // Idle prompt only: ↑/↓ are shared between shell-style recall
                    // (fill the box with a past question) and the recent list, with
                    // a fixed precedence — an open, highlighted list owns the keys;
                    // recall gets them otherwise. ↓ first steps a live recall back
                    // toward the newest (clearing past the newest), and only when no
                    // recall is in flight does it open/step the recent list. Enter
                    // opens a keyboard-highlighted row instead of submitting. The
                    // follow-up field leaves these at their no-op defaults.
                    onDown: followUp ? { false } : {
                        // An open `/` menu owns the arrows before anything else —
                        // they walk its rows.
                        if model.slashMenuStep(1) { return true }
                        // Unified threads: ↓ opens the main thread, as a
                        // two-finger pull does. An open Recent list keeps it.
                        if model.unifiedThreadsEnabled, !model.showHistory {
                            return model.openMainThreadFromKey()
                        }
                        if model.recallNextQuestion() { return true }
                        return withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                            model.historyNavigateDown()
                        }
                    },
                    // ↑ mirrors ↓'s split, list side first: while a recent row is
                    // keyboard-highlighted, ↑ steps the highlight up (and past the
                    // top row folds the list back to the input — the exact inverse
                    // of the ↓ that opened it). Only with no highlight to walk does
                    // ↑ fall through to shell-style recall.
                    onUp: followUp ? { false } : {
                        if model.slashMenuStep(-1) { return true }
                        let steppedList = withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                            model.historyNavigateUp()
                        }
                        if steppedList { return true }
                        // Unified threads: ↑ recalls nothing.
                        if model.unifiedThreadsEnabled { return true }
                        return model.recallPreviousQuestion()
                    },
                    // Keep ↑/↓ routed to recall even after the box fills with a
                    // recalled question, so pressing ↑ again steps further back
                    // instead of moving the caret.
                    // While `/` has the menu up, ↑/↓ belong to its rows even
                    // though the field holds text.
                    isMenuOpen: followUp ? { false } : { model.slashMenuOpen },
                    isRecalling: followUp ? { false } : { model.isRecallingHistory },
                    onSubmitNav: followUp ? { false } : {
                        // Enter lands the highlighted `/` command — the word in the
                        // box IS the command, never a question to send.
                        if withAnimation(.spring(response: 0.34, dampingFraction: 0.82), {
                            model.confirmSlashCommand()
                        }) { return true }
                        // Otherwise Enter confirms a keyboard-highlighted Recent row,
                        // which short-circuits the empty submit.
                        return model.historyConfirmHighlighted()
                    },
                    // Tab steps where Enter sends this line (Ask → Note →
                    // Remind →…) when the classifier guessed wrong — the pill
                    // below steps with it. Agent is NOT a stop (the pill's other
                    // half owns that switch). It works on the EMPTY prompt too: the
                    // mode is picked before the line is typed, exactly like a `/`
                    // command, and the placeholder ("Write a note…") says which
                    // one is armed. Always consumed either way, so focus never
                    // wanders out of the prompt.
                    onTab: followUp ? { false } : {
                        guard let event = NSApp.currentEvent,
                              ReservedAppShortcut.cycleIntent.matches(event) else {
                            return false
                        }
                        // Tab picks the highlighted `/` row too — the completion
                        // key doing the completing, before the cycle gets a turn.
                        if withAnimation(.spring(response: 0.34, dampingFraction: 0.82), {
                            model.confirmSlashCommand()
                        }) { return true }
                        model.toggleSubmitPanel()
                        return true
                    },
                    // Shift-Tab flips the Ask ⇄ Agent bucket — the keyboard twin
                    // of the BucketTogglePill. Always consumed so focus never
                    // wanders out of the prompt; a no-op that stays on Ask when
                    // no agent CLI is installed.
                    onBackTab: followUp ? nil : {
                        guard let event = NSApp.currentEvent,
                              ReservedAppShortcut.bucket.matches(event) else {
                            return false
                        }
                        model.toggleAgentBucket()
                        return true
                    },
                    // ⌘V explicitly attaches a clipboard image to the current Ask
                    // or Agent compose. Ordinary text keeps the native paste path.
                    onPasteImage: followUp ? { false } : {
                        model.handleComposePasteImage()
                    },
                    // A directly typed colon / double-quote in the first
                    // position pins Note while leaving the glyph in the line.
                    // Paste / restored text never reaches this callback.
                    onInitialNoteTrigger: followUp ? { _ in } : { trigger in
                        guard model.turns.isEmpty else { return }
                        model.activateTypedNoteMode(trigger: trigger)
                    },
                    // Live width of the last line's committed text + any composing
                    // pinyin — what the overlay placeholder watches so it clears the
                    // instant the editor shows anything. Only the idle prompt feeds
                    // this; `followUpRow` owns its own tracking.
                    onCaretWidth: followUp ? { _ in } : { caretWidth = $0 },
                    onCaretY: followUp ? { _ in } : { caretY = $0 },
                    // The box's own height — one line, or as many as the text has
                    // wrapped to (capped). The row is built around it.
                    //
                    // The write is wrapped in an explicit transaction, and that is
                    // load-bearing: it arrives from an AppKit callback (the field's
                    // layout report), which carries no transaction of its own, so
                    // SwiftUI treats the resulting layout as un-animated and every
                    // view that MOVES because the row got taller — the bucket row
                    // under it, the island's frame, its glass background and its
                    // clip shape — hard-cuts a full line's height in a single frame.
                    // (Measured off a screen recording: 37pt in one frame, zero
                    // intermediate frames, while the text inside the box eased —
                    // the two halves of one growth on two different clocks, which is
                    // exactly what read as the panel jumping mid-typing.) Scoped
                    // `.animation(…, value:)` modifiers can't rescue that, on the row
                    // or on the island: they pick the curve for a change SwiftUI has
                    // already decided to animate, they don't turn a snap into one.
                    // Owning the transaction here does, for the whole tree at once.
                    onHeightChange: followUp ? { _ in } : { h in
                        guard h != inputHeight else { return }
                        withAnimation(NotchBody.promptGrowth) { inputHeight = h }
                    },
                    currentHeight: followUp ? nil : inputHeight
                )
                .frame(height: followUp ? nil : inputHeight)
                // The one trailing slot beside the caret — the position the old
                // routing hint occupied. In Capture it reads the leaf live; on a
                // bare typed `:` it explains the mode that glyph just pinned.
                .padding(.trailing, trailingHint.map {
                    InlineModeHint.reservedTrailingWidth(text: $0.text, fontSize: fontSize)
                } ?? 0)
                .background {
                    if let trailingHint {
                        GeometryReader { geo in
                            InlineModeHint(
                                text: trailingHint.text,
                                fontSize: fontSize,
                                caretWidth: caretWidth,
                                caretY: caretY,
                                availableWidth: geo.size.width,
                                tint: trailingHint.tint)
                            .frame(height: geo.size.height, alignment: .center)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .animation(.smooth(duration: 0.25), value: trailingHint?.text)

                // The placeholder, drawn as a SwiftUI label over the (natively
                // placeholder-less) field so its appearance can FADE — on emptying
                // the field the native swap was an instant pop. Gated on the caret
                // width, not just emptiness, so in-progress pinyin hides it too.
                // Emptiness is the RAW string, not `hasText` (which trims): a
                // ⇧⏎/⌥⏎ line break leaves text = "\n", which trims back to empty
                // and used to keep the ghost sitting on line 1 of a now-two-line
                // box. Anything at all in the editor takes the placeholder away.
                // Kept mounted and faded via `.opacity` instead of conditional
                // `.transition(.opacity)`, which can stall at opacity 0 when a
                // clear/reopen runs while the card window is hidden or folding.
                if !followUp && license.locked {
                    // Trial ended: the field is read-only, so the placeholder
                    // says so and carries the way to a license.
                    lockedPromptCue(fontSize: fontSize)
                        .padding(.leading, PromptField.textInset)
                        .transition(.opacity)
                } else if !followUp {
                    let showsPlaceholder = model.text.isEmpty && caretWidth == 0
                    Text(voiceInput.isRecording ? L("voice.listening") : placeholder)
                        .sfFont(fontSize)
                        .foregroundStyle(Tokens.placeholder)
                        .lineLimit(1)
                        // Sit on the box's own ~2pt left inset so the label lands
                        // exactly where the typed glyphs will.
                        .padding(.leading, PromptField.textInset)
                        .opacity(showsPlaceholder ? 1 : 0)
                        .allowsHitTesting(false)
                        .animation(.easeOut(duration: 0.16), value: showsPlaceholder)
                }
                if !followUp && !license.locked && model.slashMenuOpen && (model.text == "/" || model.text == "@") {
                    // The bare "/" gets its own hint, parked right after the slash:
                    // the menu below already lists every command, so the one thing
                    // left to say is that typing narrows it. Gone the moment a
                    // letter lands — the filtering has begun; saying so is noise.
                    Text(L("slash.filter"))
                        .sfFont(fontSize)
                        .foregroundStyle(Tokens.placeholder)
                        .lineLimit(1)
                        .padding(.leading, PromptField.textInset + caretWidth + 1)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // Drives the placeholder fade in BOTH directions (first character in,
            // last character out — including pinyin pre-composition, which flips
            // `caretWidth` while `hasText` is still false). The second key covers
            // a bare line break, which moves neither `caretWidth` nor `hasText`.
            .animation(.easeOut(duration: 0.16), value: caretWidth == 0)
            .animation(.easeOut(duration: 0.16), value: model.text.isEmpty)
            // ↑/↓ history recall: as each recalled question swaps in, slide the text
            // in from the step's direction (↑ from above, ↓ from below) and fade it
            // up. Idle prompt only. We snap `recallSlide` to the start offset the
            // instant the pulse ticks (no animation on that set), then spring it home
            // — so the eye reads the swap as a small physical push, not a hard cut.
            // `caretWidth`-driven hint rides along because it's inside this ZStack.
            .modifier(RecallSlide(offset: recallSlide, active: !followUp))
            .onChange(of: model.recallPulse.n) { _ in
                guard !followUp else { return }
                recallSlide = model.recallPulse.dir == .older ? -7 : 7
                withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) {
                    recallSlide = 0
                }
            }

            // With the destination spelled out in the pill below, the trailing send
            // pill would just repeat it — so this slot stays empty.
        }
        // Grows with the box: the prompt keeps its resting breathing room and the row
        // gains a line's height for every line the text wraps to, so the panel unfolds
        // downward instead of the text scrolling away sideways.
        // Top-anchored with a fixed `topPad` instead of `.center`: `PromptField` is an
        // `NSViewRepresentable` whose AppKit frame snaps to the new height on frame 1
        // while this row springs toward it. Center-aligning shifted line 1 by half the
        // delta on frame 1 (jumping up on wrap, dropping down on delete) before drifting
        // back; pinning the top keeps line 1 stationary while the bottom edge unfolds.
        .padding(.top, topPad)
        .frame(height: rowHeight, alignment: followUp ? .center : .top)
        .clipped()
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: model.hasText)
        // No `.animation(…, value: inputHeight)` here on purpose. It only ever
        // sprang THIS row while its siblings and the glass shell around it snapped,
        // which is the desync itself. `onHeightChange` now owns the whole growth in
        // one `withAnimation` — see `promptGrowth`.
        // The `/` menu's anchor: a zero-cost probe that reports THIS row's screen
        // rect and hangs the menu's own window under it. Nothing about the row (or
        // anything else in the panel) changes when the menu is up — see
        // `MenuCardWindow`.
        .modifier(MenuCardWindow(
            open: !followUp && model.slashMenuOpen && ownsSharedMenus,
            // Hung from the prompt row, not from a control: it fades in where it lies.
            grows: false,
            // Clicking away is Esc's exit — the command word goes with the menu.
            // A click in another app also re-arms the ordinary leave-fold
            // (`collapseOnLeave` sits out while the menu is up), the same
            // re-check un-pinning an answer runs.
            onDismiss: { insideApp in
                _ = model.dismissSlashMenu()
                if !insideApp { model.collapseOnLeave(from: model.activeDisplay) }
            },
            card: { AnyView(SlashCommandMenu(model: model).menuCardBackground()) }))
    }

    /// This launch's grant, on the bucket row's trailing edge: its name, then
    /// its amount, in one chip. Glass capsule; in
    /// the unified-threads row it draws like the ⋯ chip beside it instead
    /// (`ClusterChipSurface`, flat). Tapping it opens the wallet card, where
    /// the balance rolls up to include the grant.
    private var giftCue: some View {
        let flat = model.unifiedThreadsEnabled
        let name = nono.justGranted?.title ?? L("nono.balances.name.welcome")
        let amount = nono.justGranted?.amountUSD ?? nono.justGrantedUSD
        return Button {
            nono.claimGrant()
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.openProviderSettings(.nono)
            }
        } label: {
            HStack(spacing: 6) {
                Text(name)
                Text(InlineSettingsView.moneyCharged(amount))
            }
            .sfFont(Tokens.TypeSize.meta, weight: flat ? .regular : .medium)
            .lineLimit(1)
            .foregroundStyle(giftCueHovered ? Tokens.text1 : Tokens.text2)
            .padding(.horizontal, flat ? 7 : 10)
            .frame(height: flat ? Tokens.Control.inline : Tokens.Control.chip)
            .modifier(ClusterChipSurface(flat: flat, hovering: giftCueHovered,
                                         shape: Capsule(style: .continuous)))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { giftCueHovered = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: giftCueHovered)
    }

    /// "Buy License" on the bucket row's trailing edge while there is no
    /// license, on a light wash of the passport's colours. It opens the
    /// passport, the same card as Settings' Buy License.
    /// No license yet, the trial still running, and the first-run guide done
    /// or dismissed: the guide's invitation comes first.
    private var showsLicenseCue: Bool {
        license.showsNotchChip && model.welcomeGuide == nil
    }

    private var licenseCue: some View {
        let flat = model.unifiedThreadsEnabled
        let inTrial = license.trialFraction != nil || license.claimFraction != nil
        return Button(action: openLicenseOffer) {
            // Claiming before Jan 1: "Claim License before Jan 1" and a ring of
            // how much of the claim window has passed. In the trial: "Free
            // Trial" and a green ring of what is left of it (days left of the
            // trial's days); the last 12 hours also say when it ends.
            // Otherwise the way to a license.
            HStack(spacing: 6) {
                if let text = license.claimChipText, let fraction = license.claimFraction {
                    Text(text)
                    TrialRing(fraction: fraction)
                } else if let fraction = license.trialFraction {
                    Text(license.trialFinalDayLeft ?? L("license.chip.trial"))
                    TrialRing(fraction: fraction)
                        .help(license.trialLeft ?? "")
                } else {
                    Text(license.buyTitle)
                }
            }
                .sfFont(Tokens.TypeSize.meta, weight: .medium)
                .foregroundStyle(licenseCueHovered ? Tokens.text1 : Tokens.text2)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(height: flat ? Tokens.Control.inline : Tokens.Control.chip)
                .modifier(LicenseCueBackground(
                    inTrial: inTrial, flat: flat,
                    hovered: licenseCueHovered, shape: licenseCueShape))
        }
        .buttonStyle(.plain)
        .onHover { licenseCueHovered = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: licenseCueHovered)
    }

    private struct LicenseCueBackground: ViewModifier {
        let inTrial: Bool
        let flat: Bool
        let hovered: Bool
        let shape: RoundedRectangle

        func body(content: Content) -> some View {
            if inTrial {
                content.modifier(ClusterChipSurface(
                    flat: flat, hovering: hovered,
                    shape: Capsule(style: .continuous), smoked: true))
            } else {
                content
                    .licenseChipSurface(shape, hovered: hovered)
                    .contentShape(shape)
            }
        }
    }

    /// The flat row's chips are 8pt-cornered rectangles; the glass row's are
    /// capsules.
    private var licenseCueShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: model.unifiedThreadsEnabled ? 8 : 100, style: .continuous)
    }

    private func lockedPromptCue(fontSize: CGFloat) -> some View {
        HStack(spacing: 8) {
            Text(L("license.locked.title"))
                .foregroundStyle(Tokens.placeholder)
                .allowsHitTesting(false)
            Button(action: openLicenseOffer) {
                HStack(spacing: 3) {
                    Text(license.buyTitle)
                        .underline()
                    Image(icon: "arrow.up.right")
                        .font(.system(size: fontSize * 0.72, weight: .semibold))
                }
                .foregroundStyle(licenseCueHovered ? Tokens.text1 : Tokens.text2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { licenseCueHovered = $0 }
        }
        .sfFont(fontSize)
        .lineLimit(1)
    }

    private func openLicenseOffer() {
        guard let host = hostWindow.window else { return }
        licenseOfferOpen = true
        // From the menu bar card, the card follows the system's light or dark
        // like the card does; over the island it stays dark.
        LicenseOfferWindow.shared.show(over: host, startWithKeyField: false,
                                       followsSystem: metrics.floating) {
            closeLicenseOffer()
        }
    }

    private func closeLicenseOffer() {
        licenseOfferOpen = false
        LicenseOfferWindow.shared.close()
    }

    private var followUpRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let original = model.activeEditOriginal {
                SelectionContextChip(selection: original, icon: "pencil", label: L("message.editing")) {
                    withAnimation(.easeOut(duration: Tokens.hoverFade)) { model.cancelEdit() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Box and ⌘ chip share the split rail's 34pt, bottom-aligned.
            HStack(alignment: .bottom, spacing: 8) {
                HStack(alignment: .bottom, spacing: 6) {
                    if !license.locked {
                        HStack(spacing: 4) {
                            attachChip(flat: false, chipSize: Self.splitRailChip)
                            VoiceInputChip(model: model, flat: false, chipSize: Self.splitRailChip)
                        }
                    }
                    // Locked while a guide (unified threads, emoji reactions) runs in this thread.
                    followUpComposer
                        .frame(maxWidth: .infinity)
                        .opacity(model.guideLocksInput ? 0.4 : 1)
                        .allowsHitTesting(!model.guideLocksInput)

                    if agentFollowUpMetadata != nil
                        || (!threadLoops.isEmpty && model.conversation.hasLoopRound) {
                        GlassIconButton(systemName: "command",
                                        help: L("agent.detail"),
                                        size: Self.splitRailChip,
                                        glyphSize: Self.splitRailChip * (11.5 / 30),
                                        showsTooltip: false) {
                            model.isResultMetadataMenuOpen.toggle()
                        }
                        .modifier(MenuCardWindow(
                            open: model.isResultMetadataMenuOpen && ownsSharedMenus,
                            upperLeading: true,
                            onDismiss: { _ in model.isResultMetadataMenuOpen = false },
                            card: {
                                AnyView(AgentRunMetadataMenu(
                                    engine: agentFollowUpRunCaption?
                                        .components(separatedBy: " · ").first,
                                    folderPath: model.currentThreadAgentFolder,
                                    completedAt: model.currentThreadCompletedAt,
                                    onOpenFolder: {
                                        model.isResultMetadataMenuOpen = false
                                        model.openThreadAgentFolder()
                                    },
                                    loops: threadLoops,
                                    onStopLoop: { loopID in
                                        model.isResultMetadataMenuOpen = false
                                        stopThreadLoop(loopID)
                                    },
                                    onContinueLoop: { loopID in
                                        model.isResultMetadataMenuOpen = false
                                        continueThreadLoop(loopID)
                                    },
                                    onChangeInterval: { loopID in
                                        model.isResultMetadataMenuOpen = false
                                        liveLoopIntervalTarget = loopID
                                        showLiveLoopIntervalPicker = true
                                    })
                                    .manageMenuCardBackground())
                            }))
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.78),
                   value: agentFollowUpMetadata)
        .animation(.spring(response: 0.3, dampingFraction: 0.86),
                   value: model.activeReplyQuote != nil)
    }

    /// Quick replies show under the last answer, outside an edit.
    private var showsQuickReplies: Bool {
        model.mode == .result && !model.agentComposeActive
            && !model.followUpQuickReplies.isEmpty
            && model.activeEditOriginal == nil && !license.locked && !model.guideLocksInput
    }

    /// The agent report's old footer metadata, consolidated into the command chip
    /// beside the follow-up field. The model comes from the persisted agent answer;
    /// the timestamp is the saved run's completion time, rendered in full in the
    /// hover card instead of taking a second line under the report.
    private var agentFollowUpMetadata: String? {
        guard model.threadIsAgentRun else { return nil }

        var parts: [String] = []
        if let caption = agentFollowUpRunCaption {
            parts.append(caption)
        }
        if let completedAt = model.currentThreadCompletedAt {
            parts.append(L("result.completedAt",
                           completedAt.formatted(date: .abbreviated,
                                                 time: .shortened)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The persisted agent footer is "Engine · folder". The menu renders those
    /// as separate rows, so keep the original caption available as structured
    /// input instead of trying to peel it back out of the localized completion
    /// string appended by `agentFollowUpMetadata`.
    private var agentFollowUpRunCaption: String? {
        guard let report = model.turns.last(where: {
            $0.role == "assistant" && $0.isAgent
        }) else { return nil }
        return AssistantTurnView.footerModelCaption(
            answerModel: report.answerModel,
            regenModel: report.regenModel)
    }

    private var followUpComposer: some View {
        // The shared box (`ComposerBox`) — one implementation for the panel's
        // chat line, the panel's agent page, and the torn-off windows of both.
        // The two things only this surface has ride in as parameters: the
        // destination's colour washed over the box while it holds text, and the
        // rim pulse when that destination flips.
        ComposerBox(
            text: $model.text,
            focusTrigger: focused,
            focused: focused,
            // Keyed on the intent *category* so a recurrence-suffix edit
            // doesn't pulse.
            pulse: AnyHashable(model.effectiveSubmitPanel),
            pulseTint: model.submitInk,
            slotFloor: Self.splitRailChip - 12,
            editable: !license.locked,
            // Route by intent, same as the idle prompt — a follow-up line like
            // "remind me to ping Alex tomorrow at 9am" files to Reminders
            // instead of being asked to the AI. A plain question still resolves
            // to `.chat` → `submit()`, which continues the existing thread
            // (firstTurn = turns.isEmpty), so the common path is unchanged.
            onSubmit: { model.submitFromPrompt() },
            onPasteImage: { model.handleComposePasteImage() },
            onBack: {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.newChat()
                }
            },
            // Tab cycles where Enter sends this line (Ask → Note → Remind →…)
            // when the classifier guessed wrong — the correction escape hatch,
            // matching the idle prompt. Empty-field Tab is still swallowed so
            // focus never wanders out of the field.
            onTab: {
                guard let event = NSApp.currentEvent,
                      ReservedAppShortcut.cycleIntent.matches(event) else {
                    return false
                }
                if model.hasText { model.toggleSubmitPanel() }
                return true
            },
            header: {
                VStack(alignment: .leading, spacing: 0) {
                    if let quote = model.activeReplyQuote {
                        SelectionContextChip(selection: quote, isReply: true, embedded: true) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { model.cancelReply() }
                        }
                        .padding(.horizontal, 6)
                        .padding(.top, 6)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    if !model.askComposeImages.isEmpty {
                        ComposeImagesAttachedLine(images: model.askComposeImages) {
                            model.removeAskComposeImage(at: $0)
                        }
                        .padding(.leading, 13)
                        .padding(.trailing, 10)
                        .padding(.top, model.activeReplyQuote == nil ? 9 : 6)
                        .padding(.bottom, 2)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            },
            placeholder: {
                if license.locked {
                    lockedPromptCue(fontSize: NotchBody.followUpFontSize)
                } else {
                    followUpPlaceholderLabel
                }
            },
            // Send appears the moment the user starts typing a follow-up (even
            // while a reply is thinking/streaming — sending then queues or steers
            // the line). Esc stops the reply (`ContentView`'s key handler).
            trailing: {
                if license.locked {
                    EmptyView()
                } else if followUpHasDraft {
                    SendButton(compact: true) { model.submitFromPrompt() }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            })
        .animation(.spring(response: 0.3, dampingFraction: 0.78),
                   value: model.isStreaming)
        .animation(.spring(response: 0.3, dampingFraction: 0.78),
                   value: threadLoopActive)
        .animation(.spring(response: 0.3, dampingFraction: 0.86),
                   value: model.activeReplyQuote != nil)
    }

    /// The follow-up field's placeholder, drawn as a SwiftUI label in the slot the
    /// native placeholder would occupy (same font, colour and inset). SwiftUI
    /// ownership (rather than the box's own placeholder) is what lets it hide the
    /// instant the field shows anything — including still-composing pinyin, which a
    /// native placeholder wouldn't yield to.
    private var followUpPlaceholderLabel: some View {
        // On an agent thread the placeholder says who actually answers. With the
        // run's CLI session still on record (and its engine installed), Enter
        // resumes THAT session — the agent continues the work (`submit()` routes
        // it via `continueAgentThread`); while a round is still in flight the
        // line queues for the next one, and the placeholder says so. Only when
        // the session is gone does the question fall through to the chat model,
        // with the report as context.
        Group {
            if voiceInput.isRecording {
                Text(L("voice.listening"))
            } else if let engine = model.agentThreadContinuation {
                Text(model.agentThreadTaskRunning
                    ? L("result.followUp.agentQueue", engine.displayName)
                    : L("result.followUp.agentContinue", engine.displayName))
            } else if loopThreadOnScreen, let next = headlineLoop?.nextRoundAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(L("loop.waiting",
                           LoopInterval.countdown(next.timeIntervalSince(context.date))))
                }
            } else if loopThreadOnScreen {
                Text(L("loop.followUp"))
            } else if !model.threadIsAgentRun, let suggestion = model.followUpSuggestion {
                Text(suggestion)
            } else {
                Text(L(model.threadIsAgentRun ? "result.followUp.agent" : model.followUpPlaceholderKey))
            }
        }
    }

}

/// The command chip beside an agent thread's follow-up field opens this compact
/// metadata menu. The old version flattened all three values into one long hover
/// tooltip; rows make them scannable, and the folder row earns the menu treatment
/// by opening the working directory directly.
struct AgentRunMetadataMenu: View {
    let engine: String?
    let folderPath: String?
    let completedAt: Date?
    let onOpenFolder: () -> Void
    /// The thread's loops, each with its schedule: interval and round count,
    /// when the next round runs, and — while it is still going — the row that
    /// stops it. A thread can hold several; each is then headed by its prompt.
    var loops: [LoopMenuInfo] = []
    var onStopLoop: ((UUID) -> Void)? = nil
    /// Restarts a stopped loop.
    var onContinueLoop: ((UUID) -> Void)? = nil
    /// Opens the interval card. Live loops only — compose already has its chip.
    var onChangeInterval: ((UUID) -> Void)? = nil

    private var folderName: String? {
        guard let folderPath, !folderPath.isEmpty else { return nil }
        return URL(fileURLWithPath: folderPath).lastPathComponent
    }

    private var completed: String? {
        guard let completedAt else { return nil }
        return L("result.completedAt",
                 completedAt.formatted(date: .abbreviated, time: .shortened))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ManageMenuMetrics.rowSpacing) {
            if let engine, !engine.isEmpty {
                ResultMetadataRow(icon: PhosphorIcons.terminal, title: engine)
            }
            if let folderName {
                ResultMetadataRow(icon: PhosphorIcons.folder, title: folderName,
                                  hoverSymbol: "arrow.up.right",
                                  hint: L("agent.openFolder"),
                                  action: onOpenFolder)
            }
            if let completed {
                ResultMetadataRow(icon: PhosphorIcons.clock, title: completed)
            }
            ForEach(loops) { loop in
                loopRows(loop)
            }
        }
        .padding(ManageMenuMetrics.cardPadding)
        // Keep the card compact; long engine/folder/date values scroll inside
        // their row instead of making the whole menu sprawl across the answer.
        .frame(width: 220, alignment: .leading)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func loopRows(_ loop: LoopMenuInfo) -> some View {
        if loops.count > 1 {
            ResultMetadataRow(icon: PhosphorIcons.scrollText, title: loop.prompt)
                .padding(.top, loop.id == loops.first?.id ? 0 : 6)
        }
        ResultMetadataRow(icon: PhosphorIcons.loop,
                          title: L("loop.every", LoopInterval.short(loop.intervalMinutes))
                              + " · " + L("loop.round", loop.rounds),
                          hoverSymbol: (loop.active && onChangeInterval != nil)
                            ? "chevron.right" : nil,
                          hint: loop.active ? L("loop.change") : nil,
                          action: loop.active ? onChangeInterval.map { f in { f(loop.id) } } : nil)
        if loop.active, let next = loop.nextRoundAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ResultMetadataRow(
                    icon: PhosphorIcons.clock,
                    title: L("loop.waiting",
                             LoopInterval.countdown(next.timeIntervalSince(context.date))))
            }
        }
        if loop.active, let onStopLoop {
            ResultMetadataRow(icon: PhosphorIcons.circleStop, title: L("loop.stop"),
                              hint: L("loop.stop"),
                              action: { onStopLoop(loop.id) })
        }
        if !loop.active, let reason = loop.endReason {
            ResultMetadataRow(icon: PhosphorIcons.circleStop, title: loop.endText ?? reason.cardText)
        }
        if !loop.active, let onContinueLoop {
            ResultMetadataRow(icon: PhosphorIcons.play, title: L("loop.continue"),
                              hint: L("loop.continue"),
                              action: { onContinueLoop(loop.id) })
        }
    }
}

/// One informational row in the agent metadata menu. Only the folder is a
/// button; engine and completion remain calm labels rather than fake actions.
struct ResultMetadataRow: View {
    let icon: PhosphorIcons.Mark
    let title: String
    var hoverSymbol: String? = nil
    var hint: String? = nil
    var action: (() -> Void)? = nil

    @State private var hovering = false

    private var face: some View {
        HStack(spacing: ManageMenuMetrics.rowContentSpacing) {
            PhosphorIcon(mark: icon)
                .foregroundStyle(Tokens.text3)
                .frame(width: 13)
            HoverMarqueeText(
                text: title,
                color: Tokens.text2,
                hovering: hovering)
            if let hoverSymbol {
                Spacer(minLength: 4)
                // Same glyph, size and ink as `MenuCardRow`'s hover arrow; held in
                // the layout at rest so hovering does not shift the title.
                Image(icon: hoverSymbol)
                    .sfFont(ManageMenuMetrics.accessoryFontSize + 1, weight: .medium)
                    .foregroundStyle(Tokens.text2)
                    .opacity(hovering ? 1 : 0)
            }
        }
        .padding(.horizontal, ManageMenuMetrics.rowHorizontalPadding)
        .padding(.vertical, ManageMenuMetrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    var body: some View {
        if let action {
            Button(action: action) { face }
                .buttonStyle(ManageMenuRowStyle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
                .accessibilityLabel(title)
                .accessibilityHint(hint ?? "")
        } else {
            face
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
                .accessibilityElement(children: .combine)
        }
    }
}

/// A single-line menu value that stays still when it fits and gently travels
/// end-to-end while hovered when it does not. The previous `ScrollView` only
/// enabled trackpad scrolling; this makes the overflow behavior discoverable at
/// the exact moment the pointer asks to read the clipped value.
private struct HoverMarqueeText: View {
    let text: String
    let color: Color
    let hovering: Bool

    @State private var offset: CGFloat = 0

    private var textWidth: CGFloat {
        ceil(NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: ManageMenuMetrics.fontSize,
                                         weight: .medium)
            ]
        ).size().width) + 1
    }

    var body: some View {
        GeometryReader { proxy in
            Text(text)
                .sfFont(ManageMenuMetrics.fontSize, weight: .medium)
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .leading)
                .onChange(of: hovering) { _, _ in
                    updateOffset(viewport: proxy.size.width)
                }
                .onChange(of: proxy.size.width) { _, width in
                    updateOffset(viewport: width)
                }
                .onChange(of: text) { _, _ in
                    updateOffset(viewport: proxy.size.width)
                }
        }
        .frame(height: ManageMenuMetrics.rowTextHeight)
        .clipped()
        .accessibilityLabel(text)
    }

    private func updateOffset(viewport: CGFloat) {
        let overflow = max(0, textWidth - viewport)
        guard hovering, overflow > 1 else {
            withAnimation(.easeOut(duration: Tokens.hoverFade)) { offset = 0 }
            return
        }
        // About 28pt/sec: calm enough to read dates and paths, but a full pass of
        // an ordinary overflow still completes within a couple of seconds. One
        // pass only — it parks on the tail end and stays there while the pointer
        // remains, instead of sliding back over text already being read. Leaving
        // the row eases it home.
        let duration = max(0.9, Double(overflow / 28))
        offset = 0
        withAnimation(.linear(duration: duration)) {
            offset = -overflow
        }
    }
}

/// History row highlight — a *hint* of glass, not a slab of it. The earlier
/// `.ultraThinMaterial` plate rendered at full strength and turned the whole row
/// into a bright frosted block that upstaged the text. Here the same idea is kept
/// but dialled right down: a barely-there white wash to say "this row", with a thin
/// material laid over it at very low opacity so a touch of real glass refraction
/// shows through — present enough to feel like the panel's own material, faint
/// enough that the text stays the hero. Keyboard selection (↑/↓) reads a little
/// firmer than a passing hover; a hovered-selected row firmer still.
struct HistoryRowStyle: ButtonStyle {
    var selected: Bool = false
    /// Fully-rounded wash instead of the 10pt rounded rectangle. For a short,
    /// single-line row in a narrow column, where a capsule matches the panel's
    /// other small controls better than a squarish plate.
    var capsule: Bool = false
    /// Custom corner radius override for taller two-line rows (e.g. `SubThreadList`).
    var cornerRadius: CGFloat? = nil
    @State private var hovering = false

    /// One shape either way — a radius past half the row's height clamps to a
    /// capsule, so the capsule case needs no second, type-erased shape.
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: capsule ? 100 : (cornerRadius ?? Tokens.Radius.control), style: .continuous)
    }

    func makeBody(configuration: Configuration) -> some View {
        // 0 → nothing, up to 1 → most present. Even "most" is gentle.
        let presence: Double = selected ? (hovering ? 1.0 : 0.72) : (hovering ? 0.5 : 0)
        return configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .background(
                // Painted translucent wash rather than `.fill(.thinMaterial)`:
                // every row sits inside a `.scrollEdgeFade`-masked ScrollView over
                // the panel's own Liquid Glass, and mounting a live material layer
                // per row stalls WindowServer compositing on scroll.
                shape.fill(Tokens.ink.opacity(0.08 * presence))
            )
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? Tokens.platePressScale : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.rowFade), value: selected)
            .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
            .animation(Tokens.platePressSpring, value: configuration.isPressed)
    }
}

/// A row of the ⋯ manage menu: `MenuHighlight` under the pointer, as in
/// every other menu.
struct ManageMenuRowStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        return configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .background { if hovering { MenuHighlight() } }
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? Tokens.platePressScale : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
            .animation(Tokens.platePressSpring, value: configuration.isPressed)
    }
}

/// The ONE colour a source wears wherever it shows a face — the Recent filter
/// chips, the collapsed active-filter tag, the capture rows' "open in Notes /
/// Reminders" pill, and every one of the archive window's chips, rows and
/// bubbles. Note the Notes amber, Remind the Reminders orange, Ask a cool blue,
/// Agent the violet; the values themselves live in `Tokens`, beside the matching
/// `Panel.intentTint` the composer reads, so the input's colour story and the
/// history's are literally the same table. Keep it the single copy, so a source
/// can't read amber in the notch and yellow in the archive window.
extension NotchModel.HistoryItem.Source {
    var tint: Color {
        switch self {
        case .ask:      return Tokens.askTint
        case .note:     return Tokens.noteTint
        case .reminder: return Tokens.reminderTint
        case .agent:    return Tokens.agentTint
        }
    }
}

/// Recent-row VoiceOver wiring, split by kind. An Ask row combines its children
/// into one element that reopens the thread. A capture row stays a *container*
/// so its separate trailing jump button remains an independently-focusable
/// control — folding it in (`.combine`) would hide the one control that jumps.
private struct RecentRowAccessibility: ViewModifier {
    let item: NotchModel.HistoryItem
    func body(content: Content) -> some View {
        if item.source.isThread {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel(item.displayTitle)
                .accessibilityHint(L("recent.hint.ask"))
        } else {
            content
                .accessibilityElement(children: .contain)
                .accessibilityLabel(item.displayTitle)
        }
    }
}

/// What the input is wearing right now. `Panel` has no agent case on purpose —
/// the agent isn't a classifier destination, it's an armed mode — so an active
/// agent compose would otherwise fall back to Ask's blue while its chips and
/// Recent rows wear violet. These two resolve that: agent compose paints the
/// input the agent violet, everything else its destination's colour.
fileprivate extension NotchModel {
    /// The luminous face — for the rim pulse and other ink on the dark glass.
    var submitInk: Color {
        submitGoesToAgent ? Tokens.agentInk : effectiveSubmitPanel.intentInk
    }
}

/// The destination colour of an intent — the SAME palette everywhere a
/// destination shows its face: Ask a cool blue, Capture the amber sitting
/// halfway between the Notes yellow and the Reminders orange (its two leaves
/// route to both, so the mode wears neither). Read by the destination pill
/// under the prompt, the follow-up field's background wash, and the
/// intent-change rim pulse, so the
/// input's colour story always matches the filter chips and capture chips.
extension NotchModel.Panel {
    /// Saturated body colour — right for low-opacity WASHES over the dark glass
    /// (the follow-up box's background lean), where saturation survives dilution.
    var intentTint: Color {
        switch self {
        case .chat:              return Tokens.askTint
        case .note, .reminder:   return Tokens.captureTint
        }
    }

    /// The same hue lifted toward white — for TEXT and glows on the dark glass.
    /// A fully saturated colour used as ink sinks into the dark background (blue
    /// especially reads as a murky shadow); these luminous pastels read as
    /// coloured *light* instead, keeping the hue legible and the ghost elegant.
    var intentInk: Color {
        switch self {
        case .chat:              return Tokens.askInk
        case .note, .reminder:   return Tokens.captureInk
        }
    }

    /// The LEAF face, for surfaces that name one destination outright rather
    /// than the merged Capture mode — today the resting notch's copy-sense hint,
    /// which says "Note" or "Set Reminder", never "Capture". Same rule the
    /// Recent chips follow (`HistoryItem.Source.tint`): a named leaf wears its
    /// own colour, the mode wears the amber between them.
    var leafInk: Color {
        switch self {
        case .chat:     return Tokens.askInk
        case .note:     return Tokens.noteInk
        case .reminder: return Tokens.reminderInk
        }
    }
}

/// What colour the resting notch wears while it is offering a copied line: the
/// destination's own leaf face, carried through the write so the hint, the
/// verdict and the rim around them stay one colour from offer to saved. A
/// failure names no destination, so it has none and stays plain ink.
extension NotchModel.ClipboardSense {
    var destinationInk: Color? {
        switch self {
        case .hinting(let panel), .saving(let panel), .saved(let panel):
            return panel.leafInk
        case .idle, .failed, .done:
            return nil
        }
    }
}

/// A glass pill carrying an icon and a word, used for the two actions parked at the
/// bottom of the recent list. Same Liquid Glass language as `GlassTextButton` — it
/// brightens on hover and gives under a press — with a `destructive` face that reads
/// soft red so Clear can never be mistaken for the archive link beside it.
private struct HistoryFooterButton: View {
    var icon: String
    var title: String
    /// Glyph-only, for the split experiment's narrow master column: the pair has
    /// to stay one row there, and "See all history" spelled out is wider than the
    /// whole column. The label survives as the tooltip and the VoiceOver name, and
    /// the bare glyph pill is the same species as the manage bar's ⋯ chip.
    var compact: Bool = false
    var action: () -> Void

    @State private var hovering = false

    /// Both footer pills read the same weight, so the pair reads as one row. The
    /// destructive step is carried by the confirmation card, not by a brighter label.
    private var tint: Color {
        hovering ? Tokens.text2 : Tokens.text4
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(icon: icon)
                    .sfFont(compact ? 11 : 10, weight: .medium)
                if !compact {
                    Text(title)
                        .sfFont(Tokens.TypeSize.meta, weight: .medium)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, compact ? 9 : 10)
            .padding(.vertical, 6)
            .glassCapsule(in: Capsule(style: .continuous), brighter: hovering)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .notchTooltip(title, shows: compact)
        .accessibilityLabel(title)
    }
}

/// The one place a history source maps to its filter-chip face: the label key
/// and the source's app colour (Notes amber, Reminders orange, Ask a cool blue,
/// Agent a violet).
/// Shared by the manage menu's chips and the collapsed active-filter chip so the
/// two can never drift apart.
extension NotchModel.HistoryItem.Source {
    fileprivate var filterTitle: String {
        switch self {
        case .note:     return L("recent.filter.note")
        case .reminder: return L("recent.filter.remind")
        case .ask:      return L("recent.filter.ask")
        case .agent:    return L("recent.filter.agent")
        }
    }
}

/// The collapsed-state reminder that a source filter is narrowing the list: a
/// small tinted capsule beside the ⋯ naming the filter, with an × — tap anywhere
/// on it to clear the filter and show everything again. Brightens on hover like
/// every other glass chip.
private struct ActiveFilterChip: View {
    @ObservedObject var model: NotchModel
    var source: NotchModel.HistoryItem.Source

    @State private var hovering = false

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                model.historySourceFilter = nil
            }
        } label: {
            HStack(spacing: 5) {
                Text(source.filterTitle)
                    .sfFont(Tokens.TypeSize.meta, weight: .medium)
                    .foregroundStyle(hovering ? Tokens.text1 : Tokens.text2)
                Image(icon: "xmark")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    .foregroundStyle(hovering ? Tokens.text2 : Tokens.text4)
            }
            .padding(.horizontal, 12)
            // Match the ⋯ chip beside it exactly, so the pair reads as one bar of
            // same-height controls.
            .frame(height: Tokens.Control.rail)
            .glassCapsule(in: Capsule(style: .continuous), brighter: hovering, tint: source.tint)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// "Using selected text from Safari": the selection the panel came in with,
/// stated above the input, with an × to drop it.
///
/// Why it is a statement rather than silent plumbing: the text was picked up
/// without anyone asking for it, out of a window the user may not even be
/// looking at any more — so the panel has to say what it is about to send, and
/// hand back a way to say no. Modelled on `ActiveFilterChip`, the other "this
/// context is in effect, here is how to end it" chip, sized down to the footnote
/// scale of the compact composer's badge since this one sits over the input
/// instead of in a row of buttons. Only the × is a control: dropping the
/// selection can't be undone without going back and highlighting it again, so a
/// stray click anywhere on the chip must not do it.
struct SelectionContextChip: View {
    var source: String?
    var selection: String
    /// The reply chip: the quoted message stands in for the source line, under
    /// the reply glyph.
    var isReply: Bool = false
    /// A dropped file's chip: its own glyph, and its name in place of the
    /// source line.
    var icon: String? = nil
    var label: String? = nil
    /// Drawn inside `ComposerBox` above the prompt line: full-width concentric
    /// inner strip instead of a floating glass capsule.
    var embedded: Bool = false
    var drop: () -> Void

    @State private var hovering = false
    @State private var hoveringDrop = false

    var body: some View {
        HStack(spacing: 5) {
            if isReply && icon == nil {
                Capsule(style: .continuous)
                    .fill(Tokens.text4)
                    .frame(width: 2, height: 12)
                    .padding(.trailing, 1)
            } else {
                Image(icon: icon ?? "text.quote")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    .foregroundStyle(Tokens.text4)
            }
            Text(label ?? (isReply ? (replyPreview.isEmpty ? L("message.reply.quoted", wordCount) : replyPreview)
                 : source.map { L("selection.context.from", $0) } ?? L("selection.context")))
                .sfFont(Tokens.TypeSize.meta, weight: .medium)
                .foregroundStyle(hovering && !isReply ? Tokens.text2 : Tokens.text3)
                .lineLimit(1)
                .truncationMode(.tail)
            if embedded {
                Spacer(minLength: 6)
            }
            Button(action: drop) {
                Image(icon: "xmark")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    .foregroundStyle(hoveringDrop ? Tokens.text1 : Tokens.text4)
                    .frame(width: 14, height: 14)
                    .background(Circle().fill(.white.opacity(hoveringDrop ? 0.14 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(GlassPressStyle())
            .onHover { hoveringDrop = $0 }
            .accessibilityLabel(label.map { L("file.drop.remove", $0) }
                                ?? L(isReply ? "message.reply.cancel" : "selection.context.drop"))
        }
        .padding(.leading, embedded ? 7 : 10)
        .padding(.trailing, 5)
        .frame(height: embedded ? 26 : 24)
        .modifier(SelectionContextChipSurface(embedded: embedded, hovering: hovering && !isReply))
        .onHover { inside in
            hovering = inside
            if !inside { hoveringDrop = false }
        }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .animation(.easeOut(duration: Tokens.hoverFade), value: hoveringDrop)
    }

    private var replyPreview: String {
        selection
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private var wordCount: Int {
        var n = 0
        selection.enumerateSubstrings(in: selection.startIndex..., options: .byWords) { _, _, _, _ in n += 1 }
        return max(n, 1)
    }

    /// One line of the selection for the tooltip — enough to recognise it by,
    /// never a wall of text hanging off the pointer.
    private var preview: String {
        let flat = selection
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return flat.count > 140 ? String(flat.prefix(140)) + "…" : flat
    }
}

private struct SelectionContextChipSurface: ViewModifier {
    var embedded: Bool
    var hovering: Bool

    func body(content: Content) -> some View {
        if embedded {
            let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
            content
                .background(shape.fill(Tokens.ink.opacity(0.07)))
                .contentShape(shape)
        } else {
            let shape = Capsule(style: .continuous)
            content
                .glassCapsule(in: shape, brighter: hovering)
                .contentShape(shape)
        }
    }
}


/// The copies after one round of the main thread, under that round: what
/// the copy thread did with them ("Auto saved 1 memory").
/// Plain grey text like the "Based on what you copied" caption; opens the
/// Thread tab.
private struct CopyMarkLine: View {
    let mark: NotchModel.CopyMark
    /// The page it opens is showing: drawn as hovered.
    let engaged: Bool
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Text(mark.summary)
                    .sfFont(Tokens.TypeSize.meta)
                    .lineLimit(1)
                Image(icon: "chevron.right")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    .offset(x: hovering ? 2 : 0)
            }
            .foregroundStyle(hovering || engaged ? Tokens.text2 : Tokens.text4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 12)   // matches the bubble's horizontal inset
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .animation(.easeOut(duration: Tokens.hoverFade), value: engaged)
        .accessibilityLabel(mark.summary)
    }
}
/// A link line to a background task the round started: `SubThreadLinkLine`,
/// matching `SubThreadList`'s status — "Running" while working, a dotted
/// circle while its loop is active, and a check once done.
struct TaskLinkLine: View {
    @ObservedObject var model: NotchModel
    @ObservedObject private var chatLoops = ChatLoopManager.shared
    let target: UUID
    let title: String
    var inBubble: Bool = false

    var body: some View {
        let running = model.isTaskRunning(target)
        let active = running || chatLoops.hasActiveLoop(onThread: target)
        let incomplete = !active && model.isTaskIncomplete(target)
        VStack(alignment: .leading, spacing: 6) {
            SubThreadLinkLine(title: title, running: running, active: active, incomplete: incomplete,
                              inBubble: inBubble) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                    _ = model.openSubThread(target)
                }
            }
            // A task asking the user (an app to control, a key that may
            // send) asks here, in the main thread, not in its own thread.
            if let question = model.taskPendingQuestion(target) {
                UserQuestionCard(question: question) { option in
                    model.chooseUserOption(option, questionID: question.id)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.taskPendingQuestion(target))
    }
}

/// Where a round was filed in a sub-thread: a soft curved branch connector,
/// thread icon, title, and status mark. Opens the sub-thread drawer.
struct SubThreadLinkLine: View {
    /// The sub-thread's title, optionally followed by a newline and subtitle.
    let title: String
    var running: Bool = false
    var active: Bool = false
    var incomplete: Bool = false
    var inBubble: Bool = false
    let open: () -> Void
    @Environment(\.chatBubbleGlass) private var onDesktop
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    private var ink: Color {
        onDesktop && colorScheme == .dark ? Color(white: 0.16) : Tokens.ink
    }

    var body: some View {
        let parts = title.split(separator: "\n", maxSplits: 1).map(String.init)
        let text1 = ink.opacity(0.96)
        let text2 = ink.opacity(0.74)
        let text3 = ink.opacity(0.55)
        let text4 = ink.opacity(0.40)

        Button(action: open) {
            HStack(alignment: .center, spacing: 8) {
                Path { path in
                    path.move(to: CGPoint(x: 1, y: 0))
                    path.addQuadCurve(to: CGPoint(x: 11, y: 10), control: CGPoint(x: 1, y: 10))
                }
                .stroke(hovering ? text3.opacity(0.75) : text4.opacity(0.55),
                        style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                .frame(width: 11, height: 10)
                .offset(y: -3)

                HStack(spacing: 6) {
                    Text(parts.first ?? title)
                        .sfFont(Tokens.TypeSize.label, weight: .regular)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if parts.count > 1 {
                        Text(parts[1])
                            .sfFont(Tokens.TypeSize.meta)
                            .foregroundStyle(text4)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if running {
                        // The mark's working pose stands in for the "Running" tag.
                        ThinkingOrb(state: .working, size: 16)
                            .accessibilityLabel(L("task.running"))
                    } else {
                        Text(L(active ? "subThread.status.scheduled"
                               : incomplete ? "subThread.status.stopped"
                               : "subThread.status.done"))
                            .sfFont(Tokens.TypeSize.meta)
                            .foregroundStyle(hovering ? text3 : text4)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .foregroundStyle(hovering ? text1 : text3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .padding(.leading, inBubble ? 0 : 16)
        .padding(.vertical, inBubble ? 1 : 2)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(title)
    }
}

/// The copy mark under the newest turn during a pull: its slot grows from
/// nothing at progress 0 (the peek has no mark) to its full height at 1 (the
/// result page draws it), fading in as it grows. Reads the progress itself,
/// so a pull frame re-runs this view alone.
private struct RevealCopyMarkTail: View {
    @ObservedObject var live: ThreadPullLive
    let mark: NotchModel.CopyMark
    let measured: (CGFloat) -> Void

    var body: some View {
        let p = min(max(live.progress, 0), 1)
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 16)   // the thread stack's spacing
            CopyMarkLine(mark: mark, engaged: false) {}
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured($0) }
        .opacity(p)
        .modifier(RevealTailHeight(progress: p))
    }
}

/// Clips the tail to `progress` of its height, top-aligned.
private struct RevealTailHeight: ViewModifier {
    let progress: CGFloat
    @State private var full: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { full = $0 }
            .frame(height: full > 0 ? full * progress : 0, alignment: .top)
            .clipped()
    }
}

/// The ⌘F query on one turn, for its text to highlight — nil unless the turn
/// matches, so a new query redraws the matching turns only.
struct ThreadSearchMark: ViewModifier {
    @ObservedObject var search: ThreadSearchState
    let turnID: UUID

    func body(content: Content) -> some View {
        content.environment(\.threadSearchHighlight,
                            search.matchSet.contains(turnID) ? search.query : nil)
    }
}

/// The ⌘F bar over a conversation: the query, where the current match is in
/// the count, steps up and down, and ×. The selection chip's glass capsule.
struct ThreadSearchBar: View {
    @ObservedObject var search: ThreadSearchState
    @ObservedObject var position: ThreadSearchState.Position
    let close: () -> Void
    @State private var text = ""
    /// Raised once the bar is in the window. An AppKit field: the prompt is
    /// an `NSTextView`, and SwiftUI's `@FocusState` cannot take first
    /// responder from it, so ⌘F left the caret in the prompt.
    @State private var focused = false

    var body: some View {
        let matches = search.matches
        HStack(spacing: 6) {
            Image(icon: "magnifyingglass")
                .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                .foregroundStyle(Tokens.text4)
            HistorySearchField(text: $text,
                               placeholder: L("threadSearch.placeholder"),
                               fontSize: Tokens.TypeSize.meta,
                               focusTrigger: focused,
                               onSubmit: { search.step(1) })
            .frame(width: 150, height: 16)
            .onChange(of: text) { _, text in search.type(text) }
            if !search.query.isEmpty {
                Text(matches.isEmpty ? "0/0" : "\(position.current + 1)/\(matches.count)")
                    .sfFont(Tokens.TypeSize.meta, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(Tokens.text3)
            }
            ForEach([("chevron.up", -1), ("chevron.down", 1)], id: \.0) { icon, step in
                Button { search.step(step) } label: {
                    Image(icon: icon)
                        .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                        .foregroundStyle(matches.isEmpty ? Tokens.text4 : Tokens.text2)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(GlassPressStyle())
                .disabled(matches.isEmpty)
            }
            Button {
                withAnimation(.easeOut(duration: Tokens.hoverFade)) { close() }
            } label: {
                Image(icon: "xmark")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    .foregroundStyle(Tokens.text4)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(GlassPressStyle())
            .accessibilityLabel(L("threadSearch.close"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 26)
        .glassCapsule(in: Capsule(style: .continuous), brighter: true)
        .onAppear {
            // After SwiftUI has put the field in the window, like the Recent filter.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focused = true }
        }
    }
}

/// The directional slide-in applied to the idle prompt while ↑/↓ recall swaps a
/// past question in. `offset` is the live vertical displacement (driven from a
/// spring back to 0); opacity is derived from it so the text fades up as it
/// settles — full at rest, dipping to ~0.4 at the 7pt extreme. A no-op when
/// `active` is false (the follow-up field), so it never touches that path.
private struct RecallSlide: ViewModifier {
    var offset: CGFloat
    var active: Bool
    func body(content: Content) -> some View {
        content
            .offset(y: active ? offset : 0)
            .opacity(active ? 1 - min(abs(offset) / 7, 1) * 0.6 : 1)
    }
}

/// A Recent row whose answer is still streaming: Notchi's mark, small and
/// quiet, in the trailing slot where the timestamp lands once the answer
/// settles. Sits in the row at `.firstTextBaseline`, so the mark aligns with
/// the title rather than floating.
struct RecentPendingDots: View {
    var body: some View {
        NotchiMark(mood: .waiting, eyeHeight: 5.5, dim: 0.45)
            .accessibilityElement()
            .accessibilityLabel(L("recent.answering"))
    }
}

/// Carries the answer text's intrinsic height up to the body so the scroll area
/// can size itself to the content (capped at the ceiling).
private struct AnswerHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        // Take the latest reported height, NOT max(). There's a single reader (the
        // scroll content's GeometryReader), so this just carries its current height
        // through — which must be able to SHRINK, not only grow. `max` would latch
        // the largest value ever seen, so a short answer replacing a long one would
        // leave a dead band under the text.
        let next = nextValue()
        if next > 0 { value = next }
    }
}

/// Where the agent detail scroll's content ENDS, measured in the scroll's own
/// coordinate space: equal to the viewport height when the page sits at the tail,
/// larger once the reader has scrolled up. That difference is the whole basis of
/// the tail-follow release (`agentDetailFollowsTail`).
/// The clipped result thread's content bottom inside its scroll viewport.
private struct ResultContentBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next != 0 { value = next }
    }
}

private struct AgentDetailContentBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        // Single reader, like `AnswerHeightKey`: carry the current value through
        // so it can fall as well as rise.
        let next = nextValue()
        if next != 0 { value = next }
    }
}

/// Carries the immersive floating header's measured height up to `NotchBody` so the
/// list's top runway and frost band can be sized to whatever the header actually
/// holds — a bare input, or an input topped by a copied-image preview.
private struct ImmersiveHeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        // Single reader; last value wins so the runway can SHRINK back when the
        // preview clears, not just grow (same rationale as `AnswerHeightKey`).
        let next = nextValue()
        if next > 0 { value = next }
    }
}

/// The "Set up your model" row that stands in for the follow-up field on the
/// offline stub. Mirrors the follow-up box's chrome — full capsule, faint fill,
/// hairline border — and brightens on hover / gives slightly on press so it reads
/// as the same kind of affordance, just leading somewhere instead of accepting text.
/// The capsule under a failed Ask: "Open Settings" when there's no key to retry
/// with, "Add credit" when the Notchi balance is empty, else "Try again", which
/// re-runs the question as it was.
struct ErrorActionRow: View {
    enum Action { case retry, openSettings, addCredit, retryNotchi }

    let action: Action
    let primary: () -> Void

    @State private var hovering = false

    /// The home row's chip type and shape (`UnifiedComposeModeControl`).
    private static let fontSize: CGFloat = Tokens.TypeSize.meta
    private static let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

    private var title: String {
        switch action {
        case .retry: return L("error.retry")
        case .retryNotchi: return L("error.retryNotchi")
        case .openSettings: return L("error.openSettings")
        case .addCredit: return L("nono.add")
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: primary) {
                HStack(spacing: 5) {
                    Text(title)
                        .sfFont(Self.fontSize, weight: .regular)
                        .lineLimit(1)
                    // Actions that lead to Settings point out of the thread; a
                    // retry stays in it.
                    Image(icon: action == .retry || action == .retryNotchi ? "chevron.right" : "arrow.up.right")
                        .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                        .foregroundStyle(Tokens.text3)
                }
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text2)
                .padding(.leading, 7)
                .padding(.trailing, 7)
                .frame(height: Tokens.Control.inline)
                .contentShape(Rectangle())
            }
            .buttonStyle(ErrorActionPressStyle())
        }
        .fixedSize(horizontal: true, vertical: false)
        // The home row's chips (the mode word, the model name, ⋯): small type
        // on a flat wash in a 6pt rounded rect, brighter under the cursor.
        .background(Self.shape.fill(Color.white.opacity(hovering ? 0.14 : 0.10)))
        .contentShape(Self.shape)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// Press feedback for `ErrorActionRow`'s label half — the same give as
/// `SetupModelButtonStyle`, minus the surface (the capsule is drawn once around
/// the whole control, so the label must not draw a second one).
private struct ErrorActionPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .scaleEffect(configuration.isPressed ? Tokens.platePressScale : 1)
            .animation(Tokens.platePressSpring, value: configuration.isPressed)
    }
}

struct SetupModelButtonStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        return configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .recessedSurface(in: Capsule(style: .continuous), lit: hovering)
            .scaleEffect(pressed ? Tokens.platePressScale : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
            .animation(Tokens.platePressSpring, value: pressed)
    }
}

/// The idle prompt's trailing controls — the pin and the Recent disclosure. Each is
/// its own round glass chip, in exactly the language of the recent panel's ⋯ entry
/// (`GlassIconButton`): a translucent glass circle that brightens under the cursor.
/// The chip IS the target, no padding around it.
///
/// Engaged state (pinned, or Recent open) reads through the glyph alone — the
/// filled, upright tack and the flipped chevron — never a wash.
///
/// The idle prompt shows no pin *button*: an unpinned panel offers only Recent, and
/// ⌘P/⌘D (ContentView's key handler) is how pinning happens. The tack appears here
/// only once the panel IS pinned — state made visible, and the click that releases it.
struct IdleTrailingCluster: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var pinned: Bool
    var recentOpen: Bool
    /// Recent has nothing to show on a first run — the pill then carries the pin
    /// alone and shrinks to a single round segment.
    var showsRecent: Bool
    /// How many agent runs are live. Non-zero swaps the round chevron for a
    /// "N running ⌄" capsule *while the list is closed* — the live count rides the
    /// disclosure itself instead of a standalone status strip below the prompt.
    /// With Recent open the count is redundant (the runs head the list), so the
    /// chevron comes back plain.
    var runningCount: Int = 0
    /// The chip's diameter. Defaults one step down from the ⋯ chip — in the prompt
    /// row these sit inside the input's chrome, not on the panel's. The manage bar
    /// passes the ⋯'s own 34 so the bar's two corners read as a matched pair.
    var chipSize: CGFloat = Tokens.Control.chip
    /// Lab unified-threads row: the chips drop their glass and draw like the
    /// Chat chip beside them — its 6pt wash at rest and on hover, its height.
    var flat: Bool = false
    /// The pin draws unpinned too (the menu bar chat's composer).
    var alwaysShowsPin: Bool = false
    var togglePin: () -> Void
    var toggleRecent: () -> Void
    /// When set, the Recent chevron becomes a ⋯ chip that expands on hover into
    /// Release notes, History (the Recent toggle) and Settings.
    var openSettings: (() -> Void)? = nil
    var openReleaseNotes: (() -> Void)? = nil
    /// The ⋯ group's clock: opens the conversation history window.
    var openHistory: (() -> Void)? = nil

    /// Nothing to draw when neither segment is live — an empty capsule of glass
    /// would still read as a control. A live run always draws (the "N running"
    /// chip), even before any Recent history exists to disclose. The ⋯ chip
    /// always draws: Settings is always reachable from it.
    var isEmpty: Bool {
        !pinned && !showsRecent && runningCount == 0 && openSettings == nil
    }

    private enum Segment { case pin, recent, more, releaseNotes, settings }

    /// The flat chips' height — the Chat chip's (its 14pt line of 11pt text plus
    /// 3.5pt top and bottom), so both chips share top and bottom edges on the row.
    private static let flatSize: CGFloat = Tokens.Control.inline

    @State private var hovered: Segment? = nil
    @State private var moreExpanded = false
    /// The pointer is somewhere on this row (pin and ⋯ group included).
    @State private var rowHovered = false

    /// Glyph point size, held at the 11.5/30 ratio the 30pt chip was drawn at, so a
    /// bigger chip doesn't end up with a proportionally smaller mark inside it.
    private var glyphSize: CGFloat { flat ? 10 : chipSize * (11.5 / 30) }


    var body: some View {
        HStack(spacing: 6) {
            // The pin has no button at rest — ⌘P/⌘D is the way in. Once pinned it
            // surfaces here as the state's own affordance: it shows the panel is held
            // open, and clicking it lets go.
            if pinned || alwaysShowsPin {
                segment(.pin, action: togglePin,
                        tooltip: pinHelp(pinned: pinned), smoked: true) {
                    PinStateGlyph(pinned: pinned, size: glyphSize, weight: .semibold)
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            // Live runs fold their count into the disclosure — "N running ⌄" — so
            // the resting panel stays at its input while a background agent works;
            // the standalone status strip stays hidden until nothing's running.
            // Once the list IS open the count has served its purpose — the runs are
            // right there at the top of it, with their own status dots — so the
            // capsule collapses back to the plain chevron that closes the list.
            if runningCount > 0 && !recentOpen {
                runningRecentChip
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
            } else if let openSettings, !recentOpen {
                moreGroup(openSettings: openSettings)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
            } else if showsRecent || recentOpen {
                segment(.recent, action: toggleRecent,
                        tooltip: L("recent.recent"), showsTooltip: false) {
                    // A downward chevron reads as "pull the recent list down"; it flips
                    // to point up once the list is open, so the same control says
                    // "close" on the way back.
                    Group {
                        if flat {
                            PhosphorIcon(mark: PhosphorIcons.chevronDown, size: glyphSize + 2)
                        } else {
                            Image(icon: "chevron.down")
                        }
                    }
                    .rotationEffect(.degrees(recentOpen ? 180 : 0))
                    .animation(.spring(response: 0.32, dampingFraction: 0.8), value: recentOpen)
                }
                .transition(.scale(scale: 0.7).combined(with: .opacity))
            }
        }
        // The gap between the pin and the ⋯ group counts as the row.
        .contentShape(Rectangle())
        .onHover { inside in
            rowHovered = inside
            if !inside, moreExpanded {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    moreExpanded = false
                }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: showsRecent)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: pinned)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: runningCount)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: recentOpen)
    }

    /// ⋯ at rest; under the pointer it gives way to Release notes, History and
    /// Settings. The
    /// group expands leftward from the ⋯'s slot, so the pointer that opened it
    /// lands on Settings and stays inside the group.
    private func moreGroup(openSettings: @escaping () -> Void) -> some View {
        let chipTransition = AnyTransition.scale(scale: 0.7, anchor: .trailing)
            .combined(with: .opacity)
        return HStack(spacing: 6) {
            if moreExpanded {
                // The history window holds every conversation, so the clock
                // shows even when this compose mode's Recent list is empty.
                if showsRecent || openHistory != nil {
                    segment(.recent, action: openHistory ?? toggleRecent,
                            tooltip: L("history.window.title"), smoked: true) {
                        PhosphorIcon(mark: PhosphorIcons.clock, size: glyphSize + 2)
                    }
                    .transition(chipTransition)
                }
                if let openReleaseNotes {
                    segment(.releaseNotes, action: openReleaseNotes,
                            tooltip: L("recent.menu.releaseNotes"), smoked: true) {
                        PhosphorIcon(mark: PhosphorIcons.calendarStar, size: glyphSize + 2)
                    }
                    .transition(chipTransition)
                }
                segment(.settings, action: openSettings,
                        tooltip: L("recent.menu.settings"), smoked: true) {
                    PhosphorIcon(mark: PhosphorIcons.settings, size: glyphSize + 2)
                }
                .transition(chipTransition)
            } else {
                segment(.more, action: { moreExpanded = true },
                        tooltip: L("recent.manage"), showsTooltip: false, smoked: true) {
                    Image(icon: "ellipsis")
                }
                .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            // Leaving the group for the pin beside it keeps it open; the row's
            // own hover folds it once the pointer leaves the whole row.
            guard inside || !rowHovered else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                moreExpanded = inside
            }
            // A found update surfaces as the row's update chip beside this group.
            if inside { UpdaterService.shared.check(ifOlderThan: 60) }
        }
    }

    /// The disclosure while runs are live: the same glass, stretched to a capsule
    /// that carries a breathing bead, the "N running" count, and the chevron. Tapping
    /// it drops the Recent list, whose top rows are those very runs (with their
    /// cancel controls) — so the count is a live handle, never a dead badge.
    private var runningRecentChip: some View {
        let hovering = hovered == .recent
        return Button(action: toggleRecent) {
            HStack(spacing: 5) {
                AgentStatusDot(running: true, outcome: nil)
                Text(L("agent.running.count", runningCount))
                    .sfFont(flat ? Tokens.TypeSize.meta : glyphSize, weight: .regular)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(runningCount)))
                    // Roll the digit natively, the way the row clock ticks: the
                    // animation has to ride the Text itself for `numericText` to
                    // fire — on the outer Button it only drives the layout.
                    .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: runningCount)
                Image(icon: "chevron.down")
                    .sfFont(glyphSize - 1.5, weight: .semibold)
                    .rotationEffect(.degrees(recentOpen ? 180 : 0))
                    .animation(.spring(response: 0.32, dampingFraction: 0.8), value: recentOpen)
            }
            .foregroundStyle(hovering ? Tokens.text1 : Tokens.text2)
            .padding(.horizontal, flat ? 7 : 10)
            .frame(height: flat ? Self.flatSize : chipSize)
            .modifier(ClusterChipSurface(flat: flat, hovering: hovering, shape: Capsule(style: .continuous)))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { inside in
            if inside { hovered = .recent }
            else if hovered == .recent { hovered = nil }
        }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovered)
        .animation(.snappy(duration: 0.3), value: runningCount)
    }

    /// One round glass chip — the ⋯ entry's `GlassIconButton` body.
    ///
    /// Engaged (pinned / Recent open) reads through the GLYPH — the filled upright
    /// tack, the flipped chevron — and never through a brighter ink: on the split
    /// rail, where Recent is the layout rather than a toggle, an ink step would
    /// leave the chevron burning beside its neighbour. Every chip on a rail rests
    /// at the same ink.
    private func segment<Glyph: View>(
        _ segment: Segment, action: @escaping () -> Void,
        tooltip: String, showsTooltip: Bool = false, smoked: Bool = false,
        @ViewBuilder glyph: () -> Glyph
    ) -> some View {
        let hovering = hovered == segment
        return Button(action: action) {
            glyph()
                .sfFont(glyphSize, weight: .semibold)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                .frame(width: flat ? Self.flatSize : chipSize,
                       height: flat ? Self.flatSize : chipSize)
                .modifier(ClusterChipSurface(flat: flat, hovering: hovering, shape: Circle(), smoked: smoked))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { inside in
            if inside { hovered = segment }
            else if hovered == segment { hovered = nil }
        }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovered)
        .notchTooltip(tooltip, shows: showsTooltip)
        .accessibilityLabel(tooltip)
    }
}

/// The + chip's card: the Ask model menu's rows, width and padding.
struct AttachMenuCard: View {
    let filesTitle: String
    let onScreenshot: () -> Void
    let onFiles: () -> Void
    let onFolder: () -> Void

    @State private var hovered: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
            row(0, title: L("attach.screenshot"), symbol: "camera.viewfinder", action: onScreenshot)
            row(1, title: filesTitle, symbol: "paperclip", action: onFiles)
            row(2, title: L("attach.folder"), symbol: "folder", action: onFolder)
        }
        .padding(MenuCard.cardPad)
        .frame(width: MenuCard.pickerCardWidth, alignment: .leading)
    }

    private func row(_ index: Int, title: String, symbol: String,
                     action: @escaping () -> Void) -> some View {
        MenuCardRow(title: title, symbol: symbol,
                    fontSize: MenuCard.pickerFontSize,
                    height: MenuCard.pickerRowHeight,
                    horizontalPadding: MenuCard.pickerRowPad,
                    selected: hovered == index,
                    onHoverIn: { hovered = index },
                    action: action)
    }
}

/// The prompt's + chip: the pin and ⋯ chips' face, on the bottom row's left.
struct AttachPlusChip: View {
    var flat: Bool
    var action: () -> Void
    var chipSize: CGFloat = Tokens.Control.chip

    var body: some View {
        ComposerRoundChip(mark: PhosphorIcons.plus, flat: flat, chipSize: chipSize, action: action)
            .accessibilityLabel(L("attach.add"))
    }
}

/// The composer's round glass chip: the + left of the field and the send
/// arrow inside it. Glass circle, brighter on hover, glyph from text3 to
/// text1; no press scale (the + menu card hangs off this frame).
struct ComposerRoundChip: View {
    var mark: PhosphorIcons.Mark
    var flat: Bool = false
    var chipSize: CGFloat = Tokens.Control.chip
    var action: () -> Void

    @State private var hovering = false

    private var size: CGFloat { flat ? Tokens.Control.inline : chipSize }
    private var glyphSize: CGFloat { flat ? 10 : chipSize * (11.5 / 30) }

    var body: some View {
        Button(action: action) {
            PhosphorIcon(mark: mark, size: glyphSize + 2)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                .frame(width: size, height: size)
                .modifier(ClusterChipSurface(flat: flat, hovering: hovering, shape: Circle(), smoked: true, hoverOnly: true))
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// The cluster chip's backing: glass in `shape`, or — flat — the Chat chip's
/// wash at its rest and hover opacities, in an 8pt rounded rect.
private struct ClusterChipSurface<S: InsettableShape>: ViewModifier {
    var flat: Bool
    var hovering: Bool
    var shape: S
    /// Flat only: `SmokedChipFill` instead of the white wash.
    var smoked: Bool = false
    /// Flat only: keep the backing clear at rest and show it only on hover.
    var hoverOnly: Bool = false

    func body(content: Content) -> some View {
        if flat && smoked {
            let rect = RoundedRectangle(cornerRadius: 8, style: .continuous)
            content
                .background(SmokedChipFill(shape: rect, hovering: hovering, hoverOnly: hoverOnly))
                .contentShape(rect)
        } else if flat {
            let rect = RoundedRectangle(cornerRadius: 8, style: .continuous)
            content
                .background(rect.fill(Color.white.opacity(hovering ? 0.12 : (hoverOnly ? 0 : 0.07))))
                .contentShape(rect)
        } else {
            content
                .glassCapsule(in: shape, brighter: hovering)
                .contentShape(shape)
        }
    }
}

/// A faint smoked fill: translucent black, no glass, no rim, no sheen. Used
/// by the +, Chat and ⋯ chips of the bucket row.
struct SmokedChipFill<S: InsettableShape>: View {
    var shape: S
    var hovering: Bool
    var hoverOnly: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let opacity: Double = colorScheme == .light
            ? (hovering ? 0.065 : (hoverOnly ? 0 : 0.03))
            : (hovering ? 0.18 : (hoverOnly ? 0 : 0.12))
        shape.fill(Color.black.opacity(opacity))
            .allowsHitTesting(false)
    }
}

extension View {
    /// The tear-off grip: the strip is a drag target and shows the open hand.
    /// Omitted while separate windows are parked, so the header stays a normal
    /// click surface.
    @ViewBuilder
    func tearOffGrip<G: Gesture>(_ enabled: Bool, gesture: G) -> some View {
        if enabled {
            self
                .contentShape(Rectangle())
                .grabCursor()
                .gesture(gesture)
        } else {
            self
        }
    }
}

/// The floating card's grabber, as on an iPad window: three dots at the top
/// centre. A drag moves the card; a click opens its position menu.
struct CardGrabber: View {
    let model: NotchModel
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().frame(width: 5, height: 5)
            }
        }
        .foregroundStyle(hovering ? Tokens.text2 : Tokens.text4)
        .frame(width: 56, height: 16)
        .contentShape(Rectangle())
        .grabCursor()
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { _ in model.dragCard(ended: false) }
            .onEnded { _ in model.dragCard(ended: true) })
        .simultaneousGesture(TapGesture().onEnded { model.showCardPositionMenu() })
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// The result header's trailing control — pin, then more — held in ONE Liquid Glass
/// capsule (`glassCapsule` = native `.glassEffect` on macOS 26+, blur fallback
/// below). Two marks, one continuous pill: bare glyphs read as loose chrome
/// floating over the answer, while the grouped-glass shape makes them a single
/// control, matching the back button's glass circle opposite them. Detach lives
/// in the more menu, which hangs under the right-hand mark.
///
/// The glass lives on the capsule and only there: a hovered segment marks itself
/// with ink and a soft circle of light, never a second pane of glass nested inside
/// the first. Glyphs stay pure white — engaged (pinned) reads through the filled
/// tack, its upright tilt, and a white wash, never a colour tint.
///
/// Toggling routes back through the model so an un-pin can immediately re-arm
/// the leave-fold if the pointer is already gone.
/// Phosphor-matched right-sidebar glyph (`sidebar-simple`): clean rounded frame
/// with a right pane divider, filling the right pane when open — matching
/// `PinStateGlyph`'s visual weight beside it in the header pill.
struct SidebarGlyph: View {
    var open: Bool
    var size: CGFloat = 12.5

    var body: some View {
        let w = size
        let h = size * 0.80
        let r: CGFloat = 2.1
        let stroke: CGFloat = 0.9
        let splitX = w * 0.64
        ZStack {
            if open {
                Path { p in
                    p.addRoundedRect(
                        in: CGRect(x: splitX, y: 0.5, width: w - splitX - 0.5, height: h - 1.0),
                        cornerSize: CGSize(width: r * 0.7, height: r * 0.7)
                    )
                }
                .fill(.primary.opacity(0.32))
            }
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .strokeBorder(.primary, lineWidth: stroke)
            Path { p in
                p.move(to: CGPoint(x: splitX, y: 0.5))
                p.addLine(to: CGPoint(x: splitX, y: h - 0.5))
            }
            .stroke(.primary, style: StrokeStyle(lineWidth: stroke, lineCap: .butt))
        }
        .frame(width: w, height: h)
    }
}

struct ResultTrailingCluster: View {
    var pinned: Bool
    @Binding var moreOpen: Bool
    @ObservedObject var sidePage: NotchModel.SidePageStore
    var togglePin: () -> Void
    var toggleSidebar: (() -> Void)? = nil
    /// Tear-off action. When set, a more mark sits to the pin's right and this
    /// action is the row in the menu it opens.
    var detach: (() -> Void)? = nil
    /// The cloud machine's row in the ⋯ menu (`CloudMachineStatusMenuRow`).
    var openCloud: (() -> Void)? = nil
    /// When true, this instance is the overlay pinned above `SidePageOverlay`
    /// while the side drawer is open (visible only when `sidePage.isOpen`);
    /// when false, it's the header's own instance (visible when `!sidePage.isOpen`).
    var forOpenSidePage: Bool = false

    private var isShown: Bool { forOpenSidePage ? sidePage.isOpen : !sidePage.isOpen }

    @ViewBuilder
    var body: some View {
        // The side-page overlay copy sits directly on top of the header copy.
        // Keeping it mounted at opacity 0 (or with an outer `.arrowCursor()`
        // `.onHover`) steals hover events from the header copy beneath it, so
        // only mount the overlay copy while the side page is actually open.
        if !forOpenSidePage || isShown {
            GlassSegmentCluster(segments: {
                var segs: [GlassSegmentCluster.Segment] = []
                if let detach {
                    segs.append(.init(id: "maximize",
                                      engaged: false,
                                      tooltip: shortcutHelp("detached.open", action: .detach),
                                      action: detach) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .medium))
                    })
                }
                segs.append(.init(id: "pin",
                                  engaged: pinned,
                                  tooltip: pinHelp(pinned: pinned),
                                  action: togglePin) {
                    PinStateGlyph(pinned: pinned, size: 12, weight: .light)
                })
                if let toggleSidebar {
                    segs.append(.init(id: "sidebar",
                                      engaged: false,
                                      tooltip: L("copyThread.tab"),
                                      action: toggleSidebar) {
                        SidebarGlyph(open: false, size: 12.5)
                    })
                }
                return segs
            }())
            .arrowCursor()
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .animation(nil, value: sidePage.isOpen)
        }
    }
}

/// The header's back chevron, wearing the panel's **Liquid Glass** language: a
/// real glass circle (native `.glassEffect` on macOS 26+, blurred fallback below)
/// with the signature specular rim, brightening under the cursor like every other
/// chip in the header, so it reads as the same material as the cluster opposite it.
///
/// The Settings window borrows it at a larger size, for the back button it draws
/// on a line of its own under the traffic lights.
struct GlassBackButton: View {
    /// 26 in the headers; the follow-up rail passes its chip size so the circle
    /// matches the box beside it, and the Settings window a larger one for the
    /// back button it draws on a line of its own.
    var size: CGFloat = Tokens.Control.header
    /// "Back to Model" — the circle carries no words, so this is the whole of
    /// its accessibility name where the caller has one to give.
    var label: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(icon: "chevron.left")
                .sfFont(Tokens.TypeSize.form, weight: .semibold)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text2)
                .frame(width: size, height: size)
                .glassCapsule(in: Circle(), brighter: hovering)
                .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(Text(label ?? L("settings.back")))
    }
}

struct RecentEntryStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            // A Capsule, not a Circle: it collapses to a perfect circle behind a
            // square icon button (e.g. the 27×27 continue-elsewhere icon) but reads
            // as a proper pill behind a wide text label. A Circle stretched to the
            // label's wide rectangular bounds rendered as an oversized ellipse that
            // bled above and below the text.
            .background(
                Capsule(style: .continuous).fill(.white.opacity(hovering ? 0.08 : 0))
            )
            .opacity(hovering ? 1 : 0.85)
            .scaleEffect(configuration.isPressed ? Tokens.platePressScale : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
            .animation(Tokens.platePressSpring, value: configuration.isPressed)
    }
}

/// The user's question, shown in a quiet chat bubble. The bubble's corner radius
/// adapts to how tall the text is: a single line stays a full pill (radius = half
/// the height, exactly like the old `Capsule`), but once the text wraps to two or
/// more lines the radius drops to a fixed, smaller value. A capsule at multi-line
/// height rounds its corners by half the *tall* box — a bloated, over-round blob;
/// the smaller radius keeps a multi-line quote reading as a tidy card.
/// `style: .continuous` matches the panel's other rounded shapes.
struct UserQuestionBubble: View {
    let text: String
    /// The surface's reading size. The bubble sets its text one step under it.
    var baseFont: CGFloat = Tokens.TypeSize.reading
    /// Agent prompts wear the agent violet; everything else wears Ask blue —
    /// the same tints the destination pill uses.
    var isAgent: Bool = false
    /// The turn came in from Telegram (`Turn.fromTelegram`): a line under the
    /// text says so and opens the bot's chat.
    var fromTelegram: Bool = false
    /// The turn came in from Signal (`Turn.fromSignal`).
    var fromSignal: Bool = false
    /// The turn came in from Feishu (`Turn.fromFeishu`).
    var fromFeishu: Bool = false
    /// Sent with ⌘↵ (`Turn.savedOnly`): a line under the text says it got
    /// no reply and stays in the context.
    var savedOnly: Bool = false
    /// The quick-summon card: the question runs the card's full width as plain
    /// text, with no fill, border or glass behind it.
    var flat: Bool = false
    /// When this turn was sent (`Turn.sentAt`), shown quietly on hover.
    var sentAt: Date? = nil
    /// The glass's opacity, the text staying fully drawn: the flying copy of
    /// a sent line (`FlyingUserBubbleOverlay`) forms its glass around the
    /// text as it rises.
    var glassOpacity: Double = 1
    /// The bubble's own size, not the column it sits in
    /// (`FlyingUserBubbleOverlay` grows its glass to it).
    var onBubbleSize: ((CGSize) -> Void)? = nil
    /// Draws the Telegram / Signal mark under the bubble. Off where the row
    /// puts it in one line with the reactions (`MessageChannelChip`).
    var showsChannelChip: Bool = true
    /// Reactions currently selected by the user on this bubble.
    var reactions: [String] = []
    /// Toggle a reaction from the top-right hover quick-react pill.
    var onQuickReact: ((String) -> Void)? = nil

    /// Set one step under `baseFont`, the same step the answer card takes.
    private var bubbleFont: CGFloat { Tokens.TypeSize.stepDown(baseFont) }

    /// Saturated body colour, washed over the dark glass. Same table as the
    /// Ask / Agent destination pill (`Panel.intentTint` / `Tokens.agentTint`).
    private var tint: Color {
        isAgent ? Tokens.agentTint : NotchModel.Panel.chat.intentTint
    }

    /// Prompt shortcuts keep the captured text inside an explicit wire envelope so
    /// the model cannot mistake it for the instruction. That envelope is transport
    /// syntax, not user-facing copy: when it reaches a visible question bubble,
    /// present the captured body as a real quote instead of exposing the tags.
    private var selectedTextQuote: (instruction: String, selection: String)? {
        NotchModel.quoteEnvelope(in: shownText) ?? NotchModel.fileEnvelopeQuote(in: shownText)
    }

    /// A carried selection is context for the model only: the bubble shows the
    /// typed line alone. A sub-thread's opening brief drops the header written
    /// for the model (`StartTaskTool.delegationHeader`).
    private var shownText: String {
        let typed = NotchModel.selectedTextInstruction(in: text) ?? text
        return StartTaskTool.visibleBrief(typed)
    }

    /// What the bubble visibly lays out (the transport tags do not consume lines or
    /// influence the corner shape once they have become a quote).
    private var visibleText: String {
        guard let quote = selectedTextQuote else { return shownText }
        let line = String(quote.selection.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(48))
        return quote.instruction.isEmpty ? line : line + "\n" + quote.instruction
    }

    /// Whether the user tapped to expand a truncated question. Starts collapsed so a
    /// pasted wall of text never dominates the thread on first render.
    @State private var expanded = false

    /// Collapsed cap: a long pasted question folds to this many lines, keeping the
    /// bubble a tidy card instead of a scroll-eating slab. Tapping expands to full.
    private let collapsedLineLimit = 6

    /// Ceiling for the EXPANDED bubble. A very long question doesn't grow without
    /// bound — past this the text scrolls INSIDE the bubble. This is the fix for the
    /// freeze: an unbounded expanded height fed back into the result view's
    /// `AnswerHeightKey` measurement (which flips the clip/scroll layout at 300pt),
    /// and the two height feedbacks drove an endless relayout. Capping the bubble
    /// keeps its contribution bounded, so that loop can't form.
    private let expandedMaxHeight: CGFloat = 240

    /// Corner radius — a fixed modest card once the bubble is clearly multi-line, a
    /// pill when it's a short single/double line. Derived purely from the text (no
    /// geometry read), so there's no measurement feeding back into layout.
    private var multiLineRadius: CGFloat { ChatBubbleChrome.cardRadius }
    private var pillRadius: CGFloat { ChatBubbleChrome.pillRadius }

    /// Cheap, allocation-light estimate of whether the collapsed text is truncated —
    /// purely from the string, NO GeometryReader (a height probe here is exactly what
    /// caused the relayout freeze). Counts hard newlines, plus an approximate wrap
    /// count for long unbroken lines (~48 chars/line at this width/font). If that
    /// exceeds the collapsed cap, the question is being clipped, so show the toggle.
    private var isTruncated: Bool { estimatedLines(exceed: collapsedLineLimit) }

    /// Whether the EXPANDED text outgrows `expandedMaxHeight` and actually scrolls
    /// inside the bubble — the gate for the scroll-edge fade below. Same string-only
    /// estimate as `isTruncated` (no geometry read): ~19pt per line at this font, so
    /// 240pt ≈ 12 lines.
    private var expandedOverflows: Bool { estimatedLines(exceed: 12) }

    private func estimatedLines(exceed cap: Int) -> Bool {
        estimatedLineCount(for: visibleText) > cap
    }

    private func estimatedLineCount(for value: String) -> Int {
        value.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + 1 + $1.count / 48 }
    }

    /// The wrapped glass bubble's height, from the string alone (no geometry
    /// read, see `isTruncated`): ~19pt a line, full-width characters counted as
    /// two columns. Only sizes the corner radius.
    private var estimatedGlassHeight: CGFloat {
        let wrapped = visibleText.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { total, line in
                let columns = line.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x2E80 ? 2 : 1) }
                return total + 1 + columns / 48
            }
        let lines = expanded ? wrapped : min(wrapped, collapsedLineLimit)
        return CGFloat(max(2, lines)) * (19 + bubbleFont * 0.6) + ChatBubbleChrome.glassVerticalPad * 2
    }

    /// The wrapped notch bubble's height, from the string alone: ~19pt a line
    /// plus vertical padding. Sizes the multi-line corner radius to match
    /// `AnswerCard` (`ChatBubbleChrome.wrappedRadius`) instead of jumping
    /// straight to `cardRadius` (26pt) on a 2-line question.
    private var estimatedNotchHeight: CGFloat {
        let wrapped = visibleText.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { total, line in
                let columns = line.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x2E80 ? 2 : 1) }
                return total + 1 + columns / 48
            }
        let lines = expanded ? wrapped : min(wrapped, collapsedLineLimit)
        return CGFloat(max(2, lines)) * (21 + bubbleFont * 0.6) + 20
    }

    /// Pill only for a genuinely short question; anything that wraps uses the
    /// same height-scaled continuous corner as `AnswerCard`.
    private var isMultiLine: Bool {
        isTruncated || visibleText.contains("\n") || visibleText.count > 44
    }

    private var radius: CGFloat {
        isMultiLine
            ? ChatBubbleChrome.wrappedRadius(multiLineRadius, pill: pillRadius, height: estimatedNotchHeight)
            : pillRadius
    }

    @ViewBuilder
    private var questionText: some View {
        if let quote = selectedTextQuote {
            VStack(alignment: .leading, spacing: 8) {
                Text(quote.selection.split(whereSeparator: \.isNewline).joined(separator: " "))
                    .sfFont(bubbleFont, weight: .medium)
                    .tracking(-0.05)
                    .foregroundStyle(Tokens.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 11)
                    .overlay(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Tokens.text4.opacity(0.8))
                            .frame(width: 2)
                            .padding(.vertical, 2)
                    }

                if !quote.instruction.isEmpty {
                    Text(quote.instruction)
                        .sfFont(bubbleFont, weight: .medium)
                        .tracking(-0.05)
                        .lineSpacing(bubbleFont * 0.6)
                        .foregroundStyle(Tokens.text2)
                        .lineLimit(expanded ? nil : collapsedLineLimit - 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // The question itself is selectable too — drag to highlight and copy
            // both the instruction and its quote, without the transport tags.
            .textSelection(.enabled)
        } else {
            Text(shownText)
                .sfFont(bubbleFont, weight: .medium)
                .tracking(-0.05)
                .lineSpacing(bubbleFont * 0.6)
                .foregroundStyle(Tokens.text2)
                // Collapsed to a fixed cap until the user expands; nil = unlimited.
                .lineLimit(expanded ? nil : collapsedLineLimit)
                .fixedSize(horizontal: false, vertical: true)
                // The question itself is selectable too — drag to highlight and
                // copy it, same as the answer below. (It's a settled user turn,
                // never streaming, so there's no tail-follow scroll to fight.)
                .textSelection(.enabled)
        }
    }

    /// Capped at the answer card's column, so a long question wraps at the
    /// same width as the reply under it.
    @Environment(\.cardWidthFraction) private var cardWidthFraction
    /// On the desktop (`MenuBarChat`): its own glass.
    @Environment(\.chatBubbleGlass) private var glass
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // An image-only send carries a stand-in line for the model
        // (`agentImageOnlyPrompt`); the image itself is the user's message.
        if NotchModel.isImageOnlyPrompt(shownText) {
            EmptyView()
        } else if flat {
            VStack(alignment: .leading, spacing: ReactionChips.gap) {
                bubble
                    .frame(maxWidth: .infinity, alignment: .leading)
                channelChip
            }
        } else {
            VStack(alignment: ownTrailing ? .trailing : .leading, spacing: ReactionChips.gap) {
                framedBody
                channelChip
            }
        }
    }

    @Environment(\.ownMessagesTrailing) private var ownTrailing

    private var framedBody: some View {
        FractionWidthLayout(fraction: cardWidthFraction, hugs: true, trailing: ownTrailing) {
            bubble
                .modifier(BubbleQuickReactions(selected: reactions, onToggle: onQuickReact, enabled: !flat))
                .onGeometryChange(for: CGSize.self) { $0.size } action: { onBubbleSize?($0) }
        }
    }

    /// Where the turn came in from (Telegram, Signal), as an emoji chip under
    /// the bubble (`ProcessChip`). Hover names it; a click opens the chat.
    @ViewBuilder
    private var channelChip: some View {
        if showsChannelChip {
            MessageChannelChip(fromTelegram: fromTelegram, fromSignal: fromSignal, fromFeishu: fromFeishu)
        }
    }
    private var bubble: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                // Expanded: the full text can be tall, so it scrolls WITHIN a capped
                // frame instead of pushing the bubble (and the whole result view) past
                // any height. Collapsed: the plain clamped text, no scroll container.
                if expanded {
                    NotchScrollView(
                        .vertical,
                        fade: .custom(start: expandedOverflows, end: expandedOverflows,
                                      startFade: 16, endFade: 28)
                    ) {
                        questionText
                            // Breathing room each fade falls across, so the first / last
                            // line can rest outside its taper at full strength at either
                            // end (the shared fade discipline — never dim resting text).
                            .padding(.top, expandedOverflows ? 16 : 0)
                            .padding(.bottom, expandedOverflows ? 28 : 0)
                    }
                    .frame(maxHeight: expandedMaxHeight)
                } else if !text.isEmpty {
                    // A ⌘↵ message can be pictures alone: no empty line above its note.
                    questionText
                }

                // Only shown when the collapsed text is actually cut off. A quiet grey
                // toggle in the same `text4` as the timestamps — never shouts.
                if isTruncated {
                    Button {
                        // Opens and closes the way a select's menu grows out of its
                        // chip (`LGGrow`); the rows under it move with its edge.
                        LGGrow.layoutNext()
                        withAnimation(.lgGrow(.lead)) { expanded.toggle() }
                    } label: {
                        Text(expanded ? L("bubble.showLess") : L("bubble.showMore"))
                            .sfFont(Tokens.TypeSize.meta, weight: .medium)
                            .tracking(0.2)
                            .foregroundStyle(Tokens.text4)
                    }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                }

                if savedOnly {
                    Text(L("bubble.savedOnly"))
                        .sfFont(max(Tokens.TypeSize.meta, baseFont - 2))
                        .foregroundStyle(Tokens.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, flat ? 0 : (glass ? ChatBubbleChrome.glassHorizontalPad : ChatBubbleChrome.horizontalPad))
        .padding(.vertical, flat ? 0 : (glass ? ChatBubbleChrome.glassVerticalPad : ChatBubbleChrome.verticalPad))
        .modifier(GlassBubbleSurface(on: glass && !flat, pill: !isMultiLine,
                                     height: estimatedGlassHeight, tint: tint,
                                     opacity: glassOpacity))
        .background {
            if !glass && !flat {
                QuestionBubbleBackground(shape: RoundedRectangle(cornerRadius: radius, style: .continuous),
                                         tint: tint)
            }
        }
    }
}

/// The question bubble's panel fill: dark (or light) glass washed with the
/// Ask / Agent tint, a top sheen and a tinted rim. Reaction chips the user
/// adds wear it too (`ReactionChip`).

/// The Telegram / Signal mark under a message that came in from there. A
/// thread row draws it in one line with the message's reactions; a bubble
/// shown on its own draws it under itself (`UserQuestionBubble`).
struct MessageChannelChip: View {
    let fromTelegram: Bool
    let fromSignal: Bool
    let fromFeishu: Bool

    static func shows(fromTelegram: Bool, fromSignal: Bool, fromFeishu: Bool) -> Bool {
        fromTelegram || fromSignal || fromFeishu
    }

    var body: some View {
        if fromTelegram || fromSignal || fromFeishu {
            let tip = L(fromTelegram ? "telegram.forwarded" : (fromSignal ? "signal.forwarded" : "feishu.forwarded"))
            let logo = fromTelegram ? "ConnectorLogo-telegram" : (fromSignal ? "ConnectorLogo-signal" : "ConnectorLogo-feishu")
            ProcessChip(emoji: "", tip: tip, logo: logo) {
                if fromTelegram {
                    if let url = TelegramBridge.shared.botChatURL { NSWorkspace.shared.open(url) }
                } else if fromSignal {
                    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.whispersystems.signal-desktop") {
                        NSWorkspace.shared.openApplication(at: app, configuration: .init())
                    } else if let url = URL(string: "sgnl://") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    FeishuBridge.shared.openFeishuApp()
                }
            }
        }
    }
}

struct QuestionBubbleBackground<S: InsettableShape>: View {
    let shape: S
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        shape
            .fill(colorScheme == .dark
                ? Color(red: 0.115, green: 0.115, blue: 0.122).opacity(0.36)
                : Color(white: 0.985).opacity(0.58))
            .overlay(shape.fill(tint.opacity(colorScheme == .dark ? 0.22 : 0.16)))
            .overlay(
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.08 : 0.35),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white.opacity(0.22), tint.opacity(0.24)]
                            : [Color.white.opacity(0.92), tint.opacity(0.22)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.85
                )
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.05), radius: 8, y: 3)
    }
}

// MARK: - Agent status dot

/// The outcome of an agent run in one 7pt glass bead: purple done, red failed,
/// grey cancelled. A *working* run draws nothing here — its activity line and
/// ticking clock already say it's alive, and a pulsing dot on top of them was
/// only noise. The slot is held either way, so the phrase beside it doesn't
/// slide sideways the moment the bead lights up.
/// The question bubble's glass on the desktop (`MenuBarChat`): a pill on one
/// line, the glass card radius once it wraps.
private struct GlassBubbleSurface: ViewModifier {
    let on: Bool
    let pill: Bool
    /// Estimated height of a wrapped bubble; sizes its radius.
    let height: CGFloat
    let tint: Color
    var opacity: Double = 1

    func body(content: Content) -> some View {
        if on {
            let r = pill
                ? ChatBubbleChrome.glassPillRadius
                : ChatBubbleChrome.wrappedRadius(ChatBubbleChrome.glassCardRadius,
                                                 pill: ChatBubbleChrome.glassPillRadius,
                                                 height: height)
            content.smokedGlass(radius: r, tint: tint, opacity: opacity)
        } else {
            content
        }
    }
}

struct AgentStatusDot: View {
    let running: Bool
    let outcome: AgentTaskManager.Outcome?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false

    private var tint: Color {
        switch outcome {
        case .failure:   return Tokens.danger
        case .cancelled: return Tokens.text4
        default:         return Tokens.accent
        }
    }

    var body: some View {
        ZStack {
            if running {
                // A working run breathes a flat translucent white dot in the slot —
                // the "it's alive" pulse that rides alongside the ticking activity
                // line, swinging transparency and scale as it breathes so it reads
                // without any glass sheen.
                Circle()
                    .fill(.white.opacity(0.5))
                    .opacity(reduceMotion ? 0.5 : (breathing ? 0.7 : 0.26))
                    .scaleEffect(reduceMotion ? 1 : (breathing ? 1.0 : 0.72))
                    .onAppear { if !reduceMotion { breathing = true } }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.9)
                        .repeatForever(autoreverses: true),
                               value: breathing)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            } else {
                // A settled run marks its slot with a flat coloured dot.
                Circle()
                    .fill(tint.opacity(0.92))
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .frame(width: 7, height: 7)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.7),
                   value: running)
    }
}

// MARK: - Agent compose chips (XII: agent-to-Codex)

/// The shared face of one armed-compose chip: leading glyph + label in the
/// clipboard preset chips' exact glass capsule, so the agent row reads as
/// the same species living in the same slot.
private struct AgentChipFace<Icon: View>: View {
    var icon: Icon
    var title: String
    var hovering: Bool
    /// Overrides the resting ink. Used when the chip is reporting something wrong
    /// rather than naming a setting — the Ask chip with no model configured.
    var tint: Color? = nil
    var fontSize: CGFloat = Tokens.TypeSize.label
    var fontWeight: Font.Weight = .light
    /// Unified-threads row: same 22pt box as the mode word and the ⋯ chip, so
    /// showing or hiding this label cannot change the panel's height.
    var flat: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            icon
                .foregroundStyle(tint ?? (hovering ? Tokens.text2 : Tokens.text4))
            Text(title)
                .sfFont(fontSize, weight: fontWeight)
                .foregroundStyle(tint ?? (hovering ? Tokens.text2 : Tokens.text4))
                .lineLimit(1)
        }
        .padding(.horizontal, flat ? 7 : 8)
        .padding(.vertical, flat ? 3.5 : 6)
        .frame(height: flat ? Tokens.Control.inline : nil)
        .contentShape(Capsule(style: .continuous))
    }
}

/// A compose chip that fires an action on tap (the folder chip).
struct AgentComposeChip<Icon: View>: View {
    var title: String
    var tint: Color? = nil
    var fontSize: CGFloat = Tokens.TypeSize.label
    var fontWeight: Font.Weight = .light
    var flat: Bool = false
    var action: () -> Void
    @ViewBuilder var icon: () -> Icon

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            AgentChipFace(icon: icon(), title: title, hovering: hovering, tint: tint,
                          fontSize: fontSize, fontWeight: fontWeight, flat: flat)
        }
        // No press scale. These chips open a menu card that hangs off the chip's
        // own frame; a chip that shrinks and springs back under the click moves
        // the card's anchor while the card is coming up.
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// Hangs a menu card under the view it is attached to, in a window of its OWN —
/// the reason these menus are true overlays instead of another block in the
/// panel's stack, and the reason their glass looks like the island's.
///
/// This is a zero-size probe dropped in an anchor's `.background`. It takes no
/// space, so nothing moves when the menu opens; it reports the anchor's SCREEN
/// rect (from its own `NSView`, so it stays right through island re-layouts and
/// display switches); and it parents a borderless child panel to the island's
/// window, hung just under that rect. Being a separate window is what lets the
/// card overhang the island's edge and spill onto the desktop — inside the
/// SwiftUI tree it would be clipped by the glass form and would push the panel
/// taller.
///
/// It is also the only way these cards can wear the *same* glass. An `NSPopover`
/// hosts its content in a window of the system's own making: `nativeGlass` has no
/// transparent backdrop to refract there, so the card renders as the veil alone —
/// a flat, opaque slab — while the identical recipe over a clear panel reads as
/// glass. One presentation, one look.
///
/// The child panel deliberately **cannot become key** (`MenuCardPanel`), so
/// clicking a row never pulls first-responder off the prompt field — you can keep
/// typing to filter with the pointer sitting on the card. It closes itself when
/// the menu shuts, when the probe leaves the tree (panel folded, thread opened),
/// and when its host window goes away.
struct MenuCardWindow: ViewModifier {
    /// Drop the open card's window now. The `open` binding still has to come down
    /// so SwiftUI does not reopen it, but the card itself is a child window: it
    /// does not fade with a settings transition, and waiting on that binding
    /// leaves it sitting on top until the spring ends. Checkout from the model
    /// detail card uses this.
    static func dismissOpen() {
        MenuCardAnchorView.dismissOpen()
    }

    let open: Bool
    /// Hang the card from the anchor's leading edge (a prompt row, a chip) or
    /// centred on it (the 1pt probe the agent card hangs from).
    var centered: Bool = false
    /// Put the card wholly above and to the left of its anchor, with the card's
    /// bottom-trailing corner nearest the control. Used by result metadata so the
    /// menu doesn't cover the follow-up composer below it.
    var upperLeading: Bool = false
    /// Put the card wholly below and to the left of its anchor, with the card's
    /// top-trailing corner nearest the control. Used by the result header's more
    /// menu, which sits on the right edge and has to open downward.
    var lowerTrailing: Bool = false
    /// Hang the card beside its anchor as a submenu: leading edge just past the
    /// card the anchor row sits in, top row level with that row. Flips to the
    /// left when the right side of the display has no room.
    var trailing: Bool = false
    /// The card grows out of its anchor (glass-menu.tsx `opening: 'grow'`). Off for an
    /// anchor that is not the control that opened the card (the `/` menu's prompt row);
    /// a centred probe or a submenu does not grow either.
    var grows: Bool = true
    /// A click that isn't part of using the menu — in another app (`insideApp`
    /// false) or anywhere in ours but the card and the anchor.
    let onDismiss: (_ insideApp: Bool) -> Void
    @ViewBuilder var card: () -> AnyView
    /// Opened from the menu bar card in light mode (`menuCardLight`).
    @Environment(\.menuCardLight) private var light

    func body(content: Content) -> some View {
        content.background(
            MenuCardHost(open: open, centered: centered, upperLeading: upperLeading,
                         lowerTrailing: lowerTrailing, trailing: trailing, grows: grows,
                         light: light, onDismiss: onDismiss, card: card())
        )
    }
}

/// A menu card opened from the menu bar card while the system is in light
/// mode: its window takes the light appearance and its slab turns white.
/// Everywhere else the cards stay dark, like the island.
private struct MenuCardLightKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var menuCardLight: Bool {
        get { self[MenuCardLightKey.self] }
        set { self[MenuCardLightKey.self] = newValue }
    }
}

private struct MenuCardHost: NSViewRepresentable {
    let open: Bool
    let centered: Bool
    let upperLeading: Bool
    let lowerTrailing: Bool
    let trailing: Bool
    let grows: Bool
    let light: Bool
    let onDismiss: (Bool) -> Void
    let card: AnyView

    func makeNSView(context: Context) -> NSView { MenuCardAnchorView() }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? MenuCardAnchorView)?.apply(card: card, open: open,
                                             centered: centered,
                                             upperLeading: upperLeading,
                                             lowerTrailing: lowerTrailing,
                                             trailing: trailing,
                                             grows: grows,
                                             light: light,
                                             onDismiss: onDismiss)
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? MenuCardAnchorView)?.closeMenu()
    }
}

/// A borderless panel that never takes key focus — a menu card's window.
/// Everything it hosts is pointer-driven; the keyboard stays with the panel the
/// menu was summoned from.
private final class MenuCardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// This card lies to the left of what opened it (a submenu that flipped
    /// left, or a card hung leftward from a control on the right). A submenu
    /// opened from it goes on to the left too: a chain of menus keeps one
    /// direction instead of turning back over itself.
    var opensLeft = false
}

/// The probe view: measures, positions, and owns the menu's panel.
private final class MenuCardAnchorView: NSView {
    /// Air between the anchor's bottom edge and the card's top.
    private static let gap: CGFloat = 6
    /// Transparent margin inside the window, around the card — the card draws its
    /// own two shadows in SwiftUI, and a window sized flush to the card would clip
    /// them off. Also the slack the position math has to add back.
    private static let shadowMargin: CGFloat = 28

    private var panel: MenuCardPanel?
    private var hosting: NSHostingView<AnyView>?
    /// The corner the card scales about (LGCardMotion), nearest the control.
    private var cardAnchor: UnitPoint = .top
    private var isOpen = false
    private var centered = false
    private var upperLeading = false
    private var lowerTrailing = false
    private var trailing = false
    private var light = false
    /// This card grows out of its anchor (`MenuCardWindow.grows`, not centred, not a submenu).
    private var grows = false
    /// Room added on the anchor's side of the card so the growing shape can start on
    /// the anchor: the gap plus the anchor's height.
    private var growRoom: CGFloat = 0
    /// The anchor (`body`) and the card, in the hosting view, for the grow.
    private var growGeometry: (body: CGRect, card: CGRect)?
    /// The opening's frames and when they started, so a close half way turns round
    /// from where the shape is.
    private var growRun: (start: CFTimeInterval, frames: [LGSpring])?
    private var growToken = 0
    /// A growing card's shadow, beside the card in the panel's content view.
    private var growShadow: CALayer?

    private static func appearance(light: Bool) -> NSAppearance? {
        NSAppearance(named: light ? .aqua : .darkAqua)
    }
    /// Set by `dismissOpen` so a stale `apply(open: true)` — the binding has not
    /// come down yet — cannot rebuild the window we just ordered out.
    private var dismissed = false
    /// The card currently on screen, if any. One menu at a time.
    private static weak var current: MenuCardAnchorView?
    private static let log = Logger(subsystem: "com.notchglass.notch", category: "menu-card")
    /// What a click outside the card reports to — see `installDismissMonitors`.
    private var onDismiss: ((Bool) -> Void)?
    private var clickMonitors: [Any] = []
    private var hoverMonitors: [Any] = []
    private var isNested = false
    /// Last explicit mouse-acceptance state pushed to a nested panel. Kept as
    /// an optional so the first update always calls `ignoresMouseEvents = ...`
    /// explicitly (leaving it unset on a clear `NSPanel` triggers WindowServer
    /// alpha hit-testing, which lets scroll gestures fall through to the app
    /// underneath).
    private var nestedAcceptsMouse: Bool?
    /// The host window's move/resize notifications. The card is a child window
    /// holding an ABSOLUTE screen frame, so anything that shifts the anchor
    /// without re-running this probe's `layout()` — the island animating open,
    /// the panel growing, a display change — would otherwise leave the card
    /// parked at the last position it was told about. That is the drift.
    private var frameObservers: [NSObjectProtocol] = []

    func apply(card: AnyView, open: Bool, centered: Bool, upperLeading: Bool,
               lowerTrailing: Bool = false, trailing: Bool = false, grows: Bool = true,
               light: Bool = false, onDismiss: @escaping (Bool) -> Void) {
        self.onDismiss = onDismiss
        self.light = light
        self.centered = centered
        self.upperLeading = upperLeading
        self.lowerTrailing = lowerTrailing
        self.trailing = trailing
        guard open else {
            dismissed = false
            closeMenu()
            return
        }
        // A forced dismiss already ordered the window out; do not rebuild it
        // from a layout pass that still sees `open == true`.
        guard !dismissed else { return }
        // The card's own window does not inherit the anchor's environment.
        // LGCardMotion (scale 0.97 + opacity) about the corner nearest the control,
        // played by this window once it is on screen and before it goes.
        cardAnchor = upperLeading ? .bottomTrailing
            : lowerTrailing ? .topTrailing
            : trailing ? .topLeading
            : centered ? .top : .topLeading
        if hosting == nil {
            self.grows = grows && !centered && !trailing
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            growRoom = self.grows ? Self.gap + bounds.height + 4 : 0
        }
        let inset = cardInsets
        let padded = AnyView(card.environment(\.menuCardLight, light)
            .environment(\.lgCardMotionByHost, true)
            .environment(\.lgCardShadowByHost, grows)
            .padding(EdgeInsets(top: inset.top, leading: Self.shadowMargin,
                                bottom: inset.bottom, trailing: Self.shadowMargin)))
        if let hosting {
            panel?.appearance = Self.appearance(light: light)
            hosting.rootView = padded
        } else {
            openMenu(with: padded)
        }
        reposition()
    }

    /// Order the open card out on this turn, then tell SwiftUI the binding is
    /// false. Used when leaving the menu for Settings so the card is gone
    /// before that spring starts.
    static func dismissOpen() {
        guard let current, current.isOpen else { return }
        current.dismissed = true
        let dismiss = current.onDismiss
        current.closeMenu()
        dismiss?(true)
    }

    private func openMenu(with card: AnyView) {
        // The island and the top-right card each draw the composer, and both
        // read the same `open` flag. Only the window on screen opens the card:
        // a card hung off the hidden one would take the pick's click as a click
        // outside it and close the menu before the row's action runs.
        guard let host = window, host.isVisible else { return }
        let hosting = NSHostingView(rootView: card)
        let panel = MenuCardPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false          // the card draws its own
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        // A submenu hangs off another card's panel, and its shadow margin lies
        // over that card's right edge. Left unset, the margin's clear pixels
        // pass the pointer through to the rows underneath.
        let nested = host is MenuCardPanel
        isNested = nested
        nestedAcceptsMouse = nil
        // Two top-level cards at once means two views opened from one shared
        // flag: each takes a click in the other as a click outside it. Logged
        // as a fault so it shows in Console the first time it happens.
        if !nested, let other = Self.current, other !== self, other.isOpen {
            Self.log.fault("two top-level menu cards open at once")
        }
        if !nested { panel.ignoresMouseEvents = false }
        // Dark like the island (light from the menu bar card in light mode),
        // and along for the ride across Spaces / full-screen.
        panel.appearance = Self.appearance(light: light)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary,
                                    .stationary, .ignoresCycle]
        if grows {
            // The card's shadow is a layer beside the card, not under its mask: it follows
            // the growing shape and stays at rest, so no other shadow takes over at the end.
            let container = NSView(frame: NSRect(origin: .zero, size: hosting.fittingSize))
            container.wantsLayer = true
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            let shadow = CALayer()
            shadow.shadowColor = NSColor.black.cgColor
            shadow.shadowRadius = LGSurfaceCardBackground<Rectangle>.shadowRadius
            shadow.shadowOffset = CGSize(width: 0, height: -LGSurfaceCardBackground<Rectangle>.shadowOffset)
            shadow.shadowOpacity = 0
            shadow.frame = container.bounds
            shadow.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            container.layer?.addSublayer(shadow)
            container.addSubview(hosting)
            growShadow = shadow
            panel.contentView = container
        } else {
            panel.contentView = hosting
        }
        panel.alphaValue = 0
        // A CHILD of the island's window: it rides along when that window moves,
        // stays ordered above it whatever level the island is at (the panel drops
        // to `.floating` while an IME is composing), and goes away with it.
        host.addChildWindow(panel, ordered: .above)
        self.panel = panel
        self.hosting = hosting
        self.isOpen = true
        // `current` is the top-level menu; a submenu closing must not clear it.
        if !nested { Self.current = self }
        TooltipOverlayGate.enter()
        installDismissMonitors()
        installNestedHoverMonitors()
        installFrameObservers(on: host, panel: panel)
        // The window is there at once; the card comes in on screen (LGCardMotion.enter),
        // run by Core Animation so no frame waits on SwiftUI re-rendering the glass.
        hosting.wantsLayer = true
        hosting.alphaValue = 0
        panel.alphaValue = 1
        // Lay the card out and draw it now, while it is still clear, and start the
        // motion only after the window server has shown two frames of the window.
        // Started at once, the first frames went to building the glass and were dropped.
        hosting.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        LGFrameWait.after(frames: 2, on: hosting) { [weak self, weak hosting] in
            guard let self, let hosting, self.hosting === hosting else { return }
            if self.grows {
                self.reposition()
                self.playGrowMotion(on: hosting, open: true)
            } else {
                self.playCardMotion(on: hosting, shown: true)
            }
        }
    }

    func closeMenu() {
        removeDismissMonitors()
        removeNestedHoverMonitors()
        removeFrameObservers()
        isNested = false
        nestedAcceptsMouse = nil
        if Self.current === self { Self.current = nil }
        guard let panel else { return }
        TooltipOverlayGate.exit()
        let cardView: NSView? = hosting
        self.panel = nil
        self.hosting = nil
        self.isOpen = false
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.ignoresMouseEvents = true
            // The grow played back (its own spring), or LGCardMotion.exit (100 ms); then the window goes.
            var duration = LGCardMotion.exitDuration
            if let content = cardView ?? panel.contentView {
                if grows, growGeometry != nil, content.alphaValue > 0 {
                    duration = playGrowMotion(on: content, open: false)
                } else {
                    playCardMotion(on: content, shown: false)
                }
            }
            growRun = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) {
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        } else {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    /// LGCardMotion on the card's layer: scale 0.97 about `cardAnchor` plus opacity,
    /// 150 ms in / 100 ms out on cubic-bezier(0.23, 1, 0.32, 1). The render server
    /// runs it, so the glass is not re-rendered by SwiftUI every frame.
    private func playCardMotion(on view: NSView, shown: Bool) {
        guard let layer = view.layer else { return }
        let w = layer.bounds.width, h = layer.bounds.height
        // Layer space is y-up; UnitPoint is y-down. Pivot relative to the anchor point.
        let px = cardAnchor.x * w - layer.anchorPoint.x * w
        let py = (1 - cardAnchor.y) * h - layer.anchorPoint.y * h
        let s = LGCardMotion.scale
        var scaled = CATransform3DMakeTranslation(px, py, 0)
        scaled = CATransform3DScale(scaled, s, s, 1)
        scaled = CATransform3DTranslate(scaled, -px, -py, 0)
        let presentation = layer.presentation()
        // In: from the small, clear card. Out: from wherever the card is now.
        let fromT = shown ? scaled : (presentation?.transform ?? CATransform3DIdentity)
        let fromO: Float = shown ? 0 : (presentation?.opacity ?? 1)
        let toT = shown ? CATransform3DIdentity : scaled
        let toO: Float = shown ? 1 : 0
        // The model stays at rest (AppKit owns the view's layer); the exit holds its end.
        view.alphaValue = 1
        let t = CABasicAnimation(keyPath: "transform")
        t.fromValue = NSValue(caTransform3D: fromT)
        t.toValue = NSValue(caTransform3D: toT)
        let o = CABasicAnimation(keyPath: "opacity")
        o.fromValue = fromO
        o.toValue = toO
        let group = CAAnimationGroup()
        group.animations = [t, o]
        group.duration = shown ? 0.15 : LGCardMotion.exitDuration
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        if !shown {
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
        }
        layer.add(group, forKey: "lgCardMotion")
    }

    private func installFrameObservers(on host: NSWindow, panel: NSWindow) {
        guard frameObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification] {
            frameObservers.append(
                center.addObserver(forName: name, object: host, queue: .main) { [weak self] _ in
                    self?.reposition()
                })
        }
        // The hosting view resizes the panel itself when the card's fitting size
        // changes after the first measurement (a row's switch measures 18pt
        // narrower once it is in a window). That resize keeps the panel's left
        // edge, so a trailing-aligned card sat off its anchor until the next
        // layout pass moved it back.
        frameObservers.append(
            center.addObserver(forName: NSWindow.didResizeNotification, object: panel,
                               queue: nil) { [weak self] _ in
                self?.reposition()
            })
    }

    private func removeFrameObservers() {
        frameObservers.forEach(NotificationCenter.default.removeObserver)
        frameObservers.removeAll()
    }

    // MARK: - Click-away

    /// A click anywhere but the card takes the menu down — the one thing an
    /// `NSMenu` gives for free and a hand-built floating card does not. The panel
    /// can't become key (that's what keeps the caret in the prompt), so no
    /// resign-key event ever arrives to close it; watching the mouse is the way.
    /// Two monitors: `global` for clicks in other apps and on the desktop, `local`
    /// for clicks inside our own windows.
    private func installDismissMonitors() {
        guard clickMonitors.isEmpty else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            self?.dismiss(on: event, insideApp: false)
        }) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            self?.dismiss(on: event, insideApp: true)
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    private func removeDismissMonitors() {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors.removeAll()
    }

    /// A nested submenu's transparent shadow margin overlaps the parent card's
    /// right edge, so `ignoresMouseEvents` cannot stay `false` unconditionally.
    /// Leaving it unset makes macOS alpha-hit-test the clear panel, which lets
    /// scroll gestures over translucent glass fall through to the app behind it.
    /// Toggle `ignoresMouseEvents` explicitly from the pointer's position against
    /// the inset card rect: solid inside the card, pass-through in the margin.
    private func installNestedHoverMonitors() {
        guard hoverMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .scrollWheel]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            self?.updateNestedMouseAcceptance()
        }) {
            hoverMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.updateNestedMouseAcceptance()
            return event
        }) {
            hoverMonitors.append(local)
        }
    }

    private func removeNestedHoverMonitors() {
        hoverMonitors.forEach(NSEvent.removeMonitor)
        hoverMonitors.removeAll()
    }

    private func updateNestedMouseAcceptance() {
        guard let panel else { return }
        let f = panel.frame, inset = cardInsets
        let cardFrame = CGRect(x: f.minX + Self.shadowMargin, y: f.minY + inset.bottom,
                               width: f.width - 2 * Self.shadowMargin,
                               height: f.height - inset.top - inset.bottom)
        let inside = cardFrame.contains(NSEvent.mouseLocation)
        guard nestedAcceptsMouse != inside else { return }
        nestedAcceptsMouse = inside
        panel.ignoresMouseEvents = !inside
    }

    /// Take the menu down for a click that isn't part of using it. Two clicks are
    /// NOT that: one on the card (a row is being picked — it must land first, and
    /// closing here would pull the row out from under it), and one on the anchor
    /// this probe measures (the chip that opened the menu, or the prompt row whose
    /// command word the user is editing — dismissing there would wipe what they
    /// are mid-way through fixing).
    private func dismiss(on event: NSEvent, insideApp: Bool) {
        guard isOpen, let onDismiss else { return }
        if insideApp {
            if event.window === panel {
                // The panel is padded for the card's shadows. Its top padding
                // overlaps the chip that opened it, so treating the WHOLE panel
                // as menu content leaves an invisible sheet over the chip: a
                // second click lands in that sheet and can never toggle the menu
                // closed. Only the inset card itself is interactive; a click in
                // the transparent shadow gutter is click-away and dismisses.
                if let contentView = panel?.contentView {
                    let point = contentView.convert(event.locationInWindow, from: nil)
                    let cardBounds = cardRect(in: contentView)
                    if cardBounds.contains(point) { return }
                }
                onDismiss(true)
                return
            }
            if event.window === window,
               bounds.contains(convert(event.locationInWindow, from: nil)) { return }
            // A submenu hung off this card: a click there is a pick in this menu.
            if let clicked = event.window, let panel, clicked.parent === panel { return }
            // The model detail card rides beside this menu as a separate panel.
            // A click there is still using the menu.
            if ModelDetailPanel.shared.owns(event.window) { return }
        }
        onDismiss(insideApp)
    }

    /// Park the card just under the anchor, left edges flush (or centred on it).
    /// Runs on every apply and on every layout pass, so a growing prompt box (or
    /// the island re-laying out under it) carries the card with it instead of
    /// leaving it stranded mid-panel.
    private func reposition() {
        guard let panel, let hosting, let host = window else { return }
        let size = hosting.fittingSize
        let anchor = host.convertToScreen(convert(bounds, to: nil))
        let margin = Self.shadowMargin
        var origin: CGPoint
        if upperLeading {
            // Actual card bounds exclude `shadowMargin`: align their bottom-right
            // with the control's top-right. The card therefore opens above and to
            // the left while still belonging visually to the button, rather than
            // floating a full button-width too far left.
            origin = CGPoint(
                x: anchor.maxX - size.width + margin,
                y: anchor.maxY + Self.gap - cardInsets.bottom
            )
        } else if lowerTrailing {
            // Same trailing alignment, opening downward: the card's top-right
            // meets the control's bottom-right.
            origin = CGPoint(
                x: anchor.maxX - size.width + margin,
                y: anchor.minY - Self.gap - size.height + cardInsets.top
            )
            // It hangs to the control's left, so its submenus go left too.
            panel.opensLeft = true
        } else if trailing {
            // The anchor is a row inside a card; the card's edge is `cardPad`
            // further out.
            let inset = MenuCard.cardPad
            origin = CGPoint(
                x: anchor.maxX + inset + Self.gap - margin,
                y: anchor.maxY + inset - size.height + margin
            )
            // Left when the card it comes from already went left, or when the
            // right side of the display has no room.
            let noRoom = (host.screen ?? NSScreen.main).map {
                origin.x + size.width - margin > $0.visibleFrame.maxX - 8
            } ?? false
            let left = (host as? MenuCardPanel)?.opensLeft == true || noRoom
            if left {
                origin.x = anchor.minX - inset - Self.gap - size.width + margin
            }
            panel.opensLeft = left
        } else {
            origin = CGPoint(
                x: (centered ? anchor.midX - (size.width - margin * 2) / 2
                             : anchor.minX) - margin,
                y: anchor.minY - Self.gap - size.height + cardInsets.top
            )
        }
        // Never let it walk off the bottom of the display it's on.
        if let visible = (host.screen ?? NSScreen.main)?.visibleFrame {
            origin.y = max(origin.y, visible.minY + 8 - cardInsets.bottom)
            origin.y = min(origin.y, visible.maxY - size.height + cardInsets.top - 8)
            // Nor off either side — a chip near the island's edge would otherwise
            // hang its card half off the screen.
            origin.x = min(max(origin.x, visible.minX + 8 - margin),
                           visible.maxX - size.width + margin - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if grows {
            let body = hosting.convert(panel.convertFromScreen(anchor), from: nil)
            growGeometry = (body, cardRect(in: hosting))
            if let shadow = growShadow {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                shadow.shadowPath = shadowPath(p: 1, in: hosting)
                CATransaction.commit()
            }
        }
        updateNestedMouseAcceptance()
    }

    // MARK: - Grow (glass-popup.tsx `opening: 'grow'`)

    /// The padding around the card in its window, top and bottom: the shadow margin,
    /// plus `growRoom` on the anchor's side.
    private var cardInsets: (top: CGFloat, bottom: CGFloat) {
        let m = Self.shadowMargin
        return upperLeading ? (m, m + growRoom) : (m + growRoom, m)
    }

    /// The card's rect in `view` (the hosting view), without its padding.
    /// The grow shape at `p`, in the coordinates of `growShadow` (the layer of the card
    /// view's superview).
    private func shadowPath(p: Double, in view: NSView) -> CGPath? {
        guard let geo = growGeometry, let container = view.superview else { return nil }
        var (rect, r) = Self.growShape(p: p, body: geo.body, card: geo.card)
        r = min(r, rect.width / 2, rect.height / 2)
        rect = view.convert(rect, to: container)
        if container.isFlipped != (container.layer?.isGeometryFlipped ?? false) {
            rect.origin.y = container.bounds.height - rect.maxY
        }
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    private func cardRect(in view: NSView) -> CGRect {
        let b = view.bounds, i = cardInsets, m = Self.shadowMargin
        return CGRect(x: b.minX + m, y: b.minY + (view.isFlipped ? i.top : i.bottom),
                      width: max(b.width - 2 * m, 0), height: max(b.height - i.top - i.bottom, 0))
    }

    /// `LGGrow.frames`, the select menu's spring.
    private static func growFrames(from start: LGSpring, open: Bool) -> [LGSpring] {
        LGGrow.frames(from: start, open: open)
    }

    /// `LGGrow.shape`, in the hosting view.
    private static func growShape(p: Double, body: CGRect, card: CGRect) -> (rect: CGRect, radius: CGFloat) {
        LGGrow.shape(p: p, body: body, card: card)
    }

    /// Plays the grow on the card's layer as Core Animation keyframes (one per 120 Hz
    /// step of the spring): a mask in the growing shape, an edge along it, the card's
    /// glass coming in over the first 30% (MENU.frostTo) and its shadow as the shape
    /// leaves the anchor. The render server runs it; SwiftUI draws the card once.
    /// Returns how long it runs.
    @discardableResult
    private func playGrowMotion(on view: NSView, open: Bool) -> TimeInterval {
        guard let layer = view.layer, let geo = growGeometry else {
            playCardMotion(on: view, shown: open)
            return LGCardMotion.exitDuration
        }
        // Where the shape is now: part way through the opening, or open.
        var start = LGSpring(x: open ? 0 : 1, v: 0)
        if !open, let run = growRun {
            let i = Int((CACurrentMediaTime() - run.start) * 120)
            if i < run.frames.count { start = run.frames[max(i, 0)] }
        }
        let frames = Self.growFrames(from: start, open: open)
        if open { growRun = (CACurrentMediaTime(), frames) }
        growToken += 1
        let token = growToken

        // Layer space follows the view's unless AppKit did not flip the layer with it.
        let flip = view.isFlipped != layer.isGeometryFlipped
        let h = layer.bounds.height
        func shape(_ p: Double) -> (rect: CGRect, r: CGFloat) {
            var (rect, r) = Self.growShape(p: p, body: geo.body, card: geo.card)
            if flip { rect.origin.y = h - rect.maxY }
            r = min(r, rect.width / 2, rect.height / 2)
            return (rect, r)
        }
        func path(_ p: Double) -> CGPath {
            let (rect, r) = shape(p)
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let paths = frames.map { path($0.x) }
        let glass = frames.map { NSNumber(value: lgSmooth(LGMenu.frostFrom, max(LGMenu.frostTo, LGMenu.frostFrom + 0.01), lgClamp($0.x))) }
        // How far the shape stands out of the anchor: the card's shadow comes with it.
        let shade = frames.map { f -> NSNumber in
            let s = Self.growShape(p: f.x, body: geo.body, card: geo.card).rect
            let out = max(Double(s.width - geo.body.width), Double(s.height - geo.body.height)) / 2
            return NSNumber(value: lgSmooth(0, 48, 2 * out))
        }
        let duration = Double(max(frames.count - 1, 1)) / 120.0

        let mask = (layer.mask as? CAShapeLayer) ?? CAShapeLayer()
        mask.frame = layer.bounds
        mask.fillColor = NSColor.black.cgColor
        // The card's shadow is `growShadow`, outside the mask, along the same shape.
        let shadow = growShadow
        let shadowPaths = frames.compactMap { shadowPath(p: $0.x, in: view) }
        if let shadow, let host = shadow.superlayer {
            shadow.frame = host.bounds
            shadow.shadowOffset = CGSize(width: 0, height: (host.isGeometryFlipped ? 1 : -1) * LGSurfaceCardBackground<Rectangle>.shadowOffset)
            shadow.shadowOpacity = Float(LGSurfaceCardBackground<Rectangle>.shadowOpacity)
        }
        let edge = (layer.sublayers?.first { $0.name == "lgGrowEdge" } as? CAShapeLayer) ?? {
            let e = CAShapeLayer()
            e.name = "lgGrowEdge"
            e.fillColor = nil
            e.lineWidth = 1
            e.zPosition = 1000
            layer.addSublayer(e)
            return e
        }()
        edge.frame = layer.bounds
        edge.strokeColor = NSColor.white.withAlphaComponent(light ? 0.9 : 0.22).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = 1
        layer.removeAnimation(forKey: "lgCardMotion")
        layer.mask = mask
        mask.path = paths.last
        edge.path = paths.last
        shadow?.shadowPath = shadowPaths.last
        shadow?.opacity = shade.last?.floatValue ?? 1
        layer.opacity = glass.last?.floatValue ?? 1
        edge.opacity = glass.last?.floatValue ?? 1
        func keys(_ keyPath: String, _ values: [Any]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: keyPath)
            a.values = values
            a.duration = duration
            a.calculationMode = .linear
            if !open {
                a.fillMode = .forwards
                a.isRemovedOnCompletion = false
            }
            return a
        }
        CATransaction.setCompletionBlock { [weak self, weak layer, weak edge] in
            // Open and still: the card stands on its own (its own edge); the shadow stays.
            guard open, let self, self.growToken == token, let layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            edge?.removeFromSuperlayer()
            layer.mask = nil
            CATransaction.commit()
        }
        mask.add(keys("path", paths), forKey: "lgGrow")
        if let shadow, shadowPaths.count == frames.count {
            shadow.add(keys("shadowPath", shadowPaths), forKey: "lgGrow")
            shadow.add(keys("opacity", shade), forKey: "lgGrowShade")
        }
        edge.add(keys("path", paths), forKey: "lgGrow")
        edge.add(keys("opacity", glass), forKey: "lgGrowGlass")
        layer.add(keys("opacity", glass), forKey: "lgGrowGlass")
        CATransaction.commit()
        return duration
    }

    override func layout() {
        super.layout()
        if isOpen { reposition() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { closeMenu() } else if isOpen { reposition() }
    }

    // The probe is invisible chrome: it must never eat a click meant for the row
    // it is sitting behind.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The `/` command menu — a small floating card of plain words under the prompt.
///
/// Deliberately spare: one word per row, no icons, no descriptions, no shortcut
/// column. The whole menu is a completion list for what the user is already
/// typing, so the words ARE the content — anything else beside them is furniture
/// competing with the four things that matter. It sizes to its longest word and
/// hangs at the prompt's left edge, in the same Liquid Glass the manage menu
/// wears, so it reads as a card hovering over the panel rather than a new block
/// bolted into it.
///
/// Keyboard and pointer drive the SAME highlight (`model.slashHighlight`): ↑/↓
/// walk it, hover moves it under the cursor, Enter/Tab land it. One index, so the
/// row the eye is on is always the row Enter picks.
///
/// The card itself knows nothing about where it is drawn — `MenuCardWindow` puts it
/// in its own window.
struct SlashCommandMenu: View {
    @ObservedObject var model: NotchModel

    /// The chord that runs a row, when it has one. Only prompt shortcuts do — a
    /// `/` destination is a mode, not a globally bound key. Its name and its chord
    /// sit side by side (the card widens to fit both) rather than the chord
    /// truncating the name under it.
    static func chord(for match: NotchModel.SlashMatch) -> String? {
        switch match {
        case .shortcut(let shortcut): return shortcut.shortcut?.displayString
        case .skill: return "Skill"
        case .mode, .mention: return nil
        }
    }

    private static func symbol(for match: NotchModel.SlashMatch) -> String? {
        if case .mention(let command) = match { return command.symbol }
        return nil
    }

    private static func title(for match: NotchModel.SlashMatch) -> String {
        switch match {
        case .mode(let command): return command.title
        case .shortcut(let shortcut): return shortcut.displayName
        case .skill(let skill): return skill.displayName
        case .mention(let command): return command.title
        }
    }

    /// Measured off ALL the rows the menu can ever hold — modes, ready prompt
    /// shortcuts, and enabled skills — so the card holds still as the list filters
    /// down instead of breathing in and out per keystroke.
    private var cardWidth: CGFloat {
        if model.text.hasPrefix("@") {
            return MenuCard.width(titles: NotchModel.MentionCommand.allCases.map { ($0.title, nil) }, max: 260)
                + MenuCard.symbolWidth + 6
        }
        let modes = NotchModel.SlashCommand.allCases.map { ($0.title, String?.none) }
        let shortcuts = PromptShortcutStore.current.filter(\.isReady)
            .map { ($0.displayName, $0.shortcut?.displayString) }
        let skills = model.agentSkills.map { ($0.displayName, String?.some("Skill")) }
        return MenuCard.width(titles: modes + shortcuts + skills, max: 260)
    }

    private var menuHeight: CGFloat {
        let rows = min(model.slashMatches.count, 9)
        guard rows > 0 else { return 0 }
        return MenuCard.cardPad * 2
            + CGFloat(rows) * MenuCard.rowHeight
            + CGFloat(rows - 1) * MenuCard.rowSpacing
    }

    var body: some View {
        NotchScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                ForEach(Array(model.slashMatches.enumerated()), id: \.element.id) { index, match in
                    MenuCardRow(
                        title: Self.title(for: match),
                        symbol: Self.symbol(for: match),
                        accessory: Self.chord(for: match),
                        selected: index == model.slashHighlight,
                        onHoverIn: { model.slashHighlight = index },
                        action: {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                model.applySlashCommand(match)
                            }
                        }
                    )
                }
            }
            .padding(MenuCard.cardPad)
        }
        .frame(height: menuHeight)
        // Sized by its own words, pinned left under the caret — a menu, not a bar.
        // An explicit width rather than `fixedSize()`: under a fixed size every row
        // gets its IDEAL width, so the selected row's wash would stop at the end of
        // its own word instead of spanning the card.
        .frame(width: cardWidth, alignment: .leading)
    }
}

/// Unified threads replace the Ask|Agent glass pill with a plain mode word.
/// One click switches Chat ⇄ Agent; the word itself is the current destination,
/// "Chat" for the Ask destination.
private struct UnifiedComposeModeControl: View {
    @ObservedObject var model: NotchModel
    @State private var hovering = false

    /// Shared with the model name beside it, one step under the pill's label.
    static let fontSize: CGFloat = Tokens.TypeSize.meta

    private var title: String {
        if model.agentComposeActive { return L("hint.agent") }
        if model.issueMode { return L("hint.issue") }
        if let shortcut = model.promptShortcutMode { return shortcut.displayName }
        switch model.manualPanelOverride ?? .chat {
        case .chat:      return L("hint.chat")
        case .note:      return L("hint.capture")
        case .reminder:  return L("hint.remind") + model.submitLabelSuffix
        }
    }

    /// The destination colour (Ask blue, Agent purple, Capture amber), lifted
    /// for text on the dark glass. The + chip's wash behind it at rest, brighter
    /// on hover.
    private var ink: Color {
        if model.agentComposeActive { return Tokens.agentInk }
        return (model.manualPanelOverride ?? .chat).intentInk
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button {
            guard model.agentAvailable else { return }
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                model.applyComposeMode(model.agentComposeActive ? .ask : .agent)
            }
        } label: {
            Text(title)
                .sfFont(Self.fontSize, weight: .regular)
                .foregroundStyle(ink)
                .brightness(0.1)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(SmokedChipFill(shape: shape, hovering: hovering))
                .contentShape(shape)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(title)
    }
}

/// The persistent destination pill that anchors the bucket row — the panel's
/// one explicit top-level choice, and the ONE place where routing shows itself.
/// Its first half is the live destination: it reads "Ask" at rest and becomes
/// "Note" / "Remind · Daily" (mark and colour with it) the moment the classifier
/// — or Tab — points the line somewhere else. Its second half arms the
/// folder-scoped agent compose, and only exists where an agent CLI does.
///
/// Words in one glass capsule washed with the active side's colour — the
/// ManageFilterChip recipe: the selected word bright, the other dim, no thumb,
/// no divider; the wash alone says which side is live. A plain click is enough
/// of a gate because arming is inert — it only unfurls the chips row; a run
/// still needs a folder, a typed task, and an explicit Enter.
private struct BucketTogglePill: View {
    @ObservedObject var model: NotchModel

    /// The pill's whole geometry, as five constants: the mark's slot, the gap from
    /// the mark to its word, a word's leading padding, the soft edge its label is
    /// wiped open with, and the gap between the two words. Both the words AND the
    /// well below are laid out from these same numbers, which is what keeps the
    /// flip a single continuous move.
    ///
    /// `wipeSoft` is carved out of the word's trailing padding, so the label's clip
    /// ends in a fade instead of a razor cut without moving any outer measurement
    /// (`wordPad + wipeSoft + wordTrailPad` is 9 + 9).
    static let iconSlot: CGFloat = 18
    static let labelGap: CGFloat = 5
    static let wordPad: CGFloat = 9
    static let wipeSoft: CGFloat = 8
    static let wordTrailPad: CGFloat = wordPad - wipeSoft
    private static let wordGap: CGFloat = 2
    /// The glass capsule's own inset around the two words.
    static let sidePad: CGFloat = 3

    /// How wide the label's box is: the soft edge alone once the word is wiped
    /// shut, the gap plus the spelled-out word plus that edge when it is open.
    static func labelBoxWidth(_ title: String, spelled: Bool) -> CGFloat {
        spelled ? labelGap + BucketWord.labelWidth(title) + wipeSoft : wipeSoft
    }

    /// How wide a half is: always its mark, plus the spelled-out word when live.
    private static func wordWidth(_ title: String, spelled: Bool) -> CGFloat {
        wordPad + iconSlot + labelBoxWidth(title, spelled: spelled) + wordTrailPad
    }

    /// Where Enter sends the line right now, as far as the Ask half is concerned.
    /// An armed Agent bucket owns the line, so this half shows the face you'd get
    /// BACK by tapping it — the pinned mode, which is exactly what leaving the
    /// bucket restores (`setAgentBucket(false)`). Not a hard-coded Ask: that would
    /// advertise a destination tapping it wouldn't give you.
    static func destination(_ model: NotchModel) -> NotchModel.Panel {
        model.agentComposeActive ? (NotchModel.storedSubmitMode ?? .chat)
                                 : model.effectiveSubmitPanel
    }

    private var destination: NotchModel.Panel { Self.destination(model) }

    /// The Ask half's word — the destination *spelled out*: "Ask",
    /// "Capture · Note", "Capture · Reminder · Daily". This is the panel's one
    /// place where the routing shows itself; there is no ghost trailing the caret
    /// any more. Capture's two leaves share the noun and differ only in the dimmer
    /// suffix, so the pair reads as one destination with two landing places rather
    /// than two modes to pick between.
    static func askWord(_ model: NotchModel) -> String {
        switch destination(model) {
        case .chat:              return L("hint.ask")
        case .note, .reminder:   return L("hint.capture") + model.submitLabelSuffix
        }
    }

    private var askWord: String { Self.askWord(model) }

    /// …and its mark: bubble for Ask, one pencil for both faces of Capture. A
    /// second mark would make the two look like separate modes — whether it rings
    /// is the suffix's job to say, not a different icon's.
    private var askMark: PhosphorIcons.Mark {
        switch destination {
        case .chat:              return PhosphorIcons.messageCircle
        case .note, .reminder:   return PhosphorIcons.pencilLine
        }
    }

    var body: some View {
        let agentOn = model.agentComposeActive
        let ask = askWord, agent = L("hint.agent")
        HStack(spacing: Self.wordGap) {
            // `swapKey` is the destination CATEGORY, not the word: it's what the
            // mark and word roll on, so Ask⇄Note⇄Remind rolls while a
            // "Remind · Daily"→"Remind · Weekly" suffix edit doesn't (the same
            // distinction the field's rim pulse already draws).
            BucketWord(title: ask, icon: askMark, active: !agentOn,
                       swapKey: destination == .reminder ? .note : destination) {
                // Already on this half: click cycles Ask ⇄ Capture — the same
                // roll Tab already drives (`toggleSubmitPanel`). Coming back from
                // Agent just lands on the pinned face (`setAgentBucket(false)`).
                if agentOn {
                    model.setAgentBucket(false)
                } else {
                    model.toggleSubmitPanel()
                }
            }
            // The Agent half only exists where an agent CLI does. Without one the
            // pill is a single word — the live destination, and nothing to switch.
            if model.agentAvailable {
                // No key: the Agent half's face never changes, so it has nothing
                // to roll — it only ever wipes.
                BucketWord(title: agent, icon: PhosphorIcons.codeXml, active: agentOn,
                           swapKey: nil) {
                    model.setAgentBucket(true)
                }
            }
        }
        // Horizontal only (the words still stretch to the pill's 30pt height):
        // pins the row to exactly the width `wordWidth` computes, so a parent that
        // hands the pill extra room can never stretch a word out from under the
        // well below.
        .fixedSize(horizontal: true, vertical: false)
        // The active side sits in a recessed inner-shadow well — the pushed-in
        // "pin" look, so the live half reads as pressed into the glass rather than
        // just brighter. The 3pt inset matches the pill's 3pt horizontal padding,
        // so the well keeps an even margin to the glass on all four sides.
        //
        // ONE persistent shape behind BOTH words, positioned by the same word
        // arithmetic the words themselves are built from — not a per-word
        // background that inserts on one side and removes on the other, and not a
        // `matchedGeometryEffect` pair. Flipping the bucket just changes a width
        // and an offset, so the well GLIDES across and resizes on the pill's single
        // spring and can never disagree with the words it sits behind (the model
        // picker card's armed-row wash learned this the same way).
        .background(alignment: .leading) {
            Capsule(style: .continuous).fill(
                Color.white.opacity(0.17)
                    .shadow(.inner(color: .black.opacity(0.48), radius: 3, y: 1))
            )
            // A hairline top rim sells the recessed glass edge — the well reads as
            // a brighter, more solid pane than a barely-there wash.
            .overlay {
                Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
            }
            .frame(width: Self.wordWidth(agentOn ? agent : ask, spelled: true))
            .padding(.vertical, 3)
            .offset(x: agentOn ? Self.wordWidth(ask, spelled: false) + Self.wordGap : 0)
        }
        // Match the Recent disclosure chevron (IdleTrailingCluster's chipSize) so
        // the pill and the trailing dropdown line up on the row.
        .frame(height: Tokens.Control.chip)
        .padding(.horizontal, Self.sidePad)
        // The glass takes the DESTINATION's colour, not a fixed Ask blue: the pill
        // is the routing's face, so Capture ambers the capsule.
        .glassCapsule(in: Capsule(style: .continuous), brighter: false,
                      tint: agentOn ? Tokens.agentTint : destination.intentTint)
        // Fast and all but critically damped. A 30pt switch is not a panel: the
        // old 0.34/0.82 took ~300ms and arrived with a visible bounce, where the
        // tab bar this is modelled on settles a comparable move in ~175ms flat.
        // 0.26/0.86 lands at ~220ms with under half a point of overshoot — quick
        // enough to read as one snap, with just enough spring left to belong to
        // the rest of the panel. The same spring carries an Ask→Note→Remind word
        // change, so the capsule resizes on one curve either way.
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: agentOn)
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: ask)
        .accessibilityElement(children: .contain)
    }
}

/// One word of the bucket pill. Both halves carry their mark (the destination's —
/// bubble / pencil / bell — on the first, a code bracket `</>` for Agent); the
/// active one spells its name out beside it, the inactive one collapses to the bare
/// icon — dim, brightening on hover, the way over to the other side.
/// Clicking the active Ask half cycles Ask ⇄ Capture (same path as Tab); the
/// active Agent half stays a no-op — arming is cheap, re-arming is not a switch.
///
/// **The pill has two switches, so it has two axes.** Changing BUCKET
/// (Ask⇄Agent) is horizontal: the well glides, one word wipes open while the
/// other wipes shut. Changing DESTINATION (Ask⇄Note⇄Remind) doesn't move
/// between halves at all — it substitutes a face in place — so it gets the
/// vertical one: mark and word roll up together and the new pair rises from
/// below, while the capsule springs to the new word's width around them. Read
/// the two side by side and you can tell which switch fired without reading a
/// single glyph, which is the whole point of spending the second axis on it.
private struct BucketWord: View {
    var title: String
    var icon: PhosphorIcons.Mark
    var active: Bool
    /// What a *roll* is keyed on — the live destination for the Ask half, `nil`
    /// for the Agent half, whose face is fixed. Keyed on the category rather than
    /// `title` so the bell doesn't somersault when only the recurrence suffix
    /// changes; that edit stays a quiet cross-fade inside the word (see
    /// `contentTransition` below).
    var swapKey: NotchModel.Panel?
    var action: () -> Void

    @State private var hovering = false

    /// How far the outgoing face lifts and the incoming one rises from — small on
    /// purpose. This is a 30pt pill, not a page: past ~6pt the roll stops reading
    /// as a substitution and starts reading as something falling through the
    /// glass. 5pt is enough to give the swap a direction, and still lets a 15pt
    /// glyph travel inside `rollBox` without the clip biting it.
    private static let rollTravel: CGFloat = 5
    /// The vertical room the word's clip leaves for that travel: the 12pt line
    /// (~15pt tall) plus the roll on both sides. Sized here rather than left to
    /// the text's own height, because `.clipped()` would otherwise slice the
    /// rolling glyphs off at their own baseline box.
    private static let rollBox: CGFloat = 26

    /// The destination swap itself. Asymmetric for the same reason the wipe's ink
    /// is: share one curve and both faces sit at half opacity through the middle
    /// of the move, a double exposure. So the old face is gone in
    /// ~100ms, before it has travelled far, and the new one comes up just behind
    /// it. Up-and-out / up-and-in in one direction always: a wheel that turns one
    /// way reads as "the destination changed", where a reversible roll would keep
    /// promising an order the classifier doesn't actually walk in.
    private static let roll = AnyTransition.asymmetric(
        insertion: .offset(y: rollTravel).combined(with: .opacity)
            .animation(.easeOut(duration: 0.20).delay(0.04)),
        removal: .offset(y: -rollTravel).combined(with: .opacity)
            .animation(.easeIn(duration: 0.10))
    )

    /// The spelled-out word's exact width. `Font.sf` IS the system face, so
    /// `NSFont.systemFont` measures the very glyphs SwiftUI will draw — which turns
    /// the label into plain arithmetic instead of a geometry read that only settles
    /// a frame later, and hands the pill's well the SAME number this word is sized
    /// from. The +1 keeps the last glyph clear of the clip below.
    static func labelWidth(_ title: String) -> CGFloat {
        ceil(NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: Tokens.TypeSize.label, weight: .medium)]
        ).size().width) + 1
    }

    var body: some View {
        Button(action: action) {
            content
                .foregroundStyle(active || hovering ? Tokens.text3 : Tokens.text4)
                // Asymmetric on purpose: the word's trailing 8pt lives inside the
                // label's box as the wipe's falloff.
                .padding(.leading, BucketTogglePill.wordPad)
                .padding(.trailing, BucketTogglePill.wordTrailPad)
                // Fill the pill's full height so the well behind it can be inset a
                // uniform amount on every side, instead of being sized by the text
                // and floating with an uneven top/bottom margin.
                .frame(maxHeight: .infinity)
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        // No per-word `active` animation: the word's reveal and the dim⇄bright
        // colour change ride the pill's single spring (BucketTogglePill's
        // `.animation(value:)`), so both halves and the well move as one shot
        // rather than each easing on its own.
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }

    private var content: some View {
        // Nothing here is ever inserted or removed by the BUCKET flip — that's the
        // whole point. The mark is permanent on BOTH halves, and the word stays in
        // the tree too, revealed by an animatable WIDTH (0 ⇄ its measured width)
        // under a clip. So the switch is one continuous interpolation on the pill's
        // spring: the word wipes open beside its mark while the other wipes shut
        // and the well glides between them. A `if active { Text }` instead would
        // pop the label in and out of layout and leave the outgoing word fading
        // outside the flow — the desynced, un-"一镜到底" version of this.
        //
        // A DESTINATION change is the one thing that does swap identity, because
        // it has to: the mark is a Path and two paths can't interpolate. It stays
        // "one shot" by keeping both faces in the same slot (the ZStacks below)
        // and rolling them together on one curve — the horizontal geometry never
        // learns a swap happened, it just springs to the new word's width.
        //
        // The mark is bigger AND heavier than a menu glyph (15/2.0 → 1.25pt of
        // stroke, against the menu's 13/1.75 → 0.95pt), because it carries more: on
        // the inactive side, with the word wiped shut, it is the ONLY thing naming
        // the other half of the switch, and it does that at 40% ink instead of the
        // menu's 55%. `weight` is grid-relative, so holding it at 2.0 through the
        // size bump is what lets the stroke ride up with the glyph rather than
        // staying pinned to the set's thinner line — deliberate, not an oversight.
        // It takes the
        // active side's ink from the shared `foregroundStyle`, so a live mark is
        // exactly as bright as the word beside it.
        HStack(spacing: 0) {
            // Two different paths can't interpolate, so a destination change
            // (bubble→pencil→bell) swaps identity and ROLLS. The ZStack is what
            // makes that a substitution rather than a shove: identity-swapped
            // views both live in the layout while the transition runs, and side
            // by side in the HStack the outgoing mark would push the word along
            // in front of it.
            ZStack {
                PhosphorIcon(mark: icon, size: 15)
                    .id(swapKey)
                    .transition(Self.roll)
            }
            // Same air around the glyph the SF mark had (11pt in 14), scaled.
            .frame(minWidth: BucketTogglePill.iconSlot)
            ZStack(alignment: .leading) {
                Text(title)
                    .sfFont(Tokens.TypeSize.label, weight: .medium)
                    // Within ONE destination the word can still change — a
                    // recurrence suffix ("Remind · Daily"→"· Weekly"). Identity
                    // holds across that, so it cross-fades in place instead of
                    // rolling the whole word for an edit the routing didn't make.
                    .contentTransition(.opacity)
                    // Ideal width regardless of the frame below, so the wipe slides
                    // the clip across a fully-typeset word instead of re-wrapping it.
                    .fixedSize()
                    .padding(.leading, BucketTogglePill.labelGap)
                    // The ink is the ONE thing that does NOT ride the pill's spring.
                    // Sharing that curve leaves both words parked at half opacity
                    // through the middle of the flip — two ghosts, the exact
                    // opposite of one continuous shot. So the outgoing word is gone
                    // in ~70ms (before its box has travelled far) and the incoming
                    // one comes up just BEHIND the wipe front, never ahead of it.
                    //
                    // It lives INSIDE the rolled view on purpose: an
                    // `.animation(_:value:)` wrapping the `.transition` below would
                    // put the roll inside a second animation scope, and which curve
                    // won would then be SwiftUI's business rather than ours. Here
                    // the two switches own strictly separate modifiers.
                    .opacity(active ? 1 : 0)
                    .animation(active ? .easeOut(duration: 0.16).delay(0.04)
                                      : .easeIn(duration: 0.07),
                               value: active)
                    // …and the word rolls on the SAME key and the same beat as the
                    // mark beside it, so the pair leaves and arrives as one face.
                    .id(swapKey)
                    .transition(Self.roll)
            }
                // Width is the wipe's (springs with the destination's word length);
                // the height is the roll's headroom. Both words sit leading-aligned
                // inside it, so a roll never nudges the mark or the pill's rim.
                .frame(width: BucketTogglePill.labelBoxWidth(title, spelled: active),
                       height: Self.rollBox,
                       alignment: .leading)
                .clipped()
                // …and the front itself is a gradient, not a razor: the glyph
                // crossing it rises through the falloff instead of being sliced
                // down the middle. At rest the 8pt zone sits past the last glyph,
                // in the word's trailing padding, so a settled
                // label is fully opaque.
                .mask(alignment: .leading) {
                    HStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .black.opacity(0)],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: BucketTogglePill.wipeSoft)
                    }
                }
        }
    }
}

/// Presents a popover only once its anchor is standing still — and re-pins it
/// if the anchor moves underneath.
///
/// `.popover` on macOS is an NSPopover: it computes its screen position ONCE,
/// from the anchor's frame at presentation time, and never re-tracks SwiftUI
/// layout (the island animates entirely inside one hosting NSView, so AppKit
/// sees nothing move). Fire a picker mid-spring — ⌘⇧I pressed right on the
/// open edge, or a flag left armed while the body was unmounted — and the
/// card lands wherever the island happened to be that frame, its tail
/// visibly torn off the glass. The fix is temporal, not spatial: hold the
/// actual presentation until the anchor's global frame has been quiet for a
/// beat, and if the anchor slides under an open popover (the island
/// re-laying out, a chip growing on pick), drop and re-present so the tail
/// is glued again.
struct SettledPopover<PopContent: View>: ViewModifier {
    /// The caller's intent flag (usually a model @Published). `shown` is what
    /// the real `.popover` sees — it trails this by however long the anchor
    /// needs to stop moving, and reflects click-away dismissals back into it.
    @Binding var isPresented: Bool
    var arrowEdge: Edge
    @ViewBuilder var popoverContent: () -> PopContent

    @State private var shown = false
    /// True while `shown` is being cycled false→true to re-pin after an
    /// anchor move — tells the dismiss-sync below the drop wasn't the user's.
    @State private var regluing = false
    /// When the anchor's global frame last changed. `.distantPast` means "no
    /// move ever seen" — a settled anchor presents with zero added latency.
    @State private var lastMove = Date.distantPast

    /// How long the anchor must hold still to count as settled. The open
    /// spring (response 0.42) stops emitting layout deltas well inside this
    /// once its tail goes sub-pixel.
    private static var quiet: TimeInterval { 0.15 }

    init(isPresented: Binding<Bool>,
         arrowEdge: Edge = .bottom,
         @ViewBuilder popoverContent: @escaping () -> PopContent) {
        _isPresented = isPresented
        self.arrowEdge = arrowEdge
        self.popoverContent = popoverContent
    }

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in
                let frame = g.frame(in: .global)
                Color.clear
                    .onChange(of: frame) { old, new in
                        lastMove = Date()
                        // Anchor slid under an open popover — NSPopover won't
                        // follow, so re-pin once it settles. Sub-pixel layout
                        // jitter doesn't count; a real move does.
                        guard shown, !regluing,
                              abs(new.midX - old.midX) + abs(new.maxY - old.maxY) > 2
                        else { return }
                        regluing = true
                        shown = false
                        afterSettle {
                            shown = isPresented
                            regluing = false
                        }
                    }
            })
            .popover(isPresented: $shown, arrowEdge: arrowEdge) { popoverContent() }
            .onChange(of: isPresented) { _, wants in
                if wants {
                    afterSettle { if isPresented { shown = true } }
                } else {
                    shown = false
                }
            }
            // Click-away/Esc dismisses the NSPopover directly — reflect that
            // back into the intent flag so the model knows the card is gone.
            .onChange(of: shown) { _, s in
                if !s, !regluing, isPresented { isPresented = false }
            }
            // The intent flag can be armed while this view is unmounted (⌘⇧I
            // with the island closed leaves it set): present once the mount's
            // open spring lands. Seeding `lastMove` here is what makes the
            // gate wait — the spring's first frames haven't emitted a change
            // yet, and presenting on the mount frame is exactly the bug.
            .onAppear {
                guard isPresented else { return }
                lastMove = Date()
                afterSettle { if isPresented { shown = true } }
            }
    }

    /// Run `action` once the anchor has been still for `quiet`, checking on
    /// short hops (a spring's tail emits no "done" signal to observe). Gives
    /// up after ~1.2s and runs anyway — a continuously-reflowing body (a
    /// streaming answer) must not eat the popover entirely.
    private func afterSettle(_ action: @escaping () -> Void) {
        afterSettle(deadline: Date().addingTimeInterval(1.2), action)
    }

    private func afterSettle(deadline: Date, _ action: @escaping () -> Void) {
        let since = Date().timeIntervalSince(lastMove)
        if since >= Self.quiet || Date() >= deadline {
            action()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + (Self.quiet - since) + 0.02) {
                afterSettle(deadline: deadline, action)
            }
        }
    }
}

// MARK: - Main-thread reveal (Unified threads)

/// Hands the AppKit scroll view around it to `report` once it is in a window.
struct EnclosingScrollViewReporter: NSViewRepresentable {
    let report: (NSScrollView) -> Void

    final class Host: NSView {
        var report: ((NSScrollView) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let scroll = enclosingScrollView else { return }
            // The thread only scrolls vertically; a sideways trackpad swipe
            // must not rubber-band the bubbles left and right.
            scroll.horizontalScrollElasticity = .none
            scroll.hasHorizontalScroller = false
            report?(scroll)
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host(frame: .zero)
        host.report = report
        return host
    }

    func updateNSView(_ nsView: Host, context: Context) {
        nsView.report = report
    }
}

/// The result page's geometry for the thread a pull opens — what
/// `ThreadRevealTop` reaches at progress 1. See `NotchBody.revealTargets`.
fileprivate struct ThreadRevealTargets: Equatable {
    /// Room above the thread for the header row (0 when it floats over it).
    var headerSlot: CGFloat
    /// Height from the thread's top edge to the last turn's bottom.
    var viewport: CGFloat
    /// From the last turn's bottom to the follow-up row.
    var gap: CGFloat
    /// The top fade's length.
    var fade: CGFloat
}

/// What the reveal's thread is drawn from: its turns, and whether this
/// drawing is the one that reports the thread's height.
fileprivate struct RevealThreadKey: Equatable {
    var turns: [NotchModel.Turn]
    var measures: Bool
}

/// Geometry key for `revealThread`'s `onGeometryChange`: carrying `measures`
/// ensures flipping `false -> true` always reports the height even when a
/// single-turn thread has the same height as its resting peek.
fileprivate struct RevealMeasure: Equatable {
    var height: CGFloat
    var measures: Bool
}

/// A view that redraws only when `key` changes. The reveal hands its parts in
/// through these, so an animation frame — which recomputes the reveal's
/// geometry — doesn't re-run the bodies of everything inside it.
fileprivate struct RevealStill<Key: Equatable, Content: View>: View, Equatable {
    let key: Key
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    var body: some View { content() }
}

private func revealLerp(_ from: CGFloat, _ to: CGFloat, _ t: CGFloat) -> CGFloat {
    from + (to - from) * t
}

private func revealSmoothstep(_ from: CGFloat, _ to: CGFloat, _ x: CGFloat) -> CGFloat {
    let t = min(max((x - from) / (to - from), 0), 1)
    return t * t * (3 - 2 * t)
}

/// The thread above the idle prompt, from the peek (progress 0) to the result
/// page's thread area (progress 1), every value interpolated from the one
/// progress. It reads the progress from `ThreadPullLive`, so a pull frame
/// re-runs this view alone, not the page around it. The thread is laid
/// out at its full height and bottom-aligned in a viewport that grows with
/// the pull, so its last card stays put under the fingers and the turns
/// above it come into view.
fileprivate struct ThreadRevealTop<Header: View, Thread: View>: View {
    @ObservedObject var live: ThreadPullLive
    /// A pull is under way; at rest the reveal is the peek (progress 0).
    let active: Bool
    let targets: ThreadRevealTargets
    let peekHeight: CGFloat
    let peekGap: CGFloat
    /// The floating card's peek is shorter, so its fade is stronger.
    let floating: Bool
    let sideInset: CGFloat
    let showsHeader: Bool
    let header: Header
    let thread: Thread

    /// The peek's own fade (clear at the top to this at the bottom).
    private var peekAlpha: CGFloat { floating ? 0.65 : 0.85 }

    var body: some View {
        let p = active ? min(max(live.progress, 0), 1) : 0
        let viewportHeight = revealLerp(peekHeight, targets.viewport, p)
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: revealLerp(0, targets.headerSlot, p))
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: viewportHeight)
                .overlay(alignment: .bottomLeading) { thread }
                .clipped()
                .mask(ThreadRevealFade(height: viewportHeight,
                                       length: revealLerp(peekHeight, targets.fade, p),
                                       alpha: revealLerp(peekAlpha, 1, p)))
                .allowsHitTesting(false)
        }
        .padding(.bottom, revealLerp(peekGap, targets.gap, p))
        .overlay(alignment: .top) {
            if showsHeader {
                header
                    .opacity(p * p)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, sideInset * p)
    }
}

/// The reveal's opacity mask: clear at the top, ramping over `length` with a
/// smooth cubic ease-in-out curve to `alpha`, which holds to the bottom. Takes
/// `height` directly from `ThreadRevealTop` so it needs no `GeometryReader`
/// layout pass inside `.mask` on every 120Hz pull frame.
fileprivate struct ThreadRevealFade: View {
    let height: CGFloat
    let length: CGFloat
    let alpha: CGFloat

    var body: some View {
        let safeHeight = max(height, 1)
        let end = min(length / safeHeight, 1)
        let stops: [Gradient.Stop] = {
            guard length >= 0.5, end > 0 else {
                return [
                    .init(color: .black.opacity(alpha), location: 0),
                    .init(color: .black.opacity(alpha), location: 1),
                ]
            }
            let samples: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
            var result = samples.map { t -> Gradient.Stop in
                let eased = Double(t * t * (3 - 2 * t)) * Double(alpha)
                return .init(color: .black.opacity(eased), location: end * t)
            }
            if end < 1 {
                result.append(.init(color: .black.opacity(alpha), location: 1))
            }
            return result
        }()
        LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

/// The idle prompt + bucket row during a pull: they fade out while their box
/// shrinks to the follow-up row's height, and a still of the follow-up row
/// fades in at the box's bottom. At progress 0 it changes nothing.
fileprivate struct ThreadRevealBottom<StandIn: View>: ViewModifier {
    @ObservedObject var live: ThreadPullLive
    let active: Bool
    let restHeight: CGFloat
    let targetHeight: CGFloat
    let sideInset: CGFloat
    let standIn: StandIn

    func body(content: Content) -> some View {
        let p = active ? min(max(live.progress, 0), 1) : 0
        content
            .opacity(1 - revealSmoothstep(0, 0.55, p))
            .frame(height: p > 0 ? revealLerp(restHeight, targetHeight, p) : nil,
                   alignment: .top)
            .overlay(alignment: .bottom) {
                if p > 0 {
                    standIn
                        .opacity(revealSmoothstep(0.35, 1, p))
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, sideInset * p)
    }
}

/// The unified threads guide's invitation (`NotchModel.unifiedIntro`) in the
/// peek's slot: a message from Notchi drawn as an answer, Start, and × to
/// dismiss it.
private struct UnifiedIntroInvite: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AssistantTurnView(text: L("unifiedIntro.invite", NotchModel.unifiedIntroVersion),
                              showsFooterMetadata: false)
            HStack(spacing: 6) {
                GlassTextButton(title: L("unifiedIntro.start"),
                                tint: NotchModel.Panel.chat.intentTint) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.startUnifiedIntro()
                    }
                }
                GlassIconButton(systemName: "xmark", help: L("unifiedIntro.dismiss"),
                                size: Tokens.Control.header,
                                glyphSize: Tokens.TypeSize.caption,
                                showsTooltip: false) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        model.dismissUnifiedIntro()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
    }
}

/// The first-run guide's invitation (`NotchModel.welcomeGuide`), drawn like
/// `UnifiedIntroInvite`: a message from Notchi, Start, and × to dismiss it.
/// What is left of the free trial as a ring in the license passport's teal-green
/// palette: remaining fraction runs clockwise from 12 o'clock.
private struct TrialRing: View {
    let fraction: Double
    private static let size: CGFloat = 8
    private static let lineWidth: CGFloat = 1.4

    private var strokeGradient: LinearGradient {
        LinearGradient(colors: LicenseTeal.hues,
                       startPoint: .bottomLeading,
                       endPoint: .topTrailing)
    }

    var body: some View {
        let clamped = max(0, min(1, fraction))
        ZStack {
            Circle()
                .stroke(LicenseTeal.teal.opacity(0.24), lineWidth: Self.lineWidth)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(strokeGradient, style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: Self.size, height: Self.size)
    }
}

/// The license thanks in the invitation slot: Notchi's line alone. The
/// prompt stays under it; the slot goes back to the guide that was waiting
/// once the panel closes (`NotchModel.licenseThanksShowing`).
private struct LicenseThanksInvite: View {
    var body: some View {
        AssistantTurnView(text: L("license.thread.thanks"), showsFooterMetadata: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
    }
}

private struct WelcomeGuideInvite: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AssistantTurnView(text: L("welcome.invite"), showsFooterMetadata: false)
            HStack(spacing: 6) {
                GlassTextButton(title: L("unifiedIntro.start"),
                                tint: NotchModel.Panel.chat.intentTint) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.startWelcomeGuide()
                    }
                }
                GlassIconButton(systemName: "xmark", help: L("unifiedIntro.dismiss"),
                                size: Tokens.Control.header,
                                glyphSize: Tokens.TypeSize.caption,
                                showsTooltip: false) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        model.dismissWelcomeGuide()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
    }
}

/// The first-run guide's purchase card, drawn like a link card
/// (`LinkCardView`): a rounded card on the license surface, title over the
/// price. A click opens Settings on the license row, where Buy is.
struct WelcomeLicenseCard: View {
    @ObservedObject var model: NotchModel
    @ObservedObject private var license = NotchiLicense.shared
    @Environment(\.cardWidthFraction) private var cardWidthFraction
    @Environment(\.chatBubbleGlass) private var onDesktop
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)
        FractionWidthLayout(fraction: cardWidthFraction, hugs: true) {
            Button {
                license.wantsOffer = true
                model.settingsSection = InlineSettingsView.Section.model.rawValue
                model.openSettings()
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L(license.needsPurchase ? "license.offer.title" : "license.activated"))
                            .sfFont(Tokens.TypeSize.form, weight: .medium)
                            .foregroundStyle(Tokens.text1)
                            .lineLimit(1)
                        if license.needsPurchase {
                            HStack(spacing: 6) {
                                Text(license.offerPriceText)
                                    .monospacedDigit()
                                Text(license.offerTermsText)
                            }
                            .sfFont(Tokens.TypeSize.meta)
                            .foregroundStyle(Tokens.text3)
                            .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(icon: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Tokens.text3)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(minWidth: 220, alignment: .leading)
                .licenseChipSurface(shape, hovered: hovering)
                .clipShape(shape)
                .modifier(OptionalSmokedGlass(radius: ChatBubbleChrome.cardRadius, on: onDesktop))
                .contentShape(shape)
            }
            .buttonStyle(PlatePressStyle())
            .onHover { hovering = $0 }
        }
    }
}

/// An interactive first-run guide strip for Connectors or Channels: renders a
/// horizontal row of swipeable cards so the user can connect popular apps
/// directly inline (via `MCPConnectorAuth`) or jump into Telegram / Signal
/// setup without stacking a tall list inside the chat thread.
struct WelcomeSettingsLinkCard: View {
    @ObservedObject var model: NotchModel
    let card: NotchModel.WelcomeSettingsCard
    @ObservedObject private var auth = MCPConnectorAuth.shared
    @ObservedObject private var telegram = TelegramBridge.shared
    @ObservedObject private var signal = SignalBridge.shared
    @ObservedObject private var feishu = FeishuBridge.shared
    @Environment(\.chatBubbleGlass) private var onDesktop
    @State private var hoveringMore = false

    private static let featuredConnectorIDs = ["gmail", "googlecalendar", "slack", "github"]
    private static let tileHeight: CGFloat = 114

    private var featuredConnectors: [MCPConnector] {
        Self.featuredConnectorIDs.compactMap { MCPConnector.find($0) }
    }

    var body: some View {
        NotchScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                switch card {
                case .connect:
                    ForEach(featuredConnectors) { connector in
                        connectorTile(connector)
                    }
                    moreTile(title: L("welcome.card.connect.more")) {
                        model.settingsSection = InlineSettingsView.Section.connect.rawValue
                        model.openSettings()
                    }
                case .channels:
                    channelTile(
                        logo: "ConnectorLogo-telegram",
                        title: L("telegram.title"),
                        connected: { if case .connected = telegram.state { return true }; return false }()
                    ) {
                        model.settingsSection = InlineSettingsView.Section.channels.rawValue
                        model.openSettings()
                    }
                    channelTile(
                        logo: "ConnectorLogo-signal",
                        title: L("signal.title"),
                        connected: { if case .connected = signal.state { return true }; return false }()
                    ) {
                        model.settingsSection = InlineSettingsView.Section.channels.rawValue
                        model.openSettings()
                        if case .off = signal.state { signal.start() }
                    }
                    channelTile(
                        logo: "ConnectorLogo-feishu",
                        title: L("feishu.title"),
                        connected: { if case .connected = feishu.state { return true }; return false }()
                    ) {
                        model.settingsSection = InlineSettingsView.Section.channels.rawValue
                        model.openSettings()
                    }
                }
            }
            .padding(.vertical, 1)
        }
    }

    @ViewBuilder
    private func tileChrome<Content: View>(width: CGFloat, hovered: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)
        content()
            .padding(14)
            .frame(width: width, height: Self.tileHeight, alignment: .topLeading)
            .background(shape.fill(Color.white.opacity(hovered ? 0.12 : 0.08)))
            .overlay(shape.strokeBorder(Tokens.hairline, lineWidth: 1))
            .clipShape(shape)
            .modifier(OptionalSmokedGlass(radius: ChatBubbleChrome.cardRadius, on: onDesktop))
    }

    @ViewBuilder
    private func connectorTile(_ connector: MCPConnector) -> some View {
        let phase = auth.phase(connector.id)
        let isConnected = auth.connected.contains(connector.id)
        let isWaiting = auth.isWaiting(connector.id)

        tileChrome(width: 132) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Image("ConnectorLogo-\(connector.id)")
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    Spacer(minLength: 4)
                    if isConnected {
                        Image(icon: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Tokens.text2)
                            .padding(.top, 2)
                    }
                }

                Spacer(minLength: 8)

                Text(connector.title)
                    .sfFont(Tokens.TypeSize.form, weight: .medium)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)

                if case .code(let code) = phase {
                    Text(L("connector.code", code))
                        .sfFont(Tokens.TypeSize.caption)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                        .padding(.top, 2)
                } else if phase == .waiting {
                    Text(L("connector.waiting"))
                        .sfFont(Tokens.TypeSize.caption)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                        .padding(.top, 2)
                } else if case .failed(let message) = phase {
                    Text(message)
                        .sfFont(Tokens.TypeSize.caption)
                        .foregroundStyle(Tokens.danger)
                        .lineLimit(1)
                        .padding(.top, 2)
                }

                Spacer(minLength: 6)

                if isConnected {
                    Text(L("telegram.paired"))
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                } else if isWaiting {
                    actionPill(title: L("connector.cancel"), emphasized: false) {
                        auth.cancel()
                    }
                } else {
                    actionPill(title: L("connector.connect"), emphasized: true) {
                        auth.requestConnect(connector, fromChat: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func channelTile(logo: String, title: String, connected: Bool, action: @escaping () -> Void) -> some View {
        tileChrome(width: 144) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Image(logo)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    Spacer(minLength: 4)
                    if connected {
                        Image(icon: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Tokens.text2)
                            .padding(.top, 2)
                    }
                }

                Spacer(minLength: 8)

                Text(title)
                    .sfFont(Tokens.TypeSize.form, weight: .medium)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if connected {
                    Text(L("telegram.paired"))
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                } else {
                    actionPill(title: L("connector.connect"), emphasized: true, action: action)
                }
            }
        }
    }

    private func moreTile(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            tileChrome(width: 118, hovered: hoveringMore) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Image(icon: "ellipsis")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Tokens.text2)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.white.opacity(0.08)))
                        Spacer(minLength: 0)
                        Image(icon: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(hoveringMore ? Tokens.text2 : Tokens.text3)
                    }
                    Spacer(minLength: 0)
                    Text(title)
                        .sfFont(Tokens.TypeSize.meta, weight: .medium)
                        .foregroundStyle(hoveringMore ? Tokens.text1 : Tokens.text2)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous))
        }
        .buttonStyle(PlatePressStyle()).exemptsDoubleClickPin()
        .onHover { hoveringMore = $0 }
    }

    private func actionPill(title: String, emphasized: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .sfFont(Tokens.TypeSize.meta, weight: .medium)
                .foregroundStyle(emphasized ? Tokens.text1 : Tokens.text2)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(emphasized ? 0.14 : 0.08))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Tokens.hairline, lineWidth: 1)
                )
                .fixedSize()
        }
        .buttonStyle(PlatePressStyle()).exemptsDoubleClickPin()
    }
}

/// A silent, seamless looping video clip embedded in the first-run guide
/// (e.g. showing how clicking the menu bar icon drops down the chat card).
struct WelcomeMediaCard: View {
    let media: NotchModel.WelcomeMedia
    @Environment(\.chatBubbleGlass) private var onDesktop

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)
        let width: CGFloat = 240
        let height: CGFloat = round(width / media.aspectRatio)
        LoopingVideoView(resourceName: media.resourceName)
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Tokens.hairline, lineWidth: 1))
            .modifier(OptionalSmokedGlass(radius: ChatBubbleChrome.cardRadius, on: onDesktop))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LoopingVideoView: NSViewRepresentable {
    let resourceName: String

    final class PlayerHostView: NSView {
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
        private var playerLayer: AVPlayerLayer?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
        }

        required init?(coder: NSCoder) { nil }

        func load(resourceName: String) {
            guard player == nil,
                  let url = Bundle.main.url(forResource: resourceName, withExtension: "mp4") else { return }
            let item = AVPlayerItem(url: url)
            let queue = AVQueuePlayer()
            queue.isMuted = true
            queue.actionAtItemEnd = .none
            let looper = AVPlayerLooper(player: queue, templateItem: item)
            let pLayer = AVPlayerLayer(player: queue)
            pLayer.videoGravity = .resizeAspectFill
            pLayer.frame = bounds
            layer?.addSublayer(pLayer)
            self.player = queue
            self.looper = looper
            self.playerLayer = pLayer
            queue.play()
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer?.frame = bounds
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                player?.play()
            } else {
                player?.pause()
            }
        }
    }

    func makeNSView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.load(resourceName: resourceName)
        return view
    }

    func updateNSView(_ nsView: PlayerHostView, context: Context) {}

    static func dismantleNSView(_ nsView: PlayerHostView, coordinator: ()) {
        nsView.player?.pause()
        nsView.looper?.disableLooping()
        nsView.player = nil
        nsView.looper = nil
    }
}

/// One of the first-run guide's examples (`NotchModel.WelcomeExample`): a
/// question and the answer it would get, drawn with the thread's own bubble
/// and answer views so the answer carries its real marks ("Searched the web",
/// "Updated memory"). No frame of its own: a quiet "Example" above it, in the
/// "Based on what you copied" style, is what sets it apart. Inert: it is a
/// picture of an answer, not one the user had.
struct WelcomeExampleCard: View {
    let example: NotchModel.WelcomeExample
    /// The answer lands a beat after the question; until then Notchi's
    /// waiting eyes stand in its place, as in a real round.
    var showsAnswer = true
    /// The search example's link card lands a beat after its answer.
    var showsLink = true

    private var answer: String {
        guard showsLink, let link = example.link else { return example.answer }
        return example.answer + "\n\n" + link
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("welcome.example"))
                .sfFont(Tokens.TypeSize.meta)
                .tracking(0.2)
                .foregroundStyle(Tokens.text4)
                .padding(.leading, 12)   // matches the bubble's horizontal inset
            UserQuestionBubble(text: example.question)
            if showsAnswer, !example.reaction.isEmpty {
                ReactionChips(reactions: [], modelReactions: [example.reaction])
                    .padding(.top, ReactionChips.gap - 5)
                    .transition(ReactionChips.appear)
            }
            Group {
                if showsAnswer {
                    AssistantTurnView(text: answer,
                                      sources: example.sources,
                                      showsFooterMetadata: false,
                                      captures: example.captures)
                        .transition(.opacity.combined(with: .offset(y: 6)))
                } else {
                    ThinkingDots()
                        .padding(.leading, 2)
                        .transition(.opacity)
                }
            }
            .padding(.top, 9)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }
}

/// The first-run guide's choices under an offer, once it has landed and the
/// pause after it has passed: Turn on and Skip. Drawn like `UnifiedIntroEnd`.
private struct WelcomeGuideChoices: View {
    @ObservedObject var model: NotchModel
    let answerID: UUID
    @ObservedObject private var pacer = BubblePacer.shared

    var body: some View {
        if !pacer.typing(answerID),
           !(model.turns.first(where: { $0.id == answerID })?.streaming ?? true) {
            if model.welcomeGuide?.choicesShownFor == answerID {
                choices
            } else {
                Color.clear
                    .frame(height: 0)
                    .task(id: answerID) {
                        try? await Task.sleep(for: .seconds(NotchModel.unifiedIntroEndPause))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.3)) {
                            model.showWelcomeChoices(answerID)
                        }
                    }
            }
        }
    }

    private var choices: some View {
        HStack(spacing: 8) {
            GlassTextButton(title: L("welcome.turnOn"),
                            fontSize: Tokens.TypeSize.form,
                            tint: NotchModel.Panel.chat.intentTint) {
                act { model.answerWelcomeOffer(turnOn: true) }
            }
            GlassTextButton(title: L("welcome.skip"),
                            fontSize: Tokens.TypeSize.form) {
                act { model.answerWelcomeOffer(turnOn: false) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    private func act(_ change: @escaping () -> Void) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { change() }
    }
}

/// The Auto retirement guide's invitation (`NotchModel.autoRetire`), drawn
/// like `UnifiedIntroInvite`: a message from Notchi, Continue, and ×.
private struct AutoRetireInvite: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AssistantTurnView(text: L("autoRetire.invite"), showsFooterMetadata: false)
            HStack(spacing: 6) {
                GlassTextButton(title: L("autoRetire.continue"),
                                tint: NotchModel.Panel.chat.intentTint) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.startAutoRetire()
                    }
                }
                GlassIconButton(systemName: "xmark", help: L("unifiedIntro.dismiss"),
                                size: Tokens.Control.header,
                                glyphSize: Tokens.TypeSize.caption,
                                showsTooltip: false) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        model.dismissAutoRetire()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
    }
}

/// The Auto retirement guide's choices under its answer, once the last
/// bubble has landed: the card to the pricing page, then a button per model,
/// a sale's tag inside its button. Drawn like `UnifiedIntroEnd`.
private struct AutoRetireEnd: View {
    @ObservedObject var model: NotchModel
    let answerID: UUID
    @ObservedObject private var pacer = BubblePacer.shared

    var body: some View {
        if !pacer.typing(answerID),
           !(model.turns.first(where: { $0.id == answerID })?.streaming ?? true) {
            if model.autoRetire?.endShownFor == answerID {
                choices
            } else {
                Color.clear
                    .frame(height: 0)
                    .task(id: answerID) {
                        try? await Task.sleep(for: .seconds(NotchModel.unifiedIntroEndPause))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.3)) {
                            model.showAutoRetireEnd(answerID)
                        }
                    }
            }
        }
    }

    private var choices: some View {
        // A sale line on either card keeps the same line, empty, on the other,
        // so the two stand the same height.
        let saleLine = NotchModel.autoRetireModels.contains {
            AutoRetireModelCard.pricing(for: $0)?.saleLine != nil
        }
        return HStack(alignment: .top, spacing: 8) {
            ForEach(NotchModel.autoRetireModels, id: \.self) { id in
                AutoRetireModelCard(modelID: id, reservesSaleLine: saleLine) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        model.finishAutoRetire(id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }
}

/// One model the Auto retirement guide offers, drawn like
/// `UnifiedIntroLearnMoreCard`: the name, what a million tokens in and out
/// cost (the model detail card's price line) and any sale under it, the
/// model's mark on the right. A click makes it the default.
private struct AutoRetireModelCard: View {
    let modelID: String
    /// Draw the sale line's height when this model has no sale.
    var reservesSaleLine = false
    let action: () -> Void
    @State private var hovering = false

    static func pricing(for id: String) -> ModelCatalog.ModelList.Entry.NotchiPricing? {
        ModelCatalogStore.shared.liveByProvider[.nono]?
            .first(where: { $0.id == id })?.notchiPricing
    }

    private var pricing: ModelCatalog.ModelList.Entry.NotchiPricing? { Self.pricing(for: modelID) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(NotchModel.autoRetireName(modelID))
                        .sfFont(Tokens.TypeSize.label, weight: .semibold)
                        .foregroundStyle(Tokens.text1)
                        .lineLimit(1)
                    if let pricing {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            price(L("nono.pricing.in"), pricing.inputPerMTok)
                            Text("·").foregroundStyle(Tokens.text4)
                            price(L("nono.pricing.out"), pricing.outputPerMTok)
                            Text("/M").foregroundStyle(Tokens.text4)
                        }
                        .sfFont(Tokens.TypeSize.meta)
                        .lineLimit(1)
                        if let sale = pricing.saleLine {
                            Text(sale)
                                .sfFont(Tokens.TypeSize.meta)
                                .foregroundStyle(Tokens.sale.opacity(0.85))
                                .lineLimit(1)
                        } else if reservesSaleLine {
                            Text(" ")
                                .sfFont(Tokens.TypeSize.meta)
                                .accessibilityHidden(true)
                        }
                    }
                }
                VendorLogo(vendor: ModelRatings.vendor(for: modelID, provider: .nono),
                           fallback: modelID)
                    .frame(width: 16, height: 16)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize()
            .recessedSurface(in: shape, lit: hovering)
            .contentShape(shape)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }

    private func price(_ title: String, _ usd: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title).foregroundStyle(Tokens.text3)
            if usd == 0 {
                FreeTag()
            } else {
                InlineSettingsView.moneyText(usd, size: Tokens.TypeSize.label)
                    .foregroundStyle(Tokens.text1)
                    .monospacedDigit()
            }
        }
    }
}

/// A feature nudge's invitation (`NotchModel.featureNudge`), drawn like
/// `UnifiedIntroInvite`: a message from Notchi, the confirm button, and × to
/// decline.
private struct FeatureNudgeInvite: View {
    @ObservedObject var model: NotchModel
    let nudge: NotchModel.FeatureNudge

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AssistantTurnView(text: nudge.invite, showsFooterMetadata: false)
            HStack(spacing: 6) {
                GlassTextButton(title: nudge.confirm,
                                tint: NotchModel.Panel.chat.intentTint) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.startFeatureNudge()
                    }
                }
                GlassIconButton(systemName: "xmark", help: L("unifiedIntro.dismiss"),
                                size: Tokens.Control.header,
                                glyphSize: Tokens.TypeSize.caption,
                                showsTooltip: false) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        model.dismissFeatureNudge()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
    }
}

/// The guide's choices under its newest bubble, once that bubble has landed:
/// End tour, End tour on the previous model, and going back to separate
/// threads while that is still on.
private struct UnifiedIntroEnd: View {
    @ObservedObject var model: NotchModel
    let answerID: UUID
    let offersSeparate: Bool
    let previousName: String?
    @ObservedObject private var pacer = BubblePacer.shared

    var body: some View {
        if !pacer.typing(answerID),
           !(model.turns.first(where: { $0.id == answerID })?.streaming ?? true) {
            if model.unifiedIntro?.endShownFor == answerID {
                choices
            } else {
                // Held back for a pause after the last bubble, so the choices
                // do not land together with it.
                Color.clear
                    .frame(height: 0)
                    .task(id: answerID) {
                        try? await Task.sleep(for: .seconds(NotchModel.unifiedIntroEndPause))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.3)) {
                            model.showUnifiedIntroEnd(answerID)
                        }
                    }
            }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 10) {
            if offersSeparate {
                UnifiedIntroLearnMoreCard {
                    model.settingsSection = InlineSettingsView.Section.pricing.rawValue
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        model.openSettings()
                    }
                }
                .padding(.bottom, 4)
            }
            HStack(spacing: 8) {
                GlassTextButton(title: L("unifiedIntro.end"),
                                fontSize: Tokens.TypeSize.form,
                                tint: NotchModel.Panel.chat.intentTint) { finish(.end) }
                if let previousName {
                    GlassTextButton(title: L("unifiedIntro.endKeeping", previousName),
                                    fontSize: Tokens.TypeSize.form) { finish(.previous) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    private func finish(_ ending: NotchModel.UnifiedIntroEnding) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
            model.finishUnifiedIntro(ending)
        }
    }
}

/// A small option under End tour: plain text at regular weight, the quiet
/// button's ink.
private struct UnifiedIntroOption: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                .lineLimit(1)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// The guide's card to Settings' Models and pricing page, drawn like the
/// compact link card at the width of its text: the title and "Settings" on
/// the left, the model's mark on the right.
private struct UnifiedIntroLearnMoreCard: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("unifiedIntro.learnMore", NotchModel.unifiedIntroAutoName))
                        .sfFont(Tokens.TypeSize.label, weight: .semibold)
                        .foregroundStyle(Tokens.text1)
                        .lineLimit(1)
                    Text(L("settings.title"))
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                }
                VendorLogo(vendor: ModelRatings.vendor(for: NotchModel.unifiedIntroAutoModel,
                                                       provider: .nono),
                           fallback: NotchModel.unifiedIntroAutoModel)
                    .frame(width: 16, height: 16)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize()
            .recessedSurface(in: shape, lit: hovering)
            .contentShape(shape)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// Owns the side-page drawer's observation of `SidePageStore` so opening or
/// closing a sub-thread never re-evaluates `NotchBody` or the main thread.
///
/// Mounts offscreen first, then drives a single continuous spring on offset
/// and opacity so first-frame layout never eats the opening animation.
private struct SidePageOverlay: View {
    let model: NotchModel
    @ObservedObject var sidePage: NotchModel.SidePageStore
    let floating: Bool
    let trailingPad: CGFloat
    let topPad: CGFloat
    let bottomPad: CGFloat
    let copies: () -> AnyView
    let subThread: (UUID) -> AnyView

    @State private var mounted = false
    @State private var presented = false
    @State private var unmountGeneration = 0

    private static let openSpring = Animation.spring(response: 0.38, dampingFraction: 0.90)
    private static let closeSpring = Animation.spring(response: 0.34, dampingFraction: 0.92)

    var body: some View {
        GeometryReader { geo in
            if mounted {
                let drawerWidth = geo.size.width * ((floating || sidePage.activeSubThreadID != nil) ? 0.75 : 0.58)
                ZStack(alignment: .trailing) {
                    Color.black.opacity(presented ? 0.14 : 0)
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
                        subThread: subThread
                    )
                    .frame(width: drawerWidth)
                    .offset(x: presented ? 0 : drawerWidth + SidePageChrome.edgeFade)
                    .opacity(presented ? 1 : 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipped()
        .padding(.trailing, -trailingPad)
        .padding(.top, -topPad)
        .padding(.bottom, -bottomPad)
        .allowsHitTesting(sidePage.isOpen)
        .onAppear {
            if sidePage.isOpen {
                mounted = true
                presented = true
            }
        }
        .onChange(of: sidePage.isOpen) { _, open in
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
                    guard unmountGeneration == gen, sidePage.isOpen else { return }
                    withAnimation(Self.openSpring) {
                        presented = true
                    }
                }
            } else {
                withAnimation(Self.closeSpring) {
                    presented = false
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                    guard unmountGeneration == gen, !sidePage.isOpen else { return }
                    mounted = false
                }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.90), value: sidePage.activeSubThreadID)
    }
}

/// The result page's right column, opened from the header's ⋯: every loop,
/// Ask and agent, with a switch that stops or resumes it.
struct RoutinesPanel: View {
    @ObservedObject private var chatLoops = ChatLoopManager.shared
    @ObservedObject private var agentManager = AgentTaskManager.shared
    @ObservedObject private var pages = PagesService.shared
    @State private var copiedPageSlug: String?
    @State private var artifactsExpanded = true
    private enum MailRoute: Equatable {
        case inbox
        case message(NotchiMailbox.InboxItem, fromInbox: Bool)
    }

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var mailbox = NotchiMailbox.shared
    @State private var mailExpanded = true
    @State private var mailRoute: MailRoute?
    @State private var loadedMail: NotchiMailbox.Message?
    @State private var mailLoading = false

    /// Threads, or Code-thread.
    var tab: NotchModel.SidePageTab
    var model: NotchModel
    @ObservedObject var sidePage: NotchModel.SidePageStore
    var onClose: () -> Void
    /// The copy thread's content, drawn by `NotchBody` (it reads the
    /// thread the way the result page does).
    var copies: () -> AnyView
    /// A specific sub-thread's conversation, drawn inside this side drawer.
    var subThread: (UUID) -> AnyView
    /// Drawn on the menu bar chat's card, which has its own glass and
    /// follows the system appearance (`SidePageChrome.onCard`).
    var onCard = false
    /// A column of the Notchi window beside the conversation: no veil of its
    /// own (the window's material is under it) and no room kept for the
    /// header chips, which stand in the window's titlebar.
    var docked = false
    /// On the card: the bubbles' share of the column (`cardWidthFraction`).
    @Environment(\.cardWidthFraction) private var cardFraction


    /// The Threads page: the title and ×, then published Websites as a
    /// compact strip above one list of every sub-thread, the repeating ones
    /// with their schedule and switch. Inside a thread: that thread.
    /// Shared across both the Notch panel and Menu Bar Chat overlay.
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let subID = sidePage.activeSubThreadID {
                subThreadHead(model.subThreadTitle(for: subID) ?? L("copyThread.tab"),
                              routine: ScheduledRoutine.on(thread: subID))
                // A task's proposal, above its conversation, updating live.
                TaskProposalList(target: subID)
                // The page is already narrow: bubbles take its full width.
                subThread(subID)
                    .environment(\.cardWidthFraction, 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if let route = mailRoute {
                switch route {
                case .inbox:
                    mailInboxHead
                    mailInboxBody
                case .message(let item, let fromInbox):
                    mailMessageHead(item, fromInbox: fromInbox)
                    MailboxReaderView(
                        item: item,
                        message: loadedMail?.id == item.id ? loadedMail : mailbox.cachedMessage(item.id),
                        loading: mailLoading && loadedMail?.id != item.id,
                        dateLabel: websiteRelativeTime(item.receivedAt)
                    )
                }
            } else {
                threadsHead
                if tab == .codeThreads {
                    SubThreadList(model: model, code: true, onCard: false, onOpen: onClose)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    threadsSidebarBody
                }
            }
        }
        .modifier(SidePageChrome(onCard: onCard, docked: docked))
        .onChange(of: tab) { _ in
            mailRoute = nil
        }
    }

    /// The page's title, leaving trailing room for the existing pin + sidebar
    /// cluster that remains in place above the drawer.
    private var threadsHead: some View {
        HStack(spacing: 8) {
            Text(L("copyThread.tab"))
                .sfFont(Tokens.TypeSize.label, weight: .medium)
                .foregroundStyle(Tokens.text1)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 8)
        .padding(.trailing, docked ? 8 : 76)
        .frame(height: 30)
    }


    /// Threads tab body: collapsible Websites (Artifacts) horizontal strip at the
    /// top, followed by the sub-thread list underneath, scrolling together.
    private var threadsSidebarBody: some View {
        SubThreadList(
            model: model,
            code: false,
            onCard: false,
            header: threadsHeader,
            onOpen: onClose
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task {
            await pages.refreshList()
        }
        .task {
            while !Task.isCancelled {
                await mailbox.refreshInbox()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    /// Pages, then Email, above the threads.
    private var threadsHeader: AnyView? {
        let showPages = !pages.pages.isEmpty
        let showMail = !mailbox.inbox.isEmpty
        guard showPages || showMail else { return nil }
        return AnyView(VStack(alignment: .leading, spacing: 12) {
            if showPages { artifactsStrip }
            if showMail { mailStrip }
        })
    }

    /// Compact horizontal inbox strip under Web pages: fixed-width email cards
    /// that match the horizontal rhythm of `artifactsStrip` above instead of
    /// stretching across the full drawer width. Clicking any card pushes into
    /// the full-drawer reader; "View all" opens the full inbox list.
    private var mailStrip: some View {
        let previewLimit = 6
        let preview = Array(mailbox.inbox.prefix(previewLimit))
        let hasMore = mailbox.inbox.count > previewLimit

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        mailExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(mailbox.status?.address ?? L("mail.title"))
                            .sfFont(Tokens.TypeSize.meta, weight: .medium)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("(\(mailbox.inbox.count))")
                            .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                            .foregroundStyle(Tokens.text4)
                        Image(icon: mailExpanded ? "chevron.down" : "chevron.right")
                            .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    }
                    .foregroundStyle(Tokens.text3)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()

                Spacer(minLength: 4)

                if hasMore {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            mailRoute = .inbox
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(L("mail.viewAll"))
                                .sfFont(Tokens.TypeSize.caption, weight: .medium)
                            Image(icon: "chevron.right")
                                .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                        }
                        .foregroundStyle(Tokens.text3)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                }
            }

            if mailExpanded {
                NotchScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(preview) { item in
                            MailboxCompactCard(
                                item: item,
                                dateLabel: websiteRelativeTime(item.receivedAt)
                            ) {
                                openMailItem(item, fromInbox: false)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .frame(height: 62)
                .transition(.opacity)
            }
        }
    }

    private var mailInboxHead: some View {
        HStack(spacing: 8) {
            SidePageBackButton {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    mailRoute = nil
                }
            }
            HStack(spacing: 5) {
                Text(mailbox.status?.address ?? L("mail.title"))
                    .sfFont(Tokens.TypeSize.label, weight: .medium)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("(\(mailbox.inbox.count))")
                    .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                    .foregroundStyle(Tokens.text4)
            }
            Spacer(minLength: 0)
        }
        .padding(.trailing, docked ? 8 : 76)
        .frame(minHeight: 30)
    }

    private var mailInboxBody: some View {
        NotchScrollView(fade: .auto(start: 14, end: 18)) {
            LazyVStack(spacing: 2) {
                ForEach(mailbox.inbox) { item in
                    MailboxRow(item: item,
                               dateLabel: websiteRelativeTime(item.receivedAt),
                               grouped: false) {
                        openMailItem(item, fromInbox: true)
                    }
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func mailMessageHead(_ item: NotchiMailbox.InboxItem, fromInbox: Bool) -> some View {
        let index = mailbox.inbox.firstIndex(where: { $0.id == item.id })
        let canPrev = (index ?? 0) > 0
        let canNext = index.map { $0 + 1 < mailbox.inbox.count } ?? false
        let senderTitle = item.from.name.isEmpty ? item.from.address : item.from.name

        return HStack(spacing: 6) {
            SidePageBackButton {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    mailRoute = fromInbox ? .inbox : nil
                }
            }
            Text(senderTitle)
                .sfFont(Tokens.TypeSize.label, weight: .medium)
                .foregroundStyle(Tokens.text1)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if mailbox.inbox.count > 1 {
                HStack(spacing: 2) {
                    mailStepButton("chevron.up", enabled: canPrev) {
                        stepMail(-1, fromInbox: fromInbox)
                    }
                    mailStepButton("chevron.down", enabled: canNext) {
                        stepMail(1, fromInbox: fromInbox)
                    }
                }
            }
        }
        .padding(.trailing, docked ? 8 : 76)
        .frame(minHeight: 30)
    }

    private func mailStepButton(_ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(icon: icon)
                .sfFont(Tokens.TypeSize.caption, weight: .semibold)
                .foregroundStyle(enabled ? Tokens.text2 : Tokens.text4.opacity(0.45))
                .frame(width: 22, height: 22)
                .background(Circle().fill(enabled ? Tokens.recessFill : Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .disabled(!enabled)
    }

    private func openMailItem(_ item: NotchiMailbox.InboxItem, fromInbox: Bool) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            mailRoute = .message(item, fromInbox: fromInbox)
        }
        if let cached = mailbox.cachedMessage(item.id) {
            loadedMail = cached
            mailLoading = false
            return
        }
        loadedMail = nil
        mailLoading = true
        let targetID = item.id
        Task {
            let fetched = await mailbox.message(targetID)
            if case .message(let current, _) = mailRoute, current.id == targetID {
                loadedMail = fetched
                mailLoading = false
            }
        }
    }

    private func stepMail(_ delta: Int, fromInbox: Bool) {
        guard case .message(let current, _) = mailRoute,
              let idx = mailbox.inbox.firstIndex(where: { $0.id == current.id }) else { return }
        let next = idx + delta
        guard mailbox.inbox.indices.contains(next) else { return }
        openMailItem(mailbox.inbox[next], fromInbox: fromInbox)
    }

    /// Compact horizontal Artifacts strip of published Pages above Threads,
    /// reusing `NotchiPageCard` in compact mode.
    private var artifactsStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    artifactsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Text(L("pages.title"))
                        .sfFont(Tokens.TypeSize.meta, weight: .medium)
                    Text("(\(pages.pages.count))")
                        .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                        .foregroundStyle(Tokens.text4)
                    Image(icon: artifactsExpanded ? "chevron.down" : "chevron.right")
                        .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                }
                .foregroundStyle(Tokens.text3)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()

            if artifactsExpanded {
                NotchScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(pages.pages) { page in
                            artifactCard(page)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .frame(height: 102)
                .transition(.opacity)
            }
        }
    }

    private func artifactCard(_ page: PagesService.PageSummary) -> some View {
        let updated = websiteRelativeTime(page.updatedAt)
        return PagesLibraryCard(
            page: page,
            dateLabel: updated,
            isCopied: copiedPageSlug == page.slug,
            isBusy: false,
            compact: true,
            onOpen: {
                if let url = page.pageURL { PagesService.shared.open(url) }
            },
            onCopyLink: {
                Task { await PagesService.shared.copyLink(page) }
                copiedPageSlug = page.slug
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if copiedPageSlug == page.slug { copiedPageSlug = nil }
                }
            },
            onToggleVisibility: { isPublic in
                Task { try? await PagesService.shared.setVisibility(slug: page.slug, isPublic: isPublic) }
            },
            onDelete: {
                Task { try? await PagesService.shared.delete(slug: page.slug) }
            }
        )
        .frame(width: 142)
        .liquidGlassContextMenu(entries: { websiteMenuEntries(page) }, fallback: { EmptyView() })
    }

    /// Header when viewing a specific sub-thread inside the right-side drawer:
    /// `<` returns to the thread list, `×` closes the drawer. A thread that
    /// repeats shows its schedule under the title and the switch that stops
    /// or resumes it.
    private func subThreadHead(_ title: String, routine: ScheduledRoutine?) -> some View {
        HStack(spacing: 8) {
            SidePageBackButton {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    sidePage.activeSubThreadID = nil
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .sfFont(Tokens.TypeSize.label, weight: .medium)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let routine {
                    ScheduledRoutine.ScheduleLine(routine: routine)
                }
            }
            Spacer(minLength: 0)
            if let routine {
                ScheduledRoutine.Switch(routine: routine)
            }
        }
        .padding(.trailing, docked ? 8 : 76)
        .frame(minHeight: 30)
    }


    /// A list page on the menu bar card: one menu card in the bubbles'
    /// column, left-aligned with the composer, its caption and × on the first
    /// line and the rows under it as menu rows. Hugs its rows; scrolls once
    /// they pass the page's height.
    private func cardListPage<List: View>(_ title: String,
                                          @ViewBuilder list: () -> List) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text(title).captionLabel()
                Spacer(minLength: 0)
                SidePageCloseButton(action: onClose)
            }
            .frame(height: MenuCard.rowHeight)
            .padding(.leading, MenuCard.rowPad)
            .padding(.trailing, 2)
            list()
        }
        .padding(MenuCard.cardPad)
        // The gaps between rows take the wheel too, instead of passing it to
        // the window underneath (the messages' own backing in `MenuBarChat`).
        .background(RoundedRectangle(cornerRadius: MenuCard.radius, style: .continuous)
            .fill(Color.black.opacity(0.001)))
        .smokedGlass(radius: MenuCard.radius)
        .frame(width: NotchMetrics.chatWidth * cardFraction, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// A section's caption, the panel's group-heading style, and on the
    /// first one the ×.
    private func sectionHead(_ title: String, closes: Bool) -> some View {
        let head = HStack(spacing: 0) {
            Text(title).captionLabel()
            Spacer(minLength: 0)
            if closes { SidePageCloseButton(action: onClose) }
        }
        .frame(height: closes ? 24 : nil)
        return Group {
            if onCard {
                // The card's bubble glass, as a pill.
                head
                    .padding(.leading, ChatBubbleChrome.glassHorizontalPad)
                    .padding(.trailing, 8)
                    .padding(.vertical, 6)
                    .smokedGlass(radius: 18)
                    .frame(width: NotchMetrics.chatWidth * cardFraction)
            } else {
                head
            }
        }
    }

    // MARK: - Websites tab

    @ViewBuilder
    private var websitesBody: some View {
        if pages.loading && pages.pages.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pages.pages.isEmpty {
            Text("No websites yet")
                .sfFont(Tokens.TypeSize.label)
                .foregroundStyle(Tokens.text4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            panelWebsites(pages.pages)
            Spacer(minLength: 0)
        }
    }

    /// Websites inside `cardListPage`'s menu card, in Sub-thread's rows:
    /// title and time; a click opens the page, the rest is in the context menu.
    @ViewBuilder
    private var cardWebsitesList: some View {
        let rows = pages.pages
        if rows.isEmpty {
            Group {
                if pages.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Text("No websites yet")
                        .sfFont(MenuCard.fontSize)
                        .foregroundStyle(Tokens.text4)
                }
            }
            .padding(.horizontal, MenuCard.rowPad)
            .frame(height: MenuCard.rowHeight)
        } else {
            let stack = VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                ForEach(rows) { page in
                    MenuCardRow(title: page.title,
                                accessory: SubThreadList.relative(
                                    Date(timeIntervalSince1970: page.updatedAt / 1000)),
                                selected: false) {
                        if let url = page.pageURL { PagesService.shared.open(url) }
                    }
                    .liquidGlassContextMenu(entries: { websiteMenuEntries(page) }, fallback: { EmptyView() })
                }
            }
            ViewThatFits(in: .vertical) {
                stack
                NotchScrollView { stack }
            }
        }
    }

    @ViewBuilder
    private func websiteMenuEntries(_ page: PagesService.PageSummary) -> [LGDropdownEntry] {
        var list: [LGDropdownEntry] = []
        list.append(.item(title: "Open", systemImage: "safari", action: {
            if let url = page.pageURL { PagesService.shared.open(url) }
        }))
        list.append(.item(title: "Copy Link", systemImage: "doc.on.doc", action: {
            Task { await PagesService.shared.copyLink(page) }
        }))
        list.append(.separator())
        list.append(.item(title: page.isPublic ? "Make Private" : "Share Publicly",
                          systemImage: page.isPublic ? "lock" : "globe", action: {
            Task { try? await PagesService.shared.setVisibility(slug: page.slug, isPublic: !page.isPublic) }
        }))
        list.append(.item(title: "Delete", systemImage: "trash", destructive: true, action: {
            Task { try? await PagesService.shared.delete(slug: page.slug) }
        }))
        return list
    }

    private func panelWebsites(_ rows: [PagesService.PageSummary]) -> some View {
        let list = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, page in
                if index > 0 {
                    Rectangle().fill(Tokens.hairline).frame(height: 0.5)
                        .padding(.horizontal, 12)
                }
                websiteRow(page)
            }
        }
        return NotchScrollView { list }
            .fixedSize(horizontal: false, vertical: true)
            .background(
                RoundedRectangle(cornerRadius: Tokens.Radius.menu, style: .continuous)
                    .fill(Tokens.recessFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: Tokens.Radius.menu, style: .continuous)
                            .strokeBorder(Tokens.recessRim, lineWidth: 0.5)))
            .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.menu, style: .continuous))
    }

    private func websiteRow(_ page: PagesService.PageSummary) -> some View {
        let updated = websiteRelativeTime(page.updatedAt)
        return HStack(alignment: .center, spacing: 10) {
            Button {
                if let url = page.pageURL { PagesService.shared.open(url) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(page.title)
                        .sfFont(Tokens.TypeSize.label)
                        .foregroundStyle(Tokens.text1)
                        .lineLimit(1)
                    HStack(spacing: 0) {
                        Text("\(page.slug).\(PagesService.domain)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(page.isPublic ? " · \(updated) · Public" : " · \(updated)")
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(Tokens.text3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Task { await PagesService.shared.copyLink(page) }
                copiedPageSlug = page.slug
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if copiedPageSlug == page.slug { copiedPageSlug = nil }
                }
            } label: {
                Image(icon: copiedPageSlug == page.slug ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copiedPageSlug == page.slug ? Color.green.opacity(0.9) : Tokens.text3)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy link")

            Button {
                if let url = page.pageURL { PagesService.shared.open(url) }
            } label: {
                Image(icon: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Tokens.text3)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open in browser")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .liquidGlassContextMenu(entries: { websiteMenuEntries(page) }, fallback: { EmptyView() })
    }

    private func websiteRelativeTime(_ ms: Double) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: Date(timeIntervalSince1970: ms / 1000), relativeTo: Date())
    }
}

/// A repeating task on the Threads page: an Ask loop and the sub-thread its
/// rounds run in, or an agent task's loop and its code thread.
@MainActor
struct ScheduledRoutine: Identifiable {
    /// The loop's id, or the agent task's.
    let id: UUID
    /// The thread the rounds go to.
    let threadID: UUID
    let prompt: String
    let intervalMinutes: Int
    let weekdaysOnly: Bool
    let nextRoundAt: Date?
    let active: Bool
    let agent: Bool
    let startedAt: Date
    /// When the round running now started; nil between rounds.
    let runningSince: Date?

    /// Every loop, Ask and agent, stopped ones too: the Threads page is where
    /// a stopped loop is found again and resumed. Newest first.
    static func all() -> [ScheduledRoutine] {
        let agentLoops = AgentTaskManager.shared.tasks.compactMap { task -> ScheduledRoutine? in
            guard let loop = task.loop else { return nil }
            return ScheduledRoutine(id: task.id, threadID: task.id, prompt: task.prompt,
                                    intervalMinutes: loop.intervalMinutes, weekdaysOnly: false,
                                    nextRoundAt: loop.nextRoundAt, active: loop.active, agent: true,
                                    startedAt: loop.startedAt,
                                    runningSince: task.isRunning ? task.startedAt : nil)
        }
        let askLoops = ChatLoopManager.shared.loops.map { loop in
            ScheduledRoutine(id: loop.id, threadID: loop.threadID, prompt: loop.prompt,
                             intervalMinutes: loop.intervalMinutes, weekdaysOnly: loop.weekdaysOnly,
                             nextRoundAt: loop.nextRoundAt, active: loop.active, agent: false,
                             startedAt: loop.startedAt, runningSince: loop.roundStartedAt)
        }
        return (agentLoops + askLoops).sorted { $0.startedAt > $1.startedAt }
    }

    /// The newest loop whose rounds go to thread `id`.
    static func on(thread id: UUID) -> ScheduledRoutine? {
        all().first { $0.threadID == id }
    }

    /// The schedule: "Every 1d", then "Weekdays" when it skips weekends.
    var ruleParts: [String] {
        var parts = [L("loop.every", LoopInterval.short(intervalMinutes))]
        if weekdaysOnly { parts.append(L("routines.weekdays")) }
        return parts
    }

    /// Where the schedule stands: "Next Tomorrow at 8:20 AM",
    /// "Running since 3:12 PM", "Stopped".
    var state: String? {
        if !active { return L("routines.stopped") }
        if let since = runningSince { return L("routines.runningSince", Self.moment(since)) }
        return nextRoundAt.map { L("routines.next", Self.moment($0)) }
    }

    func setActive(_ on: Bool) {
        Haptics.levelChange()
        if agent {
            on ? AgentTaskManager.shared.unpauseLoop(taskID: id)
               : AgentTaskManager.shared.pauseLoop(taskID: id)
        } else {
            on ? ChatLoopManager.shared.unpause(id) : ChatLoopManager.shared.pause(id)
        }
    }

    /// "Today at 3:20 PM" / "Tomorrow at 8:20 AM", the date past those.
    static func moment(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = NotchModel.localeForInterfaceLanguage()
        let cal = Calendar.current
        if cal.isDateInToday(date) || cal.isDateInTomorrow(date) || cal.isDateInYesterday(date) {
            fmt.dateStyle = .medium
            fmt.timeStyle = .short
            fmt.doesRelativeDateFormatting = true
        } else {
            fmt.setLocalizedDateFormatFromTemplate("MMMdjmm")
        }
        return fmt.string(from: date)
    }

    /// The schedule and where it stands, as separate texts:
    /// "Every 1d   Next Tomorrow at 10:00 AM".
    struct ScheduleLine: View {
        let routine: ScheduledRoutine
        /// Off in the Stopped section, whose title already says it.
        var showsStopped = true

        var body: some View {
            HStack(spacing: 6) {
                ForEach(Array(routine.ruleParts.enumerated()), id: \.offset) { _, part in
                    Text(part).foregroundStyle(Tokens.text3)
                }
                if let state = routine.state, showsStopped || routine.active {
                    Text(state).foregroundStyle(Tokens.text4)
                }
            }
            .sfFont(Tokens.TypeSize.meta)
            .lineLimit(1)
            .truncationMode(.tail)
        }
    }

    /// The switch that stops or resumes the loop.
    struct Switch: View {
        let routine: ScheduledRoutine

        var body: some View {
            Toggle("", isOn: Binding(
                get: { routine.active },
                set: { routine.setActive($0) }))
                .labelsHidden()
                .toggleStyle(NotchSwitchToggleStyle())
                .controlSize(.mini)
                .tint(Tokens.switchTint)
        }
    }
}

/// The side page's `<`: matches `SidePageCloseButton` with a faint circle under hover.
struct SidePageBackButton: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(icon: "chevron.left")
                .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Tokens.text1.opacity(hovering ? 0.1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// The side page's ×: a bare glyph, a faint circle under the cursor.
struct SidePageCloseButton: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(icon: "xmark")
                .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Tokens.text1.opacity(hovering ? 0.1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .accessibilityLabel(L("detached.close"))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// A page laid over the thread's right half (Routines, copies): the panel's
/// insets, and glass that fades in from its left and top so the thread
/// dissolves into it with no drawn edge.
struct SidePageChrome: ViewModifier {
    /// How far left of the page its background fades in.
    static let edgeFade: CGFloat = 40
    /// How far down from the page's top its background fades in. The glass
    /// draws a specular line along its top edge; the fade hides it.
    static let topFade: CGFloat = 12
    /// On the card: how far the background fades in at the top and out at
    /// the bottom.
    static let cardEdgeFade: CGFloat = 32
    /// On the menu bar chat's card: the same faded veil as in the panel, in
    /// the card's appearance (white glass in light mode, dark in dark mode).
    var onCard = false
    /// Docked in the Notchi window: its padding only, over the window's own
    /// material.
    var docked = false

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if docked {
            return AnyView(content
                .padding(.top, 8)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        }
        return AnyView(undocked(content))
    }

    private func undocked(_ content: Content) -> some View {
        let fade = Self.edgeFade
        let light = onCard && colorScheme == .light
        return content
            .padding(.top, onCard ? 12 : NotchBody.panelPadding)
            .padding(.leading, onCard ? 14 : NotchBody.panelPadding)
            .padding(.trailing, onCard ? 12 : NotchBody.panelPadding + NotchBody.resultSideInset)
            .padding(.bottom, onCard ? 10 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                ZStack {
                    Rectangle().fill(.clear)
                        .nativeGlass(
                            in: Rectangle(),
                            tintOpacity: GlassMaterial.bakedTint,
                            tint: light ? .white : .black,
                            frosted: true
                        )
                    light ? Color.white.opacity(0.4) : Color.black.opacity(0.45)
                }
                .compositingGroup()
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: onCard ? Self.cardEdgeFade : Self.topFade)
                        Color.black
                        if onCard {
                            LinearGradient(colors: [.black, .clear],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: Self.cardEdgeFade)
                        }
                    }
                    .mask {
                        HStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: fade)
                            Color.black
                        }
                    }
                }
                .padding(.leading, -fade)
            }
            .contentShape(Rectangle())
    }
}



/// The Sub-thread and Code-thread pages: one row per thread, newest first.
/// A row opens its thread the way a Recent row did (`openHistory`).
struct SubThreadList: View {
    @ObservedObject var model: NotchModel
    @ObservedObject private var chatLoops = ChatLoopManager.shared
    @ObservedObject private var agentManager = AgentTaskManager.shared
    /// Code-threads (agent runs) instead of sub-threads.
    let code: Bool
    /// On the menu bar chat's card: each row is a glass bubble in the
    /// bubbles' column, like the card's Websites rows.
    var onCard = false
    /// Optional header placed inside the vertical scroll view so it scrolls
    /// together with the threads instead of staying pinned.
    var header: AnyView? = nil
    /// Closes the side page once a thread opens.
    let onOpen: () -> Void
    @State private var stoppedExpanded = false
    @State private var archivedExpanded = false

    private var rows: [NotchModel.HistoryItem] {
        code ? model.history.filter { $0.source == .agent && !$0.pending } : model.subThreads
    }

    var body: some View {
        let rows = rows
        // Threads: every loop, under Scheduled; its thread is not listed again.
        let scheduled = code ? [] : ScheduledRoutine.all()
        let scheduledThreads = Set(scheduled.map(\.threadID))
        let unscheduled = rows.filter { !scheduledThreads.contains($0.id) }
        if onCard {
            cardBody(rows)
        } else if rows.isEmpty && scheduled.isEmpty && header == nil {
            Text(L(code ? "codeThread.empty" : "subThread.empty"))
                .sfFont(MenuCard.fontSize)
                .foregroundStyle(Tokens.text4)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            Spacer(minLength: 0)
        } else {
            let activeRows = code ? [] : unscheduled.filter { model.isTaskRunning($0.id) }
            let archivedRows = code ? rows : unscheduled.filter { !model.isTaskRunning($0.id) }
            let runningLoops = scheduled.filter(\.active)
            let stoppedLoops = scheduled.filter { !$0.active }
            NotchScrollView(fade: .auto(start: 14, end: 18)) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let header {
                        header
                            .padding(.bottom, 12)
                    }
                    if rows.isEmpty && scheduled.isEmpty {
                        Text(L(code ? "codeThread.empty" : "subThread.empty"))
                            .sfFont(Tokens.TypeSize.label)
                            .foregroundStyle(Tokens.text4)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 8)
                    }
                    if !activeRows.isEmpty {
                        sectionTitle(L("threads.active"), count: activeRows.count)
                        ForEach(activeRows) { item in
                            Button { open(item) } label: {
                                rowLabel(item, active: true)
                                    .padding(.vertical, 8)
                                    .padding(.horizontal, 8)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(HistoryRowStyle(cornerRadius: 14))
                        }
                    }
                    if !runningLoops.isEmpty {
                        sectionTitle(L("threads.scheduled"), count: runningLoops.count)
                            .padding(.top, activeRows.isEmpty ? 0 : 10)
                        ForEach(runningLoops) { routine in
                            scheduledRow(routine)
                        }
                    }
                    if !stoppedLoops.isEmpty {
                        LiquidGlassAccordion(variant: .pills, isOpen: $stoppedExpanded, hugsWhenClosed: true) {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(stoppedExpanded ? Tokens.text1 : Tokens.text3)
                                    .rotationEffect(.degrees(stoppedExpanded ? 90 : 0))
                                Text(L("threads.stopped"))
                                    .sfFont(Tokens.TypeSize.meta, weight: .medium)
                                    .foregroundStyle(stoppedExpanded ? Tokens.text1 : Tokens.text2)
                                Text("(\(stoppedLoops.count))")
                                    .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                                    .foregroundStyle(Tokens.text4)
                                Spacer(minLength: 0)
                            }
                        } content: {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(stoppedLoops) { routine in
                                    scheduledRow(routine)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, activeRows.isEmpty && runningLoops.isEmpty ? 0 : 10)
                    }
                    if !archivedRows.isEmpty {
                        let showArchivedHeader = !activeRows.isEmpty || !scheduled.isEmpty
                        if showArchivedHeader {
                            LiquidGlassAccordion(variant: .pills, isOpen: $archivedExpanded, hugsWhenClosed: true) {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(archivedExpanded ? Tokens.text1 : Tokens.text3)
                                        .rotationEffect(.degrees(archivedExpanded ? 90 : 0))
                                    Text(L("threads.archived"))
                                        .sfFont(Tokens.TypeSize.meta, weight: .medium)
                                        .foregroundStyle(archivedExpanded ? Tokens.text1 : Tokens.text2)
                                    Text("(\(archivedRows.count))")
                                        .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                                        .foregroundStyle(Tokens.text4)
                                    Spacer(minLength: 0)
                                }
                            } content: {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(archivedRows) { item in
                                        Button { open(item) } label: {
                                            rowLabel(item, active: false)
                                                .padding(.vertical, 8)
                                                .padding(.horizontal, 8)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(HistoryRowStyle(cornerRadius: 14))
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.top, 10)
                        } else {
                            ForEach(archivedRows) { item in
                                Button { open(item) } label: {
                                    rowLabel(item, active: false)
                                        .padding(.vertical, 8)
                                        .padding(.horizontal, 8)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(HistoryRowStyle(cornerRadius: 14))
                            }
                        }
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
    }

    /// A repeating thread: the `rowLabel` layout with the schedule under the
    /// title and the switch in place of the time. The row opens the thread;
    /// the switch stops or resumes the loop.
    private func scheduledRow(_ routine: ScheduledRoutine) -> some View {
        let item = model.history.first { $0.id == routine.threadID }
        let title = item.map(\.displayTitle).flatMap { $0.isEmpty ? nil : $0 } ?? routine.prompt
        return HStack(alignment: .center, spacing: 8) {
            Button {
                if let item { openScheduled(item, agent: routine.agent) }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title.split(whereSeparator: \.isNewline).joined(separator: " "))
                            .sfFont(Tokens.TypeSize.label, weight: routine.active ? .medium : .regular)
                            .foregroundStyle(routine.active ? Tokens.text1 : Tokens.text3)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        ScheduledRoutine.ScheduleLine(routine: routine, showsStopped: false)
                    }
                    .layoutPriority(-1)
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 8)
                .padding(.leading, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(HistoryRowStyle(cornerRadius: 14))
            .disabled(item == nil)
            ScheduledRoutine.Switch(routine: routine)
                .padding(.trailing, 8)
        }
    }

    /// An agent loop opens its code thread the way Code-thread does; an Ask
    /// loop opens its sub-thread in the drawer.
    private func openScheduled(_ item: NotchModel.HistoryItem, agent: Bool) {
        if agent {
            onOpen()
            model.openHistory(item)
        } else {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                _ = model.openSubThread(item.id)
            }
        }
    }

    /// Inside `RoutinesPanel.cardListPage`'s menu card: menu rows with the
    /// time as the trailing accessory, the `⋯` menu's rows.
    @ViewBuilder
    private func cardBody(_ rows: [NotchModel.HistoryItem]) -> some View {
        if rows.isEmpty {
            Text(L(code ? "codeThread.empty" : "subThread.empty"))
                .sfFont(MenuCard.fontSize)
                .foregroundStyle(Tokens.text4)
                .padding(.horizontal, MenuCard.rowPad)
                .frame(height: MenuCard.rowHeight)
        } else {
            let stack = VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                ForEach(rows) { item in
                    MenuCardRow(title: item.displayTitle, accessory: meta(for: item),
                                selected: false) { open(item) }
                }
            }
            ViewThatFits(in: .vertical) {
                stack
                NotchScrollView { stack }
            }
        }
    }

    private func open(_ item: NotchModel.HistoryItem) {
        if code {
            onOpen()
            model.openHistory(item)
        } else {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                _ = model.openSubThread(item.id)
            }
        }
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .sfFont(Tokens.TypeSize.meta, weight: .medium)
                .foregroundStyle(Tokens.text3)
            Text("(\(count))")
                .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                .foregroundStyle(Tokens.text4)
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func collapsibleSectionTitle(_ title: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                expanded.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .sfFont(Tokens.TypeSize.meta, weight: .medium)
                    .foregroundStyle(Tokens.text3)
                Text("(\(count))")
                    .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                    .foregroundStyle(Tokens.text4)
                Image(icon: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                    .foregroundStyle(Tokens.text3)
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
    }

    private func rowLabel(_ item: NotchModel.HistoryItem, active: Bool) -> some View {
        let running = !code && model.isTaskRunning(item.id)
        let incomplete = !code && !active && model.isTaskIncomplete(item.id)
        return HStack(alignment: .center, spacing: 8) {
            Image(icon: active ? "circle.dotted" : (incomplete ? "stop.circle" : "checkmark.circle.fill"))
                .sfFont(Tokens.TypeSize.label, weight: .regular)
                .foregroundStyle(running ? Tokens.accent : (active ? Tokens.text2 : Tokens.text4.opacity(0.75)))
            Text(item.displayTitle)
                .sfFont(Tokens.TypeSize.label, weight: active ? .medium : .regular)
                .foregroundStyle(active ? Tokens.text1 : Tokens.text3)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
            Spacer(minLength: 4)
            Text(meta(for: item))
                .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                .foregroundStyle(active ? Tokens.text3 : Tokens.text4)
        }
    }

    /// A thread with a running loop shows its next round; any other its last
    /// activity.
    private func meta(for item: NotchModel.HistoryItem) -> String {
        if !code, model.isTaskRunning(item.id) { return L("task.running") }
        if !code,
           let next = chatLoops.loops
            .filter({ $0.threadID == item.id && $0.active })
            .compactMap(\.nextRoundAt).min() {
            return SubThreadList.nextRun(next)
        }
        return SubThreadList.relative(item.t)
    }

    static func nextRun(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month().day().hour().minute())
    }

    static func relative(_ date: Date) -> String { relativeTime(date) }
}


/// Runs `then` once `view`'s display has refreshed `frames` times.
@MainActor final class LGFrameWait: NSObject {
    private var left: Int
    private var then: (() -> Void)?
    private var link: CADisplayLink?
    private static var live: Set<LGFrameWait> = []
    private init(frames: Int, then: @escaping () -> Void) { left = frames; self.then = then }
    static func after(frames: Int, on view: NSView, then: @escaping () -> Void) {
        let w = LGFrameWait(frames: frames, then: then)
        let link = view.displayLink(target: w, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        w.link = link
        live.insert(w)
    }
    /// The same, on the display the pointer is on.
    static func after(frames: Int, then: @escaping () -> Void) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main ?? NSScreen.screens.first else { then(); return }
        let w = LGFrameWait(frames: frames, then: then)
        let link = screen.displayLink(target: w, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        w.link = link
        live.insert(w)
    }
    @objc private func tick(_ l: CADisplayLink) {
        MainActor.assumeIsolated {
            left -= 1
            guard left <= 0 else { return }
            l.invalidate()
            link = nil
            let f = then
            then = nil
            Self.live.remove(self)
            f?()
        }
    }
}


// MARK: - The question as an AppKit row

extension UserQuestionBubble {
    /// How `NativeMessageRow` draws a plain question; nil for any question
    /// the bubble draws more than its text for (a quote, a fold, a note).
    struct NativeLook {
        let text: String
        let font: CGFloat
        let radius: CGFloat
        let tint: Color
    }

    var nativeLook: NativeLook? {
        guard !flat, !text.isEmpty, !NotchModel.isImageOnlyPrompt(shownText),
              selectedTextQuote == nil, !isTruncated, !savedOnly else { return nil }
        let radius = isMultiLine
            ? ChatBubbleChrome.wrappedRadius(ChatBubbleChrome.glassCardRadius,
                                             pill: ChatBubbleChrome.glassPillRadius,
                                             height: estimatedGlassHeight)
            : ChatBubbleChrome.glassPillRadius
        return NativeLook(text: shownText, font: bubbleFont, radius: radius, tint: tint)
    }
}




/// The card composer's ⋯ menu: the model row, whose hover opens the model
/// menu beside the card as a submenu (as the model picker's folded sections
/// do, `MenuCardWindow(trailing:)`, which takes the left side when the right
/// has no room), then the rows of `entries`.
private struct ComposerMoreCard: View {
    /// nil: no model row (Agent, Notes, Reminders, or a locked trial).
    let modelTitle: String?
    let canPickModel: Bool
    let entries: [LGDropdownEntry]
    let prepareModels: () -> Void
    let modelCard: () -> AnyView
    let openModelSettings: () -> Void
    let close: () -> Void

    @State private var modelOpen = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let ink: Color = colorScheme == .dark ? .white : Color(red: 23 / 255, green: 23 / 255, blue: 23 / 255)
        VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
            if let modelTitle {
                MenuCardRow(
                    title: modelTitle,
                    disclosure: canPickModel ? false : nil,
                    fontSize: MenuCard.pickerFontSize,
                    height: MenuCard.pickerRowHeight,
                    horizontalPadding: MenuCard.pickerRowPad,
                    selected: modelOpen,
                    pinned: modelOpen,
                    haptic: false) {
                        if canPickModel { openModels(!modelOpen) } else { openModelSettings() }
                    }
                    .onHover { inside in
                        if inside, canPickModel { openModels(true) }
                    }
                    .modifier(MenuCardWindow(
                        open: modelOpen,
                        trailing: true,
                        onDismiss: { _ in modelOpen = false },
                        card: modelCard))
                Rectangle()
                    .fill(ink.opacity(0.15))
                    .frame(height: 1)
                    .padding(.horizontal, MenuCard.pickerRowPad)
                    .padding(.vertical, MenuCard.pickerRuleGap)
            }
            ForEach(entries) { entry in
                if case .item(_, let title, _, _, let disabled, let action) = entry {
                    MenuCardRow(
                        title: title,
                        dimmed: disabled,
                        fontSize: MenuCard.pickerFontSize,
                        height: MenuCard.pickerRowHeight,
                        horizontalPadding: MenuCard.pickerRowPad,
                        selected: false) {
                            guard !disabled else { return }
                            close()
                            DispatchQueue.main.async { action() }
                        }
                        // Pointing at another row folds the submenu, as a
                        // native menu does.
                        .onHover { if $0 { modelOpen = false } }
                }
            }
        }
        .environment(\.menuCardLight, colorScheme == .light)
        .padding(MenuCard.cardPad)
        .frame(minWidth: MenuCard.pickerCardWidth, alignment: .leading)
        .fixedSize()
    }

    private func openModels(_ open: Bool) {
        if open, !modelOpen { prepareModels() }
        modelOpen = open
    }
}
