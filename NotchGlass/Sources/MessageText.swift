import AppKit
import CryptoKit
import SwiftUI

// MARK: - Message text laid out ahead of time, drawn by AppKit
//
// Telegram's arrangement for chat text: a message's text is laid out once,
// off the main thread where it can be, and a row on screen only draws that
// layout. A SwiftUI `Text` lays its text out again every time its row is
// built, on the main thread, and a selectable one also builds a text view of
// its own; building the rows a scroll brings into view cost tens of
// milliseconds a frame.
//
// `MessageText` is one paragraph of inline markdown (the text part of a
// `MarkdownBlockRow`). Its layout is a TextKit 1 stack (storage, layout
// manager, container), built for a width and cached by content and width
// (`MessageTextCache`). `MessageTextCache.prefetch` builds layouts on a
// background queue; a row built later takes the finished one, so its main
// thread work is handing the layout to an `NSTextView` and drawing it.
//
// The metrics are SwiftUI's: each line is `ceil(ascender - descender +
// leading)` tall, `lineSpacing` goes between lines only, and the baseline sits
// at the ascender rounded. Measured against `Text` at 12–20.5 pt with and
// without line spacing: the same height and line breaks, the glyphs within
// half a point.

/// The inputs besides the text that decide how a paragraph looks.
struct MessageTextStyle: Hashable {
    var size: CGFloat
    var weight: NSFont.Weight = .regular
    var tracking: CGFloat = 0
    var lineSpacing: CGFloat = 0
    var color: NSColor
    var linkColor: NSColor
    /// The ⌘F query, highlighted wherever it occurs.
    var highlight: String = ""
    /// The text as typed, not parsed as markdown (a question).
    var plain: Bool = false
    /// Lines shown at most, the last cut with an ellipsis; 0 for all.
    var maxLines: Int = 0
    var monospacedDigits: Bool = false

    /// A digest, not the text itself: the caches and the views keep thousands
    /// of keys, and each would be another copy of its paragraph.
    func key(_ raw: String) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(size)|\(weight.rawValue)|\(tracking)|\(lineSpacing)|\(color)|\(linkColor)|\(highlight)|\(plain)|\(maxLines)|\(monospacedDigits)|".utf8))
        hash.update(data: Data(raw.utf8))
        return Data(hash.finalize().prefix(16)).base64EncodedString()
    }
}

/// Colours of message text, worked out once for each appearance. A colour made
/// from a SwiftUI one asks SwiftUI for its value every time it is set, and text
/// drawing sets it for every run of glyphs: that was over half of the time a
/// paragraph took to draw.
enum MessageTextColor {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var made: [String: NSColor] = [:]

    static func resolvedOnce(_ color: NSColor) -> NSColor {
        let key = "\(color)"
        lock.lock(); defer { lock.unlock() }
        if let hit = made[key] { return hit }
        let values = Values()
        let steady = NSColor(name: nil) { values.value(of: color, in: $0) }
        if made.count > 200 { made.removeAll() }
        made[key] = steady
        return steady
    }

    private final class Values: @unchecked Sendable {
        private let lock = NSLock()
        private var known: [NSAppearance.Name: NSColor] = [:]

        func value(of color: NSColor, in appearance: NSAppearance) -> NSColor {
            lock.lock(); defer { lock.unlock() }
            if let hit = known[appearance.name] { return hit }
            var value = color
            appearance.performAsCurrentDrawingAppearance { value = NSColor(cgColor: color.cgColor) ?? color }
            known[appearance.name] = value
            return value
        }
    }
}

/// Draws characters a text style has not drawn yet once, off the main thread,
/// so that the system has their bitmaps when a row draws them: making a
/// bitmap for each new Chinese character took most of a scroll's first frames.
enum MessageGlyphs {
    private static let queue = DispatchQueue(label: "notch.message-glyphs", qos: .userInitiated)
    /// Characters drawn, by style. Only used on `queue`.
    nonisolated(unsafe) private static var seen: [String: Set<Character>] = [:]
    nonisolated(unsafe) private static var context: CGContext?
    private static let side = 256

    static func warm(_ texts: [(raw: String, style: MessageTextStyle)], dark: Bool, scale: CGFloat) {
        guard !texts.isEmpty else { return }
        queue.async {
            for text in texts {
                let style = text.style
                let key = "\(style.size)|\(style.weight.rawValue)|\(style.color)|\(style.monospacedDigits)|\(dark)|\(scale)"
                let known = seen[key] ?? []
                guard text.raw.contains(where: { !known.contains($0) }) else { continue }
                draw(text.raw, style, known: known, dark: dark, scale: scale)
                seen[key] = known.union(text.raw)
            }
        }
    }

