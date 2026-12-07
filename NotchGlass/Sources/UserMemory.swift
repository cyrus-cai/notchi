import Foundation

/// What Notchi remembers: a folder of Markdown files the model writes however
/// it likes. There is no fixed format: it picks the file names, what goes in
/// each, and when to rewrite or delete one. The chat model reaches it through
/// `memory_list` / `memory_read` / `memory_write` / `memory_delete`, and a
/// copy worth keeping is filed there too (`NotchModel.senseRemember`).
/// Stored on this Mac only, in Application Support, and listed in Settings
/// where each file can be deleted.
///
/// Every Ask round carries the file list with each file's opening lines in the
/// system prompt (`promptList`); the model reads a whole file when it needs it.
@MainActor
final class UserMemory: ObservableObject {
    static let shared = UserMemory()

    /// One file, as Settings lists it.
    struct Entry: Identifiable, Equatable {
        let id: String          // the file name
        var preview: String     // the first line of body text
        var modified: Date
    }

    @Published private(set) var entries: [Entry] = []
    private var cachedPromptList: String?
    /// The master switch, on for new installs, off for existing ones. Off, nothing reads or writes the
    /// folder, and copies are not judged for memory
    /// (`ClipboardHistory.feedsMemory`); copy history itself has its own switch. Turning it on builds the memory from past
    /// conversations (`NotchModel.scanHistoryForMemories`); turning it off
    /// deletes every file, so the next time it is on it builds again.
    @Published var enabled: Bool = OnboardingService.firstRunDefault(UserMemory.enabledKey, fresh: true, existing: false) {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if !enabled {
                deleteAll()
                historyScanDone = false
            }
        }
    }
    static let enabledKey = "memory.enabled"
    @Published private(set) var scanning = false

    /// The history is read once; a failed read leaves this false so the next
    /// open tries again.
    var historyScanDone: Bool {
        get { UserDefaults.standard.bool(forKey: Self.scanDoneKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.scanDoneKey) }
    }
    private static let scanDoneKey = "memory.historyScanDone"

    /// Per file, and for the opening lines the prompt carries per file.
    static let fileCharLimit = 20_000
    static let fileLimit = 1_000
    private static let headLines = 3
    private static let promptCharLimit = 6_000

    static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchi", isDirectory: true)
        let dir = base.appendingPathComponent("Memory", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        migrateFactList()
        reload()
    }

    /// The old fixed-format memory (`memory.json`, one fact per entry) becomes
    /// one file in the folder, once.
    private func migrateFactList() {
        let old = Self.folder.deletingLastPathComponent().appendingPathComponent("memory.json")
        struct Fact: Decodable { var text: String }
        guard let data = try? Data(contentsOf: old) else { return }
        if let facts = try? JSONDecoder().decode([Fact].self, from: data), !facts.isEmpty {
            let body = "# About the user\n\n" + facts.map { "- \($0.text)" }.joined(separator: "\n") + "\n"
            let url = Self.folder.appendingPathComponent("about-user.md")
            if !FileManager.default.fileExists(atPath: url.path) {
                try? body.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        try? FileManager.default.moveItem(at: old, to: old.appendingPathExtension("migrated"))
    }

    /// Files at the top level and one folder down, newest first.
    private func fileURLs() -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]
        let fm = FileManager.default
        func list(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                         options: [.skipsHiddenFiles])) ?? []
        }
        var files: [URL] = []
        for url in list(Self.folder) {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                files += list(url).filter {
                    (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }
            } else if values?.isRegularFile == true {
                files.append(url)
            }
        }
        return files.sorted { modified($0) > modified($1) }
    }

    /// A file's name as the model and Settings see it: "notes.md", or
    /// "work/notchi.md" one folder down.
    private func relativeName(_ url: URL) -> String {
        let root = Self.folder.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : url.lastPathComponent
    }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func reload() {
        cachedPromptList = nil
        entries = fileURLs().map { url in
            let lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            // Body text over a heading; a heading only when that is all there is.
            let line = lines.first { !$0.hasPrefix("#") } ?? lines.first ?? ""
            let preview = line.trimmingCharacters(in: CharacterSet(charactersIn: "#-* ").union(.whitespaces))
            return Entry(id: relativeName(url), preview: preview, modified: modified(url))
        }
        // By name, so a file being edited in Settings holds its place.
        .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// A model-given file name, kept inside the folder: at most one folder
    /// level ("work/notchi.md"), no leading dots, `.md` added when it has no
    /// extension. Nil when unusable.
    static func safeName(_ raw: String) -> String? {
        var parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/").map { part -> String in
                var p = part.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ":", with: "-")
                while p.hasPrefix(".") { p.removeFirst() }
                return p
            }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.count <= 2, parts.allSatisfy({ $0.count <= 80 }) else { return nil }
        if (parts[parts.count - 1] as NSString).pathExtension.isEmpty { parts[parts.count - 1] += ".md" }
        return parts.joined(separator: "/")
    }

    private func url(_ name: String) -> URL? {
        Self.safeName(name).map { Self.folder.appendingPathComponent($0) }
    }

    // MARK: Files

    func list() -> String {
        let files = fileURLs()
        guard !files.isEmpty else { return "The memory folder is empty." }
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        return files.map { url in
            let size = (try? String(contentsOf: url, encoding: .utf8))?.count ?? 0
            return "- \(relativeName(url)) (\(size) chars, updated \(day.string(from: modified(url))))"
        }.joined(separator: "\n")
    }

    /// The file's text, or nil when there is no such file.
    func read(_ name: String) -> String? {
        guard let url = url(name) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Create or replace a file. Returns an error for the model, or nil.
    @discardableResult
    func write(_ name: String, content: String, ignoreFileLimit: Bool = false) -> String? {
        guard let url = url(name) else { return "Error: give a plain file name, e.g. \"projects.md\"." }
        guard content.count <= Self.fileCharLimit else {
            return "Error: keep a file under \(Self.fileCharLimit) characters; split it into several files."
        }
        let isNew = !FileManager.default.fileExists(atPath: url.path)
        guard ignoreFileLimit || !isNew || fileURLs().count < Self.fileLimit else {
            return "Error: the folder holds \(Self.fileLimit) files; merge or delete some first."
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return "Error: could not write \(relativeName(url))."
        }
        reload()
        return nil
    }

    /// Returns whether a file was deleted.
    @discardableResult
    func remove(_ name: String) -> Bool {
        guard let url = url(name), (try? FileManager.default.removeItem(at: url)) != nil else { return false }
        removeIfEmpty(url.deletingLastPathComponent())
        reload()
        return true
    }

    /// A folder left with no files goes too; the root stays.
    private func removeIfEmpty(_ dir: URL) {
        guard dir.standardizedFileURL != Self.folder.standardizedFileURL,
              let rest = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
              rest.allSatisfy({ $0.hasPrefix(".") }) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    func delete(_ id: String) { remove(id) }

    /// Returns how many memory files currently live under `<source.rawValue>/`.
    func importedFileCount(for source: ExternalMemorySource) -> Int {
        let prefix = source.rawValue + "/"
        return entries.filter { $0.id.hasPrefix(prefix) }.count
    }

    /// Every file. Copy history has its own switch and is kept.
    func deleteAll() {
        let items = (try? FileManager.default.contentsOfDirectory(at: Self.folder,
                                                                 includingPropertiesForKeys: nil)) ?? []
        for url in items { try? FileManager.default.removeItem(at: url) }
        reload()
    }

    // MARK: Facts from past conversations

    func beginScan() { scanning = true }

    /// The facts found in past conversations go into one file.
    /// `nil` when the read failed; it is tried again next time.
    func finishScan(_ found: [String]?) {
        scanning = false
        // Turned off while the read was out: it was a request for nothing.
        guard enabled, let found else { return }
        historyScanDone = true
        guard !found.isEmpty else { return }
        // Parked in the about file; `NotchModel.tidyMemory` then files each
        // fact where it belongs.
        let name = "about-user.md"
        let current = read(name) ?? "# About the user\n"
        let body = current.trimmingCharacters(in: .newlines) + "\n"
            + found.map { "- \($0)" }.joined(separator: "\n") + "\n"
        write(name, content: String(body.prefix(Self.fileCharLimit)))
    }

    /// The folder in full, newest first, for a model that will rewrite one of
    /// its files: whole files while they fit a budget, then names only.
    var promptContents: String { promptContents(relevantTo: nil) }

    /// The same, with the files that share words, numbers or addresses with
    /// `text` first, most shared first. A folder larger than the budget
    /// otherwise hides an older file the exchange corrects.
    func promptContents(relevantTo text: String?) -> String {
        var files = fileURLs().map { url in
            (url: url, text: (try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }
        if let text {
            let wanted = Self.matchTokens(text)
            if !wanted.strong.isEmpty || !wanted.weak.isEmpty {
                let scored = files.enumerated().map { i, file -> (Int, Int) in
                    let have = Self.matchTokens(file.text)
                    let score = 10 * have.strong.intersection(wanted.strong).count
                        + have.weak.intersection(wanted.weak).count
                    return (score, i)
                }
                files = scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.map { files[$0.1] }
            }
        }
        var out = ""
        var names: [String] = []
        for (url, text) in files {
            let block = "\n## \(relativeName(url))\n\(text)"
            if names.isEmpty, out.count + block.count <= 16_000 {
                out += block
            } else {
                names.append(relativeName(url))
            }
        }
        if !names.isEmpty { out += "\n\nOther files (not shown): " + names.joined(separator: ", ") }
        return out.isEmpty ? "(empty)" : out.trimmingCharacters(in: .newlines)
    }

    /// Strong: digit runs of 5 or more (phone, ID, order numbers) and email
    /// addresses. Weak: Latin words of 4 or more letters and pairs of
    /// adjacent CJK characters.
    static func matchTokens(_ text: String) -> (strong: Set<String>, weak: Set<String>) {
        var strong = Set<String>()
        var weak = Set<String>()
        var digits = ""
        var word = ""
        var previousCJK: Character?
        func flush() {
            if digits.count >= 5 { strong.insert(digits) }
            if word.contains("@"), word.contains(".") {
                strong.insert(word.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            } else if word.count >= 4, word.contains(where: \.isLetter) {
                weak.insert(word)
            }
            digits = ""
            word = ""
        }
        for ch in text.lowercased() {
            let isCJK = ch.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false
            if isCJK {
                flush()
                if let p = previousCJK { weak.insert(String([p, ch])) }
                previousCJK = ch
                continue
            }
            previousCJK = nil
            if ch.isASCII, ch.isNumber {
                digits.append(ch)
                word.append(ch)
            } else if ch.isASCII, ch.isLetter || "@._-".contains(ch) {
                if digits.count >= 5 { strong.insert(digits) }
                digits = ""
                word.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return (strong, weak)
    }

    /// The folder as the system prompt shows it: each file's name and opening
    /// lines, newest first, within a fixed budget.
    var promptList: String {
        if let cachedPromptList { return cachedPromptList }
        let built = Self.buildPromptList(from: fileURLs(), folder: Self.folder)
        cachedPromptList = built
        return built
    }

    /// Off-main-thread variant for the Enter-to-send path: returns the cached
    /// list immediately when warm, otherwise enumerates and reads the memory
    /// files on a background task so pressing Enter never stalls on disk I/O.
    func loadPromptList() async -> String {
        if let cachedPromptList { return cachedPromptList }
        let folder = Self.folder
        let built = await Task.detached(priority: .userInitiated) {
            let urls = Self.listFileURLs(in: folder)
            return Self.buildPromptList(from: urls, folder: folder)
        }.value
        cachedPromptList = built
        return built
    }

    private nonisolated static func listFileURLs(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]
        let fm = FileManager.default
        func list(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                         options: [.skipsHiddenFiles])) ?? []
        }
        var files: [URL] = []
        for url in list(folder) {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                files += list(url).filter {
                    (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }
            } else if values?.isRegularFile == true {
                files.append(url)
            }
        }
        return files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
    }

    private nonisolated static func buildPromptList(from urls: [URL], folder: URL) -> String {
        let root = folder.standardizedFileURL.path + "/"
        var out = ""
        for url in urls {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let allLines = text.split(whereSeparator: \.isNewline)
            let lines = allLines.prefix(Self.headLines)
            let path = url.standardizedFileURL.path
            let rel = path.hasPrefix(root) ? String(path.dropFirst(root.count)) : url.lastPathComponent
            var block = "\n## \(rel)\n" + lines.joined(separator: "\n")
            if allLines.count > Self.headLines { block += "\n…" }
            if out.count + block.count > Self.promptCharLimit {
                out += "\n(more files: call memory action=list)"
                break
            }
            out += block
        }
        return out.isEmpty ? "(empty)" : out.trimmingCharacters(in: .newlines)
    }
}

/// `memory_list`: the files in the memory folder.
struct MemoryListTool: NotchTool {
    static let toolName = "memory_list"
    let name = toolName
    let description = """
    Lists the files in your memory folder with their size and last update. \
    The prompt already shows each file's opening lines; call this when it says \
    there are more files.
    """
    let schema: [String: Any] = ["type": "object", "properties": [String: Any]()]

    func execute(_ input: [String: Any]) async throws -> String {
        await MainActor.run { UserMemory.shared.list() }
    }
}

/// `memory_read`: one memory file in full.
struct MemoryReadTool: NotchTool {
    static let toolName = "memory_read"
    let name = toolName
    let description = """
    Reads one file from your memory folder in full. Call when the opening \
    lines in the prompt suggest the file holds what this answer needs, or \
    before rewriting a file with memory_write.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": ["file": ["type": "string", "description": "The file name, e.g. \"projects.md\"."]],
        "required": ["file"],
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        let file = input["file"] as? String ?? ""
        return await MainActor.run {
            UserMemory.shared.read(file) ?? "No file named \"\(file)\". Files:\n" + UserMemory.shared.list()
        }
    }
}

/// `memory_write`: create or replace a memory file. The answer shows "Updated
/// memory" with an undo (`NotchModel.handleMemoryWrite`).
struct MemoryWriteTool: NotchTool {
    static let toolName = "memory_write"
    let name = toolName
    let description = """
    Creates or replaces one file in your memory folder, which you keep across \
    conversations on this Mac. Write whatever will help you later, in any \
    shape you like: who the user is, their work and projects, people they \
    mention, preferences, things they asked you to remember, notes on ongoing \
    matters. \(memoryOrganizationRules) `content` replaces the \
    whole file, so read the file first when adding to it. Do not save \
    passwords, account numbers, health or financial details unless they ask. \
    Then answer as usual; mention the save only if they asked for it.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "file": ["type": "string", "description": "The file name, e.g. \"projects.md\"."],
            "content": ["type": "string", "description": "The file's full new text, Markdown."],
        ],
        "required": ["file", "content"],
    ]

    let handle: @Sendable (_ file: String, _ content: String) async -> String

    func execute(_ input: [String: Any]) async throws -> String {
        await handle(input["file"] as? String ?? "", input["content"] as? String ?? "")
    }
}

/// `memory_delete`: drop a memory file.
struct MemoryDeleteTool: NotchTool {
    static let toolName = "memory_delete"
    let name = toolName
    let description = """
    Deletes one file from your memory folder. Call when the user asks you to \
    forget what it holds, or when it is no longer true or useful. To drop part \
    of a file, rewrite it with memory_write instead.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": ["file": ["type": "string", "description": "The file name, e.g. \"projects.md\"."]],
        "required": ["file"],
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        let file = input["file"] as? String ?? ""
        return await MainActor.run {
            UserMemory.shared.remove(file) ? "Deleted \(file)." : "No file named \"\(file)\"."
        }
    }
}

// MARK: - External personal agent memory import (OpenClaw & Hermes Agent)

enum ExternalMemorySource: String, CaseIterable, Identifiable, Sendable {
    case openClaw = "openclaw"
    case hermes = "hermes"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openClaw: return "OpenClaw"
        case .hermes:   return "Hermes Agent"
        }
    }
}

struct ExternalMemoryCandidate: Identifiable, Equatable, Sendable {
    let source: ExternalMemorySource
    let label: String
    let directory: URL
    let files: [URL]
    let displayPath: String

    var id: String { directory.standardizedFileURL.path }
}

struct ExternalMemoryImportResult: Equatable, Sendable {
    let source: ExternalMemorySource
    let importedCount: Int
    let skippedCount: Int
}

enum ExternalMemoryImporter {
    private static let maxFilesPerImport = 20

    /// Prompt users copy into ChatGPT / Claude / Grok Bot to export their memory
    /// as clean Markdown ready to paste back into Notchi.
    static let exportPrompt = """
    Export everything you remember about me so I can import it into another assistant.

    Output clean Markdown in a single code block, grouped under these headings (omit any empty section):
    # About Me
    # Work & Projects
    # Preferences & Style
    # People & Context
    # Ongoing Notes

    Rules:
    - Keep concrete facts, tools, preferences, workflows, and instructions verbatim.
    - Do not include passwords, API keys, tokens, or sensitive financial/health numbers.
    - No intro or outro outside the code block.
    """

    /// Save pasted Markdown/text from another AI into `imported/from-ai*.md`.
    /// Strips an outer fenced code block if present, and splits cleanly when over
    /// `UserMemory.fileCharLimit`. Returns the number of files written and any
    /// error encountered.
    @MainActor
    static func importPastedText(_ raw: String, into memory: UserMemory = .shared) -> (written: Int, error: String?) {
        let cleaned = stripOuterCodeFence(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return (0, nil) }
        if !memory.enabled {
            memory.enabled = true
        }

        let chunks = splitIntoChunks(cleaned, limit: UserMemory.fileCharLimit)
        var written = 0
        var lastError: String?
        for chunk in chunks {
            guard let name = nextAvailableImportedName(in: memory) else { break }
            if let error = memory.write(name, content: chunk, ignoreFileLimit: true) {
                lastError = error
            } else {
                written += 1
            }
        }
        return (written, lastError)
    }

    private static func stripOuterCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        guard lines.count >= 2 else { return trimmed }
        lines.removeFirst()
        if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func splitIntoChunks(_ text: String, limit: Int) -> [String] {
        guard text.count > limit else { return [text] }
        var chunks: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            if remaining.count <= limit {
                chunks.append(String(remaining).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }
            let endIdx = remaining.index(remaining.startIndex, offsetBy: limit)
            let slice = remaining[..<endIdx]
            let splitAt = slice.lastIndex(of: "\n") ?? endIdx
            let piece = String(remaining[..<splitAt]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { chunks.append(piece) }
            remaining = remaining[splitAt...].drop(while: \.isNewline)
        }
        return chunks
    }

    @MainActor
    private static func nextAvailableImportedName(in memory: UserMemory) -> String? {
        let existing = Set(memory.entries.map(\.id))
        if !existing.contains("imported/from-ai.md") {
            return "imported/from-ai.md"
        }
        for i in 2...50 {
            let candidate = "imported/from-ai-\(i).md"
            if !existing.contains(candidate) { return candidate }
        }
        return "imported/from-ai.md"
    }

    /// Detect local memory folders for all supported personal agents off the main actor.
    static func detectAll() async -> [ExternalMemorySource: [ExternalMemoryCandidate]] {
        await Task.detached(priority: .userInitiated) {
            var map: [ExternalMemorySource: [ExternalMemoryCandidate]] = [:]
            for source in ExternalMemorySource.allCases {
                map[source] = detectSync(source: source)
            }
            return map
        }.value
    }

    /// Build a candidate from a user-selected folder (e.g. via `NSOpenPanel`).
    /// If the user picks a parent folder like `~/.openclaw` or `~/.hermes`,
    /// automatically checks its nested `workspace/` or `memories/` folder first.
    static func candidate(for source: ExternalMemorySource, pickedDirectory: URL) -> ExternalMemoryCandidate? {
        let resolvedDir = resolvePickedDirectory(source: source, dir: pickedDirectory)
        let files = collectFiles(for: source, in: resolvedDir, allowFallbackMarkdown: true)
        guard !files.isEmpty else { return nil }
        return ExternalMemoryCandidate(
            source: source,
            label: resolvedDir.lastPathComponent,
            directory: resolvedDir,
            files: files,
            displayPath: abbreviateHome(resolvedDir)
        )
    }

    /// Import a candidate's Markdown files into `UserMemory.shared` under `<source.rawValue>/`.
    /// Original files are read-only and never modified.
    @MainActor
    static func importCandidate(_ candidate: ExternalMemoryCandidate,
                                profilePrefix: String? = nil,
                                into memory: UserMemory = .shared) -> ExternalMemoryImportResult {
        if !memory.enabled {
            memory.enabled = true
        }
        var imported = 0
        var skipped = 0
        let folder = candidate.source.rawValue
        let prefix: String
        if let profilePrefix, !profilePrefix.isEmpty {
            prefix = sanitizeSlug(profilePrefix) + "-"
        } else {
            prefix = ""
        }

        for fileURL in candidate.files.prefix(maxFilesPerImport) {
            guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                skipped += 1
                continue
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                skipped += 1
                continue
            }

            let targetStem = targetFileStem(for: fileURL, relativeTo: candidate.directory)
            let targetName = "\(folder)/\(prefix)\(targetStem).md"
            let content = truncateToLimit(trimmed, limit: UserMemory.fileCharLimit)
            if memory.write(targetName, content: content, ignoreFileLimit: true) == nil {
                imported += 1
            } else {
                skipped += 1
            }
        }
        return ExternalMemoryImportResult(source: candidate.source, importedCount: imported, skippedCount: skipped)
    }

    // MARK: - Detection

    private static func detectSync(source: ExternalMemorySource) -> [ExternalMemoryCandidate] {
        switch source {
        case .openClaw: return detectOpenClaw()
        case .hermes:   return detectHermes()
        }
    }

    private static func detectOpenClaw() -> [ExternalMemoryCandidate] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment

        var candidates: [ExternalMemoryCandidate] = []
        var seen = Set<String>()

        func probe(_ dir: URL, label: String) {
            let canonical = dir.resolvingSymlinksInPath().standardizedFileURL
            guard !seen.contains(canonical.path), isDirectory(canonical) else { return }
            let files = collectFiles(for: .openClaw, in: canonical, allowFallbackMarkdown: false)
            guard !files.isEmpty else { return }
            seen.insert(canonical.path)
            candidates.append(ExternalMemoryCandidate(
                source: .openClaw,
                label: label,
                directory: canonical,
                files: files,
                displayPath: abbreviateHome(canonical)
            ))
        }

        func probeConfig(_ configURL: URL, defaultLabel: String) {
            for ws in extractOpenClawWorkspaces(from: configURL, home: home) {
                let label = defaultLabel.isEmpty ? ws.lastPathComponent : defaultLabel
                probe(ws, label: label)
            }
        }

        // 1. Environment overrides (when inherited by the process)
        if let ws = env["OPENCLAW_WORKSPACE_DIR"], !ws.isEmpty {
            probe(expandPath(ws, home: home), label: "Custom")
        }
        if let cfg = env["OPENCLAW_CONFIG_PATH"], !cfg.isEmpty {
            probeConfig(expandPath(cfg, home: home), defaultLabel: "Custom")
        }
        if let state = env["OPENCLAW_STATE_DIR"], !state.isEmpty {
            let stateURL = expandPath(state, home: home)
            probeConfig(stateURL.appendingPathComponent("openclaw.json"), defaultLabel: "Custom")
            probe(stateURL.appendingPathComponent("workspace"), label: "Custom")
            probe(stateURL, label: "Custom")
        }
        if let profile = env["OPENCLAW_PROFILE"], !profile.isEmpty, profile != "default" {
            let pDir = home.appendingPathComponent(".openclaw-\(profile)")
            probeConfig(pDir.appendingPathComponent("openclaw.json"), defaultLabel: profile)
            probe(pDir.appendingPathComponent("workspace"), label: profile)
        }

        // 2. Default ~/.openclaw config & workspace
        let defaultRoot = home.appendingPathComponent(".openclaw")
        probeConfig(defaultRoot.appendingPathComponent("openclaw.json"), defaultLabel: "Default")
        probe(defaultRoot.appendingPathComponent("workspace"), label: "Default")
        probe(defaultRoot, label: "Default")

        // 3. Named profiles ~/.openclaw-*
        if let homeEntries = try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: [.isDirectoryKey]) {
            let profileDirs = homeEntries
                .filter { $0.lastPathComponent.hasPrefix(".openclaw-") && isDirectory($0) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for pDir in profileDirs {
                let profileName = String(pDir.lastPathComponent.dropFirst(".openclaw-".count))
                probeConfig(pDir.appendingPathComponent("openclaw.json"), defaultLabel: profileName)
                probe(pDir.appendingPathComponent("workspace"), label: profileName)
                probe(pDir, label: profileName)
            }
        }

        // 4. Legacy Clawdbot / Moltbot paths
        for legacy in [("clawdbot", "Clawdbot"), ("moltbot", "Moltbot")] {
            let root = home.appendingPathComponent(".\(legacy.0)")
            probeConfig(root.appendingPathComponent("\(legacy.0).json"), defaultLabel: legacy.1)
            probe(root.appendingPathComponent("workspace"), label: legacy.1)
            probe(root, label: legacy.1)
        }

        return candidates
    }

    private static func detectHermes() -> [ExternalMemoryCandidate] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment

        var candidates: [ExternalMemoryCandidate] = []
        var seen = Set<String>()

        func probe(_ dir: URL, label: String) {
            let canonical = dir.resolvingSymlinksInPath().standardizedFileURL
            guard !seen.contains(canonical.path), isDirectory(canonical) else { return }
            let files = collectFiles(for: .hermes, in: canonical, allowFallbackMarkdown: false)
            guard !files.isEmpty else { return }
            seen.insert(canonical.path)
            candidates.append(ExternalMemoryCandidate(
                source: .hermes,
                label: label,
                directory: canonical,
                files: files,
                displayPath: abbreviateHome(canonical)
            ))
        }

        // 1. Environment override
        if let hermesHome = env["HERMES_HOME"], !hermesHome.isEmpty {
            let base = expandPath(hermesHome, home: home)
            probe(base.appendingPathComponent("memories"), label: base.lastPathComponent)
        }

        // 2. Default ~/.hermes/memories
        let hermesRoot = home.appendingPathComponent(".hermes")
        probe(hermesRoot.appendingPathComponent("memories"), label: "Default")

        // 3. Named profiles ~/.hermes/profiles/*/memories
        let profilesDir = hermesRoot.appendingPathComponent("profiles")
        if let profiles = try? fm.contentsOfDirectory(at: profilesDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            for pDir in profiles.filter({ isDirectory($0) })
                .sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                probe(pDir.appendingPathComponent("memories"), label: pDir.lastPathComponent)
            }
        }

        return candidates
    }

    // MARK: - File collection & helpers

    private static func resolvePickedDirectory(source: ExternalMemorySource, dir: URL) -> URL {
        switch source {
        case .openClaw:
            let workspace = dir.appendingPathComponent("workspace")
            if isDirectory(workspace), !collectFiles(for: .openClaw, in: workspace, allowFallbackMarkdown: false).isEmpty {
                return workspace
            }
            return dir
        case .hermes:
            let memories = dir.appendingPathComponent("memories")
            if isDirectory(memories), !collectFiles(for: .hermes, in: memories, allowFallbackMarkdown: false).isEmpty {
                return memories
            }
            return dir
        }
    }

    private static func collectFiles(for source: ExternalMemorySource,
                                     in dir: URL,
                                     allowFallbackMarkdown: Bool) -> [URL] {
        let fm = FileManager.default
        guard let topItems = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let topMarkdown = topItems.filter {
            $0.pathExtension.lowercased() == "md"
                && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true)
                && isNonEmptyFile($0)
        }

        switch source {
        case .openClaw:
            // Primary memory files: USER.md and MEMORY.md (skip SOUL.md / AGENTS.md boilerplate)
            let primaryNames: Set<String> = ["user.md", "memory.md"]
            var result = topMarkdown
                .filter { primaryNames.contains($0.lastPathComponent.lowercased()) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

            // Also include daily/topic notes under <workspace>/memory/*.md
            let memorySubdir = dir.appendingPathComponent("memory")
            if isDirectory(memorySubdir),
               let subItems = try? fm.contentsOfDirectory(
                at: memorySubdir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
               ) {
                let subMarkdown = subItems.filter {
                    $0.pathExtension.lowercased() == "md"
                        && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true)
                        && isNonEmptyFile($0)
                }.sorted { modDate($0) > modDate($1) }
                result.append(contentsOf: subMarkdown)
            }

            if result.isEmpty, allowFallbackMarkdown {
                let boilerplate: Set<String> = [
                    "soul.md", "agents.md", "tools.md", "heartbeat.md",
                    "bootstrap.md", "identity.md", "readme.md",
                ]
                let filtered = topMarkdown.filter { !boilerplate.contains($0.lastPathComponent.lowercased()) }
                result = (filtered.isEmpty ? topMarkdown : filtered)
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            }
            return Array(result.prefix(maxFilesPerImport))

        case .hermes:
            // Everything in ~/.hermes/memories/*.md (USER.md, MEMORY.md, etc.) + optional users/*/USER.md
            var result = topMarkdown.sorted {
                let a = $0.lastPathComponent.lowercased()
                let b = $1.lastPathComponent.lowercased()
                if a == "user.md" { return true }
                if b == "user.md" { return false }
                if a == "memory.md" { return true }
                if b == "memory.md" { return false }
                return a < b
            }
            let usersDir = dir.appendingPathComponent("users")
            if isDirectory(usersDir),
               let userDirs = try? fm.contentsOfDirectory(at: usersDir, includingPropertiesForKeys: [.isDirectoryKey]) {
                for uDir in userDirs where isDirectory(uDir) {
                    let userFile = uDir.appendingPathComponent("USER.md")
                    if isNonEmptyFile(userFile) {
                        result.append(userFile)
                    }
                }
            }
            return Array(result.prefix(maxFilesPerImport))
        }
    }

    /// Tolerant JSON5 extractor for `"workspace": "..."` entries in `openclaw.json`.
    private static func extractOpenClawWorkspaces(from configURL: URL, home: URL) -> [URL] {
        guard let raw = try? String(contentsOf: configURL, encoding: .utf8), !raw.isEmpty else { return [] }
        // Strip single-line `//` and block `/* ... */` comments so commented-out paths are ignored.
        var cleaned = raw.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"(?m)^\s*//.*$"#, with: "", options: .regularExpression)

        guard let regex = try? NSRegularExpression(pattern: #"(?:"workspace"|'workspace'|\bworkspace\b)\s*:\s*["']([^"']+)["']"#) else {
            return []
        }
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        var urls: [URL] = []
        for match in regex.matches(in: cleaned, range: range) {
            guard match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: cleaned) else { continue }
            let value = String(cleaned[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let url: URL
            if value.hasPrefix("~") || value.hasPrefix("/") {
                url = expandPath(value, home: home)
            } else {
                url = configURL.deletingLastPathComponent().appendingPathComponent(value)
            }
            urls.append(url)
        }
        return urls
    }

    private static func expandPath(_ raw: String, home: URL) -> URL {
        if raw == "~" { return home }
        if raw.hasPrefix("~/") {
            return home.appendingPathComponent(String(raw.dropFirst(2)))
        }
        return URL(fileURLWithPath: raw)
    }

    private static func abbreviateHome(_ url: URL) -> String {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") {
            return "~" + String(path.dropFirst(homePath.count))
        }
        return path
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func modDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private static func targetFileStem(for fileURL: URL, relativeTo root: URL) -> String {
        let rootPath = root.standardizedFileURL.path + "/"
        let filePath = fileURL.standardizedFileURL.path
        let rel = filePath.hasPrefix(rootPath) ? String(filePath.dropFirst(rootPath.count)) : fileURL.lastPathComponent
        let withoutExt = (rel as NSString).deletingPathExtension
        let flattened = withoutExt.replacingOccurrences(of: "/", with: "-")
        return sanitizeSlug(flattened)
    }

    private static func sanitizeSlug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = lowered.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "memory" : String(collapsed.prefix(50))
    }

    private static func truncateToLimit(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = String(text.prefix(limit))
        if let lastNewline = prefix.lastIndex(of: "\n") {
            return String(prefix[..<lastNewline])
        }
        return prefix
    }
}
