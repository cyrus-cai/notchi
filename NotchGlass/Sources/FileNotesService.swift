import AppKit
import Foundation

/// Where a note-classified line lands: Apple Notes (the original AppleScript
/// pipeline in `NotesService`) or a folder of plain Markdown files the user
/// owns. Persisted in `UserDefaults`, edited in Settings → General; consulted
/// at each write, so flipping it never touches notes already filed — old
/// Recent rows keep their original deep links and still open where they went.
enum NoteDestination: String, CaseIterable, Identifiable {
    /// The classic behavior: notes go into Apple Notes via AppleScript. The
    /// default — zero-setup, synced by iCloud, familiar to existing users.
    case appleNotes
    /// Notes append to per-day Markdown files in a user-chosen folder — plain
    /// text the user can grep, sync (point it at iCloud Drive / an Obsidian
    /// vault), and feed to anything, with no Automation prompt at all.
    case markdownFolder

    var id: String { rawValue }

    var label: String {
        switch self {
        case .appleNotes:     return L("noteDest.appleNotes")
        case .markdownFolder: return L("noteDest.folder")
        }
    }

    private static let key = "noteDestination"
    static var current: NoteDestination {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(NoteDestination.init) ?? .appleNotes
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Why a Markdown note write failed — a folder problem points the user at the
/// Settings picker; anything else carries the filesystem's own message.
enum FileNotesError: LocalizedError {
    /// The notes folder couldn't be created/reached (deleted volume, permission).
    case folderUnavailable
    /// The append itself failed, carrying the underlying message for display.
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .folderUnavailable:    return L("notes.file.error.folder")
        case .writeFailed(let msg): return msg
        }
    }
}

/// Writes typed lines into per-day Markdown files — the local-folder sibling of
/// `NotesService`, wearing the same async API shape so `NotchModel`'s write
/// paths branch on `NoteDestination` and nothing else changes.
///
/// **Layout: one file per day, entries appended.** A jot-per-file would just
/// move "scattered" from Notes into Finder; a day file keeps the stream of
/// quick captures readable as a page (the Obsidian daily-note convention) and
/// trivially feedable to a summarizer:
///
/// ```
/// 2026-07-11.md
///   # 2026-07-11
///
///   ## 14:32
///   buy milk
///
///   ## 15:07
///   that idea about …
/// ```
///
/// Unlike the AppleScript path there's no TCC prompt, no deadlock choreography,
/// no HTML escaping — the text lands verbatim as Markdown (which also means an
/// AI answer saved here keeps its real formatting instead of literal `**`
/// rendered by Notes). Writes still run on a serial background queue: file I/O
/// off the main thread, and serial so two rapid jots can't interleave appends.
enum FileNotesService {
    /// Serial = appends never race each other; the file grows one entry at a time.
    private static let queue = DispatchQueue(label: "com.notchglass.notes-file")

    private static let folderKey = "markdownNotesFolder"