    private static func draw(_ raw: String, _ style: MessageTextStyle, known: Set<Character>, dark: Bool, scale: CGFloat) {
        if context == nil {
            context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        guard let context, let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) else { return }
        let text = MessageTextAttributes.make(raw, style)
        // Each new character with the font its place in the text has.
        let fresh = NSMutableAttributedString()
        var taken = known
        let string = text.string
        for i in string.indices where taken.insert(string[i]).inserted && !string[i].isWhitespace {
            fresh.append(text.attributedSubstring(from: NSRange(i...i, in: string)))
        }
        guard fresh.length > 0 else { return }
        let line = CTLineCreateWithAttributedString(fresh)
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: scale, y: scale)
        appearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            // A glyph has a bitmap for each quarter of a pixel it can start at.
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let count = CTRunGetGlyphCount(run)
                guard count > 0, let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { continue }
                var glyphs = [CGGlyph](repeating: 0, count: count)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                context.setFillColor(style.color.cgColor)
                for quarter in 0..<4 {
                    let places = glyphs.indices.map {
                        CGPoint(x: 4 + CGFloat($0 % 5) * 20 + CGFloat(quarter) / 4 / scale, y: 4 + CGFloat($0 / 5 % 5) * 20)
                    }
                    CTFontDrawGlyphs(font as! CTFont, glyphs, places, count, context)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

/// A text view of a message, found under the pointer by the window's
/// selection helpers (`NSWindow.selectableTextView(at:native:)`).
protocol MessageSelectableText: NSTextView {}

/// One paragraph's laid-out text, for one width.
final class MessageTextLayout {
    let storage: NSTextStorage
    let manager: NSLayoutManager
    let container: NSTextContainer
    /// The width it was laid out for.
    let width: CGFloat
    /// The width its lines use and its height, rounded up to whole points.
    let size: CGSize
    /// Its place in the cache, for `MessageTextCache.giveBack`.
    fileprivate(set) var entry: NSString?

    init(_ text: NSAttributedString, width: CGFloat, maxLines: Int = 0) {
        storage = NSTextStorage(attributedString: text)
        manager = NSLayoutManager()
        manager.usesFontLeading = true
        container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        if maxLines > 0 {
            container.maximumNumberOfLines = maxLines
            container.lineBreakMode = .byTruncatingTail
        }
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        self.width = width
        size = CGSize(width: ceil(used.width), height: ceil(used.height))
    }
}

/// Built layouts and measured sizes, by content and width. Thread-safe.
final class MessageTextCache: @unchecked Sendable {
    static let shared = MessageTextCache()

    private let lock = NSLock()
    /// Sizes stay after their layout was taken by a view.
    private let sizes = NSCache<NSString, NSValue>()
    /// Layouts not yet taken. A layout belongs to one text view once taken.
    private let spare = NSCache<NSString, Spares>()
    /// Up to two for one paragraph: the thread's reveal and its list both draw
    /// the newest messages while one hands over to the other. With one kept,
    /// the second was laid out again on the main thread at every hand-over.
    private final class Spares { var layouts: [MessageTextLayout] = [] }

    private func addSpare(_ layout: MessageTextLayout, _ entry: NSString) {
        lock.lock(); defer { lock.unlock() }
        let kept = spare.object(forKey: entry) ?? Spares()
        guard kept.layouts.count < 2 else { return }
        kept.layouts.append(layout)
        spare.setObject(kept, forKey: entry)
    }

    private func takeSpare(_ entry: NSString) -> MessageTextLayout? {
        lock.lock(); defer { lock.unlock() }
        guard let kept = spare.object(forKey: entry), let layout = kept.layouts.popLast() else { return nil }
        if kept.layouts.isEmpty { spare.removeObject(forKey: entry) }
        return layout
    }

    /// Layouts a view holds now, so `prefetch` does not build them a second
    /// time. Guarded by `lock`.
    private let taken = NSMapTable<NSString, MessageTextLayout>.strongToWeakObjects()
    private let queue = DispatchQueue(label: "notch.message-text", qos: .userInitiated)
    /// Content keys `prefetch` has laid out, to tell a miss on a key it never
    /// saw from a miss on its width (bench counts).
    #if DEBUG
    private var prefetchedKeys = Set<String>()
    #endif

    private func countMiss(_ key: String) {
        #if DEBUG
        lock.lock(); let known = prefetchedKeys.contains(key); let done = prefetchedKeys.count; lock.unlock()
        BenchCount.hit(known ? "missWidth" : "missKey")
        BenchCount.counts["prefetched"] = done
        #endif
    }
    /// The widest a paragraph of each text size was laid out at lately: the
    /// column's width, which `prefetch` lays out for. Not the last width
    /// asked: a bubble that hugs a short paragraph asks for that paragraph's
    /// own width.
    private var columnWidth: [CGFloat: (width: CGFloat, at: CFTimeInterval)] = [:]

    init() {
        sizes.countLimit = 8000
        spare.countLimit = 1500
    }

    /// Paragraphs `prefetch` lays out at most, newest first. Each may keep
    /// two layouts (its own width and the column's).
    static let prefetchLimit = 700

    /// As many while the reader is at the end: a few screens up. The rest are
    /// laid out once they scroll away from it.
    static let prefetchAtEnd = 150

    /// Drops the layouts no view holds (`ChatMemory`). The sizes stay, and the
    /// next `prefetch` builds the layouts again.
    func releaseSpare() {
        spare.removeAllObjects()
        lock.lock()
        // Entries whose layout is gone.
        for entry in taken.keyEnumerator().allObjects.compactMap({ $0 as? NSString })
        where taken.object(forKey: entry) == nil {
            taken.removeObject(forKey: entry)
        }
        #if DEBUG
        prefetchedKeys = []
        #endif
        lock.unlock()
    }

    private func note(taken layout: MessageTextLayout, _ entry: NSString) {
        lock.lock(); taken.setObject(layout, forKey: entry); lock.unlock()
    }

    /// The size is known and its layout exists, spare or in a view.
    private func isBuilt(_ entry: NSString) -> Bool {
        guard sizes.object(forKey: entry) != nil else { return false }
        if spare.object(forKey: entry) != nil { return true }
        lock.lock(); defer { lock.unlock() }
        return taken.object(forKey: entry) != nil
    }

    /// The width an unconstrained layout uses (`Text`'s ideal width).
    static let unconstrained: CGFloat = 100_000

    private static func entry(_ key: String, _ width: CGFloat) -> NSString {
        "\(Int((width * 2).rounded()))|\(key)" as NSString
    }

    /// The layout at no width limit serves every width it fits in: its lines
    /// break only where the text breaks them, as they would at that width.
    private func fitsUnconstrained(_ key: String, _ width: CGFloat) -> Bool {
        guard width < Self.unconstrained,
              let ideal = sizes.object(forKey: Self.entry(key, Self.unconstrained))?.sizeValue else { return false }
        return ideal.width <= width
    }

    /// Whether `layout` is also the one `width` is drawn from. Text that fits
    /// on its own lines keeps one layout for every width that holds it.
    func serves(_ layout: MessageTextLayout, _ key: String, width: CGFloat) -> Bool {
        layout.entry == Self.entry(key, fitsUnconstrained(key, width) ? Self.unconstrained : width)
    }

    /// Caps single-paragraph layout cost for pathological blobs/URLs and
    /// line-limited previews so TextKit never stalls laying out huge offscreen runs.
    static func layoutText(for raw: String, maxLines: Int) -> String {
        let limit = maxLines > 0 ? max(2_000, maxLines * 500) : 24_000
        // The bytes are known; counting the characters reads the whole text.
        guard raw.utf8.count > limit, raw.count > limit else { return raw }
        return String(raw.prefix(limit)) + "…"
    }

    /// The size of `raw` laid out at `width`, building the layout if no size
    /// is known (and keeping it for a view to take).
    func size(_ raw: String, _ style: MessageTextStyle, key known: String? = nil, width: CGFloat) -> CGSize {
        let display = Self.layoutText(for: raw, maxLines: style.maxLines)
        let key = known ?? style.key(display)
        if fitsUnconstrained(key, width), let ideal = sizes.object(forKey: Self.entry(key, Self.unconstrained)) {
            return ideal.sizeValue
        }
        let entry = Self.entry(key, width)
        if let hit = sizes.object(forKey: entry) { return hit.sizeValue }
        #if DEBUG
        if Thread.isMainThread {
            BenchCount.hit(width >= Self.unconstrained ? "textIdealOnMain" : "textLayoutOnMain")
            countMiss(key)
        }
        #endif
        let layout = MessageTextLayout(MessageTextAttributes.make(display, style), width: width, maxLines: style.maxLines)
        sizes.setObject(NSValue(size: layout.size), forKey: entry)
        addSpare(layout, entry)
        return layout.size
    }

    /// A layout of `raw` at `width` that no view holds: a prefetched one, or
    /// one built now.
    func take(_ raw: String, _ style: MessageTextStyle, key known: String? = nil, width: CGFloat) -> MessageTextLayout {
        let display = Self.layoutText(for: raw, maxLines: style.maxLines)
        let key = known ?? style.key(display)
        let entry = Self.entry(key, fitsUnconstrained(key, width) ? Self.unconstrained : width)
        if let hit = takeSpare(entry) {
            hit.entry = entry
            note(taken: hit, entry)
            #if DEBUG
            BenchCount.hit("textLayoutTaken")
            #endif
            return hit
        }
        #if DEBUG
        BenchCount.hit("textLayoutOnMain")
        countMiss(key)
        #endif
        let layout = MessageTextLayout(MessageTextAttributes.make(display, style), width: width, maxLines: style.maxLines)
        sizes.setObject(NSValue(size: layout.size), forKey: entry)
        layout.entry = entry
        note(taken: layout, entry)
        return layout
    }

    /// A view that is going away returns its layout, so the row built when
    /// the reader scrolls back only draws it. Telegram's row items keep their
    /// text layouts for as long as the message is in the list; here a taken
    /// layout went with its view and was built again on the main thread.
    @MainActor func giveBack(_ layout: MessageTextLayout) {
        guard let entry = layout.entry else { return }
        layout.container.textView = nil
        addSpare(layout, entry)
        lock.lock(); taken.removeObject(forKey: entry); lock.unlock()
        ChatMemory.shared.cached()
    }

    func noteWidth(_ width: CGFloat, size: CGFloat) {
        guard width < Self.unconstrained else { return }
        let now = CACurrentMediaTime()
        lock.lock()
        // The widest lately; after a few seconds a narrower one counts too
        // (the window got narrower).
        if let held = columnWidth[size], width < held.width, now - held.at < 3 {
            lock.unlock(); return
        }
        columnWidth[size] = (width, now)
        lock.unlock()
    }

    /// Lays out `paragraphs` on a background queue, at the width the list
    /// last used for their text size, so their rows find them done.
    /// `inset`: how much narrower than the column this paragraph is laid out
    /// (a list item's marker and indent, a quote's bar).
    func prefetch(_ paragraphs: [(String, MessageTextStyle)], insets: [CGFloat] = [],
                  limit: Int = MessageTextCache.prefetchLimit) {
        lock.lock(); let widths = columnWidth; lock.unlock()
        // The newest paragraphs only, as many as the spare layouts hold: more
        // would push the newest out of the cache before they are drawn.
        let jobs = paragraphs.prefix(limit).enumerated()
            .compactMap { i, job in
                widths[job.1.size].map { (Self.layoutText(for: job.0, maxLines: job.1.maxLines), job.1, $0.width - (i < insets.count ? insets[i] : 0)) }
            }
        guard !jobs.isEmpty else { return }
        queue.async { [self] in
            for (raw, style, width) in jobs {
                let key = style.key(raw)
                #if DEBUG
                lock.lock(); prefetchedKeys.insert(key); lock.unlock()
                #endif
                lazy var text = MessageTextAttributes.make(raw, style)
                // First at no width limit: a bubble that hugs its text asks
                // for that size (`FractionWidthLayout`), and a paragraph that
                // fits the column is drawn from this layout as it is.
                let ideal = Self.entry(key, Self.unconstrained)
                if !isBuilt(ideal), sizes.object(forKey: ideal) == nil || fitsUnconstrained(key, width) {
                    let layout = MessageTextLayout(text, width: Self.unconstrained, maxLines: style.maxLines)
                    sizes.setObject(NSValue(size: layout.size), forKey: ideal)
                    // One wider than the column only gives its size: the row
                    // is drawn from the layout at the column's width.
                    if fitsUnconstrained(key, width) { addSpare(layout, ideal) }
                }
                guard !fitsUnconstrained(key, width) else { continue }
                let entry = Self.entry(key, width)
                if !isBuilt(entry) {
                    let layout = MessageTextLayout(text, width: width, maxLines: style.maxLines)
                    sizes.setObject(NSValue(size: layout.size), forKey: entry)
                    addSpare(layout, entry)
                }
            }
        }
    }
}

/// What the chat keeps ready for a scroll, dropped once no message list has
/// been on screen for a minute, or when the system runs short of memory: the
/// text laid out ahead, and the rows of a closed list past those its next
/// opening shows (`MessageTable.Coordinator.rest`).
@MainActor final class ChatMemory {
    static let shared = ChatMemory()

    private static let rest: TimeInterval = 60
    /// Every message list in memory, the open ones and the closed ones kept
    /// for their next opening. Each says itself whether it is on screen.
    private let lists = NSHashTable<MessageTable.Coordinator>.weakObjects()
    private var isShown: Bool { lists.allObjects.contains { $0.isOnScreen } }
    private var pending: DispatchWorkItem?
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)

    private init() {
        pressure.setEventHandler { MainActor.assumeIsolated { ChatMemory.shared.release(short: true) } }
        pressure.activate()
    }

    /// A message list was made, came on screen or left it.
    func listChanged(_ list: MessageTable.Coordinator) {
        lists.add(list)
        if list.isOnScreen {
            pending?.cancel()
            pending = nil
        } else {
            cached()
        }
    }

    /// `list` left its glass for later while its window is not up: it has to
    /// hear of `willShow`, also in the turn of the run loop it was made in.
    func holds(_ list: MessageTable.Coordinator) { lists.add(list) }

    /// `window` is about to come on screen, perhaps before SwiftUI tells its
    /// list so: the first frame needs the glass.
    func willShow(_ window: NSWindow) {
        for list in lists.allObjects where list.window === window { list.wake() }
    }

    /// Something was cached; with no list on screen it goes after the rest.
    func cached() {
        guard pending == nil, !isShown else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pending = nil
            if !isShown { release() }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rest, execute: work)
    }

