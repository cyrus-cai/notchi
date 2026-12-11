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
// block makes: a title, one of five marks, and labelled values. Every field is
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
    case ranked(title: String, total: String?, items: [VisualItem], footer: String?, order: VisualOrder = .desc)
    /// A line over ordered labels (days, months, years).
    case trend(title: String, note: String?, points: [VisualPoint])
    /// Share of a whole, at most six slices.
    case donut(title: String, items: [VisualItem])
    /// One figure with an optional change.
    case stat(label: String, value: String, delta: String?, note: String?)
    case entity(VisualEntity)
    /// Inline connector authorization card: lets the user connect an app right
    /// inside the conversation without opening Settings.
    case connector(id: String, reason: String?)

    var isEmpty: Bool {
        switch self {
        case .ranked(_, _, let items, _, _): return items.isEmpty
        case .trend(_, _, let points): return points.isEmpty
        case .donut(_, let items): return items.isEmpty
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
    }

    struct Action: Decodable {
        var label: String?
        var url: String?
    }

    var type: String?
    var title: String?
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
                           items: items, footer: clean(payload.footer), order: order)
        case "line", "trend", "area":
            let points = (payload.points ?? payload.items ?? []).compactMap { item -> VisualPoint? in
                guard let label = clean(item.label), let value = item.value else { return nil }
                return VisualPoint(label: label, value: value)
            }
            guard points.count >= 2 else { return nil }
            return .trend(title: clean(payload.title) ?? "", note: clean(payload.note),
                          points: Array(points.prefix(24)))
        case "donut", "pie", "share":
            guard let items = normalized(payload.items, order: .desc) else { return nil }
            return .donut(title: clean(payload.title) ?? "", items: items)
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

    private static func isOther(_ label: String) -> Bool {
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
            case .ranked(let title, let total, let items, let footer, let order):
                RankedBarsView(title: title, total: total, items: items, footer: footer, order: order)
            case .trend(let title, let note, let points):
                TrendView(title: title, note: note, points: points)
            case .donut(let title, let items):
                DonutView(title: title, items: items)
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
    static let title = Font.sf(12.5, weight: .semibold)
    static let axis = Font.sf(Tokens.TypeSize.caption)
    static let value = Font.sf(12.5, weight: .medium).monospacedDigit()
    static let valueStrong = Font.sf(12.5, weight: .semibold).monospacedDigit()
    static let row = Font.sf(12.5)
    static let rowStrong = Font.sf(12.5, weight: .medium)
    static let bodyPadding: CGFloat = 12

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

    static func rowHoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035)
    }

    static func gridline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.36, green: 0.62, blue: 1.00)
            : Color(red: 0.14, green: 0.46, blue: 0.96)
    }

    static func accentGradient(_ scheme: ColorScheme) -> LinearGradient {
        let start = scheme == .dark
            ? Color(red: 0.30, green: 0.56, blue: 0.98)
            : Color(red: 0.22, green: 0.52, blue: 0.99)
        let end = scheme == .dark
            ? Color(red: 0.44, green: 0.69, blue: 1.00)
            : Color(red: 0.10, green: 0.42, blue: 0.94)
        return LinearGradient(colors: [start, end], startPoint: .leading, endPoint: .trailing)
    }

    static func secondaryBar(_ scheme: ColorScheme, hovered: Bool) -> Color {
        if hovered {
            return accent(scheme).opacity(scheme == .dark ? 0.85 : 0.78)
        }
        return scheme == .dark
            ? Color(red: 0.36, green: 0.62, blue: 1.00).opacity(0.42)
            : Color(red: 0.14, green: 0.46, blue: 0.96).opacity(0.36)
    }

    static func otherBar(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)
    }

    static func categoricalPalette(_ scheme: ColorScheme) -> [Color] {
        if scheme == .dark {
            return [
                Color(red: 0.38, green: 0.64, blue: 1.00), // blue
                Color(red: 0.30, green: 0.79, blue: 0.76), // teal
                Color(red: 0.62, green: 0.55, blue: 1.00), // indigo
                Color(red: 0.98, green: 0.69, blue: 0.32), // amber
                Color(red: 0.96, green: 0.49, blue: 0.56), // coral
                Color.white.opacity(0.28),               // slate
            ]
        } else {
            return [
                Color(red: 0.14, green: 0.46, blue: 0.96), // blue
                Color(red: 0.10, green: 0.64, blue: 0.62), // teal
                Color(red: 0.46, green: 0.38, blue: 0.90), // indigo
                Color(red: 0.90, green: 0.54, blue: 0.12), // amber
                Color(red: 0.88, green: 0.34, blue: 0.44), // coral
                Color.black.opacity(0.22),               // slate
            ]
        }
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

    static func shortNumber(_ value: Double) -> String {
        let absVal = abs(value)
        if absVal >= 1_000_000 {
            return String(format: "%.1fM", value / 1_000_000)
        }
        if absVal >= 1000 {
            let k = value / 1000
            return k.rounded() == k ? "\(Int(k))k" : String(format: "%.1fk", k)
        }
        return value.rounded() == value ? "\(Int(value))" : String(format: "%.1f", value)
    }
}