    /// The folder that receives the day files. Defaults to ~/Documents/Notch Notes
    /// until the user picks their own (Settings → General); created on demand at
    /// each write, so deleting it never breaks the pipeline — it just comes back.
    static var folderPath: String {
        get {
            if let stored = UserDefaults.standard.string(forKey: folderKey),
               !stored.isEmpty {
                return stored
            }
            return (NSHomeDirectory() as NSString)
                .appendingPathComponent("Documents/Notch Notes")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: folderKey)
        }
    }

    /// The folder as shown in Settings — home-relative, so the row stays short.
    static var folderDisplayPath: String {
        (folderPath as NSString).abbreviatingWithTildeInPath
    }

    /// Append `text` to today's Markdown file, off the main thread, then call
    /// `completion` back **on the main thread** — the same contract as
    /// `NotesService.writeNote`, so call sites swap in without reshaping.
    ///
    /// On success the value is the day file's absolute path — stored on the
    /// history row as its deep link, so "open in app" can reveal the exact file
    /// (distinguished from Apple Notes links by not starting with `x-coredata://`).
    /// Empty input is a no-op success with no path (nothing was written).
    static func writeNote(_ text: String, completion: @escaping @MainActor (Result<String?, FileNotesError>) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Task { @MainActor in completion(.success(nil)) }
            return
        }
        // Read the folder on the caller's thread — UserDefaults is cheap and this
        // pins the write to the folder chosen at submit time, not at I/O time.
        let folder = folderPath
        queue.async {
            let result = appendOnQueue(trimmed, folder: folder)
            Task { @MainActor in completion(result) }
        }
    }

    /// Copies `pictures` into the notes folder, named after the time they came.
    /// Returns the names of those copied.
    static func keepPictures(_ pictures: [URL]) async -> [String] {
        let folder = folderPath
        return await withCheckedContinuation { cont in
            queue.async {
                let fm = FileManager.default
                let dir = URL(fileURLWithPath: folder, isDirectory: true)
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let now = Date()
                let stamp = dayStamp(now) + "-" + timeStamp(now).replacingOccurrences(of: ":", with: "")
                var names: [String] = []
                var number = 1
                for picture in pictures {
                    let ext = picture.pathExtension.isEmpty ? "jpg" : picture.pathExtension.lowercased()
                    while fm.fileExists(atPath: dir.appendingPathComponent("\(stamp)-\(number).\(ext)").path) { number += 1 }
                    let name = "\(stamp)-\(number).\(ext)"
                    if (try? fm.copyItem(at: picture, to: dir.appendingPathComponent(name))) != nil { names.append(name) }
                }
                cont.resume(returning: names)
            }
        }
    }

    /// Takes back pictures `keepPictures` copied for a note that was not written.
    static func dropPictures(_ names: [String]) {
        let dir = URL(fileURLWithPath: folderPath, isDirectory: true)
        queue.async {
            for name in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    /// Reveal the notes folder in Finder — the no-deep-link fallback for file-mode
    /// captures (mirrors `openApp("com.apple.Notes")` on the Apple Notes side).
    /// Creates the folder first so the jump can't dead-end on a missing target.
    static func revealFolder() {
        let folder = folderPath
        try? FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true))
    }

    /// One `## HH:MM` entry in a day file.
    struct Entry: Sendable {
        let file: URL
        let day: String
        let time: String
        let text: String
    }

    /// Entries whose text contains `query`, newest first, across the last 60
    /// day files.
    static func findEntries(containing query: String) async -> [Entry] {
        let folder = folderPath
        return await withCheckedContinuation { cont in
            queue.async {
                let dir = URL(fileURLWithPath: folder, isDirectory: true)
                let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension.lowercased() == "md" }
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }
                    .prefix(60)
                var found: [Entry] = []
                for file in files {
                    guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
                    let day = file.deletingPathExtension().lastPathComponent
                    for entry in entries(in: content).reversed()
                    where entry.text.localizedCaseInsensitiveContains(query) {
                        found.append(Entry(file: file, day: day, time: entry.time, text: entry.text))
                    }
                }
                cont.resume(returning: found)
            }
        }
    }

    /// Replace an entry's text, or remove the entry (`newText == nil`). A day
    /// file left with no entries is removed.
    static func edit(_ entry: Entry, newText: String?) async -> Result<Void, FileNotesError> {
        await withCheckedContinuation { cont in
            queue.async {
                guard let content = try? String(contentsOf: entry.file, encoding: .utf8) else {
                    return cont.resume(returning: .failure(.writeFailed("Couldn't read \(entry.file.lastPathComponent).")))
                }
                guard let match = entries(in: content).last(where: { $0.time == entry.time && $0.text == entry.text }) else {
                    return cont.resume(returning: .failure(.writeFailed("That note changed since it was found.")))
                }
                var updated = content
                if let newText {
                    updated.replaceSubrange(match.range, with: "\n## \(entry.time)\n\n\(newText)\n")
                } else {
                    updated.removeSubrange(match.range)
                }
                do {
                    if newText == nil, entries(in: updated).isEmpty {
                        try FileManager.default.removeItem(at: entry.file)
                    } else {
                        try updated.write(to: entry.file, atomically: true, encoding: .utf8)
                    }
                    cont.resume(returning: .success(()))
                } catch {
                    cont.resume(returning: .failure(.writeFailed(error.localizedDescription)))
                }
            }
        }
    }

    /// The `## HH:MM` entries of a day file (the format `appendOnQueue`
    /// writes), each with its range from the newline before the heading to
    /// the end of its text.
    private static func entries(in content: String) -> [(time: String, text: String, range: Range<String.Index>)] {
        var heads: [Range<String.Index>] = []
        var cursor = content.startIndex
        while let r = content.range(of: "\n## ", range: cursor..<content.endIndex) {
            heads.append(r)
            cursor = r.upperBound
        }
        return heads.enumerated().compactMap { i, head in
            let end = i + 1 < heads.count ? heads[i + 1].lowerBound : content.endIndex
            let block = content[head.upperBound..<end]
            guard let lineEnd = block.firstIndex(of: "\n") else { return nil }
            let time = String(block[..<lineEnd]).trimmingCharacters(in: .whitespaces)
            let text = String(block[lineEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (time, text, head.lowerBound..<end)
        }
    }

    /// Runs on `queue`. Returns the day file's path on success.
    private static func appendOnQueue(_ text: String, folder: String) -> Result<String?, FileNotesError> {
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(.folderUnavailable)
        }

        let now = Date()
        let path = (folder as NSString).appendingPathComponent("\(dayStamp(now)).md")
        // A blank line before each `##` keeps the Markdown valid however the
        // previous entry ended; the trailing newline keeps the file append-clean.
        let entry = "\n## \(timeStamp(now))\n\n\(text)\n"

        if !fm.fileExists(atPath: path) {
            // First jot of the day: lead with the date heading so the file reads
            // as a page on its own (and in any Markdown editor's outline).
            let initial = "# \(dayStamp(now))\n" + entry
            do {
                try initial.write(toFile: path, atomically: true, encoding: .utf8)
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
            return .success(path)
        }

        guard let handle = FileHandle(forWritingAtPath: path) else {
            return .failure(.writeFailed("Couldn't open \(path)."))
        }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(entry.utf8))
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }
        return .success(path)
    }

    // MARK: - Stamps

    /// `2026-07-11` — the filename and the `#` heading. POSIX locale so a device
    /// set to a non-Gregorian calendar can't bend the filenames; **local** time
    /// zone on purpose: "today's file" should match the user's wall clock.
    private static func dayStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// `14:32` — the per-entry `##` heading.
    private static func timeStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}
