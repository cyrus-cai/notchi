import AppKit
import Charts
import SwiftUI

// MARK: - Spec
//
// The model writes one of these as a fenced block in its answer:
//
//   ```viz
//   {"type":"barh","title":"磁盘占用","items":[{"label":"Xcode","value":48.2}]}
//   ```
//
// The shape is deliberately small — the same trade Slack's `data_visualization`
// block makes: a title, one of a few marks, and labelled values. Every field is
// optional except the ones a mark cannot be drawn without, and anything that
// fails validation falls back to the code block it came from (see
// `MarkdownBlockRow`), so a malformed answer never loses its content and never
// renders an empty card.

/// One labelled value. `note` is the byline the model wants printed at the end
/// of the row ("48 GB"), so a bare number never has to carry its unit alone.
struct VisualItem: Equatable {
    var label: String
    var value: Double
    var note: String?
}

struct VisualPoint: Equatable {
    var label: String
    var value: Double
}

struct VisualFact: Equatable {
    var label: String
    var value: String
}

/// One thing measured twice.
struct VisualPair: Equatable {
    var label: String
    var before: Double
    var after: Double
}

/// What the chart says, and which row says it. `headline` is set only when
/// `VisualClaims` found it true of the numbers.
struct VisualFocus: Equatable {
    var headline: String?
    var highlight: String?
}

/// A card about one thing — a place, an event, a file — with its source mark.
struct VisualEntity: Equatable {
    var icon: String?
    var title: String
    var subtitle: String?
    var facts: [VisualFact]
    var actionLabel: String?
    var actionURL: URL?
}

enum VisualOrder: String, Equatable {
    case desc
    case asc
    case keep
}

enum VisualSpec: Equatable {
    /// Ranked bars: "what is taking the space" (largest first by default, or
    /// lowest first when `order == .asc`, e.g. prices/latency).
    case ranked(title: String, total: String?, items: [VisualItem], footer: String?, order: VisualOrder = .desc,
                focus: VisualFocus = VisualFocus())
    /// A line over ordered labels (days, months, years).
    case trend(title: String, note: String?, points: [VisualPoint], focus: VisualFocus = VisualFocus())
    /// Upright bars over ordered labels, for amounts that add up per day or month.
    case columns(title: String, note: String?, points: [VisualPoint], focus: VisualFocus = VisualFocus())
    /// Share of a whole, at most six parts, drawn as one divided bar.
    case share(title: String, items: [VisualItem], focus: VisualFocus = VisualFocus())
    /// The same things before and after.
    case compare(title: String, note: String?, pairs: [VisualPair], before: String, after: String,
                 focus: VisualFocus = VisualFocus())
    /// One figure with an optional change.
    case stat(label: String, value: String, delta: String?, note: String?)
    case entity(VisualEntity)
    /// Inline connector authorization card: lets the user connect an app right
    /// inside the conversation without opening Settings.
    case connector(id: String, reason: String?)

    var isEmpty: Bool {
        switch self {
        case .ranked(_, _, let items, _, _, _): return items.isEmpty
        case .trend(_, _, let points, _), .columns(_, _, let points, _): return points.isEmpty
        case .share(_, let items, _): return items.isEmpty
        case .compare(_, _, let pairs, _, _, _): return pairs.isEmpty
        case .stat(_, let value, _, _): return value.isEmpty
        case .entity(let e): return e.title.isEmpty
        case .connector(let id, _): return id != MessagesAccessCard.id && MCPConnector.find(id) == nil
        }
    }
}

// MARK: - Parsing

private struct Payload: Decodable {
    struct Item: Decodable {
        var label: String?
        var value: Double?
        var note: String?
        var before: Double?
        var after: Double?
    }

    struct Action: Decodable {
        var label: String?
        var url: String?
    }

    var type: String?
    var title: String?
    var headline: String?
    var highlight: String?
    var before: String?
    var after: String?
    var unit: String?
    var total: String?
    var footer: String?
    var note: String?
    var order: String?
    var label: String?
    var value: String?
    var delta: String?
    var icon: String?
    var subtitle: String?
    var items: [Item]?
    var points: [Item]?
    var facts: [[String]]?
    var action: Action?
    var id: String?
    var reason: String?
}

enum VisualSpecParser {
    /// The fence tags an answer may use. All are ordinary code fences to the
    /// markdown parser, so nothing upstream has to know about them.
    static let languages: Set<String> = ["viz", "chart", "card", "connector"]

    private final class Box {
        let spec: VisualSpec?
        init(_ spec: VisualSpec?) { self.spec = spec }
    }

