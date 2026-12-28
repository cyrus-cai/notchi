import Foundation

/// What a loop waits for after a round only the user could unblock
/// (`LoopEndReason.needsUser`). Kept with the loop, so a license that lands
/// turns on the loops that stopped for want of one and no others. A loop
/// paused before this was recorded has none, and waits for the user.
enum LoopPauseCause: String, Codable {
    case license, noCredit
}

/// When a loop paused for a license or for credit goes on by itself.
enum LoopResume {
    /// The least a balance has to rise to count: below it is rounding.
    static let leastRise = 0.0000005

    /// A loop the user switched off, or whose end date has passed, stays off.
    static func waits(for cause: LoopPauseCause, active: Bool, pausedFor: LoopPauseCause?,
                      endsAt: Date?, now: Date = Date()) -> Bool {
        guard !active, pausedFor == cause else { return false }
        return endsAt.map { $0 > now } ?? true
    }

    /// The account at its lowest since the pause: what it can spend, and what
    /// was ever bought. A round spends the first only, so
    /// a rise in the second is a payment, whatever was spent in between.
    struct Floor: Codable, Equatable {
        var remaining: Double
        var bought: Double
    }

    /// `floor` is nil when the account was never read. The loop goes on once
    /// either figure is above it: a balance can be too small for a round
    /// without being zero, so "above zero" alone would start the loop again at
    /// every refresh, only to fail.
    static func credit(_ now: Floor, floor: Floor?) -> (resumes: Bool, floor: Floor) {
        guard let floor else { return (false, now) }
        if now.remaining > 0,
           now.remaining > floor.remaining + leastRise || now.bought > floor.bought + leastRise {
            return (true, floor)
        }
        return (false, Floor(remaining: min(floor.remaining, now.remaining),
                             bought: min(floor.bought, now.bought)))
    }
}

/// Extra tries for a loop round that a service error, a dropped connection or a
/// timeout stopped: 5, 15 and 30 minutes after the first failure. Until
/// 2026-12-26 a daily loop that failed on a 503 waited for the next day. Kept
/// with the loop, so the count survives a restart.
struct LoopRetry: Codable, Equatable {
    /// When the first of these failures came.
    var failedAt: Date
    /// Tries set up since.
    var tries: Int
    /// When the schedule's own next round is due. The tries do not move it.
    var slot: Date

    static let delays: [TimeInterval] = [5 * 60, 15 * 60, 30 * 60]
    /// A shorter loop has its next round soon enough.
    static let shortestInterval = 60

    /// The next try after a failure at `now`, or nil when the tries are used up
    /// or the next one would run into the schedule's own round or the end date.
    static func next(after last: LoopRetry?, slot: Date, endsAt: Date? = nil,
                     now: Date = Date()) -> (retry: LoopRetry, at: Date)? {
        var retry = last ?? LoopRetry(failedAt: now, tries: 0, slot: slot)
        guard retry.tries < delays.count else { return nil }
        let at = max(retry.failedAt.addingTimeInterval(delays[retry.tries]), now)
        guard at < retry.slot.addingTimeInterval(-60), endsAt.map({ at <= $0 }) ?? true else { return nil }
        retry.tries += 1
        return (retry, at)
    }

    // MARK: Which failures

    /// A code task's failure as its CLI words it. Only what plainly names the
    /// service or the connection; a limit or an account problem is not one.
    static func isServiceFailure(_ text: String) -> Bool {
        let text = text.lowercased()
        let user = ["429", "rate limit", "rate_limit", "usage limit", "limit reached", "quota", "402", "credit",
                    "billing", "payment", "401", "403", "unauthorized", "log in", "login", "sign in", "license"]
        guard !user.contains(where: text.contains) else { return false }
        if text.range(of: #"\b(?:500|502|503|504|520|522|524|529)\b"#, options: .regularExpression) != nil { return true }
        return ["overloaded", "service unavailable", "bad gateway", "internal server error", "timed out", "timeout",
                "connection reset", "connection refused", "connection closed", "connection error", "connection lost",
                "econnreset", "etimedout", "enotfound", "eai_again", "network error", "fetch failed",
                "stream disconnected", "socket hang up"].contains(where: text.contains)
    }

    // MARK: Which rounds

    /// Whether a round that made these calls can run again without doing
    /// something twice. Only tools known to read count; any other call says no.
    static func onlyRead(_ calls: [ToolInvocation]) -> Bool { calls.allSatisfy(onlyReads) }

    private static let readers: Set<String> = [
        "current_datetime", "read_clipboard", "calculate", "search_history", "read_page",
        WebSearchTool.toolName, SocialSearchTool.toolName, ListFilesTool.toolName, ReadFileTool.toolName,
        FindFilesTool.toolName, GrepFilesTool.toolName, ClipboardHistoryTool.toolName, CurrentContextTool.toolName,
        NotchiSourceTool.toolName, OCRTool.toolName, ReadCalendarTool.toolName, ReadRemindersTool.toolName,
        AccountUsageTool.toolName, RecentProjectsTool.toolName, TravelTimeTool.toolName, ReadPhotosTool.toolName,
        ReadMailTool.toolName, ReadNotesTool.toolName, RecentSongsTool.toolName, WeatherTool.toolName,
        WiFiStatusTool.toolName, MemoryListTool.toolName, MemoryReadTool.toolName, LoadToolsTool.toolName,
        ReadTaskTool.toolName,
        // A failed round gives back what it read (`TelegramChannelCursorStore`).
        TelegramChannelTool.toolName,
    ]

    private static func onlyReads(_ call: ToolInvocation) -> Bool {
        if readers.contains(call.capability) { return true }
        guard call.name.hasPrefix("mcp_") else { return false }
        if call.name.hasSuffix("COMPOSIO_MULTI_EXECUTE_TOOL") {
            let tools = ComposioCatalog.normalizedExecute(call.input)["tools"] as? [[String: Any]] ?? []
            return !tools.isEmpty && tools.allSatisfy { readsByName($0["tool_slug"] as? String ?? "") }
        }
        if call.name.contains("COMPOSIO_SEARCH_TOOLS") || call.name.contains("COMPOSIO_GET_TOOL_SCHEMAS") { return true }
        return readsByName(call.name)
    }

    private static func readsByName(_ name: String) -> Bool {
        let words = Set(name.uppercased().split { !$0.isLetter }.map(String.init))
        let reads: Set<String> = ["GET", "LIST", "FETCH", "SEARCH", "FIND", "QUERY", "READ"]
        let writes: Set<String> = ["UPDATE", "WRITE", "INSERT", "APPEND", "DELETE", "REMOVE", "CREATE", "UPLOAD", "CLEAR",
                                   "REPLACE", "MOVE", "COPY", "SET", "ADD", "SHARE", "SEND", "REPLY", "FORWARD", "POST",
                                   "MARK", "MODIFY", "PATCH", "RUN", "EXECUTE", "TRASH", "ARCHIVE", "SUBMIT", "DRAFT"]
        return !words.isDisjoint(with: reads) && words.isDisjoint(with: writes)
    }
}
