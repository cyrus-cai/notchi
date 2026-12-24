import AppKit
import SwiftUI
import QuartzCore
import Combine

// MARK: - Moving between messages
//
// A quote leads to the message it quotes, and the message a jump lands on
// lights up. Behavior and durations are Telegram Desktop's (checked against tdesktop, 2026-12-22); the
// code is our own.

extension MessageMotion {
    static let highlightIn = Timing(curve: .linear, duration: 0.5)
    static let highlightOut = Timing(curve: .linear, duration: 3)
    static let highlightOpacity: Double = 0.3
}

/// Where jumps between messages start from and land.
@MainActor
final class MessageJumps: ObservableObject {
    static let shared = MessageJumps()

    struct Flash: Equatable {
        let turn: UUID
        /// The text the jump came for: of an answer in several bubbles, only
        /// the ones it is in light up. Nil: all of them.
        let quote: String?
        let token: Int
    }
    /// The message lit up now.
    @Published private(set) var flash: Flash?
    private var token = 0

    /// Opens the message a quote in message `from` was taken from. Set by the model.
    var openQuote: ((_ quote: String, _ from: UUID) -> Void)?

    /// The messages whose quotes were followed. ↓ goes back to them, the
    /// latest first, before it goes to the end.
    private var returns: [UUID] = []

    func light(_ turn: UUID, quote: String? = nil) {
        token += 1
        let mine = token
        flash = Flash(turn: turn, quote: quote.map(Self.plain), token: mine)
        for cell in MotionAnchors.shared.views(.cell(turn)) {
            ((cell as? MessageTable.Cell)?.content as? NativeMessageRow.RowView)?.light()
        }
        let total = MessageMotion.highlightIn.duration + MessageMotion.highlightOut.duration
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.05) { [weak self] in
            if self?.token == mine { self?.flash = nil }
        }
    }

    /// `text` as quotes are compared: one line, no cut mark.
    static func plain(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.hasSuffix("…") ? String(line.dropLast()) : line
    }

    func left(_ turn: UUID) {
        returns.removeAll { $0 == turn }
        returns.append(turn)
    }

    func forgetReturns() { returns = [] }

    /// Scrolled back to the end by hand: there is nowhere left to go back to.
    func readerScrolled(_ list: NotchScrollController) {
        if list.geometry?.atEnd == true { returns = [] }
    }

    /// The message ↓ goes back to: the last one left that is still below what
    /// `list` shows.
    func takeReturn(in list: NotchScrollController) -> UUID? {
        guard let shown = list.geometry else { return nil }
        while let id = returns.popLast() {
            if let frame = list.frameProvider?(id), frame.maxY > shown.offset + shown.viewport { return id }
        }
        return nil
    }
}

private struct MessageIDKey: EnvironmentKey { static let defaultValue: UUID? = nil }
private struct MessageFlashKey: EnvironmentKey { static let defaultValue: Int? = nil }
extension EnvironmentValues {
    /// The message this view belongs to.
    var messageID: UUID? {
        get { self[MessageIDKey.self] }
        set { self[MessageIDKey.self] = newValue }
    }
    /// Set while the message is lit up; each jump to it has its own number.
    var messageFlash: Int? {
        get { self[MessageFlashKey.self] }
        set { self[MessageFlashKey.self] = newValue }
    }
}

/// The light on a bubble a jump landed on, between its glass and its text.
struct MessageFlashFill: View {
    let radius: CGFloat
    @Environment(\.messageFlash) private var flash

    var body: some View {
        if let flash { Light(radius: radius).id(flash) }
    }

    private struct Light: View {
        let radius: CGFloat
        @State private var lit = false

        var body: some View {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(NotchModel.Panel.chat.intentTint.opacity(MessageMotion.highlightOpacity))
                .opacity(lit ? 1 : 0)
                .allowsHitTesting(false)
                .onAppear {
                    withAnimation(MessageMotion.highlightIn.animation) { lit = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + MessageMotion.highlightIn.duration) {
                        withAnimation(MessageMotion.highlightOut.animation) { lit = false }
                    }
                }
        }
    }
}

/// The one line of the message a bubble answers. A click goes to that message.
struct MessageQuoteLine: View {
    let quote: String
    let font: CGFloat
    var weight: Font.Weight = .regular
    var tracking: CGFloat = -0.1
    /// False for text quoted from another app, which has no message to go to.
    var opens = true
    @Environment(\.messageID) private var messageID
    @State private var hovering = false

    var body: some View {
        if opens, let messageID {
            Button { MessageJumps.shared.openQuote?(quote, messageID) } label: {
                line.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .exemptsDoubleClickPin()
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        } else {
            line
        }
    }

    private var line: some View {
        Text(quote.split(whereSeparator: \.isNewline).joined(separator: " "))
            .sfFont(font, weight: weight)
            .tracking(tracking)
            .foregroundStyle(hovering ? Tokens.text2 : Tokens.text3)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, 11)
            .overlay(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Tokens.text4.opacity(0.8))
                    .frame(width: 2)
                    .padding(.vertical, 2)
            }
    }
}

