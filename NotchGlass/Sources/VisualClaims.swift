import Foundation

/// Checks the sentence the model puts over a chart (`headline`) against the
/// chart's own numbers. The headline is the largest text on the card, so a wrong
/// "55%" there is worse than none: a claim that the data does not bear out is
/// dropped and the card shows its plain title.
///
/// What is checked: every number in the sentence, and words that rank an item
/// ("最多", "second cheapest"). What cannot be checked ("nearly half") passes.
enum VisualClaims {
    struct Row {
        var label: String
        var value: Double
        /// The earlier value, in a before/after chart.
        var before: Double? = nil
    }

    /// - Parameters:
    ///   - texts: the block's other strings (title, notes, total). A number that
    ///     is already printed there needs no derivation.
    ///   - ordered: rows are points in time, so first-to-last is a change.
    static func holds(_ headline: String, rows: [Row], highlight: String?, texts: [String], ordered: Bool) -> Bool {
        guard !rows.isEmpty else { return false }
        let lowered = headline.lowercased()
        let named = rows.indices.filter { mentions(lowered, rows[$0].label.lowercased()) }
        var subjects = named
        if let highlight, let i = rows.firstIndex(where: { $0.label == highlight }), !subjects.contains(i) {
            subjects.append(i)
        }
        guard ranksHold(lowered, rows: rows, fallback: named.min(by: {
            position(lowered, rows[$0].label) < position(lowered, rows[$1].label)
        }) ?? subjects.first) else { return false }

        // Names are not claims: "GPT-5" and "12 周" come out before the numbers are read.
        var stripped = headline
        for label in rows.map(\.label).sorted(by: { $0.count > $1.count }) where !label.isEmpty {
            stripped = stripped.replacingOccurrences(of: label, with: " ", options: .caseInsensitive)
        }
        let printed = Set((texts + rows.map(\.label)).flatMap { numbers(in: $0).map(\.value) })
        let (plain, percents) = derived(rows, subjects: subjects, ordered: ordered)
        return numbers(in: stripped).allSatisfy { n in
            if printed.contains(n.value) { return true }
            let pool = n.isPercent ? percents + rows.flatMap { [$0.value, $0.before].compactMap { $0 } } : plain
            return pool.contains { abs(abs($0) - n.value) <= n.tolerance }
        }
    }

    // MARK: Numbers

    struct Number: Equatable {
        var value: Double
        /// Half of the last printed digit, so "55%" stands for 54.5 to 55.5.
        var tolerance: Double
        var isPercent: Bool
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"(\d+(?:,\d{3})+|\d+)(\.\d+)?\s*(万|亿|%|％|百分点|[kKmMbB](?![A-Za-z]))?"#)

    static func numbers(in text: String) -> [Number] {
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            func group(_ i: Int) -> String { m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
            let digits = group(1).replacingOccurrences(of: ",", with: "") + group(2)
            guard let raw = Double(digits) else { return nil }
            let suffix = group(3)
            let scale: Double
            switch suffix {
            case "万": scale = 1e4
            case "亿": scale = 1e8
            case "k", "K": scale = 1e3
            case "m", "M": scale = 1e6
            case "b", "B": scale = 1e9
            default: scale = 1
            }
            let decimals = max(0, group(2).count - 1)
            return Number(value: raw * scale, tolerance: 0.501 * pow(10, -Double(decimals)) * scale,
                          isPercent: suffix == "%" || suffix == "％")
        }
    }

    /// What the rows can be said to show: the values, their sum, mean and count,
    /// and the differences, ratios and percentages that involve a row the
    /// sentence is about. Pairs it does not name are left out: with every pair
    /// allowed, almost any percentage would match something.
    private static func derived(_ rows: [Row], subjects: [Int], ordered: Bool) -> (plain: [Double], percents: [Double]) {
        let values = rows.map(\.value)
        let sum = values.reduce(0, +)
        var plain = values + rows.compactMap(\.before) + [sum, sum / Double(values.count), Double(values.count)]
        var percents: [Double] = []
        func compare(_ a: Double, _ b: Double) {
            plain.append(a - b)
            if b != 0 { plain.append(a / b); percents.append((a / b - 1) * 100); percents.append(a / b * 100) }
            if a != 0 { plain.append(b / a); percents.append((b / a - 1) * 100); percents.append(b / a * 100) }
        }
        if rows.contains(where: { $0.before != nil }) {
            for row in rows { if let before = row.before { compare(row.value, before) } }
            return (plain, percents)
        }
        if sum > 0 { percents += values.map { $0 / sum * 100 } }
        let mean = sum / Double(values.count)
        for i in subjects {
            for j in values.indices where j != i { compare(values[i], values[j]) }
            compare(values[i], mean)
        }
        if let lo = values.min(), let hi = values.max() { compare(hi, lo) }
        if ordered, let first = values.first, let last = values.last { compare(last, first) }
        return (plain, percents)
    }