    /// `short`: the system is short of memory.
    private func release(short: Bool = false) {
        for list in lists.allObjects { list.rest() }
        MessageTextCache.shared.releaseSpare()
        NotchModel.releaseIdleCaches()
        AnswerMediaLoader.shared.releaseIdle()
        if short { WorkspaceWindowController.shared.releaseClosedPage(now: true) }
        // Pages malloc emptied stay with the process until it is asked for
        // them. Once the views above are gone.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }
}

/// Inline markdown to an attributed string in `MessageText`'s metrics.
enum MessageTextAttributes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var shifts: [String: CGFloat] = [:]

    static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// How far to raise the glyphs so the baseline lands where `Text` puts it
    /// (the ascender, rounded), from where TextKit puts it in a line of
    /// `lineHeight`.
    static func baselineShift(_ font: NSFont) -> CGFloat {
        let key = "\(font.fontName)|\(font.pointSize)"
        lock.lock()
        if let hit = shifts[key] { lock.unlock(); return hit }
        lock.unlock()
        let height = lineHeight(font)
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = height
        para.maximumLineHeight = height
        let probe = MessageTextLayout(NSAttributedString(string: "H", attributes: [.font: font, .paragraphStyle: para]),
                                      width: 1000)
        let baseline = probe.manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).minY
            + probe.manager.location(forGlyphAt: 0).y
        let shift = baseline - font.ascender.rounded()
        lock.lock(); shifts[key] = shift; lock.unlock()
        return shift
    }

    static func make(_ raw: String, _ style: MessageTextStyle) -> NSAttributedString {
        let parsed = style.plain ? AttributedString(raw) : InlineMarkdownText.inlineParse(raw)
        var base = NSFont.systemFont(ofSize: style.size, weight: style.weight)
        if style.monospacedDigits {
            base = NSFont.monospacedDigitSystemFont(ofSize: style.size, weight: style.weight)
        }
        let para = NSMutableParagraphStyle()
        let height = lineHeight(base)
        para.minimumLineHeight = height
        para.maximumLineHeight = height
        para.lineSpacing = style.lineSpacing
        para.lineBreakMode = .byWordWrapping
        let shift = baselineShift(base)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            // A break inside the paragraph is a line break, not a new
            // paragraph, as in `Text`.
            let piece = String(parsed[run.range].characters)
                .replacingOccurrences(of: "\r\n", with: "\u{2028}")
                .replacingOccurrences(of: "\n", with: "\u{2028}")
            let intent = run.inlinePresentationIntent ?? []
            var font = base
            if intent.contains(.code) {
                font = NSFont.monospacedSystemFont(ofSize: style.size, weight: style.weight)
            } else if intent.contains(.stronglyEmphasized) {
                font = NSFont.systemFont(ofSize: style.size, weight: style.weight.rawValue >= NSFont.Weight.semibold.rawValue ? .heavy : .bold)
            }
            if intent.contains(.emphasized) {
                let italic = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
                font = NSFont(descriptor: italic, size: style.size) ?? font
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .kern: style.tracking,
                .paragraphStyle: para,
                .baselineOffset: shift,
            ]
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = MessageTextColor.resolvedOnce(style.linkColor)
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            } else if let color = run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] {
                attributes[.foregroundColor] = MessageTextColor.resolvedOnce(NSColor(color))
            } else {
                attributes[.foregroundColor] = MessageTextColor.resolvedOnce(style.color)
            }
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: piece, attributes: attributes))
        }
        let query = style.highlight.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            let plain = out.string as NSString
            var from = 0
            while from < plain.length {
                let found = plain.range(of: query, options: .caseInsensitive,
                                        range: NSRange(location: from, length: plain.length - from))
                guard found.location != NSNotFound, found.length > 0 else { break }
                out.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.35), range: found)
                from = found.location + found.length
            }
        }
        return out
    }
}