    /// A block re-parses on every streaming flush; the cache keeps repeats free
    /// the same way `MarkdownParser` and `LinkCardSplitter` do.
    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 64
        return cache
    }()

    static func isVisual(_ language: String?) -> Bool {
        guard let language else { return false }
        return languages.contains(language.lowercased())
    }

    /// `nil` when the text is not a complete, valid spec — the caller decides
    /// whether that means "still streaming" or "fall back to code".
    static func parse(_ text: String, language: String?) -> VisualSpec? {
        guard isVisual(language) else { return nil }
        let key = "\(language ?? "")\u{1e}\(text)" as NSString
        if let hit = cache.object(forKey: key) { return hit.spec }
        let spec = build(text, language: language)
        cache.setObject(Box(spec), forKey: key)
        return spec
    }

    private static func build(_ text: String, language: String?) -> VisualSpec? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        let type = (payload.type ?? (language?.lowercased() == "connector" ? "connector" : "")).lowercased()
        switch type {
        case "connector":
            guard let rawID = clean(payload.id)?.lowercased(),
                  rawID == MessagesAccessCard.id || MCPConnector.find(rawID) != nil else { return nil }
            return .connector(id: rawID, reason: clean(payload.reason) ?? clean(payload.subtitle))
        case "barh", "bar", "rank", "ranking":
            let order: VisualOrder = {
                switch clean(payload.order)?.lowercased() {
                case "asc", "ascending", "low": return .asc
                case "keep", "none", "natural": return .keep
                default: return .desc
                }
            }()
            guard let items = normalized(payload.items, order: order) else { return nil }
            return .ranked(title: clean(payload.title) ?? "", total: clean(payload.total),
                           items: items, footer: clean(payload.footer), order: order,
                           focus: focus(payload, rows: items.map { .init(label: $0.label, value: $0.value) },
                                        notes: items.compactMap(\.note)))
        case "line", "trend", "area", "column", "columns":
            let points = (payload.points ?? payload.items ?? []).compactMap { item -> VisualPoint? in
                guard let label = clean(item.label), let value = item.value else { return nil }
                return VisualPoint(label: label, value: value)
            }
            guard points.count >= 2 else { return nil }
            let shown = Array(points.prefix(24))
            let marked = focus(payload, rows: shown.map { .init(label: $0.label, value: $0.value) }, ordered: true)
            // Columns stand on zero and need room for their labels; anything
            // else is a line.
            if type.hasPrefix("column"), shown.count <= 14, shown.allSatisfy({ $0.value >= 0 }) {
                return .columns(title: clean(payload.title) ?? "", note: clean(payload.note), points: shown, focus: marked)
            }
            return .trend(title: clean(payload.title) ?? "", note: clean(payload.note), points: shown, focus: marked)
        case "donut", "pie", "share":
            guard let items = normalized(payload.items, order: .desc) else { return nil }
            return .share(title: clean(payload.title) ?? "", items: items,
                          focus: focus(payload, rows: items.map { .init(label: $0.label, value: $0.value) },
                                       notes: items.compactMap(\.note)))
        case "compare", "before_after", "dumbbell":
            let pairs = (payload.items ?? []).compactMap { item -> VisualPair? in
                guard let label = clean(item.label), let before = item.before, let after = item.after else { return nil }
                return VisualPair(label: label, before: before, after: after)
            }
            guard !pairs.isEmpty else { return nil }
            let shown = Array(pairs.prefix(8))
            let words = shown.map(\.label).joined() + (payload.title ?? "")
            return .compare(title: clean(payload.title) ?? "", note: clean(payload.note), pairs: shown,
                            before: clean(payload.before) ?? VisualWords.text("viz.before", like: words),
                            after: clean(payload.after) ?? VisualWords.text("viz.after", like: words),
                            focus: focus(payload, rows: shown.map { .init(label: $0.label, value: $0.after, before: $0.before) }))
        case "stat", "number", "figure":
            guard let value = clean(payload.value) else { return nil }
            return .stat(label: clean(payload.label) ?? clean(payload.title) ?? "",
                         value: value, delta: clean(payload.delta), note: clean(payload.note))
        case "card", "entity":
            guard let title = clean(payload.title) else { return nil }
            let facts = (payload.facts ?? []).compactMap { pair -> VisualFact? in
                guard pair.count >= 2,
                      let label = clean(pair[0]), let value = clean(pair[1]) else { return nil }
                return VisualFact(label: label, value: value)
            }
            let actionLabel = clean(payload.action?.label)
            let actionURL = payload.action?.url.flatMap { URL(string: $0) }
                .flatMap { url -> URL? in
                    guard let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" else { return nil }
                    return url
                }
            return .entity(VisualEntity(icon: clean(payload.icon), title: title,
                                        subtitle: clean(payload.subtitle),
                                        facts: Array(facts.prefix(4)),
                                        actionLabel: actionURL == nil ? nil : actionLabel,
                                        actionURL: actionURL))
        default:
            return nil
        }
    }

    /// The headline, kept only when the chart's numbers bear it out, and the
    /// highlighted label, kept only when a row has it.
    private static func focus(_ payload: Payload, rows: [VisualClaims.Row], notes: [String] = [],
                              ordered: Bool = false) -> VisualFocus {
        let wanted = clean(payload.highlight)
        let highlight = wanted.flatMap { want in
            rows.first { $0.label == want }?.label
                ?? rows.first { $0.label.caseInsensitiveCompare(want) == .orderedSame }?.label
        }
        let texts = [payload.title, payload.note, payload.total, payload.footer].compactMap { $0 } + notes
        let headline = clean(payload.headline).flatMap {
            VisualClaims.holds($0, rows: rows, highlight: highlight, texts: texts, ordered: ordered) ? $0 : nil
        }
        return VisualFocus(headline: headline, highlight: highlight)
    }

    /// Ordering is the reader's, not the model's: a ranked bar chart is sorted
    /// by value (descending by default, or ascending for lower-is-better data
    /// such as prices), with an "other" bucket kept at the end where it belongs.
    private static func normalized(_ raw: [Payload.Item]?, order: VisualOrder) -> [VisualItem]? {
        let items = (raw ?? []).compactMap { item -> VisualItem? in
            guard let label = clean(item.label), let value = item.value, value >= 0 else { return nil }
            return VisualItem(label: label, value: value, note: clean(item.note))
        }
        guard !items.isEmpty else { return nil }
        let capped = Array(items.prefix(8))
        if order == .keep { return capped }
        let other = capped.filter { isOther($0.label) }
        let ranked = capped.filter { !isOther($0.label) }.sorted {
            order == .asc ? $0.value < $1.value : $0.value > $1.value
        }
        return ranked + other
    }

    static func isOther(_ label: String) -> Bool {
        ["其他", "其它", "其余", "other", "others", "rest"].contains(label.lowercased())
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Rendering

/// One visual block, as the answer draws it. It is boxed the way a table is
/// (`MarkdownTableView`): the same faint fill, hairline and corner, and the
/// same header row ruled off from the body, so a chart and a table in one
/// answer read as the same kind of island.
struct VisualBlockView: View {
    let spec: VisualSpec
    var baseFont: CGFloat = Tokens.TypeSize.reading
    @Environment(\.colorScheme) private var colorScheme
    /// Charts are drawn in the theme's colour.
    @ObservedObject private var look = AppearanceStore.shared

    var body: some View {
        switch spec {
        case .entity(let entity):
            // A card sits in the answer as text does: no panel of its own.
            EntityCardView(entity: entity)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .connector(let id, let reason):
            Group {
                if id == MessagesAccessCard.id {
                    MessagesAccessCard(reason: reason)
                } else {
                    ConnectorInviteCard(connectorID: id, reason: reason)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            boxed
        }
    }

    private var boxed: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.window, style: .continuous)
        return Group {
            switch spec {
            case .ranked(let title, let total, let items, let footer, let order, let focus):
                RankedBarsView(title: title, total: total, items: items, footer: footer, order: order, focus: focus)
            case .trend(let title, let note, let points, let focus):
                TrendView(title: title, note: note, points: points, focus: focus)
            case .columns(let title, let note, let points, let focus):
                ColumnsView(title: title, note: note, points: points, focus: focus)
            case .share(let title, let items, let focus):
                ShareView(title: title, items: items, focus: focus)
            case .compare(let title, let note, let pairs, let before, let after, let focus):
                CompareView(title: title, note: note, pairs: pairs, before: before, after: after, focus: focus)
            case .stat(let label, let value, let delta, let note):
                StatView(label: label, value: value, delta: delta, note: note)
                    .padding(.vertical, 12)
            case .entity, .connector:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .frame(minWidth: 240, idealWidth: 300, maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Viz.cardFill(colorScheme)))
        .overlay(shape.strokeBorder(Viz.cardBorder(colorScheme), lineWidth: 0.5))
    }
}

/// The typography and adaptive color palette shared by all visual cards.
/// Every surface, track, and series color adapts cleanly to both light and
/// dark appearances so charts stay crisp on white glass and dark notch panels.
private enum Viz {
    static let axis = Font.sf(Tokens.TypeSize.caption)
    static let value = Font.sf(12.5, weight: .medium).monospacedDigit()
    static let row = Font.sf(12.5)
    /// Labels and values on a chart.
    static let label: CGFloat = 12
    /// The rounding of a bar's free end. The end on the axis is square.
    static let barRadius: CGFloat = 5

    /// The widest of `texts` at `size`, for a column every row lines up on.
    static func width(_ texts: [String], _ size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        return ceil(texts.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0) + 1
    }

    static func cardFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.024)
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    static func divider(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    static func trackFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.065)
    }

    static func gridline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    /// The one mark a chart is about, in the theme's colour: its light mark
    /// colour on dark, its text-dark one on light.
    static func focus(_ scheme: ColorScheme) -> Color { Color(nsColor: focusNS(scheme)) }

    /// Everything the focus is compared with: the same hue, sunk towards the
    /// card. A lighter and a darker step of one hue stay apart for colour-blind
    /// readers, which two hues of one lightness do not.
    static func context(_ scheme: ColorScheme) -> Color { step(scheme, scheme == .dark ? 0.58 : 0.62) }

    /// The parts of a whole, largest first, from the focus down to near-card.
    static func shares(_ scheme: ColorScheme) -> [Color] {
        [0, 0.36, 0.54, 0.68, 0.79, 0.87].map { step(scheme, $0) }
    }

    private static func step(_ scheme: ColorScheme, _ fraction: CGFloat) -> Color {
        Color(nsColor: stepNS(scheme, fraction))
    }

    static func stepNS(_ scheme: ColorScheme, _ fraction: CGFloat) -> NSColor {
        let ground = scheme == .dark ? NSColor(srgbRed: 0.14, green: 0.14, blue: 0.14, alpha: 1)
            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let focus = focusNS(scheme)
        return focus.blended(withFraction: fraction, of: ground) ?? focus
    }

    #if DEBUG
    /// `VisualSnapshot` draws every theme without changing the user's.
    static var previewAccent: AccentChoice?
    #endif

    static func focusNS(_ scheme: ColorScheme) -> NSColor {
        var palette = AppearanceStore.shared.palette
        #if DEBUG
        if let previewAccent { palette = AccentPalette.of(previewAccent) }
        #endif
        // The original look has one blue for both schemes, too pale for bars on white.
        if palette.isOriginal, scheme == .light {
            return palette.control.blended(withFraction: 0.36, of: .black)?.usingColorSpace(.sRGB) ?? palette.control
        }
        var resolved = palette.control
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = NSColor(palette.accent).usingColorSpace(.sRGB) ?? palette.control
        }
        return resolved
    }

    static func axis(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.42) : Color.black.opacity(0.55)
    }

    static func positive(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.36, green: 0.82, blue: 0.54)
            : Color(red: 0.10, green: 0.62, blue: 0.34)
    }

    static func negative(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 1.00, green: 0.46, blue: 0.46)
            : Color(red: 0.86, green: 0.24, blue: 0.26)
    }

    /// A bar growing from the axis: its free end rounds, the end on the axis stays flush.
    /// Without an axis line (`onAxis` false) both ends round.
    static func barShape(_ length: CGFloat, onAxis: Bool = true) -> UnevenRoundedRectangle {
        let r = min(barRadius, length / 2)
        let base = onAxis ? 0 : r
        return UnevenRoundedRectangle(topLeadingRadius: base, bottomLeadingRadius: base,
                                      bottomTrailingRadius: r, topTrailingRadius: r, style: .continuous)
    }

    static func columnShape(_ height: CGFloat) -> UnevenRoundedRectangle {
        let r = min(barRadius, height / 2)
        return UnevenRoundedRectangle(topLeadingRadius: r, bottomLeadingRadius: 0,
                                      bottomTrailingRadius: 0, topTrailingRadius: r, style: .continuous)
    }

    /// A value the model gave no text for. Thousands are printed whole up to
    /// 9,999: "1.2k" cannot be told from 1,150.
    static func number(_ value: Double) -> String { numbers([value])[0] }

    /// Values printed side by side, all to the same number of decimals: "3.0"
    /// next to "1.4", not "3".
    static func numbers(_ values: [Double]) -> [String] {
        let small = values.filter { abs($0) < 1_000 }
        let top = small.map(abs).max() ?? 0
        let most = top < 1 ? 3 : top < 10 ? 2 : top < 100 ? 1 : 0
        let places = (0...most).first { p in
            small.allSatisfy { v in
                let scaled = v * pow(10, Double(p))
                return abs(scaled - scaled.rounded()) < 1e-6
            }
        } ?? most
        let thousands = values.contains { abs($0) >= 10_000 }
        return values.map { value in
            let size = abs(value)
            if size >= 1_000_000 { return short(value / 1_000_000) + "M" }
            if size >= 10_000 || (thousands && size >= 1_000) { return short(value / 1_000) + "k" }
            if size >= 1_000 { return Int(value.rounded()).formatted(.number.locale(Locale(identifier: "en_US"))) }
            return String(format: "%.\(places)f", value)
        }
    }

    private static func short(_ value: Double) -> String {
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// What VoiceOver reads for a chart.
    static func summary(_ title: String, _ focus: VisualFocus, _ rows: [String]) -> String {
        ([focus.headline ?? "", title] + rows).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The few words a chart adds itself, in the language of the chart's own text:
/// a Chinese answer in an English interface gets "更新前", not "Before".
enum VisualWords {
    private static let keys = ["viz.before", "viz.after", "viz.axisFrom", "viz.other"]
    private static let lock = NSLock()
    /// These words only: a whole catalog is not kept for them.
    private static var known: [Localization.Locale: [String: String]] = [:]

    static func text(_ key: String, like sample: String) -> String {
        let active = Localization.shared.language.resolved
        let wanted = locale(of: sample, active: active)
        guard wanted != active else { return L(key) }
        lock.lock()
        defer { lock.unlock() }
        if known[wanted] == nil {
            let table = Strings.table(for: wanted)
            known[wanted] = Dictionary(uniqueKeysWithValues: keys.compactMap { k in table[k].map { (k, $0) } })
        }
        return known[wanted]?[key] ?? L(key)
    }

    private static func locale(of sample: String, active: Localization.Locale) -> Localization.Locale {
        let scalars = sample.unicodeScalars.map(\.value)
        if scalars.contains(where: { (0x3040...0x30FF).contains($0) }) { return .ja }
        if scalars.contains(where: { (0xAC00...0xD7A3).contains($0) }) { return .ko }
        // Han alone may also be Japanese or traditional Chinese.
        if scalars.contains(where: { (0x4E00...0x9FFF).contains($0) }) {
            return [.zhHans, .zhHant, .ja].contains(active) ? active : .zhHans
        }
        return [.en, .fr, .es].contains(active) ? active : .en
    }
}

/// The chart colours of the user's theme for pictures drawn outside the app.
enum VisualPalette {
    static func onWhite() -> (focus: String, context: String, mid: String, other: String) {
        let focus = Viz.focusNS(.light)
        // A second thing to point at: a warm red, or the blue of the original
        // look where the theme itself is warm.
        let hue = focus.usingColorSpace(.sRGB)?.hueComponent ?? 0.6
        let isWarm = hue < 0.17 || hue > 0.9
        return (hex(focus), hex(Viz.stepNS(.light, 0.62)), hex(Viz.stepNS(.light, 0.36)), isWarm ? "#2F6FB0" : "#C4553A")
    }

    private static func hex(_ color: NSColor) -> String {
        let c = color.usingColorSpace(.sRGB) ?? color
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
}

/// The card's opening lines: what the chart shows, then what is measured. With
/// no headline (or one the numbers contradict) the title takes its place.
private struct VizHeading: View {
    let title: String
    let focus: VisualFocus
    var detail: [String?] = []

    private var lead: String { focus.headline ?? title }

    private var measure: String {
        let parts = ([focus.headline == nil ? nil : title] + detail).compactMap { $0 }
            .filter { !$0.isEmpty && $0 != lead }
        let comma = parts.joined().unicodeScalars.contains { (0x3040...0x9FFF).contains($0.value) } ? "，" : ", "
        return parts.joined(separator: comma)
    }

    var body: some View {
        if !lead.isEmpty || !measure.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                if !lead.isEmpty {
                    Text(lead)
                        .sfFont(13.5, weight: .semibold)
                        .foregroundStyle(Tokens.text1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !measure.isEmpty {
                    Text(measure)
                        .sfFont(11.5)
                        .foregroundStyle(Tokens.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 13)
        } else {
            Color.clear.frame(height: 2)
        }
    }
}

/// Values as the rows print them. When every row carries the same unit
/// ("48.2 GB", "31 GB"), only the first and the focused row say it.
private func valueTexts(_ items: [VisualItem], focus: Int?) -> [String] {
    let plain = Viz.numbers(items.map(\.value))
    let full = items.indices.map { items[$0].note ?? plain[$0] }
    func split(_ text: String) -> (number: String, unit: String)? {
        guard let end = text.lastIndex(where: \.isNumber) else { return nil }
        let number = String(text[...end])
        let unit = text[text.index(after: end)...].trimmingCharacters(in: .whitespaces)
        guard number.allSatisfy({ $0.isNumber || ".,$¥€£ ".contains($0) }), !unit.isEmpty, unit != "%" else { return nil }
        return (number, unit)
    }
    let parts = full.map(split)
    guard items.count > 1, let unit = parts[0]?.unit, parts.allSatisfy({ $0?.unit == unit }) else { return full }
    return full.indices.map { $0 == 0 || $0 == focus ? full[$0] : parts[$0]!.number }
}

private struct RankedBarsView: View {
    let title: String
    let total: String?
    let items: [VisualItem]
    let footer: String?
    var order: VisualOrder = .desc
    var focus = VisualFocus()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.textScale) private var scale
    @State private var hoveredIndex: Int? = nil

    /// The row the chart is about: the one the answer names, else the first
    /// when sorted, else the largest that is not "other".
    private var leader: Int? {
        if let named = focus.highlight, let i = items.firstIndex(where: { $0.label == named }) { return i }
        if order == .keep {
            return items.indices.filter { !VisualSpecParser.isOther(items[$0].label) }
                .max { items[$0].value < items[$1].value }
        }
        return items.indices.first { !VisualSpecParser.isOther(items[$0].label) }
    }

    var body: some View {
        let lead = leader
        let values = valueTexts(items, focus: lead)
        let labelWidth = Viz.width(items.map(\.label), Viz.label * scale, weight: .semibold)
        let valueWidth = Viz.width(values, Viz.label * scale, weight: .semibold)
        let top = max(items.map(\.value).max() ?? 1, 0.0001)
        // The card is at least 240 wide. Labels longer than this share of it
        // go above their bars, where they are printed whole.
        let stacked = labelWidth > 118 * scale
        let pitch = (stacked ? 42 : 24) * scale
        let bar = 15 * scale

        VStack(alignment: .leading, spacing: 10) {
            VizHeading(title: title, focus: focus, detail: [total])
            GeometryReader { geo in
                let axis = stacked ? 0 : labelWidth + 9
                let room = max(20, geo.size.width - axis - valueWidth - 8)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        let isLead = i == lead
                        let lit = isLead || hoveredIndex == i
                        let y = CGFloat(i) * pitch
                        let length = item.value > 0 ? max(3, room * item.value / top) : 0
                        Text(item.label)
                            .sfFont(Viz.label, weight: isLead ? .semibold : .regular)
                            .foregroundStyle(lit ? Tokens.text1 : Tokens.text2)
                            .lineLimit(1)
                            .frame(width: stacked ? geo.size.width : labelWidth,
                                   height: stacked ? 18 * scale : pitch, alignment: stacked ? .leading : .trailing)
                            .offset(y: y)
                        HStack(spacing: 7) {
                            Viz.barShape(length, onAxis: !stacked)
                                .fill(isLead ? Viz.focus(colorScheme) : Viz.context(colorScheme))
                                .frame(width: length, height: bar)
                            Text(values[i])
                                .sfFont(Viz.label, weight: isLead ? .semibold : .regular)
                                .monospacedDigit()
                                .foregroundStyle(lit ? Tokens.text1 : Tokens.text2)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .frame(height: stacked ? 20 * scale : pitch)
                        .offset(x: axis, y: y + (stacked ? 17 * scale : 0))
                    }
                    if !stacked {
                        Rectangle()
                            .fill(Viz.axis(colorScheme))
                            .frame(width: 1, height: pitch * CGFloat(items.count))
                            .offset(x: axis - 1)
                    }
                    Color.clear
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            var row: Int?
                            if case .active(let p) = phase { row = min(max(Int(p.y / pitch), 0), items.count - 1) }
                            if row != hoveredIndex { hoveredIndex = row }
                        }
                }
            }
            .frame(height: pitch * CGFloat(items.count))

            if let footer {
                Text(footer)
                    .sfFont(11)
                    .foregroundStyle(Tokens.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 13)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Viz.summary(title, focus, items.map { "\($0.label) \($0.note ?? Viz.number($0.value))" }))
    }
}

/// Upright bars for amounts per day, week or month.
private struct ColumnsView: View {
    let title: String
    let note: String?
    let points: [VisualPoint]
    var focus = VisualFocus()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.textScale) private var scale
    @State private var hoveredIndex: Int? = nil

    var body: some View {
        let top = max(points.map(\.value).max() ?? 1, 0.0001)
        let lead = focus.highlight.flatMap { named in points.firstIndex { $0.label == named } }
            ?? points.indices.max { points[$0].value < points[$1].value }
        let values = Viz.numbers(points.map(\.value))
        let plot = 104 * scale
        let head = 18 * scale

        VStack(alignment: .leading, spacing: 10) {
            VizHeading(title: title, focus: focus, detail: [note])
            GeometryReader { geo in
                let slot = geo.size.width / CGFloat(points.count)
                let column = min(slot * 0.66, 34 * scale)
                let valueWidth = Viz.width(values, 11 * scale, weight: .semibold)
                let allValues = valueWidth <= slot
                let every = max(1, Int(ceil((Viz.width(points.map(\.label), 11 * scale, weight: .semibold) + 4) / slot)))
                ZStack(alignment: .topLeading) {
                    ForEach(Array(points.enumerated()), id: \.offset) { i, point in
                        let isLead = i == lead
                        let lit = isLead || hoveredIndex == i
                        let height = max(point.value > 0 ? 2 : 0, plot * point.value / top)
                        let x = slot * CGFloat(i)
                        Viz.columnShape(height)
                            .fill(isLead ? Viz.focus(colorScheme) : Viz.context(colorScheme))
                            .frame(width: column, height: height)
                            .offset(x: x + (slot - column) / 2, y: head + plot - height)
                        if hoveredIndex.map({ allValues || $0 == i }) ?? (allValues || isLead) {
                            Text(values[i])
                                .sfFont(11, weight: isLead ? .semibold : .regular)
                                .monospacedDigit()
                                .foregroundStyle(lit ? Tokens.text1 : Tokens.text2)
                                .fixedSize()
                                .frame(width: max(slot, valueWidth), height: head)
                                .offset(x: min(max(x + (slot - max(slot, valueWidth)) / 2, 0),
                                               geo.size.width - max(slot, valueWidth)), y: plot - height - 1)
                        }
                        if i % every == (lead ?? 0) % every {
                            Text(point.label)
                                .sfFont(11, weight: isLead ? .semibold : .regular)
                                .foregroundStyle(lit ? Tokens.text1 : Tokens.text3)
                                .fixedSize()
                                .frame(width: slot, height: 18 * scale)
                                .offset(x: x, y: head + plot + 4)
                        }
                    }
                    Rectangle()
                        .fill(Viz.axis(colorScheme))
                        .frame(height: 1)
                        .offset(y: head + plot)
                    Color.clear
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            var at: Int?
                            if case .active(let p) = phase { at = min(max(Int(p.x / slot), 0), points.count - 1) }
                            if at != hoveredIndex { hoveredIndex = at }
                        }
                }
            }
            .frame(height: head + plot + 22 * scale)
        }
        .padding(.bottom, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Viz.summary(title, focus, points.map { "\($0.label) \(Viz.number($0.value))" }))
    }
}

/// A level over time: straight segments between the readings, both ends labelled.
private struct TrendView: View {
    let title: String
    let note: String?
    let points: [VisualPoint]
    var focus = VisualFocus()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.textScale) private var scale
    @State private var hoveredIndex: Int? = nil

    /// Round tick values around the readings, from zero unless the readings
    /// sit well above it.
    private var ticks: [Double] {
        let lo = points.map(\.value).min() ?? 0, hi = points.map(\.value).max() ?? 1
        let span = hi - lo
        let zoomed = lo > 0 && span / hi < 0.45
        let from = zoomed || lo < 0 ? lo : 0
        let raw = max((hi - from) / 3, max(abs(hi), 1) * 0.02)
        let unit = pow(10, floor(log10(raw)))
        let step = unit * ([1, 2, 2.5, 5, 10].first { $0 * unit >= raw * 0.999 } ?? 10)
        var first = (from / step).rounded(.down) * step
        if lo >= 0 { first = max(0, first) }
        var out = [first]
        while out[out.count - 1] < hi - step * 0.001, out.count < 8 { out.append(first + step * Double(out.count)) }
        if out.count == 1 { out.append(first + step) }
        return out
    }

    private var xTicks: [Int] {
        points.count >= 5 ? [0, points.count / 2, points.count - 1] : Array(points.indices)
    }

    /// The readings that carry a number: the ends and the highlighted one.
    private var labelled: [Int] {
        if let hoveredIndex { return [hoveredIndex] }
        let named = focus.highlight.flatMap { want in points.firstIndex { $0.label == want } }
        var out = [0, points.count - 1]
        if let named, !out.contains(named) { out.append(named) }
        return out
    }

    /// The names under the axis, each centred on its tick and kept inside the
    /// card. Swift Charts starts them at the tick and drops the last one.
    @ViewBuilder
    private func xLabels(_ proxy: ChartProxy, _ geo: GeometryProxy) -> some View {
        if let frame = proxy.plotFrame {
            let plot = geo[frame]
            ZStack(alignment: .topLeading) {
                ForEach(xTicks, id: \.self) { i in
                    let width = Viz.width([points[i].label], 11 * scale)
                    let x = plot.minX + (proxy.position(forX: i) ?? 0)
                    Text(points[i].label)
                        .sfFont(11)
                        .foregroundStyle(Tokens.text3)
                        .fixedSize()
                        .offset(x: min(max(x - width / 2, 0), geo.size.width - width), y: plot.maxY + 5)
                }
            }
        }
    }

    /// Above the point, or below it when the line passes above.
    private func isBelow(_ i: Int, _ ticks: [Double]) -> Bool {
        // Not where the text would run into the axis.
        guard points[i].value - ticks[0] > (ticks[ticks.count - 1] - ticks[0]) * 0.24 else { return false }
        let near = [i - 1, i + 1].filter(points.indices.contains).map { points[$0].value }
        return !near.isEmpty && near.allSatisfy { $0 > points[i].value }
    }

    var body: some View {
        let ticks = ticks
        let values = Viz.numbers(points.map(\.value))
        let tickTexts = Viz.numbers(ticks)
        let floorValue = ticks[0], ceiling = ticks[ticks.count - 1]
        let last = points.count - 1

        VStack(alignment: .leading, spacing: 10) {
            VizHeading(title: title, focus: focus,
                       detail: [note, floorValue > 0 ? String(format: VisualWords.text("viz.axisFrom", like: title + points[0].label),
                                                                         Viz.number(floorValue)) : nil])
            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    LineMark(x: .value("Index", index), y: .value("Value", point.value))
                        .interpolationMethod(.linear)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(Viz.focus(colorScheme))
                }
                ForEach(labelled, id: \.self) { i in
                    PointMark(x: .value("Index", i), y: .value("Value", points[i].value))
                        .symbolSize(38 * scale)
                        .foregroundStyle(Viz.focus(colorScheme))
                        .annotation(position: isBelow(i, ticks) ? .bottom : .top, spacing: 3,
                                    overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            VStack(spacing: 0) {
                                Text(values[i])
                                    .sfFont(Viz.label, weight: i == last || i == hoveredIndex ? .semibold : .regular)
                                    .monospacedDigit()
                                    .foregroundStyle(Tokens.text1)
                                if hoveredIndex == i, !xTicks.contains(i) {
                                    Text(points[i].label).sfFont(10).foregroundStyle(Tokens.text3)
                                }
                            }
                            .fixedSize()
                        }
                }
            }
            .chartYScale(domain: floorValue...ceiling)
            .chartXScale(domain: 0...max(last, 1), range: .plotDimension(startPadding: 20, endPadding: 18))
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: xTicks) { value in
                    AxisTick(length: 3, stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(Viz.axis(colorScheme))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: ticks) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: value.index == 0 ? 1 : 0.5))
                        .foregroundStyle(value.index == 0 ? Viz.axis(colorScheme) : Viz.gridline(colorScheme))
                    AxisValueLabel {
                        if tickTexts.indices.contains(value.index) {
                            Text(tickTexts[value.index]).sfFont(11).monospacedDigit().foregroundStyle(Tokens.text3)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .overlay(alignment: .topLeading) { xLabels(proxy, geo) }
                        .onContinuousHover { phase in
                            var at: Int?
                            if case .active(let location) = phase, let frame = proxy.plotFrame,
                               let raw: Double = proxy.value(atX: location.x - geo[frame].origin.x) {
                                at = min(max(Int(raw.rounded()), 0), last)
                            }
                            if at != hoveredIndex { hoveredIndex = at }
                        }
                }
            }
            .frame(height: 122 * scale)
            // The value over the highest point may stand above the plot, and
            // `xLabels` stands below it.
            .padding(.top, 12)
            .padding(.bottom, 17 * scale)
        }
        .padding(.bottom, 11)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Viz.summary(title, focus, points.map { "\($0.label) \(Viz.number($0.value))" }))
    }
}

