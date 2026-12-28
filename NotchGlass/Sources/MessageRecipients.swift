import Foundation

/// The numbers and addresses the user has agreed to message from the Messages
/// app. The first message to one is confirmed; the next ones are sent.
///
/// Local only, in Application Support/Notchi/message-recipients.json, readable
/// by the user alone. It holds the numbers, no names and no text.
final class MessageRecipients: @unchecked Sendable {
    static let shared = MessageRecipients()

    private let lock = NSLock()
    private var approved: Set<String>?

    private static var file: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return dir.appendingPathComponent("Notchi/message-recipients.json")
    }

    /// One spelling per number or address; nil when it is neither.
    static func key(_ handle: String) -> String? {
        let text = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("@") {
            let parts = text.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                  !text.contains(where: \.isWhitespace) else { return nil }
            return text.lowercased()
        }
        guard text.allSatisfy({ ("0"..."9").contains($0) || "+-(). \u{a0}".contains($0) }) else { return nil }
        let digits = text.filter { ("0"..."9").contains($0) }
        guard digits.count >= 3 else { return nil }
        if text.hasPrefix("+") { return "+" + digits }
        return digits.hasPrefix("00") ? "+" + digits.dropFirst(2) : digits
    }

    func isApproved(_ handle: String) -> Bool {
        guard let key = Self.key(handle) else { return false }
        lock.lock(); defer { lock.unlock() }
        return loadLocked().contains(key)
    }

    func approve(_ handle: String) {
        guard let key = Self.key(handle) else { return }
        lock.lock(); defer { lock.unlock() }
        let all = loadLocked().union([key])
        approved = all
        if let file = Self.file, let data = try? JSONEncoder().encode(all.sorted()) {
            _ = PrivateFile.write(data, to: file)
        }
    }

    private func loadLocked() -> Set<String> {
        if let approved { return approved }
        let saved = Self.file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        approved = Set(saved)
        return Set(saved)
    }

    /// Whether a shell command that sends through Messages has to be confirmed
    /// first: its recipient is new, or not to be read off the script.
    func mustAsk(_ command: String) -> Bool {
        guard case .message(let to, _)? = ShellRisk.scriptAction(command) else { return false }
        return to.map { !isApproved($0) } ?? true
    }

    #if DEBUG
    /// `FeatureSelfCheck`: as after a restart.
    func checkForget() { lock.lock(); approved = nil; lock.unlock() }
    #endif
}

/// Whether a name leaves open who is meant: several contacts carry it, or the
/// one that does has several numbers. Asks the Contacts app, the way the model
/// looks a number up; without access to it the answer is no.
enum MessageContacts {
    private static let script = """
    on run argv
        set theName to item 1 of argv
        set out to ""
        with timeout of 8 seconds
            tell application "Contacts"
                repeat with p in (people whose name contains theName)
                    set out to out & "P" & linefeed
                    repeat with x in phones of p
                        set out to out & "T" & (value of x) & linefeed
                    end repeat
                    repeat with x in emails of p
                        set out to out & "E" & (value of x) & linefeed
                    end repeat
                end repeat
            end tell
        end timeout
        return out
    end run
    """

    static func isAmbiguous(name: String, handle: String) async -> Bool {
        guard let out = await SendMessageTool.script(script, [name]).output else { return false }
        return isAmbiguous(listing: out, handle: handle)
    }

    static func isAmbiguous(listing: String, handle: String) -> Bool {
        let lines = listing.split(whereSeparator: \.isNewline)
        guard lines.filter({ $0 == "P" }).count < 2 else { return true }
        let kind = handle.contains("@") ? "E" : "T"
        // The same number with and without its country code counts once.
        let values = Set(lines.filter { $0.hasPrefix(kind) }.map { line -> String in
            let value = String(line.dropFirst())
            return kind == "E" ? value.lowercased() : String(value.filter(\.isNumber).suffix(9))
        })
        return values.count > 1
    }
}