/// One paragraph of inline markdown, laid out ahead of time and drawn by
/// AppKit; selectable, its links open through the environment's `openURL`
/// (`LinkGate`). Sizes like a `Text` with `.fixedSize(horizontal: false,
/// vertical: true)`.
struct MessageText: View {
    let raw: String
    var size: CGFloat
    var weight: NSFont.Weight = .regular
    var tracking: CGFloat = 0
    var lineSpacing: CGFloat = 0
    var color: Color
    var linkColor: Color

    @Environment(\.textScale) private var scale

    var body: some View {
        // SwiftUI does not read an AppKit view's baselines: a list item's
        // marker (`HStack(alignment: .firstTextBaseline)`) sat on the text
        // view's bottom edge. The first line's baseline is where `Text` puts
        // it: the ascender, rounded, from the line's top.
        let baseline = NSFont.systemFont(ofSize: size * scale, weight: weight).ascender.rounded()
        MessageTextRepresentable(raw: raw, size: size, weight: weight, tracking: tracking,
                                 lineSpacing: lineSpacing, color: color, linkColor: linkColor)
            .alignmentGuide(.firstTextBaseline) { _ in baseline }
    }
}

struct MessageTextRepresentable: NSViewRepresentable {
    let raw: String
    var size: CGFloat
    var weight: NSFont.Weight = .regular
    var tracking: CGFloat = 0
    var lineSpacing: CGFloat = 0
    var color: Color
    var linkColor: Color