/// Parts of a whole on one divided bar. Lengths compare more exactly than the
/// angles of a donut, and the names stand under their own parts.
private struct ShareView: View {
    let title: String
    let items: [VisualItem]
    var focus = VisualFocus()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.textScale) private var scale
    @State private var hoveredIndex: Int? = nil

    /// At most six parts: the smallest beyond that join "other".
    private var parts: [VisualItem] {
        guard items.count > 6 else { return items }
        let rest = items[5...].reduce(0) { $0 + $1.value }
        let name = items.last { VisualSpecParser.isOther($0.label) }?.label ?? VisualWords.text("viz.other", like: title + items[0].label)
        return Array(items.prefix(5)) + [VisualItem(label: name, value: rest, note: nil)]
    }

    var body: some View {
        let parts = parts
        let total = max(parts.map(\.value).reduce(0, +), 0.0001)
        let shares = parts.map { $0.value / total }
        let percents = shares.map { $0 > 0 && $0 < 0.01 ? "<1%" : "\(Int(($0 * 100).rounded()))%" }
        let lead = focus.highlight.flatMap { named in parts.firstIndex { $0.label == named } } ?? 0
        let colors = tints(count: parts.count, lead: lead)
        // The card width at which every name fits under its part.
        let needed = parts.indices.map {
            (Viz.width([parts[$0].label, percents[$0]], 11.5 * scale, weight: .semibold) + 5) / max(shares[$0], 0.001)
        }.max() ?? 0

        VStack(alignment: .leading, spacing: 10) {
            VizHeading(title: title, focus: focus)
            VStack(alignment: .leading, spacing: 7) {
                GeometryReader { geo in
                    HStack(spacing: gap) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { i, _ in
                            Rectangle()
                                .fill(colors[i])
                                .opacity(hoveredIndex == nil || hoveredIndex == i ? 1 : 0.6)
                                .frame(width: segment(shares[i], of: geo.size.width, count: parts.count))
                                .onHover { hoveredIndex = $0 ? i : (hoveredIndex == i ? nil : hoveredIndex) }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .frame(height: 26 * scale)
                // Names go under the parts only when each fits its own.
                ViewThatFits(in: .horizontal) {
                    GeometryReader { geo in
                        HStack(alignment: .top, spacing: gap) {
                            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                                let trailing = i == parts.count - 1 && parts.count > 1
                                VStack(alignment: trailing ? .trailing : .leading, spacing: 1) {
                                    label(part.label, i, lead)
                                    label(percents[i], i, lead)
                                }
                                .frame(width: segment(shares[i], of: geo.size.width, count: parts.count),
                                       alignment: trailing ? .trailing : .leading)
                            }
                        }
                    }
                    .frame(minWidth: needed, idealWidth: needed, maxWidth: .infinity)
                    .frame(height: 31 * scale)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                            HStack(spacing: 7) {
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(colors[i])
                                    .frame(width: 9 * scale, height: 9 * scale)
                                label(part.label, i, lead)
                                Spacer(minLength: 8)
                                label(percents[i], i, lead)
                            }
                        }
                    }
                }
            }
        }
        .padding(.bottom, 13)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Viz.summary(title, focus, parts.indices.map { "\(parts[$0].label) \(percents[$0])" }))
    }

    private let gap: CGFloat = 1.5

    private func segment(_ share: Double, of width: CGFloat, count: Int) -> CGFloat {
        max(2, (width - gap * CGFloat(count - 1)) * share)
    }

    private func label(_ text: String, _ i: Int, _ lead: Int) -> some View {
        Text(text)
            .sfFont(11.5, weight: i == lead ? .semibold : .regular)
            .monospacedDigit()
            .foregroundStyle(i == lead || i == hoveredIndex ? Tokens.text1 : Tokens.text2)
            .lineLimit(1)
    }

    /// The part the chart is about takes the focus colour, wherever it stands.
    private func tints(count: Int, lead: Int) -> [Color] {
        var steps = Viz.shares(colorScheme)
        let first = steps.removeFirst()
        return (0..<count).map { i in i == lead ? first : steps[min(i < lead ? i : i - 1, steps.count - 1)] }
    }
}

