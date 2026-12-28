import SwiftUI
import AppKit
import Combine
import PDFKit
import ImageIO
import CryptoKit

/// A single-line field that strips the field editor's completion / prediction
/// magic the moment focus arrives by ANY route. The focusTrigger path in
/// `updateNSView` disables it after its programmatic `makeFirstResponder`, but a
/// direct CLICK into the field creates the editor without that block ever running
/// (its `currentEditor() == nil` guard skips), and `controlTextDidBeginEditing`
/// waits for the first *committed* change — an entire IME composition can play out
/// before that. A click-focused session could therefore reach its first keystrokes
/// with the system completion panel still armed: the intermittent big empty glass
/// box flashing over the panel. Hooking `becomeFirstResponder` covers click, Tab
/// and programmatic focus alike, synchronously, before any keystroke can reach the
/// editor. (Used by the compact filter fields; the prompt itself is a
/// `PromptTextView` — see `PromptField`.)
final class MagiclessTextField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { PromptField.disableEditorMagic(currentEditor()) }
        return accepted
    }
}

/// The prompt's backing text view. Two jobs beyond a plain `NSTextView`:
///  · strip the completion / prediction magic on every route into focus (same
///    reasoning as `MagiclessTextField` above — a click must never reach a
///    keystroke with the system completion panel still armed);
///  · draw the placeholder itself, since `NSTextView` has none. (Both prompt call
///    sites hand the placeholder to a SwiftUI label instead, so it can fade; this
///    keeps the contract intact for any caller that doesn't.)
final class PromptTextView: NSTextView {
    /// The composer last typed in: where a sent message flies from (`SentText`).
    static weak var lastEdited: PromptTextView?
    var placeholder: String = ""
    /// Consulted on ⌘V before the text machinery runs. Returning `true` means the
    /// paste was consumed as something other than text (the agent compose
    /// attaches a pasted IMAGE); `false` falls through to the normal text paste.
    var onPasteImage: () -> Bool = { false }
    /// A hand-typed colon / double-quote at the very start of a fresh prompt
    /// switches its mode while remaining ordinary note content. Kept on the
    /// AppKit input path so paste, recall, restored drafts and other programmatic
    /// fills can never switch modes by accident.
    var onInitialNoteTrigger: (Character) -> Void = { _ in }
    /// Consulted on ⌘⏎. Command-modified keys never reach `doCommandBy:` (AppKit
    /// routes them as key equivalents first), so the chord is caught here rather
    /// than beside ⏎ and ⇧⏎ in the delegate.
    var onCommandSubmit: () -> Bool = { false }

    /// True only while `paste(_:)` is asking AppKit to insert clipboard text.
    /// A paste arrives under the same key-down event as a hand-typed character,
    /// so the event type alone cannot distinguish it from direct input.
    private var insertingPaste = false

    /// Colon and double-quotation forms used by common Latin, CJK and European
    /// input sources. The small / vertical punctuation forms matter for IMEs
    /// that emit compatibility characters instead of ASCII/full-width glyphs.
    private static let initialNoteTriggers: Set<Character> = [
        ":", "：", "﹕", "︓",
        "\"", "＂", "“", "”", "„", "‟", "«", "»",
        "〝", "〞", "〟", "「", "」", "『", "』",
    ]

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, event.keyCode == 36 /* Return */, onCommandSubmit() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let inserted = (insertString as? NSAttributedString)?.string
            ?? (insertString as? String)
        let selection = selectedRange()
        if !insertingPaste,
           NSApp.currentEvent?.type == .keyDown,
           selection.location == 0, selection.length == 0,
           let inserted, inserted.count == 1,
           let character = inserted.first,
           Self.initialNoteTriggers.contains(character) {
            onInitialNoteTrigger(character)
        }
        super.insertText(insertString, replacementRange: replacementRange)
        (window as? NotchPanel)?.setComposing(hasMarkedText())
    }

    /// Where the input method opens its candidate window: under this rect.
    /// The candidate window sits at a window layer below the island's, so
    /// opened over the island it is hidden behind it. In a notch the rect is
    /// moved down to the island's bottom edge: the candidates open just under
    /// the island, at the caret's x, and the island never has to drop below
    /// the menu bar for them (`NotchPanel.applyComposing`).
    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        var rect = super.firstRect(forCharacterRange: range, actualRange: actualRange)
        guard let island = (window as? NotchPanel)?.islandOnScreen,
              rect.minY > island.minY, rect.minY <= island.maxY else { return rect }
        rect.origin.y = island.minY
        return rect
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        (window as? NotchPanel)?.setComposing(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        (window as? NotchPanel)?.setComposing(hasMarkedText())
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { (window as? NotchPanel)?.setComposing(false) }
        return accepted
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            PromptField.disableEditorMagic(self)
            Self.lastEdited = self
        }
        return accepted
    }

    /// A plain-text view's `readablePasteboardTypes` carries no image types, so
    /// with a pixels-only clipboard (a bare ⌃⇧⌘4 screenshot — THE case the agent
    /// compose's image attach exists for) AppKit validates Edit ▸ Paste to
    /// disabled and ⌘V dies before `paste(_:)` is ever called. Claim image
    /// types too, purely so the paste command fires; `paste(_:)` below decides
    /// what actually happens to them. `.fileURL` rides along for the other half
    /// of `pasteboardImage()`: an image copied in Finder arrives as a file URL,
    /// which a plain-text view reads no better than raw pixels.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.png, .tiff, .fileURL]
    }

    // In the Notchi window a file dragged onto the field is the window's drop,
    // not a path typed into the line.
    private func takesWindowFile(_ info: NSDraggingInfo) -> Bool {
        WindowFileDrop.isTheWindow(window) && WindowFileDrop.shared.deliver != nil
            && !WindowFileDrop.files(on: info.draggingPasteboard).isEmpty
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard takesWindowFile(sender) else { return super.draggingEntered(sender) }
        WindowFileDrop.shared.over(sender.draggingPasteboard)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard takesWindowFile(sender) else { return super.draggingUpdated(sender) }
        WindowFileDrop.shared.over(sender.draggingPasteboard)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        WindowFileDrop.shared.left()
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        takesWindowFile(sender) || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard takesWindowFile(sender) else { return super.performDragOperation(sender) }
        WindowFileDrop.shared.left()
        WindowFileDrop.shared.deliver?(WindowFileDrop.files(on: sender.draggingPasteboard))
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, takesWindowFile(sender) { return }
        super.concludeDragOperation(sender)
    }

    override func paste(_ sender: Any?) {
        if onPasteImage() { return }
        // The image types above were claimed only to keep ⌘V alive for the
        // hook. When the hook passes (not composing an agent task) and the
        // clipboard holds nothing the plain-text machinery can read, stop —
        // don't let AppKit improvise an attachment glyph out of raw pixels.
        guard NSPasteboard.general.availableType(from: super.readablePasteboardTypes) != nil else { return }
        if let pasted = NSPasteboard.general.string(forType: .string),
           PastedTextAttachment.collapses(pasted) {
            insertCollapsedPaste(pasted)
            return
        }
        insertingPaste = true
        defer { insertingPaste = false }
        super.paste(sender)
    }

    /// A long paste goes into the box as one chip (`PastedTextAttachment`)
    /// instead of laid-out text. Laying out and measuring tens of thousands of
    /// characters on every keystroke is what stalled the field.
    private func insertCollapsedPaste(_ pasted: String) {
        guard let storage = textStorage else { return }
        let attachment = PastedTextAttachment(text: pasted, font: font ?? .systemFont(ofSize: 13))
        let piece = NSMutableAttributedString(attachment: attachment)
        piece.addAttributes(typingAttributes, range: NSRange(location: 0, length: piece.length))
        let range = selectedRange()
        guard shouldChangeText(in: range, replacementString: piece.string) else { return }
        storage.replaceCharacters(in: range, with: piece)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + piece.length, length: 0))
    }

    /// The box's text with each paste chip replaced by the text it holds. This
    /// is what the binding carries and what is sent.
    func expandedText(in range: NSRange? = nil) -> String {
        guard let storage = textStorage else { return string }
        let whole = range ?? NSRange(location: 0, length: storage.length)
        let ns = storage.string as NSString
        guard storage.containsAttachments else { return ns.substring(with: whole) }
        var out = ""
        storage.enumerateAttribute(.attachment, in: whole) { value, run, _ in
            if let paste = value as? PastedTextAttachment {
                out += paste.text
            } else {
                out += ns.substring(with: run).replacingOccurrences(of: "\u{FFFC}", with: "")
            }
        }
        return out
    }

    /// `expandedText` without the in-progress IME composition.
    func committedExpandedText() -> String {
        guard hasMarkedText() else { return expandedText() }
        let marked = markedRange()
        let length = (textStorage?.length ?? 0)
        return expandedText(in: NSRange(location: 0, length: marked.location))
            + expandedText(in: NSRange(location: NSMaxRange(marked), length: length - NSMaxRange(marked)))
    }

    /// Copy and cut carry the full pasted text, not the chip's placeholder glyph.
    override func writeSelection(to pboard: NSPasteboard,
                                 types: [NSPasteboard.PasteboardType]) -> Bool {
        guard textStorage?.containsAttachments == true else {
            return super.writeSelection(to: pboard, types: types)
        }
        pboard.clearContents()
        return pboard.setString(expandedText(in: selectedRange()), forType: .string)
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        // Below the line cap the box grows instead of scrolling. AppKit's
        // automatic caret-chase on newline/typing runs before SwiftUI has grown
        // the frame, which yanked line 1 out of view for a frame.
        guard enclosingScrollView?.hasVerticalScroller == true else { return }
        super.scrollRangeToVisible(range)
    }

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        guard enclosingScrollView?.hasVerticalScroller == true else { return false }
        return super.scrollToVisible(rect)
    }

    /// AppKit makes the caret as tall as its line fragment. On every line but
    /// the last, the fragment includes `lineSpacing` below the glyphs, so the
    /// caret is cut to the height of the text, from the fragment's top.
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        var caret = rect
        if let font {
            caret.size.height = min(rect.height, PromptField.lineHeight(for: font.pointSize))
        }
        super.drawInsertionPoint(in: caret, color: color, turnedOn: flag)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: Tokens.TypeSize.reading),
            .foregroundColor: NSColor(Tokens.placeholder),
        ]
        (placeholder as NSString).draw(
            at: NSPoint(x: textContainerInset.width, y: textContainerInset.height),
            withAttributes: attrs)
    }
}

/// A long paste shown in the prompt as one chip ("128 lines pasted"). The full
/// text stays on the attachment; `PromptTextView.expandedText` puts it back
/// into the line that is sent.
final class PastedTextAttachment: NSTextAttachment {
    static let characterLimit = 2_000
    static let lineLimit = 20

    let text: String

    static func collapses(_ text: String) -> Bool {
        text.utf16.count >= characterLimit
            || text.utf8.lazy.filter { $0 == 10 }.count + 1 >= lineLimit
    }

    init(text: String, font: NSFont) {
        self.text = text
        super.init(data: nil, ofType: nil)
        let lines = text.utf8.lazy.filter { $0 == 10 }.count + 1
        attachmentCell = PastedTextCell(label: L("input.pastedLines", lines), font: font)
    }

    required init?(coder: NSCoder) { nil }
}

/// The chip's face: the selection chip's fill and meta text, one line tall.
final class PastedTextCell: NSTextAttachmentCell {
    private let label: String
    private let lineFont: NSFont
    private let labelFont: NSFont
    private static let hPad: CGFloat = 7

    init(label: String, font: NSFont) {
        self.label = label
        self.lineFont = font
        self.labelFont = .systemFont(ofSize: max(10, font.pointSize - 2), weight: .medium)
        super.init(textCell: "")
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var labelAttributes: [NSAttributedString.Key: Any] {
        [.font: labelFont, .foregroundColor: NSColor(Tokens.ink).withAlphaComponent(0.62)]
    }

    override func cellSize() -> NSSize {
        let width = (label as NSString).size(withAttributes: labelAttributes).width
        return NSSize(width: ceil(width) + Self.hPad * 2,
                      height: ceil(lineFont.ascender - lineFont.descender))
    }

    override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: lineFont.descender) }

    override func wantsToTrackMouse() -> Bool { false }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let box = cellFrame.insetBy(dx: 0, dy: 1)
        NSColor(Tokens.ink).withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        let size = (label as NSString).size(withAttributes: labelAttributes)
        (label as NSString).draw(
            at: NSPoint(x: box.minX + Self.hPad, y: box.midY - size.height / 2),
            withAttributes: labelAttributes)
    }
}

/// A borderless prompt box styled to the design tokens.
///
/// Backed by an AppKit `NSTextView` (in a scroll view) rather than SwiftUI's
/// `TextField`/`TextEditor` for two reasons:
///
///  1. **No completion panel.** AppKit's text machinery pops a floating
///     autocomplete/prediction panel while typing (the empty glass box) and
///     SwiftUI gives no hook to turn it off — `disableEditorMagic` does.
///  2. **It grows down, not sideways.** A long prompt WRAPS and the box gains a
///     line at a time, up to `maxVisibleLines`, after which it scrolls internally.
///
/// The caller sizes the row from `onHeightChange` (the box's current height,
/// already clamped to the line cap).
struct PromptField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat
    /// When this flips true the field grabs first-responder (caret in the box) —
    /// our replacement for SwiftUI `@FocusState`, which can't drive an AppKit view.
    var focusTrigger: Bool = false
    /// How tall the box may grow, in lines of text, before it stops growing and
    /// starts scrolling its content instead.
    var maxVisibleLines: Int = 5
    /// Extra space between wrapped lines, as the answer text sets it. 0: none.
    var lineSpacing: CGFloat = 0
    var onSubmit: () -> Void
    /// False: the field shows its placeholder and takes no typing (the app
    /// is locked, `NotchiLicense.locked`).
    var editable: Bool = true
    /// Invoked when ← is pressed while the field is empty — lets a result view bind
    /// it to "back / new conversation". No-op by default (e.g. the idle prompt),
    /// so left-arrow there just moves the caret as usual.
    var onBack: () -> Void = {}
    /// Invoked when ↓ is pressed while the field is empty — the idle prompt binds
    /// it to "open / step down the recent list". Returns `true` if it consumed the
    /// key (so the field swallows it); `false` lets ↓ move the caret as usual.
    var onDown: () -> Bool = { false }
    /// Invoked when ↑ is pressed while the field is empty — steps the recent-list
    /// highlight back up (and folds it away past the top). Same return contract as
    /// `onDown`.
    var onUp: () -> Bool = { false }
    /// Whether a keyboard-driven menu is open over the field — the `/` command
    /// menu today. While it is, ↑/↓ go to `onUp`/`onDown` (they walk its rows)
    /// even though the box holds text, which the empty-field rule below would
    /// otherwise send to the caret. Default `false`: no menu, no change.
    var isMenuOpen: () -> Bool = { false }
    /// Whether an ↑/↓ history-recall session is live. When `true`, ↑/↓ keep going
    /// to `onUp`/`onDown` even though the box now holds a recalled question (so the
    /// user can press ↑ again to step further back), instead of moving the caret.
    /// Default `false`: ↑/↓ only fire the callbacks on an empty field.
    var isRecalling: () -> Bool = { false }
    /// Invoked on Enter *before* `onSubmit` — lets the idle prompt open a
    /// keyboard-highlighted recent row instead of submitting. Returns `true` when
    /// it handled the key (a row was open); `false` falls through to `onSubmit`.
    var onSubmitNav: () -> Bool = { false }
    /// Invoked on Tab (⇥) — the idle prompt binds it to step the destination
    /// cycle (Ask → Note → Remind), overriding the classifier for the current
    /// line. Returns `true` when consumed; `false` lets Tab do its default focus
    /// move.
    var onTab: () -> Bool = { false }
    /// Invoked on Shift-Tab (⇧⇥). `nil` (the default) means "same as Tab", so a
    /// caller that doesn't distinguish the two keys keeps the old shared
    /// behaviour on both; the idle prompt binds this separately to flip the
    /// Ask ⇄ Agent bucket. Returns `true` when consumed.
    var onBackTab: (() -> Bool)? = nil
    /// Invoked on ⌘V *before* the text paste — the idle prompt binds it to "attach
    /// a pasted image to the agent compose". Returns `true` when it consumed
    /// the paste (the clipboard held pixels and the compose took them); `false`
    /// lets the paste insert text as usual.
    var onPasteImage: () -> Bool = { false }
    /// Invoked when the user directly types a colon or double-quote at insertion
    /// position zero. The sigil is still inserted normally; paste and model-side
    /// text changes never call this hook.
    var onInitialNoteTrigger: (Character) -> Void = { _ in }
    /// Invoked on ⌘⏎ — the agent detail's "interrupt the round and send this
    /// now", the second meaning Enter can't carry (plain ⏎ queues). Returns
    /// `true` when consumed; `false` lets the key do whatever it normally would.
    var onCommandSubmit: () -> Bool = { false }
    /// Reports the width (pt) of the LAST line the box is currently *showing* —
    /// committed text PLUS any in-progress IME composition (the pinyin/marked text
    /// that isn't yet in `text`). The overlay placeholder watches it so it clears
    /// while pinyin is still composing, instead of trailing the stale committed
    /// text. `0` when the box is empty. No-op by default.
    var onCaretWidth: (CGFloat) -> Void = { _ in }
    /// Reports where that last line sits vertically, as an offset (pt) from the
    /// box's own centre — for anything that needs to ride down with the text as the
    /// box grows into a second, third… line. `0` for a single-line prompt. No-op by
    /// default (nothing reads it today).
    var onCaretY: (CGFloat) -> Void = { _ in }
    /// Reports the box's current height (pt): one line at rest, growing a line at a
    /// time with the wrapped text, clamped at `maxVisibleLines`. The caller frames
    /// the field with it and sizes the row around it. No-op by default.
    var onHeightChange: (CGFloat) -> Void = { _ in }
    /// The height the caller is drawing the box at right now. When it differs
    /// from the measured height, the next measurement reports again even if it
    /// already reported that value once, so a report the caller missed cannot
    /// leave the box at a stale height. `nil` keeps the old edge-only reports.
    var currentHeight: CGFloat? = nil

    /// The text's left inset inside the box — matched to the ~2pt an `NSTextField`
    /// cell used to draw with, so the placeholder labels and the inline hint (which
    /// both carry the same 2pt) still land exactly on the glyphs.
    static let textInset: CGFloat = 2

    /// One line of `fontSize` text, in the same metrics the layout manager lays the
    /// box out with — the unit the row heights and the line cap are counted in.
    static func lineHeight(for fontSize: CGFloat) -> CGFloat {
        if let cached = lineHeights[fontSize] { return cached }
        let height = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: fontSize))
        lineHeights[fontSize] = height
        return height
    }
    /// `report` runs on every scroll-bounds change, which the open animation
    /// posts each frame; a layout manager built per call showed up in the open's
    /// main-thread time.
    @MainActor private static var lineHeights: [CGFloat: CGFloat] = [:]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Reuses already-built TextKit 1 + `PromptTextView` + `NSScrollView` stacks
    /// across panel opens so clicking the notch does not cold-initialize TextKit
    /// and AppKit text services on every open.
    @MainActor
    private enum ViewPool {
        private static var spare: [NSScrollView] = []
        private static let capacity = 2

        static func dequeue() -> NSScrollView? {
            spare.isEmpty ? nil : spare.removeLast()
        }

        static func recycle(_ scroll: NSScrollView) {
            guard let tv = scroll.documentView as? PromptTextView else { return }
            // Also from one not kept: they hold the page the field was on, and
            // the window may still hold the field.
            tv.delegate = nil
            tv.onPasteImage = { false }
            tv.onInitialNoteTrigger = { _ in }
            tv.onCommandSubmit = { false }
            guard spare.count < capacity else { return }
            tv.placeholder = ""
            if tv.hasMarkedText() {
                tv.inputContext?.discardMarkedText()
                if tv.hasMarkedText() { tv.unmarkText() }
            }
            tv.textStorage?.setAttributedString(NSAttributedString())
            tv.undoManager?.removeAllActions()
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            scroll.hasVerticalScroller = false
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            spare.append(scroll)
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll: NSScrollView
        let tv: PromptTextView
        if let pooled = ViewPool.dequeue(),
           let pooledTV = pooled.documentView as? PromptTextView {
            scroll = pooled
            tv = pooledTV
        } else {
            // Build the TextKit 1 stack by hand. A bare `NSTextView()` comes up on
            // TextKit 2, where every `layoutManager` touch silently falls back with a
            // console warning — and the layout manager is exactly what measures the
            // box's height and its last line's width here.
            let storage = NSTextStorage()
            let layout = NSLayoutManager()
            let container = NSTextContainer(
                size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
            storage.addLayoutManager(layout)
            layout.addTextContainer(container)

            let createdTV = PromptTextView(
                frame: NSRect(x: 0, y: 0, width: 200, height: Self.lineHeight(for: fontSize)),
                textContainer: container)
            createdTV.isRichText = false
            createdTV.importsGraphics = false
            createdTV.allowsUndo = true
            createdTV.drawsBackground = false
            createdTV.backgroundColor = .clear
            createdTV.focusRingType = .none
            createdTV.isVerticallyResizable = true
            createdTV.isHorizontallyResizable = false
            createdTV.autoresizingMask = [.width]
            createdTV.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                       height: CGFloat.greatestFiniteMagnitude)
            createdTV.textContainerInset = NSSize(width: Self.textInset, height: 0)
            // Wrap to the box's width, grow without bound downward — the scroll view
            // caps what's *visible*, not what can be typed.
            container.lineFragmentPadding = 0
            container.widthTracksTextView = true
            container.heightTracksTextView = false

            let createdScroll = NSScrollView(frame: createdTV.frame)
            createdScroll.documentView = createdTV
            createdScroll.drawsBackground = false
            createdScroll.backgroundColor = .clear
            createdScroll.borderType = .noBorder
            // OFF until the text actually exceeds the line cap (see `report`). Leaving
            // this on unconditionally let macOS flash the overlay knob whenever a
            // relayout (panel open, list expand) transiently made content > viewport —
            // the ghost "rectangular cursor" at the field's trailing edge.
            createdScroll.hasVerticalScroller = false
            createdScroll.hasHorizontalScroller = false
            createdScroll.autohidesScrollers = true
            // Overlay scrollers only surface while scrolling, so a capped-out prompt
            // shows the bar it needs and the resting one-liner shows nothing.
            createdScroll.scrollerStyle = .overlay
            createdScroll.verticalScrollElasticity = .none
            createdScroll.contentView.drawsBackground = false
            // The inline hint rides the last line, so it has to follow the box as its
            // content scrolls under the cap.
            createdScroll.contentView.postsBoundsChangedNotifications = true
            scroll = createdScroll
            tv = createdTV
        }

        tv.delegate = context.coordinator
        tv.isEditable = editable
        tv.isSelectable = editable
        Self.disableEditorMagic(tv)
        applyStyle(to: tv)
        // Route ⌘V through the coordinator so the closure the view calls is
        // always the CURRENT one (coordinator.parent is refreshed every update),
        // never the copy captured at makeNSView time.
        let coord = context.coordinator
        tv.onPasteImage = { coord.parent.onPasteImage() }
        tv.onInitialNoteTrigger = { coord.parent.onInitialNoteTrigger($0) }
        tv.onCommandSubmit = { coord.parent.onCommandSubmit() }
        context.coordinator.observe(scroll: scroll, textView: tv)
        return scroll
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        ((scroll.documentView as? NSTextView)?.window as? NotchPanel)?.setComposing(false)
        NotificationCenter.default.removeObserver(coordinator)
        ViewPool.recycle(scroll)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? PromptTextView else { return }
        if tv.isEditable != editable {
            tv.isEditable = editable
            tv.isSelectable = editable
        }
        // Refresh the coordinator's view of us so its callbacks (onCaretWidth, the
        // nav hooks) run against the current closures, not the ones captured at init.
        context.coordinator.parent = self
        // NEVER touch the text while an IME composition (marked text) is in flight.
        // During composition the bound `text` lags the display (pinyin isn't
        // committed yet), so the `string != text` check below would "correct" the box
        // back to the stale committed text — wiping the user's half-typed pinyin. And
        // re-renders DO happen mid-composition: the caret/height reports driving the
        // hint and the row size are SwiftUI state changes.
        // An IME composition that is still open when the text is replaced from
        // outside (a send clears the box) is abandoned. Otherwise the box keeps
        // the old draft under the pinyin, and the IME's commit later writes the
        // whole old draft back into `text`. While composing, `text` normally
        // equals the editor minus the marked range; anything else is an
        // outside replacement.
        if tv.hasMarkedText() {
            let committed = tv.committedExpandedText()
            if committed != text {
                let coord = context.coordinator
                coord.isApplyingText = true
                tv.inputContext?.discardMarkedText()
                if tv.hasMarkedText() { tv.unmarkText() }
                coord.isApplyingText = false
                (tv.window as? NotchPanel)?.setComposing(tv.hasMarkedText())
            }
        }
        let composing = tv.hasMarkedText()
        if !composing, tv.expandedText() != text {
            // A recall / submit / other model-side replacement starts a genuinely
            // new layout. Do not carry the IME wrap floor from the previous draft
            // into it (programmatic storage edits do not call `textDidChange`).
            context.coordinator.resetHeightStabilization()
            // Set the storage rather than `.string` so the glyphs carry our font and
            // ink outright — a plain string assignment leans on typing attributes and
            // can land unstyled.
            tv.textStorage?.setAttributedString(
                NSAttributedString(string: text, attributes: Self.attributes(fontSize: fontSize, lineSpacing: lineSpacing)))
            tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        applyStyle(to: tv)
        if tv.placeholder != placeholder { tv.placeholder = placeholder; tv.needsDisplay = true }
        // Re-measure on every pass: a programmatic set (submit clears the box, ↑
        // recall fills it) posts no edit notification to measure from, and a width
        // change re-wraps the text without touching it at all. Deferred a tick — the
        // reports write SwiftUI state, and we're inside SwiftUI's update.
        context.coordinator.reportAfterUpdate(for: tv)

        // Take focus exactly ONCE per rising edge of focusTrigger. SwiftUI calls
        // updateNSView on every render while the panel is open; without this latch
        // we'd enqueue a `makeFirstResponder` on each pass, piling up async blocks
        // that ping-pong the caret (and, with two PromptFields on screen, fight
        // each other) — a prime suspect for the recurring freeze.
        let coord = context.coordinator
        if focusTrigger {
            if !coord.didFocus, let window = tv.window, window.firstResponder !== tv {
                coord.didFocus = true
                DispatchQueue.main.async { [weak tv] in
                    guard let tv, let window = tv.window, window.firstResponder !== tv else { return }
                    window.makeFirstResponder(tv)
                    // Park the caret at the end rather than leaving a selection: a
                    // re-focus that lands on existing text (the mode/history/clip
                    // `onChange`s all fire `refocusInput`) must never come back with
                    // the whole line highlighted — the next keystroke would replace it.
                    tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
                    Self.disableEditorMagic(tv)
                }
            }
        } else {
            coord.didFocus = false   // re-arm for the next open
        }
    }

    /// The real source of the floating suggestion box: the **field editor** (the
    /// shared `NSTextView` that backs editing). Its own auto-completion / text-
    /// prediction / substitution switches are separate from the NSTextField's and
    /// stay ON unless turned off here. We can only reach it once editing starts
    /// (the editor is created lazily), so this runs right after we take focus and
    /// again whenever editing begins.
    static func disableEditorMagic(_ editor: NSText?) {
        guard let tv = editor as? NSTextView else { return }
        tv.isAutomaticTextCompletionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        // Inline predictions (macOS 14+) ride their own NSTextInputTraits switch
        // — none of the flags above turn them off.
        tv.inlinePredictionType = .no
        // Writing Tools (macOS 15.2+) brings its own floating affordance/panel;
        // keep it out of the prompt box entirely.
        if #available(macOS 15.2, *) {
            tv.writingToolsBehavior = .none
        }
    }

    /// The glyph attributes the box types (and pastes) in.
    private static func attributes(fontSize: CGFloat,
                                   lineSpacing: CGFloat) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor(Tokens.ink).withAlphaComponent(0.96),
            .paragraphStyle: paragraphStyle(lineSpacing: lineSpacing),
        ]
    }

    private static func paragraphStyle(lineSpacing: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        return style
    }

    /// Only writes a property when its value actually changed. AppKit setters here
    /// rebuild layout/redraw on every assignment; doing that unconditionally on each
    /// keystroke was wasteful churn. Cheap equality guards keep typing smooth.
    private func applyStyle(to tv: NSTextView) {
        let wantFont = NSFont.systemFont(ofSize: fontSize)
        if tv.font != wantFont { tv.font = wantFont }

        let wantInk = NSColor(Tokens.ink).withAlphaComponent(0.96)
        if tv.textColor != wantInk { tv.textColor = wantInk }
        // An NSTextView's caret defaults to the system text colour (near-black) —
        // invisible on the glass. It's the field's ink, like the field editor's was.
        if tv.insertionPointColor != wantInk { tv.insertionPointColor = wantInk }
        // Guarded like the rest: re-stamping typing attributes on every render would
        // churn them mid-IME-composition for no reason.
        if (tv.typingAttributes[.font] as? NSFont) != wantFont
            || (tv.typingAttributes[.foregroundColor] as? NSColor) != wantInk
            || (tv.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.lineSpacing != lineSpacing {
            tv.typingAttributes = Self.attributes(fontSize: fontSize, lineSpacing: lineSpacing)
        }
        // Text already in the box takes a changed spacing too. Not while an IME
        // composition is open, which an attribute edit would disturb.
        if tv.defaultParagraphStyle?.lineSpacing != lineSpacing, !tv.hasMarkedText() {
            let style = Self.paragraphStyle(lineSpacing: lineSpacing)
            tv.defaultParagraphStyle = style
            if let storage = tv.textStorage, storage.length > 0 {
                storage.addAttribute(.paragraphStyle, value: style,
                                     range: NSRange(location: 0, length: storage.length))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        /// Refreshed on every `updateNSView` so the callbacks below (notably
        /// `onCaretWidth`) never fire through a stale closure captured at init.
        var parent: PromptField
        /// One-shot latch: true once we've taken focus for the current rising edge
        /// of `focusTrigger`, reset when it falls. Prevents re-enqueuing focus on
        /// every render. (See updateNSView.)
        var didFocus = false
        /// True while `updateNSView` abandons a composition, so the edits AppKit
        /// posts for it are not written back into `text`.
        var isApplyingText = false
        /// The box we measure and the scroll view that clips it. Weak — AppKit owns
        /// the view tree; this is just our handle back into it from a notification.
        private weak var textView: PromptTextView?
        private weak var scrollView: NSScrollView?
        /// Last values pushed up, so a re-measure that lands on the same numbers
        /// doesn't kick SwiftUI into another render pass.
        private var lastHeight: CGFloat = -1
        private var lastCaretWidth: CGFloat = -1
        private var lastCaretY: CGFloat = .greatestFiniteMagnitude
        /// Pinyin/kana marked text is commonly wider than the glyph eventually
        /// committed. At a line boundary it can therefore wrap to line N+1, then
        /// snap back to line N as soon as the candidate is chosen. Remember the
        /// tallest layout reached by the active composition and hold that height
        /// after commit until committed text really reaches it. The next IME word
        /// normally does so; meanwhile the row no longer pumps up and down for each
        /// syllable near the boundary.
        private var wasComposing = false
        private var compositionPeakHeight: CGFloat = 0
        private var heldCompositionHeight: CGFloat?
        init(_ parent: PromptField) { self.parent = parent }
        deinit { NotificationCenter.default.removeObserver(self) }

        /// Subscribe to the two things the row's size and the inline hint ride on:
        ///  · the text STORAGE, because IME composition (typing pinyin before it
        ///    commits) edits marked text directly in the storage WITHOUT ever firing
        ///    `textDidChange` — `didProcessEditing` is the only hook that sees it, so
        ///    it's what lets the hint trail the pinyin live;
        ///  · the clip view's bounds, because once the box is capped at
        ///    `maxVisibleLines` the last line moves by SCROLLING, not by growing.
        func observe(scroll: NSScrollView, textView tv: PromptTextView) {
            self.scrollView = scroll
            self.textView = tv
            if let storage = tv.textStorage {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(storageDidProcessEditing),
                    name: NSTextStorage.didProcessEditingNotification,
                    object: storage)
            }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(clipBoundsDidChange),
                name: NSView.boundsDidChangeNotification,
                object: scroll.contentView)
        }

        func textDidBeginEditing(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            PromptField.disableEditorMagic(tv)
            // Registers the caret only — the island's LEVEL now follows the
            // composition (`syncCompositionLevel`), not merely having focus. Dropping
            // it for the whole session parked the island below the menu bar, which
            // then drew over the black notch cap (see `NotchPanel.editingLevel`).
            (tv.window as? NotchPanel)?.beginFieldEditing()
        }

        func textDidEndEditing(_ notification: Notification) {
            // Restore the resting level now that this box is done editing.
            guard let tv = notification.object as? PromptTextView else { return }
            (tv.window as? NotchPanel)?.endFieldEditing()
            // Once the caret leaves, there is no following composition to bridge
            // into. Return a provisional extra line to its real content height.
            resetHeightStabilization()
            report(for: tv)
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingText,
                  let tv = notification.object as? PromptTextView else { return }
            // A non-IME edit (plain typing, delete, paste) is an explicit new
            // layout decision and may shrink normally. An IME commit arrives while
            // `wasComposing` is still true; that edge deliberately keeps the floor.
            if !tv.hasMarkedText(), !wasComposing {
                resetHeightStabilization()
            }
            PromptTextView.lastEdited = tv
            parent.text = tv.expandedText()
            // Belt-and-suspenders: macOS can re-arm prediction as you type, so keep
            // it disabled on every change (cheap idempotent set).
            PromptField.disableEditorMagic(tv)
            // The commit edge, for the case where the storage observer isn't installed.
            syncCompositionLevel(tv)
            // Keeping the caret in view is `report`'s job, not this one's — it is
            // the only place that knows whether the box is actually scrolling yet.
            // Chasing the caret from here scrolled a box that had merely WRAPPED,
            // against a frame that hadn't grown yet: see `report`.
            report(for: tv)
        }

        /// The IME path: fires on EVERY storage edit, marked text included. Posted
        /// from inside `processEditing`, so defer one runloop tick before reading the
        /// layout — measuring mid-edit would read a half-applied state.
        @objc private func storageDidProcessEditing() {
            // The window level, unlike the measurement, is read SYNCHRONOUSLY: this
            // notification lands while the input server is handling the keystroke that
            // set the marked text, so stepping aside now means the candidate window
            // never gets a frame with the island on top of it.
            if let tv = textView { syncCompositionLevel(tv) }
            DispatchQueue.main.async { [weak self] in
                guard let self, let tv = self.textView else { return }
                // Re-sync after `NSTextView` finishes clearing `markedRange` on commit.
                self.syncCompositionLevel(tv)
                self.report(for: tv)
            }
        }

        /// Park the island under the IME candidate window for exactly as long as
        /// there's a composition to show it for, and put it back above the menu bar
        /// the instant the candidate commits — see `NotchPanel.editingLevel` for why
        /// the level can't just stay down for the whole editing session.
        private func syncCompositionLevel(_ tv: NSTextView) {
            (tv.window as? NotchPanel)?.setComposing(tv.hasMarkedText())
        }

        /// A scroll only re-measures; it never chases the caret. Chasing from here
        /// re-entered itself: `scrollRangeToVisible` scrolls, which posts this
        /// notification, which chased again — and when the centred scroll never
        /// settled on one offset, that recursed until the main thread's stack ran
        /// out. It also yanked a box the user had scrolled
        /// by hand straight back to the caret.
        @objc private func clipBoundsDidChange() {
            guard let tv = textView else { return }
            report(for: tv, chaseCaret: false)
        }

        // MARK: Measurement (row height + where the last line ends, IME-aware)

        /// `report`, one runloop tick later. The only safe way to measure from inside
        /// `updateNSView`: the reports write SwiftUI state, which is illegal during
        /// SwiftUI's own update pass.
        func reportAfterUpdate(for tv: PromptTextView) {
            DispatchQueue.main.async { [weak self, weak tv] in
                guard let self, let tv else { return }
                self.report(for: tv)
            }
        }

        /// Drop only the IME wrap hysteresis. `lastHeight` stays intact so the next
        /// report publishes the real height when it differs from the held value.
        func resetHeightStabilization() {
            wasComposing = false
            compositionPeakHeight = 0
            heldCompositionHeight = nil
        }

        /// Lay the text out and push up the two numbers the row is built from: the
        /// box's height (clamped to the line cap) and where the last line ENDS — its
        /// width, and its vertical offset from the box's centre. Everything is read
        /// from the layout manager, so a wrapped line, a pasted paragraph and a
        /// half-composed pinyin syllable all measure the same way.
        func report(for tv: PromptTextView, chaseCaret: Bool = true) {
            guard let layout = tv.layoutManager, let container = tv.textContainer else { return }
            layout.ensureLayout(for: container)

            let line = PromptField.lineHeight(for: parent.fontSize)
            // `usedRect` stops at the last GLYPH, so a trailing newline (an empty last
            // line the caret sits on) needs the extra fragment to be counted too.
            var used = layout.usedRect(for: container).height
            if layout.extraLineFragmentTextContainer != nil {
                used = max(used, layout.extraLineFragmentRect.maxY)
            }
            let lines = CGFloat(max(1, parent.maxVisibleLines))
            let cap = line * lines + parent.lineSpacing * (lines - 1)
            let measuredHeight = min(max(used, line), cap).rounded(.up)

            // Stabilize the IME boundary case described above. Growing is immediate
            // so marked text and its caret remain visible. Shrinking is deferred
            // only when the just-committed candidate is narrower than its marked
            // spelling; ordinary edits never acquire this floor.
            let composing = tv.hasMarkedText()
            if composing {
                if !wasComposing {
                    // Carry only an IME floor from the previous syllable. Using
                    // `lastHeight` here would also carry a stale height across a
                    // programmatic recall/submit before its deferred re-measure.
                    compositionPeakHeight = max(
                        measuredHeight, heldCompositionHeight ?? 0)
                } else {
                    compositionPeakHeight = max(compositionPeakHeight, measuredHeight)
                }
            } else if wasComposing {
                if compositionPeakHeight > measuredHeight + 0.5 {
                    heldCompositionHeight = max(
                        heldCompositionHeight ?? 0, compositionPeakHeight)
                }
                compositionPeakHeight = 0
            }
            wasComposing = composing

            var height = measuredHeight
            if let held = heldCompositionHeight {
                if measuredHeight >= held - 0.5 {
                    // Committed text has naturally occupied the provisional line;
                    // from here the real measurement owns the height again.
                    heldCompositionHeight = nil
                } else {
                    height = held
                }
            }

            // The scroller exists only once the text has capped out and truly
            // scrolls. Kept OFF otherwise so transient mid-animation layouts can't
            // flash the overlay knob over the panel (the ghost "cursor" bug).
            let scrollable = used > cap + 0.5
            if let scroll = scrollView {
                if scroll.hasVerticalScroller != scrollable {
                    scroll.hasVerticalScroller = scrollable
                }
                // Below the cap the box does not scroll, it GROWS — so the one
                // correct offset is the top, always. Don't `scrollRangeToVisible`
                // here: on the keystroke that wraps a line the caret sits on a line
                // the frame hasn't grown to yet (that lands a runloop tick later),
                // so AppKit scrolls a whole line down and slices the top line off.
                //
                // Past the cap the box really is a scroller and the caret has to be
                // chased — after the height is settled (the frame stops changing
                // at the cap), so it only ever scrolls content that doesn't fit.
                // Mid-growth after a paste the frame is still shorter than the
                // text. Pinned to the top, the last line was cut by the bottom
                // edge as it swept down and read as squashed. While the gap is
                // more than a line and a half, the text rides the bottom edge
                // instead, so the last line stays whole and the first lines come
                // in from the top. A single wrapped line keeps the top anchor:
                // its frame grows a tick later, and riding the bottom there
                // moved the whole text up and back on every wrap.
                let visible = scroll.contentView.bounds.height
                let doc = tv.frame.height
                let overflow = doc - visible
                // One wrapped line's real step includes `lineSpacing` and CJK
                // glyph fallback height — comparing against bare Latin `line`
                // tripped this paste-only branch on a single ⇧⏎ in MenuBarChat.
                let firstLineHeight: CGFloat = layout.numberOfGlyphs > 0
                    ? layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).height
                    : line
                let singleLineStep = max(line + parent.lineSpacing, firstLineHeight)
                if scrollable {
                    if chaseCaret { tv.scrollRangeToVisible(tv.selectedRange()) }
                } else if overflow > singleLineStep * 1.5 {
                    let target = NSPoint(x: 0, y: overflow.rounded())
                    if abs(scroll.contentView.bounds.origin.y - target.y) > 0.5 {
                        scroll.contentView.scroll(to: target)
                        scroll.reflectScrolledClipView(scroll.contentView)
                    }
                } else if scroll.contentView.bounds.origin.y != 0 {
                    // Re-entrant by design: this posts a bounds change, which calls
                    // back into `report`. It terminates on the next pass — the
                    // origin is 0 by then, so this branch doesn't run again.
                    scroll.contentView.scroll(to: .zero)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }

            // Where the last line ends — the anchor the inline hint hangs off.
            var lineRect = NSRect(x: 0, y: 0, width: 0, height: line)
            var endX: CGFloat = 0
            if layout.extraLineFragmentTextContainer != nil {
                lineRect = layout.extraLineFragmentRect
                endX = layout.extraLineFragmentUsedRect.maxX
            } else if layout.numberOfGlyphs > 0 {
                let last = layout.numberOfGlyphs - 1
                lineRect = layout.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
                endX = layout.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil).maxX
            }
            // The box scrolls under the cap, so the visible y of that line is its
            // position in the text MINUS however far the content has scrolled.
            let scrolled = scrollView?.contentView.bounds.origin.y ?? 0
            let centreY = lineRect.midY + tv.textContainerInset.height - scrolled
            let caretY = centreY - height / 2

            let callerIsStale = parent.currentHeight.map { abs($0 - height) > 0.5 } ?? false
            if height != lastHeight || callerIsStale {
                lastHeight = height
                parent.onHeightChange(height)
            }
            let width = tv.string.isEmpty ? 0 : ceil(endX)
            if width != lastCaretWidth {
                lastCaretWidth = width
                parent.onCaretWidth(width)
            }
            if abs(caretY - lastCaretY) > 0.5 {
                lastCaretY = caretY
                parent.onCaretY(caretY)
            }
        }

        // MARK: Keys

        /// The authoritative kill switch for the word-completion popup: the text view
        /// asks its delegate for completions on every edit; returning an empty list
        /// (and -1 selection) means there's never anything to show, so the panel never
        /// appears. (Don't call `complete(_:)` ourselves — it *opens* the panel.)
        func textView(_ textView: NSTextView,
                      completions words: [String],
                      forPartialWordRange charRange: NSRange,
                      indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            index?.pointee = -1
            return []
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Defensively swallow the "show completions" command too.
            if commandSelector == #selector(NSResponder.complete(_:)) {
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                // ⇧⏎ breaks the line instead of sending it — the way to write the
                // second paragraph the box can now show. Plain ⏎ still submits.
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                // Give the recent-list highlight first crack at Enter — if a row is
                // keyboard-selected, open it; otherwise submit the prompt as usual.
                if parent.onSubmitNav() { return true }
                if let prompt = textView as? PromptTextView { SentText.arm(prompt) }
                parent.onSubmit()
                return true
            }
            // ⌥⏎ — AppKit's own "newline, don't submit" command. Let it through.
            if commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                return false
            }
            // Tab steps the idle prompt's destination cycle (Ask → Note →
            // Remind); Shift-Tab flips the Ask ⇄ Agent bucket. A caller that
            // wants only one behaviour leaves `onBackTab` nil, and Shift-Tab
            // falls back to `onTab`. The caller
            // decides whether to consume the key; unconsumed, it falls through
            // to its usual focus move.
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                return parent.onTab()
            }
            if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                return (parent.onBackTab ?? parent.onTab)()
            }
            // ← on an empty field means "go back" (start a new conversation) rather
            // than moving a caret that has nothing to move. With text present we let
            // it fall through so normal cursor movement still works while editing.
            if commandSelector == #selector(NSResponder.moveLeft(_:)),
               parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parent.onBack()
                return true
            }
            // ↓ / ↑ drive history recall / the recent list. They fire on an empty
            // field, and *also* while a recall session is live (`isRecalling`) — so
            // once ↑ has pulled a past question into the box, pressing ↑/↓ again
            // steps through history instead of moving the caret. Otherwise (text
            // present, no recall) the arrows move the caret as usual. `onDown`/`onUp`
            // return whether they consumed the key, so ↓ with no history at all still
            // falls through to default behaviour.
            // …and an open menu takes them first, text or no text: with `/no` in
            // the box the arrows belong to the menu's rows, not to the caret.
            let emptyOrRecalling =
                parent.isMenuOpen()
                || parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || parent.isRecalling()
            if commandSelector == #selector(NSResponder.moveDown(_:)), emptyOrRecalling {
                return parent.onDown()
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)), emptyOrRecalling {
                return parent.onUp()
            }
            return false
        }
    }
}

/// A short explanation that trails the caret and docks at the prompt's trailing
/// edge. Used only while a punctuation prefix has explicitly armed Note mode.
struct InlineModeHint: View {
    var text: String
    var fontSize: CGFloat
    var caretWidth: CGFloat
    var caretY: CGFloat = 0
    var availableWidth: CGFloat
    var tint: Color

    private static let gap: CGFloat = 8

    static func reservedTrailingWidth(text: String, fontSize: CGFloat) -> CGFloat {
        width(of: "— \(text)", fontSize: fontSize) + gap
    }

    private static func width(of string: String, fontSize: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize)
        return ceil((string as NSString).size(withAttributes: [.font: font]).width)
    }

    private static func baselineDrop(fontSize: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize)
        let swiftUILine = (font.ascender - font.descender).rounded(.up)
        let nativeLine = NSLayoutManager().defaultLineHeight(for: font)
        return max(0, (swiftUILine - nativeLine) / 2)
    }

    var body: some View {
        let reserved = Self.reservedTrailingWidth(text: text, fontSize: fontSize)
        let dock = availableWidth - reserved + Self.gap
        let start = min(PromptField.textInset + caretWidth + Self.gap, dock)

        Text("— \(text)")
            .font(.sf(fontSize))
            .foregroundStyle(tint.opacity(0.42))
            .lineLimit(1)
            .fixedSize()
            .offset(x: start, y: caretY + Self.baselineDrop(fontSize: fontSize))
            .animation(.smooth(duration: 0.25), value: start)
            .animation(.smooth(duration: 0.25), value: caretY)
            .transition(.opacity)
    }
}

/// The compact substring filter that sits above the recent list once it grows past a
/// handful of rows. An `NSViewRepresentable` over `NSTextField` — NOT a SwiftUI
/// `TextField` — for the same reason `PromptField` is: a plain SwiftUI field pops the
/// floating autocomplete/suggestions panel and applies smart substitutions, which
/// would be jarring over the glass. We reuse `PromptField.disableEditorMagic` to kill
/// all of that on the field editor. Deliberately *not* auto-focused: keyboard focus
/// stays in the main prompt so ↓/↑ still drive the list; the user clicks the field to
/// start filtering.
struct HistorySearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat
    /// When this flips true the field grabs first-responder once, so the filter
    /// icon can deposit the caret straight into the expanded field.
    var focusTrigger: Bool = false
    /// Return in the field. Nil leaves Return to the field.
    var onSubmit: (() -> Void)? = nil
    /// Esc in the field. Nil leaves Esc to the window.
    var onCancel: (() -> Void)? = nil
    /// The caret left the field.
    var onEnd: (() -> Void)? = nil
    var color: Color = Tokens.text2
    var alignment: NSTextAlignment = .natural
    /// Taking focus selects the text, for a value to be replaced.
    var selectsAll = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        // MagiclessTextField matters MOST here: this field is deliberately not
        // auto-focused (see above) — a click is its normal way in, which is
        // exactly the path where editor magic would stay armed until the
        // first committed keystroke.
        let field = MagiclessTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.isAutomaticTextCompletionEnabled = false
        field.allowsCharacterPickerTouchBarItem = false
        field.importsGraphics = false
        field.allowsEditingTextAttributes = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyStyle(to: field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        // Same composition guard as PromptField: never overwrite the field while an
        // IME composition is in flight, or half-typed pinyin gets wiped.
        let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
        if !composing, field.stringValue != text { field.stringValue = text }
        applyStyle(to: field)
        // Kill editor-level magic whenever this field owns the field editor (the
        // editor is created lazily on first focus; re-applying is harmless).
        if let editor = field.currentEditor() {
            PromptField.disableEditorMagic(editor)
        }
        // Take focus exactly ONCE per rising edge of focusTrigger, mirroring
        // PromptField's latch so we don't fight the field editor on every render.
        let coord = context.coordinator
        if focusTrigger {
            if !coord.didFocus, field.currentEditor() == nil {
                coord.didFocus = true
                DispatchQueue.main.async { [weak field] in
                    guard let field, field.currentEditor() == nil else { return }
                    // A field made with the trigger already on joins its window
                    // after this update, so the window is looked up here.
                    guard let window = field.window else { coord.didFocus = false; return }
                    window.makeFirstResponder(field)
                    if let editor = field.currentEditor() {
                        // Collapse the auto-select-all that `becomeFirstResponder`
                        // does, so a re-focus drops a caret at the end instead of
                        // highlighting the whole field (see PromptField for why).
                        if !coord.parent.selectsAll {
                            editor.selectedRange = NSRange(location: editor.string.count, length: 0)
                        }
                        PromptField.disableEditorMagic(editor)
                    }
                }
            }
        } else {
            coord.didFocus = false   // re-arm for the next expand
        }
    }

    private func applyStyle(to field: NSTextField) {
        let wantFont = NSFont.systemFont(ofSize: fontSize)
        if field.font != wantFont { field.font = wantFont }
        let wantText = NSColor(color)
        if field.textColor != wantText { field.textColor = wantText }
        if field.alignment != alignment { field.alignment = alignment }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        let wantPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor(Tokens.text4),
                .font: wantFont,
                .paragraphStyle: paragraph,
            ]
        )
        if field.placeholderAttributedString != wantPlaceholder {
            field.placeholderAttributedString = wantPlaceholder
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HistorySearchField
        /// One-shot latch: true once we've taken focus for the current rising edge
        /// of `focusTrigger`, reset when it falls.
        var didFocus = false
        init(_ parent: HistorySearchField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
            syncCompositionLevel(field)
        }

        func control(_ control: NSControl, textView: NSTextView,
                     doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)),
               !textView.hasMarkedText(), let cancel = parent.onCancel {
                cancel()
                return true
            }
            guard commandSelector == #selector(NSResponder.insertNewline(_:)),
                  !textView.hasMarkedText(), let submit = parent.onSubmit else { return false }
            submit()
            return true
        }

        func controlTextDidBeginEditing(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            PromptField.disableEditorMagic(field.currentEditor())
            // Registers the caret only; the level follows the composition, exactly as
            // in PromptField (see `NotchPanel.editingLevel`). The field editor's own
            // storage is watched too, because marked text edits don't reliably reach
            // `controlTextDidChange` — and the candidate window has to clear the
            // island the moment the first pinyin letter lands.
            (field.window as? NotchPanel)?.beginFieldEditing()
            if let editor = field.currentEditor() as? NSTextView,
               let storage = editor.textStorage {
                self.editor = editor
                NotificationCenter.default.addObserver(
                    self, selector: #selector(editorStorageDidProcessEditing),
                    name: NSTextStorage.didProcessEditingNotification, object: storage)
            }
        }

        func controlTextDidEndEditing(_ note: Notification) {
            if let storage = editor?.textStorage {
                NotificationCenter.default.removeObserver(
                    self, name: NSTextStorage.didProcessEditingNotification, object: storage)
            }
            editor = nil
            ((note.object as? NSTextField)?.window as? NotchPanel)?.endFieldEditing()
            parent.onEnd?()
        }

        /// The field editor this coordinator is currently watching for marked text.
        private weak var editor: NSTextView?

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func editorStorageDidProcessEditing() {
            guard let editor else { return }
            (editor.window as? NotchPanel)?.setComposing(editor.hasMarkedText())
            DispatchQueue.main.async { [weak self] in
                guard let editor = self?.editor else { return }
                (editor.window as? NotchPanel)?.setComposing(editor.hasMarkedText())
            }
        }

        private func syncCompositionLevel(_ field: NSTextField) {
            guard let editor = field.currentEditor() as? NSTextView else { return }
            (field.window as? NotchPanel)?.setComposing(editor.hasMarkedText())
        }
    }
}

/// The send button — a piece of the same **Liquid Glass** as the rest of the
/// island (native `.glassEffect` on macOS 26+, blur fallback below), brightening
/// gently on hover rather than flooding to a flat white fill.
///
/// Two shapes, one control:
///   • Given a `label` ("Ask" / "Note"), it renders a **pill that spells out the
///     destination in words** — because a glyph alone (arrow vs. pencil) doesn't
///     read as "ask vs. note" at a glance. The classifier watches the text as it's
///     typed and swaps the word in place; the glyph beside it is a plain ⏎, marking
///     the key you press. So the button tells you in plain language where Enter
///     sends the line, before you press it.
///   • With no `label` (the mid-thread follow-up), it stays a bare arrow circle:
///     a follow-up is always an ask, so there's nothing to disambiguate and the
///     small inline field has no room for a word.
///
/// The label cross-fades when it flips, so ask⇄note reads as one control changing
/// meaning rather than two different buttons.
private struct ComposerDropletSizeKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var composerDropletSize: CGFloat? {
        get { self[ComposerDropletSizeKey.self] }
        set { self[ComposerDropletSizeKey.self] = newValue }
    }
}

struct SendButton: View {
    var compact: Bool = false
    /// SF Symbol for the action the current text will trigger. Defaults to the
    /// classic send arrow; callers pass a note glyph when the input reads as a jot.
    var icon: String = "arrow.up"
    /// The destination spelled out ("Ask" / "Note"). When set, the button renders
    /// as a labeled pill; when `nil`, it's the bare arrow circle (follow-up).
    var label: String? = nil
    var action: () -> Void
    @State private var hovering = false

    /// Set by `ComposerBox` when Send stands in its own droplet beside the
    /// field: the droplet's diameter, the same as the + chip on that row.
    @Environment(\.composerDropletSize) private var dropletSize

    private var size: CGFloat { dropletSize ?? (compact ? Tokens.Control.header : Tokens.Control.chip) }

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    var body: some View {
        if let label {
            Button(action: action) { pill(label) }
                // Same press-give as the island's other glass chips.
                .buttonStyle(GlassPressStyle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
                .animation(.spring(response: 0.32, dampingFraction: 0.7), value: icon)
                .animation(.spring(response: 0.32, dampingFraction: 0.7), value: label)
        } else {
            // The bare arrow: the + chip's face (`ComposerRoundChip`).
            ComposerRoundChip(mark: PhosphorIcons.Mark(asset: PhosphorIcons.bySystemName[icon] ?? icon),
                              chipSize: size, action: action)
                .id(icon)
                .transition(.scale(scale: 0.55).combined(with: .opacity))
                .animation(.spring(response: 0.32, dampingFraction: 0.7), value: icon)
        }
    }

    /// The labeled form: a glass pill reading "Ask ⏎" / "Note ⏎", the word leading
    /// so the destination is the first thing you read. Whole contents keyed on the
    /// label so a change cross-fades rather than hard-cuts.
    private func pill(_ label: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .sfFont(Tokens.TypeSize.form, weight: .medium)
            Image(icon: icon)
                .sfFont(Tokens.TypeSize.label, weight: .semibold)
        }
        .foregroundStyle(hovering ? Tokens.text1 : Tokens.text2)
        .id(label)
        .transition(.scale(scale: 0.7).combined(with: .opacity))
        .padding(.horizontal, 13)
        .frame(height: size)
        .glassCapsule(in: Capsule(style: .continuous), brighter: hovering)
        .contentShape(Capsule(style: .continuous))
    }

}

/// Keyboard guidance at the trailing edge of an Agent follow-up field. These
/// are intentionally plain labels, not controls: Enter already owns send and
/// Command-Enter owns interrupt, so glass buttons only repeated the same verbs
/// while crowding the line.
struct AgentFollowUpKeyHints: View {
    var showsInterrupt: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(L("agent.followUp.send"))
            if showsInterrupt { Text(L("agent.followUp.interrupt")) }
        }
        .sfFont(Tokens.TypeSize.meta)
        .foregroundStyle(Tokens.text4)
        .lineLimit(1)
        .fixedSize()
        // `ComposerBox` bottom-aligns trailing content so it follows the last
        // line of a growing draft. Give this label the same one-line slot as
        // the editor, keeping their text vertically centred at rest.
        .frame(height: Tokens.Control.composerSlot, alignment: .center)
        .padding(.trailing, 6)
        .accessibilityElement(children: .combine)
    }
}

/// The body of an agent run's record: every settled round in order — its
/// prompt, its own slice of the work trail, then its report — followed by the
/// round still in flight and the activity ticker underneath it.
///
/// One implementation, because the panel's detail page and its torn-off window
/// are the same page at two sizes: both walk `task.exchanges` so a follow-up
/// thread keeps ALL prior answers on screen, and both stay `isLazy`.
///
/// Callers own the scroll, the runways and the tail-follow; this owns what the
/// record is made of.
struct AgentRecordBody: View {
    let task: AgentTaskManager.AgentTask
    /// The tail spacer's id, so the host's ScrollViewReader can chase it.
    let bottomID: String
    /// Empty scroll space between the record's last row and the tail anchor —
    /// the runway the trail travels DOWN into, behind the host's floating
    /// composer, fading and frosting out on the way (see the hosts' bottom
    /// runways). It has to sit ABOVE the anchor: `scrollTo(anchor: .bottom)`
    /// aligns the anchor's bottom edge with the viewport's, so a runway placed
    /// below it would park the newest line at the viewport bottom — behind the
    /// box.
    var tailRunway: CGFloat = 0
    /// Reading sizes for the record's two voices. The main panel and detached
    /// window keep their established scale; the split history detail passes its
    /// compact 13pt scale so Agent records match chat records in the same column.
    var questionFont: CGFloat = Tokens.TypeSize.reading
    var answerFont: CGFloat = Tokens.TypeSize.reading
    /// A loop's record reads one round at a time (`LoopRoundSidebar`): the
    /// exchange at this index, or the round in flight when the index is past the
    /// last exchange. Nil shows every round.
    var onlyRound: Int? = nil
    /// Drop every loop round's question — the loop's prompt sits above the
    /// round column instead of repeating in each round.
    var hidesLoopPrompts: Bool = false

    var body: some View {
        // The flat trail (`task.log`) spans every round; the settled rounds each
        // own their own slice via `exchange.log`. Whatever's left over belongs to
        // the round in flight — its "› " prompt marker plus the tool rows it has
        // produced so far. Split by entry id, never by index, so a capped/trimmed
        // trail still partitions cleanly.
        let claimedIDs = Set(task.exchanges.flatMap { $0.log.map(\.id) })
        let hidesLivePrompt = hidesLoopPrompts && task.liveLoopRound != nil
        let liveTail = task.log.filter {
            !claimedIDs.contains($0.id) && !(hidesLivePrompt && $0.title == "› " + task.prompt)
        }
        let showsLive = onlyRound.map { $0 >= task.exchanges.count } ?? true
        // Two stacks, not one: the record keeps its own 14pt rhythm, while the
        // runway and the anchor sit in a 0-spaced stack below it — dropping the
        // spacing SwiftUI would otherwise insert on both sides of the runway.
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(task.exchanges.enumerated()), id: \.offset) { index, exchange in
                    if onlyRound == nil || onlyRound == index {
                        if !(hidesLoopPrompts && exchange.loopRound != nil) {
                            VStack(alignment: .leading, spacing: 5) {
                                if !exchange.imageFiles.isEmpty {
                                    SavedTurnImages(files: exchange.imageFiles)
                                }
                                UserQuestionBubble(text: exchange.prompt, baseFont: questionFont,
                                                   isAgent: true)
                            }
                        }
                        // The trail's last narration entry IS this round's report (the
                        // parser records it in both places) — drop it so it isn't
                        // printed again by the answer just below. See
                        // `droppingTrailingAnswer`.
                        let trail = exchange.log.droppingTrailingAnswer(exchange.answer)
                        if !trail.isEmpty || !exchange.answer.isEmpty {
                            // A lazy trail's ideal width is the "Thinking" label, so a
                            // hugging card wraps Chinese narration a few characters
                            // per line. Prose takes the column; a tool-only round
                            // still ends at its text.
                            AnswerCard(hugs: Self.trailHugs(trail)) {
                                VStack(alignment: .leading, spacing: 12) {
                                    if !trail.isEmpty {
                                        // Lazy: a long run's trail is hundreds of rows and this
                                        // page pins to the tail — see `isLazy`'s doc.
                                        AgentWorkTrailView(entries: trail, isLazy: true,
                                                           baseFont: Tokens.TypeSize.stepDown(answerFont))
                                    }
                                    if !exchange.answer.isEmpty {
                                        MarkdownBlocks(source: exchange.answer,
                                                       baseFont: Tokens.TypeSize.stepDown(answerFont))
                                    }
                                }
                            }
                        }
                    }
                }
                // The round still in flight has no settled exchange yet. Round one
                // carries no "› " marker, so its prompt is the task headline; a
                // follow-up round's prompt already rides the live tail as its
                // leading "› " marker.
                if task.isRunning, showsLive {
                    if task.exchanges.isEmpty, !hidesLivePrompt {
                        // The images the round was handed echo above its prompt,
                        // the same way a settled round's do — while it runs, this
                        // is the only place the screenshot the task was built on
                        // is visible.
                        VStack(alignment: .leading, spacing: 5) {
                            if !task.liveImageFiles.isEmpty {
                                SavedTurnImages(files: task.liveImageFiles)
                            }
                            UserQuestionBubble(text: task.prompt, baseFont: questionFont,
                                               isAgent: true)
                        }
                    } else if !task.liveImageFiles.isEmpty {
                        // A follow-up round's prompt is the trail's leading "› "
                        // marker, so its images sit directly above the trail.
                        SavedTurnImages(files: task.liveImageFiles)
                    }
                    // A follow-up round's "› " marker is the question, so it
                    // stays outside the card the way a settled round's does.
                    let liveMarker = liveTail.first.flatMap { $0.title.hasPrefix("› ") ? $0 : nil }
                    let liveWork = liveMarker == nil ? liveTail : Array(liveTail.dropFirst())
                    if let liveMarker {
                        UserQuestionBubble(text: String(liveMarker.title.dropFirst(2)),
                                           baseFont: questionFont, isAgent: true)
                    }
                    AnswerCard(hugs: Self.trailHugs(liveWork)) {
                    VStack(alignment: .leading, spacing: 12) {
                    if !liveWork.isEmpty {
                        // `live`: the trailing block is still being written, so it
                        // must not fold under the reader.
                        AgentWorkTrailView(entries: liveWork, isLazy: true, live: true,
                                           baseFont: Tokens.TypeSize.stepDown(answerFont))
                    }
                    // The collapsed row's ticker, following the trail — what the run
                    // is doing right now. Same step-under-the-answer face a chat wait
                    // line wears (`baseFont − 2`). Drop it when the trail already
                    // shows the same live activity: tool parsers add the mono row as
                    // soon as a command starts, so repeating it here in a larger prose
                    // face made two adjacent commands look unlike each other.
                    // Streaming prose is the same duplication in another form.
                    let activity = task.activity ?? L("agent.thinking")
                    let trailAlreadyShowsActivity = liveTail.last.map { entry in
                        entry.mono && entry.title.hasPrefix(activity)
                    } ?? false
                    if !NotchBody.trailTailIsStreamingProse(task.log),
                       !trailAlreadyShowsActivity {
                        CrossfadeText(text: activity,
                                      font: max(Tokens.TypeSize.meta, Tokens.TypeSize.stepDown(answerFont) - 2),
                                      color: Tokens.text3)
                            .tracking(-0.1)
                            .lineLimit(1)
                            .padding(.vertical, 2)
                    }
                    }
                    }
                }
            }
            Spacer(minLength: 0).frame(height: tailRunway)
            Color.clear.frame(height: 1).id(bottomID)
        }
        .environment(\.answerMediaBaseDirectory, task.folder)
    }

    /// Tool rows report a real line width and can hug. Narration and thinking
    /// do not: the lazy stack sizes itself to the fold header, and the paragraph
    /// then wraps inside that.
    private static func trailHugs(_ entries: [AgentLogEntry]) -> Bool {
        !entries.contains {
            !$0.mono && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// The app's **one** composer box — the recessed, growing input that every
/// follow-up line is typed into, on whichever surface it appears: the panel's
/// chat follow-up, the panel's agent-detail page, and the torn-off windows of
/// both.
///
/// It grows on `NotchBody.composerShape` (a pill on its resting line that keeps
/// the SAME corner once the draft wraps), lifts floor and rim together on focus,
/// and hands the placeholder slot to a SwiftUI label so it can clear the instant
/// IME pinyin appears. A torn-off session is the same conversation in a bigger
/// frame, so its input cannot be a different control.
///
/// The box owns its own height and caret-width state. Those only ever fed its
/// own silhouette and its placeholder's fade, so keeping them in here is what
/// lets a call site be a handful of lines.
struct ComposerBox<Header: View, Placeholder: View, Trailing: View>: View {
    @Binding var text: String
    var fontSize: CGFloat = NotchBody.followUpFontSize
    var maxVisibleLines: Int = NotchBody.promptMaxLines
    /// Flip true to pull first-responder into the box (see `PromptField`).
    var focusTrigger: Bool = false
    /// Whether the box currently holds the caret — floor and rim lift together.
    var focused: Bool = false
    /// Wear Liquid Glass instead of the painted recess. Detached follow-ups sit
    /// over another app, so the recess floor reads as a solid dark pill; glass
    /// samples through the window and stays a chip of the same material.
    var glass: Bool = false
    /// Trade the glass chip for a rim and a bare wash of a floor: the box stays
    /// legible as a field without becoming the brightest thing on the surface it
    /// sits on.
    var hollow: Bool = false
    /// Flash the rim whenever this changes, in `pulseTint` — the peripheral twin
    /// of the destination pill's word swap. `nil` = no pulse.
    var pulse: AnyHashable? = nil
    var pulseTint: Color = .white
    /// The field's slot floor — the height the box holds while the text is one
    /// line, before it grows. Plus 12 of padding it comes out at the rail's 34pt,
    /// the same height as the round chips it sits between.
    var slotFloor: CGFloat = Tokens.Control.composerSlot
    var editable: Bool = true
    var onSubmit: () -> Void
    /// Let the owning compose attach a clipboard image before the editor falls
    /// back to its ordinary text paste. Follow-up surfaces opt in only when the
    /// destination can actually receive image input.
    var onPasteImage: () -> Bool = { false }
    var onCommandSubmit: () -> Bool = { false }
    var onBack: () -> Void = {}
    var onTab: () -> Bool = { false }
    /// Optional content embedded inside the top of the box above the text field
    /// (e.g. a quoted message chip).
    @ViewBuilder var header: () -> Header
    @ViewBuilder var placeholder: () -> Placeholder
    /// The control on the trailing edge — a `SendButton` on a chat line, the
    /// `AgentFollowUpKeyHints` labels on an agent one. Shows and hides on the
    /// caller's own terms; the row's height comes from the field, so appearing
    /// here never moves the box.
    @ViewBuilder var trailing: () -> Trailing

    /// 0 until the field reports its first layout — until then the box is one
    /// line of its own type size, which is exactly what it will measure.
    @State private var height: CGFloat = 0
    @State private var totalHeight: CGFloat = 0
    @State private var caretWidth: CGFloat = 0
    @ObservedObject private var look = AppearanceStore.shared

    /// `fontSize` at the text size chosen in Settings, for the AppKit field.
    private var fieldFont: CGFloat { fontSize * look.textScale }
    private var fieldHeight: CGFloat {
        height > 0 ? height : PromptField.lineHeight(for: fieldFont)
    }
    /// The box's own outline: the field's slot (22pt at rest, taller once the
    /// text wraps) plus 6pt of padding top and bottom.
    private var shape: RoundedRectangle {
        NotchBody.composerShape(height: max(slotFloor, fieldHeight) + 12)
    }
    private var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let singleLinePad = max(0, (slotFloor - PromptField.lineHeight(for: fieldFont)) / 2)
        let editorSlotHeight = max(slotFloor, fieldHeight + singleLinePad)
        let dropletSplit = !isEmpty && fieldHeight <= slotFloor + 2 && (totalHeight == 0 || totalHeight <= 44)
        // Bottom-aligned so the trailing control stays on the box's last line as
        // a long follow-up unfolds upward, instead of floating at its middle.
        let box = VStack(alignment: .leading, spacing: 0) {
            header()
            HStack(alignment: .bottom, spacing: 6) {
                ZStack(alignment: .leading) {
                    PromptField(
                        text: $text,
                        // Empty on purpose: the box can only hard-swap its native
                        // placeholder, so the slot belongs to the SwiftUI label
                        // below, which cross-fades and yields to composing pinyin.
                        placeholder: "",
                        fontSize: fieldFont,
                        focusTrigger: focusTrigger,
                        maxVisibleLines: maxVisibleLines,
                        onSubmit: onSubmit,
                        editable: editable,
                        onBack: onBack,
                        onTab: onTab,
                        onPasteImage: onPasteImage,
                        onCommandSubmit: onCommandSubmit,
                        onCaretWidth: { caretWidth = $0 },
                        onHeightChange: { h in
                            guard abs(height - h) > 0.5 else { return }
                            withAnimation(NotchBody.promptGrowth) { height = h }
                        },
                        currentHeight: fieldHeight
                    )
                    .frame(height: fieldHeight)
                    .opacity(editable ? 1 : 0)
                    .allowsHitTesting(editable)
                    // Shown only while the editor is truly empty — committed text, a
                    // bare line break, and in-progress pinyin all hide it. (Raw
                    // `isEmpty`, not the trimmed one: a ⇧⏎-only field still shows
                    // glyphs, so the ghost must be gone.) When read-only (e.g. trial
                    // ended), always show the placeholder and keep hit-testing so an
                    // inline action button inside it can be clicked.
                    if !editable {
                        placeholder()
                            .sfFont(fontSize)
                            .foregroundStyle(Tokens.placeholder)
                            .lineLimit(1)
                            .padding(.leading, PromptField.textInset)
                            .transition(.opacity)
                    } else if text.isEmpty && caretWidth == 0 {
                        placeholder()
                            .sfFont(fontSize)
                            .foregroundStyle(Tokens.placeholder)
                            .lineLimit(1)
                            // Sit on the box's own ~2pt left inset, so the label
                            // lands where the typed glyphs will.
                            .padding(.leading, PromptField.textInset)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                // Top-anchored with fixed `singleLinePad` so line 1 never jumps
                // vertically when the AppKit text view snaps to a new height while
                // the surrounding box springs toward it.
                .padding(.top, singleLinePad)
                .frame(height: editorSlotHeight, alignment: .top)
                .clipped()
                // Drives the placeholder's fade during IME pre-composition: pinyin
                // in the editor flips `caretWidth` while `text` is still empty, and
                // without this key the label would hard-pop instead of fading.
                .animation(.easeOut(duration: 0.16), value: caretWidth == 0)
                .animation(.easeOut(duration: 0.16), value: text.isEmpty)

                trailing()
                    .environment(\.composerDropletSize, dropletSplit ? slotFloor + 12 : nil)
                    .frame(width: dropletSplit ? (slotFloor + 12) : nil,
                           height: slotFloor)
            }
            .padding(.leading, 13)
            .padding(.trailing, dropletSplit ? 0 : 6)
            .padding(.vertical, 6)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if abs(totalHeight - h) > 0.5 { totalHeight = h }
        }
        .modifier(ComposerBoxChrome(focused: focused, hasText: !isEmpty, contentHeight: totalHeight))
        .animation(.easeOut(duration: 0.2), value: focused)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isEmpty)

        if let pulse {
            box.intentChangePulse(on: pulse, shape: shape, tint: pulseTint)
        } else {
            box
        }
    }
}

extension ComposerBox where Header == EmptyView {
    init(
        text: Binding<String>,
        fontSize: CGFloat = NotchBody.followUpFontSize,
        maxVisibleLines: Int = NotchBody.promptMaxLines,
        focusTrigger: Bool = false,
        focused: Bool = false,
        glass: Bool = false,
        hollow: Bool = false,
        pulse: AnyHashable? = nil,
        pulseTint: Color = .white,
        slotFloor: CGFloat = Tokens.Control.composerSlot,
        editable: Bool = true,
        onSubmit: @escaping () -> Void,
        onPasteImage: @escaping () -> Bool = { false },
        onCommandSubmit: @escaping () -> Bool = { false },
        onBack: @escaping () -> Void = {},
        onTab: @escaping () -> Bool = { false },
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(
            text: text,
            fontSize: fontSize,
            maxVisibleLines: maxVisibleLines,
            focusTrigger: focusTrigger,
            focused: focused,
            glass: glass,
            hollow: hollow,
            pulse: pulse,
            pulseTint: pulseTint,
            slotFloor: slotFloor,
            editable: editable,
            onSubmit: onSubmit,
            onPasteImage: onPasteImage,
            onCommandSubmit: onCommandSubmit,
            onBack: onBack,
            onTab: onTab,
            header: { EmptyView() },
            placeholder: placeholder,
            trailing: trailing
        )
    }
}

/// The composer's floor and rim. Recess is the panel recipe (a painted wash
/// sunk into the island). Glass is the detached recipe: a Liquid Glass chip
/// that samples whatever sits behind the window, so the field stays more
/// open than a dark painted pill.
private struct ComposerBoxChrome: ViewModifier {
    var focused: Bool
    var hasText: Bool = false
    var contentHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background {
                LiquidGlassFieldChrome(
                    hasText: hasText,
                    isFocused: focused,
                    invalid: false,
                    height: nil,
                    contentHeight: Double(contentHeight),
                    showClearButton: false,
                    showsDroplet: false,
                    onClear: {}
                )
                .equatable()
                .allowsHitTesting(false)
            }
    }
}

/// Thumbnails for images explicitly pasted into a compose. Shared by the idle
/// prompt and every follow-up surface so an attachment has the same preview,
/// removal affordance, and overflow treatment before the first and later rounds.
struct ComposeImagesAttachedLine: View {
    let images: [NSImage]
    let onRemove: (Int) -> Void

    @Environment(\.imageLightboxHostID) private var lightboxHostID
    @State private var hoveredIndex: Int?

    /// A task can carry 20 images, far more than fits across the panel or a
    /// detached window, so the strip shows the first few and counts the rest.
    private static let stripMax = 6
    /// How far the remove badge's center sits past the thumbnail's corner.
    private static let badgeOverhang: CGFloat = 5
    /// How far the hover area reaches past the corner: to the badge's far edge
    /// (its 15 pt circle around a center `badgeOverhang` out).
    private static let badgeReach: CGFloat = 13
    /// The remove badge: dark on the notch glass, white in a light window,
    /// where the dark badge hid its dark xmark.
    private static let removeFill = Tokens.adaptive(dark: .black.withAlphaComponent(0.66),
                                                    light: .white)

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(images.prefix(Self.stripMax).enumerated()),
                    id: \.offset) { index, image in
                Button { presentLightbox(at: index) } label: {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 34, height: 24)
                        .clipShape(RoundedRectangle.inset)
                        .overlay(
                            RoundedRectangle.inset
                                .strokeBorder(Tokens.ink.opacity(0.14), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
                .overlay(alignment: .topTrailing) {
                    Button { onRemove(index) } label: {
                        Image(icon: "xmark")
                            .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                            .foregroundStyle(Tokens.text1)
                            .frame(width: 15, height: 15)
                            .background(Circle().fill(Self.removeFill))
                            .overlay(Circle().strokeBorder(Tokens.hairline, lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.12), radius: 1.5, y: 0.5)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                    .offset(x: Self.badgeOverhang, y: -Self.badgeOverhang)
                    .opacity(hoveredIndex == index ? 1 : 0)
                    .allowsHitTesting(hoveredIndex == index)
                }
                // The badge sticks out past the thumbnail's top-right corner,
                // over the next thumbnail. The hover area takes in that corner,
                // so moving onto the badge keeps this thumbnail hovered, and the
                // hovered thumbnail draws above its neighbour, so the click
                // reaches its badge and not the next thumbnail. Without both, a
                // badge that overlaps a neighbour could never be clicked.
                .padding(.top, Self.badgeReach)
                .padding(.trailing, Self.badgeReach)
                .contentShape(Rectangle())
                .onHover { inside in
                    withAnimation(.easeOut(duration: Tokens.rowFade)) {
                        hoveredIndex = inside
                            ? index
                            : (hoveredIndex == index ? nil : hoveredIndex)
                    }
                }
                .padding(.top, -Self.badgeReach)
                .padding(.trailing, -Self.badgeReach)
                .zIndex(hoveredIndex == index ? 1 : 0)
            }
            if images.count > Self.stripMax {
                Button { presentLightbox(at: Self.stripMax) } label: {
                    Text("+\(images.count - Self.stripMax)")
                        .sfFont(Tokens.TypeSize.caption, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(Tokens.text4)
                        .frame(width: 26, height: 24)
                        .background(
                            RoundedRectangle.inset
                                .fill(Tokens.wellFill)
                        )
                        .overlay(
                            RoundedRectangle.inset
                                .strokeBorder(Tokens.ink.opacity(0.14), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
            }
        }
        // The x badges overhang their thumbnails; give the row that room back.
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Same overlay a chat image opens into. The bytes live in memory until
    /// send, so they are seeded into the media cache under a synthetic URL the
    /// lightbox already knows how to page.
    private func presentLightbox(at index: Int) {
        guard let hostID = lightboxHostID, images.indices.contains(index) else { return }
        var refs: [AnswerImageRef] = []
        refs.reserveCapacity(images.count)
        var seeds: [String: NSImage] = [:]
        for (i, image) in images.enumerated() {
            let url = "notch-memory://compose/\(hostID.uuidString)/\(i)"
            seeds[url] = image
            refs.append(AnswerImageRef(alt: "", urlString: url))
        }
        AnswerMediaLoader.shared.seedImages(seeds)
        ImageLightboxCenter.shared.present(.init(images: refs, index: index, host: hostID))
    }
}

/// A small circular icon button rendered in the **Liquid Glass** language: a
/// real translucent glass capsule (native `.glassEffect` on macOS 26+, a blurred
/// `NSVisualEffectView` fallback below that) with the signature soft specular rim
/// and a gentle brighten-on-hover. Used for the in-panel settings entry so the
/// affordance reads as a piece of the same glass island, not a flat icon.
struct GlassIconButton: View {
    var systemName: String
    /// Optional destination cue for controls that open another surface. The
    /// glyph cross-fades quickly on hover instead of using a symbol morph.
    var hoverSystemName: String? = nil
    var help: String
    /// Which side the hover hint floats on — `.top` by default, since these chips
    /// sit at the panel's bottom edge where up is where the room is.
    var tipEdge: VerticalEdge = .top
    var size: CGFloat = Tokens.Control.chip
    /// Glyph point size inside the capsule. The compact header corners pass a
    /// smaller value so the glass reads as a quiet mark rather than a full button.
    var glyphSize: CGFloat = Tokens.TypeSize.form
    /// Whether the hover tooltip shows. Off by default — these icon chips are
    /// self-evident and hover cards would only clutter the panel; the
    /// accessibility label stays either way.
    var showsTooltip: Bool = false
    var action: () -> Void

    @State private var hovering = false

    @ViewBuilder
    private var glyph: some View {
        if let hoverSystemName {
            Image(icon: hovering ? hoverSystemName : systemName)
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.08), value: hovering)
        } else {
            Image(icon: systemName)
                .contentTransition(.symbolEffect(.replace))
        }
    }

    var body: some View {
        Button(action: action) {
            glyph
                .sfFont(glyphSize, weight: .regular)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                .frame(width: size, height: size)
                .glassCapsule(in: Circle(), brighter: hovering)
                .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        // The same glass tip every icon button uses — one tooltip species.
        .notchTooltip(help, edge: tipEdge, shows: showsTooltip)
        .accessibilityLabel(help)
    }
}

/// The one state transition every pin affordance uses: a loose, tilted outline
/// settles into a filled upright tack. Keeping the symbol replacement, angle and
/// timing together prevents the panel and detached-window variants from drifting.
struct PinStateGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var pinned: Bool
    var size: CGFloat
    var weight: Font.Weight
    /// Lets a persistent chrome slot morph from its non-pin role into this pin
    /// without replacing the view (the compact composer's sliders are that case).
    var alternateSystemName: String? = nil
    var alternateSize: CGFloat? = nil

    var body: some View {
        let systemName = alternateSystemName ?? (pinned ? "pin.fill" : "pin")
        Image(icon: systemName)
            .sfFont(alternateSize ?? size, weight: weight)
            .rotationEffect(.degrees(alternateSystemName == nil && !pinned ? 32 : 0))
            .contentTransition(.symbolEffect(.replace))
            .animation(reduceMotion ? nil : .easeOut(duration: Tokens.hoverFade), value: systemName)
    }
}

/// A row of glyphs riding one Liquid Glass capsule — the panel/detached-window
/// trailing-cluster species, extracted so every caller shares one implementation.
/// The capsule is a quiet whisper of glass at rest and comes to full rim+specular
/// strength whenever the pointer is on any segment (or a segment is `engaged`,
/// e.g. a live pin); each segment carries a soft round highlight under its glyph.
/// `ResultTrailingCluster`, `WindowTrailingCluster`, and the agent detail header
/// all build on this — don't hand-roll another two-icon glass pill.
struct GlassSegmentCluster: View {
    struct Segment {
        /// Stable semantic identity for clusters whose leading/trailing segments
        /// can appear or disappear. When omitted, the original index identity is
        /// preserved for fixed clusters.
        var id: String?
        var engaged: Bool
        var tooltip: String
        /// Off for a segment that opens a menu: the menu names what it holds.
        var showsTooltip = true
        var action: () -> Void
        var glyph: (Bool) -> AnyView

        init<Glyph: View>(id: String? = nil, engaged: Bool = false, tooltip: String,
                          action: @escaping () -> Void,
                          @ViewBuilder glyph: @escaping () -> Glyph) {
            self.id = id
            self.engaged = engaged
            self.tooltip = tooltip
            self.action = action
            self.glyph = { _ in AnyView(glyph()) }
        }

        init<Glyph: View>(id: String? = nil, engaged: Bool = false, tooltip: String,
                          action: @escaping () -> Void,
                          @ViewBuilder hoverAwareGlyph: @escaping (Bool) -> Glyph) {
            self.id = id
            self.engaged = engaged
            self.tooltip = tooltip
            self.action = action
            self.glyph = { hovering in AnyView(hoverAwareGlyph(hovering)) }
        }
    }

    private enum SegmentIdentity: Hashable {
        case semantic(String)
        case index(Int)
    }

    private struct IdentifiedSegment: Identifiable {
        let id: SegmentIdentity
        let segment: Segment
    }

    var segments: [Segment]
    /// Square tap target per segment (also the pill's height).
    var chip: CGFloat = 26
    /// Which side the hover hints float on. Every caller parks this cluster in a
    /// header at the top of its panel/window, so the tip drops DOWN by default —
    /// floating it up would run it off the top edge.
    var tipEdge: VerticalEdge = .bottom
    /// Off by default — header action clusters are self-evident and hover cards
    /// would only clutter or clip at window edges. Accessibility labels remain;
    /// opt in only when a glyph carries hidden status (e.g. cloud connection).
    var showsTooltips = false
    /// Drop the glass pill and render the glyphs bare. For the panel's result
    /// header, where these chips are hover-only chrome: a slab of glass appearing
    /// and vanishing with the pointer reads as the panel twitching, while bare
    /// marks just arrive. Without the pill the glyphs carry their own resting
    /// dimming (the glass used to do it) and stand further apart, since nothing
    /// binds them into one control any more.
    var glass: Bool = true
    /// The capsule floats over a foreign window, not over one of our dark slabs
    /// (the prompt-shortcut band). Smokes the glass so the white glyphs keep
    /// their contrast over a light backdrop, and drops the resting dimming —
    /// 55% of a dark pill over a white page is a pale smudge, not quiet chrome.
    var smoked: Bool = false
    /// Bare cluster only: off draws no glass chip under a hovered or engaged
    /// glyph; the glyph brightens and nothing else changes.
    var bareChip: Bool = true
    /// Bare cluster only: the glyphs rest at `text2` instead of `text3`,
    /// for a cluster over a busy backdrop (the menu bar chat's header).
    var restsBright: Bool = false

    /// The glass pill's width, for a view that has to stay clear of it.
    static func width(segments: Int, chip: CGFloat = 26) -> CGFloat {
        // The row's own inset, then `LiquidGlassButtonGroup`'s 3 on each side.
        chip * CGFloat(segments) + (segments > 1 ? 8 : 0) + 6
    }

    // Fixed clusters keep their index identity. A cluster with conditional
    // segments can supply semantic ids so removing a neighbour does not make
    // SwiftUI replace every glyph after it — and the hover follows the actual
    // button while it slides into its new slot.
    @State private var hoveredSegmentID: SegmentIdentity? = nil
    /// Is the pointer anywhere on the CLUSTER — which is not the same question as
    /// "is it on a segment". Crossing from one mark to the other passes through
    /// the pill's own padding and the gap between them, and there the per-segment
    /// hovers read `nil` for a beat: the pill was fading out and back in every
    /// time the pointer moved between its two halves. The capsule belongs to the
    /// whole control, so it takes the whole control's hover.
    @State private var clusterHovered = false

    /// With one glassed segment the pill *is* the segment: its own brightening
    /// already answers "the pointer is here", so the per-segment round highlight
    /// would only draw a second circle inside the capsule — two nested pieces of
    /// glass for one control (the detached window's close ×). The highlight earns
    /// its keep only when there are siblings to tell apart.
    private var segmentHighlight: Bool { !glass || segments.count > 1 }

    private var identifiedSegments: [IdentifiedSegment] {
        segments.enumerated().map { index, segment in
            IdentifiedSegment(
                id: segment.id.map(SegmentIdentity.semantic) ?? .index(index),
                segment: segment
            )
        }
    }

    var body: some View {
        let segmentRow = HStack(spacing: glass ? 0 : 6) {
            ForEach(identifiedSegments) { item in
                let seg = item.segment
                if showsTooltips && seg.showsTooltip {
                    segmentButton(id: item.id, segment: seg)
                        .notchTooltip(seg.tooltip, edge: tipEdge)
                        .accessibilityLabel(seg.tooltip)
                } else {
                    segmentButton(id: item.id, segment: seg)
                        .accessibilityLabel(seg.tooltip)
                }
            }
        }
        .padding(.horizontal, glass && segments.count > 1 ? 4 : 0)
        Group {
            if glass {
                LiquidGlassButtonGroup(orientation: .horizontal, hovered: clusterHovered) {
                    segmentRow
                }
            } else {
                segmentRow
            }
        }
        .onHover { inside in
            clusterHovered = inside
            // Leaving fast can outrun a segment's own exit — drop the highlight
            // with the cluster rather than leaving one mark lit behind us.
            if !inside { hoveredSegmentID = nil }
        }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hoveredSegmentID)
        .animation(.easeOut(duration: Tokens.hoverFade), value: clusterHovered)
        .animation(.easeOut(duration: Tokens.hoverFade), value: segments.map(\.engaged))
    }

    private func segmentButton(id: SegmentIdentity, segment seg: Segment) -> some View {
        let hovering = hoveredSegmentID == id
        return Button(action: seg.action) {
            seg.glyph(hovering)
                // Glassed: pure white, the pill behind carries the resting
                // dimming. Bare: the glyph does it itself, and rests QUIET —
                // the answer-footer icons' level (text3), not a second row of
                // bright chrome competing with the text. Direct hover (or a
                // live pin) brings it up to full ink.
                .foregroundStyle(glass ? Tokens.ink
                                      : (hovering || seg.engaged ? Tokens.text1
                                         : (restsBright ? Tokens.text2 : Tokens.text3)))
                .frame(width: chip, height: chip)
                .background {
                    if glass {
                        Circle().fill(Tokens.ink.opacity(
                            segmentHighlight && seg.engaged ? 0.20 : 0))
                    } else if bareChip {
                        // Bare cluster: there is no pill to brighten, so the glass
                        // arrives per glyph — one round chip that lights under the
                        // pointer and fades back to nothing, instead of a slab
                        // sitting behind both marks at rest.
                        // Quiet: the resting glass strength, at less than full
                        // opacity. Under a single glyph, a fully lit chip reads
                        // as a button that appeared — this should read as the
                        // pointer catching a little light. An engaged segment (a
                        // live pin) is the exception: it means "on", so it takes
                        // the full brightened chip.
                        Color.clear
                            .glassCapsule(in: Circle(), brighter: seg.engaged)
                            .opacity(seg.engaged ? 1 : (hovering ? 0.65 : 0))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
        .onHover { inside in
            if inside { hoveredSegmentID = id }
            else if hoveredSegmentID == id { hoveredSegmentID = nil }
        }
    }
}

/// A small **text** pill in the same Liquid Glass language as `GlassIconButton`
/// — a translucent glass capsule that brightens on hover. Used for word actions
/// like "Clear" so they read as part of the glass island, not flat link text.
struct GlassTextButton: View {
    var title: String
    /// Text size; the capsule's padding scales with it so the pill stays
    /// proportional. Defaults to the original 11pt.
    var fontSize: CGFloat = Tokens.TypeSize.meta
    /// Washes the glass in a colour, for the one action a surface leads with.
    /// A tinted pill reads in brighter ink.
    var tint: Color? = nil
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .sfFont(fontSize)
                .foregroundStyle(tint == nil
                                 ? (hovering ? Tokens.text1 : Tokens.text3)
                                 : (hovering ? Tokens.text1 : Tokens.text2))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassCapsule(in: Capsule(style: .continuous), brighter: hovering, tint: tint)
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// The panel header's back control as **one whole piece of Liquid Glass** —
/// chevron and panel title live inside a single glass capsule instead of a bare
/// glyph sitting next to a loose caption. The header then reads as one physical
/// affordance you press, in the same material as every other chip on the island,
/// rather than two unrelated marks that happen to share a row.
struct PanelBackPill: View {
    var title: String
    var help: String
    var action: () -> Void

    @State private var hovering = false

    init(title: String, help: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.help = help ?? title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(icon: "chevron.left")
                    .sfFont(Tokens.TypeSize.label, weight: .regular)
                Text(title)
                    .sfFont(Tokens.TypeSize.label, weight: .regular)
                    .lineLimit(1)
            }
            .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
            .padding(.leading, 8)
            .padding(.trailing, 11)
            .frame(height: 26)
            .glassCapsule(in: Capsule(style: .continuous), brighter: hovering)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(help)
    }
}

/// One chip of a segmented tab strip — the one shape every switcher in the app
/// wears: a rounded-square glass tile, a soft translucent pane with a lit rim,
/// brighter under the pointer and brightest on the open tab. Settings' connector
/// groups, the prompt-template groups, the side page's tabs, History's filter
/// pills and the survey's choices all draw from this, so a strip added later
/// cannot land in a style of its own.
///
/// The tile is a continuous 8pt rounded square rather than a capsule: the corner
/// is what makes a row of them read as separate segments of one control instead
/// of a run of loose pills. The strip's gap is 6pt against this chip's 28pt
/// height, the same proportion the icon chips use.
struct TabChip: View {
    /// Which register the label is set in. A tab that heads a section of cards
    /// takes the panel's small-caps caption, the same font as the group headings
    /// under it; a plain switcher takes the body-ish meta.
    enum Typeface { case meta, caption }

    var title: String
    var active: Bool
    var typeface: Typeface = .meta
    var action: () -> Void

    @State private var hovering = false

    static let height: CGFloat = 28
    static let gap: CGFloat = 6
    static let corner: CGFloat = 8

    private var ink: Color {
        active ? Tokens.text1 : (hovering ? Tokens.text1 : Tokens.text2)
    }

    var body: some View {
        let labelView = Group {
            switch typeface {
            case .meta:
                Text(title)
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(ink)
            case .caption:
                Text(title)
                    .captionLabel(color: ink)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 11)
        .frame(height: Self.height)

        LiquidGlassButton(
            height: Double(Self.height),
            borderAlpha: active ? 0.30 : (hovering ? 0.22 : 0.14),
            selected: active,
            action: action
        ) {
            labelView
        }
        .onHover { hovering = $0 }
    }
}

/// The panel header's back chevron — the one control that walks a full-panel
/// module (Settings, What's New, the first-run guide) back where it came from.
/// A quiet 26pt glyph over the same soft capsule wash every other row-level
/// affordance uses, so the three headers open and close with one gesture in one
/// voice — keep it the only copy.
///
/// Not to be confused with the result header's `GlassBackButton` — that one is a
/// real glass circle because it sits *on* the glass, opposite the glass trailing
/// cluster; this one sits inside a panel's own chrome.
struct PanelBackButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(icon: "chevron.left")
                .sfFont(Tokens.TypeSize.form, weight: .semibold)
                .foregroundStyle(Tokens.text2)
                .frame(width: Tokens.Control.header, height: Tokens.Control.header)
                .contentShape(Rectangle())
        }
        .buttonStyle(RecentEntryStyle())
    }
}

/// Scales the glass capsule down a touch on press for a tactile, physical feel —
/// the glass "gives" under the cursor like the rest of the island. Internal so
/// other glass chips (e.g. the manage menu's filter capsules) share the feel.
struct GlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .scaleEffect(configuration.isPressed ? Tokens.chipPressScale : 1)
            .animation(Tokens.chipPressSpring, value: configuration.isPressed)
    }
}

/// Rows, plates, and recessed CTAs — a smaller give than a glass chip.
struct PlatePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .scaleEffect(configuration.isPressed ? Tokens.platePressScale : 1)
            .animation(Tokens.platePressSpring, value: configuration.isPressed)
    }
}

/// "Saved a note" / "Created a reminder" / "Added to Calendar" above an answer
/// that filed one, as a `processTag`. Clicking opens what it filed.
struct CaptureLineLink: View {
    let capture: NotchModel.Turn.Capture
    let font: CGFloat
    let action: (() -> Void)?
    @State private var hovering = false

    private var label: String { Self.label(for: capture.kind) }

    /// The line's words, also sent above an answer in Telegram.
    static func label(for kind: CaptureRequest.Kind) -> String {
        switch kind {
        case .note:     return L("agent.process.savedNote")
        case .reminder: return L("agent.process.createdReminder")
        case .event:    return L("agent.process.addedEvent")
        case .memory:   return L("agent.process.updatedMemory")
        case .reminderUpdate: return L("agent.process.updatedReminder")
        case .mailDraft: return L("agent.process.savedDraft")
        case .copied:    return L("agent.process.copied")
        }
    }

    var body: some View {
        Button { action?() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(label)
                    .sfFont(font)
                    .lineLimit(1)
                // Only under the cursor: at rest every tag looks the same.
                // A fixed square centred on the glyphs, like the web-search
                // line's chevron, so the arrow adds no height and the tag
                // doesn't move up or down when it appears.
                if hovering {
                    Image(icon: "arrow.up.right")
                        .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                        .frame(width: 9, height: 9)
                        .centeredOnTextGlyphs(fontSize: font)
                }
            }
                .foregroundStyle(hovering ? Tokens.text2 : Tokens.text3)
                .processTag(hovered: hovering)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .disabled(action == nil || capture.kind == .copied)
        .onHover { hovering = $0 && action != nil && capture.kind != .copied }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// The face of the lines above an answer ("Used folder …", "Updated memory"):
/// a small rounded tag with a faint fill, `ModelPickerView.Tag`'s shape.
extension View {
    func processTag(hovered: Bool = false, active: Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return self
            .padding(.horizontal, active ? 6 : 0)
            .padding(.vertical, active ? 2 : 0)
            .background(Tokens.ink.opacity(active ? (hovered ? 0.10 : 0.06) : 0), in: shape)
            .contentShape(shape)
    }
}

/// What an answer did ("Used cloud machine", "Saved a note", "Updated
/// memory", …), drawn under the bubble as an emoji in a reaction chip's face
/// (`ReactionChip`). Hover shows the words; a click opens what it points to.
struct ProcessChip: View {
    let emoji: String
    let tip: String
    /// An asset image (a product logo) in place of the emoji.
    var logo: String? = nil
    /// Short text label in place of the emoji, keeping the same compact 22pt chip.
    var label: String? = nil
    var action: (() -> Void)? = nil
    @State private var hovering = false
    @Environment(\.chatBubbleGlass) private var glass

    @ViewBuilder
    private var mark: some View {
        if let label {
            Text(label)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(Tokens.text2)
                .lineLimit(1)
        } else if let logo {
            Image(logo)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 14, height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
        } else {
            Text(emoji)
                .font(.system(size: 12))
        }
    }

    var body: some View {
        let shape = Capsule(style: .continuous)
        Button { action?() } label: {
            mark
                .padding(.horizontal, label != nil ? 9 : 7)
                .frame(height: 22)
                .background {
                    if glass {
                        Color.clear.smokedGlass(radius: 11, tint: nil)
                    } else {
                        AnswerBubbleBackground(shape: shape)
                    }
                }
                .brightness(hovering && action != nil ? 0.04 : 0)
                .contentShape(shape)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .notchTooltip(tip, edge: .top, delay: 0.15, shows: !tip.isEmpty)
        .accessibilityLabel(tip.isEmpty ? (label ?? emoji) : tip)
    }

    static func emoji(for kind: CaptureRequest.Kind) -> String {
        switch kind {
        case .note:           return "📝"
        case .reminder:       return "⏰"
        case .event:          return "📅"
        case .memory:         return "🧠"
        case .reminderUpdate: return "🔔"
        case .mailDraft:      return "✉️"
        case .copied:         return "📋"
        }
    }

    static let cloudMachine = "☁️"
    static let folder = "📁"
    static let subThread = "🧵"
}

/// The action pill under an answer: "Continue" on a cut-off answer, and the
/// choice buttons under `UserQuestionCard`. Wears the conversation's own Liquid
/// Glass bubble surface (`OptionalSmokedGlass` on the desktop card so it stays
/// legible over any wallpaper, `AnswerBubbleBackground` inside the notch panel).
struct AnswerLineButton: View {
    let title: String
    let font: CGFloat
    let action: () -> Void
    @Environment(\.chatBubbleGlass) private var onDesktop
    @State private var hovering = false
    @State private var pillHeight: CGFloat = 0

    private var pillRadius: CGFloat {
        guard pillHeight > 0 else {
            return onDesktop ? ChatBubbleChrome.glassPillRadius : ChatBubbleChrome.pillRadius
        }
        return pillHeight / 2
    }

    var body: some View {
        let radius = pillRadius
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Button(action: action) {
            Text(title)
                .sfFont(font)
                .lineLimit(1)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text2)
                .padding(.horizontal, onDesktop ? 14 : 12)
                .padding(.vertical, onDesktop ? 7 : 5)
                .modifier(OptionalSmokedGlass(radius: radius, on: onDesktop))
                .background {
                    if !onDesktop {
                        AnswerBubbleBackground(shape: shape)
                    }
                }
                .contentShape(shape)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    if abs(pillHeight - h) > 0.5 { pillHeight = h }
                }
        }
        .buttonStyle(PlatePressStyle()).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// "Join" under an event's reminder. It leaves when the meeting has begun
/// (`MeetingJoin.until`), also from a message already on screen.
struct MeetingJoinButton: View {
    let join: MeetingJoin
    let font: CGFloat
    @State private var over = false

    var body: some View {
        Group {
            if !over, join.open() {
                AnswerLineButton(title: L("meeting.join"), font: font) { join.start() }
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: over)
        .task(id: join) {
            let left = join.until.timeIntervalSinceNow
            guard left > 0 else { return }
            over = false
            try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
            if !Task.isCancelled { over = true }
        }
    }
}

extension MeetingJoin {
    /// Opens the meeting's page with the user's default app for it. False once
    /// it is over, or for a link that is no meeting's.
    @MainActor @discardableResult
    func start() -> Bool {
        guard open(), MeetingLink.meeting(url) != nil else { return false }
        return NSWorkspace.shared.open(url)
    }
}

/// "Not confirmed: …" with Continue and No thanks, where a confirmation got no
/// answer (`UnansweredConfirmations`). It leaves once either is pressed, or
/// when its day is over.
struct UnansweredLines: View {
    /// Under an answer, or under a task's line for all the task left open.
    var turnID: UUID? = nil
    var threadID: UUID? = nil
    let font: CGFloat
    /// Already inside a bubble: the line needs none of its own.
    var bare = false
    @ObservedObject private var store = UnansweredConfirmations.shared

    private var entries: [UnansweredConfirmations.Entry] {
        turnID.map { store.waiting(turn: $0) } ?? threadID.map { store.waiting(thread: $0) } ?? []
    }

    var body: some View {
        ForEach(entries) { entry in
            UnansweredLine(title: entry.title, font: font, bare: bare, busy: store.busy(entry.threadID),
                           onContinue: { act { store.resume(entry.id) } },
                           onDismiss: { act { store.dismiss(entry.id) } })
                .transition(.opacity)
        }
    }

    private func act(_ change: () -> Void) {
        withAnimation(.easeInOut(duration: 0.2)) { change() }
    }
}

struct UnansweredLine: View {
    let title: String
    let font: CGFloat
    var bare = false
    /// A round runs in the thread: nothing may start until it ends.
    var busy = false
    let onContinue: () -> Void
    let onDismiss: () -> Void
    @Environment(\.chatBubbleGlass) private var onDesktop

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if bare {
                line
            } else {
                let radius = onDesktop ? ChatBubbleChrome.glassPillRadius : ChatBubbleChrome.pillRadius
                line
                    .padding(.horizontal, onDesktop ? 14 : 12)
                    .padding(.vertical, onDesktop ? 7 : 5)
                    .modifier(OptionalSmokedGlass(radius: radius, on: onDesktop))
                    .background {
                        if !onDesktop {
                            AnswerBubbleBackground(shape: RoundedRectangle(cornerRadius: radius, style: .continuous))
                        }
                    }
            }
            HStack(spacing: 6) {
                AnswerLineButton(title: L("result.continue"), font: font, action: onContinue)
                    .disabled(busy)
                    .opacity(busy ? 0.5 : 1)
                AnswerLineButton(title: L("unanswered.dismiss"), font: font, action: onDismiss)
            }
        }
    }

    private var line: some View {
        Text(L("unanswered.line", title))
            .sfFont(font)
            .foregroundStyle(Tokens.text2)
            .lineLimit(2)
    }
}

/// "Connection lost; answer may be incomplete." under a cut-off answer: a
/// light red glass chip with its own icon, apart from the answer's bubbles.
/// The line is stored at the end of `Turn.text` (`error.interrupted`), in the
/// language it was written in; `split` takes it off whichever it was.
struct InterruptedNotice: View {
    let text: String
    let font: CGFloat

    private static let suffixes: [String] = [
        Localization.Locale.en, .zhHans, .zhHant, .ja, .ko, .fr, .es,
    ].compactMap { Strings.table(for: $0)["error.interrupted"] }

    static func split(_ text: String) -> (body: String, notice: String?) {
        for suffix in suffixes where text.hasSuffix(suffix) {
            let line = suffix.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "—-")))
            return (String(text.dropLast(suffix.count)), line)
        }
        return (text, nil)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(icon: "wifi.exclamationmark")
                .sfFont(font - 1, weight: .semibold)
                .foregroundStyle(Tokens.danger)
            Text(text)
                .sfFont(font)
                .foregroundStyle(Tokens.text2)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: Tokens.Control.rail)
        .glassCapsule(in: Capsule(style: .continuous), brighter: false, tint: Tokens.danger)
    }
}

/// The trailing "open in Notes/Reminders" pill on a capture row — one control
/// shared by the notch's Recent list and the standalone archive window, so the
/// jump looks and feels identical wherever the row is read. A quiet tinted glass
/// capsule at rest that brightens under the cursor, the same hover language the
/// rows themselves speak, and gives on press like every other glass chip.
struct CaptureJumpButton: View {
    let title: String
    let tint: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                    .sfFont(Tokens.TypeSize.meta)
                Image(icon: "arrow.up.right")
                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
            }
            .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
            .padding(.vertical, 3)
            .padding(.horizontal, 8)
            .glassCapsule(in: Capsule(style: .continuous), brighter: hovering, tint: tint)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

/// A one-shot **rim glow** that pulses whenever a watched value changes — the input
/// field's outer acknowledgement that its *destination* just flipped (Ask → Note →
/// Remind). The destination pill below already cross-fades its word; this brightens
/// the field's own border for a beat so the change registers in peripheral vision
/// too, not only where the eye is reading.
///
/// Mechanics: brighten instantly (no animation) on the change, then ease back to rest —
/// a struck-then-settles curve, the same shape the entry kick uses, so the field reads
/// as having been *tapped* by the switch rather than slowly glowing. Keyed on an
/// `Equatable` trigger so it fires once per real transition; passing the intent
/// *category* (not the full label) keeps a "Remind · Daily" → "Remind · Weekly" suffix
/// edit from pulsing, since the destination itself didn't move.
private struct IntentChangePulse<Trigger: Equatable, S: InsettableShape>: ViewModifier {
    var trigger: Trigger
    var shape: S
    /// The colour of the flash — the NEW destination's tint (read live from the
    /// call site, so the rim strikes in the colour the field just switched TO).
    /// Defaults to the original white for callers without a destination colour.
    var tint: Color = .white
    @State private var glow: Double = 0

    func body(content: Content) -> some View {
        content
            .overlay(
                shape
                    .strokeBorder(tint.opacity(0.55 * glow), lineWidth: 1)
                    .blur(radius: 1.5)
                    .allowsHitTesting(false)
            )
            .onChange(of: trigger) { _, _ in
                // Strike: jump to full on its own (instant) transaction so the brighten
                // is a hit, not a ramp; then release back to rest on a soft ease.
                var instant = Transaction(); instant.disablesAnimations = true
                withTransaction(instant) { glow = 1 }
                withAnimation(.easeOut(duration: 0.45)) { glow = 0 }
            }
    }
}

extension View {
    /// Pulse a soft rim glow on `shape` each time `trigger` changes — see
    /// `IntentChangePulse`. Used on the prompt field to flash its border when the
    /// Ask/Note/Remind destination flips; `tint` colours the flash with the new
    /// destination's hue (defaults to the original white).
    func intentChangePulse<T: Equatable, S: InsettableShape>(
        on trigger: T, shape: S, tint: Color = .white
    ) -> some View {
        modifier(IntentChangePulse(trigger: trigger, shape: shape, tint: tint))
    }
}

extension View {
    /// Wrap the content in a Liquid Glass chip of the given shape — genuine system
    /// glass on macOS 26+, a dark blur fallback below — topped with the same
    /// whisper-thin specular rim the island uses, so it sits in the same material
    /// family. Works for both circular icon chips and capsule text pills.
    ///
    /// `smoked` is for a capsule that floats free over ANOTHER app's window
    /// rather than over one of our own dark slabs: clear glass takes its
    /// character from whatever is behind it, so over a white page it comes back
    /// white and the white glyphs on it vanish. Smoked bakes the island's glass
    /// tint into the material and lays the same black veil the free-floating
    /// composer chrome wears (`CompactComposerGlass`, `DetachedWindowGlass`), so
    /// the pill reads as the island's glass on any backdrop, light or dark.
    @ViewBuilder
    /// `rim` scales the specular border. A chip that only means something once
    /// the pointer is on it (`GlassSegmentCluster`) rests at 0: the glass is
    /// still there, but nothing draws its outline until the hover lights it.
    func glassCapsule<S: InsettableShape>(in shape: S, brighter: Bool, tint: Color? = nil,
                                          smoked: Bool = false,
                                          rim: Double = 1) -> some View {
        modifier(GlassCapsuleModifier(shape: shape, brighter: brighter, tint: tint, smoked: smoked, rim: rim))
    }
}

private struct GlassCapsuleModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let brighter: Bool
    let tint: Color?
    let smoked: Bool
    let rim: Double

    func body(content: Content) -> some View {
        if rim > 0.01 && !smoked {
            content
                .background {
                    LiquidGlassButtonGroup(orientation: .horizontal, hovered: brighter) {
                        Color.clear
                    }
                    .allowsHitTesting(false)
                }
                .overlay {
                    if let tint {
                        shape.fill(tint.opacity(brighter ? 0.24 : 0.14))
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
                .background {
                    if #available(macOS 26.0, *) {
                        shape.fill(.clear)
                            .glassEffect(smoked
                                ? .clear.tint(.black.opacity(GlassMaterial.bakedTint)).interactive()
                                : .clear.interactive(), in: shape)
                    } else {
                        LegacyGlassBackdrop().clipShape(shape)
                    }
                }
                .overlay {
                    if smoked {
                        shape.fill(Color.black.opacity(0.30)).allowsHitTesting(false)
                    }
                }
                .overlay(
                    shape.fill((tint ?? .white)
                        .opacity(tint != nil ? (brighter ? 0.30 : 0.20) : (brighter ? 0.10 : 0.04)))
                        .allowsHitTesting(false)
                )
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                .white.opacity((brighter ? 0.32 : 0.20) * rim),
                                .white.opacity(0.06 * rim),
                            ],
                            startPoint: .top, endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.10 * rim), radius: 1.5, y: 0.5)
        }
    }
}

/// A minimal left-aligned flow layout: lays children left-to-right, wrapping to the
/// next line when the next child would overflow the proposed width. Used for the
/// model-picker chip row, which can carry more chips than fit the panel on one
/// line. Deliberately tiny — no alignment knobs beyond leading — since that's all the
/// chip row needs; reach for a real grid if a second caller wants more.
struct FlowLayout: Layout {
    var hSpacing: CGFloat = 6
    var vSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                // Wrap: bank the finished row's width, drop to the next line.
                widest = max(widest, x - hSpacing)
                x = 0; y += rowHeight + vSpacing; rowHeight = 0
            }
            x += size.width + hSpacing
            rowHeight = max(rowHeight, size.height)
        }
        widest = max(widest, x - hSpacing)
        return CGSize(width: min(widest, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0; y += rowHeight + vSpacing; rowHeight = 0
            }
            view.place(
                at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width + hSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// The app's existing centered dialog layer: one whole-surface scrim and the
/// exact airy Liquid Glass slab used by destructive confirmation. Editors that
/// need the same modal hierarchy reuse this container instead of inventing a
/// popover or another card treatment.
struct ConfirmationDialogOverlay<Content: View>: View {
    var onDismiss: () -> Void
    var outerPadding: CGFloat = 24
    var cornerRadius: CGFloat = Tokens.Radius.modal
    /// Light caught in the slab's rim, in colour (see `ConfirmationDialogGlass`).
    /// Off for the destructive confirmations — a card asking whether to throw work
    /// away should not be the prettiest thing on screen.
    var edgeGlow: Bool = false
    /// Over the top-right card, which has no panel of its own: no scrim (it
    /// would be a grey box over the user's screen) and a denser slab, since
    /// light chat bubbles behind it would show through the glass.
    var floating: Bool = false
    let content: Content
    /// Lighter in the Settings window, where the dim covers the whole window
    /// rather than the notch panel (`SettingsMetrics.scrimOpacity`).
    @Environment(\.settingsMetrics) private var settingsMetrics

    init(onDismiss: @escaping () -> Void,
         outerPadding: CGFloat = 24,
         cornerRadius: CGFloat = Tokens.Radius.modal,
         edgeGlow: Bool = false,
         floating: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.onDismiss = onDismiss
        self.outerPadding = outerPadding
        self.cornerRadius = cornerRadius
        self.edgeGlow = edgeGlow
        self.floating = floating
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(floating ? 0.001 : settingsMetrics.scrimOpacity)
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)
                .exemptsDoubleClickPin()

            LiquidGlassDialog(cornerRadius: cornerRadius) {
                content
            }
            .background {
                Color.clear
                    .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .onTapGesture {}
            }
            .padding(outerPadding)
        }
    }
}

/// The destructive "Clear recent history?" confirmation, rendered as a card
/// **centered over the whole island** rather than a popover anchored to the Clear
/// pill. A dim scrim catches
/// outside taps to cancel; the card itself floats in the middle of the glass.
struct ClearHistoryConfirm: View {
    /// Rows filed in the last 24 hours, and the archive's total. The narrow scope is
    /// only offered when it's a real choice — with nothing recent (0) or nothing
    /// *but* recent (== total), both buttons would do the same thing, so the card
    /// falls back to the plain Cancel / Clear History pair.
    var lastDayCount: Int
    var totalCount: Int
    /// Agent's Recent surface is a hard source scope. Its destructive action is
    /// therefore one explicit Agent-only clear, not the global time-range chooser.
    var agentOnly = false
    var onCancel: () -> Void
    var onConfirm: (NotchModel.HistoryClearScope) -> Void

    private var offersScopeChoice: Bool {
        !agentOnly && lastDayCount > 0 && lastDayCount < totalCount
    }

    var body: some View {
        ConfirmationDialogOverlay(onDismiss: onCancel) {
            VStack(spacing: 14) {
                VStack(spacing: 6) {
                    Text(L(agentOnly ? "clear.agent.title" : "clear.title"))
                        .sfFont(Tokens.TypeSize.reading, weight: .medium)
                        .foregroundStyle(Tokens.text1)
                    Text(L(agentOnly
                           ? "clear.agent.body"
                           : (offersScopeChoice ? "clear.body.scope" : "clear.body")))
                        .sfFont(Tokens.TypeSize.label)
                        .foregroundStyle(Tokens.text3)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if agentOnly {
                    VStack(spacing: 8) {
                        ConfirmDialogButton(title: L("clear.agent.confirm"),
                                            kind: .destructive) { onConfirm(.agent) }
                        ConfirmDialogButton(title: L("clear.cancel"),
                                            kind: .quiet,
                                            action: onCancel)
                    }
                } else if offersScopeChoice {
                    // Two reaches, stacked mild-first: the day window reads as plain
                    // glass, "Everything" as red-tinted glass. Cancel drops out of the
                    // material entirely so three capsules don't read as three peers.
                    VStack(spacing: 8) {
                        ConfirmDialogButton(title: L("clear.scope.lastDay"),
                                            kind: .neutral) { onConfirm(.lastDay) }
                        ConfirmDialogButton(title: L("clear.scope.all"),
                                            kind: .destructive) { onConfirm(.chat) }
                        ConfirmDialogButton(title: L("clear.cancel"),
                                            kind: .quiet,
                                            action: onCancel)
                    }
                } else {
                    HStack(spacing: 10) {
                        ConfirmDialogButton(title: L("clear.cancel"), kind: .neutral, action: onCancel)
                        ConfirmDialogButton(
                            title: L(agentOnly ? "clear.agent.confirm" : "clear.confirm"),
                            kind: .destructive
                        ) { onConfirm(agentOnly ? .agent : .chat) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 280)
        }
    }
}

/// The Force Touch pause chooser: "Turn off Force Touch?" — how long, not
/// whether.
///
/// Wears `ClearHistoryConfirm`'s scope-choice clothes on purpose: it is the same
/// question in the same shape (a centered card, time rungs stacked mild-first,
/// Cancel dropped out of the material), so the two read as one control the app
/// asks twice rather than two inventions.
///
/// Nothing here is destructive — the gesture comes back on its own — so both
/// rungs stay plain glass and no red appears on this card at all. Turning Force
/// Touch off for good lives on its Settings slider, not here.
struct ForceTouchDisableConfirm: View {
    var onCancel: () -> Void
    var onConfirm: (NotchModel.ForceTouchDisable) -> Void

    var body: some View {
        ConfirmationDialogOverlay(onDismiss: onCancel) {
            VStack(spacing: 14) {
                // Title only. The two rungs under it already say what the card
                // does, and a paragraph explaining what stays working was answering
                // a question nobody asks of a timer.
                Text(L("disable.title"))
                    .sfFont(Tokens.TypeSize.reading, weight: .medium)
                    .foregroundStyle(Tokens.text1)

                VStack(spacing: 8) {
                    ConfirmDialogButton(title: L("disable.scope.hour"),
                                        kind: .neutral) { onConfirm(.oneHour) }
                    ConfirmDialogButton(title: L("disable.scope.halfDay"),
                                        kind: .neutral) { onConfirm(.twelveHours) }
                    ConfirmDialogButton(title: L("clear.cancel"),
                                        kind: .quiet,
                                        action: onCancel)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 280)
        }
    }
}

/// The link pre-check's second confirmation: Jev flagged the address of a
/// clicked link (`LinkGate`), so the app asks before handing it to the browser.
///
/// Same card as `ClearHistoryConfirm`'s two-button form, with the sides swapped:
/// Cancel takes the trailing slot, where that card puts its main action, and
/// the action that carries the risk sits on the leading side in red.
struct LinkWarningConfirm: View {
    /// The host of the flagged link, shown in the body.
    var host: String
    /// Shown over the top-right card (see `ConfirmationDialogOverlay.floating`).
    var floating: Bool = false
    var onCancel: () -> Void
    var onConfirm: () -> Void

    var body: some View {
        ConfirmationDialogOverlay(onDismiss: onCancel, floating: floating) {
            VStack(spacing: 14) {
                VStack(spacing: 6) {
                    Text(L("linkCheck.warn.title"))
                        .sfFont(Tokens.TypeSize.reading, weight: .medium)
                        .foregroundStyle(Tokens.text1)
                    Text(L("linkCheck.warn.body", host))
                        .sfFont(Tokens.TypeSize.label)
                        .foregroundStyle(Tokens.text3)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    ConfirmDialogButton(title: L("linkCheck.warn.open"),
                                        kind: .destructive,
                                        action: onConfirm)
                    ConfirmDialogButton(title: L("clear.cancel"), kind: .neutral, action: onCancel)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 280)
        }
    }
}

/// "Disconnect OpenRouter?" — asked in Settings before a signed-in account is
/// disconnected. Same card as `ClearHistoryConfirm`'s two-button form.
struct AccountDisconnectConfirm: View {
    /// The account's display name, shown in the title.
    var account: String
    var onCancel: () -> Void
    var onConfirm: () -> Void

    var body: some View {
        ConfirmationDialogOverlay(onDismiss: onCancel) {
            SettingsAlertDialog(
                title: L("model.disconnect.confirm.title", account),
                description: L("model.disconnect.confirm.body"),
                confirmTitle: L("model.disconnect"),
                cancelTitle: L("clear.cancel"),
                destructive: true,
                onCancel: onCancel,
                onConfirm: onConfirm
            )
        }
    }
}

/// The Force Click gate: macOS's own "Look up & data detectors" is bound to the
/// same press, so arming Notchi's gesture while that is on would put two panels
/// on one click. Shown *instead of* applying the setting — the rung the user
/// picked is held until they come back, which is why the dialog is a hand-off to
/// System Settings rather than a warning to wave away.
///
/// One button, on purpose: there is no "arm it anyway". Two panels on one press
/// is broken, not a trade-off, so the only way forward is the System Settings
/// hand-off (the scrim still dismisses, leaving the rung unarmed).
///
/// Wears the `ClearHistoryConfirm` clothes (scrim, Liquid Glass slab, the same
/// `ConfirmDialogButton` pair) because it is the same object: a card centered
/// over the island that owns the panel until it's answered.
struct ForceClickLookupDialog: View {
    /// Opens System Settings → Trackpad. The dialog stays up behind it: the
    /// preference is re-read when Notchi comes back, and the held rung applies
    /// itself the moment it reads Off.
    var onOpenSettings: () -> Void
    var onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .contentShape(Rectangle())
                .onTapGesture(perform: onCancel)
                .exemptsDoubleClickPin()

            VStack(spacing: 12) {
                VStack(spacing: 6) {
                    Text(L("forceClick.lookup.title"))
                        .sfFont(Tokens.TypeSize.reading, weight: .medium)
                        .foregroundStyle(Tokens.text1)
                    Text(L("forceClick.lookup.body"))
                        .sfFont(Tokens.TypeSize.label)
                        .foregroundStyle(Tokens.text3)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Which row, on which page — the sentence above names it, the
                // picture points at it.
                Image("TrackpadLookupHint")
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle.control)
                    .overlay(
                        RoundedRectangle.control
                            .strokeBorder(Tokens.hairline, lineWidth: 0.75)
                    )
                    .accessibilityHidden(true)

                ConfirmDialogButton(title: L("forceClick.lookup.open"),
                                    kind: .neutral,
                                    action: onOpenSettings)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: 320)
            .background {
                // Same glass recipe as `ClearHistoryConfirm` — see the note there.
                let shape = RoundedRectangle.modal
                ZStack {
                    shape.fill(.clear)
                        .nativeGlass(in: shape)
                        .overlay(shape.fill(GlassMaterial.smoke(0.16)))
                    shape
                        .fill(LinearGradient(colors: [.white.opacity(0.12), .clear],
                                             startPoint: .top, endPoint: .center))
                        .blendMode(.plusLighter)
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.08)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75)
                }
                .compositingGroup()
                .shadow(color: .black.opacity(0.40), radius: 22, y: 12)
                .contentShape(RoundedRectangle.modal)
                .onTapGesture {}
            }
            .padding(12)
        }
    }
}

/// A full-width Liquid Glass button for the confirmation card — the app's own
/// `glassCapsule` material (genuine `.glassEffect` on macOS 26+, blur fallback
/// below), washed white for a neutral action and red for the destructive one. The
/// `quiet` kind carries no material at all: it's the Cancel that sits *below*
/// stacked choices, where a third capsule would read as a third option. Brightens on
/// hover and gives under the press, like every other glass control in the panel.
struct ConfirmDialogButton: View {
    var title: String
    var kind: Kind
    var font: CGFloat = Tokens.TypeSize.form
    var action: () -> Void

    enum Kind { case neutral, destructive, quiet }

    @State private var hovering = false

    private var label: Color {
        switch kind {
        case .destructive: Tokens.danger
        case .neutral: Tokens.text1
        case .quiet: hovering ? Tokens.text1 : Tokens.text3
        }
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .sfFont(font)
                .foregroundStyle(label)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .glassButtonSkin(kind: kind, hovering: hovering)
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(ConfirmDialogPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
    }
}

private extension View {
    /// The capsule's material, split out so the `quiet` kind can opt out of glass
    /// entirely (a bare hover wash) while the other two share `glassCapsule`.
    @ViewBuilder
    func glassButtonSkin(kind: ConfirmDialogButton.Kind, hovering: Bool) -> some View {
        switch kind {
        case .quiet:
            self.background(Capsule(style: .continuous).fill(Tokens.ink.opacity(hovering ? 0.08 : 0)))
        case .neutral:
            self.glassCapsule(in: Capsule(style: .continuous), brighter: hovering)
        case .destructive:
            self.glassCapsule(in: Capsule(style: .continuous), brighter: hovering, tint: Tokens.danger)
        }
    }
}

/// Liquid Glass gives under a press: the glass-chip squash, the same as
/// `GlassPressStyle`. The material's own interactive highlight
/// (`.glassEffect(.clear.interactive())` inside `glassCapsule`) does the rest.
private struct ConfirmDialogPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .scaleEffect(configuration.isPressed ? Tokens.chipPressScale : 1)
            .animation(Tokens.chipPressSpring, value: configuration.isPressed)
    }
}

/// The pending indicator used while the AI works before any text arrives:
/// three dots that brighten one after the other.
struct ThinkingDots: View {
    var minHeight: CGFloat = 22

    var body: some View {
        TypingDots(dot: 7, gap: 3)
            .frame(minHeight: minHeight)
    }
}

/// The three dots beside an answer's wait line, in the line's gutter.
struct WaitDots: View {
    static let width: CGFloat = 25
    static let height: CGFloat = 20

    var body: some View {
        TypingDots(dot: 6.5, gap: 2.5)
            .frame(width: Self.width, height: Self.height)
    }
}

/// Three dots that brighten, grow and rise one after the other, a slow wave.
/// Core Animation runs them, so they cost the main thread nothing while an answer streams.
struct TypingDots: View {
    let dot: CGFloat
    let gap: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.surfaceAsleep) private var surfaceAsleep

    var body: some View {
        TypingDotsLayers(dot: dot, gap: gap, still: reduceMotion || surfaceAsleep, dark: colorScheme == .dark)
            .frame(width: dot * 3 + gap * 2, height: dot)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct TypingDotsLayers: NSViewRepresentable {
    let dot: CGFloat
    let gap: CGFloat
    let still: Bool
    let dark: Bool

    func makeNSView(context: Context) -> DotsView { DotsView() }
    func updateNSView(_ view: DotsView, context: Context) {
        view.show(dot: dot, gap: gap, still: still, dark: dark)
    }
    static func dismantleNSView(_ view: DotsView, coordinator: ()) { view.stopObserving() }

    final class DotsView: NSView {
        /// One dot's rise and fall.
        private static let period: CFTimeInterval = 2
        /// How far each dot runs behind the one before it.
        private static let lag: CFTimeInterval = 0.28
        private static let low: Float = 0.32
        private let dots = (0..<3).map { _ in CALayer() }
        private var still = false
        private var occlusionObserver: NSObjectProtocol?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            dots.forEach { layer?.addSublayer($0) }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func stopObserving() {
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            dots.forEach { $0.removeAllAnimations() }
        }

        func show(dot: CGFloat, gap: CGFloat, still: Bool, dark: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (NSAppearance(named: dark ? .darkAqua : .aqua) ?? effectiveAppearance).performAsCurrentDrawingAppearance {
                let ink = NSColor(Tokens.text2).cgColor
                for (i, layer) in dots.enumerated() {
                    layer.frame = CGRect(x: CGFloat(i) * (dot + gap), y: 0, width: dot, height: dot)
                    layer.cornerRadius = dot / 2
                    layer.backgroundColor = ink
                }
            }
            CATransaction.commit()
            self.still = still
            play()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            if let window {
                occlusionObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.play() }
                }
            }
            play()
        }

        private var canAnimate: Bool {
            guard !still, let window else { return false }
            #if DEBUG
            if window.screen == nil { return true }
            #endif
            return window.isVisible && window.occlusionState.contains(.visible)
        }

        private func play() {
            guard canAnimate else {
                dots.forEach { $0.removeAllAnimations(); $0.opacity = still ? 0.7 : Self.low }
                return
            }
            // On one clock, so dots that replace others carry on in step.
            let now = CACurrentMediaTime()
            let start = now - now.truncatingRemainder(dividingBy: Self.period) - Self.period
            for (i, layer) in dots.enumerated() where layer.animation(forKey: "typing") == nil {
                layer.opacity = Self.low
                func swing(_ keyPath: String, _ from: Any, _ to: Any) -> CABasicAnimation {
                    let a = CABasicAnimation(keyPath: keyPath)
                    a.fromValue = from
                    a.toValue = to
                    a.duration = Self.period / 2
                    a.autoreverses = true
                    a.repeatCount = .infinity
                    a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    return a
                }
                let a = CAAnimationGroup()
                a.animations = [swing("opacity", Self.low, 0.95),
                                swing("transform.scale", 0.88, 1),
                                swing("transform.translation.y", 0, 1.5)]
                a.duration = Self.period
                a.beginTime = start + Double(i) * Self.lag
                a.repeatCount = .infinity
                a.isRemovedOnCompletion = false
                layer.add(a, forKey: "typing")
            }
        }
    }
}

/// Notchi's eyes (`NotchiMark`) in the mood for what a round is doing. An
/// answer's own wait line has `WaitDots` instead.
///
/// Which mood shows is SEMANTIC, decided where the activity originates (the
/// agent harness knows which tool it just launched — see
/// `AgentHarness.orbState(for:)`), never sniffed back out of a localized
/// status string:
///   • no tool activity (mood word / bare wait)      → `.composing`
///   • a first search round, or reading a page       → `.searching`
///   • a repeat search round ("digging deeper")      → `.solving`
///   • any other tool running                        → `.working`
///   • a pinned translation task                     → `.connecting`
/// A state change springs the eyes from one pose to the next. Under Reduce
/// Motion each mood holds its pose without the loop.
struct ThinkingOrb: View {
    var state: OrbState = .composing
    /// The square the mark is centred in; the eyes are 0.4 of its height.
    var size: CGFloat = 20

    var body: some View {
        NotchiMark(mood: NotchiMark.Mood(state), eyeHeight: size * 0.4)
            .frame(width: size, height: size)
    }
}

extension View {
    /// Center a fixed-size glyph (the orb) on the OPTICAL middle of the text it
    /// sits beside, rather than on its line box.
    ///
    /// `HStack`'s default `.center` aligns the two *boxes*, and a text box is
    /// not centered on its own glyphs: the line box grows to whatever font
    /// actually renders the run, and a mixed Latin/CJK line falls back to
    /// PingFang, whose ascent/descent are both far taller than the glyphs
    /// themselves. The orb then floats visibly above the words it belongs to.
    ///
    /// Anchoring to the baseline instead makes the pairing metric-independent:
    /// the orb's centre lands 0.36em above the baseline — the midpoint of SF's
    /// cap height (0.72em) and, within a third of a point, of the CJK ideographic
    /// square (−0.12em…0.88em). So Latin, Chinese, and a line mixing both all
    /// read centred against the same orb.
    func centeredOnTextGlyphs(fontSize: CGFloat) -> some View {
        alignmentGuide(.firstTextBaseline) { d in d.height / 2 + fontSize * 0.36 }
    }
}

/// What the wait line says the round is doing. The mapping from Notch's
/// wait-line semantics to these lives with the producers (harness / model),
/// not the views; `NotchiMark.Mood(_:)` turns each into the mark's mood.
enum OrbState: Hashable {
    /// Thinking with no tool running. The default.
    case composing
    /// A first search round, or reading a page.
    case searching
    /// A second-or-later search round, where the wait line reads "digging
    /// deeper" rather than a fresh search.
    case solving
    /// A non-search tool doing work.
    case working
    /// The translation flow, connecting one language to another.
    case connecting
}

/// A single status-line slot that dissolves whenever its `text` changes, so a
/// rotating mood word ("Glowing" → "Drifting") or a status change ("Searching the
/// web…" → "Reading the results…") melts from one into the next rather than
/// hard-cutting. Two things make the seam read soft instead of stiff:
///
/// 1. **True overlap.** The outgoing and incoming words are two live layers in the
///    same leading slot, animated in opposite directions at once — the slot always
///    has a word in it.
/// 2. **Blur + drift.** A plain opacity crossover double-exposes the two words at
///    the midpoint — both at half strength, glyph shapes fighting. So each layer
///    also blurs slightly and drifts a few points vertically (out: up and away;
///    in: settling up from below). The blur melts the overlap into one soft mass,
///    and the shared upward direction makes it read as one word giving way to the
///    next — the "blur replace" feel — instead of two ghosts stacked.
///
/// The word also carries the wait-line shimmer (`WaitShimmer`): a slow highlight
/// sweeping the glyphs that marks "the AI is working on this right now". Both the
/// dissolve and the shimmer collapse to a plain opacity swap / static text under
/// Reduce Motion.
struct CrossfadeText: View {
    let text: String
    var font: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text2
    /// The sweep is a live-work cue. Settled labels that reuse this component
    /// keep the text transition but must not continue advertising activity.
    var shimmers: Bool = true
    /// Centred lines that wrap (the passport's thanks); otherwise one leading line.
    var centered: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The word currently lit; swapping it drives the transition below.
    @State private var shown: String

    init(text: String,
         font: CGFloat = Tokens.TypeSize.reading,
         color: Color = Tokens.text2,
         shimmers: Bool = true,
         centered: Bool = false) {
        self.text = text
        self.font = font
        self.color = color
        self.shimmers = shimmers
        self.centered = centered
        _shown = State(initialValue: text)
    }

    /// One dissolve. 0.45s reads as a calm melt, not a blink, and completes well
    /// inside the caller's rotation dwell (4s mood words, 1.2s host walk).
    private static let fade: Double = 0.45

    /// The out leg is a touch quicker than the in leg, so the incoming word owns
    /// the second half of the window instead of meeting the outgoing one at a
    /// muddy 50/50 midpoint.
    private var removal: AnyTransition {
        .modifier(
            active: DissolvePhase(opacity: 0, blur: 2.5, y: -3),
            identity: DissolvePhase(opacity: 1, blur: 0, y: 0)
        )
        .animation(.easeIn(duration: Self.fade * 0.7))
    }

    private var insertion: AnyTransition {
        .modifier(
            active: DissolvePhase(opacity: 0, blur: 2, y: 4),
            identity: DissolvePhase(opacity: 1, blur: 0, y: 0)
        )
        .animation(.easeOut(duration: Self.fade))
    }

    var body: some View {
        ZStack(alignment: centered ? .center : .leading) {
            Text(shown)
                .sfFont(font, weight: .regular)
                .foregroundStyle(color)
                .multilineTextAlignment(centered ? .center : .leading)
                .fixedSize(horizontal: false, vertical: centered)
                .waitShimmer(active: shimmers && !reduceMotion)
                .id(shown)
                .transition(reduceMotion
                    ? .opacity
                    : .asymmetric(insertion: insertion, removal: removal))
        }
        .onChange(of: text) { _, newValue in
            guard newValue != shown else { return }
            withAnimation(.easeInOut(duration: Self.fade)) {
                shown = newValue
            }
        }
    }
}

/// One frozen pose of the dissolve — the transition interpolates between the
/// `active` (fully out / not yet in) and `identity` (at rest) poses.
struct DissolvePhase: ViewModifier {
    var opacity: Double
    var blur: CGFloat
    var y: CGFloat
    func body(content: Content) -> some View {
        content
            .opacity(opacity)
            .blur(radius: blur)
            .offset(y: y)
    }
}

/// The slow light that crosses the wait line while the AI works. The words rest
/// a little faded, and a wide band with soft edges brings them to their full
/// ink as it passes. It only changes how strongly the text's own colour shows,
/// so it looks the same on light and dark glass and never whites out a letter.
/// The band starts and ends fully off the text, so the loop restart is
/// invisible. Static under Reduce Motion.
///
/// Core Animation moves the band: the words are drawn once, under a mask layer
/// it slides. As a SwiftUI animation the sweep redrew the words on the main
/// thread at every frame. The copy in the page only keeps the words' place.
struct WaitShimmer<Words: View>: View {
    let words: Words
    var active: Bool = true

    @Environment(\.self) private var environment
    /// Floating cards stay mounted inside `NotchPanel` (which stays visible on
    /// screen for the resting notch), so also pause while `surfaceAsleep`.
    @Environment(\.surfaceAsleep) private var surfaceAsleep

    var body: some View {
        if active {
            words
                .hidden()
                .overlay {
                    // Room for what a glyph draws past its line box. Half a
                    // point less on the right, so a width rounded down to a
                    // whole pixel never cuts the last letter.
                    ShimmerLayers(words: words
                        .padding([.vertical, .leading], ShimmerView.bleed)
                        .padding(.trailing, ShimmerView.bleed - 0.5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .environment(\.self, environment),
                                  still: surfaceAsleep)
                        .padding(-ShimmerView.bleed)
                        .allowsHitTesting(false)
                }
        } else {
            words
        }
    }
}

extension View {
    func waitShimmer(active: Bool = true) -> some View { WaitShimmer(words: self, active: active) }
}

private struct ShimmerLayers<Words: View>: NSViewRepresentable {
    let words: Words
    let still: Bool

    func makeNSView(context: Context) -> ShimmerView {
        let host = NSHostingView(rootView: words)
        host.sizingOptions = []
        host.safeAreaRegions = []
        return ShimmerView(host: host)
    }

    func updateNSView(_ view: ShimmerView, context: Context) {
        (view.host as? NSHostingView<Words>)?.rootView = words
        view.still = still
    }

    static func dismantleNSView(_ view: ShimmerView, coordinator: ()) { view.stop() }
}

private final class ShimmerView: NSView {
    static let bleed: CGFloat = 4
    /// How strongly the words show away from the band.
    private static let rest: Double = 0.55
    /// The band's width, as a share of the text's.
    private static let band: CGFloat = 0.8
    private static let period: CFTimeInterval = 4.8

    let host: NSView
    var still = false { didSet { if still != oldValue { play() } } }
    /// The resting strength everywhere, with the band in its middle. Wide
    /// enough to cover the words wherever the band is.
    private let light = CAGradientLayer()
    private var observer: NSObjectProtocol?

    init(host: NSView) {
        self.host = host
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(host)
        // A raised cosine: no corner at the band's middle or at its edges.
        light.colors = (0...12).map { i in
            let lift = (1 - cos(2 * .pi * Double(i) / 12)) / 2
            return CGColor(gray: 0, alpha: Self.rest + (1 - Self.rest) * lift)
        }
        light.startPoint = CGPoint(x: 0, y: 0.5)
        light.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.mask = light
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        host.frame = bounds
        guard bounds.width > 0, light.bounds.size != CGSize(width: span * 2 + band, height: bounds.height) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        light.bounds = CGRect(x: 0, y: 0, width: span * 2 + band, height: bounds.height)
        light.position = CGPoint(x: -band / 2, y: bounds.midY)
        light.locations = (0...12).map { NSNumber(value: Double((span + band * CGFloat($0) / 12) / (span * 2 + band))) }
        CATransaction.commit()
        light.removeAllAnimations()
        play()
    }

    private var band: CGFloat { max(bounds.width * Self.band, 60) }
    /// From the band's edge to the layer's: the text's width and the band's.
    private var span: CGFloat { bounds.width + band }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = window.map { window in
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.play() }
            }
        }
        play()
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        light.removeAllAnimations()
    }

    private var moves: Bool {
        guard !still, bounds.width > 0, let window else { return false }
        #if DEBUG
        // The off-screen pictures' windows.
        if window.screen == nil { return true }
        #endif
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    private func play() {
        guard moves else { light.removeAllAnimations(); return }
        guard light.animation(forKey: "sweep") == nil else { return }
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -band / 2
        sweep.toValue = bounds.width + band / 2
        sweep.duration = Self.period
        sweep.repeatCount = .infinity
        sweep.isRemovedOnCompletion = false
        // The band moves about a point a frame at this rate.
        sweep.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 30)
        light.add(sweep, forKey: "sweep")
    }
}

/// The quiet elapsed-time suffix at the end of the wait line — proof that a long
/// agent round is alive, not hung. Appears only once the wait has crossed
/// `threshold` (quick answers never see a timer), then ticks once a second in a
/// smaller, fainter cut than the wait word so it reads as a footnote, not a
/// stopwatch. The ChatGPT / Claude Code elapsed-time convention, reduced to its
/// minimum.
struct WaitElapsedSuffix: View {
    /// When the round started thinking; nil hides the suffix entirely.
    let since: Date?
    var font: CGFloat = Tokens.TypeSize.reading
    /// A FINISHED duration. Non-nil stops the clock: the value is printed as-is
    /// and never advances again. The process anchor above a written answer passes
    /// this — the wait it measures is over, and a stopwatch still running beside
    /// a finished result reads as though the round were somehow still going.
    var stopped: TimeInterval? = nil
    /// Space before the label, present only while the label is.
    var leadingGap: CGFloat = 0

    /// How long the wait must run before the timer surfaces.
    private static let threshold: TimeInterval = 6

    private static func formatted(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    private func label(_ seconds: Int) -> some View {
        Text(Self.formatted(seconds))
            .sfFont(font - 2)
            .monospacedDigit()
            .foregroundStyle(Tokens.text4)
            .padding(.leading, leadingGap)
            .transition(.opacity)
    }

    var body: some View { EmptyView() }
}

/// Sleeps once until `progressAnchor + threshold` instead of polling at 1 Hz
/// with a `TimelineView`, keeping SwiftUI body evaluations at zero during waits.
private struct WaitRowStallAware<Content: View>: View {
    let progressAnchor: Date
    let threshold: TimeInterval
    let line: String
    let activity: String?
    let onStop: () -> Void
    @ViewBuilder let content: (String, (() -> Void)?) -> Content

    @State private var stalled = false

    private var isStalled: Bool {
        stalled || Date().timeIntervalSince(progressAnchor) >= threshold
    }

    var body: some View {
        let nowStalled = isStalled
        let shownLine = (nowStalled && (activity == nil || line == L("agent.activity.thinking")))
            ? L("agent.activity.stillThinking") : line
        content(shownLine, nowStalled ? onStop : nil)
            .task(id: progressAnchor) {
                let remaining = threshold - Date().timeIntervalSince(progressAnchor)
                if remaining <= 0 {
                    stalled = true
                    return
                }
                stalled = false
                try? await Task.sleep(for: .seconds(remaining))
                if !Task.isCancelled {
                    stalled = true
                }
            }
    }
}

/// Quiet inline "Stop" escape hatch shown at the tail of a wait row only after
/// >60s without forward progress (and never during an intentional `wait_job`).
private struct StalledStopLink: View {
    let font: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(L("result.stopShort"))
                .sfFont(font, weight: .medium)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .accessibilityLabel(L("result.stop"))
    }
}

/// One address in the reading list: the page's host, opening the page itself on
/// click, with the chevron only under the cursor. Deliberately NOT a status line
/// — the header row above the list already says what is happening, so repeating
/// "Reading " on every row would be noise.
///
/// Typography: quiet by default, one shade up on hover, never a highlighted
/// "current" row.
private struct ReadingSourceRow: View {
    let source: WebSource
    var font: CGFloat
    @State private var hovering = false

    var body: some View {
        Button {
            if let url = URL(string: source.url) { LinkGate.shared.open(url) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(source.host)
                    .sfFont(font)
                    .foregroundStyle(hovering ? Tokens.text2 : Tokens.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(icon: "chevron.right")
                    .sfFont(font - 4, weight: .semibold)
                    .foregroundStyle(Tokens.text4)
                    .opacity(hovering ? 1 : 0)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
    }
}

/// Every page a round pulled in, all of them listed — never walked or truncated.
/// The list holds a FIXED viewport (`visibleRows` rows) and
/// scrolls its overflow inside it, so a seven-source round shows the same height
/// as a two-source one and can never push the composer down the panel.
///
/// The shell uses explicit height math (a
/// `ScrollView` has no intrinsic size to cap), `.basedOnSize` bounce so a short
/// list doesn't rubber-band, and the shared `scrollEdgeFade` taper instead of a
/// hard cut at both overflow edges.
private struct ReadingSourceList: View {
    let sources: [WebSource]
    var font: CGFloat
    /// Follow the newest address as a LIVE round appends more (a second search
    /// round). Only meaningful while the list is the wait block; the collapsed
    /// anchor's copy opens at the top, where the first result is.
    var sticksToBottom: Bool = false

    private static let visibleRows = 4
    private static let rowSpacing: CGFloat = 2
    private static let fade: CGFloat = 12
    private static let space = "reading-list"

    /// How far the rows have scrolled, and how far their end sits past the
    /// viewport's bottom edge. Each edge fades only while rows are actually
    /// hidden behind it, so the first row is not dimmed at rest.
    @State private var scrolledFromTop: CGFloat = 0
    @State private var hiddenBelow: CGFloat = 0

    private var rowHeight: CGFloat { PromptField.lineHeight(for: font) }

    /// The viewport this list will occupy. Public so a collapsing container can
    /// animate against a concrete number — a height of `nil` (let it size itself)
    /// has nothing to interpolate, so the anchor's list would snap open and shut
    /// while only its opacity crossfaded.
    static func viewportHeight(count: Int, font: CGFloat) -> CGFloat {
        let row = PromptField.lineHeight(for: font)
        let shown = CGFloat(min(count, visibleRows))
        return shown * row + max(0, shown - 1) * rowSpacing
    }

    var body: some View {
        let height = Self.viewportHeight(count: sources.count, font: font)
        ScrollViewReader { proxy in
            NotchScrollView(
                .vertical,
                fade: .custom(start: scrolledFromTop > 0.5, end: hiddenBelow > 0.5, fade: Self.fade)
            ) {
                // No trailing anchor view: one added 3pt past the last row, so a
                // list of four or fewer could still be dragged by that much.
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(sources) { source in
                        ReadingSourceRow(source: source, font: font)
                            .frame(height: rowHeight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { geo in
                    let frame = geo.frame(in: .named(Self.space))
                    Color.clear
                        .onAppear { track(frame, viewport: height) }
                        .onChange(of: frame) { _, f in track(f, viewport: height) }
                })
            }
            .coordinateSpace(name: Self.space)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: height)
            // Only fires on growth AFTER the first layout, which is exactly the
            // case worth chasing: a later round adding addresses. A batch that is
            // already complete when the list appears opens at its first result.
            .onChange(of: sources.count) { _, _ in
                guard sticksToBottom, let last = sources.last else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private func track(_ frame: CGRect, viewport: CGFloat) {
        let top = max(0, -frame.minY)
        let below = max(0, frame.maxY - viewport)
        if top != scrolledFromTop { scrolledFromTop = top }
        if below != hiddenBelow { hiddenBelow = below }
    }
}

/// The whole life of an assistant turn — the pre-stream wait, the answer
/// streaming in, and the settled answer — in ONE view, so nothing structural
/// swaps underneath the answer when the stream ends.
///
/// Why one view: swapping a streaming renderer for a plain `MarkdownBlocks` at
/// settle rebuilds the subtree from a new identity, and the sub-pixel difference
/// between the two layouts hard-cuts the answer ~2pt up-left at completion
/// (the "突然跳掉位移"). Here the answer is ALWAYS the same
/// `MarkdownBlocks` — streaming just keeps feeding it more `text` and it reflows
/// in place; settling only flips `textSelection` on the unchanged tree, which
/// causes no rebuild and no jump.
///
/// The wait state (mood word / tool-activity line) rides as an `.overlay`, never
/// a layout sibling: it fades out as the first real text lands and fades back in
/// between agent rounds, but because it's an overlay it has zero footprint on the
/// answer's own layout — so it can never push the answer around. The overlay also
/// keeps a layer mounted across every fade, so there's no frame where the slot is
/// momentarily empty (the "空白帧" between questions).
/// A background-task link attached to the bottom of its assistant bubble
/// (used in Menu Bar Chat so the link sits inside the glass bubble rather
/// than floating over the desktop).
struct AttachedTaskLink: Equatable, Identifiable {
    let id: UUID
    let target: UUID
    let title: String
}

struct AssistantTurnView: View {
    @Environment(\.cardWidthFraction) private var cardWidthFraction
    let text: String
    /// Still in flight. Gates the wait overlay until real answer text lands.
    var streaming: Bool = false
    /// The live tool-activity line ("Searching the web…") when a tool is running,
    /// else nil — takes the wait slot over the mood word while present.
    var activity: String? = nil
    /// The thinking orb's semantic mode for the wait line — rides the same
    /// harness signal as `activity` (see `NotchModel.thinkingOrbState`), so the
    /// orb and the words always agree. Defaults to the calm thinking ribbon.
    var orbState: OrbState = .composing
    /// The present-progressive mood word for the pre-stream wait (e.g. "Gazing…").
    var thinkingWord: String = ""
    /// When this round started thinking — drives the quiet elapsed-time suffix on
    /// the wait line (only surfaces past its threshold; see `WaitElapsedSuffix`).
    var thinkingSince: Date? = nil
    var sources: [WebSource] = []
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1
    /// This turn is an agent run's report (reopened agent session). Its footer drops
    /// the "Copy as plain text" action — an agent report is copied as Markdown only.
    var isAgent: Bool = false
    /// When this agent report's run finished — the reopened record's own timestamp.
    /// Non-nil only on a settled agent report turn; shown as a quiet completion
    /// stamp in the right-click menu. `nil` (no stamp) for ordinary chat answers.
    var completedAt: Date? = nil
    /// Keep the model info and agent completion stamp in the right-click menu.
    /// The main panel's agent report moves those two pieces into the command chip
    /// beside its follow-up composer; detached threads keep the original metadata.
    var showsFooterMetadata: Bool = true
    var onInAppCopy: (() -> Void)? = nil
    /// Quote this answer in the next follow-up. Nil leaves Reply off the menu.
    var onReply: (() -> Void)? = nil
    /// Quote a piece of this answer (a link card) in the next follow-up.
    var onQuote: ((String) -> Void)? = nil
    /// Remove this answer from the thread. Nil leaves Delete off the menu.
    var onDelete: (() -> Void)? = nil
    /// Emoji the user put on this answer (`Turn.userReactions`), drawn as chips
    /// under the bubble each was put on.
    var userReactions: [NotchModel.Turn.UserReaction] = []
    /// Emoji the model put on this answer's bubbles (`Turn.modelReactions`),
    /// merged into the same chips.
    var modelReactions: [NotchModel.Turn.UserReaction] = []
    /// Optional quoted reference shown at the top of the answer card (e.g. the
    /// reacted message/excerpt a reaction-triggered reply is responding to).
    var replyQuote: String? = nil
    /// Adds or removes one reaction on one bubble. Nil leaves the menu's emoji
    /// row off and the chips inert.
    var onToggleReaction: ReactionToggle? = nil
    /// The model this answer was regenerated with, when it wasn't the default
    /// (XII-135) — shown as a small caption so the answer says which model made it.
    var regenModel: String? = nil
    /// The concrete model the provider actually ran, echoed back in the stream —
    /// the real reply behind the `openrouter/free` auto-router. When present it
    /// takes precedence over `regenModel` in the menu caption, shown as a bare
    /// model name (vendor prefix and `:free` suffix stripped).
    var answerModel: String? = nil
    /// An agent turn's work trail. Drawn at the top of the answer card.
    var agentTrail: [AgentLogEntry] = []
    /// A clarifying question the model posed via the `ask_user` tool, still
    /// waiting on the user — renders as an option card under the (possibly still
    /// empty) answer. Non-nil only while this turn streams.
    var pendingQuestion: NotchModel.PendingUserQuestion? = nil
    /// The user tapped an option on the question card: (question id, option text).
    var onChooseOption: ((UUID, String) -> Void)? = nil
    /// Pastes this answer over the selection its question was asked about.
    /// `nil` when there is none to go back to.
    var onReplaceOriginal: (() -> Void)? = nil
    /// Carries on a cut-off answer (`NotchModel.continueAnswer`). `nil` unless
    /// this is the last answer and it was interrupted.
    var onContinue: (() -> Void)? = nil
    /// The meeting an event's reminder can open (`Turn.join`).
    var join: MeetingJoin? = nil
    /// The user's words this answer replies to. An address they wrote may come
    /// back as a link card, like a page the search found (`LinkCardSplitter`).
    var question: String = ""
    /// Pages the answer handed over that were found open (`Turn.sharedLinks`),
    /// drawn as cards like a page the search found.
    var sharedLinks: [String] = []
    /// Pages the answers just above already carded (`recentCards(before:)`).
    /// They get no second card here.
    var recentCards: Set<String> = []
    /// Notes and reminders this answer filed (`Turn.captures`), drawn as a
    /// line above it like "Searched the web".
    var captures: [NotchModel.Turn.Capture] = []
    /// This answer ran something on the cloud machine (`Turn.usedCloudMachine`).
    var usedCloudMachine: Bool = false
    /// Folders on this Mac this answer worked in (`Turn.folders`).
    var folders: [String] = []
    /// The sub-thread this main-thread report came from, drawn in `processTag`
    /// face above the answer. Clicking opens it.
    var subThreadTitle: String? = nil
    var onOpenSubThread: (() -> Void)? = nil
    /// Opens a filed note or reminder in its app. `nil` draws the line as text.
    var onOpenCapture: ((NotchModel.Turn.Capture) -> Void)? = nil
    /// The "Undo" beside an "Updated memory" line.
    var onUndoCapture: ((NotchModel.Turn.Capture) -> Void)? = nil
    /// Clicking the ✉️ process chip on the Notchi email intro message opens Settings → Chat → Email.
    var mailSetupAction: (() -> Void)? = nil
    /// The turn this is, so the bubbles after the first land at a person's
    /// pace (`BubblePacer`). `nil` shows them all at once.
    var turnID: UUID? = nil
    /// When this answer settled (or its round was asked, for older turns).
    /// Shown quietly to the bottom-right of the bubble on hover.
    var sentAt: Date? = nil
    /// The compact pointer-side card: the answer is plain text on the card's own
    /// surface, with no bubble fill, border or padding of its own, running the
    /// card's full column — the same treatment its question already gets
    /// (`UserQuestionBubble.flat`).
    var flat: Bool = false
    /// Background-task links attached to this message's bubble (Menu Bar Chat).
    var attachedTaskLinks: [AttachedTaskLink] = []
    var taskLinkRow: ((AttachedTaskLink) -> AnyView)? = nil
    /// Timestamp of the last real forward progress (tool/source/token) on this
    /// live answer, used to detect >60s stalls and surface a quiet Stop escape hatch.
    var lastProgressAt: Date? = nil
    /// True while `wait_job` is intentionally waiting on a background command;
    /// suppresses the stalled-wait Stop affordance so normal waits aren't flagged.
    var waitingOnBackgroundJob: Bool = false
    /// Stops this specific stalled round; only surfaced when >60s elapse without
    /// progress and not waiting on a background job.
    var onStopStalled: (() -> Void)? = nil
    @ObservedObject private var pacer = BubblePacer.shared
    /// In the card and the window, whose lists scroll by themselves.
    @Environment(\.chatBubbleGlass) private var onDesktop

    /// One opacity beat, shared by the wait-overlay fade so the handoff reads as
    /// part of the same calm rhythm rather than a separate flourish.
    private static let fade: Double = 0.18

    /// The footer's "which model made this" caption. Prefers the concrete model
    /// the provider actually ran (`answerModel`, shown as a bare name), and falls
    /// back to the regenerate-with pick (`regenModel`, shown verbatim — it's the
    /// user's own choice). `nil` when neither is set, so a plain default answer
    /// carries no caption.
    static func footerModelCaption(answerModel: String?, regenModel: String?) -> String? {
        if let answerModel, !answerModel.isEmpty {
            return ModelRatings.nonoDisplayName(for: answerModel) ?? bareModelName(answerModel)
        }
        if let regenModel, let name = ModelRatings.nonoDisplayName(for: regenModel) { return name }
        return regenModel
    }

    /// A model id reduced to its bare name for display: drop the vendor prefix
    /// (everything up to and including the last `/`) and the `:free` suffix.
    /// `openai/gpt-oss-20b:free` → `gpt-oss-20b`, `openrouter/free` → `free`.
    static func bareModelName(_ id: String) -> String {
        var s = id
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        if s.hasSuffix(":free") { s = String(s.dropLast(":free".count)) }
        return s.isEmpty ? id : s
    }

    /// The reader's own last call on the reading block, once they've made one.
    /// `nil` = still following the round itself (open while it reads, shut once it
    /// answers). A tap latches this and the block stops steering itself.
    @State private var userExpanded: Bool? = nil
    /// The wait line's ideal width, which sizes the card before the answer has text.
    @State private var waitRowWidth: CGFloat = 0
    /// The last non-nil `activity` of this round (see `waitLine`).
    @State private var heldActivity: String? = nil

    /// False until the block has drawn once, so its first appearance can OPEN
    /// rather than pop in at full height.
    @State private var blockOpened = false
    /// The list's laid-out height. Written only inside `withAnimation`, so the
    /// card and the island interpolate this instead of cutting to the open or
    /// closed size in one frame.
    @State private var revealedListHeight: CGFloat = 0
    /// Chevron and list opacity, flipped in the same transaction as the height.
    @State private var listExpandedVisual = false
    /// The settled "Searched the web" headline, same brighten as the capture
    /// line above it (`CaptureLineLink`).
    @State private var headerHovering = false

    /// The gutter the orb occupies on the block's headline while the round is
    /// still working. It CLOSES with the orb rather than being held empty: a
    /// settled anchor left indented by a gutter nothing occupies reads as
    /// misaligned against the answer right under it. The width interpolates, so
    /// the headline travels to the answer's left edge instead of jumping there.
    private static let waitOrbSize: CGFloat = WaitDots.width
    /// Gap between that gutter and the headline; closes with it.
    private static let waitOrbGap: CGFloat = 8

    /// Status type runs one step under the answer's, so a running tool doesn't
    /// read as loudly as the reply it is still fetching. The elapsed suffix takes
    /// its own −2 from here.
    private var waitFont: CGFloat { max(Tokens.TypeSize.meta, cardFont - 2) }

    /// How far the pre-answer wait row sits left of the text edge. The orb is
    /// taller than the text line, so at the bubble's 14pt side padding it had
    /// about 6pt above and below it and 14pt to its left. Pulled left by this
    /// much, it is concentric with the pill's rounded end: the same gap on the
    /// left as on the top and bottom.
    private var waitOrbPull: CGFloat {
        0
    }


    /// The card holds nothing but a running tool's wait line. It shows no
    /// fill or border then, and the orb sits on the column's left edge.
    private var toolWaitOnly: Bool {
        showWait && toolRunning && agentTrail.isEmpty
    }

    /// The card holds nothing but the wait before the first word (no tool
    /// running yet): the mark and the mood word. Same as `toolWaitOnly`: no
    /// fill or border, and the mark sits on the column's left edge.
    private var dotsWaitOnly: Bool {
        showWait && !toolRunning && agentTrail.isEmpty
    }

    /// The card holds nothing but the working reading block ("Reading 6
    /// results…" and its list). Same as `toolWaitOnly`: no fill or border, and
    /// the orb sits on the column's left edge. The chrome returns with the
    /// first answer text.
    private var readingWaitOnly: Bool {
        showsReadingBlock && streaming && !hasText && agentTrail.isEmpty
    }

    /// The orb's distance from the card's top and left edges in the wait pill.
    /// The reading block's working headline uses the same inset, so "Searching…"
    /// and "Reading 6 results…" put the orb in the same place.
    private var waitOrbInset: CGFloat {
        ChatBubbleChrome.verticalPad + (Self.lineHeight(cardFont) - WaitDots.height) / 2
    }

    /// The answer card's text size: one step under the surface's reading size.
    private var cardFont: CGFloat { Tokens.TypeSize.stepDown(baseFont) }

    /// The height SwiftUI gives one line of `.sf(size, weight: .medium)` text.
    static func lineHeight(_ size: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size, weight: .medium)
        return ceil(font.ascender - font.descender + font.leading)
    }

    /// True exactly while the post-search read cue is on screen — the window in
    /// which page titles should rotate. Drives both `waitLine` and the timer.
    private var isReading: Bool {
        streaming && activity == L("agent.activity.composing") && !sources.isEmpty
    }

    /// Whether the answer currently has visible text. Trimmed, not a bare
    /// `!text.isEmpty`: GLM/Kimi open an agent turn with a lone `"\n"` content
    /// chunk *before* requesting a tool, so a raw emptiness check flips true on
    /// that newline and would hide the wait while the real answer is still a
    /// tool-round away. Treating whitespace-only as empty keeps the wait lit until
    /// genuine answer text lands. Re-evaluated live (not latched) so the wait
    /// comes back whenever the answer is momentarily empty again between rounds.
    private var hasText: Bool { hasLeadText || linkLayout.hasMore }

    /// The answer cut into bubbles: the first message, then each later
    /// message and each page handed over on a line of its own as a card.
    private var linkLayout: LinkCardLayout {
        LinkCardSplitter.layout(renderedText, streaming: streaming,
                                sources: sources, question: question,
                                shared: sharedLinks, recent: recentCards)
    }

    /// Whether the first bubble has text of its own.
    private var hasLeadText: Bool {
        !linkLayout.lead.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The answer as the user should actually read/copy it. Provider-native
    /// citation metadata turns numeric markers into clickable Markdown links.
    /// Sonar responses whose gateway dropped that metadata lose only the orphan
    /// markers — the prose remains unchanged and no fake citation is presented.
    private var renderedText: String {
        CitationMarkup.rendered(
            ReasoningTags.visible(InterruptedNotice.split(text).body),
            sources: sources,
            stripUnresolved: CitationMarkup.shouldStripUnresolved(
                answerModel: answerModel, regenModel: regenModel))
    }

    /// The empty answer takes no height under a choice card or the reading
    /// block: those are the whole card until the first token lands. Left at
    /// its line box under the reading block, it added the stack's 6pt under
    /// the list, so the card's bottom edge sat further out than its top.
    private var answerCollapsed: Bool {
        !hasLeadText && (pendingQuestion != nil || linkLayout.hasMore || showsReadingBlock)
    }

    /// Show the wait overlay while streaming with no visible answer yet. The wait
    /// yields the INSTANT real text lands — no grace period: the line renders on
    /// top of the answer (it's an overlay), so any hold past the first tokens
    /// double-exposes the two texts. A host mid-glance just dissolves
    /// into the answer on the shared fade. Suppressed while an `ask_user`
    /// question card is up: the card IS the wait state then, and a "Waiting for
    /// your choice…" line above it would just say it twice. Reasoning streaming
    /// in does not end it: the thinking fold waits for the first answer token.
    private var showWait: Bool {
        streaming && !hasText && pendingQuestion == nil && !showsReadingBlock
    }

    /// The mid-answer activity row. Once real text lands, `showWait` is off for
    /// good — but a tool can still be running under that text (the model spoke a
    /// preface, then searched), and hiding every cue there is what made a turn
    /// read as stalled mid-search. Whenever a live activity exists past the first
    /// text, it gets its OWN row under the growing answer instead of the overlay.
    /// Gated on `activity` (not `waitLine`) so the mood-word fallback never rides
    /// along — a plain streaming answer keeps its clean, indicator-free look.
    /// Suppressed under an `ask_user` card exactly like `showWait` (the card is
    /// the wait state then).
    private var showActivityRow: Bool {
        streaming && hasText && toolRunning && pendingQuestion == nil
    }

    /// A tool is running. "Thinking…" and reasoning summaries arrive as
    /// activity too, on the `.composing` orb; those are not tools, and the wait
    /// shows the three dots for them.
    private var toolRunning: Bool {
        activity != nil && orbState != .composing
    }

    /// The pages this answer pulled in, one row per distinct host in first-seen
    /// order. `sources` is URL-deduped and accumulates across *all* search rounds,
    /// so a later round that pulls a second page of a site already listed would
    /// otherwise repeat that address; collapsing by host means each site appears
    /// once no matter how many of its pages land. The first URL seen for a host is
    /// the one its row opens.
    private var readingSources: [WebSource] {
        var seen = Set<String>()
        var out: [WebSource] = []
        for s in sources where seen.insert(s.host).inserted { out.append(s) }
        return out
    }

    /// The list's own headline — how big the batch actually is. A single result
    /// takes the generic cue instead, since "1 results" is not a sentence.
    private var readingHeader: String {
        sources.count == 1
            ? L("agent.activity.composing")
            : L("agent.activity.readingResultsCount", sources.count)
    }

    /// The reading block is up while the round is still reading results, then
    /// disappears once the answer starts (no settled "Searched the web" label).
    /// The source list under the search line is not shown: the wait row says
    /// what is being searched and nothing more.
    private var showsReadingBlock: Bool { false }

    /// Open while the round is still reading, shut once it has spoken — unless the
    /// reader has taken the block over, in which case their call stands.
    private var readingExpanded: Bool { userExpanded ?? !hasText }

    /// Height the list should settle at. The frame reads `revealedListHeight`,
    /// not this: a direct write snaps the island, because a scoped `.animation`
    /// does not turn that layout change into one.
    private var readingListTarget: CGFloat {
        guard readingExpanded, blockOpened else { return 0 }
        return ReadingSourceList.viewportHeight(count: readingSources.count, font: waitFont) + 5
    }

    /// The block's one headline, evolving in place: the live wait line while the
    /// round is still working ("Reading 8 results…", "Searching …"), then the
    /// settled anchor. Same slot, same face — `CrossfadeText` dissolves one into
    /// the next instead of a view swapping out from under it.
    private var headerLine: String {
        guard streaming, !hasText else { return L("agent.process.searchedWeb") }
        if isReading { return readingHeader }
        return waitLine ?? readingHeader
    }

    /// The single string the wait line shows, so the slot is always ONE line that
    /// crossfades in place — never a label stacked over a sub-line. While the
    /// post-search "Reading the results…" cue is up and we have a source, the line
    /// *becomes* the page being read right now ("Reading tmtpost.com" — the page's
    /// host, not its title or snippet) rather than the generic cue — naming the
    /// address it's reading, in the same slot. Otherwise it's the live activity
    /// line, or the mood word. nil = nothing to show.
    private var waitLine: String? {
        if let activity { return activity }
        // A cleared activity keeps the last line up until the next one
        // replaces it: the row never drops back to the bare mark mid-round.
        if streaming, let heldActivity { return heldActivity }
        return thinkingWord.isEmpty ? nil : thinkingWord
    }

    private static let stallThreshold: TimeInterval = 60

    /// The one wait row — orb, crossfading line, elapsed suffix — shared by the
    /// pre-text overlay and the mid-answer activity row, so the two states render
    /// identically and hand off without a visual seam.
    private func waitRow(_ line: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            WaitDots()
                .centeredOnTextGlyphs(fontSize: waitFont)
            // Word and timer sit on ONE shared baseline. Centering them (the
            // HStack default) doesn't align text of two different sizes: the
            // smaller suffix's baseline lands ~0.5pt above the word's — a whole
            // retina pixel of visible float right beside it. The orb rides the
            // same baseline, optically centred on the glyphs.
            if let stop = onStopStalled, !waitingOnBackgroundJob,
               let progressAnchor = lastProgressAt ?? thinkingSince {
                WaitRowStallAware(
                    progressAnchor: progressAnchor,
                    threshold: Self.stallThreshold,
                    line: line,
                    activity: activity,
                    onStop: stop
                ) { shownLine, stalledStop in
                    waitLineContent(shownLine, stalledStop: stalledStop)
                }
            } else {
                waitLineContent(line, stalledStop: nil)
            }
        }
    }

    private func waitLineContent(_ line: String, stalledStop: (() -> Void)?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            CrossfadeText(text: line, font: waitFont, color: Tokens.text2)
                .lineLimit(1)
                .truncationMode(.tail)
            // The elapsed suffix sits OUTSIDE the dissolving word (a sibling,
            // fixed size) so the ticking seconds never ride the word-change
            // transition, and a long activity line truncates while the timer
            // stays visible. Its gap belongs to the label: as stack spacing it
            // stayed reserved before the timer shows, widening the pill's
            // right side by 8pt.
            WaitElapsedSuffix(since: thinkingSince, font: waitFont, leadingGap: 8)
                .fixedSize()
            if let stalledStop {
                StalledStopLink(font: waitFont - 2, action: stalledStop)
                    .padding(.leading, 10)
                    .fixedSize()
                    .transition(.opacity)
            }
        }
    }

    /// One block for the whole life of a searched answer: a header line that
    /// evolves in place ("Reading 8 results…" → "Searched the web") over the list
    /// of pages, which opens itself while the round reads and closes itself the
    /// moment the answer starts.
    ///
    /// Why it is ONE view the whole way through: two views swapping (a live wait
    /// overlay, then a separate settled anchor) cannot be animated into each
    /// other — the handover is a hard cut. Here nothing is swapped: the words
    /// dissolve, the orb fades out of its gutter, and the list's height closes,
    /// all on the same beat, and the answer under it rises into the room that
    /// frees up.
    private var readingBlock: some View {
        let expanded = readingExpanded
        let working = streaming && !hasText
        // Spacing 0: the gap under the headline is the LIST's own top padding, so
        // it collapses with the list instead of leaving a stranded band behind.
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Button {
                    userExpanded = !expanded
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        // Fades AND closes: the gutter's width is animated to zero with
                        // the orb inside it, so the settled headline slides left onto
                        // the answer's own edge. Sized before the baseline guide so the
                        // guide still reads the orb's real height at width 0.
                        Group {
                            if working {
                                WaitDots()
                                    .transition(.opacity)
                            }
                        }
                            // Removing the orb stops its TimelineView after the fade;
                            // a zero-width transparent orb still keeps animating and
                            // can leak a clipped dot below the settled headline.
                            .frame(height: WaitDots.height)
                            .frame(width: working ? Self.waitOrbSize : 0, alignment: .leading)
                            .clipped()
                            .opacity(working ? 1 : 0)
                            .padding(.trailing, working ? Self.waitOrbGap : 0)
                            .centeredOnTextGlyphs(fontSize: waitFont)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            CrossfadeText(text: headerLine, font: waitFont,
                                          color: (working || headerHovering) ? Tokens.text2 : Tokens.text3,
                                          shimmers: working)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            // A chevron, not the capture line's outward arrow: this one
                            // unfolds the sources in place rather than opening anything.
                            // Held in the row only once the headline has settled: while
                            // the round is still reading, the line is a status, not a link.
                            // It turns down when the sources are open, about the
                            // centre of a fixed square, so it rotates in place and
                            // never shifts.
                            if !working {
                                Image(icon: "chevron.right")
                                    .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                                    .frame(width: 9, height: 9)
                                    .centeredOnTextGlyphs(fontSize: waitFont)
                                    .rotationEffect(.degrees(expanded ? 90 : 0))
                                    .animation(.easeOut(duration: 0.2), value: expanded)
                                    .foregroundStyle(headerHovering ? Tokens.text2 : Tokens.text3)
                            }
                        }
                        .processTag(hovered: headerHovering, active: !working)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
                .onHover { headerHovering = $0 }
                .animation(.easeOut(duration: Tokens.hoverFade), value: headerHovering)
            }
            // Always mounted, opened by HEIGHT — an `if` would insert the list at
            // full size and only crossfade it, which is what made open and shut
            // read as a jump. Clipped so the rows slide out of view under the
            // headline rather than overrunning the answer while the frame closes.
            // The height itself is a state value written inside `withAnimation`
            // (`revealReadingList`): a scoped animation on this frame does not
            // carry the card or the island, so those cut to the new height.
            ReadingSourceList(sources: readingSources, font: waitFont,
                              sticksToBottom: working)
                .padding(.top, 5)
                // Hang the addresses off the headline's text column — which is the
                // orb's gutter while the round works, and the block's own left edge
                // once that gutter has closed.
                .padding(.leading, working ? Self.waitOrbSize + Self.waitOrbGap : 0)
                .frame(height: revealedListHeight, alignment: .top)
                .clipped()
                .opacity(listExpandedVisual ? 1 : 0)
                .allowsHitTesting(expanded && revealedListHeight > 1)
        }
        // While the round works, the orb sits at the wait pill's inset
        // (`waitOrbInset`) from the card's left edge, and from its top edge
        // when the block leads the card.
        .padding(.leading, working ? -waitOrbPull : 0)
        .padding(.top, topInset(working: working))
        .animation(.easeOut(duration: Self.blockMotion), value: working)
        .onAppear {
            blockOpened = true
            let target = readingExpanded
                ? ReadingSourceList.viewportHeight(count: readingSources.count, font: waitFont) + 5
                : 0
            revealReadingList(to: target)
        }
        .onChange(of: readingListTarget) { _, target in
            guard target != revealedListHeight else { return }
            revealReadingList(to: target)
        }
    }

    /// Space above the reading block when it leads the card. Working: the orb at
    /// the wait pill's inset. Settled: the bubble's inset, open or shut, so the
    /// headline stays put when the list opens.
    private func topInset(working: Bool) -> CGFloat {
        guard agentTrail.isEmpty else { return 0 }
        // A flat card has no top padding for the orb to clear.
        if flat { return 0 }
        if working { return waitOrbInset - ChatBubbleChrome.verticalPad }
        return 0
    }

    /// Interpolate the list's height, and the chevron with it. Owning the
    /// transaction is what lets the card and the island follow the height
    /// instead of jumping to it.
    private func revealReadingList(to target: CGFloat) {
        withAnimation(.spring(response: 0.36, dampingFraction: 1)) {
            revealedListHeight = target
            listExpandedVisual = target > 0
        }
    }

    /// Timing for the orb gutter closing as the round finishes speaking. The
    /// list's height uses its own spring (`revealReadingList`) so the card
    /// follows it continuously.
    private static let blockMotion: TimeInterval = 0.26

    /// "Used cloud machine", once the answer has text. An agent turn's work
    /// trail already lists each step, so it gets no second mention.
    private var showsCloudMark: Bool { usedCloudMachine && agentTrail.isEmpty && hasText }

    /// The words a capture chip shows on hover. A memory update adds the file.
    private static func captureTip(_ capture: NotchModel.Turn.Capture) -> String {
        let label = CaptureLineLink.label(for: capture.kind)
        if capture.kind == .memory, let data = capture.link?.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let file = obj["file"] as? String {
            return label + "\n" + file
        }
        return label
    }

    private var hasProcessChips: Bool {
        !captures.isEmpty || showsCloudMark || mailSetupAction != nil
    }

    /// What this answer did, as emoji chips under its first bubble, ahead of
    /// its reactions. Captures of one kind share a chip, which opens the first.
    @ViewBuilder
    private var processChips: some View {
        ForEach(Self.captureGroups(captures), id: \.first?.kind) { group in
            if let first = group.first {
                ProcessChip(emoji: ProcessChip.emoji(for: first.kind),
                            tip: Self.captureTip(first),
                            action: first.kind == .copied ? nil : onOpenCapture.map { open in { open(first) } })
            }
        }
        if showsCloudMark {
            ProcessChip(emoji: ProcessChip.cloudMachine, tip: L("agent.process.usedCloudMachine"))
        }
        if let mailSetupAction {
            ProcessChip(emoji: "", tip: "", label: L("mailIntro.action"), action: mailSetupAction)
        }
    }

    private var hasTaskLinks: Bool { !attachedTaskLinks.isEmpty && taskLinkRow != nil }
    private var showsLeadTaskLinks: Bool { hasTaskLinks && !linkLayout.hasMore }

    /// Whether the card has anything to hold. An `ask_user` card on its own is
    /// already a card; an empty answer card around nothing would be a blank box.
    private var cardHasContent: Bool {
        hasLeadText || showWait || showsReadingBlock
            || !agentTrail.isEmpty || (showActivityRow && !linkLayout.hasMore)
            || showsLeadTaskLinks
    }

    /// The first bubble holds only a table and nothing else (no trail, wait,
    /// captures or reading block): the table's own box is the bubble.
    private var leadIsTableOnly: Bool {
        hasLeadText && !showWait && !showsReadingBlock && agentTrail.isEmpty
            && !showActivityRow && !showsLeadTaskLinks
            && MarkdownParser.isTableOnly(linkLayout.lead)
    }

    @ViewBuilder
    private var taskLinksFooter: some View {
        if let taskLinkRow, !attachedTaskLinks.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(attachedTaskLinks) { link in
                    taskLinkRow(link)
                }
            }
        }
    }

    var body: some View {
        let layout = linkLayout
        let landed = turnID.map { pacer.shown($0, total: layout.rest.count, streaming: streaming) }
            ?? layout.rest.count
        let typing = turnID.map { pacer.typing($0) } ?? false
        let restItems = Self.keyed(Array(layout.rest.prefix(landed)))
        let allRestLanded = layout.hasMore && landed >= layout.rest.count && !typing
        let lastRestID = restItems.last?.id
        let lastRestIsText: Bool = {
            if case .text = restItems.last?.segment { return true }
            return false
        }()
        VStack(alignment: .leading,
               spacing: pendingQuestion != nil && !hasText ? 0 : 6) {
            // An answer that opens with a card has no first bubble unless the
            // reading block or the work trail needs one.
            if cardHasContent || !layout.hasMore {
                AnswerCard(visible: cardHasContent,
                           idealAtLeast: FractionWidthLayout.minimumLineWidth(layout.lead, fontSize: cardFont),
                           chrome: true,
                           bare: leadIsTableOnly,
                           flat: flat,
                           timestamp: streaming ? nil : sentAt) {
                    cardContent
                }
                    .liquidGlassContextMenu(entries: { answerTurnEntries(segment: "lead", excerpt: layout.lead) },
                                            fallback: { answerTurnMenu })
                    .modifier(BubblePart { MarkdownParser.plainText(layout.lead) })
                    .transition(Self.leaving)
                reactionChips(on: "lead", excerpt: layout.lead, process: true)
            }

            // Each later message and each page handed over on its own line is
            // its own bubble. They land one at a time (`BubblePacer`).
            // Keyed by page, not position: a card kept at a position another
            // page moved into would show the other page until its own is drawn.
            ForEach(restItems, id: \.id) { item in
                switch item.segment {
                case .link(let url, let label):
                    let title = cardTitle(url, label: label)
                    LinkCardView(url: url, title: title, timestamp: streaming ? nil : sentAt)
                        .liquidGlassContextMenu(
                            entries: {
                                answerTurnEntries(
                                    segment: item.id,
                                    excerpt: title ?? url.absoluteString,
                                    content: .link(url: url, title: title)
                                )
                            },
                            fallback: { answerTurnMenu(content: .link(url: url, title: title)) }
                        )
                        .modifier(BubblePart { [title, url.absoluteString].compactMap { $0 }.joined(separator: "\n") })
                        .transition(Self.landing)
                    reactionChips(on: item.id, excerpt: title ?? url.absoluteString)
                case .text(let body):
                    let attachHere = hasTaskLinks && allRestLanded && item.id == lastRestID
                    AnswerCard(idealAtLeast: FractionWidthLayout.minimumLineWidth(body, fontSize: cardFont),
                               bare: MarkdownParser.isTableOnly(body) && !attachHere,
                               flat: flat,
                               timestamp: streaming ? nil : sentAt) {
                        if attachHere {
                            VStack(alignment: .leading, spacing: 10) {
                                MarkdownBlocks(source: body, baseFont: cardFont, color: color,
                                               onInAppCopy: onInAppCopy)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                taskLinksFooter
                            }
                        } else {
                            MarkdownBlocks(source: body, baseFont: cardFont, color: color,
                                           onInAppCopy: onInAppCopy)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                    .liquidGlassContextMenu(entries: { answerTurnEntries(segment: item.id, excerpt: body) },
                                            fallback: { answerTurnMenu })
                    .modifier(BubblePart { MarkdownParser.plainText(body) })
                    .transition(Self.landing)
                    reactionChips(on: item.id, excerpt: body)
                case .media(let body):
                    let imageURL = ImageMenuActions.firstImageURL(in: body)
                    let bubbleContent: BubbleContent = imageURL.map { .image(url: $0) } ?? .text
                    FractionWidthLayout(fraction: cardWidthFraction) {
                        MarkdownBlocks(source: body, baseFont: cardFont, color: color,
                                       hoverTimestamp: (!flat && !streaming) ? sentAt : nil)
                    }
                    .liquidGlassContextMenu(entries: { answerTurnEntries(segment: item.id, excerpt: "[image]",
                                                                         content: bubbleContent) },
                                            fallback: { answerTurnMenu(content: bubbleContent) })
                    .transition(Self.landing)
                    reactionChips(on: item.id, excerpt: "[image]")
                }
            }
            if hasTaskLinks && allRestLanded && !lastRestIsText {
                AnswerCard(flat: flat) {
                    taskLinksFooter
                }
                .liquidGlassContextMenu(entries: { answerTurnEntries(segment: "tasks", excerpt: renderedText) },
                                        fallback: { answerTurnMenu })
                .transition(Self.landing)
            }
            // The next bubble is on its way.
            if typing {
                typingBubble
                    .transition(Self.landing)
            }

            // The `ask_user` question card: the model has paused this answer to ask
            // the user a multiple-choice question and is suspended until they pick
            // (or the wait times out). Only while streaming — a settled turn can't
            // be waiting on anyone.
            if streaming, let pendingQuestion {
                Group {
                    if pendingQuestion.accessCard == MessagesAccessCard.id {
                        // A tool waiting on Full Disk Access (`text_agent`): the
                        // connector card, which answers once access is on.
                        MessagesAccessCard(reason: pendingQuestion.question) {
                            onChooseOption?(pendingQuestion.id, MessagesAccessCard.grantedOption)
                        }
                    } else {
                        UserQuestionCard(question: pendingQuestion, font: cardFont, flat: flat) { option in
                            onChooseOption?(pendingQuestion.id, option)
                        }
                    }
                }
                .padding(.top, hasText ? 2 : 0)
                .transition(.opacity)
            }

            if !streaming, let notice = InterruptedNotice.split(text).notice {
                InterruptedNotice(text: notice, font: waitFont)
                    .transition(.opacity)
            }

            if !streaming, hasText, !typing, let onContinue {
                AnswerLineButton(title: L("result.continue"),
                                 font: waitFont, action: onContinue)
                    .transition(.opacity)
            }

            if !streaming, let join {
                MeetingJoinButton(join: join, font: waitFont)
            }

            if !streaming, let turnID {
                UnansweredLines(turnID: turnID, font: waitFont)
            }
        }
        // On the desktop the list slides up under the whole answer; in the panel,
        // whose height follows the thread, the bubble opens at the same rate.
        .animation(onDesktop ? nil : MessageMotion.receive.animation, value: showWait)
        .animation(.easeInOut(duration: Self.fade), value: showActivityRow)
        .animation(.easeInOut(duration: 0.12), value: activity != nil)
        // The question card fades in when the model asks and out when the pick (or
        // timeout) releases the round — same beat as the wait overlay's fade.
        .animation(.easeInOut(duration: Self.fade), value: pendingQuestion)
        .animation(.easeOut(duration: Self.fade), value: showsReadingBlock)
        .animation(Self.landingSpring, value: landed)
        .animation(Self.landingSpring, value: typing)
        .onAppear {
            syncPacer(layout)
        }
        .onChange(of: layout.rest) { _, _ in syncPacer(linkLayout) }
        .onChange(of: streaming) { _, now in
            syncPacer(linkLayout)
            if !now { heldActivity = nil }
        }
        .onChange(of: activity, initial: true) { _, now in
            if let now { heldActivity = now }
        }
    }

    /// A chat answer is held back while it streams: its bubble keeps the
    /// wait line until the whole answer is in, then shows it at full height in
    /// one motion (`reveal`). Words arriving a few at a time regrew the bubble
    /// and pushed the thread on every chunk. An agent run's work trail, and an
    /// answer paused on a question to the user, still show as they come.
    static func holdsText(streaming: Bool, isAgent: Bool, pendingQuestion: NotchModel.PendingUserQuestion?) -> Bool {
        streaming && !isAgent && pendingQuestion == nil
    }

    /// A bubble leaving a card unfolded for a reply: up and out.
    private static let leaving: AnyTransition = .asymmetric(
        insertion: .identity,
        removal: .opacity.combined(with: .offset(y: -14)))
    /// A bubble landing has no motion of its own: the thread moves up for it.
    private static let landing: AnyTransition = .identity
    /// Also the curve of the thread's scroll to its tail when a bubble lands
    /// (`BubblePacer`), so the rows under the new bubble keep their place.
    static let landingSpring: Animation = MessageMotion.receive.animation

    /// The typing indicator between two bubbles: the waiting mark, or the
    /// running tool's line when the model went back to search. Rides in the
    /// same pill bubble chrome as MenuBarChat.
    private var typingBubble: some View {
        AnswerCard(chrome: true, flat: flat) {
            if let waitLine {
                waitRow(waitLine)
                    .padding(.leading, -waitOrbPull)
                    .frame(height: Self.lineHeight(cardFont), alignment: .leading)
                    .transition(.opacity)
            } else {
                ThinkingDots(minHeight: Self.lineHeight(cardFont))
                    .fixedSize()
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
    }

    /// Each later bubble with an id that stays with it: a card by its page, a
    /// text bubble by its place among the text bubbles.
    private static func keyed(_ segments: [AnswerSegment]) -> [(id: String, segment: AnswerSegment)] {
        var texts = 0
        return segments.map { segment in
            switch segment {
            case .link(let url, _):
                return ("link\u{1e}" + url.absoluteString, segment)
            case .text, .media:
                texts += 1
                return ("text\u{1e}\(texts)", segment)
            }
        }
    }

    private func syncPacer(_ layout: LinkCardLayout) {
        guard let turnID else { return }
        let items: [BubblePacer.Item] = layout.rest.map { segment in
            switch segment {
            case .link(let url, let label): return .link(url, title: cardTitle(url, label: label))
            case .text(let body): return .text(body.count)
            case .media: return .media
            }
        }
        pacer.sync(turnID, items: items, streaming: streaming)
    }

    /// The title a card shows until the page's own arrives: the search's title
    /// for that page, else the link text the model wrote.
    private func cardTitle(_ url: URL, label: String?) -> String? {
        let target = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return sources.first {
            $0.url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == target
        }?.title ?? label
    }

    /// `captures` split by kind, in the order each kind first appears.
    private static func captureGroups(_ captures: [NotchModel.Turn.Capture]) -> [[NotchModel.Turn.Capture]] {
        var groups: [[NotchModel.Turn.Capture]] = []
        for capture in captures {
            if let i = groups.firstIndex(where: { $0.first?.kind == capture.kind }) {
                groups[i].append(capture)
            } else {
                groups.append([capture])
            }
        }
        return groups
    }

    /// Everything inside the answer card: the agent's work trail or the reading
    /// block and thinking fold, then the answer and its live activity row.
    @ViewBuilder
    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let replyQuote, !replyQuote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MessageQuoteLine(quote: replyQuote, font: cardFont - 1)
                    .padding(.bottom, 2)
            }
            if !agentTrail.isEmpty {
                AgentWorkTrailView(entries: agentTrail, baseFont: cardFont)
                    .padding(.bottom, hasText ? 6 : 0)
            }
            // What this answer read (see `readingBlock`) — present from the first
            // result through the settled turn.
            if showsReadingBlock {
                readingBlock
                    .padding(.bottom, hasLeadText ? 1 : 0)
                    .transition(.opacity)
            }
            // The answer — the SAME view whether streaming or settled, so the
            // stream→settle edge never rebuilds it. While streaming it reflows in
            // place as `text` grows; once settled it's identical but selectable.
            // Selection stays ENABLED the whole time — including while streaming —
            // on purpose. Toggling `.textSelection` at stream-end would swap between
            // its two distinct modifier types (`Enabled`/`Disabled…`), changing the
            // view's identity and re-introducing exactly the rebuild-jump this unified
            // view exists to kill. A constant `.enabled` keeps one identity throughout,
            // so the answer just reflows in place and never jumps. (Trade-off: the
            // tail-follow `scrollTo` can collapse a mid-stream drag in a long,
            // scrolling answer; the jump-free guarantee matters more.)
            MarkdownBlocks(source: linkLayout.lead, baseFont: cardFont, color: color,
                           onInAppCopy: onInAppCopy,
                           streamingTail: streaming && !linkLayout.hasMore,
                           streaming: streaming)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                // Reserve a line's worth of height while the answer is still empty
                // so the wait overlay has somewhere to sit and the bubble doesn't
                // pop from zero-height to one-line when the first token lands.
                // Exactly one text line: a one-line question bubble is the same
                // line plus the same padding, so the waiting card matches it.
                // Top-pinned, so when the held answer is shown the text is
                // uncovered from its first line down as the bubble grows.
                .frame(height: showWait ? Self.lineHeight(cardFont) : nil, alignment: .topLeading)
                // The card hugs its ideal width; while the answer is still empty,
                // that is the wait line's width (measured below).
                .frame(idealWidth: showWait ? waitRowWidth : nil, alignment: .leading)
                // A choice card replaces the pre-answer wait completely. The empty
                // Markdown renderer otherwise keeps an intrinsic line box even
                // though its source is empty, leaving a conspicuous blank band
                // between the user bubble and the card.
                .frame(height: answerCollapsed ? 0 : nil, alignment: .topLeading)
                // Vertical clip only: a code block reaches past this column by
                // the card's horizontal outset (`CodeBlockView`).
                .clipShape(VerticalClip())
                // The answer takes the wait line's place at once.
                .animation(nil) { $0.opacity(showWait ? 0 : 1) }
                // A zero-height row still takes the stack's 6pt spacing, which
                // left a choice-card-only turn with a 6pt band above the card.
                .padding(.top, answerCollapsed ? -6 : 0)
                // The pre-stream wait: mood word, or the tool-activity line while a
                // tool runs. An overlay (not a sibling) so it never shifts the
                // answer; both layers stay mounted and cross-fade on their own
                // opacity, so the slot is never blank between rounds.
                // Centred, not top-pinned: the orb is taller than the one-line
                // slot, and pinned to the top it hung below the card's middle.
                .overlay(alignment: .leading) {
                    // ONE line, crossfading in place: mood word → "Searching…" →
                    // the page title it's reading → next page. Never two stacked
                    // layers — `waitLine` folds all of those into a single string
                    // so the slot just dissolves from one to the next.
                    // Measured at its ideal width: the wait line is an overlay,
                    // so the hugging card would otherwise size itself to the
                    // empty answer under it. The mark alone shows only when
                    // there is no line to pair it with.
                    Group {
                        // Settled answers mount none of it: the dots repeat forever,
                        // and a long thread kept one set per answer animating at
                        // opacity 0 — every frame, scrolling or not.
                        if !streaming {
                        } else if waitLine == nil {
                            ThinkingDots(minHeight: Self.lineHeight(cardFont))
                                .fixedSize()
                                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                                    waitRowWidth = $0
                                }
                                .transition(.opacity)
                        } else if let waitLine {
                            waitRow(waitLine)
                                .background(alignment: .leading) {
                                    waitRow(waitLine)
                                        .fixedSize()
                                        .hidden()
                                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                                            waitRowWidth = $0 - waitOrbPull
                                        }
                                }
                                // Negative padding, not an offset: it also widens the width
                                // offered to the row, so the line keeps its full length.
                                .padding(.leading, -waitOrbPull)
                                .transition(.opacity)
                        }
                    }
                    .animation(nil) { $0.opacity(showWait ? 1 : 0) }
                    .allowsHitTesting(false)
                }

            // The mid-answer activity row (see `showActivityRow`): the same wait
            // row, but as a SIBLING under the growing text — an overlay would sit
            // on top of the answer. It appears only while a tool is actually
            // running past the first text ("Searching the web…" under a spoken
            // preface), and dissolves when the tool clears and the answer resumes.
            if showActivityRow, !linkLayout.hasMore, let waitLine {
                waitRow(waitLine)
                    // Clear the paragraph's OWN leading. Body text runs at
                    // `lineSpacing(baseFont * 0.45)` ≈ 7pt between its lines, so
                    // at the stack's bare 6pt this row sat tighter than the prose
                    // it follows and read as one more line of that paragraph
                    // rather than a separate status row. 12pt puts clear air
                    // between the spoken preface and the tool cue under it.
                    .padding(.top, 6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if showsLeadTaskLinks {
                taskLinksFooter
                    .padding(.top, hasLeadText || showActivityRow ? 4 : 0)
            }
        }
    }

    /// Copy the answer verbatim — markdown syntax intact (headings, `**bold**`,
    /// lists, code fences).
    private func copyAnswerMarkdown() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            Self.withoutDraftFences(renderedText).trimmingCharacters(in: .whitespacesAndNewlines),
            forType: .string
        )
        onInAppCopy?()
        Haptics.confirm()
    }

    /// The answer with each ```draft fence's marker lines dropped, so the
    /// piece inside pastes as written.
    static func withoutDraftFences(_ text: String) -> String {
        var out: [String] = []
        var inDraft = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inDraft, trimmed.lowercased() == "```draft" { inDraft = true; continue }
            if inDraft, trimmed == "```" { inDraft = false; continue }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    /// Copy with every markdown mark removed — plain prose for pasting into
    /// fields that don't render markdown.
    private func copyAnswerPlainText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            MarkdownParser.plainText(renderedText)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            forType: .string
        )
        onInAppCopy?()
        Haptics.confirm()
    }

    /// Right-click on the answer bubble: copy, copy as Markdown,
    /// which model answered — grouped like a Messages context menu.
    private func reactions(on segment: String) -> [String] {
        userReactions.filter { $0.segment == segment }.map(\.emoji)
    }

    private func notchiReactions(on segment: String) -> [String] {
        var out: [String] = []
        for r in modelReactions where r.segment == segment && !out.contains(r.emoji) { out.append(r.emoji) }
        return out
    }

    /// The emoji the user put on one bubble, right under it.
    @ViewBuilder
    private func reactionChips(on segment: String, excerpt: String, process: Bool = false) -> some View {
        let emoji = reactions(on: segment)
        let notchi = notchiReactions(on: segment)
        let showsProcess = process && hasProcessChips
        if !streaming, showsProcess || !emoji.isEmpty || !notchi.isEmpty {
            HStack(spacing: 4) {
                if showsProcess { processChips }
                ReactionChips(turnID: turnID, segment: segment, reactions: emoji, modelReactions: notchi,
                              toggle: onToggleReaction.map { toggle in { toggle($0, segment, excerpt) } })
            }
                .padding(.top, ReactionChips.gap - 6)
        }
    }

    /// Declares what kind of bubble a context menu is opening on. Every bubble
    /// in an assistant turn routes through `answerTurnEntries(segment:excerpt:content:)`
    /// so shared actions (Reactions, Quote, Delete) can never be omitted on any
    /// card type while each card supplies its own content-specific actions.
    private enum BubbleContent {
        case text
        case link(url: URL, title: String?)
        case image(url: URL)
    }

    private func quoteAction(for content: BubbleContent) -> (() -> Void)? {
        guard onQuote != nil || onReply != nil else { return nil }
        switch content {
        case .text:
            guard hasText else { return nil }
            return {
                if let selection = SelectionQuote.takeMenuSelection(), let onQuote {
                    onQuote(selection)
                } else if let onReply {
                    onReply()
                } else if let onQuote {
                    let whole = MarkdownParser.plainText(renderedText)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let limit = NotchModel.replyQuoteLimit
                    onQuote(whole.count > limit ? String(whole.prefix(limit)) + "…" : whole)
                }
            }
        case .link(let url, let title):
            return {
                if let onQuote {
                    onQuote([title, url.absoluteString].compactMap { $0 }.joined(separator: "\n"))
                } else if let onReply {
                    onReply()
                }
            }
        case .image:
            return {
                if let onReply {
                    onReply()
                } else if let onQuote {
                    let whole = MarkdownParser.plainText(renderedText)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if whole.isEmpty {
                        onQuote("[image]")
                    } else {
                        let limit = NotchModel.replyQuoteLimit
                        onQuote(whole.count > limit ? String(whole.prefix(limit)) + "…" : whole)
                    }
                }
            }
        }
    }

    private func answerTurnEntries(segment: String = "lead", excerpt: String = "",
                                   content: BubbleContent = .text) -> [LGDropdownEntry] {
        var sections: [[LGDropdownEntry]] = []

        if let onToggleReaction, !streaming {
            sections.append([
                .reactions(selected: reactions(on: segment), toggle: { emoji in
                    onToggleReaction(emoji, segment, excerpt)
                })
            ])
        }

        if let quote = quoteAction(for: content) {
            sections.append([
                .item(title: L("message.quote"), action: quote)
            ])
        }

        switch content {
        case .text:
            if hasText {
                var actions: [LGDropdownEntry] = []
                if !isAgent {
                    actions.append(.item(
                        title: L("result.copyPlainText"),
                        action: { copyAnswerPlainText() }
                    ))
                }
                actions.append(.item(
                    title: L("result.copyMarkdown"),
                    action: { copyAnswerMarkdown() }
                ))
                if let onReplaceOriginal, !streaming {
                    actions.append(.item(
                        title: L("result.replaceOriginal"),
                        action: onReplaceOriginal
                    ))
                }
                sections.append(actions)
            }
        case .link(let url, _):
            sections.append([
                .item(
                    title: "Copy Link",
                    action: {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(url.absoluteString, forType: .string)
                    }
                ),
                url.isFileURL
                    ? .item(title: L("memory.showInFinder"),
                            action: { NSWorkspace.shared.activateFileViewerSelecting([url]) })
                    : .item(title: "Open in Browser",
                            action: { LinkGate.shared.open(url) }),
            ])
        case .image(let url):
            sections.append(ImageMenuActions.entries(for: url))
            if hasText {
                var copyActions: [LGDropdownEntry] = []
                if !isAgent {
                    copyActions.append(.item(
                        title: L("result.copyPlainText"),
                        action: { copyAnswerPlainText() }
                    ))
                }
                copyActions.append(.item(
                    title: L("result.copyMarkdown"),
                    action: { copyAnswerMarkdown() }
                ))
                sections.append(copyActions)
            }
        }

        var meta: [LGDropdownEntry] = []
        if case .text = content, hasText, showsFooterMetadata,
           let caption = Self.footerModelCaption(answerModel: answerModel, regenModel: regenModel) {
            meta.append(.item(
                title: L("result.modelUsed", caption),
                disabled: true,
                action: {}
            ))
        }
        if case .text = content, hasText, showsFooterMetadata, let completedAt {
            meta.append(.item(
                title: L("result.completedAt", completedAt.formatted(date: .abbreviated, time: .shortened)),
                disabled: true,
                action: {}
            ))
        } else if !streaming, let sentAt {
            meta.append(.item(
                title: messageTimeStamp(sentAt),
                disabled: true,
                action: {}
            ))
        }
        if !meta.isEmpty { sections.append(meta) }

        if let onDelete, !streaming {
            sections.append([
                .item(
                    title: L("message.delete"),
                    destructive: true,
                    action: onDelete
                )
            ])
        }

        return ContextMenuSections.build(sections)
    }

    @ViewBuilder
    private var answerTurnMenu: some View {
        answerTurnMenu(content: .text)
    }

    @ViewBuilder
    private func answerTurnMenu(content: BubbleContent) -> some View {
        if let quote = quoteAction(for: content) {
            Button(action: quote) {
                Label(L("message.quote"), systemImage: "text.quote")
            }
            Divider()
        }
        switch content {
        case .text:
            if hasText {
                if !isAgent {
                    Button { copyAnswerPlainText() } label: {
                        Label(L("result.copyPlainText"), systemImage: "doc.on.doc")
                    }
                }
                Button { copyAnswerMarkdown() } label: {
                    Label { Text(L("result.copyMarkdown")) } icon: { Image(icon: "ph.markdown-logo") }
                }
                if let onReplaceOriginal, !streaming {
                    Button(action: onReplaceOriginal) {
                        Label(L("result.replaceOriginal"), systemImage: "arrow.uturn.left")
                    }
                }
            }
        case .link(let url, _):
            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(url.absoluteString, forType: .string)
            } label: {
                Label("Copy Link", systemImage: "doc.on.doc")
            }
            if url.isFileURL {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Label(L("memory.showInFinder"), systemImage: "folder")
                }
            } else {
                Button { LinkGate.shared.open(url) } label: {
                    Label("Open in Browser", systemImage: "safari")
                }
            }
        case .image(let url):
            Button { ImageMenuActions.copy(url) } label: {
                Label(L("image.copy"), systemImage: "doc.on.doc")
            }
            Button { ImageMenuActions.save(url) } label: {
                Label(L("image.save"), systemImage: "square.and.arrow.down")
            }
        }
        let caption: String? = {
            if case .text = content, hasText, showsFooterMetadata {
                return Self.footerModelCaption(answerModel: answerModel, regenModel: regenModel)
            }
            return nil
        }()
        let completedStamp: Date? = {
            if case .text = content, hasText, showsFooterMetadata { return completedAt }
            return nil
        }()
        let fallbackSentAt: Date? = (completedStamp == nil && !streaming) ? sentAt : nil
        if caption != nil || completedStamp != nil || fallbackSentAt != nil {
            Divider()
        }
        if let caption {
            Button {} label: {
                Label(L("result.modelUsed", caption), systemImage: "info.circle")
            }
            .disabled(true)
        }
        if let completedStamp {
            Button {} label: {
                Label(L("result.completedAt",
                        completedStamp.formatted(date: .abbreviated, time: .shortened)),
                      systemImage: "clock")
            }
            .disabled(true)
        } else if let fallbackSentAt {
            Button {} label: {
                Label(messageTimeStamp(fallbackSentAt), systemImage: "clock")
            }
            .disabled(true)
        }
        if let onDelete, !streaming {
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label(L("message.delete"), systemImage: "trash")
            }
        }
    }
}

/// Adds or removes one reaction: (emoji, bubble key, the bubble's text).
typealias ReactionToggle = (_ emoji: String, _ segment: String, _ excerpt: String) -> Void

/// The emoji under a bubble, in one row, one chip per emoji. Notchi's
/// (`Turn.notchiReactions`) come first, then the user's (`Turn.userReactions`).
/// An emoji both put shows once with a count of 2. A chip the user is among
/// has the question bubble's fill; one only Notchi put has the reply bubble's.
/// Clicking a chip adds or removes the user's own reaction.
struct ReactionChips: View {
    /// A user message's toggle: the whole message is one bubble.
    static func whole(_ toggle: ReactionToggle?, _ turn: NotchModel.Turn) -> ((String) -> Void)? {
        toggle.map { toggle in { toggle($0, "message", turn.displayText) } }
    }

    /// The question bubble's tint (`UserQuestionBubble`): Agent violet or Ask blue.
    static func userTint(isAgent: Bool = false) -> Color {
        isAgent ? Tokens.agentTint : NotchModel.Panel.chat.intentTint
    }

    /// The bubble the chips are under; nil where they are only shown.
    var turnID: UUID? = nil
    var segment = "message"
    let reactions: [String]
    var modelReactions: [String] = []
    var userTint: Color = ReactionChips.userTint()
    var toggle: ((String) -> Void)? = nil

    /// The space between a bubble and its chip row. Each call site subtracts
    /// its stack's spacing; the row starts at the bubble's leading edge.
    static let gap: CGFloat = 4

    struct Item: Equatable {
        let emoji: String
        let mine: Bool
        let byNotchi: Bool

        var reactorLabel: String {
            switch (mine, byNotchi) {
            case (true, true): return "You and \(BotName.current)"
            case (true, false): return "You"
            case (false, true): return BotName.current
            case (false, false): return ""
            }
        }
    }

    static func merge(user: [String], notchi: [String]) -> [Item] {
        var out: [Item] = []
        for e in notchi where !out.contains(where: { $0.emoji == e }) {
            let mine = user.contains(e)
            out.append(Item(emoji: e, mine: mine, byNotchi: true))
        }
        for e in user where !out.contains(where: { $0.emoji == e }) {
            out.append(Item(emoji: e, mine: true, byNotchi: false))
        }
        return out
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.merge(user: reactions, notchi: modelReactions), id: \.emoji) { item in
                ReactionChip(item: item, tint: userTint,
                             key: turnID.map { .init(turn: $0, segment: segment, emoji: item.emoji) }) {
                    toggle?(item.emoji)
                }
                .allowsHitTesting(toggle != nil)
                .transition(.identity)
            }
        }
    }
}

/// One reaction. `mine`: the user is among its reactors, on the question
/// bubble's fill (`tint`); otherwise Notchi's alone, on the reply bubble's fill.
/// On the desktop (`chatBubbleGlass`) both bubbles are smoked glass, so the
/// chip is too, tinted the same way. Shows who reacted ("You", "Notchi", or both).
private struct ReactionChip: View {
    let item: ReactionChips.Item
    let tint: Color
    let key: ReactionMotion.Key?
    let action: () -> Void
    @ObservedObject private var motion = ReactionMotion.shared
    @State private var hovering = false
    /// How far the chip has opened, from a circle to its full width, while
    /// its emoji flies in.
    @State private var opened: CGFloat
    @State private var width: CGFloat = 0
    @Environment(\.chatBubbleGlass) private var glass

    private static let height: CGFloat = 22

    init(item: ReactionChips.Item, tint: Color, key: ReactionMotion.Key?, action: @escaping () -> Void) {
        self.item = item
        self.tint = tint
        self.key = key
        self.action = action
        let opens = key.map { ReactionMotion.shared.flights[$0] != nil && !item.byNotchi } ?? false
        _opened = State(initialValue: opens ? 0 : 1)
    }

    private var flight: ReactionMotion.Phase? { key.flatMap { motion.flights[$0] } }
    /// On a chip Notchi's reaction already made, the user's counts once it lands.
    private var shown: ReactionChips.Item {
        flight != nil && item.byNotchi ? .init(emoji: item.emoji, mine: false, byNotchi: true) : item
    }
    /// What is left of the width for the fill to open to.
    private var closed: CGFloat { max(0, width - Self.height) * (1 - opened) }

    var body: some View {
        let shape = Capsule(style: .continuous)
        let shown = shown
        Button(action: action) {
            HStack(spacing: 4) {
                Text(item.emoji)
                    .font(.system(size: 12))
                    .background { if let key { MotionAnchor(key: .reaction(key)) } }
                    .opacity(flight != nil && !item.byNotchi ? 0 : 1)
                if !shown.reactorLabel.isEmpty {
                    Text(shown.reactorLabel)
                        .sfFont(Tokens.TypeSize.meta, weight: .regular)
                        .foregroundStyle(Tokens.text1)
                        .lineLimit(1)
                        .fixedSize()
                        .offset(x: -closed)
                        .opacity(opened)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: Self.height)
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { width = g.size.width }
                    .onChange(of: g.size.width) { _, w in width = w }
            })
            .background {
                fill(mine: shown.mine, shape: shape)
                    .padding(.trailing, closed)
                    .opacity(opened)
            }
            .modifier(PressRipple(shape: shape))
            .brightness(hovering ? 0.04 : 0)
            .contentShape(shape)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .onChange(of: flight, initial: true) { _, phase in
            switch phase {
            case .waiting: break
            case .flying: withAnimation(MessageMotion.reactionFly.animation) { opened = 1 }
            case nil: if opened < 1 { opened = 1 }
            }
        }
    }

    @ViewBuilder
    private func fill(mine: Bool, shape: Capsule) -> some View {
        if glass {
            // The glass picture is drawn for one size; while the chip opens its
            // fill is drawn live.
            if flight != nil && !item.byNotchi {
                SmokedGlassDrawing(radius: Self.height / 2, tint: tint)
            } else {
                Color.clear.smokedGlass(radius: Self.height / 2, tint: mine ? tint : nil)
            }
        } else if mine {
            QuestionBubbleBackground(shape: shape, tint: tint)
        } else {
            AnswerBubbleBackground(shape: shape)
        }
    }
}

/// Copy Image and Save Image… for an image in a message.
@MainActor
enum ImageMenuActions {
    static func entries(for url: URL) -> [LGDropdownEntry] {
        [
            .item(title: L("image.copy"), action: { copy(url) }),
            .item(title: L("image.save"), action: { save(url) }),
        ]
    }

    /// The first `![alt](url)` in a markdown body, resolved like the image it draws.
    static func firstImageURL(in markdown: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\(\s*<?([^)\s>]+)"#),
              let match = regex.firstMatch(in: markdown, range: NSRange(markdown.startIndex..., in: markdown)),
              let range = Range(match.range(at: 1), in: markdown) else { return nil }
        return AnswerMediaLoader.resolve(String(markdown[range]), base: nil)
    }

    private static func load(_ url: URL, _ done: @escaping @MainActor (Data) -> Void) {
        Task.detached(priority: .userInitiated) {
            let data: Data?
            if url.isFileURL {
                data = try? Data(contentsOf: url)
            } else {
                data = try? await URLSession.shared.data(from: url).0
            }
            guard let data else { return }
            await MainActor.run { done(data) }
        }
    }

    static func copy(_ url: URL) {
        load(url) { data in
            guard let image = NSImage(data: data) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([image])
            Haptics.confirm()
        }
    }

    static func save(_ url: URL) {
        load(url) { data in
            let panel = NSSavePanel()
            var name = url.lastPathComponent
            if name.isEmpty || !name.contains(".") {
                name = "Image." + (fileExtension(of: data) ?? "png")
            }
            panel.nameFieldStringValue = name
            panel.canCreateDirectories = true
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let target = panel.url else { return }
            try? data.write(to: target)
        }
    }

    private static func fileExtension(of data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if bytes.count >= 12, bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        return nil
    }
}

/// `liquidGlassContextMenu` when there are entries to show.
struct OptionalContextMenu: ViewModifier {
    let entries: (() -> [LGDropdownEntry])?

    func body(content: Content) -> some View {
        if let entries {
            content.liquidGlassContextMenu(entries: entries, fallback: { EmptyView() })
        } else {
            content
        }
    }
}

/// Joins ordered menu sections with a single separator between consecutive
/// non-empty groups so no caller can emit doubled or missing dividers.
enum ContextMenuSections {
    static func build(_ sections: [[LGDropdownEntry]]) -> [LGDropdownEntry] {
        var out: [LGDropdownEntry] = []
        for section in sections where !section.isEmpty {
            if !out.isEmpty { out.append(.separator()) }
            out.append(contentsOf: section)
        }
        return out
    }
}

/// Right-click on a question bubble: reply to it, or remove it from the thread.
/// A nil action leaves its item off the menu.
struct QuestionTurnMenu: View {
    var onReply: (() -> Void)?
    var onEdit: (() -> Void)? = nil
    var onDelete: (() -> Void)?
    var sentAt: Date? = nil

    static func entries(onReply: (() -> Void)?, onEdit: (() -> Void)? = nil, onDelete: (() -> Void)?,
                        reactions: [String] = [], onToggleReaction: ((String) -> Void)? = nil,
                        image: URL? = nil, messageText: String? = nil,
                        sentAt: Date? = nil) -> [LGDropdownEntry] {
        var sections: [[LGDropdownEntry]] = []
        if let onToggleReaction {
            sections.append([.reactions(selected: reactions, toggle: onToggleReaction)])
        }
        var messageActions: [LGDropdownEntry] = []
        if let onReply {
            messageActions.append(.item(title: L("message.reply"), action: onReply))
        }
        if image == nil, let onEdit {
            messageActions.append(.item(title: L("message.edit"), action: onEdit))
        }
        if !messageActions.isEmpty { sections.append(messageActions) }

        if let image {
            sections.append(ImageMenuActions.entries(for: image))
            let text = messageText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty {
                sections.append([
                    .item(title: L("result.copyPlainText"), action: {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(text, forType: .string)
                    })
                ])
            }
            if let onEdit {
                sections.append([.item(title: L("message.edit"), action: onEdit)])
            }
        }
        if let sentAt {
            sections.append([
                .item(title: messageTimeStamp(sentAt), disabled: true, action: {})
            ])
        }
        if let onDelete {
            sections.append([
                .item(title: L("message.delete"), destructive: true, action: onDelete)
            ])
        }
        return ContextMenuSections.build(sections)
    }

    var body: some View {
        if let onReply {
            Button(action: onReply) {
                Label(L("message.reply"), systemImage: "arrowshape.turn.up.left")
            }
        }
        if let onEdit {
            Button(action: onEdit) {
                Label(L("message.edit"), systemImage: "pencil")
            }
        }
        if let sentAt {
            if onReply != nil || onEdit != nil { Divider() }
            Button {} label: {
                Label(messageTimeStamp(sentAt), systemImage: "clock")
            }
            .disabled(true)
        }
        if let onDelete {
            if onReply != nil || onEdit != nil || sentAt != nil { Divider() }
            Button(role: .destructive, action: onDelete) {
                Label(L("message.delete"), systemImage: "trash")
            }
        }
    }
}

/// Shared chrome for the question bubble and the answer card, so a one-line
/// reply is the same pill as the question above it: same padding, and a corner
/// that is half the bubble's height instead of the flatter menu radius.
enum ChatBubbleChrome {
    static let horizontalPad: CGFloat = 14
    static let verticalPad: CGFloat = 8
    /// ~half a single-line bubble — `UserQuestionBubble`'s pill.
    static let pillRadius: CGFloat = 16.5
    static let cardRadius: CGFloat = glassCardRadius
    /// Cards at or under this height are a pill. Searching / a one-line answer
    /// land here; a wrapped reply goes over and uses `cardRadius`.
    static let pillHeight: CGFloat = 44

    static func radius(forHeight height: CGFloat) -> CGFloat {
        guard height > 0 else { return pillRadius }
        return height <= pillHeight ? height / 2
            : wrappedRadius(cardRadius, pill: pillRadius, height: height)
    }

    /// A continuous corner needs about 1.53 × its radius of straight edge to
    /// ease into, and two corners share the bubble's height. A radius near half
    /// the height leaves no room for that, and the corner is drawn as an arc.
    /// So a wrapped bubble's radius starts at the pill's and grows with the
    /// height up to `full`.
    static func wrappedRadius(_ full: CGFloat, pill: CGFloat, height: CGFloat) -> CGFloat {
        min(full, max(pill, height / 3.06))
    }

    /// A glass bubble (`chatBubbleGlass`) is roomier, and rounder once it wraps.
    static let glassHorizontalPad: CGFloat = 16
    static let glassVerticalPad: CGFloat = 11
    static let glassCardRadius: CGFloat = 26

    static func glassRadius(forHeight height: CGFloat) -> CGFloat {
        guard height > 0 else { return glassPillRadius }
        return height <= pillHeight + (glassVerticalPad - verticalPad) * 2
            ? height / 2
            : wrappedRadius(glassCardRadius, pill: glassPillRadius, height: height)
    }

    static var glassPillRadius: CGFloat { pillRadius + glassVerticalPad - verticalPad }
}

/// The card an answer sits in: the question bubble's recipe (`UserQuestionBubble`
/// — faint white floor, hairline rim, a pill on one line and the menu radius
/// once it wraps), capped at three quarters of the column so a reply reads as a
/// message rather than the page. `visible: false` drops the chrome but keeps
/// the same view, so the card appearing under a streaming answer never rebuilds
/// what is inside it.
struct AnswerCard<Content: View>: View {
    var visible: Bool = true
    /// False keeps the three-quarter column even when the text's ideal width is
    /// narrower. The agent record needs this: its lazy trail reports the fold
    /// header as its width, and a hugging card then wraps the paragraph there.
    var hugs: Bool = true
    /// A width the content's ideal width is known to reach
    /// (`FractionWidthLayout.idealAtLeast`).
    var idealAtLeast: CGFloat = 0
    /// False hides only the fill and border; width and padding stay, so the
    /// content does not move when the chrome fades back in.
    var chrome: Bool = true
    /// True for content that carries its own box, such as a table: no fill,
    /// border or padding, so the box is not drawn inside a second one.
    var bare: Bool = false
    /// The compact pointer-side card: no bubble at all. No fill, border or
    /// padding, and the text runs the card's full column instead of hugging a
    /// three-quarter one — an unboxed answer left at a bubble's width would wrap
    /// for a box that is no longer there.
    var flat: Bool = false
    /// Quiet hover timestamp shown beside the bubble's bottom-right corner.
    var timestamp: Date? = nil
    @ViewBuilder let content: Content
    @State private var cardHeight: CGFloat = 0
    @Environment(\.cardWidthFraction) private var widthFraction
    @Environment(\.chatBubbleGlass) private var glass
    @Environment(\.colorScheme) private var colorScheme

    private var radius: CGFloat {
        guard visible else { return 0 }
        return glass ? ChatBubbleChrome.glassRadius(forHeight: cardHeight)
            : ChatBubbleChrome.radius(forHeight: cardHeight)
    }

    var body: some View {
        if glass {
            glassBody
        } else {
            panelBody
        }
    }

    /// On the desktop the card is always a glass bubble: a wait line or the
    /// typing dots with no bubble around them would sit on the wallpaper. They
    /// are laid out for the chrome-less card (pulled left by the side padding),
    /// so that card gets the padding back.
    private var glassBody: some View {
        let pad = visible && !bare && !flat
        let showsGlass = pad
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let innerMetrics: AnswerCardInnerMetrics? = pad
            ? AnswerCardInnerMetrics(
                radius: max(Tokens.Radius.inset, radius - ChatBubbleChrome.glassVerticalPad),
                horizontalOutset: ChatBubbleChrome.glassHorizontalPad - ChatBubbleChrome.glassVerticalPad
            )
            : nil
        return FractionWidthLayout(fraction: visible && !flat ? widthFraction : 1,
                                   hugs: visible && hugs && !flat, idealAtLeast: idealAtLeast) {
            content
                .environment(\.chatBubbleGlass, !showsGlass)
                .environment(\.answerCardInnerMetrics, innerMetrics)
                .padding(.leading, pad && !chrome ? ChatBubbleChrome.horizontalPad : 0)
                .padding(.horizontal, pad ? ChatBubbleChrome.glassHorizontalPad : 0)
                .padding(.vertical, pad ? ChatBubbleChrome.glassVerticalPad : 0)
                .background { if pad { MessageFlashFill(radius: radius) } }
                .modifier(OptionalSmokedGlass(radius: radius, on: showsGlass))
                .contentShape(shape)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    cardHeight = $0
                }
        }
    }

    private var panelBody: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let pad = visible && !bare && !flat
        let innerMetrics: AnswerCardInnerMetrics? = pad
            ? AnswerCardInnerMetrics(
                radius: max(Tokens.Radius.inset, radius - ChatBubbleChrome.verticalPad),
                horizontalOutset: ChatBubbleChrome.horizontalPad - ChatBubbleChrome.verticalPad
            )
            : nil
        return FractionWidthLayout(fraction: visible && !flat ? widthFraction : 1,
                            hugs: visible && hugs && !flat, idealAtLeast: idealAtLeast) {
            content
                .environment(\.answerCardInnerMetrics, innerMetrics)
                .padding(.horizontal, pad ? ChatBubbleChrome.horizontalPad : 0)
                .padding(.vertical, pad ? ChatBubbleChrome.verticalPad : 0)
                .background { if pad { MessageFlashFill(radius: radius) } }
                .background {
                    AnswerBubbleBackground(shape: shape, on: pad)
                        .opacity(chrome && pad ? 1 : 0)
                        .animation(.easeOut(duration: 0.2), value: chrome)
                }
                .contentShape(shape)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    cardHeight = $0
                }
        }
    }
}

/// The glass bubble's surface, or none (a table carries its own box). One view
/// type either way, so a card gaining its chrome does not rebuild its text.
/// The reply bubble's panel fill: near-black glass, a top sheen and a white
/// rim. Notchi's reaction chips wear it too (`ReactionChip`). `on` false
/// draws nothing (a bubble with no chrome).
struct AnswerBubbleBackground<S: InsettableShape>: View {
    let shape: S
    var on: Bool = true
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var look = AppearanceStore.shared

    var body: some View {
        shape
            .fill(colorScheme == .dark
                ? look.palette.dark(0.115, 0.115, 0.122).opacity(on ? 0.38 : 0)
                : (look.palette.isOriginal ? Color(white: 0.985) : GlassMaterial.opaqueLight).opacity(on ? 0.60 : 0))
            .overlay(
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(on ? (colorScheme == .dark ? 0.05 : 0.35) : 0),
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
                        colors: on
                            ? (colorScheme == .dark
                                ? [Color.white.opacity(0.18), Color.white.opacity(0.06)]
                                : [Color.white.opacity(0.90), Color.black.opacity(0.08)])
                            : [.clear, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.85
                )
            )
            .shadow(color: .black.opacity(on ? (colorScheme == .dark ? 0.18 : 0.05) : 0), radius: 8, y: 3)
    }
}

struct OptionalSmokedGlass: ViewModifier {
    let radius: CGFloat
    let on: Bool

    func body(content: Content) -> some View {
        content.background {
            if on { Color.clear.smokedGlass(radius: radius) }
        }
    }
}

/// Quiet timestamp shown beside a message bubble's bottom-right corner on hover.
/// When the bubble leaves enough room to its right inside the enclosing scroll
/// view, the timestamp sits cleanly beside the trailing edge as plain text.
/// When a wide bubble would push the timestamp past the trailing edge, it
/// switches to a Liquid Glass capsule perched on the bubble's bottom-right
/// corner so it never clips.
struct BubbleHoverTimestamp: ViewModifier {
    let date: Date?
    var enabled: Bool = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatBubbleGlass) private var glass
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { over in
                guard date != nil, enabled else {
                    if hovering { hovering = false }
                    return
                }
                withAnimation(.easeOut(duration: Tokens.hoverFade)) {
                    hovering = over
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let date, hovering, enabled {
                    let label = messageTimeStamp(date)
                    // On the bubble's trailing corner when the bubble is wider
                    // than the pill. Under a narrower bubble ("在"), trailing
                    // put the pill past the bubble's leading edge, where the
                    // list's clip cut it off; it starts at that edge instead.
                    ViewThatFits(in: .horizontal) {
                        timestampPill(for: label)
                        timestampPill(for: label)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                        .offset(y: 7)
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottomTrailing)))
                        .allowsHitTesting(false)
                }
            }
    }

    private func timestampPill(for label: String) -> some View {
        TimestampPill(label: label)
    }
}

/// The hover timestamp's capsule (`BubbleHoverTimestamp`); `NativeMessageRow`
/// draws the same one.
struct TimestampPill: View {
    let label: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = Capsule(style: .continuous)
        let isLight = colorScheme == .light
        return Text(label)
            .sfFont(Tokens.TypeSize.caption, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(Tokens.text3)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                // Painted translucent capsule rather than live `.glassEffect`:
                // bubbles live inside a `.scrollEdgeFade`-masked ScrollView over
                // the panel's own Liquid Glass, and mounting/unmounting backdrop
                // glass on every hover while scrolling stalls WindowServer.
                shape.fill(isLight ? Color.white.opacity(0.82) : Color(white: 0.14, opacity: 0.88))
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: isLight
                            ? [.white.opacity(0.75), .black.opacity(0.08)]
                            : [.white.opacity(0.28), .white.opacity(0.07)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .shadow(color: .black.opacity(isLight ? 0.10 : 0.22), radius: 3, y: 1)
    }
}

/// Offers its one child a fraction of the proposed width and pins it to the
/// leading edge; the layout itself still takes the full width so the row it
/// sits in keeps its alignment. With `hugs`, the child gets its ideal width
/// instead when that is narrower, so a short answer's card ends at its text.
struct FractionWidthLayout: Layout {
    let fraction: CGFloat
    var hugs: Bool = false
    /// The child stands at the trailing edge of the width it is given
    /// (`ownMessagesTrailing`).
    var trailing: Bool = false
    /// A width the child's ideal width is known to reach. Once it reaches the
    /// limit the child gets the limit and its ideal width is never measured.
    var idealAtLeast: CGFloat = 0

    /// The child's ideal width, measured at most once per change of the child
    /// rather than on every sizing and placing pass, and only when it can be
    /// narrower than the limit: an answer card's text measured at an unlimited
    /// width is the costliest layout in a long thread.
    final class Ideal {
        var width: CGFloat?
        var measured = false
    }

    func makeCache(subviews: Subviews) -> Ideal { Ideal() }

    func updateCache(_ cache: inout Ideal, subviews: Subviews) {
        cache = Ideal()
    }

    private func childWidth(available: CGFloat?, subviews: Subviews, cache: Ideal) -> CGFloat? {
        guard let available else { return nil }
        let limit = available * fraction
        guard hugs, idealAtLeast < limit, let child = subviews.first else { return limit }
        if !cache.measured {
            cache.width = child.sizeThatFits(.unspecified).width
            cache.measured = true
        }
        guard let ideal = cache.width else { return limit }
        return min(ideal, limit)
    }

    /// A width `source`'s longest line is sure to reach when laid out on one
    /// line at `fontSize`: wide (CJK) characters at 0.9em and other letters and
    /// digits at 0.2em, below the narrowest system glyphs. Link targets and
    /// math, which render shorter than they are written, are not counted.
    static func minimumLineWidth(_ source: String, fontSize: CGFloat) -> CGFloat {
        var widest: CGFloat = 0
        for line in source.split(separator: "\n", omittingEmptySubsequences: true) {
            var width: CGFloat = 0
            var skip: Character?
            var previous: Character?
            for character in line {
                defer { previous = character }
                if let end = skip {
                    if character == end { skip = nil }
                    continue
                }
                if character == "(" && previous == "]" { skip = ")"; continue }
                if character == "$" { skip = "$"; continue }
                guard let scalar = character.unicodeScalars.first else { continue }
                if Self.isWide(scalar.value) {
                    width += 0.9
                } else if character.isLetter || character.isNumber {
                    width += 0.2
                }
            }
            widest = max(widest, width)
        }
        return widest * fontSize
    }

    private static func isWide(_ v: UInt32) -> Bool {
        (0x1100...0x115F).contains(v) || (0x2E80...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE4F).contains(v) || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v) || (0x20000...0x3FFFD).contains(v)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Ideal) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(ProposedViewSize(width: childWidth(available: proposal.width,
                                                                         subviews: subviews, cache: cache),
                                                       height: proposal.height))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout Ideal) {
        guard let child = subviews.first else { return }
        child.place(at: trailing ? CGPoint(x: bounds.maxX, y: bounds.minY) : bounds.origin,
                    anchor: trailing ? .topTrailing : .topLeading,
                    proposal: ProposedViewSize(width: childWidth(available: bounds.width,
                                                                 subviews: subviews, cache: cache),
                                               height: bounds.height))
    }
}

/// The `ask_user` question and every confirmation (`awaitUserChoice`): the
/// model paused mid-answer and the round is suspended until the user picks (or
/// walks away and the wait times out).
///
/// Drawn as a message in the conversation: the question in an answer bubble,
/// the choices under it as reply lines, the same line `result.continue` uses.
struct UserQuestionCard: View {
    let question: NotchModel.PendingUserQuestion
    /// The answer card's text size, so the question reads at the same size as
    /// the reply it sits in.
    var font: CGFloat = Tokens.TypeSize.stepDown(Tokens.TypeSize.reading)
    /// The pointer-side window's unboxed answers (`AnswerCard.flat`).
    var flat: Bool = false
    /// Called with the option's text when the user picks it.
    var choose: (String) -> Void
    /// What the user types into a credential card's hidden fields.
    @State private var secrets: [String: String] = [:]

    /// The question on the first line, then any detail lines (a command, the
    /// settings that will change), each its own paragraph.
    private var lines: [String] {
        question.question
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AnswerCard(flat: flat) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .sfFont(font)
                            .foregroundStyle(Tokens.text1)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // A credential card: one hidden field per name, the
                    // settings page's own input. The last option stages what
                    // was typed.
                    if !question.secureFields.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(question.secureFields, id: \.self) { field in
                                SettingsTextField(
                                    placeholder: field,
                                    text: Binding(get: { secrets[field] ?? "" },
                                                  set: { secrets[field] = $0 }),
                                    secure: true)
                            }
                        }
                        .frame(maxWidth: 300)
                        .padding(.top, 4)
                    }
                }
            }
            if question.inlineOptions {
                HStack(spacing: 8) {
                    ForEach(Array(question.options.enumerated()), id: \.element) { index, option in
                        AnswerLineButton(title: option, font: font) { pick(option, at: index) }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(question.options.enumerated()), id: \.element) { index, option in
                        AnswerLineButton(title: option, font: font) { pick(option, at: index) }
                    }
                }
            }
        }
    }

    private func pick(_ option: String, at index: Int) {
        if !question.secureFields.isEmpty, index == question.options.count - 1 {
            CredentialVault.stage(question.id, values: secrets)
        }
        choose(option)
    }
}

private struct ThreadSearchHighlightKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// The ⌘F query on the conversation, highlighted wherever text shows it.
    var threadSearchHighlight: String? {
        get { self[ThreadSearchHighlightKey.self] }
        set { self[ThreadSearchHighlightKey.self] = newValue }
    }
}

private struct ChatBubbleGlassKey: EnvironmentKey {
    static let defaultValue = false
}

/// Clips above and below a view but not at its sides, so a nested well
/// outset past the text column (`CodeBlockView`) keeps its left and right edges.
struct VerticalClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -1_000, dy: 0))
    }
}

struct AnswerCardInnerMetrics: Equatable {
    /// Concentric continuous corner radius (`outerRadius - uniformInset`).
    let radius: CGFloat
    /// Extra horizontal padding the outer card carries over its vertical
    /// padding (`hPad - vPad`). Outsetting a nested well by this amount gives
    /// it equal inset on all four sides so its corners are truly concentric.
    let horizontalOutset: CGFloat
}

private struct AnswerCardInnerMetricsKey: EnvironmentKey {
    static let defaultValue: AnswerCardInnerMetrics? = nil
}

extension EnvironmentValues {
    /// The bubbles sit on nothing but the desktop (`MenuBarChat`): each one
    /// wears its own smoked glass instead of the faint fill it has on the panel.
    var chatBubbleGlass: Bool {
        get { self[ChatBubbleGlassKey.self] }
        set { self[ChatBubbleGlassKey.self] = newValue }
    }

    /// Concentric geometry for nested wells (e.g. `CodeBlockView`) inside an
    /// enclosing `AnswerCard` bubble.
    var answerCardInnerMetrics: AnswerCardInnerMetrics? {
        get { self[AnswerCardInnerMetricsKey.self] }
        set { self[AnswerCardInnerMetricsKey.self] = newValue }
    }
}

private struct OwnMessagesTrailingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The user's own messages stand at the column's trailing edge, as in a
    /// chat app. The Notchi window sets it; its column is wide enough for the
    /// two sides to read as two people.
    var ownMessagesTrailing: Bool {
        get { self[OwnMessagesTrailingKey.self] }
        set { self[OwnMessagesTrailingKey.self] = newValue }
    }
}

private struct CardWidthFractionKey: EnvironmentKey {
    static let defaultValue: CGFloat = 3.0 / 4.0
}

extension EnvironmentValues {
    /// The share of the thread's width a bubble or answer card may take. The
    /// side page's narrow column sets it higher.
    var cardWidthFraction: CGFloat {
        get { self[CardWidthFractionKey.self] }
        set { self[CardWidthFractionKey.self] = newValue }
    }
}

/// Renders inline `**bold**` markdown into styled text.
struct InlineMarkdownText: View {
    let raw: String
    /// Colour for surviving links. Defaults to primary ink so links read in the
    /// same white family as the body text — on our dark glass the stock system
    /// blue is both illegible and off-palette, so links are styled as ink +
    /// underline (the underline, not a colour shift, is what marks them tappable).
    var linkColor: Color = Tokens.text1
    @Environment(\.threadSearchHighlight) private var highlight
    init(_ raw: String, linkColor: Color = Tokens.text1) {
        self.raw = raw
        self.linkColor = linkColor
    }

    var body: some View {
        Text(attributed)
    }

    /// One line's parsed text, minus the caller's colour — the cacheable half.
    /// `spans` are the surviving links as (character offset, length) pairs rather
    /// than `AttributedString.Index` ranges, so they stay valid when re-applied to
    /// a copy that's being mutated.
    private final class Parsed {
        let text: AttributedString
        let spans: [(offset: Int, length: Int)]
        init(text: AttributedString, spans: [(offset: Int, length: Int)]) {
            self.text = text
            self.spans = spans
        }
    }

    /// Memoized inline parse, keyed on the raw line. Every line of an answer runs
    /// `AttributedString(markdown:)` (a full cmark parse) plus an `NSDataDetector`
    /// sweep for bare URLs — and the same line is parsed by every mounted copy of
    /// the turn: the visible thread, the progressive-blur overlay copy, and again
    /// on every reopen of the same record from Recent. On a long agent transcript
    /// that was hundreds of parses on the main thread per open. One entry per
    /// distinct line collapses all of them to the first. Colour is applied after
    /// the lookup, so the same cached line serves every call site's `linkColor`.
    private static let parseCache: NSCache<NSString, Parsed> = {
        let cache = NSCache<NSString, Parsed>()
        cache.countLimit = 512
        return cache
    }()

    /// The cached inline parse of `raw`, links marked but not yet painted
    /// (`MessageText` paints them in AppKit). Safe off the main thread.
    static func inlineParse(_ raw: String) -> AttributedString { parsed(raw).text }

    /// Caps single-paragraph `NSDataDetector` / regex scanning and cmark parsing
    /// so pathological multi-kilobyte blobs or ultra-long URLs cannot freeze layout.
    static let detectorCharLimit = 4_000
    private static let markdownCharLimit = 12_000

    private static func parsed(_ raw: String) -> Parsed {
        let key = raw as NSString
        if let hit = parseCache.object(forKey: key) { return hit }

        if raw.count > markdownCharLimit {
            let result = Parsed(text: AttributedString(raw), spans: [])
            parseCache.setObject(result, forKey: key)
            return result
        }

        // Inline `$…$` / `\(…\)` math converts to Unicode glyphs BEFORE the
        // markdown parse — by the time SwiftUI reads the line, `x^2` is already
        // `x²` and any character surviving conversion that markdown would
        // reinterpret (`*`, `_`, …) is escaped.
        let source = MarkdownParser.escapingLoneTildes(MathTypeset.inline(raw))
        var text: AttributedString
        // SwiftUI's built-in inline-markdown parsing covers **bold**, *italic*,
        // and `code` — exactly the subset we need.
        if var parsed = MarkdownParser.parseInline(source) {
            // The markdown parser also turns `[label](url)` into a tappable link.
            // The answer text comes from an LLM endpoint we don't fully trust, so a
            // rogue/compromised backend could embed `[ok](file:///…)` or a custom
            // scheme that fires on click. Allow only http/https — real web links the
            // user can open — and strip every other `.link` run (keep its styling,
            // drop the clickable URL), so file:// and custom schemes stay inert.
            let links = parsed.runs.compactMap { $0.link == nil ? nil : $0.range }
            for range in links {
                let scheme = parsed[range].link?.scheme?.lowercased()
                if scheme != "http" && scheme != "https" {
                    parsed[range].link = nil
                }
            }
            if raw.count <= detectorCharLimit {
                autolink(&parsed)
                AnswerLinks.link(&parsed)
                AnswerLinks.colorSwatches(&parsed)
            }
            text = parsed
        } else {
            var plain = AttributedString(source)
            if raw.count <= detectorCharLimit {
                autolink(&plain)
                AnswerLinks.link(&plain)
                AnswerLinks.colorSwatches(&plain)
            }
            text = plain
        }

        // Surviving links, as offsets — the caller paints them (see `attributed`).
        let chars = text.characters
        let spans = text.runs.compactMap { run -> (offset: Int, length: Int)? in
            guard run.link != nil else { return nil }
            return (offset: chars.distance(from: text.startIndex, to: run.range.lowerBound),
                    length: chars.distance(from: run.range.lowerBound, to: run.range.upperBound))
        }

        let result = Parsed(text: text, spans: spans)
        parseCache.setObject(result, forKey: key)
        return result
    }

    private var attributed: AttributedString {
        let hit = Self.parsed(raw)
        let base = hit.text
        let links = hit.spans
        let query = highlight?.trimmingCharacters(in: .whitespaces) ?? ""
        // The overwhelmingly common case: no links and no search, so the
        // cached line is already finished and nothing is copied or mutated.
        guard !links.isEmpty || !query.isEmpty else { return base }
        // Links get our ink colour + an underline instead of the stock blue, which
        // is illegible on the dark glass. Offsets are recomputed against the copy
        // each time: setting attributes never changes the character count, so they
        // stay exact across the loop's own mutations.
        var out = base
        for span in links {
            let start = out.index(out.startIndex, offsetByCharacters: span.offset)
            let end = out.index(start, offsetByCharacters: span.length)
            out[start..<end].foregroundColor = linkColor
            out[start..<end].underlineStyle = .single
        }
        if !query.isEmpty {
            var from = out.startIndex
            while from < out.endIndex,
                  let found = out[from..<out.endIndex].range(of: query, options: .caseInsensitive) {
                out[found].backgroundColor = Color.yellow.opacity(0.35)
                from = found.upperBound
            }
        }
        return out
    }

    private static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Link the bare URLs the model writes as plain prose — a translated line
    /// ending in `meta.com/thefutureisfor` carries no markdown, so without this
    /// it renders as dead text. Same scheme gate as `[label](url)`: only
    /// http/https survive, so `mailto:` and friends stay inert.
    ///
    /// Marks the `.link` only — colour and underline are painted by `attributed`
    /// after the cache lookup, so one cached parse serves every `linkColor`.
    private static func autolink(_ attributed: inout AttributedString) {
        guard let detector = Self.linkDetector else { return }
        let plain = String(attributed.characters)
        guard !plain.isEmpty else { return }
        let full = NSRange(plain.startIndex..<plain.endIndex, in: plain)
        for match in detector.matches(in: plain, options: [], range: full) {
            guard let matched = Range(match.range, in: plain),
                  let (found, url) = trimmedLink(plain, matched),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else { continue }
            let offset = plain.distance(from: plain.startIndex, to: found.lowerBound)
            let length = plain.distance(from: found.lowerBound, to: found.upperBound)
            let start = attributed.index(attributed.startIndex, offsetByCharacters: offset)
            let end = attributed.index(start, offsetByCharacters: length)
            let range = start..<end
            // Leave alone anything the markdown pass already claimed — an
            // explicit `[label](url)` link, or a `code` span (a URL inside
            // backticks is being shown, not offered).
            let claimed = attributed[range].runs.contains {
                $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true
            }
            guard !claimed else { continue }
            attributed[range].link = url
        }
    }

    /// The match cut at `MarkdownParser.autolinkEnd`.
    private static func trimmedLink(_ text: String, _ range: Range<String.Index>)
        -> (Range<String.Index>, URL)? {
        let end = MarkdownParser.autolinkEnd(text, range)
        let found = range.lowerBound..<end
        guard !found.isEmpty, let url = URL(string: String(text[found])) else { return nil }
        return (found, url)
    }
}

// MARK: - Local paths and dates in answers

/// Links the app adds to an answer's text itself (never taken from the
/// model's markdown, whose non-web links are stripped): a path to a file or
/// folder that exists on this Mac (`notchi-reveal:`, shown in Finder) and a
/// date from today on (`notchi-date:`, a menu to file it as a reminder or an
/// event). `LinkGate.open` routes both here.
enum AnswerLinks {
    static let revealScheme = "notchi-reveal"
    static let dateScheme = "notchi-date"

    private static let pathPattern = try? NSRegularExpression(
        pattern: #"(?:(?<![\w/.])|(?<=file://))(~|/(?:Users|Applications|Volumes|private|tmp|opt|Library))(/[^\s`'"<>()（）,，。；;、]+)+/?"#)
    private static let dateDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.date.rawValue)
    /// Words that say a matched date carries a time of day.
    private static let timeWords = #"\d[:：]\d|点|點|am\b|pm\b|上午|下午|晚上|中午|早上|凌晨|noon|o'clock"#

    static func link(_ text: inout AttributedString) {
        let plain = String(text.characters)
        guard !plain.isEmpty else { return }
        let full = NSRange(plain.startIndex..<plain.endIndex, in: plain)
        func mark(_ range: NSRange, _ url: URL, allowCode: Bool) {
            guard let found = Range(range, in: plain) else { return }
            let offset = plain.distance(from: plain.startIndex, to: found.lowerBound)
            let length = plain.distance(from: found.lowerBound, to: found.upperBound)
            let start = text.index(text.startIndex, offsetByCharacters: offset)
            let end = text.index(start, offsetByCharacters: length)
            let claimed = text[start..<end].runs.contains {
                $0.link != nil || (!allowCode && $0.inlinePresentationIntent?.contains(.code) == true)
            }
            guard !claimed else { return }
            text[start..<end].link = url
        }
        // Paths are often written in `code`; they are still the user's files.
        if plain.contains("/") {
            for match in pathPattern?.matches(in: plain, range: full) ?? [] {
                let raw = (plain as NSString).substring(with: match.range)
                let path = (raw as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: path) else { continue }
                var parts = URLComponents()
                parts.scheme = revealScheme
                parts.path = path
                if let url = parts.url { mark(match.range, url, allowCode: true) }
            }
        }
        let startOfToday = Calendar.current.startOfDay(for: Date())
        for match in dateDetector?.matches(in: plain, range: full) ?? [] {
            guard let date = match.date, date >= startOfToday, match.range.length >= 2 else { continue }
            let said = (plain as NSString).substring(with: match.range)
            // "明天 15:00", "10 月 20 日" — not a bare "明天" or "tomorrow",
            // which answers say all the time.
            guard said.rangeOfCharacter(from: .decimalDigits) != nil else { continue }
            let timed = said.range(of: timeWords, options: [.regularExpression, .caseInsensitive]) != nil
            let line = plain.count > 120 ? String(plain.prefix(120)) : plain
            var parts = URLComponents()
            parts.scheme = dateScheme
            parts.path = "/"
            parts.queryItems = [URLQueryItem(name: "t", value: String(Int(date.timeIntervalSince1970))),
                                URLQueryItem(name: "timed", value: timed ? "1" : "0"),
                                URLQueryItem(name: "line", value: line)]
            if let url = parts.url { mark(match.range, url, allowCode: false) }
        }
    }

    private static let colorPattern = try? NSRegularExpression(
        pattern: #"(?<![\w&#])#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{3})(?![\w])|rgba?\(\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}\s*(?:,\s*[\d.]+\s*)?\)"#)

    /// A small square in the colour before each colour value an answer
    /// writes — `#FF6600`, `#F60`, `rgb(255, 102, 0)`. A three-digit value
    /// made only of digits reads as a number (`#123`), so it gets none.
    static func colorSwatches(_ text: inout AttributedString) {
        let plain = String(text.characters)
        guard plain.contains("#") || plain.contains("rgb") else { return }
        let ns = plain as NSString
        let matches = colorPattern?.matches(in: plain, range: NSRange(location: 0, length: ns.length)) ?? []
        for match in matches.reversed() {
            let raw = ns.substring(with: match.range)
            guard let color = parseColor(raw), let found = Range(match.range, in: plain) else { continue }
            let offset = plain.distance(from: plain.startIndex, to: found.lowerBound)
            var swatch = AttributedString("■ ")
            swatch.foregroundColor = color
            text.insert(swatch, at: text.index(text.startIndex, offsetByCharacters: offset))
        }
    }

    private static func parseColor(_ raw: String) -> Color? {
        if raw.hasPrefix("#") {
            var hex = String(raw.dropFirst())
            if hex.count == 3 {
                guard hex.contains(where: { $0.isLetter }) else { return nil }
                hex = hex.map { "\($0)\($0)" }.joined()
            }
            guard let value = UInt32(hex, radix: 16) else { return nil }
            return Color(red: Double((value >> 16) & 0xFF) / 255,
                         green: Double((value >> 8) & 0xFF) / 255,
                         blue: Double(value & 0xFF) / 255)
        }
        let numbers = raw.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Double($0) }
        guard numbers.count >= 3, numbers[0...2].allSatisfy({ $0 <= 255 }) else { return nil }
        return Color(red: numbers[0] / 255, green: numbers[1] / 255, blue: numbers[2] / 255,
                     opacity: numbers.count > 3 ? min(numbers[3], 1) : 1)
    }

    /// Handles one of the links above; false for any other URL.
    @MainActor
    static func open(_ url: URL) -> Bool {
        switch url.scheme {
        case revealScheme:
            let path = url.path
            if FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
            return true
        case dateScheme:
            showDateMenu(url)
            return true
        default:
            return false
        }
    }

    /// Shows a line under the input: whether a date from the menu below was
    /// filed. Set by `NotchModel`.
    @MainActor static var report: ((String) -> Void)?

    /// A toast for a date filed from the menu: what was filed, when, and View
    /// to open the app it went to.
    @MainActor
    private static func toastFiled(_ headline: String, title: String, date: Date?, timed: Bool = true, app: String) {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if let date {
            parts.append(timed ? date.formatted(date: .abbreviated, time: .shortened)
                               : date.formatted(date: .abbreviated, time: .omitted))
        }
        GlassToastCenter.shared.show(GlassToastItem(
            title: headline,
            description: parts.joined(separator: ", "),
            actionLabel: L("toast.view"),
            action: { NSWorkspace.shared.open(URL(fileURLWithPath: app)) }))
    }

    /// Dates filed from the menu since launch, by line, moment and whether
    /// it was timed, so a second click does not file a duplicate.
    @MainActor private static var filedReminders: Set<String> = []
    @MainActor private static var filedEvents: Set<String> = []

    /// File the clicked date: a reminder at that moment, or a one-hour event
    /// (all day when no time was said). The title is the line it came from.
    @MainActor
    private static func showDateMenu(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let seconds = value("t").flatMap(Double.init) else { return }
        let date = Date(timeIntervalSince1970: seconds)
        let timed = value("timed") == "1"
        let title = MarkdownParser.plainText(value("line") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The same line filed again is not filed twice: on 2026-12-08 one
        // line became four calendar events and two reminders, and each sent
        // its own proactive message. A repeat shows the same toast.
        let filedKey = "\(title)|\(Int(seconds))|\(timed)"
        let runReminder = {
            if filedReminders.contains(filedKey) {
                toastFiled(L("feedback.addedReminders", ""), title: title, date: timed ? date : nil,
                           app: "/System/Applications/Reminders.app")
                return
            }
            RemindersService.createReminder(title, due: timed ? date : nil) { result in
                switch result {
                case .success:
                    filedReminders.insert(filedKey)
                    Haptics.confirm()
                    toastFiled(L("feedback.addedReminders", ""), title: title, date: timed ? date : nil,
                               app: "/System/Applications/Reminders.app")
                case .failure(let error):
                    switch error {
                    case .permissionDenied, .noList: report?(error.errorDescription ?? L("feedback.remindersFailed"))
                    default: report?(L("feedback.remindersFailed"))
                    }
                }
            }
        }
        let runEvent = {
            if filedEvents.contains(filedKey) {
                toastFiled(L("agent.process.addedEvent"), title: title, date: date, timed: timed,
                           app: "/System/Applications/Calendar.app")
                return
            }
            let start = timed ? date : Calendar.current.startOfDay(for: date)
            let end = Calendar.current.date(byAdding: timed ? .hour : .day, value: 1, to: start) ?? start
            CalendarService.createEvent(CalendarService.Draft(title: title, start: start, end: end,
                                                              allDay: !timed, location: nil, notes: nil)) { result in
                switch result {
                case .success:
                    filedEvents.insert(filedKey)
                    Haptics.confirm()
                    toastFiled(L("agent.process.addedEvent"), title: title, date: date, timed: timed,
                               app: "/System/Applications/Calendar.app")
                case .failure(.permissionDenied):
                    report?(L("calendar.error.permission"))
                case .failure:
                    report?(L("feedback.calendarFailed"))
                }
            }
        }
        LiquidGlassContextMenuPanel.show(entries: [
            .item(title: L("answerDate.reminder"), systemImage: "checklist", action: runReminder),
            .item(title: L("answerDate.event"), systemImage: "calendar", action: runEvent),
        ])
    }
}

// MARK: - Block-level markdown

/// One parsed block of an answer. We intentionally support only the block kinds
/// an in-notch assistant actually produces — headings, lists (nested via
/// `indent`, including GFM task items), block quotes, fenced code blocks,
/// GFM tables, and horizontal rules — plus plain paragraphs. Everything else
/// falls through to a paragraph, so unknown syntax still reads cleanly rather
/// than breaking. Inline `**bold**` / `*italic*` / `code` is handled per-line by
/// `InlineMarkdownText`; code blocks render verbatim without inline parsing.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    /// `indent` is the nesting depth (0 = top level) of a list item, derived
    /// from the line's leading whitespace.
    case bullet(text: String, indent: Int)
    case ordered(number: Int, text: String, indent: Int)
    /// A GFM task item — `- [ ] text` / `- [x] text`.
    case task(done: Bool, text: String, indent: Int)
    /// A `>` block quote. Contiguous quoted lines collapse into one block;
    /// `text` keeps their newlines so the quote reads as a single island.
    case quote(text: String)
    case paragraph(text: String)
    case code(language: String?, text: String)
    /// A GitHub-flavoured pipe table. `header` is the first row; `rows` are the
    /// body rows below the `|---|` separator. Every row is normalised to
    /// `header.count` cells (short rows padded, long rows truncated) so the grid
    /// is always rectangular. Cell text keeps its inline markdown.
    case table(header: [String], rows: [[String]])
    /// A display-math island — `$$…$$` / `\[…\]` opening its own line, or a
    /// ```math fence. `text` is the raw LaTeX between the delimiters; rendering
    /// converts it to Unicode via `MathTypeset` (a glyph translation, not a
    /// math engine, in keeping with the no-library rule).
    case math(text: String)
    /// A `![alt](url)` reference lifted out of its line — rendered as an inline
    /// image island, downloaded on first sight (http/https only; see
    /// `AnswerMediaLoader`).
    case image(alt: String, url: String)
    /// A reference to a `.pdf` URL — either image syntax or a `[label](….pdf)`
    /// link standing alone on its line. Rendered as a first-page preview island
    /// via PDFKit; tapping opens the document.
    case pdf(title: String, url: String)
    case divider
}

/// A line-based markdown parser. Deliberately tiny: it walks the answer line by
/// line and classifies each non-empty line as a heading (`#`…`######`), an
/// unordered item (`-`, `*`, `+`, with `- [ ]`/`- [x]` task variants), an
/// ordered item (`1.`, `2)`), a block-quote line (`>`), a horizontal rule
/// (`---` / `***` / `___`), or a paragraph. List items keep a nesting depth
/// derived from their leading whitespace; contiguous `>` lines merge into one
/// quote block. Fenced code blocks (``` `…` ```) span multiple lines and capture
/// their content verbatim — including blank lines — until the closing fence.
/// No nesting beyond that, in keeping with the app's minimalism (no markdown
/// library).
enum MarkdownParser {
    /// Memoized `parse`. A streaming answer's growing source is rendered by
    /// several sibling copies of the same turn at once — the visible thread,
    /// NotchBody's hidden height probe, the progressive-blur overlay copies —
    /// and SwiftUI can re-evaluate each body more than once per update; without
    /// a cache every evaluation re-runs the full line-by-line parse of the whole
    /// accumulated answer. One cache entry per distinct source collapses all
    /// of that to a single parse. NSCache is thread-safe and purges under
    /// memory pressure; the count limit bounds the streaming case, where each
    /// ~33ms flush is a new (one chunk longer) key that's never seen again.
    ///
    /// The limit has to clear a whole *record*, not just one answer: a reopened
    /// agent run stacks a separate source per narration entry per round, and at
    /// 32 a long transcript evicted its own earlier blocks before the sibling
    /// copies (blur overlay, a second body pass) could hit them — so every copy
    /// re-parsed from scratch. 256 covers the longest trail we cap at.
    private static let parseCache: NSCache<NSString, ParsedBlocks> = {
        let cache = NSCache<NSString, ParsedBlocks>()
        cache.countLimit = 256
        return cache
    }()

    /// NSCache values must be objects; a one-field box over the parsed blocks.
    private final class ParsedBlocks {
        let blocks: [MarkdownBlock]
        init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
    }

    static func parseCached(_ source: String) -> [MarkdownBlock] {
        let key = source as NSString
        if let hit = parseCache.object(forKey: key) { return hit.blocks }
        let blocks = parseStreaming(source)
        parseCache.setObject(ParsedBlocks(blocks), forKey: key)
        return blocks
    }

    // MARK: Streaming: parse only what changed

    /// A parse kept for the next, longer version of the same text. `safeOffset`
    /// is the UTF-8 offset of a line where parsing can restart, and
    /// `safeBlockCount` how many blocks lie before it.
    private struct Checkpoint {
        let source: String
        let blocks: [MarkdownBlock]
        let safeOffset: Int
        let safeBlockCount: Int
    }

    /// A few at once, so two answers streaming side by side (the panel and a
    /// detached window) don't evict each other.
    nonisolated(unsafe) private static var checkpoints: [Checkpoint] = []
    private static let checkpointLock = NSLock()

    /// While an answer streams, each flush is the previous text plus a chunk,
    /// and re-parsing it from the first line made every flush cost more than
    /// the last (about 2 ms a flush at 20k characters, O(n²) over the answer).
    /// Blocks before the last blank line outside any fence, quote, table or
    /// math island cannot change when text is appended, so they are reused
    /// and only the text after that line is parsed again. The result is the
    /// same as `parse(source)`.
    static func parseStreaming(_ source: String) -> [MarkdownBlock] {
        checkpointLock.lock()
        let base = checkpoints.filter { source.hasPrefix($0.source) }
            .max { $0.safeOffset < $1.safeOffset }
        checkpointLock.unlock()

        let result: (blocks: [MarkdownBlock], safeOffset: Int, safeBlockCount: Int)
        if let base, base.safeOffset > 0 {
            let utf8 = source.utf8
            let start = utf8.index(utf8.startIndex, offsetBy: base.safeOffset)
            let tail = parseTracking(String(source[start...]))
            let kept = base.blocks.prefix(base.safeBlockCount)
            result = (Array(kept) + tail.blocks,
                      tail.safeOffset > 0 ? base.safeOffset + tail.safeOffset : base.safeOffset,
                      tail.safeOffset > 0 ? base.safeBlockCount + tail.safeBlockCount : base.safeBlockCount)
        } else {
            result = parseTracking(source)
        }

        checkpointLock.lock()
        checkpoints.removeAll { source.hasPrefix($0.source) }
        checkpoints.append(Checkpoint(source: source, blocks: result.blocks,
                                      safeOffset: result.safeOffset,
                                      safeBlockCount: result.safeBlockCount))
        if checkpoints.count > 4 { checkpoints.removeFirst(checkpoints.count - 4) }
        checkpointLock.unlock()
        return result.blocks
    }

    static func parse(_ source: String) -> [MarkdownBlock] {
        parseTracking(source).blocks
    }

    /// Whether `source` is one self-boxed block (a table or a connector invite
    /// card) and nothing else, so `AnswerCard` drops its outer bubble chrome.
    static func isTableOnly(_ source: String) -> Bool {
        let blocks = parseCached(source)
        guard blocks.count == 1 else { return false }
        switch blocks[0] {
        case .table:
            return true
        case .code(let language, _):
            return language?.trimmingCharacters(in: .whitespaces).lowercased() == "connector"
        default:
            return false
        }
    }

    /// The parse, plus the last point it can restart from: the line after a
    /// blank line met at the top of the loop (so outside every multi-line
    /// block), never the final line, which may still be growing.
    private static func parseTracking(_ source: String)
        -> (blocks: [MarkdownBlock], safeOffset: Int, safeBlockCount: Int) {
        var blocks: [MarkdownBlock] = []
        let lines = source.components(separatedBy: "\n")
        // UTF-8 offset of each line's start.
        var lineStart: [Int] = []
        lineStart.reserveCapacity(lines.count)
        var offset = 0
        for line in lines {
            lineStart.append(offset)
            offset += line.utf8.count + 1
        }
        var safeOffset = 0
        var safeBlockCount = 0
        var i = 0
        while i < lines.count {
            let rawLine = lines[i]
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            // Fenced code block — capture everything (including blank lines)
            // until the matching closing fence. The opening fence may carry a
            // language hint (e.g. ```swift); we keep it but don't syntax-color.
            if let lang = codeFence(line) {
                var body: [String] = []
                i += 1
                while i < lines.count {
                    let inner = lines[i]
                    if codeFence(inner.trimmingCharacters(in: .whitespaces)) != nil { break }
                    body.append(inner)
                    i += 1
                }
                // A ```math fence (GitHub's display-math fence) is math, not
                // code — everything else stays a verbatim code island (```latex
                // included: that's usually code the user wants to copy).
                if lang.lowercased() == "math" {
                    blocks.append(.math(text: body.joined(separator: "\n")))
                } else {
                    blocks.append(.code(language: lang.isEmpty ? nil : lang, text: body.joined(separator: "\n")))
                }
                i += 1
                continue
            }

            if line.isEmpty {
                if i < lines.count - 1 {
                    safeOffset = lineStart[i + 1]
                    safeBlockCount = blocks.count
                }
                i += 1
                continue
            }

            // Display math — `$$ … $$` or `\[ … \]` opening its own line. The
            // block may close on the same line or span several; an unclosed one
            // swallows the rest (mirroring code fences), so a streaming answer
            // renders its partial formula instead of raw TeX.
            if line.hasPrefix("$$") || line.hasPrefix("\\[") {
                let close = line.hasPrefix("$$") ? "$$" : "\\]"
                let rest = String(line.dropFirst(2))
                if let r = rest.range(of: close) {
                    blocks.append(.math(text: String(rest[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)))
                    // Trailing prose after the closer keeps its own paragraph.
                    let after = String(rest[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !after.isEmpty { blocks.append(.paragraph(text: after)) }
                    i += 1
                    continue
                }
                var body: [String] = rest.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [rest]
                i += 1
                while i < lines.count {
                    let inner = lines[i]
                    if let r = inner.range(of: close) {
                        let before = String(inner[..<r.lowerBound])
                        if !before.trimmingCharacters(in: .whitespaces).isEmpty { body.append(before) }
                        i += 1
                        break
                    }
                    body.append(inner)
                    i += 1
                }
                blocks.append(.math(text: body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
                continue
            }

            // Block quote — merge every contiguous `>` line into one block so a
            // multi-line quote renders as a single island (a bare `>` spacer
            // becomes a blank line inside it). Checked before table detection so
            // a quoted `|` line can't be mistaken for a table header.
            if line.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let inner = lines[i].trimmingCharacters(in: .whitespaces)
                    guard inner.hasPrefix(">") else { break }
                    quoteLines.append(quoteContent(inner))
                    i += 1
                }
                while quoteLines.first?.isEmpty == true { quoteLines.removeFirst() }
                while quoteLines.last?.isEmpty == true { quoteLines.removeLast() }
                if !quoteLines.isEmpty {
                    blocks.append(.quote(text: quoteLines.joined(separator: "\n")))
                }
                continue
            }

            // GFM pipe table: the current line plus a following `|---|:--:|`
            // separator. Detect it before the divider/heading checks so a header
            // row isn't mistaken for a paragraph and the `---` separator isn't
            // mistaken for a horizontal rule. Consumes the header, the separator,
            // and every contiguous body row.
            if i + 1 < lines.count,
               isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces)),
               line.contains("|") {
                let header = tableCells(line)
                var rows: [[String]] = []
                i += 2   // skip the header (handled) and the separator line
                while i < lines.count {
                    let bodyRaw = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !bodyRaw.isEmpty, bodyRaw.contains("|") else { break }
                    // Normalise each body row to the header's column count.
                    var cells = tableCells(bodyRaw)
                    if cells.count < header.count {
                        cells.append(contentsOf: Array(repeating: "", count: header.count - cells.count))
                    } else if cells.count > header.count {
                        cells = Array(cells.prefix(header.count))
                    }
                    rows.append(cells)
                    i += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }

            if isDivider(line) {
                blocks.append(.divider)
            } else if let (level, text) = heading(line) {
                blocks.append(.heading(level: level, text: text))
            } else if let text = bullet(line) {
                let indent = listIndent(of: rawLine)
                if let (done, rest) = taskItem(text) {
                    blocks.append(.task(done: done, text: rest, indent: indent))
                } else {
                    blocks.append(.bullet(text: text, indent: indent))
                }
            } else if let (number, text) = ordered(line) {
                blocks.append(.ordered(number: number, text: text, indent: listIndent(of: rawLine)))
            } else {
                blocks.append(contentsOf: paragraphOrMedia(line))
            }
            i += 1
        }
        return (blocks, safeOffset, safeBlockCount)
    }

    /// `` ``` `` or `` ```swift `` → optional language tag (empty string if bare).
    /// Returns `nil` for any line that isn't a fence opener/closer, so the caller
    /// can use it for both opening and closing detection.
    private static func codeFence(_ line: String) -> String? {
        guard line.hasPrefix("```") else { return nil }
        let after = line.dropFirst(3)
        // Disallow extra backticks on the same line — that's an inline `code`
        // span gone weird, not a fence.
        if after.contains("`") { return nil }
        return String(after).trimmingCharacters(in: .whitespaces)
    }

    /// `---` / `***` / `___` (3+ of the same char, optional internal spaces).
    /// Conservative: requires the line to be made up of only that marker (after
    /// stripping spaces) so a real `***bold***` paragraph isn't swallowed.
    private static func isDivider(_ line: String) -> Bool {
        let stripped = line.filter { $0 != " " }
        guard stripped.count >= 3, let first = stripped.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    /// `# Title` … `###### Title` → (level, text). Requires a space after the
    /// hashes so a bare `#tag` stays a paragraph.
    private static func heading(_ line: String) -> (Int, String)? {
        var level = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == "#", level < 6 {
            level += 1
            idx = line.index(after: idx)
        }
        guard level > 0, idx < line.endIndex, line[idx] == " " else { return nil }
        let text = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    /// `- item` / `* item` / `+ item` → text. The marker must be followed by a
    /// space, so a stray `*emphasis*` at line start isn't mistaken for a bullet.
    private static func bullet(_ line: String) -> String? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// `[ ] buy milk` / `[x] done thing` (the text of an already-matched bullet)
    /// → (done, rest). The space after the bracket is required, so `[link]`-style
    /// text at the start of a bullet isn't mistaken for a checkbox.
    private static func taskItem(_ text: String) -> (Bool, String)? {
        for (marker, done) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where text.hasPrefix(marker) {
            let rest = String(text.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { return (done, rest) }
        }
        return nil
    }

    /// Nesting depth of a list line from its leading whitespace (tab = 4 cols).
    /// Both common LLM conventions land on the same depth: 2 *or* 4 columns →
    /// level 1, 6 or 8 → level 2, … Capped so runaway indentation can't push
    /// text off the narrow panel.
    private static func listIndent(of rawLine: String) -> Int {
        var width = 0
        for ch in rawLine {
            if ch == " " { width += 1 }
            else if ch == "\t" { width += 4 }
            else { break }
        }
        return width < 2 ? 0 : min(1 + (width - 2) / 4, 4)
    }

    /// Strip the `>` marker(s) — plus the conventional space after each — from a
    /// quoted line. Nested `> >` quotes flatten into the same block.
    private static func quoteContent(_ line: String) -> String {
        var content = Substring(line)
        while content.hasPrefix(">") {
            content = content.dropFirst()
            if content.hasPrefix(" ") { content = content.dropFirst() }
        }
        return String(content)
    }

    /// A GFM table separator row: `|---|---|`, `| :--- | ---: |`, `--- | ---`,
    /// etc. Every cell must be made of only `-`, `:`, and spaces, with at least
    /// one `-`, and there must be at least one cell. Used to confirm the line
    /// *above* is a table header before we commit to table parsing.
    private static func isTableSeparator(_ line: String) -> Bool {
        guard line.contains("-") else { return false }
        let cells = tableCells(line)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            !cell.isEmpty && cell.allSatisfy { $0 == "-" || $0 == ":" } && cell.contains("-")
        }
    }

    /// Split a pipe-table row into trimmed cell strings. Tolerates an optional
    /// leading/trailing `|` (so both `| a | b |` and `a | b` work) and ignores a
    /// pipe escaped as `\|` inside a cell.
    private static func tableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    // MARK: - Media references

    /// `![alt](url)` — the alt text, then the URL (an optional `"title"` after
    /// the URL is tolerated and dropped).
    private static let imageRef = #/!\[([^\]]*)\]\(\s*(\S+?)(?:\s+"[^"]*")?\s*\)/#
    /// A `[label](url)` link standing alone on its line.
    private static let soloLink = #/^\[([^\]]+)\]\(\s*(\S+?)(?:\s+"[^"]*")?\s*\)$/#

    /// A bare http(s) URL standing alone on its line.
    private static let soloURL = #/^<?(https?://\S+?)>?$/#

    /// Turn one paragraph-shaped line into blocks, lifting media out of it:
    /// every `![alt](url)` becomes its own `.image` (or `.pdf` when the URL is
    /// a PDF) below the line's remaining text, and a lone `[label](url)` link —
    /// or a lone bare URL — pointing at an image or a PDF becomes that island
    /// too. Anything else stays one paragraph. Lifting is per-line only — images
    /// inside lists/quotes/tables keep their textual form.
    ///
    /// The link/bare-URL cases exist because models reach for a link far more
    /// readily than for `![]()` syntax: a line whose whole content is an image
    /// URL *is* the image, and showing it as a clickable string instead of the
    /// picture is never what the user wanted.
    private static func paragraphOrMedia(_ line: String) -> [MarkdownBlock] {
        // A line that is nothing but an image/PDF URL — or a Grok session-relative
        // path like `images/1.jpg` — renders as the thing itself.
        if let m = line.wholeMatch(of: soloURL) {
            let url = String(m.1)
            if isPDFURL(url) { return [.pdf(title: "", url: url)] }
            if isImageURL(url) { return [.image(alt: "", url: url)] }
        }
        if isImageURL(line) || isPDFURL(line), isLocalMediaPath(line) {
            return isPDFURL(line) ? [.pdf(title: "", url: line)] : [.image(alt: "", url: line)]
        }

        // The cheap gate: no `](` means no reference of either kind.
        guard line.contains("](") else { return [.paragraph(text: line)] }

        if let m = line.wholeMatch(of: soloLink) {
            let url = String(m.2)
            if isPDFURL(url) { return [.pdf(title: String(m.1), url: url)] }
            // A link whose target is an image file: render the image, keeping the
            // label as its alt text so the fallback chip still reads sensibly.
            if isImageURL(url) { return [.image(alt: String(m.1), url: url)] }
        }

        var text = line
        var media: [MarkdownBlock] = []
        while let m = text.firstMatch(of: imageRef) {
            let alt = String(m.1), url = String(m.2)
            media.append(isPDFURL(url) ? .pdf(title: alt, url: url) : .image(alt: alt, url: url))
            text.removeSubrange(m.range)
        }
        guard !media.isEmpty else { return [.paragraph(text: line)] }
        let rest = text.trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? media : [.paragraph(text: rest)] + media
    }

    /// Everything before the first `?` or `#`. Not `split(…)[0]`: split drops
    /// empty pieces, so a line of only `#` or `?` — a heading marker mid-stream,
    /// before its space arrives — came back empty and trapped on `[0]`.
    private static func urlPath(_ urlString: String) -> Substring {
        urlString.prefix { $0 != "?" && $0 != "#" }
    }

    /// Does the URL's path (query/fragment ignored) end in `.pdf`?
    private static func isPDFURL(_ urlString: String) -> Bool {
        urlPath(urlString).lowercased().hasSuffix(".pdf")
    }

    /// Image file types `AnswerMediaLoader` can actually decode through ImageIO.
    /// Deliberately extension-based and conservative: SVG is absent because
    /// ImageIO can't decode it, and an extension-less URL stays a link rather
    /// than becoming a loading island that may never resolve to a picture.
    private static let imageExtensions = ["png", "jpg", "jpeg", "gif", "webp",
                                          "heic", "heif", "bmp", "tif", "tiff", "avif"]

    /// Does the URL's path (query/fragment ignored) end in an image extension?
    private static func isImageURL(_ urlString: String) -> Bool {
        let path = urlPath(urlString).lowercased()
        return imageExtensions.contains { path.hasSuffix("." + $0) }
    }

    /// A session-relative or filesystem path Grok (and similar) drop on their
    /// own line — `images/1.jpg`, `./images/1.jpg`, an absolute POSIX path.
    /// Spaces and schemes are excluded so a sentence that merely ends in `.png`
    /// stays a paragraph.
    private static func isLocalMediaPath(_ line: String) -> Bool {
        if line.contains("://") || line.contains(" ") { return false }
        return line.hasPrefix("/") || line.hasPrefix("./") || line.hasPrefix("images/")
    }

    /// `1. item` / `2) item` → (number, text).
    private static func ordered(_ line: String) -> (Int, String)? {
        var digits = ""
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isNumber {
            digits.append(line[idx])
            idx = line.index(after: idx)
        }
        guard !digits.isEmpty, let number = Int(digits), idx < line.endIndex else { return nil }
        let sep = line[idx]
        guard sep == "." || sep == ")" else { return nil }
        let afterSep = line.index(after: idx)
        guard afterSep < line.endIndex, line[afterSep] == " " else { return nil }
        let text = String(line[afterSep...]).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (number, text)
    }

    // MARK: - Plain-text flattening

    /// Flatten an answer's markdown into clean plain text — the "copy without
    /// formatting" path. Reuses `parse` so every block kind we render is handled,
    /// then drops the structural syntax: heading hashes, list markers, block-quote
    /// `>`, code fences, table pipes. Inline `**bold**` / `*italic*` / `` `code` ``
    /// / `[label](url)` is stripped per line via `stripInline`. Blocks are joined
    /// with blank lines so paragraphs still read as paragraphs.
    static func plainText(_ source: String) -> String {
        var out: [String] = []
        for block in parse(source) {
            switch block {
            case let .heading(_, text):
                out.append(stripInline(text))
            case let .bullet(text, indent):
                out.append(indentPad(indent) + "• " + stripInline(text))
            case let .ordered(number, text, indent):
                out.append(indentPad(indent) + "\(number). " + stripInline(text))
            case let .task(done, text, indent):
                out.append(indentPad(indent) + (done ? "[x] " : "[ ] ") + stripInline(text))
            case let .quote(text):
                // Keep the quote's own line breaks; strip inline markup per line.
                let lines = text.components(separatedBy: "\n").map { stripInline($0) }
                out.append(lines.joined(separator: "\n"))
            case let .paragraph(text):
                out.append(stripInline(text))
            case let .code(_, text):
                // Code is verbatim — no inline stripping (a `*` in code is a `*`).
                out.append(text)
            case let .table(header, rows):
                // Render as tab-separated rows so columns survive a paste into a
                // plain-text field or spreadsheet.
                var lines = [header.map { stripInline($0) }.joined(separator: "\t")]
                for row in rows {
                    lines.append(row.map { stripInline($0) }.joined(separator: "\t"))
                }
                out.append(lines.joined(separator: "\n"))
            case let .math(text):
                // Copy the formula the way it renders — Unicode, not raw TeX.
                out.append(MathTypeset.unicode(text))
            case let .image(alt, url):
                out.append(alt.isEmpty ? url : "\(alt): \(url)")
            case let .pdf(title, url):
                out.append(title.isEmpty ? url : "\(title): \(url)")
            case .divider:
                // A rule carries no text; drop it (the blank-line join keeps the
                // visual break between the blocks it separated).
                break
            }
        }
        return out.joined(separator: "\n\n")
    }

    private static func indentPad(_ indent: Int) -> String {
        String(repeating: "  ", count: max(0, indent))
    }

    /// `AttributedString(markdown:)` for one line, inline syntax only, with the
    /// `**` runs padded for cmark's flanking rule first (see
    /// `paddingStrongDelimiters`). `nil` when the parse fails.
    static func parseInline(_ source: String) -> AttributedString? {
        let padded = paddingStrongDelimiters(bracketingBareURLs(source))
        guard var parsed = try? AttributedString(
            markdown: padded,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return nil }
        if padded.count != source.count {
            while let i = parsed.characters.firstIndex(of: flankPad) {
                parsed.removeSubrange(i..<parsed.characters.index(after: i))
            }
        }
        return parsed
    }

    private static let urlDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Code spans, `[label](url)` links and existing `<…>` autolinks. A bare
    /// URL inside one of these is left as written.
    private static let urlProtected = try? NSRegularExpression(
        pattern: #"(`+)[\s\S]*?\1|\[[^\]]*\]\([^)]*\)|<[^<>\s]+>"#)

    /// cmark's extended autolink runs a bare URL to the next whitespace, so
    /// `https://a.com/x；**粗体**（说明` becomes one link and the `**` print as
    /// text. Wrap each bare `http(s)://` URL in `<…>` before the parse, cut at
    /// the same boundary `autolinkEnd` gives, so the link ends where the URL
    /// ends and the markdown after it is parsed normally.
    static func bracketingBareURLs(_ line: String) -> String {
        guard line.count <= InlineMarkdownText.detectorCharLimit,
              line.range(of: "http", options: .caseInsensitive) != nil,
              let detector = urlDetector else { return line }
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        let protected = urlProtected?.matches(in: line, range: full).map(\.range) ?? []
        var out = ""
        var cursor = line.startIndex
        for match in detector.matches(in: line, range: full) {
            guard !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let range = Range(match.range, in: line), range.lowerBound >= cursor
            else { continue }
            let head = line[range].lowercased()
            guard head.hasPrefix("http://") || head.hasPrefix("https://") else { continue }
            let end = autolinkEnd(line, range, trailing: ".,;:!?*_~")
            guard end > range.lowerBound else { continue }
            out += line[cursor..<range.lowerBound]
            out += "<" + line[range.lowerBound..<end] + ">"
            cursor = end
        }
        guard cursor != line.startIndex else { return line }
        out += line[cursor...]
        return out
    }

    /// Where a detected URL really ends. NSDataDetector does not stop at CJK
    /// punctuation: in `…/468714，营销侧文档…` it takes everything up to the next
    /// space. Cut at the first CJK or full-width punctuation mark, then drop
    /// trailing characters in `trailing`. CJK letters inside a path are kept.
    static func autolinkEnd(_ text: String, _ range: Range<String.Index>,
                            trailing: String = ".,;:!?") -> String.Index {
        var end = range.upperBound
        if let cut = text[range].firstIndex(where: { ch in
            ch.unicodeScalars.contains { s in
                (0x3000...0x303F).contains(s.value)      // 、。「」【】《》 …
                    || (0xFF00...0xFF0F).contains(s.value) // ！＂＃…（）＊＋，－．／
                    || (0xFF1A...0xFF20).contains(s.value) // ：；＜＝＞？＠
                    || (0xFF3B...0xFF40).contains(s.value)
                    || (0xFF5B...0xFF65).contains(s.value)
                    || (0x2018...0x201F).contains(s.value) // ‘’“”
                    || s.value == 0x2026                   // …
            }
        }) {
            end = cut
        }
        while end > range.lowerBound,
              let last = text[range.lowerBound..<end].last, trailing.contains(last) {
            end = text.index(before: end)
        }
        return end
    }

    /// A Unicode space (Zs, so cmark counts it as whitespace) that answers don't
    /// contain. Placed next to a `**` for the parse and removed after it.
    private static let flankPad: Character = "\u{205F}"

    /// cmark opens `**` only when the run is left-flanking: if the next
    /// character is punctuation, the previous one must be whitespace or
    /// punctuation. Chinese puts no space before `《`, so `是**《精神现象学》**`
    /// fails on the opening side and both markers print as asterisks. The
    /// closing side fails the same way in `**「引用」**是`. This walks the `**`
    /// runs in order, treats them as alternately opening and closing, and puts
    /// `flankPad` on the failing side. Code spans and escapes are copied as-is.
    private static func paddingStrongDelimiters(_ line: String) -> String {
        guard line.contains("**"), !line.contains(flankPad) else { return line }
        let chars = Array(line)
        func isSpace(_ i: Int) -> Bool {
            i < 0 || i >= chars.count || chars[i].isWhitespace
        }
        func isPunct(_ i: Int) -> Bool {
            guard i >= 0, i < chars.count else { return false }
            return chars[i].isPunctuation || (chars[i].isASCII && chars[i].isSymbol)
        }
        var out = ""
        var opening = true
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "\\":
                out.append(contentsOf: chars[i..<min(i + 2, chars.count)])
                i += 2
            case "`":
                var run = i
                while run < chars.count, chars[run] == "`" { run += 1 }
                let fence = run - i
                var end = run
                var j = run
                while j < chars.count {
                    guard chars[j] == "`" else { j += 1; continue }
                    var k = j
                    while k < chars.count, chars[k] == "`" { k += 1 }
                    if k - j == fence { end = k; break }
                    j = k
                }
                out.append(contentsOf: chars[i..<end])
                i = end
            case "*":
                var end = i
                while end < chars.count, chars[end] == "*" { end += 1 }
                let before = i - 1, after = end
                let run = chars[i..<end]
                if end - i == 2, !(isSpace(before) && isSpace(after)) {
                    if opening, !isSpace(before), !isPunct(before), isPunct(after) {
                        out.append(flankPad)
                        out.append(contentsOf: run)
                    } else if !opening, isPunct(before), !isSpace(after), !isPunct(after) {
                        out.append(contentsOf: run)
                        out.append(flankPad)
                    } else {
                        out.append(contentsOf: run)
                    }
                    opening.toggle()
                } else {
                    out.append(contentsOf: run)
                }
                i = end
            default:
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// Escape lone `~` so cmark can't read a pair of them as strikethrough.
    ///
    /// GFM treats `~text~` as a strike, so an answer like `白天 8~12℃ / 夜间 -2~2℃`
    /// — the ordinary Chinese way to write a range — loses both tildes and comes
    /// back struck through. Runs of two or more tildes are left alone (real
    /// `~~strikethrough~~` still works), as is anything inside a code span, where
    /// a backslash would print literally rather than escape.
    static func escapingLoneTildes(_ line: String) -> String {
        guard line.contains("~") else { return line }
        let chars = Array(line)
        var out = ""
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "\\":
                // An existing escape covers the next character; copy both.
                out.append(chars[i])
                if i + 1 < chars.count { out.append(chars[i + 1]) }
                i += 2
            case "`":
                // A backtick run opens a code span closed by a run of the same
                // length. Copy the whole span verbatim; an unclosed run is just text.
                let open = i
                while i < chars.count, chars[i] == "`" { i += 1 }
                let fence = i - open
                out.append(contentsOf: chars[open..<i])
                var j = i
                while j < chars.count {
                    guard chars[j] == "`" else { j += 1; continue }
                    let start = j
                    while j < chars.count, chars[j] == "`" { j += 1 }
                    if j - start == fence {
                        out.append(contentsOf: chars[i..<j])
                        i = j
                        break
                    }
                }
            case "~":
                let start = i
                while i < chars.count, chars[i] == "~" { i += 1 }
                if i - start == 1 { out.append("\\") }
                out.append(contentsOf: chars[start..<i])
            default:
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// Strip inline markdown (`**bold**`, `*italic*`, `` `code` ``, `[label](url)`)
    /// from one line, leaving the visible text. Uses the same SwiftUI markdown
    /// parser as `InlineMarkdownText` so the two stay consistent; falls back to the
    /// raw line if parsing fails.
    private static func stripInline(_ line: String) -> String {
        // Inline math first, same as the visible renderer, so a copied line
        // reads `x²`, not `$x^2$`.
        let source = escapingLoneTildes(MathTypeset.inline(line))
        if let parsed = parseInline(source) {
            return String(parsed.characters)
        }
        return source
    }
}

// MARK: - LaTeX math → Unicode

/// Turns the LaTeX math LLM answers embed — inline `$…$` / `\(…\)` spans and
/// display `$$…$$` / `\[…\]` blocks — into plain Unicode: `x^2` → `x²`,
/// `\alpha` → `α`, `\frac{a}{b}` → `a/b`, `\sqrt{2}` → `√2`. A glyph
/// translation, not a math engine: no library, no webview, in keeping with the
/// app's minimalism. The long tail of TeX (matrices, over-braces, …) degrades
/// to readable text — an unknown `\command` renders as its bare name — instead
/// of showing raw markup.
enum MathTypeset {

    // MARK: Inline span scanning

    /// Replace every inline math span in one line of markdown with its Unicode
    /// rendering, leaving the rest untouched. `\(…\)` and `$$…$$` are
    /// unambiguous and always convert; `$…$` needs a math "tell" (see `isMath`)
    /// so money — "$5 and $10" — is never eaten. The replacement has its
    /// markdown specials escaped, so a `*` that survives conversion can't turn
    /// the rest of the line italic when SwiftUI parses it.
    static func inline(_ line: String) -> String {
        guard line.contains("$") || line.contains("\\(") else { return line }
        let chars = Array(line)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                if chars[i + 1] == "(", let close = find(chars, "\\)", from: i + 2) {
                    out += escaped(unicode(String(chars[(i + 2)..<close])))
                    i = close + 2
                    continue
                }
                // Any other escape (incl. `\$`) passes through untouched, so
                // the dollar scan below can't take an escaped `$` as a delimiter.
                out.append(c)
                out.append(chars[i + 1])
                i += 2
                continue
            }
            if c == "$" {
                if i + 1 < chars.count, chars[i + 1] == "$",
                   let close = find(chars, "$$", from: i + 2) {
                    out += escaped(unicode(String(chars[(i + 2)..<close])))
                    i = close + 2
                    continue
                }
                if let close = chars[(i + 1)...].firstIndex(of: "$"),
                   isMath(String(chars[(i + 1)..<close])) {
                    out += escaped(unicode(String(chars[(i + 1)..<close])))
                    i = close + 1
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    /// The `$…$` ambiguity gate: convert only when the span reads as math, not
    /// money or prose. A command / script / equals sign is a sure tell; failing
    /// that, a single space-free non-digit-led token (`$x$`, `$a+b$`) passes,
    /// while "5 and $10" (edge whitespace) and "100-" (digit-led, the span
    /// between two prices) stay literal text.
    private static func isMath(_ body: String) -> Bool {
        guard let first = body.first, let last = body.last,
              !first.isWhitespace, !last.isWhitespace, !body.contains("\n")
        else { return false }
        if body.contains(where: { "\\^_=".contains($0) }) { return true }
        return !body.contains(" ") && !first.isNumber
    }

    /// Index of the first occurrence of a two-character delimiter at/after
    /// `from`, or nil.
    private static func find(_ chars: [Character], _ delim: String, from: Int) -> Int? {
        let d = Array(delim)
        var i = from
        while i + d.count <= chars.count {
            if chars[i] == d[0], chars[i + 1] == d[1] { return i }
            i += 1
        }
        return nil
    }

    /// Escape the markdown-special characters a converted span may still carry
    /// so the math text survives `AttributedString(markdown:)` verbatim.
    private static func escaped(_ s: String) -> String {
        var out = ""
        for ch in s {
            if "\\*_`[]".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    // MARK: Expression conversion

    /// Convert one LaTeX math expression to a Unicode string.
    static func unicode(_ latex: String) -> String {
        let chars = Array(latex)
        var i = 0
        return squeeze(convert(chars, &i, until: nil))
    }

    /// The recursive walk. `until` is the group-closing brace this level stops
    /// (and consumes) at — nil at top level. Nested `{…}` groups recurse, so an
    /// inner brace never terminates an outer level early.
    private static func convert(_ chars: [Character], _ i: inout Int, until stop: Character?) -> String {
        var out = ""
        while i < chars.count {
            let c = chars[i]
            if let stop, c == stop {
                i += 1
                return out
            }
            switch c {
            case "\\":
                i += 1
                out += command(chars, &i)
            case "^":
                i += 1
                out += scripted(argument(chars, &i), with: Self.superscripts, marker: "^")
            case "_":
                i += 1
                out += scripted(argument(chars, &i), with: Self.subscripts, marker: "_")
            case "{":
                i += 1
                out += convert(chars, &i, until: "}")
            case "}":
                i += 1   // unbalanced closer — drop it
            case "&", "~":
                out += " "   // alignment tab / non-breaking tie → plain space
                i += 1
            default:
                out.append(c)
                i += 1
            }
        }
        return out
    }

    /// One `\…` command, cursor just past the backslash. Structural commands
    /// (fractions, roots, wrappers) recurse; everything else looks up the
    /// symbol table and — the graceful-degradation rule — falls back to its
    /// own name.
    private static func command(_ chars: [Character], _ i: inout Int) -> String {
        guard i < chars.count else { return "" }
        let first = chars[i]
        guard first.isLetter else {
            // Single-character escape: `\\` is a TeX row break; the thin-space
            // family collapses to a space or nothing; anything else (`\{`,
            // `\%`, `\$`, …) means the literal character.
            i += 1
            switch first {
            case "\\": return "\n"
            case ",", ";", ":", " ": return " "
            case "!": return ""
            default: return String(first)
            }
        }
        var name = ""
        while i < chars.count, chars[i].isLetter {
            name.append(chars[i])
            i += 1
        }
        if i < chars.count, chars[i] == "*" { i += 1 }   // \operatorname* etc.

        switch name {
        case "frac", "dfrac", "tfrac", "cfrac":
            return fraction(argument(chars, &i), argument(chars, &i))
        case "sqrt":
            var degree: String?
            if i < chars.count, chars[i] == "[" {
                i += 1
                var d = ""
                while i < chars.count, chars[i] != "]" {
                    d.append(chars[i])
                    i += 1
                }
                if i < chars.count { i += 1 }
                degree = unicode(d)
            }
            let body = argument(chars, &i)
            let prefix = degree.map { scripted($0, with: superscripts, marker: "") } ?? ""
            return body.count <= 2 ? prefix + "√" + body : prefix + "√(" + body + ")"
        case "text", "textrm", "textit", "textbf", "textsf", "texttt", "textnormal",
             "mathrm", "mathit", "mathbf", "mathsf", "mathtt", "mathfrak",
             "operatorname", "mbox", "hbox", "boldsymbol", "bm", "pmb":
            return argument(chars, &i)
        case "mathbb":
            return remapped(argument(chars, &i), via: blackboard)
        case "mathcal", "mathscr":
            return remapped(argument(chars, &i), via: calligraphic)
        case "vec", "hat", "widehat", "bar", "overline", "underline",
             "tilde", "widetilde", "dot", "ddot":
            // Single-character accents ride as combining marks (`\vec{v}` →
            // v⃗); longer bodies drop the decoration and keep the text.
            let body = argument(chars, &i)
            if body.count == 1, let mark = combining[name] { return body + mark }
            return body
        case "left", "right":
            // Delimiter sizing — the delimiter itself follows and the main
            // loop keeps it; `\left.` / `\right.` is an invisible wall.
            if i < chars.count, chars[i] == "." { i += 1 }
            return ""
        case "big", "Big", "bigg", "Bigg", "bigl", "bigr", "bigm",
             "Bigl", "Bigr", "biggl", "biggr", "Biggl", "Biggr",
             "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits":
            return ""
        case "phantom", "vphantom", "hphantom":
            _ = argument(chars, &i)
            return ""
        case "hspace", "vspace":
            _ = argument(chars, &i)
            return " "
        case "begin", "end":
            _ = argument(chars, &i)   // the environment name — rows/tabs are
            return ""                 // handled by the global `\\` / `&` rules
        case "pmod":
            return " (mod " + argument(chars, &i) + ")"
        case "not":
            let rel = argument(chars, &i)
            return negated[rel] ?? ("¬" + rel)
        default:
            return symbols[name] ?? name
        }
    }

    /// One command argument: a `{…}` group, a nested `\command`, or a single
    /// character. Leading spaces are TeX-insignificant and skipped.
    private static func argument(_ chars: [Character], _ i: inout Int) -> String {
        while i < chars.count, chars[i] == " " { i += 1 }
        guard i < chars.count else { return "" }
        let c = chars[i]
        if c == "{" {
            i += 1
            return convert(chars, &i, until: "}")
        }
        if c == "\\" {
            i += 1
            return command(chars, &i)
        }
        i += 1
        return String(c)
    }

    /// Render a super/subscript: whole-span Unicode when every character has a
    /// script form (`x^2` → `x²`, `a_n` → `aₙ`), else fall back to the marker
    /// (`x^(n+1)`), parenthesised only when the script is more than one glyph.
    private static func scripted(_ body: String, with map: [Character: Character], marker: String) -> String {
        if body.isEmpty { return "" }
        if body == "∘" { return "°" }   // `x^\circ` is the degree sign
        let mapped = body.compactMap { map[$0] }
        if mapped.count == body.count { return String(mapped) }
        return body.count == 1 ? marker + body : marker + "(" + body + ")"
    }

    /// `\frac{a}{b}` → `a/b`, parenthesising a side only when it carries an
    /// operator or space (`\frac{a+b}{2}` → `(a+b)/2`, `\frac{dy}{dx}` →
    /// `dy/dx`). The handful of fractions with real glyphs use them.
    private static func fraction(_ num: String, _ den: String) -> String {
        if let glyph = vulgar[num + "/" + den] { return glyph }
        return side(num) + "/" + side(den)
    }

    private static func side(_ s: String) -> String {
        s.contains(where: { "+-−±∓=<>≤≥*·×÷/, ".contains($0) }) ? "(" + s + ")" : s
    }

    private static func remapped(_ s: String, via table: [Character: Character]) -> String {
        String(s.map { table[$0] ?? $0 })
    }

    /// Collapse runs of spaces (TeX treats them as one) and trim each line's
    /// edges, leaving row breaks from `\\` intact.
    private static func squeeze(_ s: String) -> String {
        s.components(separatedBy: "\n").map { line in
            var out = ""
            var lastWasSpace = false
            for ch in line.trimmingCharacters(in: .whitespaces) {
                if ch == " " {
                    if !lastWasSpace { out.append(ch) }
                    lastWasSpace = true
                } else {
                    out.append(ch)
                    lastWasSpace = false
                }
            }
            return out
        }.joined(separator: "\n")
    }

    // MARK: Glyph tables

    /// `\command` → symbol, kept to what LLM answers actually emit.
    private static let symbols: [String: String] = [
        // Greek
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π",
        "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ",
        "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "φ",
        "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
        "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        // Operators & relations
        "times": "×", "div": "÷", "pm": "±", "mp": "∓", "cdot": "·",
        "ast": "∗", "star": "⋆", "circ": "∘", "bullet": "•",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠",
        "ne": "≠", "equiv": "≡", "approx": "≈", "sim": "∼",
        "simeq": "≃", "cong": "≅", "propto": "∝", "ll": "≪", "gg": "≫",
        "prec": "≺", "succ": "≻", "asymp": "≍", "doteq": "≐",
        // Calculus & big operators
        "infty": "∞", "partial": "∂", "nabla": "∇", "sum": "∑",
        "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬",
        "iiint": "∭", "oint": "∮", "prime": "′",
        // Sets & logic
        "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂",
        "supset": "⊃", "subseteq": "⊆", "supseteq": "⊇",
        "subsetneq": "⊊", "supsetneq": "⊋", "cup": "∪", "cap": "∩",
        "setminus": "∖", "emptyset": "∅", "varnothing": "∅",
        "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬",
        "lnot": "¬", "land": "∧", "wedge": "∧", "lor": "∨", "vee": "∨",
        "oplus": "⊕", "ominus": "⊖", "otimes": "⊗", "oslash": "⊘",
        "odot": "⊙", "models": "⊨", "vdash": "⊢", "dashv": "⊣",
        "top": "⊤", "bot": "⊥", "therefore": "∴", "because": "∵",
        "implies": "⟹", "iff": "⟺",
        // Arrows
        "to": "→", "rightarrow": "→", "gets": "←", "leftarrow": "←",
        "Rightarrow": "⇒", "Leftarrow": "⇐", "leftrightarrow": "↔",
        "Leftrightarrow": "⇔", "mapsto": "↦", "uparrow": "↑",
        "downarrow": "↓", "longrightarrow": "⟶", "longleftarrow": "⟵",
        "hookrightarrow": "↪", "rightharpoonup": "⇀",
        // Delimiters & dots
        "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋",
        "lceil": "⌈", "rceil": "⌉", "ldots": "…", "cdots": "⋯",
        "vdots": "⋮", "ddots": "⋱", "dots": "…", "dotsc": "…", "dotsb": "⋯",
        // Misc
        "angle": "∠", "perp": "⊥", "parallel": "∥", "nparallel": "∦",
        "mid": "∣", "nmid": "∤", "degree": "°", "hbar": "ℏ", "ell": "ℓ",
        "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ", "wp": "℘", "dagger": "†",
        "ddagger": "‡", "checkmark": "✓", "triangle": "△", "square": "□",
        "Box": "□", "diamond": "◇", "colon": ":", "quad": " ",
        "qquad": " ", "space": " ",
    ]

    /// `\not` + relation → the precomposed negated glyph where one exists.
    private static let negated: [String: String] = [
        "=": "≠", "∈": "∉", "<": "≮", ">": "≯", "≤": "≰", "≥": "≱",
        "≡": "≢", "∼": "≁", "≈": "≉", "⊂": "⊄", "⊃": "⊅", "⊆": "⊈",
        "⊇": "⊉", "∣": "∤", "∥": "∦",
    ]

    /// Single-character accent decorations → combining marks.
    private static let combining: [String: String] = [
        "vec": "\u{20D7}", "hat": "\u{0302}", "widehat": "\u{0302}",
        "bar": "\u{0304}", "overline": "\u{0305}", "underline": "\u{0332}",
        "tilde": "\u{0303}", "widetilde": "\u{0303}",
        "dot": "\u{0307}", "ddot": "\u{0308}",
    ]

    private static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵",
        "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹", "+": "⁺", "-": "⁻",
        "−": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ",
        "g": "ᵍ", "h": "ʰ", "i": "ⁱ", "j": "ʲ", "k": "ᵏ", "l": "ˡ",
        "m": "ᵐ", "n": "ⁿ", "o": "ᵒ", "p": "ᵖ", "r": "ʳ", "s": "ˢ",
        "t": "ᵗ", "u": "ᵘ", "v": "ᵛ", "w": "ʷ", "x": "ˣ", "y": "ʸ",
        "z": "ᶻ", "T": "ᵀ",
    ]

    private static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅",
        "6": "₆", "7": "₇", "8": "₈", "9": "₉", "+": "₊", "-": "₋",
        "−": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ",
        "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ",
        "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
    ]

    private static let blackboard: [Character: Character] = [
        "A": "𝔸", "B": "𝔹", "C": "ℂ", "D": "𝔻", "E": "𝔼", "F": "𝔽",
        "G": "𝔾", "H": "ℍ", "I": "𝕀", "J": "𝕁", "K": "𝕂", "L": "𝕃",
        "M": "𝕄", "N": "ℕ", "O": "𝕆", "P": "ℙ", "Q": "ℚ", "R": "ℝ",
        "S": "𝕊", "T": "𝕋", "U": "𝕌", "V": "𝕍", "W": "𝕎", "X": "𝕏",
        "Y": "𝕐", "Z": "ℤ", "1": "𝟙",
    ]

    private static let calligraphic: [Character: Character] = [
        "A": "𝒜", "B": "ℬ", "C": "𝒞", "D": "𝒟", "E": "ℰ", "F": "ℱ",
        "G": "𝒢", "H": "ℋ", "I": "ℐ", "J": "𝒥", "K": "𝒦", "L": "ℒ",
        "M": "ℳ", "N": "𝒩", "O": "𝒪", "P": "𝒫", "Q": "𝒬", "R": "ℛ",
        "S": "𝒮", "T": "𝒯", "U": "𝒰", "V": "𝒱", "W": "𝒲", "X": "𝒳",
        "Y": "𝒴", "Z": "𝒵",
    ]

    private static let vulgar: [String: String] = [
        "1/2": "½", "1/3": "⅓", "2/3": "⅔", "1/4": "¼", "3/4": "¾",
        "1/5": "⅕", "2/5": "⅖", "3/5": "⅗", "4/5": "⅘", "1/6": "⅙",
        "5/6": "⅚", "1/8": "⅛", "3/8": "⅜", "5/8": "⅝", "7/8": "⅞",
    ]
}

/// Renders a parsed answer as stacked block-level markdown — headings and lists
/// laid out vertically, each line's inline markdown handled by
/// `InlineMarkdownText`. Caller controls the base font/colour; this only adds the
/// per-block structure (sizing for headings, the bullet/number gutter for lists).
struct MarkdownBlocks: View {
    let source: String
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1
    /// Called when a code block's copy button writes its text to the pasteboard,
    /// so the owner (NotchBody) can re-baseline the clipboard and stop that in-app
    /// copy from poisoning the next Ask's clipboard-context injection. `nil` in the
    /// (non-result) contexts that don't care.
    var onInAppCopy: (() -> Void)? = nil
    /// While the answer streams, the LAST block is the growing tail: its
    /// newly-revealed glyphs fade in (macOS 15+, see `StreamTailRenderer`).
    /// False everywhere else — settled answers and non-answer contexts render
    /// plain.
    var streamingTail: Bool = false
    /// True while the answer is still being written. Only the last block can be
    /// incomplete then, and a visual fence that cannot parse yet becomes a
    /// skeleton rather than a code island.
    var streaming: Bool = false
    /// Optional hover timestamp for standalone media segments (`.media`),
    /// forwarded to each rendered gallery/block so the timestamp hugs the
    /// media's own visual bounds instead of the full column width.
    var hoverTimestamp: Date? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // `parseCached`, not `parse`: this computed property re-runs on every body
    // evaluation, which during streaming happens for every ~33ms flush times
    // every mounted copy of the turn (visible thread, height probe, blur
    // overlays). The cache makes all but the first evaluation of a given
    // source free.
    private var blocks: [MarkdownBlock] { MarkdownParser.parseCached(source) }

    var body: some View {
        let parsed = blocks
        // Consecutive images fold into one `ImageExpandStack` (see
        // `markdownRenderItems`); every other block keeps its own row.
        let items = markdownRenderItems(parsed)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                switch item {
                case .gallery(_, let images):
                    ImageExpandStack(images: images, timestamp: hoverTimestamp)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .block(let i, let block):
                    // Per-block styling lives in `MarkdownBlockRow`, shared with
                    // `StreamingMarkdown`, so every renderer lays a block kind out
                    // identically.
                    // `.equatable()` — see the row's `Equatable` conformance for why.
                    MarkdownBlockRow(block: block, baseFont: baseFont, color: color,
                                     onInAppCopy: onInAppCopy,
                                     fadeTail: streamingTail && !reduceMotion && i == parsed.count - 1,
                                     isStreamingTail: streaming && i == parsed.count - 1)
                        .equatable()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// A head/tail split of `MarkdownBlocks` for a streaming answer: the *settled
/// head* (every item but the last) and the *growing tail* (the final item),
/// with the tail wrapped in `TailFadeIn` — currently a no-op.
///
/// The live answer no longer streams through this view: `AssistantTurnView`
/// keeps one `MarkdownBlocks` throughout, and the per-glyph tail fade lives in
/// `StreamTailRenderer` (`MarkdownBlocks.streamingTail`).
struct StreamingMarkdown: View {
    let source: String
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1
    var onInAppCopy: (() -> Void)? = nil

    private var blocks: [MarkdownBlock] { MarkdownParser.parseCached(source) }

    var body: some View {
        let parsed = blocks
        // Split on the grouped ITEMS, not the raw blocks: a growing run of images
        // is one gallery, and the tail has to be that whole gallery — splitting on
        // blocks would leave the newest image outside the pile it belongs to and
        // re-lay the answer out every time one landed.
        let items = markdownRenderItems(parsed)
        // The tail is the item currently growing; the head is everything already
        // settled above it. An empty source yields no blocks — the caller shows
        // ThinkingDots in that case, so we just render nothing here.
        let headCount = max(0, items.count - 1)
        return VStack(alignment: .leading, spacing: 8) {
            if headCount > 0 {
                // Settled blocks: render verbatim through the plain renderer so they
                // never re-fade as later chunks arrive. Rebuilt from the same
                // `source` prefix; cheap, and keeps inline/code handling identical.
                ForEach(items.prefix(headCount)) { item in
                    switch item {
                    case .gallery(_, let images):
                        ImageExpandStack(images: images)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .block(_, let block):
                        MarkdownBlockRow(block: block, baseFont: baseFont, color: color,
                                         onInAppCopy: onInAppCopy)
                            .equatable()
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let tail = items.last {
                switch tail {
                case .gallery(_, let images):
                    ImageExpandStack(images: images)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .block(_, let block):
                    MarkdownBlockRow(block: block, baseFont: baseFont, color: color,
                                     onInAppCopy: onInAppCopy)
                        .equatable()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(TailFadeIn(token: tailToken(for: block)))
                }
            }
        }
    }

    /// A change-key for the tail's fade: re-ramps opacity whenever the tail's text
    /// grows. We key on the rendered character count (per block kind) rather than
    /// the whole `source` so head edits never re-trigger the tail's fade.
    private func tailToken(for block: MarkdownBlock) -> Int {
        switch block {
        case .heading(_, let t), .bullet(let t, _), .ordered(_, let t, _),
             .task(_, let t, _), .quote(let t), .paragraph(let t), .math(let t):
            return t.count
        case .code(_, let t):
            return t.count
        case .table(let header, let rows):
            // Grow as cells stream in: keys on total rendered character count so a
            // table still building its last row re-fades only as it changes.
            return header.reduce(0) { $0 + $1.count }
                + rows.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
        case .image(_, let url), .pdf(_, let url):
            return url.count
        case .divider:
            return -1
        }
    }
}

/// No-op. A per-BLOCK fade dims the whole tail on every token — with a long
/// single-paragraph answer the tail is the entire body, so it reads as the text
/// going pale mid-answer. Per-glyph fading is `StreamTailRenderer`'s job.
private struct TailFadeIn: ViewModifier {
    let token: Int
    func body(content: Content) -> some View { content }
}

// MARK: - Streaming tail glyph fade (macOS 15+)

/// Which glyphs of the streaming tail are *fresh* — revealed within the last fade
/// window — recorded as character-count milestones with timestamps. Only glyphs
/// *beyond* the length already seen animate; everything already read never
/// re-fades (unlike a per-block fade — see `TailFadeIn`).
struct GlyphBirths: Equatable {
    struct Milestone: Equatable {
        var count: Int
        var at: TimeInterval
    }

    /// Glyph indices below this are settled — they always draw at full ink.
    var settled = 0
    /// Recent growth milestones, oldest first: a glyph at index i (settled ≤ i <
    /// count) was born at the first milestone whose `count` exceeds i.
    var fresh: [Milestone] = []

    mutating func note(length: Int, at now: TimeInterval) {
        // A shrink means the tail re-parsed into a different block shape (e.g. a
        // list marker completing); settle to the new length rather than replaying
        // a fade over text the reader has already seen.
        if length < (fresh.last?.count ?? settled) {
            settled = length
            fresh.removeAll()
            return
        }
        fresh.append(Milestone(count: length, at: now))
        // Milestones past the fade window draw at full ink anyway — fold them
        // into `settled` so the per-glyph lookup stays O(few) instead of growing
        // with the stream (30 ticks/s over a long answer).
        let horizon = now - 0.3
        while let first = fresh.first, first.at < horizon {
            settled = max(settled, first.count)
            fresh.removeFirst()
        }
    }

    /// Every glyph seen so far draws at full ink. Called once the text has
    /// stopped growing for longer than the fade.
    mutating func settleAll() {
        guard let last = fresh.last else { return }
        settled = max(settled, last.count)
        fresh.removeAll()
    }

    func opacity(forGlyph index: Int, at now: TimeInterval, fade: TimeInterval) -> Double {
        if index < settled { return 1 }
        guard let birth = fresh.first(where: { index < $0.count })?.at else {
            // Laid out before its growth milestone was noted (same frame):
            // newborn. With no milestones at all, nothing is animating — full ink.
            return fresh.isEmpty ? 1 : 0
        }
        let age = now - birth
        return age >= fade ? 1 : max(0, age / fade)
    }
}

/// Draws the tail block's glyphs with recency-based opacity: glyphs the pacer
/// revealed within the last 180ms ramp from 0 → 1, everything older is plain
/// ink. Glyph order stands in for character order (true for the linear text
/// these rows hold), so no attribute plumbing through the markdown parser is
/// needed. Redraw cadence comes for free while streaming: the paced reveal
/// mutates the text ~30×/s, and each pass re-reads the clock here.
@available(macOS 15.0, *)
struct StreamTailRenderer: TextRenderer {
    var births: GlyphBirths

    /// How long one newly-revealed glyph takes to reach full ink.
    static let fade: TimeInterval = 0.18

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        let now = ProcessInfo.processInfo.systemUptime
        var index = 0
        for line in layout {
            for run in line {
                for slice in run {
                    let opacity = births.opacity(forGlyph: index, at: now, fade: Self.fade)
                    if opacity >= 1 {
                        ctx.draw(slice)
                    } else {
                        var faded = ctx
                        faded.opacity = opacity
                        faded.draw(slice)
                    }
                    index += 1
                }
            }
        }
    }
}

/// Owns the birth history for one tail block and feeds it to the renderer.
/// Mounted fresh when a block becomes the tail, so a brand-new block fades in
/// whole (it IS entirely new text) and a block that graduates to the settled
/// head simply drops the renderer — full ink, no re-fade.
@available(macOS 15.0, *)
private struct StreamTailFade: ViewModifier {
    let textLength: Int
    @State private var births = GlyphBirths()

    func body(content: Content) -> some View {
        content
            .textRenderer(StreamTailRenderer(births: births))
            .onAppear {
                births.note(length: textLength, at: ProcessInfo.processInfo.systemUptime)
            }
            .onChange(of: textLength) { _, newValue in
                births.note(length: newValue, at: ProcessInfo.processInfo.systemUptime)
            }
            // The renderer only redraws when the text changes. If the text stops
            // growing (a preface, then a tool call), the last frame would keep
            // its half-faded glyphs, so settle them after the fade window.
            .task(id: textLength) {
                try? await Task.sleep(for: .seconds(StreamTailRenderer.fade + 0.05))
                if !Task.isCancelled { births.settleAll() }
            }
    }
}

/// Availability shim for the printed voice's per-glyph fade (macOS 15+); on the
/// 14.0 deployment floor the streaming text falls back to the paced reveal alone.
struct TailFadeIfAvailable: ViewModifier {
    var active: Bool
    var length: Int

    func body(content: Content) -> some View {
        if active, #available(macOS 15.0, *) {
            content.modifier(StreamTailFade(textLength: length))
        } else {
            content
        }
    }
}

/// One block of an answer, extracted from `MarkdownBlocks.row(for:)` so both the
/// settled renderer and the streaming renderer share identical block styling. The
/// two callers differ only in animation/selection wrapping, never in how a given
/// block kind looks.
struct MarkdownBlockRow: View, Equatable {
    let block: MarkdownBlock
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1
    var onInAppCopy: (() -> Void)? = nil
    /// True only on the growing tail block of a streaming answer: its fresh
    /// glyphs fade in (macOS 15+). Must participate in `==` — when a new block
    /// appends, the previous tail's content is unchanged but this flag flips,
    /// and the row must re-evaluate to drop the fade renderer.
    var fadeTail: Bool = false
    /// True on the final block of a streaming answer, whether or not the tail
    /// fade is on. A `viz`/`card` fence parses as a code block until its closing
    /// fence lands, so this is what tells the row to hold a skeleton instead of
    /// flashing half a JSON object.
    var isStreamingTail: Bool = false
    /// The row-level diff gate (used via `.equatable()` at every call site).
    /// `onInAppCopy` is a closure, and a closure field defeats SwiftUI's
    /// synthesized memberwise diff — without this, EVERY row of an answer
    /// re-evaluated its body (re-running `InlineMarkdownText`'s AttributedString
    /// parse) on every ~33ms streaming flush, so a flush's cost grew with the
    /// length of the already-settled text above the tail. Comparing the visual
    /// inputs only is safe: the closure is the same capture for the life of the
    /// thread, so a row whose block/font/colour are unchanged renders identically.
    static func == (lhs: MarkdownBlockRow, rhs: MarkdownBlockRow) -> Bool {
        lhs.block == rhs.block && lhs.baseFont == rhs.baseFont && lhs.color == rhs.color
            && lhs.fadeTail == rhs.fadeTail && lhs.isStreamingTail == rhs.isStreamingTail
    }

    /// Only linear text rows fade; code and tables render whole (fading a code
    /// block per-glyph reads as flicker over syntax, and both were excluded by
    /// the industry implementations this follows), and a divider has no glyphs.
    private static func fadeable(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .code, .table, .divider, .image, .pdf: return false
        default: return true
        }
    }

    /// The fade's growth signal: the row's rendered-text character count. Raw
    /// block text (markdown syntax included) slightly overshoots the laid-out
    /// glyph count when inline `**`/`` ` `` markers get stripped — the error only
    /// ever makes a glyph fade a beat early, never re-fade, so it's harmless.
    private static func fadeLength(_ block: MarkdownBlock) -> Int {
        switch block {
        case .heading(_, let t), .bullet(let t, _), .ordered(_, let t, _),
             .task(_, let t, _), .quote(let t), .paragraph(let t), .math(let t):
            return t.count
        case .code, .table, .divider, .image, .pdf:
            return 0
        }
    }

    var body: some View {
        rowContent
            .modifier(TailFadeIfAvailable(
                active: fadeTail && Self.fadeable(block),
                length: Self.fadeLength(block)))
    }

    /// Settled text is drawn by AppKit from a layout made ahead of time
    /// (`MessageText`); the growing tail of a streaming answer stays a `Text`,
    /// for its per-glyph fade.
    private var native: Bool { !fadeTail && !isStreamingTail }

    @ViewBuilder
    private var rowContent: some View {
        switch block {
        case .heading(let level, let text):
            let size = max(baseFont, baseFont + CGFloat(7 - min(level, 5)) * 1.5)
            if native {
                MessageText(raw: text, size: size, weight: .semibold, tracking: -0.1,
                            color: color, linkColor: color)
            } else {
                InlineMarkdownText(text, linkColor: color)
                    .sfFont(size, weight: .semibold)
                    .tracking(-0.1)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

        case .bullet(let text, let indent):
            listRow(text: text, indent: indent, markerColumn: 8) {
                markerText(bulletGlyph(for: indent))
            }

        case .ordered(let number, let text, let indent):
            listRow(text: text, indent: indent) { markerText("\(number).") }

        case .task(let done, let text, let indent):
            // A checked-off item dims: the checkbox already says "done", the
            // fade just keeps open items visually in front.
            listRow(text: text, indent: indent, textOpacity: done ? 0.55 : 1) {
                markerText(Image(icon: done ? "checkmark.square" : "square"))
            }

        case .quote(let text):
            Group {
                if native {
                    MessageText(raw: text, size: baseFont, tracking: -0.05, lineSpacing: baseFont * 0.45,
                                color: color.opacity(0.8), linkColor: color.opacity(0.8))
                } else {
                    InlineMarkdownText(text, linkColor: color.opacity(0.8))
                        .sfFont(baseFont)
                        .tracking(-0.05)
                        .lineSpacing(baseFont * 0.45)
                        .foregroundStyle(color.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    // The accent bar that marks the island as quoted speech.
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(color.opacity(0.25))
                        .frame(width: 3)
                }
                .padding(.vertical, 2)

        case .paragraph(let text):
            if native {
                MessageText(raw: text, size: baseFont, tracking: -0.05, lineSpacing: baseFont * 0.6,
                            color: color, linkColor: color)
            } else {
                InlineMarkdownText(text, linkColor: color)
                    .sfFont(baseFont)
                    .tracking(-0.05)
                    .lineSpacing(baseFont * 0.6)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

        case .code(let language, let text):
            // A `viz` / `card` fence is a visual block, not code. While the
            // fence is still open the JSON is half-written, so the row holds a
            // skeleton instead of rendering the fragment; once it closes, a
            // spec that fails validation falls back to the code island, so no
            // answer ever loses text to a bad block.
            if VisualSpecParser.isVisual(language) {
                if let spec = VisualSpecParser.parse(text, language: language), !spec.isEmpty {
                    VisualBlockView(spec: spec, baseFont: baseFont)
                } else if isStreamingTail {
                    VisualSkeletonView()
                } else {
                    CodeBlockView(text: text, language: language, baseFont: baseFont,
                                  color: color, onInAppCopy: onInAppCopy)
                }
            } else {
                CodeBlockView(text: text, language: language, baseFont: baseFont, color: color,
                              onInAppCopy: onInAppCopy)
            }

        case .table(let header, let rows):
            MarkdownTableView(header: header, rows: rows, baseFont: baseFont, color: color)

        case .math(let text):
            // Display math: the Unicode rendering, centred like a typeset
            // formula, a shade larger than body so it reads as an island.
            Text(MathTypeset.unicode(text))
                .sfFont(baseFont + 1)
                .tracking(0.1)
                .lineSpacing(baseFont * 0.5)
                .foregroundStyle(color)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 2)

        case .image(let alt, let url):
            AnswerImageView(alt: alt, urlString: url, baseFont: baseFont, color: color)

        case .pdf(let title, let url):
            AnswerPDFView(title: title, urlString: url, baseFont: baseFont, color: color)

        case .divider:
            Rectangle()
                .fill(Tokens.hairline)
                .frame(height: 0.5)
                .padding(.vertical, 4)
        }
    }

    /// A list item: a fixed-width gutter holds the marker so wrapped lines hang
    /// neatly under the text, not under the bullet. The marker starts at the
    /// paragraph's left edge. `indent` steps the whole row
    /// right for nested items; `textOpacity` lets done tasks read as settled.
    private func listRow<Marker: View>(text: String,
                                       indent: Int = 0,
                                       markerColumn: CGFloat = 16,
                                       textOpacity: Double = 1,
                                       @ViewBuilder marker: () -> Marker) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker()
                .frame(minWidth: markerColumn, alignment: .leading)
            Group {
                if native {
                    MessageText(raw: text, size: baseFont, tracking: -0.05, lineSpacing: baseFont * 0.5,
                                color: color.opacity(textOpacity), linkColor: color.opacity(textOpacity))
                } else {
                    InlineMarkdownText(text, linkColor: color.opacity(textOpacity))
                        .sfFont(baseFont)
                        .tracking(-0.05)
                        .lineSpacing(baseFont * 0.5)
                        .foregroundStyle(color.opacity(textOpacity))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indent) * 16)
    }

    /// A marker in the gutter — the bullet, every ordered numeral.
    private func markerText(_ content: some StringProtocol) -> some View {
        Text(String(content))
            .sfFont(baseFont, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(color.opacity(0.7))
    }

    private func markerText(_ image: Image) -> some View {
        Text(image)
            .sfFont(baseFont, weight: .medium)
            .foregroundStyle(color.opacity(0.7))
    }

    /// Bullet glyph by nesting depth — the standard •/◦/▪ ladder, so levels read
    /// apart even when the indent step is subtle on the narrow panel.
    private func bulletGlyph(for indent: Int) -> String {
        switch indent {
        case 0: return "•"
        case 1: return "◦"
        default: return "▪"
        }
    }
}

/// A GFM pipe table rendered as a `Grid`: the header row reads slightly bolder
/// and dimmer (a column label), a hairline rules off the header, and body rows
/// align in shared columns so cells line up no matter how the text wraps. Each
/// cell keeps its inline markdown (`**bold**`, `code`, …) via `InlineMarkdownText`.
/// The whole island is boxed by a faint hairline so it reads as one unit on the
/// glass rather than four loose columns of text.
private struct MarkdownTableView: View {
    let header: [String]
    let rows: [[String]]
    let baseFont: CGFloat
    let color: Color

    @Environment(\.chatBubbleGlass) private var onDesktop
    @Environment(\.textScale) private var textScale
    @State private var hovering = false
    @State private var copied = false

    private var columnCount: Int { header.count }

    /// The width the table is given (the text column's).
    @State private var width: CGFloat = 0
    /// The grid's own width where the column has room for more. Its bubble hugs
    /// it, so it can be under what the columns are said to need. Going back to
    /// scrolling for that width made the bubble wide again, and the two took
    /// turns without end, inside one layout pass.
    @State private var hugged: Hugged = .no
    private enum Hugged: Equatable { case no, next, at(CGFloat) }
    /// Measured full height of the horizontally scrollable table so the outer
    /// `ScrollView(.horizontal)` matches its content height without clipping.
    @State private var scrollTableHeight: CGFloat = 0
    /// The narrowest a column can be and still read as words (84pt lets a
    /// 3-column table fit cleanly inside the 327pt menu-bar card without
    /// forcing a horizontal scroll, while 4+ columns still scroll).
    private static let minColumn: CGFloat = 84

    /// A table whose columns cannot each have `minColumn` in the text column
    /// keeps a readable width per column and scrolls sideways inside the
    /// column; one that can fills the column and wraps its cells. Before the
    /// first layout, four or more columns scroll.
    private var scrolls: Bool {
        guard width > 0 else { return columnCount >= 4 }
        if case .at(let own) = hugged, width > own - 0.5 { return false }
        return neededWidth > width
    }

    private var neededWidth: CGFloat {
        CGFloat(columnCount) * Self.minColumn + CGFloat(max(columnCount - 1, 0)) * 14 + 24
    }

    private func widthChanged(to new: CGFloat) {
        if hugged == .next {
            // The first width of the grid that took the scrolling table's place.
            hugged = new < neededWidth ? .at(new) : .no
        } else if new >= neededWidth {
            hugged = scrolls ? .next : .no
        } else if case .at(let own) = hugged, new <= own - 0.5 {
            hugged = .no
        }
        width = new
    }

    var body: some View {
        Group {
            if scrolls {
                NotchScrollView(.horizontal) {
                    scrollableTable
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                            if abs(scrollTableHeight - h) > 0.5 { scrollTableHeight = h }
                        }
                }
                .frame(height: scrollTableHeight > 0 ? scrollTableHeight : nil)
            } else {
                grid
            }
        }
        .background(
            RoundedRectangle.control
                .fill(Tokens.wellFill)
        )
        .overlay(
            RoundedRectangle.control
                .strokeBorder(Tokens.hairline, lineWidth: 0.5)
        )
        .modifier(OptionalSmokedGlass(radius: Tokens.Radius.control, on: onDesktop))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widthChanged(to: $0) }
        .overlay(alignment: .topTrailing) {
            if hovering || copied { copyButton.padding(6).transition(.opacity) }
        }
        .onHover { inside in withAnimation(.easeOut(duration: Tokens.hoverFade)) { hovering = inside } }
    }

    /// Per-column fixed widths for horizontally scrollable tables. Giving each
    /// cell an exact width inside `VStack`/`HStack` avoids SwiftUI `Grid`'s
    /// height under-calculation for wrapped text under an unconstrained
    /// horizontal `ScrollView` proposal (which clipped the last row).
    private func measuredColumnWidths() -> [CGFloat] {
        let headerFont = NSFont.systemFont(ofSize: (baseFont - 1) * textScale, weight: .semibold)
        let bodyFont = NSFont.systemFont(ofSize: (baseFont - 1) * textScale, weight: .regular)
        let headerAttrs: [NSAttributedString.Key: Any] = [.font: headerFont]
        let bodyAttrs: [NSAttributedString.Key: Any] = [.font: bodyFont]
        return (0..<columnCount).map { col in
            var widest: CGFloat = 0
            if col < header.count {
                widest = max(widest, (header[col] as NSString).size(withAttributes: headerAttrs).width)
            }
            for row in rows where col < row.count {
                widest = max(widest, (row[col] as NSString).size(withAttributes: bodyAttrs).width)
            }
            return min(max(ceil(widest) + 8, 56), 190 * max(textScale, 1))
        }
    }

    private var scrollableTable: some View {
        let colWidths = measuredColumnWidths()
        let contentWidth = colWidths.reduce(0, +) + CGFloat(max(columnCount - 1, 0)) * 14
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(Array(header.enumerated()), id: \.offset) { col, cell in
                    cellText(cell, weight: .semibold, opacity: 0.85,
                             fixedWidth: col < colWidths.count ? colWidths[col] : 120)
                }
            }
            .padding(.vertical, 6)

            Rectangle()
                .fill(Tokens.hairline)
                .frame(width: contentWidth, height: 0.5)

            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let cell = col < row.count ? row[col] : ""
                        cellText(cell, weight: .regular, opacity: 1,
                                 fixedWidth: col < colWidths.count ? colWidths[col] : 120)
                    }
                }
                .padding(.vertical, 6)

                if index < rows.count - 1 {
                    Rectangle()
                        .fill(Tokens.hairline.opacity(0.6))
                        .frame(width: contentWidth, height: 0.5)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    private var grid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                    cellText(cell, weight: .semibold, opacity: 0.85)
                }
            }
            .padding(.vertical, 6)

            Divider().overlay(Tokens.hairline).gridCellColumns(max(columnCount, 1))

            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        cellText(cell, weight: .regular, opacity: 1)
                    }
                }
                .padding(.vertical, 6)

                if index < rows.count - 1 {
                    Divider().overlay(Tokens.hairline.opacity(0.6))
                        .gridCellColumns(max(columnCount, 1))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    /// The code block's copy chip, copying the table back as Markdown.
    private var copyButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(markdown, forType: .string)
            Haptics.confirm()
            withAnimation(.easeOut(duration: 0.15)) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation(.easeOut(duration: 0.25)) { copied = false }
            }
        } label: {
            Image(icon: copied ? "checkmark" : "doc.on.doc")
                .sfFont(Tokens.TypeSize.label, weight: .regular)
                .foregroundStyle(Tokens.text1)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                // Painted translucent circle rather than `.glassCapsule` (`.glassEffect`):
                // tables live inside a `.scrollEdgeFade`-masked ScrollView over the panel's
                // own Liquid Glass, where nested backdrop glass stalls WindowServer on scroll.
                .background(Circle().fill(Tokens.recessFillLit))
                .overlay(Circle().strokeBorder(Tokens.ink.opacity(0.16), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
        .accessibilityLabel(L("table.copyMarkdown"))
    }

    private var markdown: String {
        func line(_ cells: [String]) -> String {
            "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |"
        }
        return ([line(header), "|" + Array(repeating: " --- |", count: max(columnCount, 1)).joined()]
            + rows.map(line)).joined(separator: "\n")
    }

    @ViewBuilder
    private func cellText(_ raw: String, weight: Font.Weight, opacity: Double,
                          fixedWidth: CGFloat? = nil) -> some View {
        let text = InlineMarkdownText(raw, linkColor: color.opacity(opacity))
            .sfFont(baseFont - 1, weight: weight)
            .tracking(-0.05)
            .foregroundStyle(color.opacity(opacity))
            .textSelection(.enabled)
        if let fixedWidth {
            text.frame(width: fixedWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            text.fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Answer media (images & PDFs)

/// Downloads and caches the media an answer references. One shared instance so
/// the several mounted copies of a turn (visible thread, height probe, blur
/// overlays) resolve a URL to ONE download: finished outcomes are cached,
/// in-flight fetches are joined. http/https only — answer text comes from an
/// LLM, so every other scheme (file://, custom) stays inert, matching the link
/// policy in `InlineMarkdownText`.
@MainActor
final class AnswerMediaLoader {
    static let shared = AnswerMediaLoader()

    /// A rendered PDF preview: page 1 plus how much more there is.
    struct PDFPreview {
        let firstPage: NSImage
        let pageCount: Int
    }

    enum Outcome {
        case image(NSImage)
        case pdf(PDFPreview)
        case failed
    }

    private enum Kind { case image, pdf }

    /// By `memoryKey`, least recently used first in `order`. A decoded picture
    /// is up to 10 MB, so the pictures are bounded by their bytes as well as
    /// their number, and dropped when no message list has been on screen for a
    /// while (`ChatMemory`): a view keeps its own, and the file is on disk.
    private var cache: [String: Outcome] = [:]
    private var order: [String] = []
    private static let countCap = 64
    private static let pixelByteCap = 64 * 1024 * 1024
    /// The entry that answers for a bare reference, whatever its base.
    private var aliases: [String: String] = [:]
    /// The compose pictures the lightbox pages, which have no file yet: the
    /// last set shown.
    private var seeded: [String: NSImage] = [:]
    private var inflight: [String: Task<Outcome, Never>] = [:]

    /// More than this is a mistake to pull down for a chat answer.
    private nonisolated static let byteCap = 30 * 1024 * 1024
    /// Decode bound — the panel shows ~700 device pixels, so a 12-megapixel
    /// photograph should cost a thumbnail's memory, not a 50 MB bitmap.
    private nonisolated static let maxPixel: CGFloat = 1600

    func image(for urlString: String, base: URL? = nil) async -> Outcome {
        await outcome(for: urlString, as: .image, base: base)
    }

    /// Park already-decoded bitmaps under keys the lightbox can page.
    /// Used by compose thumbnails, which have pixels but no file yet.
    func seedImages(_ images: [String: NSImage]) { seeded = images }

    /// Drops the decoded pictures. What failed is remembered.
    func releaseIdle() {
        for key in order { if case .failed? = cache[key] { continue } else { drop(key) } }
        order.removeAll { cache[$0] == nil }
        if !ImageLightboxCenter.shared.isPresented { seeded = [:] }
    }

    private func drop(_ key: String) {
        cache[key] = nil
        aliases = aliases.filter { $0.value != key }
    }

    private func lookup(_ urlString: String, base: URL?) -> Outcome? {
        let own = memoryKey(urlString, base: base)
        let key = cache[own] != nil ? own : aliases[urlString] ?? own
        guard let found = cache[key] else { return seeded[urlString].map { .image($0) } }
        if order.last != key, let at = order.firstIndex(of: key) {
            order.remove(at: at)
            order.append(key)
        }
        return found
    }

    private func keep(_ result: Outcome, key: String, urlString: String) {
        cache[key] = result
        aliases[urlString] = key
        order.removeAll { $0 == key }
        order.append(key)
        var bytes = order.reduce(0) { $0 + (cache[$1].map(Self.pixelBytes) ?? 0) }
        while order.count > 1, order.count > Self.countCap || bytes > Self.pixelByteCap {
            let oldest = order.removeFirst()
            bytes -= cache[oldest].map(Self.pixelBytes) ?? 0
            drop(oldest)
        }
    }

    private static func pixelBytes(_ outcome: Outcome) -> Int {
        let image: NSImage
        switch outcome {
        case .image(let picture): image = picture
        case .pdf(let preview): image = preview.firstPage
        case .failed: return 0
        }
        guard let rep = image.representations.first else { return 0 }
        return max(rep.pixelsWide, Int(image.size.width)) * max(rep.pixelsHigh, Int(image.size.height)) * 4
    }

    func pdf(for urlString: String, base: URL? = nil) async -> Outcome {
        await outcome(for: urlString, as: .pdf, base: base)
    }

    /// Turn a markdown image target into a loadable URL. http(s) pass through;
    /// `file://` and absolute POSIX paths load from disk; a relative path like
    /// Grok's `images/1.jpg` is resolved against `base` (the agent project, or
    /// the chat turn's working directory).
    nonisolated static func resolve(_ urlString: String, base: URL?) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            if scheme == "http" || scheme == "https" || scheme == "file" { return url }
        }
        if trimmed.hasPrefix("/") { return URL(fileURLWithPath: trimmed) }
        if let base {
            return base.appendingPathComponent(trimmed).standardizedFileURL
        }
        if trimmed.hasPrefix("file:") { return URL(string: trimmed) }
        return nil
    }

    private func memoryKey(_ urlString: String, base: URL?) -> String {
        (base?.path ?? "") + "\u{1e}" + urlString
    }

    /// What an earlier load of this reference produced, if it is still in memory.
    func cached(_ urlString: String, base: URL?) -> Outcome? {
        lookup(urlString, base: base)
    }

    /// Point sizes of images decoded before, by `durableName`, kept across
    /// launches so a view can hold an image's room before its pixels are back.
    private lazy var imageSizes: [String: CGSize] = {
        guard let data = try? Data(contentsOf: Self.imageSizesURL),
              let pairs = try? JSONDecoder().decode([String: [CGFloat]].self, from: data)
        else { return [:] }
        return pairs.compactMapValues { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
    }()

    private nonisolated static var imageSizesURL: URL {
        durableDirectory.appendingPathComponent("sizes.json")
    }

    private static let sizesQueue = DispatchQueue(label: "AnswerMediaLoader.sizes", qos: .utility)

    /// An absolute reference names the same image under any base directory, so
    /// its size is kept without one: a view can look it up before it can read
    /// the base from its environment.
    private nonisolated static func sizeName(_ urlString: String, base: URL?) -> String {
        durableName(urlString, base: resolve(urlString, base: nil) == nil ? base : nil)
    }

    /// The size this image had the last time it was decoded.
    func knownImageSize(_ urlString: String, base: URL?) -> CGSize? {
        if case .image(let image)? = cached(urlString, base: base) { return image.size }
        return imageSizes[Self.sizeName(urlString, base: base)]
    }

    private func rememberImageSize(_ size: CGSize, _ urlString: String, base: URL?) {
        let name = Self.sizeName(urlString, base: base)
        guard imageSizes[name] != size else { return }
        imageSizes[name] = size
        let pairs = imageSizes.mapValues { [$0.width, $0.height] }
        Self.sizesQueue.async {
            guard let data = try? JSONEncoder().encode(pairs) else { return }
            try? FileManager.default.createDirectory(at: Self.durableDirectory,
                                                     withIntermediateDirectories: true)
            try? data.write(to: Self.imageSizesURL, options: .atomic)
        }
    }

    private func outcome(for urlString: String, as kind: Kind, base: URL?) async -> Outcome {
        let key = memoryKey(urlString, base: base)
        if let hit = lookup(urlString, base: base) { return hit }
        if let running = inflight[key] ?? inflight[urlString] { return await running.value }
        let task = Task { await Self.fetch(urlString, as: kind, base: base) }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        keep(result, key: key, urlString: urlString)
        if case .image(let image) = result {
            rememberImageSize(image.size, urlString, base: base)
        }
        return result
    }

    /// The off-main part: download or read, bound, decode. `nonisolated` so the
    /// fetch runs on the concurrency pool, not the main thread this class lives on.
    private nonisolated static func fetch(_ urlString: String, as kind: Kind,
                                          base: URL?) async -> Outcome {
        let durableKey = durableName(urlString, base: base)
        if let cached = readDurable(durableKey) {
            return decode(cached, as: kind)
        }
        guard let url = resolve(urlString, base: base) else { return .failed }

        let data: Data
        if url.isFileURL {
            guard let bytes = try? Data(contentsOf: url), bytes.count <= byteCap
            else { return .failed }
            data = bytes
        } else {
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let (bytes, response) = try? await URLSession.shared.data(from: url),
                  bytes.count <= byteCap,
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true
            else { return .failed }
            data = bytes
        }

        let outcome = decode(data, as: kind)
        if case .failed = outcome { return outcome }
        writeDurable(durableKey, data)
        return outcome
    }

    private nonisolated static func decode(_ data: Data, as kind: Kind) -> Outcome {
        switch kind {
        case .image:
            guard let image = downsampled(data) else { return .failed }
            return .image(image)
        case .pdf:
            guard let doc = PDFDocument(data: data), doc.pageCount > 0,
                  let page = doc.page(at: 0)
            else { return .failed }
            let bounds = page.bounds(for: .mediaBox)
            let scale = min(2, 1200 / max(bounds.width, 1))
            let size = NSSize(width: bounds.width * scale, height: bounds.height * scale)
            return .pdf(PDFPreview(firstPage: page.thumbnail(of: size, for: .mediaBox),
                                   pageCount: doc.pageCount))
        }
    }

    private nonisolated static var durableDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Notch", isDirectory: true)
            .appendingPathComponent("AnswerMedia", isDirectory: true)
    }

    private nonisolated static func durableName(_ urlString: String, base: URL?) -> String {
        let raw = (base?.path ?? "") + "\u{1e}" + urlString
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func durableURL(_ name: String) -> URL {
        durableDirectory.appendingPathComponent(name)
    }

    private nonisolated static func readDurable(_ name: String) -> Data? {
        let url = durableURL(name)
        guard let data = try? Data(contentsOf: url), data.count <= byteCap, !data.isEmpty
        else { return nil }
        return data
    }

    private nonisolated static func writeDurable(_ name: String, _ data: Data) {
        let dir = durableDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: durableURL(name), options: .atomic)
    }

    /// Decode via ImageIO with a pixel cap (also normalises EXIF rotation).
    private nonisolated static func downsampled(_ data: Data) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

/// Open a media reference in the default app — same scheme gate as the loader.
@MainActor
private func openAnswerMediaURL(_ urlString: String) {
    guard let url = AnswerMediaLoader.resolve(urlString, base: nil) else { return }
    let scheme = url.scheme?.lowercased()
    if scheme == "http" || scheme == "https" || url.isFileURL {
        LinkGate.shared.open(url)
    }
}

/// The shape media takes while its download is in flight — a quiet island of
/// fixed height, so the panel settles in one reflow when the pixels land.
private struct MediaLoadingPlaceholder: View {
    @Environment(\.chatBubbleGlass) private var onDesktop

    var body: some View {
        RoundedRectangle.control
            .fill(onDesktop ? Color.clear : Tokens.wellFill)
            .frame(height: 120)
            .overlay(ProgressView().controlSize(.small).tint(Tokens.ink.opacity(0.4)))
            .overlay(
                RoundedRectangle.control
                    .strokeBorder(onDesktop ? Color.clear : Tokens.hairline, lineWidth: 0.5)
            )
            .modifier(OptionalSmokedGlass(radius: Tokens.Radius.control, on: onDesktop))
    }
}

/// The degraded form of a media reference whose download failed (or whose
/// bytes weren't what the syntax claimed): a compact link-out chip, so the
/// reference is still reachable, never silently dropped. Not private: the
/// lightbox wears the same chip for its way out to the source.
struct MediaLinkChip: View {
    /// The leading glyph that says what KIND of thing failed to load. Nil where
    /// the chip is a plain way out to the source and the kind is already obvious
    /// (the lightbox's link, under the picture itself).
    var icon: String?
    let label: String
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1
    let action: () -> Void
    @Environment(\.chatBubbleGlass) private var onDesktop

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(icon: icon)
                        .sfFont(baseFont - 3, weight: .medium)
                }
                Text(label)
                    .sfFont(baseFont - 1)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(icon: "arrow.up.right")
                    .sfFont(baseFont - 5, weight: .semibold)
                    .opacity(0.6)
            }
            .foregroundStyle(color.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                if onDesktop {
                    Color.clear.smokedGlass(radius: 16)
                } else {
                    Capsule(style: .continuous)
                        .fill(Tokens.wellFill)
                        .overlay(Capsule(style: .continuous).strokeBorder(Tokens.hairline, lineWidth: 0.5))
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
    }
}

/// One `![alt](url)` reference as an inline image island. Spans the answer's
/// width (left-aligned, never upscaled past its natural size); tapping opens the
/// source in the browser.
private struct AnswerImageView: View {
    let alt: String
    let urlString: String
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1

    /// Height ceiling for a tall image — enforced by capping the *width* instead
    /// of the height, so the frame keeps hugging the image (a maxHeight would
    /// pillarbox it inside a wider border).
    private static let heightCap: CGFloat = 360

    /// Nil on a surface with no lightbox over it (a preview, settings copy) —
    /// there the tap falls back to opening the source.
    @Environment(\.imageLightboxHostID) private var lightboxHostID
    @Environment(\.answerMediaBaseDirectory) private var mediaBase
    @Environment(\.chatBubbleGlass) private var onDesktop

    @State private var outcome: AnswerMediaLoader.Outcome?
    /// Set only while the pixels are not back yet: the size this image had when
    /// it was last decoded, so the placeholder holds exactly its room.
    @State private var knownSize: CGSize?

    init(alt: String, urlString: String, baseFont: CGFloat = Tokens.TypeSize.reading,
         color: Color = Tokens.text1) {
        self.alt = alt
        self.urlString = urlString
        self.baseFont = baseFont
        self.color = color
        // The base directory is an environment value, not readable here; a
        // relative path misses and waits for the task like before.
        let loader = AnswerMediaLoader.shared
        _outcome = State(initialValue: loader.cached(urlString, base: nil))
        _knownSize = State(initialValue: loader.knownImageSize(urlString, base: nil))
    }

    var body: some View {
        Group {
            switch outcome {
            case .image(let image):
                let ratio = image.size.width / max(image.size.height, 1)
                // Tapping opens the image itself (`ImageLightbox`), not the
                // browser — same gesture a card in a gallery answers to. The
                // source stays one chip away, inside the lightbox.
                Button {
                    if let hostID = lightboxHostID {
                        ImageLightboxCenter.shared.present(
                            .init(images: [AnswerImageRef(alt: alt, urlString: urlString)],
                                  index: 0, host: hostID)
                        )
                    } else {
                        openAnswerMediaURL(urlString)
                    }
                } label: {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(ratio, contentMode: .fit)
                        .frame(maxWidth: min(image.size.width, Self.heightCap * ratio))
                        .clipShape(RoundedRectangle.control)
                        .overlay(
                            RoundedRectangle.control
                                .strokeBorder(Tokens.hairline, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
                .accessibilityLabel(alt.isEmpty ? "image" : alt)
            case .failed:
                // An image that does not load is not shown: a chip to the same
                // dead address only sends the reader to a 404.
                EmptyView()
            case .pdf:
                MediaLinkChip(icon: "photo",
                              label: alt.isEmpty ? (URL(string: urlString)?.host ?? urlString) : alt,
                              baseFont: baseFont, color: color) {
                    openAnswerMediaURL(urlString)
                }
            case nil:
                if let knownSize {
                    let ratio = knownSize.width / max(knownSize.height, 1)
                    RoundedRectangle.control
                        .fill(onDesktop ? Color.clear : Tokens.wellFill)
                        .aspectRatio(ratio, contentMode: .fit)
                        .frame(maxWidth: min(knownSize.width, Self.heightCap * ratio))
                        .modifier(OptionalSmokedGlass(radius: Tokens.Radius.control, on: onDesktop))
                } else {
                    MediaLoadingPlaceholder()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: urlString + (mediaBase?.path ?? "")) {
            let loader = AnswerMediaLoader.shared
            if outcome == nil, knownSize == nil {
                knownSize = loader.knownImageSize(urlString, base: mediaBase)
            }
            outcome = await loader.image(for: urlString, base: mediaBase)
        }
    }
}

/// A `.pdf` reference as a document island: the first page, then a footer with
/// the document's name and page count. Tapping opens the PDF itself.
private struct AnswerPDFView: View {
    let title: String
    let urlString: String
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var color: Color = Tokens.text1

    @Environment(\.answerMediaBaseDirectory) private var mediaBase
    @Environment(\.chatBubbleGlass) private var onDesktop
    @State private var outcome: AnswerMediaLoader.Outcome?

    var body: some View {
        Group {
            switch outcome {
            case .pdf(let preview):
                Button { openAnswerMediaURL(urlString) } label: {
                    VStack(spacing: 0) {
                        Image(nsImage: preview.firstPage)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 240)
                            .frame(maxWidth: .infinity)
                        Divider().overlay(Tokens.hairline)
                        HStack(spacing: 6) {
                            Image(icon: "doc.text")
                                .sfFont(baseFont - 3, weight: .medium)
                            Text(displayTitle)
                                .sfFont(baseFont - 1, weight: .medium)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(preview.pageCount == 1 ? "1 page" : "\(preview.pageCount) pages")
                                .sfFont(baseFont - 2)
                                .opacity(0.55)
                            Image(icon: "arrow.up.right")
                                .sfFont(baseFont - 5, weight: .semibold)
                                .opacity(0.6)
                        }
                        .foregroundStyle(color.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    }
                    .background(
                        RoundedRectangle.control
                            .fill(onDesktop ? Color.clear : Tokens.wellFill)
                    )
                    .clipShape(RoundedRectangle.control)
                    .overlay(
                        RoundedRectangle.control
                            .strokeBorder(onDesktop ? Color.clear : Tokens.hairline, lineWidth: 0.5)
                    )
                    .modifier(OptionalSmokedGlass(radius: Tokens.Radius.control, on: onDesktop))
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
                .accessibilityLabel(displayTitle)
            case .image, .failed:
                MediaLinkChip(icon: "doc.text", label: displayTitle,
                              baseFont: baseFont, color: color) {
                    openAnswerMediaURL(urlString)
                }
            case nil:
                MediaLoadingPlaceholder()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: urlString + (mediaBase?.path ?? "")) {
            outcome = await AnswerMediaLoader.shared.pdf(for: urlString, base: mediaBase)
        }
    }

    private var displayTitle: String {
        if !title.isEmpty { return title }
        let name = URL(string: urlString)?.lastPathComponent ?? ""
        return name.isEmpty ? urlString : name
    }
}

/// A code island with its own ghost one-tap copy button. Split out of
/// `MarkdownBlocks.row(for:)` so it can hold the `hovering`/`copied` `@State` the
/// button needs. The button is a tap target overlaid on the island — independent of
/// scroll position and text-selection hit-testing — so it works identically while
/// the answer streams (once the closing fence parses this block into the tree) and
/// after it settles, where multi-line drag-select on the narrow panel is unreliable.
///
/// The button is *sticky*: it rides the top-right corner of the island's VISIBLE
/// part, not of its layout frame. A long block is usually taller than the thread's
/// viewport, so a corner-pinned button scrolls away with the block's first line and
/// the copy affordance disappears exactly when the block is big enough to need it.
/// See `stickyOffset(in:)`.
struct CodeBlockView: View {
    let text: String
    /// The fence's language tag, which picks the colours (`CodeHighlighter`).
    var language: String? = nil
    let baseFont: CGFloat
    let color: Color
    /// Fired after the in-app pasteboard write so the owner can re-baseline the
    /// clipboard and keep this copy from being re-injected into the next Ask.
    let onInAppCopy: (() -> Void)?
    /// What the copy button copies when it differs from what is shown (a
    /// display copy cut short for layout). Nil copies `text`.
    var copyText: String? = nil

    @Environment(\.stickyScrollTopInset) private var stickyTopInset
    @Environment(\.notchScrollController) private var list
    @Environment(\.answerCardInnerMetrics) private var enclosingMetrics
    @Environment(\.textScale) private var textScale

    @State private var hovering = false
    @State private var copied = false
    /// The copy button's sticky drop (`stickyOffset(in:)`).
    @State private var stickyY: CGFloat = 0
    /// The block's drawn height. A block no taller than the button's corner box
    /// is one line: the button centers on that line instead of riding the top.
    @State private var blockHeight: CGFloat = 0
    private var singleLine: Bool { blockHeight > 0 && blockHeight <= Self.side + Self.inset * 2 + 4 }
    /// A block longer than `foldOver` lines shows its first `foldTo` until the
    /// toggle under it is pressed. Copy always takes the whole block.
    @State private var unfolded = false
    private static let foldOver = 30
    private static let foldTo = 12

    /// Long lines wrap (the default) or run on and scroll sideways. Offered
    /// only when a line is wider than the block (`overflows`).
    @State private var wraps = true
    /// The block's drawn width, which `overflows` measures lines against.
    @State private var blockWidth: CGFloat = 0

    private var lineCount: Int { text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 } }
    /// A line of the shown text is wider than the room for it. Estimated from
    /// the longest line's character count in the monospaced font, so the
    /// block is laid out once.
    private var overflows: Bool {
        guard !isDraft, blockWidth > 0 else { return false }
        let longest = shownText.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { max($0, $1.count) }
        let room = blockWidth - 20 - Self.side * 2
        return CGFloat(longest) * (baseFont - 1) * 0.6 > room
    }
    /// Room kept clear on the right for the buttons in the corner.
    private var trailingRoom: CGFloat { overflows ? Self.side * 2 : Self.side }
    /// A `draft` fence holds a piece the user will paste whole (an email, a
    /// post): it reads as body text, never folds, and copies as written.
    private var isDraft: Bool { language?.lowercased() == "draft" }
    private var folds: Bool { !isDraft && lineCount > Self.foldOver }

    /// What the island shows: the whole block, or its first `foldTo` lines.
    private var shownText: String {
        guard folds, !unfolded else { return text }
        return text.split(separator: "\n", maxSplits: Self.foldTo, omittingEmptySubsequences: false)
            .prefix(Self.foldTo).joined(separator: "\n")
    }

    /// The button's own box, and its inset off the island's corner — the SAME on
    /// both edges, so the glass circle reads as concentric inside the island's 8pt
    /// radius instead of hanging off-centre. It clears macOS's overlay scroller
    /// (which floats above the scroll content without taking layout space) because
    /// the thread stack is already inset 8pt from the viewport's right edge.
    private static let side: CGFloat = 26
    private static let inset: CGFloat = 8

    var body: some View {
        let cornerRadius = enclosingMetrics?.radius ?? Tokens.Radius.inset
        let horizontalOutset = enclosingMetrics?.horizontalOutset ?? 0
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            if isDraft {
                Text(text)
                    .sfFont(baseFont)
                    .tracking(-0.05)
                    .lineSpacing(baseFont * 0.6)
                    .foregroundStyle(color)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    // Keeps the first line clear of the copy chip.
                    .padding(.trailing, Self.side)
            } else if wraps || !overflows {
                codeText
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    // Keeps the line clear of the copy button.
                    .padding(.trailing, trailingRoom)
            } else {
                // Lines run on and the block scrolls sideways, inside the
                // text column (the table's scroller, `MarkdownTableView`).
                NotchScrollView(.horizontal) {
                    codeText
                        .textSelection(.enabled)
                        .fixedSize()
                        .padding(.trailing, trailingRoom)
                }
            }
            // The question bubble's Show more toggle, in its quiet text4.
            if folds {
                Button {
                    withAnimation(.easeOut(duration: Tokens.hoverFade)) { unfolded.toggle() }
                } label: {
                    Text(unfolded ? L("bubble.showLess") : L("code.showAllLines", lineCount))
                        .sfFont(Tokens.TypeSize.meta, weight: .medium)
                        .tracking(0.2)
                        .foregroundStyle(Tokens.text4)
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
            }
        }
            .padding(.horizontal, 10 + horizontalOutset)
            .padding(.vertical, 8)
            .background(
                shape
                    .fill(Tokens.wellFill)
            )
            .overlay(
                shape
                    .strokeBorder(Tokens.hairline, lineWidth: 0.5)
            )
            .overlay(alignment: singleLine ? .trailing : .topTrailing) {
                if singleLine {
                    cornerButtons
                        .padding(.trailing, Self.inset)
                } else {
                    cornerButtons
                        .padding(Self.inset)
                        .offset(y: stickyY)
                }
            }
            .padding(.horizontal, -horizontalOutset)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { blockHeight = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { blockWidth = $0 }
            // Read on every scroll frame, but the button only redraws when the
            // clamped offset changes — a block fully in view or off screen keeps
            // the same value, so a long thread's other blocks stay put while one
            // scrolls past (a GeometryReader here rebuilt every block's button
            // on every frame).
            .onGeometryChange(for: CGFloat.self) { stickyOffset(in: $0) } action: { if list == nil { stickyY = $0 } }
            .background {
                // In a list AppKit scrolls (the notch's thread) SwiftUI knows
                // of no scroll view.
                if list != nil, stickyTopInset > 0 {
                    ListTopReader { top, height in
                        let y = stickyOffset(top: top, height: height)
                        if y != stickyY { stickyY = y }
                    }
                }
            }
            .onHover { hovering = $0 }
    }

    private var codeText: Text {
        Text(CodeHighlighter.highlighted(shownText, language: language))
            .font(.system(size: (baseFont - 1) * textScale, weight: .regular, design: .monospaced))
            .foregroundStyle(color)
    }

    /// The wrap toggle, when a line overflows, then copy.
    private var cornerButtons: some View {
        HStack(spacing: 0) {
            if overflows { wrapButton }
            copyButton
        }
    }

    /// Same bare glyph as the copy button. Full strength while lines run on,
    /// so the block shows it is not in its default state.
    private var wrapButton: some View {
        Button {
            withAnimation(.easeOut(duration: Tokens.hoverFade)) { wraps.toggle() }
        } label: {
            Image(icon: "text.alignleft")
                .sfFont(Tokens.TypeSize.label, weight: .regular)
                .foregroundStyle(hovering || !wraps ? Tokens.text1 : Tokens.text3)
                .frame(width: Self.side, height: Self.side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .exemptsDoubleClickPin()
        .opacity(hovering || !wraps ? 1.0 : 0.6)
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .notchTooltip(L(wraps ? "code.wrap.off" : "code.wrap.on"))
        .accessibilityLabel(L(wraps ? "code.wrap.off" : "code.wrap.on"))
    }

    private var copyButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copyText ?? text, forType: .string)
            onInAppCopy?()
            Haptics.confirm()
            withAnimation(.easeOut(duration: 0.15)) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation(.easeOut(duration: 0.25)) { copied = false }
            }
        } label: {
            Image(icon: copied ? "checkmark" : "doc.on.doc")
                .sfFont(Tokens.TypeSize.label, weight: .regular)
                .foregroundStyle(hovering || copied ? Tokens.text1 : Tokens.text3)
                // Native SF Symbols swap — the doc morphs to the check
                // instead of hard-cutting.
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Self.side, height: Self.side)
                // A bare glyph, no glass circle behind it.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Quiet at rest, full on hover and while showing the check.
        .opacity(copied ? 1.0 : hovering ? 1.0 : 0.6)
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        .animation(.easeOut(duration: 0.15), value: copied)
    }

    /// How far down the island the button has to travel to stay in the reader's
    /// view. `bounds(of: .scrollView)` hands back the thread scroller's visible
    /// rect **in this island's own coordinates**, so a positive `minY` is exactly
    /// the slice of the block that has scrolled up past the viewport's top edge —
    /// push the button down by that much (plus the host's dissolve band, see
    /// `stickyScrollTopInset`) and it holds the visible top-right corner.
    ///
    /// Clamped at both ends: never above the island's own top (a block sitting
    /// fully in view keeps the plain corner placement), and never past its bottom,
    /// so the button leaves with the block instead of hanging off it. Returns 0
    /// wherever there is no scroller at all — the unclipped short-answer layout,
    /// the hidden height probes, the blur overlay copies.
    private func stickyOffset(in geo: GeometryProxy) -> CGFloat {
        guard let visible = geo.bounds(of: .scrollView) else { return 0 }
        return stickyOffset(top: visible.minY, height: geo.size.height)
    }

    private func stickyOffset(top: CGFloat, height: CGFloat) -> CGFloat {
        let travel = max(height - Self.side - Self.inset * 2, 0)
        return min(max(top + stickyTopInset, 0), travel)
    }
}

/// Colours a code island by its fence's language: keywords, strings, comments,
/// numbers and type names, in Xcode's dark-theme hues so they read on the
/// panel's dark glass. Swift, Python, JavaScript/TypeScript, shell, JSON and
/// SQL; any other tag, or none, stays plain. Regex passes in priority order
/// (comments and strings first, so a keyword inside them stays their colour),
/// cached per text because a settled answer's body re-evaluates often and a
/// streaming one asks again on every flush.
enum CodeHighlighter {
    private enum Kind { case comment, string, keyword, number, type }

    private static func color(_ kind: Kind) -> Color {
        switch kind {
        case .comment: return Color(red: 0.49, green: 0.55, blue: 0.62)
        case .string:  return Color(red: 0.99, green: 0.47, blue: 0.40)
        case .keyword: return Color(red: 0.99, green: 0.43, blue: 0.66)
        case .number:  return Color(red: 0.85, green: 0.79, blue: 0.47)
        case .type:    return Color(red: 0.45, green: 0.85, blue: 0.95)
        }
    }

    private struct Grammar {
        var comments: [String]
        var strings: [String]
        var keywords: Set<String>
        var types: Bool
    }

    private static let cStyleComments = [#"//[^\n]*"#, #"/\*[\s\S]*?(?:\*/|\z)"#]
    private static let quoted = [#""(\\.|[^"\\\n])*"?"#, #"'(\\.|[^'\\\n])*'?"#]

    private static func grammar(for language: String?) -> Grammar? {
        switch language?.lowercased() {
        case "swift":
            return Grammar(comments: cStyleComments,
                           strings: [#""{3}[\s\S]*?(?:"{3}|\z)"#, quoted[0]],
                           keywords: ["let", "var", "func", "if", "else", "guard", "return", "for", "in",
                                      "while", "switch", "case", "default", "break", "continue", "struct",
                                      "class", "enum", "protocol", "extension", "import", "init", "self",
                                      "Self", "nil", "true", "false", "try", "catch", "throw", "throws",
                                      "async", "await", "private", "public", "internal", "fileprivate",
                                      "static", "final", "override", "mutating", "where", "some", "any",
                                      "do", "repeat", "defer", "inout", "typealias", "lazy", "weak"],
                           types: true)
        case "python", "py":
            return Grammar(comments: [#"#[^\n]*"#],
                           strings: [#""{3}[\s\S]*?(?:"{3}|\z)"#, #"'{3}[\s\S]*?(?:'{3}|\z)"#] + quoted,
                           keywords: ["def", "class", "return", "if", "elif", "else", "for", "while", "in",
                                      "import", "from", "as", "with", "try", "except", "finally", "raise",
                                      "lambda", "yield", "pass", "break", "continue", "and", "or", "not",
                                      "is", "None", "True", "False", "async", "await", "global", "self"],
                           types: true)
        case "javascript", "js", "jsx", "typescript", "ts", "tsx", "mjs", "cjs":
            return Grammar(comments: cStyleComments,
                           strings: quoted + [#"`(\\.|[^`\\])*`?"#],
                           keywords: ["const", "let", "var", "function", "return", "if", "else", "for",
                                      "while", "of", "in", "switch", "case", "default", "break", "continue",
                                      "class", "extends", "new", "this", "import", "export", "from", "as",
                                      "async", "await", "try", "catch", "finally", "throw", "typeof",
                                      "instanceof", "null", "undefined", "true", "false", "interface",
                                      "type", "enum", "implements", "public", "private", "readonly"],
                           types: true)
        case "shell", "sh", "bash", "zsh", "console":
            return Grammar(comments: [#"(?:^|(?<=\s))#[^\n]*"#],
                           strings: quoted,
                           keywords: ["if", "then", "else", "elif", "fi", "for", "do", "done", "while",
                                      "case", "esac", "in", "function", "export", "local", "return",
                                      "echo", "cd", "sudo", "set"],
                           types: false)
        case "json", "jsonc":
            return Grammar(comments: cStyleComments, strings: [quoted[0]],
                           keywords: ["true", "false", "null"], types: false)
        case "sql":
            return Grammar(comments: [#"--[^\n]*"#, cStyleComments[1]],
                           strings: [quoted[1]],
                           keywords: Set(["select", "from", "where", "and", "or", "not", "insert", "into",
                                          "values", "update", "set", "delete", "create", "table", "drop",
                                          "alter", "join", "left", "right", "inner", "outer", "on", "as",
                                          "group", "by", "order", "having", "limit", "offset", "distinct",
                                          "null", "is", "in", "like", "case", "when", "then", "else", "end",
                                          "primary", "key", "index", "with", "union", "all", "count", "asc", "desc"]
                                .flatMap { [$0, $0.uppercased()] }),
                           types: false)
        default:
            return nil
        }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 64
        return cache
    }()

    private final class Box {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let regexCache = NSCache<NSString, NSRegularExpression>()

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        if let hit = regexCache.object(forKey: pattern as NSString) { return hit }
        guard let made = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return nil }
        regexCache.setObject(made, forKey: pattern as NSString)
        return made
    }

    private static let wordPattern = #"\b[A-Za-z_][A-Za-z0-9_]*\b"#
    private static let numberPattern = #"\b(0x[0-9A-Fa-f_]+|\d[\d_]*(\.\d+)?([eE][+-]?\d+)?)\b"#

    /// `text` with colour runs, or plain when the language is not one of ours.
    /// Past 20 000 characters it stays plain: colouring is not worth the time.
    static func highlighted(_ text: String, language: String?) -> AttributedString {
        guard let grammar = grammar(for: language), text.utf16.count <= 20_000 else {
            return AttributedString(text)
        }
        let lang = language?.lowercased() ?? ""
        let key = "\(lang)\u{1e}\(text)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }

        // A streaming block arrives one chunk longer each flush. Everything
        // before the last line break of the previous text that no span runs
        // across scans and colours the same way again, so that part — its
        // spans and its finished AttributedString — is reused, and only the
        // text after it is scanned and joined anew.
        checkpointLock.lock()
        let base = checkpoint.flatMap { $0.language == lang && text.hasPrefix($0.text) ? $0 : nil }
        checkpointLock.unlock()
        let ns = text as NSString
        let start = base?.cut ?? 0
        let head = base?.head ?? AttributedString()
        let headSpans = base?.spans.filter { $0.0.upperBound <= start } ?? []
        let tail = ns.substring(from: start)
        let tailSpans = scan(tail, grammar)
        let spans = headSpans + tailSpans.map { (NSRange(location: $0.0.location + start, length: $0.0.length), $0.1) }

        // The next flush starts from this text's own last safe line break.
        let cut = max(safeCut(in: text, spans: spans) ?? start, start)
        let local = cut - start
        let newHead = head + build((tail as NSString).substring(to: local),
                                   tailSpans.filter { $0.0.upperBound <= local })
        checkpointLock.lock()
        checkpoint = Checkpoint(language: lang, text: text, spans: spans, cut: cut, head: newHead)
        checkpointLock.unlock()

        let rest = (tail as NSString).substring(from: local)
        let restSpans = tailSpans.filter { $0.0.location >= local }
            .map { (NSRange(location: $0.0.location - local, length: $0.0.length), $0.1) }
        let out = newHead + build(rest, restSpans)
        cache.setObject(Box(out), forKey: key)
        return out
    }

    private struct Checkpoint {
        let language: String
        let text: String
        let spans: [(NSRange, Kind)]
        /// UTF-16 offset of the last safe line break; `head` is the coloured
        /// text before it.
        let cut: Int
        let head: AttributedString
    }
    nonisolated(unsafe) private static var checkpoint: Checkpoint?
    private static let checkpointLock = NSLock()

    /// The UTF-16 offset just after the last line break of `text` that no span
    /// runs across, or nil when there is none.
    private static func safeCut(in text: String, spans: [(NSRange, Kind)]) -> Int? {
        let ns = text as NSString
        var search = NSRange(location: 0, length: ns.length)
        while true {
            let found = ns.range(of: "\n", options: .backwards, range: search)
            guard found.location != NSNotFound else { return nil }
            let cut = found.location + 1
            if !spans.contains(where: { $0.0.location < cut && $0.0.upperBound > found.location }) { return cut }
            search = NSRange(location: 0, length: found.location)
        }
    }

    /// The colour spans of `text`: comments and strings in one left-to-right
    /// scan, so whichever opens first wins and the scan resumes after it (a
    /// `//` or `#` inside a string stays string, a quote inside a comment stays
    /// comment), then numbers, keywords and type names in what is left.
    private static func scan(_ text: String, _ grammar: Grammar) -> [(NSRange, Kind)] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var taken = IndexSet()
        var spans: [(NSRange, Kind)] = []
        func claim(_ range: NSRange, _ kind: Kind) {
            guard range.length > 0,
                  !taken.intersects(integersIn: range.location..<(range.location + range.length)) else { return }
            taken.insert(integersIn: range.location..<(range.location + range.length))
            spans.append((range, kind))
        }
        let comments = grammar.comments.enumerated().map { "(?<c\($0.offset)>\($0.element))" }
        let strings = grammar.strings.enumerated().map { "(?<s\($0.offset)>\($0.element))" }
        if let scan = regex((comments + strings).joined(separator: "|")) {
            for match in scan.matches(in: text, range: whole) {
                let isComment = grammar.comments.indices.contains {
                    match.range(withName: "c\($0)").location != NSNotFound
                }
                claim(match.range, isComment ? .comment : .string)
            }
        }
        regex(numberPattern)?.matches(in: text, range: whole).forEach { claim($0.range, .number) }
        regex(wordPattern)?.matches(in: text, range: whole).forEach { match in
            let word = ns.substring(with: match.range)
            if grammar.keywords.contains(word) {
                claim(match.range, .keyword)
            } else if grammar.types, let first = word.unicodeScalars.first,
                      CharacterSet.uppercaseLetters.contains(first), word.count > 1 {
                claim(match.range, .type)
            }
        }
        return spans
    }

    /// Joins plain and coloured pieces in order. Indexing into one big
    /// AttributedString per span cost a walk from its start each time, which
    /// made a long block's colouring grow with the square of its length.
    private static func build(_ text: String, _ spans: [(NSRange, Kind)]) -> AttributedString {
        let ns = text as NSString
        var out = AttributedString()
        var cursor = 0
        for (range, kind) in spans.sorted(by: { $0.0.location < $1.0.location }) where range.location >= cursor {
            if range.location > cursor {
                out += AttributedString(ns.substring(with: NSRange(location: cursor, length: range.location - cursor)))
            }
            var piece = AttributedString(ns.substring(with: range))
            piece.foregroundColor = color(kind)
            out += piece
            cursor = range.upperBound
        }
        if cursor < ns.length { out += AttributedString(ns.substring(from: cursor)) }
        return out
    }
}

/// One saved attachment, drawn from the history image store by filename. Renders
/// nothing at all when the file is gone (a cleared store, a hand-deleted JPEG) —
/// a missing picture is silence, never a broken-image box.
struct SavedImageThumb: View {
    let file: String
    /// The tile's width. A saved turn sizes this to half its column; the height
    /// follows the picture's own shape.
    var width: CGFloat = 34
    var corner: CGFloat = Tokens.Radius.inset

    /// Height-to-width of the tile: the picture's own ratio, kept between 0.45
    /// (a wide screenshot) and 1.1 (a portrait slab) so one tall capture cannot
    /// push the turn's text out of the thread.
    private var ratio: CGFloat {
        guard let image = NotchModel.historyImage(named: file),
              image.size.width > 0, image.size.height > 0 else { return 0.62 }
        return min(max(image.size.height / image.size.width, 0.45), 1.1)
    }

    var body: some View {
        if let image = NotchModel.historyImage(named: file) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: width, height: width * ratio)
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(Tokens.ink.opacity(0.14), lineWidth: 1)
                )
        }
    }
}

/// A saved attachment that fills the width it is offered, with the height
/// following the picture's shape (clamped like `SavedImageThumb`).
private struct SavedImageTile: View {
    let file: String
    let corner: CGFloat
    /// The picture this tile draws, kept past the cache's own life.
    @State private var loaded: NSImage?

    var body: some View {
        let image = loaded ?? NotchModel.cachedHistoryImage(named: file)
        // The height is known before the picture is read, so nothing moves
        // when it arrives.
        if let size = image?.size ?? NotchModel.historyImageSize(named: file) {
            let ratio: CGFloat = (size.width > 0 && size.height > 0)
                ? min(max(size.height / size.width, 0.45), 1.1)
                : 0.62
            Color.clear
                .aspectRatio(1 / ratio, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(Tokens.ink.opacity(0.14), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .task(id: file) {
                    let name = file
                    if let cached = NotchModel.cachedHistoryImage(named: name) {
                        loaded = cached
                    } else {
                        loaded = await Task.detached(priority: .userInitiated) {
                            NotchModel.historyImage(named: name)
                        }.value
                    }
                }
        }
    }
}

/// Two tiles per row, each half the offered width. Never reports a width wider
/// than it was offered; with no offer it uses `fallbackWidth`.
private struct TwoUpImageGrid: Layout {
    let gap: CGFloat
    private static let fallbackWidth: CGFloat = 280

    private func width(_ proposal: ProposedViewSize) -> CGFloat {
        guard let w = proposal.width, w.isFinite else { return Self.fallbackWidth }
        return max(0, w)
    }

    private func tile(_ width: CGFloat) -> CGFloat { max(0, (width - gap) / 2) }

    private func rowHeights(_ subviews: Subviews, tile: CGFloat) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: 2).map { start in
            subviews[start..<min(start + 2, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: tile, height: nil)).height }
                .max() ?? 0
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = width(proposal)
        let rows = rowHeights(subviews, tile: tile(w))
        let height = rows.reduce(0, +) + gap * CGFloat(max(0, rows.count - 1))
        return CGSize(width: w, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        let t = tile(bounds.width)
        var y = bounds.minY
        for (row, height) in rowHeights(subviews, tile: t).enumerated() {
            for column in 0..<2 {
                let index = row * 2 + column
                guard index < subviews.count else { break }
                subviews[index].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (t + gap), y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: t, height: nil))
            }
            y += height + gap
        }
    }
}

/// The images a SAVED turn rode in with — the copied screenshot an Ask attached, the
/// shots pasted into an agent task — shown above that turn's text wherever a saved
/// thread is read back (the reopened panel, the archive transcript). Two per row at
/// half the column, so an attachment reads as a picture rather than a chip. Clicking
/// one opens the same in-panel lightbox a chat image uses; with no host (a settings
/// copy) it falls back to Preview.
struct SavedTurnImages: View {
    let files: [String]
    /// The right-click menu for one image, given its file URL. Nil: no menu.
    var menu: ((URL) -> [LGDropdownEntry])? = nil

    /// A task can carry up to `NotchModel.agentImageLimit` (20) images. At this
    /// size the grid shows four and counts the rest on the last tile.
    private static let stripMax = 4
    private static let gap: CGFloat = 8
    @Environment(\.imageLightboxHostID) private var lightboxHostID

    private var shown: [String] { Array(files.prefix(Self.stripMax)) }

    /// The rest of the pile, counted on the last tile: (index, hidden count).
    private var overflow: (index: Int, count: Int)? {
        files.count > Self.stripMax
            ? (Self.stripMax - 1, files.count - Self.stripMax)
            : nil
    }

    var body: some View {
        // Tiles take their width from the width the parent offers, not from a
        // measured copy of it: a measured width fed back into the tiles let the
        // grid keep whatever width it first drew at and run past the column.
        TwoUpImageGrid(gap: Self.gap) {
            ForEach(Array(shown.enumerated()), id: \.offset) { offset, file in
                Button { presentLightbox(at: offset) } label: {
                    SavedImageTile(file: file, corner: Tokens.Radius.menu)
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
                .modifier(OptionalContextMenu(entries: menu.map { menu in
                    { menu(NotchModel.historyImageURL(file)) }
                }))
                .overlay(alignment: .bottomTrailing) {
                    if let overflow, overflow.index == offset {
                        Text("+\(overflow.count)")
                            .sfFont(Tokens.TypeSize.caption, weight: .medium)
                            .monospacedDigit()
                            .foregroundStyle(Tokens.text1)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.66)))
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var refs: [AnswerImageRef] {
        files.map {
            AnswerImageRef(alt: "", urlString: NotchModel.historyImageURL($0).absoluteString)
        }
    }

    private func presentLightbox(at index: Int) {
        guard files.indices.contains(index) else { return }
        if let hostID = lightboxHostID {
            ImageLightboxCenter.shared.present(
                .init(images: refs, index: index, host: hostID)
            )
        } else {
            NSWorkspace.shared.open(NotchModel.historyImageURL(files[index]))
        }
    }
}

// MARK: - Agent work trail

/// The transcript of an agent run's work, in the CLI apps' own display grammar:
/// narration the agent wrote between tool calls reads as prose; the tool calls
/// of one round fold into one summary row ("4 commands · 2 file edits") that
/// expands to the individual calls — each of which expands again to the output
/// it captured. Thinking in that same stretch merges into one fold and does
/// not split the calls. Folded by default so a busy run reads as a story, not
/// a wall of terminal lines. Shared by the live agent detail page and a
/// reopened run's record, so the two read identically.
struct AgentWorkTrailView: View {
    let entries: [AgentLogEntry]
    /// Materialize rows lazily (only those near the viewport). The LIVE detail
    /// page turns this on: its trail holds the full log (capped at 300 entries)
    /// and pins to the bottom, so eagerly laying out hundreds of rows — every
    /// one a button with its own chevron — on the tap that opens the page was
    /// a visible stall the chat thread never had; and every ~250ms progress
    /// tick re-ran that full-stack layout while the page stayed up. Lazy, the
    /// mount and each tick only touch the screenful by the tail. Records keep
    /// the eager stack (default): their logs are one settled round's slice
    /// inside a thread whose scroll already manages its own geometry.
    var isLazy: Bool = false
    /// Whether this trail belongs to a round still in flight. Only its LAST
    /// block is exempt from the long-paragraph fold: a block that is still
    /// being written must not collapse under the reader mid-sentence.
    var live: Bool = false
    /// Prose scale for the host surface — the chat answer size on that page.
    /// Trail chrome (thinking, tools, the activity ticker) steps down from this
    /// the same way a chat wait line and a markdown code block do.
    var baseFont: CGFloat = Tokens.TypeSize.reading

    /// Status type one step under the answer — chat's wait line (`baseFont − 2`).
    private var waitFont: CGFloat { max(Tokens.TypeSize.meta, baseFont - 2) }

    /// One display unit of the trail: a prose paragraph, a fold of reasoning, a
    /// plan, a follow-up prompt marker, or a run of tool calls (folded together).
    /// Identified by its first entry's id, which stays stable while a live run
    /// grows the trailing group — so the group's expand state survives streaming.
    private enum Block: Identifiable {
        case prose(AgentLogEntry)
        case thinking(AgentLogEntry)
        case todo(AgentLogEntry)
        case marker(AgentLogEntry)
        case tools([AgentLogEntry])

        var id: UUID {
            switch self {
            case .prose(let e), .marker(let e), .thinking(let e), .todo(let e): return e.id
            case .tools(let run):                                              return run[0].id
            }
        }
    }

    /// One work stretch — thinking plus every tool call until the next
    /// narration, plan, or prompt marker. Thinking does not split the calls
    /// (no Thinking / 3 reads / Thinking / 3 reads); consecutive thoughts merge
    /// into one fold. Narration still starts a new stretch, so the story between
    /// rounds stays in order.
    private var blocks: [Block] {
        var out: [Block] = []
        var thoughts: [AgentLogEntry] = []
        var tools: [AgentLogEntry] = []
        func flushWork() {
            if !thoughts.isEmpty {
                out.append(.thinking(Self.mergedThinking(thoughts)))
                thoughts = []
            }
            if !tools.isEmpty {
                out.append(.tools(tools))
                tools = []
            }
        }
        for entry in entries {
            if entry.kind == .thinking {
                thoughts.append(entry)
                continue
            }
            if entry.mono {
                tools.append(entry)
                continue
            }
            flushWork()
            switch entry.kind {
            case .todo: out.append(.todo(entry))
            default:    out.append(entry.title.hasPrefix("› ") ? .marker(entry) : .prose(entry))
            }
        }
        flushWork()
        return out
    }

    /// Consecutive thinking entries become one fold. First id stays so the
    /// expand state survives as later chunks land.
    private static func mergedThinking(_ entries: [AgentLogEntry]) -> AgentLogEntry {
        guard entries.count > 1 else { return entries[0] }
        var first = entries[0]
        first.title = entries.map(\.title)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return first
    }

    var body: some View {
        if isLazy {
            LazyVStack(alignment: .leading, spacing: 7) { rows }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 7) { rows }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The trail rows themselves — one ForEach, shared by the lazy and eager
    /// containers above. (Lazy containers preserve per-row @State — a group
    /// expanded, an output unfolded — for rows that scroll offscreen, so the
    /// two containers behave identically beyond when layout happens.)
    private var rows: some View {
        let all = blocks
        return ForEach(Array(all.enumerated()), id: \.element.id) { i, block in
            switch block {
            case .tools(let run):
                if run.count == 1 {
                    // A lone call carries its own headline ("$ npm test",
                    // "Editing Foo.swift") — a summary would only hide it.
                    AgentTrailToolRow(entry: run[0], baseFont: baseFont)
                } else {
                    AgentTrailGroupRow(entries: run, baseFont: baseFont)
                }
            case .marker(let entry):
                // A follow-up round's prompt marker — present only in the
                // live trail (the record files the prompt as its own user
                // turn instead). It IS a question the user asked, so it wears
                // the same bubble every other prompt on the page wears — so it
                // doesn't jump the moment the round settles into a real turn.
                UserQuestionBubble(text: String(entry.title.dropFirst(2)),
                                   baseFont: min(Tokens.TypeSize.reading, baseFont),
                                   isAgent: true)
                    .padding(.vertical, 3)
            case .thinking(let entry):
                AgentTrailThinkingRow(text: entry.title, font: waitFont)
            case .todo(let entry):
                AgentTrailPlanRow(entry: entry, baseFont: baseFont)
            case .prose(let entry):
                // Narration is the agent's own words — same MarkdownBlocks and
                // same answer size as a chat turn, one shade quieter so the
                // final report still leads. The block still being written (the
                // live trail's last) never folds.
                AgentTrailProse(text: entry.title,
                                foldable: !(live && i == all.count - 1),
                                baseFont: baseFont)
            }
        }
    }
}

/// A paragraph of the agent's narration. Long ones fold to a readable height
/// with a "show all" line rather than being cut at parse time, so nothing is
/// lost from the record.
private struct AgentTrailProse: View {
    let text: String
    /// False for the block still streaming: folding it would collapse the
    /// paragraph under the reader as it grows.
    var foldable: Bool = true
    var baseFont: CGFloat = Tokens.TypeSize.reading

    @State private var expanded = false

    /// Past this many characters a paragraph is long enough that folding it
    /// helps more than it hides. ~12 lines at the trail's measure.
    private static let foldOver = 1_100
    private static let foldedHeight: CGFloat = 168

    private var folded: Bool { foldable && !expanded && text.count > Self.foldOver }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            MarkdownBlocks(source: text, baseFont: baseFont, color: Tokens.text2)
                .frame(maxHeight: folded ? Self.foldedHeight : nil, alignment: .top)
                .clipShape(VerticalClip())
                // The cut edge tapers instead of guillotining a line in half, so
                // the fold reads as "there's more" rather than as damage.
                .mask(alignment: .top) {
                    if folded {
                        LinearGradient(stops: [.init(color: .black, location: 0.72),
                                               .init(color: .clear, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    } else {
                        Color.black
                    }
                }
            if foldable, text.count > Self.foldOver {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        expanded.toggle()
                    }
                } label: {
                    Text(L(expanded ? "agent.trail.less" : "agent.trail.more"))
                        .sfFont(max(Tokens.TypeSize.meta, baseFont - 2), weight: .medium)
                        .foregroundStyle(Tokens.text4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).exemptsDoubleClickPin()
            }
        }
    }
}

/// The model's own reasoning, folded away behind one quiet line. Collapsed by
/// default on purpose, and folded HERE only: raw reasoning in the activity
/// ticker would put sliding half-sentences on the panel's one live line.
/// The trail stays a record of what was DONE and the thinking is
/// there when you go looking for it.
private struct AgentTrailThinkingRow: View {
    let text: String
    var font: CGFloat = Tokens.TypeSize.form

    var body: some View {
        ThinkingFoldRow(text: text, font: font, showPreview: false)
    }
}

/// The model's thinking channel, folded behind one quiet line. Collapsed by
/// default: while the model is still thinking the header carries a one-line
/// preview so the gist is visible without opening the scratchpad. Once the
/// answer lands the preview drops and the row folds back to the bare
/// "Thinking" line. The agent trail hides the preview entirely because the
/// activity ticker already covered the live phase.
struct ThinkingFoldRow: View {
    let text: String
    var live: Bool = false
    var thinkingSince: Date? = nil
    var font: CGFloat = Tokens.TypeSize.form
    var showPreview: Bool = true
    /// False when a live orb is already on screen right above this row (the
    /// reading block's) — one turn shows one spinner, not one per row.
    var showsOrb: Bool = true

    @State private var expanded = false
    /// Held separately from `text` so the header melts between finished
    /// thoughts instead of racing the token stream.
    @State private var headerPreview: String? = nil
    @State private var lastPreviewSwap = Date.distantPast

    /// Cap the opened scratchpad so a long reasoning dump cannot
    /// stretch the conversation past what the panel can scroll.
    private static let expandedMaxHeight: CGFloat = 80
    /// Taper length at the top and bottom of the scrolling scratchpad.
    private static let expandedFade: CGFloat = 16

    /// How long a live preview line stays before the next settled thought
    /// may replace it. Matches the wait-line dissolve window.
    private static let previewDwell: TimeInterval = 1.2

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                // Don't inherit the island's layout spring — a click on this row
                // would otherwise squash it.
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { expanded.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if live, showsOrb {
                        WaitDots()
                            .centeredOnTextGlyphs(fontSize: font)
                    }
                    if let headerPreview, !expanded {
                        // The preview is the thinking. The word "Thinking" in
                        // front of it says nothing the line doesn't already.
                        Text(headerPreview)
                            .sfFont(font)
                            .foregroundStyle(Tokens.text4)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .id(headerPreview)
                            .transition(.opacity)
                    } else {
                        Text(L("agent.trail.thinking"))
                            .sfFont(font)
                            .italic()
                            .foregroundStyle(Tokens.text4)
                    }
                    Image(icon: "chevron.right")
                        .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                        .foregroundStyle(Tokens.text4)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    if live {
                        WaitElapsedSuffix(since: thinkingSince, font: font)
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ThinkingFoldPressStyle())
            .onAppear { syncPreview(force: true) }
            .onChange(of: text) { _, _ in syncPreview(force: !live) }
            .onChange(of: live) { _, _ in syncPreview(force: true) }

            Group {
                if expanded {
                    ViewThatFits(in: .vertical) {
                        expandedBody
                        NotchScrollView(
                            .vertical,
                            showsIndicators: true,
                            fade: .custom(start: true, end: true, fade: Self.expandedFade)
                        ) {
                            expandedBody
                                // Room for each taper, so the first / last
                                // line sits at full strength at either end.
                                .padding(.vertical, Self.expandedFade / 2)
                        }
                        .frame(height: Self.expandedMaxHeight)
                    }
                    .frame(maxHeight: Self.expandedMaxHeight, alignment: .top)
                    .padding(.leading, 9)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(Tokens.ink.opacity(0.08))
                            .frame(width: 1.5)
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: expanded)
        }
    }

    private var expandedBody: some View {
        Text(text)
            .sfFont(font)
            .foregroundStyle(Tokens.text4)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func syncPreview(force: Bool) {
        // The preview belongs to the live phase only. A settled row keeps just
        // the "Thinking" line — the finished answer is right below it, and a
        // leftover half-sentence of reasoning above it only competes with it.
        guard showPreview, live else {
            withAnimation(.easeInOut(duration: 0.25)) { headerPreview = nil }
            return
        }
        let next = live
            ? ReasoningPreview.settledLine(from: text)
            : ReasoningPreview.line(from: text)
        if next == headerPreview { return }
        // Keep the last finished thought on the header until a new one is ready.
        if live, next == nil { return }
        let now = Date()
        if !force, live, now.timeIntervalSince(lastPreviewSwap) < Self.previewDwell {
            return
        }
        withAnimation(.easeInOut(duration: 0.45)) {
            headerPreview = next
        }
        lastPreviewSwap = now
    }
}

/// No press-scale: the row sits on glass that already moves on the panel's
/// spring, so a squash here would stack on that. A press only dims the row.
private struct ThinkingFoldPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

/// The agent's own plan — one row that the parsers rewrite in place as items
/// tick over, rather than a new row per revision. Always open: a plan is the one
/// thing in the trail you want to see without asking.
private struct AgentTrailPlanRow: View {
    let entry: AgentLogEntry
    var baseFont: CGFloat = Tokens.TypeSize.reading

    private var waitFont: CGFloat { max(Tokens.TypeSize.meta, baseFont - 2) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(entry.title)
                .sfFont(waitFont, weight: .medium)
                .foregroundStyle(Tokens.text4)
            ForEach(Array(AgentTodo.decode(entry.detail ?? "").enumerated()), id: \.offset) { i, item in
                AgentTrailPlanItem(text: item.text, status: item.status,
                                   font: waitFont, order: i)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle.inset
                .fill(Tokens.ink.opacity(0.03))
                .overlay(
                    RoundedRectangle.inset
                        .strokeBorder(Tokens.ink.opacity(0.06), lineWidth: 0.5)
                )
        )
    }

}

/// One checklist line. A status change animates instead of jumping: the glyph
/// swaps with the same `.replace` symbol transition the rest of the panel uses,
/// and a done item's strike draws in from the leading edge. Items that arrive
/// already done start fully struck — only a change seen live animates. `order`
/// staggers the lines a little, so when one item ticks done and the next turns
/// active, the second follows the first.
private struct AgentTrailPlanItem: View {
    let text: String
    let status: AgentTodo.Status
    let font: CGFloat
    let order: Int

    @State private var strike: CGFloat

    init(text: String, status: AgentTodo.Status, font: CGFloat, order: Int) {
        self.text = text
        self.status = status
        self.font = font
        self.order = order
        _strike = State(initialValue: status == .done ? 1 : 0)
    }

    private var change: Animation {
        .easeOut(duration: 0.28).delay(Double(min(order, 6)) * 0.04)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(icon: Self.glyph(status))
                .sfFont(Tokens.TypeSize.caption, weight: .semibold)
                .foregroundStyle(status == .done ? Tokens.text3 : Tokens.text4)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 11)
            Text(text)
                .sfFont(font)
                .foregroundStyle(status == .pending ? Tokens.text4 : Tokens.text2)
                .fixedSize(horizontal: false, vertical: true)
                // The strike is a clear copy of the same text with only its
                // strikethrough showing, revealed left to right — so a wrapped
                // item is struck on every line, as `.strikethrough` would.
                .overlay(alignment: .leading) {
                    Text(text)
                        .sfFont(font)
                        .foregroundStyle(.clear)
                        .strikethrough(true, color: Tokens.text4)
                        .fixedSize(horizontal: false, vertical: true)
                        .mask(alignment: .leading) {
                            GeometryReader { geo in
                                Rectangle().frame(width: geo.size.width * strike)
                            }
                        }
                        .accessibilityHidden(true)
                }
        }
        .animation(change, value: status)
        .onChange(of: status) { _, new in
            withAnimation(change) { strike = new == .done ? 1 : 0 }
        }
    }

    private static func glyph(_ status: AgentTodo.Status) -> String {
        switch status {
        case .done:    return "checkmark.circle.fill"
        case .active:  return "circle.dotted"
        case .pending: return "circle"
        }
    }
}

/// A folded run of consecutive tool calls: one quiet summary line ("4 commands
/// · 2 file edits ›") that expands to the individual calls, each still its own
/// `AgentTrailToolRow`. This is what keeps a busy stretch of work one line
/// tall until the reader actually asks for it.
private struct AgentTrailGroupRow: View {
    let entries: [AgentLogEntry]
    var baseFont: CGFloat = Tokens.TypeSize.reading

    @State private var expanded = false

    private var waitFont: CGFloat { max(Tokens.TypeSize.meta, baseFont - 2) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    expanded.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.summary(entries))
                        .sfFont(waitFont)
                        .foregroundStyle(Tokens.text4)
                        .lineLimit(1)
                    Image(icon: "chevron.right")
                        .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                        .foregroundStyle(Tokens.text4)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entries) { AgentTrailToolRow(entry: $0, baseFont: baseFont) }
                }
                // Indented under the summary, with a hairline rail so the
                // unfolded run reads as the summary's own contents.
                .padding(.leading, 9)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 0.75)
                        .fill(Tokens.ink.opacity(0.08))
                        .frame(width: 1.5)
                }
            }
        }
    }

    /// "4 commands · 2 file edits · 1 search" — counts by the title prefixes the
    /// parsers write ("$ ", "Editing/Creating/Deleting ", "Searching ",
    /// "Read/Reading/Grep/Glob"), anything else counted as a plain tool call.
    private static func summary(_ entries: [AgentLogEntry]) -> String {
        var commands = 0, edits = 0, searches = 0, reads = 0, others = 0
        for e in entries {
            if e.title.hasPrefix("$ ") { commands += 1 }
            else if e.title.hasPrefix("Editing ") || e.title.hasPrefix("Creating ")
                     || e.title.hasPrefix("Deleting ") { edits += 1 }
            else if e.title.hasPrefix("Searching ") { searches += 1 }
            else if e.title.hasPrefix("Read") || e.title.hasPrefix("Grep")
                     || e.title.hasPrefix("Glob") { reads += 1 }
            else { others += 1 }
        }
        var parts: [String] = []
        if commands > 0 { parts.append(commands == 1 ? L("agent.trail.cmd.one") : L("agent.trail.cmd.many", commands)) }
        if edits > 0    { parts.append(edits == 1 ? L("agent.trail.edit.one") : L("agent.trail.edit.many", edits)) }
        if reads > 0    { parts.append(reads == 1 ? L("agent.trail.read.one") : L("agent.trail.read.many", reads)) }
        if searches > 0 { parts.append(searches == 1 ? L("agent.trail.search.one") : L("agent.trail.search.many", searches)) }
        if others > 0   { parts.append(others == 1 ? L("agent.trail.tool.one") : L("agent.trail.tool.many", others)) }
        return parts.joined(separator: " · ")
    }
}

/// One tool call in the trail: the input line in mono, with a disclosure
/// chevron when the tool's output was captured — tapping unfolds the output in
/// a quiet code-block card. Rows without output are inert (nothing to unfold).
private struct AgentTrailToolRow: View {
    let entry: AgentLogEntry
    var baseFont: CGFloat = Tokens.TypeSize.reading

    @State private var expanded = false

    /// The trail's one chrome size, shared with the thinking row, the group
    /// summary and the plan card, so the command line and the "Thinking" line
    /// don't read as different type sizes.
    private var codeFont: CGFloat { max(Tokens.TypeSize.meta, baseFont - 2) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard entry.detail != nil else { return }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    expanded.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.title)
                        .font(.system(size: codeFont, design: .monospaced))
                        .foregroundStyle(Tokens.text4)
                        .lineLimit(expanded ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    if entry.detail != nil {
                        Image(icon: "chevron.right")
                            .sfFont(Tokens.TypeSize.badge, weight: .semibold)
                            .foregroundStyle(Tokens.text4)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()

            if expanded, let detail = entry.detail {
                Group {
                    if entry.kind == .diff {
                        AgentDiffBody(patch: detail, font: codeFont)
                    } else {
                        Text(detail)
                            .font(.system(size: codeFont, design: .monospaced))
                            .foregroundStyle(Tokens.text3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle.inset
                        .fill(Tokens.ink.opacity(0.03))
                        .overlay(
                            RoundedRectangle.inset
                                .strokeBorder(Tokens.ink.opacity(0.06), lineWidth: 0.5)
                        )
                )
            }
        }
    }
}

/// The patch behind a file-editing row: added lines green, removed lines red,
/// everything else quiet. Built from the tool call's own before/after text
/// (`AgentDiff`), which is why a row can show what changed the moment the call
/// is made rather than after the tool answers "the file was updated".
private struct AgentDiffBody: View {
    let patch: String
    var font: CGFloat = Tokens.TypeSize.reading

    /// Muted enough to sit on the panel's glass without shouting, saturated
    /// enough to read as +/− at a glance.
    private static let added = Color(red: 0.45, green: 0.80, blue: 0.55)
    private static let removed = Color(red: 0.95, green: 0.48, blue: 0.45)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(patch.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : String(line))
                    .font(.system(size: font, design: .monospaced))
                    .foregroundStyle(Self.tint(line))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private static func tint(_ line: Substring) -> Color {
        if line.hasPrefix("+") { return added }
        if line.hasPrefix("-") { return removed }
        return Tokens.text4
    }
}

// MARK: - Floating menu card

/// The floating-menu idiom, shared by every little card that pops off the panel
/// in its own window: the `/` command menu and the Ask chip's model quick menu.
///
/// Rows use the same type size (meta), height (26pt) and side padding (10pt)
/// as `LGMenuList`, with at most one trailing accessory (a shortcut chord, a
/// `CLI` tag).
enum MenuCard {
    /// The card's padding around its rows, and each row's around its word.
    static let cardPad: CGFloat = 6
    /// One row for every menu: the model picker's 30pt row and 12pt side padding.
    static let rowPad: CGFloat = 12
    static let fontSize: CGFloat = Tokens.TypeSize.meta
    /// The trailing accessory's type size, and the minimum gap it keeps from the
    /// word (a row's HStack spacing sits on both sides of the `Spacer`) — both
    /// feed `width(titles:)`.
    static let accessoryFontSize: CGFloat = Tokens.TypeSize.caption
    static let accessoryGap: CGFloat = 12
    /// Concentric with the rows: `cardPad` + a row capsule's own radius.
    static let radius: CGFloat = Tokens.Radius.menu
    /// Rows are a fixed height at a fixed spacing, so a card that glides one wash
    /// across its rows (the agent picker) can do the arithmetic instead of
    /// measuring — and every menu keeps the same rhythm.
    static let rowHeight: CGFloat = 30
    static let rowSpacing: CGFloat = 1
    /// Row top to the next row's top.
    static var rowStride: CGFloat { rowHeight + rowSpacing }

    /// The two model menus — Ask's and the Agent card — are one control in two
    /// modes, hung off the same compose row, so they share these numbers: the
    /// card's width (`pickerWidth` is its CONTENT width), and the same row
    /// type as every other menu, a taller row (30pt) and wider side padding
    /// (12pt) so the hover wash clears the word; 3pt each side of a rule.
    static let pickerCardWidth: CGFloat = 184
    static var pickerWidth: CGFloat { pickerCardWidth - cardPad * 2 }
    static let pickerFontSize: CGFloat = Tokens.TypeSize.meta
    static let pickerRowPad: CGFloat = rowPad
    static let pickerRowHeight: CGFloat = rowHeight
    static var pickerRowStride: CGFloat { pickerRowHeight + rowSpacing }
    static let pickerRuleGap: CGFloat = 3
    static let pickerListRows = 4

    /// Slot for a row's trailing switch (`MenuCardRow.isOn`): the mini
    /// `.switch` Settings uses, measured.
    static let switchWidth: CGFloat = 26
    /// Slot for a row's leading glyph (`MenuCardRow.symbol`).
    static let symbolWidth: CGFloat = 16

    /// The width a card needs to show every one of its rows whole: the widest
    /// `word + gap + accessory`, plus both paddings. Measured in the very fonts
    /// SwiftUI will draw them in (`Font.sf` IS the system face, the same trick
    /// `BucketWord.labelWidth` uses) — plain arithmetic instead of a geometry
    /// read, so the card is right on its first frame.
    ///
    /// A point of slack over the measurement: glyphs drawn from a fallback face
    /// (a chord's ⌥, a vendor mark) can round a hair past what the attributed
    /// measure reports, and any overshoot lands on the word as an ellipsis.
    static func width(titles: [(String, String?)], max cap: CGFloat = .infinity,
                      fontSize: CGFloat = MenuCard.fontSize,
                      accessoryFontSize: CGFloat = MenuCard.accessoryFontSize) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let accessoryFont = NSFont.systemFont(ofSize: accessoryFontSize, weight: .regular)
        let widest = titles.map { title, accessory -> CGFloat in
            let word = NSAttributedString(string: title, attributes: [.font: font]).size().width
            guard let accessory else { return word }
            let tail = NSAttributedString(string: accessory,
                                          attributes: [.font: accessoryFont]).size().width
            return word + accessoryGap + tail
        }.max() ?? 0
        return min(ceil(widest) + 2 + (rowPad + cardPad) * 2, cap)
    }

    /// How much wider a word is in the brand face than in the system one at the
    /// same size — `width(titles:)` measures everything in the system face, so a
    /// row drawn in the brand face needs this added or its word truncates.
    static func brandOverhang(_ text: String, fontSize: CGFloat) -> CGFloat {
        guard let brand = NSFont(name: "Prompt-Medium", size: fontSize) else { return 0 }
        let system = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        func measure(_ font: NSFont) -> CGFloat {
            NSAttributedString(string: text, attributes: [.font: font]).size().width
        }
        return max(0, ceil(measure(brand) - measure(system)))
    }
}

/// Geometry and typography of the Recent ⋯ menu. Result metadata cards use
/// these same values so the two floating-card species cannot drift by a point or
/// a font weight again.
enum ManageMenuMetrics {
    static let radius: CGFloat = MenuCard.radius
    static let cardPadding: CGFloat = 6
    static let rowSpacing: CGFloat = 2
    static let rowHorizontalPadding: CGFloat = 10
    static let rowVerticalPadding: CGFloat = 6
    static let rowContentSpacing: CGFloat = 8
    static let fontSize: CGFloat = MenuCard.fontSize
    static let accessoryFontSize: CGFloat = MenuCard.accessoryFontSize
    static var rowTextHeight: CGFloat {
        ceil(NSFont.systemFont(ofSize: fontSize, weight: .medium)
            .boundingRectForFont.height)
    }
}

/// The stable colour wash shared by a Prompt Shortcut everywhere it appears.
/// Its UUID, rather than list position or process-seeded `hashValue`, chooses the
/// hue, so Settings and the compact picker always show the
/// same shortcut with the same light across launches and reordering.
///
/// A shortcut ADDED FROM A TEMPLATE carries its template's CATEGORY as that key
/// instead (`PromptShortcut.paletteKey`), so the card keeps the exact colour it
/// wore in the picker rather than being re-rolled against its new UUID the moment
/// it is saved — and every translation shortcut is the same colour as every other
/// one. One rule, one hue, from the rail you picked it off to every surface it
/// appears on afterwards.
///
/// Not private: surfaces outside a card echo the same hue (the template
/// picker's haze pools the focused card's light under its rail).
enum PromptShortcutCardPalette {
    /// Saturated, not tinted: the card washes these at a strength where a muted
    /// hue would only read as grey. The smoke below them (`.black`) is what
    /// keeps the surface dark, so the pigment itself stays pure.
    static let hues: [Color] = [
        Color(red: 0.16, green: 0.52, blue: 0.84),
        Color(red: 0.44, green: 0.27, blue: 0.84),
        Color(red: 0.80, green: 0.20, blue: 0.44),
        Color(red: 0.84, green: 0.47, blue: 0.11),
        Color(red: 0.08, green: 0.64, blue: 0.49),
    ]

    static func light(_ id: UUID) -> Color {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        let sum = bytes.reduce(0) { $0 &+ Int($1) }
        return hues[sum % hues.count]
    }

    /// The template CATEGORIES are a small fixed set, so their hues are assigned
    /// rather than hashed: byte-summing the strings happens to drop `understand`
    /// and `rewrite` on the same blue, and two groups the eye can't tell apart is
    /// a worse outcome than a hand-written table is inelegant. Position in the
    /// manifest would be the other option and is not stable — a group empties as
    /// its templates are added, and every group after it would shift hue.
    private static let categoryHueIndex: [String: Int] = [
        "understand": 0,    // cool blue
        "rewrite": 1,       // violet
        "respond": 3,       // amber
        "translation": 4,   // teal
    ]

    /// Templates and their groups have stable string keys rather than UUIDs. Known
    /// categories take their assigned hue; anything else the remote library ships
    /// falls back to the UTF-8 bytes, which choose from the exact same palette
    /// consistently across launches and manifest reordering.
    static func light(_ stableKey: String) -> Color {
        if let index = categoryHueIndex[stableKey] { return hues[index] }
        let sum = stableKey.utf8.reduce(0) { $0 &+ Int($1) }
        return hues[sum % hues.count]
    }
}

struct PromptShortcutCardSurface<S: InsettableShape>: View {
    private let light: Color
    private let gradientContrast: Double
    /// System glass samples what is behind it in a backdrop layer the window
    /// server animates on its own clock. A card that stays put never shows that,
    /// but one that MOVES — the template picker's Cover Flow, where cards also
    /// carry a 3D rotation the material cannot sample through — blurs out and
    /// re-resolves a beat behind the card itself. Those cards paint the same
    /// smoked pane instead, drawn in SwiftUI's own frame, so the surface travels
    /// with the card.
    private let liveGlass: Bool
    let hovering: Bool
    let shape: S

    /// `paletteKey` is the template a saved shortcut came from, when it came from
    /// one; the UUID is the fallback for rows written by hand (and by every build
    /// before templates existed, whose colours must not shift under them).
    init(id: UUID, paletteKey: String? = nil, hovering: Bool,
         gradientContrast: Double = 1, liveGlass: Bool = true, shape: S) {
        if let paletteKey, !paletteKey.isEmpty {
            light = PromptShortcutCardPalette.light(paletteKey)
        } else {
            light = PromptShortcutCardPalette.light(id)
        }
        self.gradientContrast = gradientContrast
        self.liveGlass = liveGlass
        self.hovering = hovering
        self.shape = shape
    }

    init(stableKey: String, hovering: Bool, gradientContrast: Double = 1,
         liveGlass: Bool = true, shape: S) {
        light = PromptShortcutCardPalette.light(stableKey)
        self.gradientContrast = gradientContrast
        self.liveGlass = liveGlass
        self.hovering = hovering
        self.shape = shape
    }

    /// A painted stand-in for the system material, for the panes that MOVE.
    /// Glass is read from three things — a smoked body you can still see
    /// through, an edge lit from above, and the bounce of that light along the
    /// inside of the bottom face — and all three can be drawn. What this cannot
    /// do is refract what is behind it; on a card floating over a panel that is
    /// already blurring the desktop there is little left to refract, and the
    /// trade buys a surface that turns and flies in SwiftUI's own frame instead
    /// of snapshotting and re-resolving a beat late.
    private var staticGlassPane: some View {
        ZStack {
            // Thin enough that the panel's own blur still carries through it.
            shape.fill(Self.smoke(dark: 0.38))

            // The body: bright where the light enters at the top, clearing
            // through the middle, picking up again off the bottom face.
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.11), location: 0),
                        .init(color: .white.opacity(0.035), location: 0.38),
                        .init(color: .clear, location: 0.62),
                        .init(color: .white.opacity(0.055), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom))

            // The lit rim. A hard bright line along the top edge and a softer
            // bounce along the bottom is the whole trick — the sides stay dark,
            // which is what keeps it reading as a pane with thickness rather
            // than a stroked rectangle.
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.4), location: 0),
                        .init(color: .white.opacity(0.07), location: 0.3),
                        .init(color: .white.opacity(0.03), location: 0.68),
                        .init(color: .white.opacity(0.2), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
                .blur(radius: 0.5)
        }
    }

    /// The smoke under the pigment: black on dark glass, a white frost in a
    /// light window.
    static func smoke(dark: CGFloat) -> Color {
        Tokens.adaptive(dark: .black.withAlphaComponent(dark),
                        light: .white.withAlphaComponent(0.6))
    }

    var body: some View {
        ZStack {
            // Smoke first, pigment on top of it. The colour is laid at a strength
            // that would be garish on bare glass; sitting over this much black it
            // reads as smoked coloured glass instead of a tint.
            if liveGlass {
                shape.fill(.clear)
                    .nativeGlass(in: shape, tintOpacity: 0.16)
                    .overlay(shape.fill(Self.smoke(dark: 0.36)))
            } else {
                staticGlassPane
            }

            // The body of the glass: the whole pane is coloured, not just its lit
            // corner.
            shape.fill(light.opacity((hovering ? 0.13 : 0.08)
                / max(1, gradientContrast)))

            // Real glass is deepest where the light has travelled furthest
            // through it, so the pigment gathers toward the bottom edge rather
            // than fading out there.
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.3),
                        .init(color: light.opacity((hovering ? 0.12 : 0.075)
                            * gradientContrast), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            // The lit corner.
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: light.opacity((hovering ? 0.19 : 0.13)
                            * gradientContrast), location: 0),
                        .init(color: .white.opacity((hovering ? 0.07 : 0.05)
                            * gradientContrast), location: 0.34),
                        .init(color: .clear, location: 0.84),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .blendMode(.plusLighter)

            // The rim takes the pigment too — a neutral white edge around a
            // coloured pane reads as a sticker laid on it.
            shape.strokeBorder(
                LinearGradient(colors: [light.opacity(hovering ? 0.25 : 0.17),
                                        .white.opacity(0.03)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 0.5)
        }
        .compositingGroup()
    }
}

/// One row of a `MenuCard`: a word, and at most one bit of trailing furniture.
///
/// `selected` is the card's highlight (the `/` menu's shared keyboard+pointer
/// cursor, the Ask menu's armed model) and draws a capsule wash; a hovered
/// unselected row gets the engine pill (`LiquidGlassSelectionPill`), as in
/// `LGMenuList`. Menus that want a detent on each unselected row fire the
/// alignment tap on pointer enter; the model pickers leave that off.
struct MenuCardRow: View {
    let title: String
    /// An SF Symbol drawn before the word. Nil on every ordinary row.
    var symbol: String? = nil
    /// The row's one bit of trailing furniture: a shortcut chord, a `CLI` tag.
    var accessory: String? = nil
    /// An empty Notchi balance: the NO CREDIT chip in the trailing slot.
    var lowBalance: Bool = false
    /// Settings' "New" tag in the trailing slot, with this text: "New" on a
    /// model added recently, "90% OFF" on one on sale.
    var tag: String? = nil
    /// The tag's color: Settings' blue for "New", `Tokens.sale` for a discount.
    var tagTint: Color = Tokens.accent
    /// Notchi's two eyes in the trailing slot, dimmed: marks a row whose
    /// models are Notchi's own. Takes the tag's place.
    var notchiMark: Bool = false
    /// A trailing glyph that only appears under the pointer, for a row that
    /// leaves this surface rather than choosing something in it. Held in the
    /// layout at rest — same as the detail card's scoring link — so arriving on
    /// the row reveals the arrow instead of shuffling the word.
    var hoverSymbol: String? = nil
    /// Draw the word in the brand face rather than the system one. For the
    /// product's own names, which are wordmarks rather than model ids.
    var brandTitle: Bool = false
    /// A row listed but not pickable right now (a Notchi model with no balance
    /// to spend, or any model while Auto is on): the whole row fades and gets
    /// no hover wash.
    var dimmed: Bool = false
    /// The word's colour in place of the menu ink: red on a destructive row.
    var tint: Color? = nil
    /// A leading check on the row in effect, for a list whose highlight follows
    /// the pointer rather than the selection. Non-nil holds the slot, so every
    /// row in the list starts its word at the same x; true draws the check.
    var checkmark: Bool? = nil
    /// A row that heads a folded run of rows rather than choosing anything: the
    /// chevron is always drawn, pointing right while the run is closed and down
    /// while it is open. Nil on every ordinary row.
    var disclosure: Bool? = nil
    /// A setting flipped in place: the row draws Settings' mini switch in the
    /// trailing slot, and a click anywhere on the row flips it. Nil on every
    /// ordinary row.
    var isOn: Bool? = nil
    /// The row's type size, slot and side padding. Defaulted to the `/` menu's
    /// own numbers.
    var fontSize: CGFloat = MenuCard.fontSize
    var accessoryFontSize: CGFloat = MenuCard.accessoryFontSize
    var height: CGFloat = MenuCard.rowHeight
    var horizontalPadding: CGFloat = MenuCard.rowPad
    let selected: Bool
    /// Keep the highlight on whatever the pointer does: the row whose submenu
    /// is open.
    var pinned: Bool = false
    /// Draw the selected wash here. Off for a card that glides ONE wash across
    /// its rows (the agent picker's springy glide) — the row still takes the
    /// selected ink, it just doesn't paint a second highlight under it.
    var wash: Bool = true
    /// Trackpad tap when the pointer enters an unselected row. Off for the
    /// model pickers: sweeping the list is navigation, not a detent.
    var haptic: Bool = true
    /// Prompt Shortcut rows reuse the exact stable colour surface from Settings.
    /// Nil leaves every ordinary menu row on its existing neutral wash.
    var promptShortcutID: UUID? = nil
    /// The template key that shortcut was added from, when it was — see
    /// `PromptShortcutCardSurface`. Nil re-rolls the hue off the UUID.
    var promptShortcutPaletteKey: String? = nil
    /// For menus whose highlight follows the pointer: called as the row catches
    /// the cursor, so hover and the keyboard drive the SAME highlight instead of
    /// painting a second one.
    var onHoverIn: (() -> Void)? = nil
    let action: () -> Void

    @Environment(\.menuCardLight) private var menuCardLight
    @State private var hovering = false
    @State private var rowID = UUID()
    @ObservedObject private var hoverScope = MenuHoverScope.shared

    /// `MenuHighlight` on this row: it is under the pointer; or it holds the
    /// keyboard cursor / armed value while no row is under the pointer; or it
    /// is `pinned` (its submenu is open).
    private var highlighted: Bool {
        if pinned { return true }
        if hoverScope.hovered == rowID { return !dimmed }
        return wash && selected && hoverScope.hovered == nil
    }

    /// The row takes the bright ink: chosen, or carrying the highlight. A row
    /// under the pointer reads the same in every menu, whether or not the menu
    /// moves `selected` with the pointer.
    private var lit: Bool { selected || highlighted }

    /// The trailing word shows in full while the row is under the pointer or
    /// holds the keyboard cursor.
    private var revealsAccessory: Bool { hovering || selected }

    private var titleText: some View {
        Text(title)
            .font(brandTitle
                  ? .brand(fontSize)
                  : .sf(fontSize))
            // A step darker on the white light-mode card, where
            // text3 read too faint.
            .foregroundStyle(tint ?? (lit || (promptShortcutID != nil && hovering)
                ? Tokens.text1 : (menuCardLight ? Tokens.text2 : Tokens.text3)))
    }

    var body: some View {
        let shape = Capsule(style: .continuous)
        return Button(action: action) {
            HStack(spacing: 6) {
                if let checkmark {
                    Image(icon: "checkmark")
                        .sfFont(accessoryFontSize, weight: .semibold)
                        .foregroundStyle(Tokens.text2)
                        .opacity(checkmark ? 1 : 0)
                        .frame(width: MenuCard.symbolWidth)
                }
                if let symbol {
                    Image(icon: symbol)
                        .sfFont(fontSize, weight: .regular)
                        .foregroundStyle(tint ?? (lit ? Tokens.text1 : Tokens.text3))
                        .frame(width: MenuCard.symbolWidth)
                }
                if accessory != nil {
                    // Shares the row with a trailing word: under the pointer
                    // the word gets its full width and the title gives way.
                    FadeTailText { titleText }
                        .layoutPriority(revealsAccessory ? 0 : 1)
                } else {
                    MarqueeTailText(active: hovering) { titleText }
                }
                if lowBalance {
                    Spacer(minLength: 0)
                    LowBalanceTag()
                }
                if notchiMark {
                    Spacer(minLength: 0)
                    NotchiMarkEyes(pose: NotchiMarkPose(), eyeHeight: accessoryFontSize * 0.7, dim: 0.55, outline: 1)
                } else if let tag, !lowBalance {
                    Spacer(minLength: 0)
                    InlineSettingsView.NewBadge(text: tag, tint: tagTint)
                }
                if let accessory {
                    if !lowBalance && tag == nil && !notchiMark { Spacer(minLength: 0) }
                    FadeTailText {
                        Text(accessory)
                            .sfFont(accessoryFontSize, weight: .regular)
                            .foregroundStyle(lit ? Tokens.text2 : Tokens.text4)
                    }
                    .layoutPriority(revealsAccessory ? 1 : 0)
                }
                if let disclosure {
                    if accessory == nil && !lowBalance && tag == nil && !notchiMark { Spacer(minLength: 0) }
                    Image(icon: "chevron.right")
                        .sfFont(accessoryFontSize, weight: .semibold)
                        .foregroundStyle(lit ? Tokens.text2 : Tokens.text4)
                        .rotationEffect(.degrees(disclosure ? 90 : 0))
                }
                if let isOn {
                    if accessory == nil && !lowBalance && tag == nil && !notchiMark && disclosure == nil {
                        Spacer(minLength: 0)
                    }
                    // Drawn, not hit: the row's own button takes the click, so
                    // the whole row flips it and the switch never eats a press.
                    Toggle("", isOn: .constant(isOn))
                        .labelsHidden()
                        .toggleStyle(NotchSwitchToggleStyle())
                        .controlSize(.mini)
                        .tint(Tokens.switchTint)
                        .allowsHitTesting(false)
                }
                if let hoverSymbol {
                    if accessory == nil && !lowBalance && tag == nil && !notchiMark && disclosure == nil {
                        Spacer(minLength: 0)
                    }
                    Image(icon: hoverSymbol)
                        .sfFont(accessoryFontSize + 1, weight: .medium)
                        // Same ink as the row's own word — a brighter glyph beside
                        // a dim label read as two different rows.
                        .foregroundStyle(lit || (promptShortcutID != nil && hovering)
                            ? Tokens.text1 : Tokens.text3)
                        .opacity(hovering ? 1 : 0)
                }
            }
            // Everything on a dimmed row fades together, tags included, so it
            // reads as unavailable rather than as an unselected row.
            .opacity(dimmed ? 0.35 : 1)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if let promptShortcutID {
                    PromptShortcutCardSurface(id: promptShortcutID,
                                              paletteKey: promptShortcutPaletteKey,
                                              hovering: hovering,
                                              shape: shape)
                } else if highlighted {
                    MenuHighlight()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlatePressStyle())
        .onHover { inside in
            hovering = inside
            if !dimmed { hoverScope.hover(rowID, inside) }
            guard inside else { return }
            if haptic, !selected { Haptics.alignment() }
            onHoverIn?()
        }
        .animation(.easeOut(duration: Tokens.rowFade), value: lit)
        .animation(.easeOut(duration: Tokens.rowFade), value: hovering)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// One line of text that, when short of room, fades out its tail instead of
/// ending in "…". The text is drawn at full width and clipped, so an animated
/// change of the room it gets plays as the words sliding into view.
struct FadeTailText<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var fullWidth: CGFloat = 0
    @State private var shownWidth: CGFloat = 0

    private static var fade: CGFloat { 12 }

    var body: some View {
        let cut = fullWidth > shownWidth + 0.5
        // The hidden copy takes the layout: full width ideally, compressible
        // like any one-line text. The visible copy never wraps or truncates.
        content()
            .lineLimit(1)
            .hidden()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shownWidth = $0 }
            .overlay(alignment: .leading) {
                content()
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullWidth = $0 }
            }
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: cut ? Self.fade : 0)
                }
            }
    }
}

/// A single-line menu label that stays still at rest and slowly pans
/// end-to-end while hovered when clipped (e.g. a model name next to a
/// retirement tag), without widening the menu card.
struct MarqueeTailText<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fullWidth: CGFloat = 0
    @State private var shownWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    private static var fade: CGFloat { 10 }
    /// Readable pan speed in points per second.
    private static var pointsPerSecond: Double { 32 }

    private var overflow: CGFloat { max(0, fullWidth - shownWidth) }

    var body: some View {
        let cut = overflow > 1
        let scrolled = offset < -0.5
        let atEnd = cut && -offset >= overflow - 0.5
        content()
            .lineLimit(1)
            .hidden()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shownWidth = $0 }
            .overlay(alignment: .leading) {
                content()
                    .fixedSize()
                    .offset(x: cut ? offset : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullWidth = $0 }
            }
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: scrolled ? Self.fade : 0)
                    Rectangle()
                    LinearGradient(colors: [.black, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: cut && !atEnd ? Self.fade : 0)
                }
            }
            .task(id: "\(active)|\(Int(overflow.rounded()))") {
                guard active, cut, !reduceMotion else {
                    withAnimation(.easeOut(duration: Tokens.hoverFade)) { offset = 0 }
                    return
                }
                offset = 0
                let travel = Double(overflow)
                let duration = max(0.7, travel / Self.pointsPerSecond)
                try? await Task.sleep(nanoseconds: 200_000_000)
                while !Task.isCancelled {
                    withAnimation(.linear(duration: duration)) {
                        offset = -overflow
                    }
                    try? await Task.sleep(nanoseconds: UInt64((duration + 0.9) * 1_000_000_000))
                    guard !Task.isCancelled else { break }
                    withAnimation(.easeInOut(duration: 0.45)) {
                        offset = 0
                    }
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                }
            }
    }
}

/// The card's own material: `.clear` glass refracting what's behind it under a
/// dark veil, a top sheen, and a specular rim — the manage menu's recipe.
///
/// The veil is heavy (0.66) because these cards live in their OWN windows and
/// routinely hang off the island onto whatever the desktop happens to be — a
/// bright Finder window, a white page. Lighter, the words washed out the moment
/// the card left the glass; this makes a menu read the same over anything.
struct MenuCardSlab: View {
    @Environment(\.menuCardLight) private var light
    @ObservedObject private var glass = GlassStore.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MenuCard.radius, style: .continuous)
        if light {
            LightMenuSlab(shape: shape)
        } else {
            darkSlab(shape)
        }
    }

    private func darkSlab(_ shape: RoundedRectangle) -> some View {
        ZStack {
            shape.fill(.clear).nativeGlass(in: shape)
                .overlay(shape.fill(GlassMaterial.smoke(0.56 * glass.level.veilScale)))
            shape
                .fill(LinearGradient(colors: [.white.opacity(0.10), .clear],
                                     startPoint: .top, endPoint: .center))
                .blendMode(.plusLighter)
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.07)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }
}

extension View {
    /// The exact glass slab worn by Recent's ⋯ menu: same radius, veil, sheen,
    /// rim, clipping and shadows. Metadata cards use this instead of the denser
    /// generic `MenuCard` slab.
    func manageMenuCardBackground() -> some View {
        modifier(ManageMenuCardBackground())
    }

    /// The slab behind a menu that draws its own window (the `/` card), plus the
    /// two shadows that lift it off whatever it hangs over.
    func menuCardBackground() -> some View {
        modifier(MenuCardBackground())
    }
}

/// The white glass a menu card wears when opened from the menu bar card in
/// light mode (`menuCardLight`), matching that card's bubbles.
struct LightMenuSlab<S: InsettableShape>: View {
    let shape: S

    var body: some View {
        ZStack {
            shape.fill(.clear).nativeGlass(in: shape, tint: .white, frosted: true)
                .overlay(shape.fill(GlassMaterial.mist(0.55)))
            shape.strokeBorder(Color.white.opacity(0.95), lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }
}

private struct MenuCardBackground: ViewModifier {
    @Environment(\.menuCardLight) private var light

    func body(content: Content) -> some View {
        LiquidGlassPopupChrome(cornerRadius: max(MenuCard.radius, 24)) {
            content
        }
        .environment(\.colorScheme, light ? .light : .dark)
    }
}

private struct ManageMenuCardBackground: ViewModifier {
    @Environment(\.menuCardLight) private var light

    func body(content: Content) -> some View {
        LiquidGlassPopupChrome(cornerRadius: max(ManageMenuMetrics.radius, 24)) {
            content
        }
        .environment(\.colorScheme, light ? .light : .dark)
    }
}

extension View {
    /// The same slab for a menu presented in an `NSPopover` — the popover owns the
    /// window (and its shadow), so this replaces its background instead of drawing
    /// one behind the content. Same call `GlassPopoverBackground` makes.
    func menuCardPresentationBackground() -> some View {
        Group {
            if #available(macOS 13.3, *) {
                environment(\.colorScheme, .dark)
                    .presentationBackground { MenuCardSlab() }
            } else {
                environment(\.colorScheme, .dark)
                    .background { MenuCardSlab() }
            }
        }
    }
}




// MARK: - The answer as an AppKit row

extension AssistantTurnView {
    /// The bubbles of a settled answer that is only text, which
    /// `NativeMessageRow` draws; nil for any other answer. (An answer that
    /// reports a sub-thread looks like any other: nothing here draws
    /// `subThreadTitle`.)
    var nativeParts: [NativeMessageRow.AnswerPart]? {
        guard !streaming, !isAgent, !flat, pendingQuestion == nil, agentTrail.isEmpty,
              onContinue == nil, join?.open() != true, attachedTaskLinks.isEmpty,
              turnID.map({ UnansweredConfirmations.shared.waiting(turn: $0).isEmpty }) ?? true,
              (replyQuote ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              InterruptedNotice.split(text).notice == nil
        else { return nil }
        let layout = linkLayout
        guard hasLeadText else { return nil }
        if layout.hasMore, let turnID {
            // Bubbles still landing one at a time.
            guard pacer.shown(turnID, total: layout.rest.count, streaming: false) == layout.rest.count,
                  !pacer.typing(turnID) else { return nil }
        }
        var out: [NativeMessageRow.AnswerPart] = []
        for (id, segment) in [("lead", .text(layout.lead))] + Self.keyed(layout.rest) {
            let footer = footerKey(id)
            switch segment {
            case .text(let body):
                let blocks = MarkdownParser.parseCached(body)
                guard !blocks.isEmpty, blocks.allSatisfy(\.isPlainText) else { return nil }
                out.append(.init(segment: id, blocks: blocks, source: body, footer: footer))
            case .link(let url, let label):
                out.append(.init(segment: id, blocks: [], source: cardTitle(url, label: label) ?? url.absoluteString,
                                 link: .init(url: url, title: cardTitle(url, label: label)), footer: footer))
            case .media:
                return nil
            }
        }
        return out
    }

    var nativeFont: CGFloat { cardFont }
    var nativeColor: Color { color }

    /// What the chips under a bubble draw and act on; nil without chips.
    private func footerKey(_ segment: String) -> [String]? {
        let mine = reactions(on: segment), notchi = notchiReactions(on: segment)
        let process = segment == "lead" && hasProcessChips
        guard process || !mine.isEmpty || !notchi.isEmpty else { return nil }
        return mine + ["|"] + notchi
            + (process ? ["|"] + captures.map { "\($0.kind) \($0.link ?? "")" } + ["\(showsCloudMark)", "\(mailSetupAction != nil)"] : [])
    }

    /// One bubble's context menu, as its SwiftUI card builds it.
    func nativeMenuEntries(for part: NativeMessageRow.AnswerPart) -> [LGDropdownEntry] {
        answerTurnEntries(segment: part.segment, excerpt: part.source,
                          content: part.link.map { .link(url: $0.url, title: $0.title) } ?? .text)
    }

    /// A link's card in a native row, without its menu: the row opens that.
    func nativeCard(for part: NativeMessageRow.AnswerPart) -> AnyView {
        guard let link = part.link, let turnID else { return AnyView(EmptyView()) }
        return AnyView(LinkCardView(url: link.url, title: link.title, timestamp: sentAt)
            .modifier(BubblePart { [link.title, link.url.absoluteString].compactMap { $0 }.joined(separator: "\n") })
            .modifier(MessageLight(turnID: turnID)))
    }

    /// The chips under a bubble in a native row, 6 pt below it as in `body`.
    func nativeChips(for part: NativeMessageRow.AnswerPart) -> AnyView {
        AnyView(reactionChips(on: part.segment, excerpt: part.source, process: part.segment == "lead"))
    }

    #if DEBUG
    /// Why the answer is not an AppKit row, for `scripts/scroll-bench.sh`.
    var nativeRefusal: String {
        var why = Set<String>()
        if isAgent || !agentTrail.isEmpty { why.insert("agent") }
        if onContinue != nil { why.insert("continue") }
        if !attachedTaskLinks.isEmpty { why.insert("tasks") }
        if !(replyQuote ?? "").isEmpty { why.insert("quote") }
        let layout = linkLayout
        if !hasLeadText { why.insert("noLead") }
        var texts = [layout.lead]
        for segment in layout.rest {
            switch segment {
            case .text(let body): texts.append(body)
            case .link: break
            case .media: why.insert("media")
            }
        }
        for block in texts.flatMap(MarkdownParser.parseCached) where !block.isPlainText {
            why.insert(String(String(describing: block).prefix { $0 != "(" }))
        }
        return why.sorted().joined(separator: "+")
    }
    #endif
}

private extension MarkdownBlock {
    var isPlainText: Bool {
        switch self {
        case .paragraph, .heading, .bullet, .ordered, .quote, .divider: return true
        default: return false
        }
    }
}
