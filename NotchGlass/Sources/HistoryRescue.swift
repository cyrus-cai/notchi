import Foundation

/// What the archive does with a file it cannot read: the original is kept
/// under a new name before anything is written in its place, and the rows that
/// can be read are read. On 2026-12-26 a review found that an unreadable index
/// counted as "no history", and the launch sweep then deleted every
/// conversation file.
enum HistoryRescue {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notch/Unreadable", isDirectory: true)
    }

    /// An index every conversation came back from is kept under this name and
    /// brings up no notice.
    static let restoredPrefix = "restored-"

    /// Whether something in the archive could not be read, so its original is
    /// all there is of it.
    static var hasLosses: Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .contains { $0.hasSuffix(".json") && !$0.hasPrefix(restoredPrefix) }
    }

    private static let lock = NSLock()
    /// Files that could not be copied (no permission to read, a bad disk
    /// block), renamed before the next write in their place (`makeWay`).
    nonisolated(unsafe) private static var unkept = Set<String>()

    /// Copies `url` into the folder. The same contents are kept once.
    static func keep(_ url: URL, prefix: String = "") {
        lock.lock(); defer { lock.unlock() }
        if copy(url, prefix: prefix) {
            unkept.remove(url.path)
        } else if FileManager.default.fileExists(atPath: url.path) {
            unkept.insert(url.path)
        }
    }

    private static func name(_ url: URL, prefix: String) -> String {
        let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let stamp = Int((changed ?? Date()).timeIntervalSince1970 * 1000)
        return "\(prefix)\(url.deletingPathExtension().lastPathComponent)-\(stamp).json"
    }

    private static func copy(_ url: URL, prefix: String) -> Bool {
        let kept = folder.appendingPathComponent(name(url, prefix: prefix))
        if FileManager.default.fileExists(atPath: kept.path) { return true }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: url) else { return false }
        return (try? data.write(to: kept, options: .atomic)) != nil
    }

    /// Before a write to `url`. False when an unreadable original is still
    /// there and cannot be moved: the write must not happen.
    static func makeWay(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard unkept.contains(url.path) else { return true }
        if FileManager.default.fileExists(atPath: url.path), !copy(url, prefix: "") {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard (try? FileManager.default.moveItem(
                at: url, to: folder.appendingPathComponent(name(url, prefix: "")))) != nil else { return false }
        }
        unkept.remove(url.path)
        return true
    }

    /// Whether a kept original names this file (a picture of a message that
    /// could not be read).
    static func keptText() -> String {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { try? Data(contentsOf: $0) }
            .map { String(decoding: $0, as: UTF8.self) }.joined()
    }

    struct Rows {
        /// The array's elements in order.
        var elements: [Data] = []
        /// The array starts and ends as it should.
        var whole = false
    }

    /// The objects of a JSON array, cut out by their braces, so a damaged one
    /// or a file that ends early costs only itself.
    static func rows(in data: Data) -> Rows {
        var out = Rows()
        let bytes = [UInt8](data)
        guard let open = bytes.firstIndex(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }),
              bytes[open] == UInt8(ascii: "[") else { return out }
        var depth = 0, start: Int?, quoted = false, escaped = false
        for i in bytes.indices[(open + 1)...] {
            let byte = bytes[i]
            if quoted {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { quoted = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): quoted = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                if depth == 0 { start = i }
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 {
                    out.whole = byte == UInt8(ascii: "]")
                    return out
                }
                depth -= 1
                if depth == 0, let from = start { out.elements.append(Data(bytes[from...i])); start = nil }
            default: break
            }
        }
        return out
    }

    /// An object that does not decode, decoded without the fields that stop
    /// it. Nil when a field in `required` is one of them.
    static func mend<T: Decodable>(_ row: Data, as type: T.Type, required: Set<String>,
                                   defaults: [String: Any] = [:]) -> T? {
        guard let all = (try? JSONSerialization.jsonObject(with: row)) as? [String: Any] else { return nil }
        func decode(_ fields: [String: Any]) -> T? {
            guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }
        var fields = defaults.merging(all.filter { required.contains($0.key) }) { _, saved in saved }
        if decode(fields) == nil {
            for (key, value) in defaults where decode(fields) == nil { fields[key] = value }
        }
        guard var best = decode(fields) else { return nil }
        for key in all.keys.sorted() where !required.contains(key) {
            fields[key] = all[key]
            if let more = decode(fields) { best = more } else { fields[key] = nil }
        }
        return best
    }

    /// The id a damaged row still shows.
    static func id(in row: Data) -> UUID? {
        let text = String(decoding: row, as: UTF8.self)
        guard let found = text.range(of: "\"id\"\\s*:\\s*\"[0-9A-Fa-f-]{36}\"", options: .regularExpression)
        else { return nil }
        return UUID(uuidString: String(text[found].dropLast().suffix(36)))
    }
}