/// Before and after on one line per thing: a pale dot, a full one, and the
/// distance between them.
private struct CompareView: View {
    let title: String
    let note: String?
    let pairs: [VisualPair]
    let before: String
    let after: String
    var focus = VisualFocus()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.textScale) private var scale
    @State private var hoveredIndex: Int? = nil

    private var domain: (lo: Double, hi: Double) {
        let all = pairs.flatMap { [$0.before, $0.after] }
        let lo = all.min() ?? 0, hi = all.max() ?? 1
        return hi > lo ? (lo, hi) : (lo - 1, hi + 1)
    }

    var body: some View {
        let labelWidth = Viz.width(pairs.map(\.label), Viz.label * scale, weight: .semibold)
        let numbers = Viz.numbers(pairs.flatMap { [$0.before, $0.after] })
        let numberWidth = Viz.width(numbers, Viz.label * scale, weight: .semibold)
        let stacked = labelWidth > 118 * scale
        let pitch = (stacked ? 42 : 26) * scale
        let dot = 10 * scale
        let (lo, hi) = domain

        VStack(alignment: .leading, spacing: 9) {
            VizHeading(title: title, focus: focus, detail: [note])
            HStack(spacing: 14) {
                key(before, Viz.context(colorScheme))
                key(after, Viz.focus(colorScheme))
            }
            GeometryReader { geo in
                let left = (stacked ? 0 : labelWidth + 10) + numberWidth + 7 + dot / 2
                let room = max(20, geo.size.width - left - numberWidth - 7 - dot / 2)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(pairs.enumerated()), id: \.offset) { i, pair in
                        let named = pair.label == focus.highlight
                        let lit = named || hoveredIndex == i
                        let y = CGFloat(i) * pitch
                        let mid = y + (stacked ? 30 * scale : pitch / 2)
                        let from = left + room * (pair.before - lo) / (hi - lo)
                        let to = left + room * (pair.after - lo) / (hi - lo)
                        Text(pair.label)
                            .sfFont(Viz.label, weight: named ? .semibold : .regular)
                            .foregroundStyle(lit ? Tokens.text1 : Tokens.text2)
                            .lineLimit(1)
                            .frame(width: stacked ? geo.size.width : labelWidth,
                                   height: stacked ? 18 * scale : pitch, alignment: stacked ? .leading : .trailing)
                            .offset(y: y)
                        Capsule()
                            .fill(Viz.context(colorScheme))
                            .frame(width: abs(to - from), height: 2.5 * scale)
                            .position(x: (from + to) / 2, y: mid)
                        Circle().fill(Viz.context(colorScheme)).frame(width: dot, height: dot).position(x: from, y: mid)
                        Circle().fill(Viz.focus(colorScheme)).frame(width: dot, height: dot).position(x: to, y: mid)
                        number(numbers[i * 2], false, leading: from <= to, at: from, mid, numberWidth, dot)
                        number(numbers[i * 2 + 1], true, leading: from > to, at: to, mid, numberWidth, dot)
                    }
                    Color.clear
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            var row: Int?
                            if case .active(let p) = phase { row = min(max(Int(p.y / pitch), 0), pairs.count - 1) }
                            if row != hoveredIndex { hoveredIndex = row }
                        }
                }
            }
            .frame(height: pitch * CGFloat(pairs.count))
        }
        .padding(.bottom, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Viz.summary(title, focus, pairs.map {
            "\($0.label) \(before) \(Viz.number($0.before)) \(after) \(Viz.number($0.after))"
        }))
    }

    private func number(_ value: String, _ strong: Bool, leading: Bool, at x: CGFloat, _ y: CGFloat,
                        _ width: CGFloat, _ dot: CGFloat) -> some View {
        Text(value)
            .sfFont(Viz.label, weight: strong ? .semibold : .regular)
            .monospacedDigit()
            .foregroundStyle(strong ? Tokens.text1 : Tokens.text3)
            .fixedSize()
            .frame(width: width, alignment: leading ? .trailing : .leading)
            .position(x: leading ? x - dot / 2 - 5 - width / 2 : x + dot / 2 + 5 + width / 2, y: y)
    }

    private func key(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8 * scale, height: 8 * scale)
            Text(text).sfFont(11).foregroundStyle(Tokens.text3).lineLimit(1)
        }
    }
}