/// How many messages came in below while the reader was up in the thread, on
/// the ↓ button's top edge.
struct UnreadBelowBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .sfFont(Tokens.TypeSize.badge)
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .frame(minWidth: 16, minHeight: 16)
                .background(Capsule(style: .continuous).fill(NotchModel.Panel.chat.intentTint))
                .fixedSize()
                .offset(y: -8)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - One bubble of an answer

/// Makes a view one bubble of its answer: a jump to a quote lights it only
/// when the quote is from it.
struct BubblePart: ViewModifier {
    let quote: () -> String?
    @Environment(\.messageFlash) private var flash

    init(quote: @escaping () -> String?) { self.quote = quote }

    func body(content: Content) -> some View {
        content.environment(\.messageFlash, lit ? flash : nil)
    }

    private var lit: Bool {
        guard flash != nil else { return true }
        return Self.isLit(quote())
    }

    /// Whether the jump under way lights a bubble reading `own`.
    static func isLit(_ own: @autoclosure () -> String?) -> Bool {
        guard let wanted = MessageJumps.shared.flash?.quote, let own = own() else { return true }
        let text = MessageJumps.plain(own)
        return text.isEmpty || text.contains(wanted) || wanted.contains(text)
    }
}

/// Lights a SwiftUI part of an AppKit row (a link's card) when a jump lands on
/// its message, as `MessageFlightRow` does for a whole SwiftUI row.
struct MessageLight: ViewModifier {
    let turnID: UUID
    @ObservedObject private var jumps = MessageJumps.shared

    init(turnID: UUID) { self.turnID = turnID }

    func body(content: Content) -> some View {
        content.environment(\.messageFlash, jumps.flash.flatMap { $0.turn == turnID ? $0.token : nil })
    }
}

// MARK: - The model's side

extension NotchModel {
    /// Goes to the message `quote` was taken from: the nearest one before
    /// message `from` that reads the same, else the nearest that contains it.
    func openQuotedMessage(_ quote: String, from: UUID) {
        guard let thread = threadHolding(from), let target = Self.quoted(quote, before: from, in: thread) else { return }
        MessageJumps.shared.left(from)
        jumpToTurn.send(target)
        MessageJumps.shared.light(target, quote: quote)
    }

    static func quoted(_ quote: String, before from: UUID, in thread: [Turn]) -> UUID? {
        guard let at = thread.lastIndex(where: { $0.id == from }) else { return nil }
        let plain = MessageJumps.plain
        let wanted = plain(quote)
        guard !wanted.isEmpty else { return nil }
        // A link card is quoted as its title and its page.
        let page = quote.split(whereSeparator: \.isNewline).last.map(String.init)
            .flatMap { $0.hasPrefix("http://") || $0.hasPrefix("https://") ? $0 : nil }
        var partial: UUID?
        for turn in thread[..<at].reversed() where !turn.hidesUserBubble && turn.threadLink == nil {
            if plain(replyQuote(for: turn)) == wanted { return turn.id }
            if partial == nil {
                let body = turn.role == "assistant" ? MarkdownParser.plainText(turn.text) : turn.text
                if plain(body).contains(wanted) || page.map(turn.text.contains) == true { partial = turn.id }
            }
        }
        return partial
    }

    /// The message the reply on the composer quotes.
    func openReplyTarget() {
        guard let reply = replyTarget else { return }
        jumpToTurn.send(reply.turnID)
        MessageJumps.shared.light(reply.turnID, quote: reply.quote)
    }

    /// ⌘↑ and ⌘↓: the reply moves to the message before or after the one it is
    /// on, starting from the newest. Past the newest there is no reply.
    func stepReply(_ delta: Int) -> Bool {
        guard !turns.isEmpty, editTarget == nil, !threadIsAgentRun else { return false }
        let known = replyTarget?.threadID == threadHistoryID ? replyTarget?.turnID : nil
        guard delta < 0 || known != nil else { return false }
        var at = known.flatMap { id in turns.firstIndex { $0.id == id } } ?? turns.count
        repeat {
            at += delta
            guard turns.indices.contains(at) else {
                if delta > 0 { cancelReply() }
                return true
            }
        } while !Self.canReply(to: turns[at])
        beginReply(to: turns[at])
        openReplyTarget()
        return true
    }

    static func canReply(to turn: Turn) -> Bool {
        (turn.role == "user" || turn.role == "assistant") && !turn.streaming && !turn.hidesUserBubble
            && turn.threadLink == nil && turn.example == nil && !turn.licenseCard
            && turn.settingsCard == nil && turn.media == nil && !replyQuote(for: turn).isEmpty
    }

    /// The messages after `old` that came in by themselves, when all of them
    /// did: a reader up in the thread stays there for those. Nil when one was
    /// sent here, which brings the end into view.
    static func cameIn(after old: UUID?, in turns: [Turn]) -> Int? {
        guard let old, let at = turns.lastIndex(where: { $0.id == old }), at + 1 < turns.count else { return nil }
        let new = turns[(at + 1)...]
        let sentHere = new.contains {
            $0.role == "user" && !$0.fromTelegram && !$0.fromSignal && !$0.fromFeishu
        }
        return sentHere ? nil : new.filter { !$0.hidesUserBubble }.count
    }
}