    // MARK: Ranks

    private static let high = ["最多", "最高", "最大", "最长", "最贵", "最重", "most ", "highest", "largest", "biggest",
                               "longest", "most expensive"]
    private static let low = ["最少", "最低", "最小", "最短", "最便宜", "最轻", "least", "lowest", "smallest",
                              "shortest", "cheapest", "fewest"]
    private static let ordinals: [(String, Int)] = [("第二", 2), ("第三", 3), ("第四", 4), ("second", 2), ("third", 3)]

    private static let changes = ["降", "涨", "增", "减", "变化", "drop", "fell", "gain", "improve", "increase",
                                  "decrease", "change"]

    /// Each ranking word is held against the row nearest to it in its own
    /// clause: "Notchi Cloud 比最便宜的 Hetzner 贵" ranks Hetzner. A clause that
    /// names no row ("…，降幅最大") is about the sentence's first one.
    private static func ranksHold(_ text: String, rows: [Row], fallback: Int?) -> Bool {
        text.split(whereSeparator: { "，,。；;".contains($0) }).allSatisfy { part in
            let clause = String(part)
            let words = high.map { ($0, true) } + low.map { ($0, false) }
            let superlative = words.first { clause.contains($0.0) }
            let ordinal = ordinals.first { clause.contains($0.0) }
            guard let word = superlative?.0 ?? ordinal?.0 else { return true }
            let at = clause.range(of: word).map { clause.distance(from: clause.startIndex, to: $0.lowerBound) } ?? 0
            let modifies = clause.contains(word + "的")
            let nearest = rows.indices
                .filter { mentions(clause, rows[$0].label.lowercased()) && (!modifies || position(clause, rows[$0].label) > at) }
                .min { distance(clause, rows[$0].label, at) < distance(clause, rows[$1].label, at) }
            guard let subject = nearest ?? fallback else { return false }

            var scales = [rows.map(\.value)]
            if rows.allSatisfy({ $0.before != nil }), changes.contains(where: clause.contains) {
                // "降幅最大" is about the change, in amount or in percent.
                scales = [rows.map { abs($0.value - $0.before!) },
                          rows.map { $0.before! == 0 ? 0 : abs($0.value / $0.before! - 1) }]
            }
            return scales.contains { keys in
                let top = keys.filter { $0 > keys[subject] }.count + 1
                let bottom = keys.filter { $0 < keys[subject] }.count + 1
                if let ordinal { return top == ordinal.1 || bottom == ordinal.1 }
                return superlative?.1 == true ? top == 1 : bottom == 1
            }
        }
    }

    private static func distance(_ text: String, _ label: String, _ at: Int) -> Int {
        let start = position(text, label)
        return start < at ? max(0, at - start - label.count) : start - at
    }

    private static func mentions(_ text: String, _ label: String) -> Bool { position(text, label) != .max }

    /// Where `label` stands in `text`, `.max` when it does not. A Latin label
    /// has to be a word of its own: "A" is not in "largest".
    private static func position(_ text: String, _ label: String) -> Int {
        let wanted = label.lowercased()
        guard !wanted.isEmpty else { return .max }
        func latin(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
        var from = text.startIndex
        while let r = text.range(of: wanted, range: from..<text.endIndex) {
            let joinedBefore = r.lowerBound > text.startIndex && latin(wanted.first!)
                && latin(text[text.index(before: r.lowerBound)])
            let joinedAfter = r.upperBound < text.endIndex && latin(wanted.last!) && latin(text[r.upperBound])
            if !joinedBefore, !joinedAfter { return text.distance(from: text.startIndex, to: r.lowerBound) }
            from = text.index(after: r.lowerBound)
        }
        return .max
    }
}