/// The card's header row: title left, an optional summary or live hover readout
/// right, and a subtle hairline underneath.
private struct VizHeader: View {
    let title: String
    var trailing: String? = nil
    var trailingTint: Color? = nil
    var trailingPill: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(Viz.title)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let trailing, !trailing.isEmpty {
                    if trailingPill {
                        Text(trailing)
                            .font(.sf(Tokens.TypeSize.meta, weight: .medium).monospacedDigit())
                            .foregroundStyle(trailingTint ?? Viz.accent(colorScheme))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill((trailingTint ?? Viz.accent(colorScheme)).opacity(colorScheme == .dark ? 0.16 : 0.10))
                            )
                            .lineLimit(1)
                    } else {
                        Text(trailing)
                            .font(.sf(Tokens.TypeSize.meta, weight: .medium).monospacedDigit())
                            .foregroundStyle(trailingTint ?? Tokens.text3)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.top, 11)
            .padding(.bottom, 9)
            Rectangle()
                .fill(Viz.divider(colorScheme))
                .frame(height: 0.5)
        }
    }
}

private struct RankedBarsView: View {
    let title: String
    let total: String?
    let items: [VisualItem]
    let footer: String?
    var order: VisualOrder = .desc

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredIndex: Int? = nil

    private var maxValue: Double { max(items.map(\.value).max() ?? 1, 0.0001) }