private struct StatView: View {
    let label: String
    let value: String
    let delta: String?
    let note: String?
    @Environment(\.colorScheme) private var colorScheme

    private var deltaTint: Color {
        guard let delta else { return Viz.focus(colorScheme) }
        let trimmed = delta.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("+") || trimmed.hasPrefix("↑") {
            return Viz.positive(colorScheme)
        }
        if trimmed.hasPrefix("-") || trimmed.hasPrefix("−") || trimmed.hasPrefix("↓") {
            return Viz.negative(colorScheme)
        }
        return Viz.focus(colorScheme)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if !label.isEmpty {
                    Text(label)
                        .sfFont(Tokens.TypeSize.meta, weight: .medium)
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                }
                Text(value)
                    .sfFont(Tokens.TypeSize.figure, weight: .semibold)
                    .foregroundStyle(Tokens.text1)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if delta != nil || note != nil {
                VStack(alignment: .trailing, spacing: 4) {
                    if let delta {
                        Text(delta)
                            .sfFont(Tokens.TypeSize.meta, weight: .semibold).monospacedDigit()
                            .foregroundStyle(deltaTint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(deltaTint.opacity(colorScheme == .dark ? 0.16 : 0.11))
                            )
                            .lineLimit(1)
                    }
                    if let note {
                        Text(note)
                            .font(Viz.axis)
                            .foregroundStyle(Tokens.text3)
                            .lineLimit(1)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([label, value, delta, note].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Laid out after tool-ui's `ApprovalCard` (assistant-ui/tool-ui): a header
/// line, a separator, then a description list with the label in a fixed
/// column and the value beside it. The icon is a plain symbol, no tile.
private struct EntityCardView: View {
    let entity: VisualEntity

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if let symbol {
                    Image(icon: symbol)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Tokens.text3)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(entity.title)
                        .sfFont(13, weight: .semibold)
                        .foregroundStyle(Tokens.text1)
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle = entity.subtitle {
                        Text(subtitle)
                            .font(Viz.value)
                            .foregroundStyle(Tokens.text4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !entity.facts.isEmpty {
                Divider().overlay(Tokens.hairline)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(Array(entity.facts.enumerated()), id: \.offset) { _, fact in
                        GridRow {
                            Text(fact.label)
                                .font(Viz.value)
                                .foregroundStyle(Tokens.text4)
                                .fixedSize()
                            Text(fact.value)
                                .font(Viz.row)
                                .foregroundStyle(Tokens.text2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            if let label = entity.actionLabel, let url = entity.actionURL {
                Button {
                    LinkGate.shared.open(url)
                } label: {
                    HStack(spacing: 5) {
                        Text(label)
                            .sfFont(11, weight: .medium)
                        Image(icon: "arrow.up.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(Tokens.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    /// An SF Symbol the model named; none when it named nothing the system has.
    private var symbol: String? {
        guard let icon = entity.icon,
              NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil else {
            return nil
        }
        return icon
    }
}

/// What the answer shows while the fence is still open — the shape of the block
/// about to arrive, so the thread does not jump from a line of text to a chart.
struct VisualSkeletonView: View {
    @Environment(\.chatBubbleGlass) private var onDesktop
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.window, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Viz.trackFill(colorScheme))
                .frame(width: 150, height: 10)
                .padding(.top, 15)
            RoundedRectangle(cornerRadius: 3)
                .fill(Viz.trackFill(colorScheme))
                .frame(width: 84, height: 8)
                .padding(.top, 8)
                .padding(.bottom, 14)
            ForEach([(44, 0.85), (30, 0.62), (52, 0.44)], id: \.0) { label, ratio in
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Viz.trackFill(colorScheme))
                        .frame(width: CGFloat(label), height: 8)
                        .frame(width: 52, alignment: .trailing)
                    GeometryReader { geo in
                        Viz.barShape(geo.size.width * ratio, onAxis: false)
                            .fill(Viz.trackFill(colorScheme))
                            .frame(width: geo.size.width * ratio)
                    }
                    .frame(height: 15)
                }
                .frame(height: 24)
            }
            Color.clear.frame(height: 12)
        }
        .padding(.horizontal, 14)
        .frame(minWidth: 240, idealWidth: 300, maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Viz.cardFill(colorScheme)))
        .overlay(shape.strokeBorder(Viz.cardBorder(colorScheme), lineWidth: 0.5))
        .modifier(OptionalSmokedGlass(radius: Tokens.Radius.window, on: onDesktop))
        .accessibilityHidden(true)
    }
}


// MARK: - In-chat connector authorization card

/// Extracts a clean brand background color and high-contrast foreground ink
/// from a connector's logo image, cached once per connector id.
private enum ConnectorBrandPalette {
    struct Palette {
        let background: Color
        let ink: Color
        let muted: Color
        let badgeFill: Color
        let buttonFill: Color
        let buttonInk: Color
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Palette] = [:]

    /// Monochrome / neutral brands use the warm-ivory paper card (same as
    /// `NotchiPageCard` and light `LinkCardView`s).
    private static let paper = Palette(
        background: Color(red: 0.96, green: 0.96, blue: 0.95),
        ink: Color(red: 0x1D / 255, green: 0x1D / 255, blue: 0x1F / 255),
        muted: Color(red: 0x5A / 255, green: 0x5A / 255, blue: 0x62 / 255),
        badgeFill: Color.black.opacity(0.08),
        buttonFill: Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255),
        buttonInk: .white
    )

    static func palette(for id: String) -> Palette {
        lock.lock()
        if let hit = cache[id] { lock.unlock(); return hit }
        lock.unlock()
        let computed = compute(for: id)
        lock.lock()
        cache[id] = computed
        lock.unlock()
        return computed
    }

    private static func compute(for id: String) -> Palette {
        guard let img = NSImage(named: "ConnectorLogo-\(id)"),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return paper
        }
        let dim = 24
        var rgba = [UInt8](repeating: 0, count: dim * dim * 4)
        guard let ctx = CGContext(
            data: &rgba, width: dim, height: dim, bitsPerComponent: 8,
            bytesPerRow: dim * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return paper }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        // Bucket colorful pixels by hue (12 buckets) and pick the dominant
        // saturated brand color, ignoring near-white canvas and near-black outlines.
        struct Bucket { var count = 0; var r = 0.0; var g = 0.0; var b = 0.0; var score = 0.0 }
        var buckets = [Bucket](repeating: Bucket(), count: 12)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = Double(rgba[i + 3]) / 255.0
            guard a > 0.5 else { continue }
            let r = Double(rgba[i]) / 255.0
            let g = Double(rgba[i + 1]) / 255.0
            let b = Double(rgba[i + 2]) / 255.0
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let sat = maxC > 0 ? delta / maxC : 0
            // Skip white background, dark grays, and desaturated fringes.
            guard sat > 0.28, maxC > 0.22, !(maxC > 0.92 && sat < 0.35) else { continue }
            var hue: Double = 0
            if delta > 0 {
                if maxC == r { hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
                else if maxC == g { hue = (b - r) / delta + 2 }
                else { hue = (r - g) / delta + 4 }
                hue *= 60
                if hue < 0 { hue += 360 }
            }
            let idx = min(11, max(0, Int(hue / 30.0)))
            let weight = sat * (0.5 + 0.5 * maxC)
            buckets[idx].count += 1
            buckets[idx].r += r * weight
            buckets[idx].g += g * weight
            buckets[idx].b += b * weight
            buckets[idx].score += weight
        }

        guard let best = buckets.max(by: { $0.score < $1.score }), best.count >= 6, best.score > 0 else {
            return paper
        }
        let r = best.r / best.score
        let g = best.g / best.score
        let b = best.b / best.score
        // Relative luminance (WCAG) to pick crisp white or dark ink.
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let useDarkInk = lum > 0.62
        return Palette(
            background: Color(red: r, green: g, blue: b),
            ink: useDarkInk ? Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255) : .white,
            muted: useDarkInk ? Color.black.opacity(0.68) : Color.white.opacity(0.84),
            badgeFill: useDarkInk ? Color.black.opacity(0.11) : Color.white.opacity(0.20),
            buttonFill: useDarkInk ? Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255) : .white,
            buttonInk: useDarkInk ? .white : Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255)
        )
    }
}

/// The in-chat card for reading Messages (`text_agent`), drawn like
/// `ConnectorInviteCard`. Connect opens Full Disk Access with the drag guide;
/// the card checks the grant while it is on screen and turns to Connected.
struct MessagesAccessCard: View {
    static let id = "messages"
    /// The option a waiting tool call receives when access turns on.
    static let grantedOption = "granted"
    var reason: String? = nil
    /// Set when a tool call is waiting on this card.
    var onGranted: (() -> Void)? = nil
    @State private var granted = TextAgentStore.canRead()
    @Environment(\.chatBubbleGlass) private var onDesktop

    private static let palette = ConnectorBrandPalette.Palette(
        background: Color(red: 0.20, green: 0.74, blue: 0.34),
        ink: .white,
        muted: Color.white.opacity(0.84),
        badgeFill: Color.white.opacity(0.20),
        buttonFill: .white,
        buttonInk: Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255))

    var body: some View {
        let palette = Self.palette
        let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)
        HStack(alignment: .center, spacing: 11) {
            Image(nsImage: Self.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("permissions.messages"))
                    .sfFont(Tokens.TypeSize.form, weight: .semibold)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Text(L(granted ? "connector.messages.summary" : "connector.messages.needsAccess"))
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(palette.muted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if granted {
                HStack(spacing: 4) {
                    Image(icon: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("Connected")
                        .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                }
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.badgeFill, in: Capsule(style: .continuous))
                .fixedSize()
            } else {
                Button {
                    ScreenPermissionGuideController.shared.showFullDiskAccessGuide()
                } label: {
                    Text(L("connector.messages.grant"))
                        .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                        .foregroundStyle(palette.buttonInk)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(palette.buttonFill, in: Capsule(style: .continuous))
                        .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                }
                .buttonStyle(PlatePressStyle())
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(shape.fill(palette.background))
        .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
        .clipShape(shape)
        .background {
            if onDesktop { LightGlassShadow(shape: shape) }
        }
        .task {
            // Full Disk Access has no callback; check while the card is shown.
            while !granted, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let now = await Task.detached { TextAgentStore.canRead() }.value
                if now {
                    withAnimation(.easeOut(duration: 0.18)) { granted = true }
                    onGranted?()
                }
            }
        }
    }

    private static let icon: NSImage = {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "message.fill", accessibilityDescription: nil) ?? NSImage()
    }()
}

/// Inline card rendered from a ```connector fence inside an answer: solid
/// brand-colored rounded card (matching `LinkCardView`), with the brand icon,
/// title + Third-party badge + summary on the left and a high-contrast Connect
/// action pill on the right.
struct ConnectorInviteCard: View {
    let connectorID: String
    var reason: String? = nil
    @ObservedObject private var auth = MCPConnectorAuth.shared
    @Environment(\.chatBubbleGlass) private var onDesktop
    @State private var displayedPhase: MCPConnectorAuth.Phase = .idle
    @State private var qrImage: NSImage? = nil
    @State private var loginAccount = ""
    @State private var loginPassword = ""

    private var connector: MCPConnector? { MCPConnector.find(connectorID) }

    var body: some View {
        if let connector {
            let livePhase = auth.phase(connector.id)
            let isConnected = auth.connected.contains(connector.id)
            let isWaiting = auth.isWaiting(connector.id)
            let palette = ConnectorBrandPalette.palette(for: connector.id)
            let shape = RoundedRectangle(cornerRadius: ChatBubbleChrome.cardRadius, style: .continuous)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 11) {
                    Image("ConnectorLogo-\(connector.id)")
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(connector.title)
                                .sfFont(Tokens.TypeSize.form, weight: .semibold)
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                            if connector.composio {
                                Text("Third-party")
                                    .sfFont(Tokens.TypeSize.caption, weight: .medium)
                                    .foregroundStyle(palette.ink.opacity(0.88))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(palette.badgeFill, in: Capsule(style: .continuous))
                                    .fixedSize()
                            }
                        }
                        subtitle(for: connector, phase: displayedPhase, palette: palette)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    actionPill(connector: connector, isConnected: isConnected, isWaiting: isWaiting, palette: palette)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
                .onTapGesture {
                    if !isConnected && !isWaiting {
                        auth.requestConnect(connector, fromChat: true)
                    }
                }

                if !isConnected {
                    inlineAuthBody(connector: connector, phase: displayedPhase, palette: palette)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(shape.fill(palette.background))
            .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
            .clipShape(shape)
            .background {
                if onDesktop { LightGlassShadow(shape: shape) }
            }
            .onAppear {
                displayedPhase = livePhase
                if case .qrCode(let url) = livePhase {
                    qrImage = MijiaAuth.qrImage(from: url)
                }
            }
            .onChange(of: livePhase) { _, newPhase in
                if case .qrCode(let url) = newPhase {
                    qrImage = MijiaAuth.qrImage(from: url)
                }
                withAnimation(.easeOut(duration: 0.18)) {
                    displayedPhase = newPhase
                }
                if case .qrCode = newPhase {} else {
                    qrImage = nil
                }
            }
            .onChange(of: isConnected) { _, nowConnected in
                if nowConnected {
                    loginAccount = ""
                    loginPassword = ""
                    qrImage = nil
                }
            }
        }
    }

    @ViewBuilder
    private func inlineAuthBody(
        connector: MCPConnector,
        phase: MCPConnectorAuth.Phase,
        palette: ConnectorBrandPalette.Palette
    ) -> some View {
        switch phase {
        case .qrCode(let qrURL):
            if let qr = qrImage ?? MijiaAuth.qrImage(from: qrURL) {
                HStack {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 132, height: 132)
                        .padding(8)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 55)
                .padding(.trailing, 14)
                .padding(.top, 2)
                .padding(.bottom, 14)
                .transition(.opacity)
            }
        case .credentials:
            let isHA = connector.id == "homeassistant"
            let canSubmit = !loginAccount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !loginPassword.isEmpty
            VStack(alignment: .leading, spacing: 8) {
                TextField(
                    "",
                    text: $loginAccount,
                    prompt: Text(L(isHA ? "connector.ha.url" : "connector.midea.account"))
                        .foregroundStyle(palette.muted)
                )
                .textFieldStyle(.plain)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(palette.ink)
                .tint(palette.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(palette.badgeFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                HStack(spacing: 8) {
                    SecureField(
                        "",
                        text: $loginPassword,
                        prompt: Text(L(isHA ? "connector.ha.token" : "connector.midea.password"))
                            .foregroundStyle(palette.muted)
                    )
                    .textFieldStyle(.plain)
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(palette.badgeFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .onSubmit {
                        guard canSubmit else { return }
                        auth.submitCredentials(connector, account: loginAccount, password: loginPassword)
                    }

                    Button {
                        auth.submitCredentials(connector, account: loginAccount, password: loginPassword)
                    } label: {
                        Text(L(isHA ? "connector.ha.submit" : "connector.midea.submit"))
                            .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                            .foregroundStyle(palette.buttonInk)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(palette.buttonFill, in: Capsule(style: .continuous))
                            .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                    }
                    .buttonStyle(PlatePressStyle())
                    .disabled(!canSubmit)
                    .opacity(canSubmit ? 1 : 0.45)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 2)
            .padding(.bottom, 13)
            .transition(.opacity)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func actionPill(
        connector: MCPConnector,
        isConnected: Bool,
        isWaiting: Bool,
        palette: ConnectorBrandPalette.Palette
    ) -> some View {
        if isConnected {
            HStack(spacing: 4) {
                Image(icon: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                Text("Connected")
                    .sfFont(Tokens.TypeSize.meta, weight: .semibold)
            }
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.badgeFill, in: Capsule(style: .continuous))
            .fixedSize()
        } else if isWaiting {
            Button {
                auth.cancel()
            } label: {
                Text(L("connector.cancel"))
                    .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(palette.badgeFill, in: Capsule(style: .continuous))
            }
            .buttonStyle(PlatePressStyle())
            .fixedSize()
        } else {
            Button {
                auth.requestConnect(connector, fromChat: true)
            } label: {
                Text(L("connector.connect"))
                    .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                    .foregroundStyle(palette.buttonInk)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(palette.buttonFill, in: Capsule(style: .continuous))
                    .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
            }
            .buttonStyle(PlatePressStyle())
            .fixedSize()
        }
    }

    @ViewBuilder
    private func subtitle(
        for connector: MCPConnector,
        phase: MCPConnectorAuth.Phase,
        palette: ConnectorBrandPalette.Palette
    ) -> some View {
        switch phase {
        case .code(let code):
            Text(L("connector.code", code))
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(palette.muted)
                .lineLimit(2)
        case .qrCode:
            Text(L("connector.mijia.scan"))
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(palette.muted)
                .lineLimit(2)
        case .credentials:
            Text(L(connector.id == "homeassistant" ? "connector.ha.signIn" : "connector.midea.signIn"))
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(palette.muted)
                .lineLimit(2)
        case .waiting:
            Text(L(connector.qrLogin || connector.credentialsLogin ? "telegram.checking" : "connector.waiting"))
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(palette.muted)
                .lineLimit(1)
        case .failed(let message):
            Text(message)
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(palette.ink)
                .lineLimit(2)
        case .idle:
            let text = (reason?.isEmpty == false ? reason : nil) ?? connector.summary
            if !text.isEmpty {
                Text(text)
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(palette.muted)
                    .lineLimit(2)
            }
        }
    }
}

#if DEBUG
/// Charts drawn to PNGs by the running app, off screen: a distributed
/// notification `com.notch.visualsnapshot` with `in` (a JSON array of viz
/// blocks), `out` (a path prefix), `look` (light, dark) and `accent`.
@MainActor
enum VisualSnapshot {
    static func install() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.notch.visualsnapshot"), object: nil, queue: .main
        ) { note in
            let info = (note.userInfo as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            MainActor.assumeIsolated { draw(info) }
        }
    }

    private static func draw(_ info: [String: String]) {
        guard let path = info["in"], let out = info["out"],
              let data = FileManager.default.contents(atPath: path),
              let blocks = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return }
        let scheme: ColorScheme = info["look"] == "light" ? .light : .dark
        Viz.previewAccent = info["accent"].flatMap(AccentChoice.init)
        defer { Viz.previewAccent = nil }
        let specs = blocks.map { block -> VisualSpec? in
            guard let json = try? JSONSerialization.data(withJSONObject: block) else { return nil }
            return VisualSpecParser.parse(String(decoding: json, as: UTF8.self), language: "viz")
        }
        let columns = max(1, Int(info["columns"] ?? "") ?? 3)
        let sheet = HStack(alignment: .top, spacing: 16) {
            ForEach(0..<columns, id: \.self) { column in
                VStack(spacing: 16) {
                    ForEach(specs.indices.filter { $0 % columns == column }, id: \.self) { i in
                        if let spec = specs[i] { VisualBlockView(spec: spec) } else { Text("block \(i) did not parse") }
                    }
                    if column == columns - 1 { VisualSkeletonView() }
                }
                .frame(width: CGFloat(Double(info["width"] ?? "") ?? 340))
            }
        }
        .padding(20)
        .background(Color(nsColor: NSColor(white: scheme == .dark ? 0.1 : 1, alpha: 1)))
        .environment(\.colorScheme, scheme)
        .environment(\.textScale, CGFloat(Double(info["scale"] ?? "") ?? 1))
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2
        var image: CGImage?
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            image = renderer.cgImage
        }
        guard let image,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: out))
    }
}
#endif