    @Environment(\.textScale) private var scale
    @Environment(\.threadSearchHighlight) private var highlight

    private var style: MessageTextStyle {
        // `.lineSpacing(baseFont * k)` is not scaled by `textScale`; the font is.
        MessageTextStyle(size: size * scale, weight: weight, tracking: tracking,
                         lineSpacing: lineSpacing,
                         color: NSColor(color), linkColor: NSColor(linkColor),
                         highlight: highlight ?? "")
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var raw = ""
        var style: MessageTextStyle?
        /// `style`'s key for `raw`, as the cache knows it.
        var key = ""
        private var resolved: Inputs?

        /// Takes the view's inputs. The key is a digest of the text and of its
        /// colours' descriptions, and one layout pass asks for it several
        /// times: worked out again only for other inputs.
        func resolve(_ view: MessageTextRepresentable) -> MessageTextStyle {
            let inputs = Inputs(raw: view.raw, size: view.size, weight: view.weight, tracking: view.tracking,
                                lineSpacing: view.lineSpacing, color: view.color, linkColor: view.linkColor,
                                scale: view.scale, highlight: view.highlight)
            if let style, resolved == inputs { return style }
            let made = view.style
            resolved = inputs
            raw = view.raw
            style = made
            key = made.key(MessageTextCache.layoutText(for: raw, maxLines: made.maxLines))
            return made
        }

        private struct Inputs: Equatable {
            var raw: String
            var size: CGFloat
            var weight: NSFont.Weight
            var tracking: CGFloat
            var lineSpacing: CGFloat
            var color: Color
            var linkColor: Color
            var scale: CGFloat
            var highlight: String?
        }

        var openURL: OpenURLAction?
        /// The width the last finite proposal asked for: the width to lay out at.
        var width: CGFloat?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            guard let url else { return false }
            if let openURL { openURL(url) } else { LinkGate.shared.open(url) }
            return true
        }
    }

    /// The text view. Holds one `MessageTextLayout` at a time.
    final class TextView: NSTextView, MessageSelectableText {
        weak var owner: Coordinator?
        private(set) var layoutWidth: CGFloat = -1
        private var layoutKey = ""
        private var held: MessageTextLayout?

        /// The view is going away: its layout goes back to the cache.
        func release() {
            guard let held else { return }
            self.held = nil
            layoutKey = ""
            layoutWidth = -1
            MessageTextCache.shared.giveBack(held)
        }

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override var firstBaselineOffsetFromTop: CGFloat {
            guard let manager = layoutManager, let storage = textStorage, storage.length > 0 else { return 0 }
            return manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).minY
                + manager.location(forGlyphAt: 0).y
                - ((storage.attribute(.baselineOffset, at: 0, effectiveRange: nil) as? CGFloat) ?? 0)
        }
        override var lastBaselineOffsetFromBottom: CGFloat {
            guard let manager = layoutManager, let storage = textStorage, storage.length > 0 else { return 0 }
            let last = manager.glyphIndexForCharacter(at: storage.length - 1)
            let baseline = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).minY
                + manager.location(forGlyphAt: last).y
                - ((storage.attribute(.baselineOffset, at: storage.length - 1, effectiveRange: nil) as? CGFloat) ?? 0)
            return bounds.height - baseline
        }

        /// The owner's content or width may have changed. One layout pass
        /// asks for the size at more than one width (what a bubble may take,
        /// then what its text needs), so the layout is taken in `layout()`,
        /// once the last of them is known. Taken at each, a paragraph swapped
        /// between two layouts and was drawn again on every frame of a motion.
        func ownerChanged() {
            guard let owner, let width = owner.width else { return }
            if owner.key != layoutKey || abs(width - layoutWidth) > 0.25 { needsLayout = true }
        }

        override func layout() {
            // Placed wider than the last width it was asked about: SwiftUI
            // took the size it had cached, and that question was only a probe.
            // Laid out at it, the end of the line wrapped out of the view.
            if let width = owner?.width { adopt(width: max(width, bounds.width.rounded(.up))) }
            super.layout()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if newSize.width > layoutWidth + 0.25 { needsLayout = true }
        }

        /// Takes the layout for the owner's content at `width`, unless it
        /// holds it already.
        private func adopt(width: CGFloat) {
            guard let owner, let style = owner.style else { return }
            let key = owner.key
            guard key != layoutKey || abs(width - layoutWidth) > 0.25 else { return }
            // Only the room around the text changed: a closing panel narrows
            // every frame, and each of its paragraphs gave its layout back,
            // took the same one again and drew it anew.
            if let held, key == layoutKey, MessageTextCache.shared.serves(held, key, width: width) {
                layoutWidth = width
                return
            }
            release()
            let layout = MessageTextCache.shared.take(owner.raw, style, key: key, width: width)
            held = layout
            layoutKey = key
            layoutWidth = width
            // The whole stack is the layout's: detach the old container,
            // attach the laid-out one (`replaceTextContainer` would keep the
            // old storage and lay the text out again).
            textContainer?.textView = nil
            layout.container.textView = self
            needsDisplay = true
        }

        override func menu(for event: NSEvent) -> NSMenu? { nil }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .arrow)
        }

        override func cursorUpdate(with event: NSEvent) {
            updateArrowOrLinkCursor(for: event.locationInWindow)
        }

        override func mouseEntered(with event: NSEvent) {
            updateArrowOrLinkCursor(for: event.locationInWindow)
        }

        override func mouseMoved(with event: NSEvent) {
            updateArrowOrLinkCursor(for: event.locationInWindow)
        }

        private func updateArrowOrLinkCursor(for windowPoint: NSPoint) {
            if isOverLink(at: windowPoint) {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }

        private func isOverLink(at windowPoint: NSPoint) -> Bool {
            guard let layout = layoutManager, let container = textContainer,
                  let storage = textStorage, storage.length > 0 else { return false }
            let local = convert(windowPoint, from: nil)
            let origin = textContainerOrigin
            let p = NSPoint(x: local.x - origin.x, y: local.y - origin.y)
            let glyph = layout.glyphIndex(for: p, in: container)
            guard glyph < layout.numberOfGlyphs else { return false }
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            guard rect.contains(p) else { return false }
            let char = layout.characterIndexForGlyph(at: glyph)
            guard char < storage.length else { return false }
            return storage.attribute(.link, at: char, effectiveRange: nil) != nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TextView {
        // A placeholder stack; `adopt` swaps in the laid-out one.
        let container = NSTextContainer(size: .zero)
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        NSTextStorage().addLayoutManager(manager)
        let view = TextView(frame: .zero, textContainer: container)
        view.owner = context.coordinator
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.importsGraphics = false
        view.drawsBackground = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.isAutomaticLinkDetectionEnabled = false
        view.usesFindBar = false
        view.allowsUndo = false
        view.focusRingType = .none
        // Else each step of a scroll draws it again (`MessageLayoutTextView`).
        view.clipsToBounds = true
        // The links carry their own colour and underline.
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        return view
    }

    func updateNSView(_ view: TextView, context: Context) {
        let coordinator = context.coordinator
        _ = coordinator.resolve(self)
        coordinator.openURL = context.environment.openURL
        view.ownerChanged()
    }

    static func dismantleNSView(_ view: TextView, coordinator: Coordinator) { view.release() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        let style = context.coordinator.resolve(self)
        let proposed = proposal.width ?? .infinity
        let width = proposed.isFinite ? max(1, proposed) : MessageTextCache.unconstrained
        let size = MessageTextCache.shared.size(raw, style, key: context.coordinator.key, width: width)
        if proposed.isFinite, proposed > 1 {
            context.coordinator.width = width
            MessageTextCache.shared.noteWidth(width, size: style.size)
            nsView.ownerChanged()
        }
        return CGSize(width: proposed.isFinite ? min(proposed, size.width) : size.width, height: size.height)
    }
}

extension MessageTextCache {
    /// Lays out, on the background queue, the paragraphs `MarkdownBlockRow`
    /// draws with `MessageText` for each of `sources`, with the row's own
    /// styles, so the rows a scroll brings into view find their text done.
    /// Only once a list has laid out text of that size (its width is known).
    func prefetchMarkdown(_ sources: [String], baseFont: CGFloat, scale: CGFloat,
                          color: Color = Tokens.text1, highlight: String = "",
                          limit: Int = MessageTextCache.prefetchLimit) {
        guard !sources.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            func style(_ size: CGFloat, weight: NSFont.Weight = .regular, tracking: CGFloat,
                       lineSpacing: CGFloat, color: Color) -> MessageTextStyle {
                MessageTextStyle(size: size * scale, weight: weight, tracking: tracking,
                                 lineSpacing: lineSpacing,
                                 color: NSColor(color), linkColor: NSColor(color), highlight: highlight)
            }
            var jobs: [(String, MessageTextStyle)] = []
            // Narrower than the column by the row's own furniture
            // (`MarkdownBlockRow`): a list item's marker (8 pt for a
            // bullet, 16 pt for a number or checkbox), 8 pt gap and 16 pt per level, a quote's 13 pt bar.
            var insets: [CGFloat] = []
            for source in sources {
                for block in MarkdownParser.parseCached(source) {
                    switch block {
                    case .heading(let level, let text):
                        let size = max(baseFont, baseFont + CGFloat(7 - min(level, 5)) * 1.5)
                        jobs.append((text, style(size, weight: .semibold, tracking: -0.1, lineSpacing: 0, color: color)))
                        insets.append(0)
                    case .paragraph(let text):
                        jobs.append((text, style(baseFont, tracking: -0.05, lineSpacing: baseFont * 0.6, color: color)))
                        insets.append(0)
                    case .quote(let text):
                        jobs.append((text, style(baseFont, tracking: -0.05, lineSpacing: baseFont * 0.45,
                                                 color: color.opacity(0.8))))
                        insets.append(13)
                    case .bullet(let text, let indent):
                        jobs.append((text, style(baseFont, tracking: -0.05, lineSpacing: baseFont * 0.5,
                                                 color: color.opacity(1))))
                        insets.append(16 + CGFloat(indent) * 16)
                    case .ordered(_, let text, let indent):
                        jobs.append((text, style(baseFont, tracking: -0.05, lineSpacing: baseFont * 0.5,
                                                 color: color.opacity(1))))
                        insets.append(24 + CGFloat(indent) * 16)
                    case .task(let done, let text, let indent):
                        jobs.append((text, style(baseFont, tracking: -0.05, lineSpacing: baseFont * 0.5,
                                                 color: color.opacity(done ? 0.55 : 1))))
                        insets.append(24 + CGFloat(indent) * 16)
                    default:
                        break
                    }
                }
            }
            prefetch(jobs, insets: insets, limit: limit)
        }
    }
}