    /// The primary row to emphasize: index 0 when sorted (largest in `.desc`,
    /// lowest/best in `.asc`), or the largest non-"other" row in `.keep`.
    private var leaderIndex: Int? {
        if order == .keep {
            return items.enumerated()
                .filter { !Self.isOther($0.element.label) }
                .max(by: { $0.element.value < $1.element.value })?.offset
        }
        return items.indices.first(where: { !Self.isOther(items[$0].label) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !title.isEmpty || total != nil {
                VizHeader(title: title, trailing: total)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let other = Self.isOther(item.label)
                    let isLeader = index == leaderIndex
                    let isHovered = hoveredIndex == index
                    let ratio = min(1, max(0.03, item.value / maxValue))

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(item.label)
                                .font(isLeader ? Viz.rowStrong : Viz.row)
                                .foregroundStyle(other ? Tokens.text3 : Tokens.text1)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 6)
                            Text(item.note ?? format(item.value))
                                .font(isLeader ? Viz.valueStrong : Viz.value)
                                .foregroundStyle(isLeader || isHovered ? Tokens.text1 : Tokens.text2)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        GeometryReader { geo in
                            let barWidth = max(6, geo.size.width * ratio)
                            ZStack(alignment: .leading) {
                                Capsule(style: .continuous)
                                    .fill(Viz.trackFill(colorScheme))
                                if other {
                                    Capsule(style: .continuous)
                                        .fill(Viz.otherBar(colorScheme))
                                        .frame(width: barWidth)
                                } else if isLeader {
                                    Capsule(style: .continuous)
                                        .fill(Viz.accentGradient(colorScheme))
                                        .frame(width: barWidth)
                                } else {
                                    Capsule(style: .continuous)
                                        .fill(Viz.secondaryBar(colorScheme, hovered: isHovered))
                                        .frame(width: barWidth)
                                }
                            }
                        }
                        .frame(height: 7)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isHovered ? Viz.rowHoverFill(colorScheme) : .clear)
                    )
                    .contentShape(Rectangle())
                    .onHover { inside in
                        withAnimation(.easeOut(duration: Tokens.rowFade)) {
                            hoveredIndex = inside ? index : (hoveredIndex == index ? nil : hoveredIndex)
                        }
                    }
                }
            }
            .padding(.horizontal, -6)
            .padding(.vertical, 8)

            if let footer {
                Text(footer)
                    .font(Viz.axis)
                    .foregroundStyle(Tokens.text3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                    .padding(.bottom, Viz.bodyPadding)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private static func isOther(_ label: String) -> Bool {
        ["其他", "其它", "其余", "other", "others", "rest"].contains(label.lowercased())
    }

    private func format(_ value: Double) -> String {
        value.rounded() == value ? "\(Int(value))" : String(format: "%.1f", value)
    }

    private var accessibilitySummary: String {
        let rows = items.map { "\($0.label) \($0.note ?? format($0.value))" }
        return ([title] + rows).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private struct TrendView: View {
    let title: String
    let note: String?
    let points: [VisualPoint]

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredIndex: Int? = nil

    private var yDomain: ClosedRange<Double> {
        let values = points.map(\.value)
        let lo = values.min() ?? 0
        let hi = values.max() ?? 1
        if hi == lo {
            let pad = max(abs(hi) * 0.15, 1)
            return max(0, lo - pad)...(hi + pad)
        }
        let span = hi - lo
        // If values sit well above zero with tight variation (e.g. prices or
        // stock-like series), zoom into the band instead of flattening the curve.
        if lo > 0 && (span / hi) < 0.45 {
            let pad = span * 0.18
            return max(0, lo - pad)...(hi + pad)
        }
        let lower = lo < 0 ? lo - span * 0.12 : 0
        return lower...(hi + span * 0.12)
    }

    private var activeTrailing: String? {
        if let idx = hoveredIndex, points.indices.contains(idx) {
            let pt = points[idx]
            return "\(pt.label) · \(Viz.shortNumber(pt.value))"
        }
        return note
    }

    private var xTicks: [Int] {
        guard points.count >= 2 else { return Array(points.indices) }
        if points.count >= 5 {
            return [0, points.count / 2, points.count - 1]
        }
        return [0, points.count - 1]
    }

    var body: some View {
        let accent = Viz.accent(colorScheme)
        let activeIdx = hoveredIndex ?? (points.count - 1)

        VStack(alignment: .leading, spacing: 0) {
            if !title.isEmpty || activeTrailing != nil {
                VizHeader(
                    title: title,
                    trailing: activeTrailing,
                    trailingTint: accent,
                    trailingPill: hoveredIndex != nil || note != nil
                )
            }

            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    AreaMark(
                        x: .value("Index", index),
                        yStart: .value("Base", yDomain.lowerBound),
                        yEnd: .value("Value", point.value)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [
                                accent.opacity(colorScheme == .dark ? 0.28 : 0.20),
                                accent.opacity(0.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    LineMark(
                        x: .value("Index", index),
                        y: .value("Value", point.value)
                    )
                    .interpolationMethod(.catmullRom)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .foregroundStyle(accent)
                }

                if let idx = hoveredIndex, points.indices.contains(idx) {
                    RuleMark(x: .value("Hovered", idx))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .foregroundStyle(Viz.divider(colorScheme).opacity(2.2))
                }

                if points.indices.contains(activeIdx) {
                    let active = points[activeIdx]
                    PointMark(
                        x: .value("Active", activeIdx),
                        y: .value("Value", active.value)
                    )
                    .symbolSize(hoveredIndex != nil ? 46 : 30)
                    .foregroundStyle(accent)
                    .annotation(position: .overlay) {
                        Circle()
                            .strokeBorder(colorScheme == .dark ? Color.black.opacity(0.6) : Color.white, lineWidth: 1.5)
                            .frame(width: hoveredIndex != nil ? 9 : 7, height: hoveredIndex != nil ? 9 : 7)
                    }
                }
            }
            .chartYScale(domain: yDomain)
            .chartXScale(domain: 0...max(points.count - 1, 1))
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: xTicks) { value in
                    AxisValueLabel {
                        if let idx = value.as(Int.self), points.indices.contains(idx) {
                            Text(points[idx].label)
                                .font(Viz.axis)
                                .foregroundStyle(Tokens.text3)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(Viz.gridline(colorScheme))
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(Viz.shortNumber(v))
                                .font(Viz.axis.monospacedDigit())
                                .foregroundStyle(Tokens.text3)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let plotFrame = proxy.plotFrame else { return }
                                let origin = geo[plotFrame].origin
                                let x = location.x - origin.x
                                if let raw: Double = proxy.value(atX: x) {
                                    let clamped = min(max(Int(raw.rounded()), 0), points.count - 1)
                                    if hoveredIndex != clamped {
                                        hoveredIndex = clamped
                                    }
                                }
                            case .ended:
                                hoveredIndex = nil
                            }
                        }
                }
            }
            .frame(height: 118)
            .padding(.top, Viz.bodyPadding)
            .padding(.bottom, 10)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        let rows = points.map { "\($0.label) \(Viz.shortNumber($0.value))" }
        return ([title] + rows).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private struct DonutView: View {
    let title: String
    let items: [VisualItem]

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredIndex: Int? = nil

    /// Six slices and a legend is the most the panel draws without shrinking
    /// either; the rest folds into one bucket.
    private var slices: [VisualItem] {
        guard items.count > 6 else { return items }
        let head = Array(items.prefix(5))
        let rest = items.dropFirst(5).reduce(0) { $0 + $1.value }
        return head + [VisualItem(label: "其他", value: rest, note: nil)]
    }

    private var total: Double { slices.reduce(0) { $0 + $1.value } }

    private var activeIndex: Int {
        if let hoveredIndex, slices.indices.contains(hoveredIndex) { return hoveredIndex }
        return 0
    }

    private func sliceColor(at index: Int, label: String) -> Color {
        let palette = Viz.categoricalPalette(colorScheme)
        if ["其他", "其它", "其余", "other", "others", "rest"].contains(label.lowercased()) {
            return palette.last ?? Viz.otherBar(colorScheme)
        }
        return palette[index % max(palette.count - 1, 1)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !title.isEmpty {
                VizHeader(title: title)
            }
            HStack(alignment: .center, spacing: 16) {
                ZStack {
                    Chart(Array(slices.enumerated()), id: \.offset) { index, slice in
                        let dimmed = hoveredIndex != nil && hoveredIndex != index
                        SectorMark(
                            angle: .value("Value", slice.value),
                            innerRadius: .ratio(0.64),
                            angularInset: 2
                        )
                        .cornerRadius(3.5)
                        .foregroundStyle(sliceColor(at: index, label: slice.label).opacity(dimmed ? 0.30 : 1.0))
                    }
                    .chartLegend(.hidden)
                    .frame(width: 92, height: 92)

                    if slices.indices.contains(activeIndex) {
                        let active = slices[activeIndex]
                        VStack(spacing: 1) {
                            Text(percent(active.value))
                                .font(.sf(14, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Tokens.text1)
                            Text(active.label)
                                .font(.sf(9.5, weight: .medium))
                                .foregroundStyle(Tokens.text3)
                                .lineLimit(1)
                                .frame(maxWidth: 52)
                        }
                        .allowsHitTesting(false)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(slices.enumerated()), id: \.offset) { index, slice in
                        let isHovered = hoveredIndex == index
                        HStack(spacing: 7) {
                            Circle()
                                .fill(sliceColor(at: index, label: slice.label))
                                .frame(width: 7, height: 7)
                            Text(slice.label)
                                .font(isHovered ? Viz.rowStrong : Viz.row)
                                .foregroundStyle(Tokens.text1)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 6)
                            if let note = slice.note, !note.isEmpty {
                                Text(note)
                                    .font(.sf(Tokens.TypeSize.meta).monospacedDigit())
                                    .foregroundStyle(Tokens.text3)
                                    .lineLimit(1)
                            }
                            Text(percent(slice.value))
                                .font(isHovered ? Viz.valueStrong : Viz.value)
                                .foregroundStyle(isHovered ? Tokens.text1 : Tokens.text2)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isHovered ? Viz.rowHoverFill(colorScheme) : .clear)
                        )
                        .contentShape(Rectangle())
                        .onHover { inside in
                            withAnimation(.easeOut(duration: Tokens.rowFade)) {
                                hoveredIndex = inside ? index : (hoveredIndex == index ? nil : hoveredIndex)
                            }
                        }
                    }
                }
                .padding(.trailing, -6)
            }
            .padding(.vertical, Viz.bodyPadding)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private func percent(_ value: Double) -> String {
        guard total > 0 else { return "0%" }
        return "\(Int((value / total * 100).rounded()))%"
    }

    private var accessibilitySummary: String {
        let rows = slices.map { "\($0.label) \(percent($0.value))" }
        return ([title] + rows).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private struct StatView: View {
    let label: String
    let value: String
    let delta: String?
    let note: String?
    @Environment(\.colorScheme) private var colorScheme

    private var deltaTint: Color {
        guard let delta else { return Viz.accent(colorScheme) }
        let trimmed = delta.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("+") || trimmed.hasPrefix("↑") {
            return Viz.positive(colorScheme)
        }
        if trimmed.hasPrefix("-") || trimmed.hasPrefix("−") || trimmed.hasPrefix("↓") {
            return Viz.negative(colorScheme)
        }
        return Viz.accent(colorScheme)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if !label.isEmpty {
                    Text(label)
                        .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                }
                Text(value)
                    .font(.sf(Tokens.TypeSize.figure, weight: .semibold))
                    .foregroundStyle(Tokens.text1)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if delta != nil || note != nil {
                VStack(alignment: .trailing, spacing: 4) {
                    if let delta {
                        Text(delta)
                            .font(.sf(Tokens.TypeSize.meta, weight: .semibold).monospacedDigit())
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
                        .font(.sf(13, weight: .semibold))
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
                            .font(.sf(11, weight: .medium))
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
                .frame(width: 96, height: 9)
                .padding(.top, 13)
                .padding(.bottom, 11)
            Rectangle()
                .fill(Viz.divider(colorScheme))
                .frame(height: 0.5)
            VStack(alignment: .leading, spacing: 12) {
                ForEach([0.85, 0.62, 0.44], id: \.self) { ratio in
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Viz.trackFill(colorScheme))
                            .frame(width: 72, height: 8)
                        GeometryReader { geo in
                            Capsule(style: .continuous)
                                .fill(Viz.trackFill(colorScheme))
                                .frame(width: geo.size.width * ratio)
                        }
                        .frame(height: 7)
                    }
                }
            }
            .padding(.vertical, 12)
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
                    .font(.sf(Tokens.TypeSize.form, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Text(L(granted ? "connector.messages.summary" : "connector.messages.needsAccess"))
                    .font(.sf(Tokens.TypeSize.meta))
                    .foregroundStyle(palette.muted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if granted {
                HStack(spacing: 4) {
                    Image(icon: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("Connected")
                        .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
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
                        .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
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
                                .font(.sf(Tokens.TypeSize.form, weight: .semibold))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                            if connector.composio {
                                Text("Third-party")
                                    .font(.sf(Tokens.TypeSize.caption, weight: .medium))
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
                .font(.sf(Tokens.TypeSize.meta))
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
                    .font(.sf(Tokens.TypeSize.meta))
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
                            .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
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
                    .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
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
                    .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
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
                    .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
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
                .font(.sf(Tokens.TypeSize.meta))
                .foregroundStyle(palette.muted)
                .lineLimit(2)
        case .qrCode:
            Text(L("connector.mijia.scan"))
                .font(.sf(Tokens.TypeSize.meta))
                .foregroundStyle(palette.muted)
                .lineLimit(2)
        case .credentials:
            Text(L(connector.id == "homeassistant" ? "connector.ha.signIn" : "connector.midea.signIn"))
                .font(.sf(Tokens.TypeSize.meta))
                .foregroundStyle(palette.muted)
                .lineLimit(2)
        case .waiting:
            Text(L(connector.qrLogin || connector.credentialsLogin ? "telegram.checking" : "connector.waiting"))
                .font(.sf(Tokens.TypeSize.meta))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
        case .failed(let message):
            Text(message)
                .font(.sf(Tokens.TypeSize.meta))
                .foregroundStyle(palette.ink)
                .lineLimit(2)
        case .idle:
            let text = (reason?.isEmpty == false ? reason : nil) ?? connector.summary
            if !text.isEmpty {
                Text(text)
                    .font(.sf(Tokens.TypeSize.meta))
                    .foregroundStyle(palette.muted)
                    .lineLimit(2)
            }
        }
    }
}
