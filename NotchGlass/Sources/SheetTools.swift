import Foundation

// MARK: - Sheets through the connector proxy
//
// Google Sheets runs on 2026-12-02/03 wrote one cell, one format, one row
// height per call, read every cell back after writing it, and had no way to
// put a link on part of a cell's text: Composio's Sheets tools do not expose
// `spreadsheets.batchUpdate`. `sheets_patch` sends the whole change as one
// batchUpdate through the gateway's connector proxy
// (`/v1/connectors/googlesheets/proxy`, which signs the request with the
// user's connected account) and reads the touched cells back in the same call.

enum SheetTools {
    /// The built-in tools that come with the connected apps among
    /// `mcpTools`, on the wire whenever their app is connected.
    static func companions(for mcpTools: [NotchTool]) -> [NotchTool] {
        let servers = Set(mcpTools.compactMap { ($0 as? MCPTool)?.server })
        var out: [NotchTool] = []
        if servers.contains(SheetsPatchTool.connector) { out.append(SheetsPatchTool()) }
        return out
    }
}

struct SheetsError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Google API calls signed with the user's connected account, through the
/// gateway. `url` must be on the connector's own API host.
enum ConnectorProxy {
    static func send(connector: String, method: String, url: URL,
                     body: [String: Any]? = nil) async throws -> [String: Any] {
        let token = try await ComposioGateway.ensureToken()
        guard let endpoint = URL(string: "\(ComposioGateway.baseURL)/connectors/\(connector)/proxy") else {
            throw SheetsError("Invalid connector gateway address.")
        }
        var req = URLRequest(url: endpoint, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["method": method, "url": url.absoluteString]
        if let body { payload["body"] = body }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            let reason = ((json["error"] as? [String: Any])?["message"] as? String)
                ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw SheetsError("The connector proxy refused the call (HTTP \(status)): \(reason)")
        }
        let upstream = (json["status"] as? Int) ?? 200
        let content = (json["data"] as? [String: Any]) ?? [:]
        guard (200..<300).contains(upstream) else {
            let error = content["error"] as? [String: Any]
            let reason = (error?["message"] as? String) ?? ComposioCatalog.json(content) ?? "no details"
            throw SheetsError("Google answered HTTP \(upstream): \(reason)")
        }
        return content
    }
}

/// A1 notation: `'Sheet name'!C4:D6`, `Sheet!C4`, `C4`, `C:C`, `4:4`.
struct A1Range {
    var sheet: String?
    var startRow: Int?      // 0-based, inclusive
    var endRow: Int?        // 0-based, exclusive
    var startColumn: Int?
    var endColumn: Int?

    init?(_ raw: String, defaultSheet: String?) {
        var text = raw.trimmingCharacters(in: .whitespaces)
        sheet = defaultSheet
        if let bang = text.range(of: "!", options: .backwards) {
            var name = String(text[..<bang.lowerBound])
            if name.hasPrefix("'"), name.hasSuffix("'"), name.count >= 2 {
                name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            }
            sheet = name
            text = String(text[bang.upperBound...])
        }
        let parts = text.uppercased().split(separator: ":").map(String.init)
        guard (1...2).contains(parts.count), let first = Self.cell(parts[0]) else { return nil }
        let last = parts.count == 2 ? Self.cell(parts[1]) : first
        guard let last else { return nil }
        startColumn = first.column; startRow = first.row
        endColumn = last.column.map { $0 + 1 }; endRow = last.row.map { $0 + 1 }
    }

    /// `C4` → (2, 3); `C` → (2, nil); `4` → (nil, 3).
    private static func cell(_ text: String) -> (column: Int?, row: Int?)? {
        let letters = text.prefix { $0.isLetter }
        let digits = text.dropFirst(letters.count)
        guard !(letters.isEmpty && digits.isEmpty), digits.allSatisfy(\.isNumber) else { return nil }
        var column: Int?
        if !letters.isEmpty {
            column = letters.reduce(0) { $0 * 26 + Int($1.asciiValue! - 64) } - 1
        }
        let row = digits.isEmpty ? nil : Int(digits).map { $0 - 1 }
        if let row, row < 0 { return nil }
        return (column, row)
    }

    static func columnIndex(_ letters: String) -> Int? {
        let up = letters.uppercased()
        guard !up.isEmpty, up.allSatisfy({ $0 >= "A" && $0 <= "Z" }) else { return nil }
        return up.reduce(0) { $0 * 26 + Int($1.asciiValue! - 64) } - 1
    }

    static func columnLetters(_ index: Int) -> String {
        var n = index + 1, out = ""
        while n > 0 { let r = (n - 1) % 26; out = String(UnicodeScalar(65 + r)!) + out; n = (n - 1) / 26 }
        return out
    }

    static func quoted(_ sheet: String) -> String {
        "'" + sheet.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// The range in A1 notation with the sheet quoted.
    var notation: String {
        func corner(_ c: Int?, _ r: Int?) -> String {
            (c.map(Self.columnLetters) ?? "") + (r.map { String($0 + 1) } ?? "")
        }
        let start = corner(startColumn, startRow)
        let end = corner(endColumn.map { $0 - 1 }, endRow.map { $0 - 1 })
        let body = start == end ? start : start + ":" + end
        return sheet.map { Self.quoted($0) + "!" + body } ?? body
    }
}

/// One spreadsheet's sheet ids by title, kept for the app's run.
actor SheetDirectory {
    static let shared = SheetDirectory()
    private var titles: [String: [String: Int]] = [:]

    func sheetID(spreadsheet: String, title: String?) async throws -> (id: Int, title: String) {
        if titles[spreadsheet] == nil || (title != nil && titles[spreadsheet]?[title!] == nil) {
            try await load(spreadsheet)
        }
        let known = titles[spreadsheet] ?? [:]
        if let title {
            guard let id = known[title] else {
                throw SheetsError("No sheet named \"\(title)\". Sheets: \(known.keys.sorted().joined(separator: ", ")).")
            }
            return (id, title)
        }
        guard let first = known.min(by: { $0.value < $1.value }) else { throw SheetsError("The spreadsheet has no sheets.") }
        return (first.value, first.key)
    }

    private func load(_ spreadsheet: String) async throws {
        var parts = URLComponents(string: "https://sheets.googleapis.com/v4/spreadsheets/\(spreadsheet)")!
        parts.queryItems = [URLQueryItem(name: "fields", value: "sheets.properties(sheetId,title,index)")]
        let data = try await ConnectorProxy.send(connector: SheetsPatchTool.connector, method: "GET", url: parts.url!)
        var map: [String: Int] = [:]
        for sheet in (data["sheets"] as? [[String: Any]]) ?? [] {
            guard let p = sheet["properties"] as? [String: Any], let t = p["title"] as? String else { continue }
            map[t] = (p["sheetId"] as? Int) ?? 0
        }
        titles[spreadsheet] = map
    }
}

/// Builds and sends one batchUpdate, then reads the touched ranges back.
enum SheetsPatch {
    struct Result {
        let requests: Int
        let readBack: String
    }

    static func spreadsheetID(_ raw: String) -> String {
        if let r = raw.range(of: #"/spreadsheets/d/([A-Za-z0-9_-]+)"#, options: .regularExpression) {
            return String(raw[r]).components(separatedBy: "/").last ?? raw
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func apply(_ input: [String: Any]) async throws -> Result {
        guard let rawID = input["spreadsheet_id"] as? String, !rawID.isEmpty else {
            throw SheetsError("spreadsheet_id is required.")
        }
        let spreadsheet = spreadsheetID(rawID)
        let defaultSheet = input["sheet"] as? String
        var requests: [[String: Any]] = []
        var touched: [String] = []

        func grid(_ range: A1Range) async throws -> [String: Any] {
            let sheet = try await SheetDirectory.shared.sheetID(spreadsheet: spreadsheet, title: range.sheet)
            var out: [String: Any] = ["sheetId": sheet.id]
            if let v = range.startRow { out["startRowIndex"] = v }
            if let v = range.endRow { out["endRowIndex"] = v }
            if let v = range.startColumn { out["startColumnIndex"] = v }
            if let v = range.endColumn { out["endColumnIndex"] = v }
            return out
        }
        func named(_ range: A1Range) async throws -> String {
            var r = range
            r.sheet = try await SheetDirectory.shared.sheetID(spreadsheet: spreadsheet, title: range.sheet).title
            return r.notation
        }

        for (i, cell) in ((input["cells"] as? [[String: Any]]) ?? []).enumerated() {
            guard let ref = (cell["cell"] ?? cell["range"]) as? String,
                  var range = A1Range(ref, defaultSheet: defaultSheet),
                  let row = range.startRow, let column = range.startColumn else {
                throw SheetsError("cells[\(i)].cell must be one cell such as Sheet1!C4.")
            }
            range.endRow = row + 1; range.endColumn = column + 1
            let (data, fields) = try cellData(cell, index: i)
            guard !fields.isEmpty else { continue }
            requests.append(["updateCells": [
                "range": try await grid(range),
                "rows": [["values": [data]]],
                "fields": fields.joined(separator: ","),
            ]])
            touched.append(try await named(range))
        }

        for (i, block) in ((input["blocks"] as? [[String: Any]]) ?? []).enumerated() {
            guard let ref = (block["range"] ?? block["cell"]) as? String,
                  var range = A1Range(ref, defaultSheet: defaultSheet),
                  let row = range.startRow, let column = range.startColumn,
                  let values = block["values"] as? [[Any]], !values.isEmpty else {
                throw SheetsError("blocks[\(i)] needs range (its top-left cell) and values (rows of cells).")
            }
            let width = values.map(\.count).max() ?? 1
            range.endRow = row + values.count; range.endColumn = column + width
            let rows = values.map { line in ["values": line.map { ["userEnteredValue": userValue($0)] }] }
            requests.append(["updateCells": [
                "range": try await grid(range), "rows": rows, "fields": "userEnteredValue,textFormatRuns",
            ]])
            touched.append(try await named(range))
        }

        for (key, dimension) in [("rows", "ROWS"), ("columns", "COLUMNS")] {
            for (i, item) in ((input[key] as? [[String: Any]]) ?? []).enumerated() {
                let size = (item["height"] ?? item["width"] ?? item["size"]) as? NSNumber
                let span: (Int, Int)?
                if dimension == "ROWS" {
                    let from = (item["from"] as? NSNumber)?.intValue
                    let to = (item["to"] as? NSNumber)?.intValue ?? from
                    span = from.flatMap { f in to.map { (f - 1, $0) } }
                } else {
                    let from = (item["from"] as? String).flatMap(A1Range.columnIndex)
                    let to = (item["to"] as? String).flatMap(A1Range.columnIndex) ?? from
                    span = from.flatMap { f in to.map { (f, $0 + 1) } }
                }
                guard let size, let span, span.0 >= 0, span.1 > span.0 else {
                    throw SheetsError(dimension == "ROWS"
                        ? "rows[\(i)] needs from (row number), optional to, and height in pixels."
                        : "columns[\(i)] needs from (column letter), optional to, and width in pixels.")
                }
                let sheet = try await SheetDirectory.shared.sheetID(
                    spreadsheet: spreadsheet, title: (item["sheet"] as? String) ?? defaultSheet)
                requests.append(["updateDimensionProperties": [
                    "range": ["sheetId": sheet.id, "dimension": dimension,
                              "startIndex": span.0, "endIndex": span.1],
                    "properties": ["pixelSize": size.intValue],
                    "fields": "pixelSize",
                ]])
            }
        }

        guard !requests.isEmpty else { throw SheetsError("Nothing to change: give cells, blocks, rows or columns.") }
        let base = "https://sheets.googleapis.com/v4/spreadsheets/\(spreadsheet)"
        _ = try await ConnectorProxy.send(connector: SheetsPatchTool.connector, method: "POST",
                                          url: URL(string: base + ":batchUpdate")!,
                                          body: ["requests": requests])
        let readBack = (input["read_back"] as? Bool) == false || touched.isEmpty
            ? "" : try await read(spreadsheet: spreadsheet, ranges: touched)
        return Result(requests: requests.count, readBack: readBack)
    }

    /// One cell's CellData and the field mask that writes exactly what it sets.
    private static func cellData(_ cell: [String: Any], index i: Int) throws -> ([String: Any], [String]) {
        var data: [String: Any] = [:]
        var fields: [String] = []
        let value = cell["value"]
        if let value, !(value is NSNull) {
            data["userEnteredValue"] = userValue(value)
            fields.append("userEnteredValue")
        }
        if let links = cell["links"] as? [[String: Any]] {
            guard let text = value as? String, !text.hasPrefix("=") else {
                throw SheetsError("cells[\(i)].links needs value: the cell's plain text that contains each link's text.")
            }
            var runs: [[String: Any]] = []
            let units = Array(text.utf16)
            var cursor = 0
            for (j, link) in links.enumerated() {
                guard let anchor = link["text"] as? String, let uri = link["url"] as? String else {
                    throw SheetsError("cells[\(i)].links[\(j)] needs text and url.")
                }
                let needle = Array(anchor.utf16)
                guard let start = find(needle, in: units, from: cursor) ?? find(needle, in: units, from: 0) else {
                    throw SheetsError("cells[\(i)].links[\(j)]: \"\(anchor)\" is not in the cell's text.")
                }
                runs.append(["startIndex": start, "format": ["link": ["uri": uri]]])
                if start + needle.count < units.count { runs.append(["startIndex": start + needle.count, "format": [String: Any]()]) }
                cursor = start + needle.count
            }
            runs.sort { ($0["startIndex"] as! Int) < ($1["startIndex"] as! Int) }
            if (runs.first?["startIndex"] as? Int) != 0 { runs.insert(["startIndex": 0, "format": [String: Any]()], at: 0) }
            data["textFormatRuns"] = runs
            fields.append("textFormatRuns")
        } else if data["userEnteredValue"] != nil {
            // Old runs index into the old text. A whole-cell link on new
            // text is kept as one run: Sheets stores it there, and an empty
            // run list would drop it.
            if let link = cell["link"] as? String, !link.isEmpty, value is String {
                data["textFormatRuns"] = [["startIndex": 0, "format": ["link": ["uri": link]]]]
            }
            fields.append("textFormatRuns")
        }
        if let note = cell["note"] as? String {
            data["note"] = note
            fields.append("note")
        }
        var format: [String: Any] = [:]
        var text: [String: Any] = [:]
        if let link = cell["link"] as? String {
            text["link"] = link.isEmpty ? [String: Any]() : ["uri": link]
            fields.append("userEnteredFormat.textFormat.link")
        }
        if let f = cell["format"] as? [String: Any] {
            let textKeys: [(String, String)] = [("bold", "bold"), ("italic", "italic"), ("underline", "underline"),
                                                ("strikethrough", "strikethrough"), ("font_size", "fontSize"),
                                                ("font_family", "fontFamily")]
            for (key, api) in textKeys where f[key] != nil {
                text[api] = f[key]; fields.append("userEnteredFormat.textFormat.\(api)")
            }
            if let hex = f["text_color"] as? String, let rgb = color(hex) {
                text["foregroundColor"] = rgb; fields.append("userEnteredFormat.textFormat.foregroundColor")
            }
            if let hex = f["background"] as? String, let rgb = color(hex) {
                format["backgroundColor"] = rgb; fields.append("userEnteredFormat.backgroundColor")
            }
            if let v = f["align"] as? String { format["horizontalAlignment"] = v.uppercased(); fields.append("userEnteredFormat.horizontalAlignment") }
            if let v = f["valign"] as? String { format["verticalAlignment"] = v.uppercased(); fields.append("userEnteredFormat.verticalAlignment") }
            if let v = f["wrap"] as? Bool {
                format["wrapStrategy"] = v ? "WRAP" : "OVERFLOW_CELL"; fields.append("userEnteredFormat.wrapStrategy")
            }
        }
        if !text.isEmpty { format["textFormat"] = text }
        if !format.isEmpty { data["userEnteredFormat"] = format }
        return (data, fields)
    }

    private static func find(_ needle: [UInt16], in hay: [UInt16], from: Int) -> Int? {
        guard !needle.isEmpty, needle.count <= hay.count, from <= hay.count - needle.count else { return nil }
        for i in from...(hay.count - needle.count) where Array(hay[i..<(i + needle.count)]) == needle { return i }
        return nil
    }

    static func userValue(_ value: Any) -> [String: Any] {
        switch value {
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): return ["boolValue": n.boolValue]
        case let n as NSNumber: return ["numberValue": n.doubleValue]
        case let s as String where s.hasPrefix("="): return ["formulaValue": s]
        case let s as String: return ["stringValue": s]
        case is NSNull: return [:]
        default: return ["stringValue": "\(value)"]
        }
    }

    private static func color(_ hex: String) -> [String: Double]? {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = Int(h, radix: 16) else { return nil }
        return ["red": Double((v >> 16) & 255) / 255, "green": Double((v >> 8) & 255) / 255, "blue": Double(v & 255) / 255]
    }

    /// The touched ranges as they are now: value or formula, link, inline
    /// links and note per cell.
    static func read(spreadsheet: String, ranges: [String]) async throws -> String {
        var parts = URLComponents(string: "https://sheets.googleapis.com/v4/spreadsheets/\(spreadsheet)")!
        parts.queryItems = ranges.map { URLQueryItem(name: "ranges", value: $0) } + [
            URLQueryItem(name: "includeGridData", value: "true"),
            URLQueryItem(name: "fields", value: "sheets(properties.title,data(startRow,startColumn,rowData.values("
                + "formattedValue,userEnteredValue.formulaValue,hyperlink,userEnteredFormat.textFormat.link,note,"
                + "textFormatRuns(startIndex,format.link))))"),
        ]
        let data = try await ConnectorProxy.send(connector: SheetsPatchTool.connector, method: "GET", url: parts.url!)
        var lines: [String] = []
        for sheet in (data["sheets"] as? [[String: Any]]) ?? [] {
            let title = ((sheet["properties"] as? [String: Any])?["title"] as? String) ?? ""
            for block in (sheet["data"] as? [[String: Any]]) ?? [] {
                let r0 = (block["startRow"] as? Int) ?? 0, c0 = (block["startColumn"] as? Int) ?? 0
                for (r, row) in ((block["rowData"] as? [[String: Any]]) ?? []).enumerated() {
                    for (c, value) in ((row["values"] as? [[String: Any]]) ?? []).enumerated() {
                        let name = A1Range.quoted(title) + "!" + A1Range.columnLetters(c0 + c) + String(r0 + r + 1)
                        var shown = ((value["userEnteredValue"] as? [String: Any])?["formulaValue"] as? String)
                            ?? (value["formattedValue"] as? String) ?? ""
                        if shown.count > 300 { shown = shown.prefix(300) + "…" }
                        var line = "\(name) = \(shown.replacingOccurrences(of: "\n", with: "⏎"))"
                        let cellLink = (((value["userEnteredFormat"] as? [String: Any])?["textFormat"] as? [String: Any])?["link"] as? [String: Any])?["uri"] as? String
                        if let link = cellLink ?? (value["hyperlink"] as? String) { line += " | link: \(link)" }
                        let linked = ((value["textFormatRuns"] as? [[String: Any]]) ?? [])
                            .compactMap { (($0["format"] as? [String: Any])?["link"] as? [String: Any])?["uri"] as? String }
                        if !linked.isEmpty { line += " | inline links: \(linked.joined(separator: ", "))" }
                        if let note = value["note"] as? String, !note.isEmpty { line += " | note: \(note.prefix(200))" }
                        lines.append(line)
                        if lines.count >= 80 { return lines.joined(separator: "\n") + "\n…" }
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

struct SheetsPatchTool: NotchTool {
    static let connector = "googlesheets"
    static let toolName = "sheets_patch"
    let name = SheetsPatchTool.toolName
    let description = """
    Changes a Google Sheet in one request and returns the changed cells as they \
    now read, so no separate read-back is needed. In one call: cell values and \
    formulas, a link on the whole cell, links on words inside the cell's text, \
    notes, text and cell formats, row heights and column widths. Send only the \
    cells that change. Writing a value drops the cell's old inline links unless \
    links is given again.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "spreadsheet_id": ["type": "string", "description": "The spreadsheet's id or URL."],
            "sheet": ["type": "string", "description": "Sheet title used when a range names none. Default: the first sheet."],
            "cells": [
                "type": "array",
                "description": "One entry per cell.",
                "items": [
                    "type": "object",
                    "properties": [
                        "cell": ["type": "string", "description": "One cell, e.g. Sheet1!C4 or C4."],
                        "value": ["description": "Text, number, boolean, or a formula starting with =."],
                        "link": ["type": "string", "description": "Link for the whole cell; \"\" removes it."],
                        "links": [
                            "type": "array",
                            "description": "Links on parts of value: each text must appear in value.",
                            "items": ["type": "object",
                                      "properties": ["text": ["type": "string"], "url": ["type": "string"]],
                                      "required": ["text", "url"]],
                        ],
                        "note": ["type": "string", "description": "The cell's note; \"\" clears it."],
                        "format": [
                            "type": "object",
                            "properties": [
                                "bold": ["type": "boolean"], "italic": ["type": "boolean"],
                                "underline": ["type": "boolean"], "strikethrough": ["type": "boolean"],
                                "font_size": ["type": "integer"], "font_family": ["type": "string"],
                                "text_color": ["type": "string", "description": "#RRGGBB"],
                                "background": ["type": "string", "description": "#RRGGBB"],
                                "align": ["type": "string", "enum": ["LEFT", "CENTER", "RIGHT"]],
                                "valign": ["type": "string", "enum": ["TOP", "MIDDLE", "BOTTOM"]],
                                "wrap": ["type": "boolean"],
                            ],
                        ],
                    ],
                    "required": ["cell"],
                ],
            ],
            "blocks": [
                "type": "array",
                "description": "Plain values for a rectangle: range is its top-left cell, values its rows.",
                "items": ["type": "object",
                          "properties": ["range": ["type": "string"],
                                         "values": ["type": "array", "items": ["type": "array", "items": [:]]]],
                          "required": ["range", "values"]],
            ],
            "rows": [
                "type": "array",
                "items": ["type": "object",
                          "properties": ["sheet": ["type": "string"], "from": ["type": "integer"],
                                         "to": ["type": "integer"], "height": ["type": "integer"]],
                          "required": ["from", "height"]],
                "description": "Row heights in pixels; from/to are row numbers.",
            ],
            "columns": [
                "type": "array",
                "items": ["type": "object",
                          "properties": ["sheet": ["type": "string"], "from": ["type": "string"],
                                         "to": ["type": "string"], "width": ["type": "integer"]],
                          "required": ["from", "width"]],
                "description": "Column widths in pixels; from/to are letters.",
            ],
            "read_back": ["type": "boolean", "description": "Default true."],
        ],
        "required": ["spreadsheet_id"],
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        let result = try await SheetsPatch.apply(input)
        var out = "Applied \(result.requests) change(s) in one request."
        if !result.readBack.isEmpty { out += " The cells now read:\n" + result.readBack }
        return out
    }
}

// MARK: - Place images

/// Finds a photo of a place on Wikimedia Commons (or the photo of its
/// Wikipedia article) and returns a link that `=IMAGE()` in Sheets and
/// Markdown both load. Image runs on 2026-12-02/03 had the model write
/// screenshot, download and upload scripts in every task and `sleep` while
/// they ran: 9 tasks, about 7,000 s.
enum PlaceImages {
    struct Found: Sendable {
        let url: String
        let width: Int
        let height: Int
        let title: String
        let page: String
        let license: String
        let matched: Bool
    }

    static let userAgent = "Notchi/1.0 (https://notch.website; place_image)"

    /// Why one place has no image. The tool reports it per place, so the
    /// model does not write its own Commons scripts to find out.
    enum Miss: Sendable {
        case notFound
        case rateLimited
        case unreachable(String)
        case invalidURL(String)
    }

    enum Outcome: Sendable {
        case found(Found)
        case missed(Miss)
    }

    /// One answer from a Wikimedia API.
    private enum Fetch {
        case ok([String: Any])
        case rateLimited
        case failed(String)
    }

    /// Commons first, then the place's Wikipedia article in each of its
    /// scripts and English, then its Wikidata item's image. A source that
    /// rate-limits or fails does not stop the next one; the miss reported is
    /// the most specific one seen.
    static func find(_ query: String, near: String?, width: Int) async -> Outcome {
        let full = [query, near].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
        var trouble: Miss?
        func note(_ fetch: Fetch?) {
            switch fetch {
            case .rateLimited?: trouble = .rateLimited
            case .failed(let why)?: if trouble == nil { trouble = .unreachable(why) }
            default: break
            }
        }
        var loose: Found?
        let first = await commons(full, tokens: tokens(query), width: width)
        note(first.fetch)
        if let hit = first.found {
            if hit.matched { return .found(hit) }
            loose = hit
        }
        for lang in languages(for: query) {
            let wiki = await wikipedia(query, lang: lang, width: width)
            note(wiki.fetch)
            if let hit = wiki.found { return .found(hit) }
        }
        if near != nil {
            let bare = await commons(query, tokens: tokens(query), width: width)
            note(bare.fetch)
            if let hit = bare.found, hit.matched { return .found(hit) }
        }
        let data = await wikidata(query, lang: languages(for: query).first ?? "en", width: width)
        note(data.fetch)
        if let hit = data.found { return .found(hit) }
        if let loose { return .found(loose) }
        return .missed(trouble ?? .notFound)
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 }
    }

    private static func languages(for text: String) -> [String] {
        var out: [String] = []
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xAC00...0xD7AF: if !out.contains("ko") { out.append("ko") }
            case 0x3040...0x30FF: if !out.contains("ja") { out.append("ja") }
            case 0x4E00...0x9FFF: if !out.contains("zh") { out.append("zh") }
            default: break
            }
        }
        return out + ["en"]
    }

    /// A GET with up to three tries: 429 and 503 wait for Retry-After
    /// (at most 8 s) or 1, 2 s, a network error waits 1 s.
    private static func get(_ url: URL) async -> Fetch {
        var last: Fetch = .failed("no answer")
        for attempt in 0..<3 {
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await ProxyConfig.urlSession.data(for: req)
                let http = response as? HTTPURLResponse
                let code = http?.statusCode ?? 0
                if code == 200 {
                    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                        return .failed("unreadable answer from \(url.host ?? "")")
                    }
                    return .ok(json)
                }
                if code == 429 || code == 503 {
                    last = .rateLimited
                    let after = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    try? await Task.sleep(nanoseconds: UInt64(min(after ?? Double(1 << attempt), 8) * 1e9))
                    continue
                }
                return .failed("HTTP \(code) from \(url.host ?? "")")
            } catch {
                if Task.isCancelled { return .failed("cancelled") }
                last = .failed(error.localizedDescription)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return last
    }

    private static func commons(_ query: String, tokens: [String], width: Int) async -> (found: Found?, fetch: Fetch?) {
        var parts = URLComponents(string: "https://commons.wikimedia.org/w/api.php")!
        parts.queryItems = [
            .init(name: "action", value: "query"), .init(name: "format", value: "json"),
            .init(name: "generator", value: "search"), .init(name: "gsrnamespace", value: "6"),
            .init(name: "gsrsearch", value: query + " filetype:bitmap"), .init(name: "gsrlimit", value: "15"),
            .init(name: "prop", value: "imageinfo"), .init(name: "iiprop", value: "url|size|mime|extmetadata"),
            .init(name: "iiextmetadatafilter", value: "LicenseShortName"),
            .init(name: "iiurlwidth", value: String(width)),
        ]
        let fetch = await get(parts.url!)
        guard case .ok(let json) = fetch else { return (nil, fetch) }
        guard let pages = (json["query"] as? [String: Any])?["pages"] as? [String: Any] else { return (nil, nil) }
        let penalties = ["logo", "map", "diagram", "icon", "flag", "seal", "plan", "coat of arms", "location",
                         "emblem", "chart", "sign", "symbol", "menu"]
        var best: (score: Double, found: Found)?
        for case let page as [String: Any] in pages.values {
            guard let title = page["title"] as? String,
                  let info = (page["imageinfo"] as? [[String: Any]])?.first,
                  let url = (info["thumburl"] as? String) ?? (info["url"] as? String) else { continue }
            let mime = (info["mime"] as? String) ?? ""
            let w = (info["width"] as? Int) ?? 0, h = (info["height"] as? Int) ?? 0
            guard mime == "image/jpeg" || mime == "image/png" || mime == "image/webp", w > 0, h > 0 else { continue }
            let lower = title.lowercased()
            let hits = tokens.filter { lower.contains($0) }.count
            var score = Double(hits) * 3 + (mime == "image/jpeg" ? 2 : 0) + (w >= 800 ? 1 : 0)
            score += Double(15 - ((page["index"] as? Int) ?? 15)) / 5
            if penalties.contains(where: lower.contains) { score -= 5 }
            let aspect = Double(w) / Double(h)
            if aspect < 0.5 || aspect > 2.5 { score -= 3 }
            let license = ((info["extmetadata"] as? [String: Any])?["LicenseShortName"] as? [String: Any])?["value"] as? String
            let found = Found(url: stable(url), width: (info["thumbwidth"] as? Int) ?? w, height: (info["thumbheight"] as? Int) ?? h,
                              title: title, page: (info["descriptionurl"] as? String) ?? "",
                              license: license ?? "", matched: hits > 0)
            if best == nil || score > best!.score { best = (score, found) }
        }
        guard let best, best.score > 0 else { return (nil, nil) }
        return (best.found, nil)
    }

    private static func wikipedia(_ query: String, lang: String, width: Int) async -> (found: Found?, fetch: Fetch?) {
        var parts = URLComponents(string: "https://\(lang).wikipedia.org/w/api.php")!
        parts.queryItems = [
            .init(name: "action", value: "query"), .init(name: "format", value: "json"),
            .init(name: "generator", value: "search"), .init(name: "gsrsearch", value: query),
            .init(name: "gsrlimit", value: "3"), .init(name: "prop", value: "pageimages"),
            .init(name: "piprop", value: "thumbnail|name"), .init(name: "pithumbsize", value: String(width)),
        ]
        let fetch = await get(parts.url!)
        guard case .ok(let json) = fetch else { return (nil, fetch) }
        guard let pages = (json["query"] as? [String: Any])?["pages"] as? [String: Any] else { return (nil, nil) }
        let ordered = pages.values.compactMap { $0 as? [String: Any] }
            .sorted { (($0["index"] as? Int) ?? 99) < (($1["index"] as? Int) ?? 99) }
        for page in ordered {
            guard let thumb = page["thumbnail"] as? [String: Any], let url = thumb["source"] as? String,
                  url.contains("/wikipedia/commons/"),
                  !url.lowercased().contains(".svg") else { continue }
            let title = (page["title"] as? String) ?? query
            return (Found(url: stable(url), width: (thumb["width"] as? Int) ?? 0, height: (thumb["height"] as? Int) ?? 0,
                          title: "\(lang).wikipedia: \(title)",
                          page: "https://\(lang).wikipedia.org/wiki/" + title.replacingOccurrences(of: " ", with: "_"),
                          license: "Wikimedia Commons", matched: true), nil)
        }
        return (nil, nil)
    }

    /// The image (P18) of the place's Wikidata item, for places whose
    /// article has no lead photo.
    private static func wikidata(_ query: String, lang: String, width: Int) async -> (found: Found?, fetch: Fetch?) {
        var search = URLComponents(string: "https://www.wikidata.org/w/api.php")!
        search.queryItems = [
            .init(name: "action", value: "wbsearchentities"), .init(name: "format", value: "json"),
            .init(name: "search", value: query), .init(name: "language", value: lang),
            .init(name: "uselang", value: lang), .init(name: "limit", value: "3"),
        ]
        let fetch = await get(search.url!)
        guard case .ok(let json) = fetch else { return (nil, fetch) }
        let ids = (json["search"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        for id in ids {
            var claims = URLComponents(string: "https://www.wikidata.org/w/api.php")!
            claims.queryItems = [
                .init(name: "action", value: "wbgetclaims"), .init(name: "format", value: "json"),
                .init(name: "entity", value: id), .init(name: "property", value: "P18"),
            ]
            let answer = await get(claims.url!)
            guard case .ok(let body) = answer else { return (nil, answer) }
            guard let file = (((body["claims"] as? [String: Any])?["P18"] as? [[String: Any]])?.first?["mainsnak"]
                    as? [String: Any]).flatMap({ ($0["datavalue"] as? [String: Any])?["value"] as? String }),
                  !file.lowercased().hasSuffix(".svg") else { continue }
            let name = file.replacingOccurrences(of: " ", with: "_")
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            let url = "https://commons.wikimedia.org/wiki/Special:FilePath/\(encoded)?width=\(width)"
            return (Found(url: url, width: width, height: 0, title: "wikidata \(id): File:\(file)",
                          page: "https://www.wikidata.org/wiki/\(id)", license: "Wikimedia Commons",
                          matched: true), nil)
        }
        return (nil, nil)
    }

    /// The plain upload.wikimedia.org address: Commons now answers with a
    /// `thumb.wikimedia.org` link carrying tracking parameters.
    static func stable(_ url: String) -> String {
        var out = url.replacingOccurrences(of: "://thumb.wikimedia.org/", with: "://upload.wikimedia.org/")
        if let q = out.firstIndex(of: "?") { out = String(out[..<q]) }
        return out
    }

    /// True when the address answers with an image.
    static func loads(_ url: String) async -> Bool {
        guard let u = URL(string: url) else { return false }
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.httpMethod = "HEAD"
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await ProxyConfig.urlSession.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200 && (http.value(forHTTPHeaderField: "Content-Type") ?? "").hasPrefix("image/")
    }
}

struct PlaceImageTool: NotchTool {
    static let toolName = "place_image"
    /// Places looked up at once.
    static let parallel = 6
    let name = PlaceImageTool.toolName
    let description = """
    Finds a real photo of each named place (landmark, street, station, building, \
    shop) on Wikimedia Commons, the place's Wikipedia article or its Wikidata \
    item, checks that it loads, and returns a stable image link plus a ready \
    =IMAGE() formula. Put every place in one call, any number: it batches and \
    retries rate limits itself. With spreadsheet_id and a cell per place, it also \
    writes the formulas (and row heights) into the sheet in the same call. A place \
    with no image comes back with a reason: not_found (no free photo exists; \
    leave the cell empty or say so), rate_limited (call again for those places \
    later), unreachable or invalid_url. Use it instead of screenshots, download \
    scripts or your own Commons queries.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "places": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "The place's name, in its own language or English."],
                        "near": ["type": "string", "description": "City or area, to tell places apart."],
                        "cell": ["type": "string", "description": "Sheet cell for =IMAGE(), e.g. Sheet1!E5."],
                    ],
                    "required": ["query"],
                ],
            ],
            "width": ["type": "integer", "description": "Image width in pixels, 200 to 1600. Default 800."],
            "spreadsheet_id": ["type": "string", "description": "Sheet to write into (needs Google Sheets connected)."],
            "sheet": ["type": "string", "description": "Sheet title for cells that name none."],
            "row_height": ["type": "integer", "description": "Height in pixels for the rows written to."],
        ],
        "required": ["places"],
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        let places = (input["places"] as? [[String: Any]]) ?? []
        guard !places.isEmpty else { return "Error: places needs at least one entry." }
        let width = min(max((input["width"] as? NSNumber)?.intValue ?? 800, 200), 1600)
        // Any number of places, Self.parallel at a time, so a long list does
        // not set off Wikimedia's rate limit.
        let results: [(Int, PlaceImages.Outcome)] = await withTaskGroup(of: (Int, PlaceImages.Outcome).self) { group in
            func lookup(_ i: Int) -> @Sendable () async -> (Int, PlaceImages.Outcome) {
                let query = (places[i]["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let near = places[i]["near"] as? String
                return {
                    guard !query.isEmpty else { return (i, .missed(.notFound)) }
                    let outcome = await PlaceImages.find(query, near: near, width: width)
                    if case .found(let hit) = outcome, !(await PlaceImages.loads(hit.url)) {
                        return (i, .missed(.invalidURL(hit.url)))
                    }
                    return (i, outcome)
                }
            }
            var next = 0
            while next < min(Self.parallel, places.count) { group.addTask(operation: lookup(next)); next += 1 }
            var out: [(Int, PlaceImages.Outcome)] = []
            for await item in group {
                out.append(item)
                if next < places.count { group.addTask(operation: lookup(next)); next += 1 }
            }
            return out.sorted { $0.0 < $1.0 }
        }
        var lines: [String] = []
        var cells: [[String: Any]] = []
        var rows: [[String: Any]] = []
        var misses: [String: Int] = [:]
        let rowHeight = (input["row_height"] as? NSNumber)?.intValue
        for (i, outcome) in results {
            let query = places[i]["query"] as? String ?? ""
            let hit: PlaceImages.Found
            switch outcome {
            case .found(let found): hit = found
            case .missed(let miss):
                let (code, text): (String, String)
                switch miss {
                case .notFound:
                    (code, text) = ("not_found", "no free photo on Wikimedia Commons, Wikipedia or Wikidata")
                case .rateLimited:
                    (code, text) = ("rate_limited", "Wikimedia kept answering 429 after three tries; call again for this place later")
                case .unreachable(let why):
                    (code, text) = ("unreachable", "Wikimedia could not be reached: \(why)")
                case .invalidURL(let url):
                    (code, text) = ("invalid_url", "found \(url) but it does not load as an image")
                }
                misses[code, default: 0] += 1
                lines.append("\(query): \(code), \(text).")
                continue
            }
            let formula = "=IMAGE(\"\(hit.url)\")"
            var line = "\(query): \(hit.url) ("
            if hit.height > 0 { line += "\(hit.width)×\(hit.height), " }
            line += hit.title
            if !hit.license.isEmpty { line += ", \(hit.license)" }
            line += ") formula: \(formula)"
            if !hit.matched { line += " [the file's title does not name the place; check it is the right one]" }
            lines.append(line)
            if let cell = places[i]["cell"] as? String {
                cells.append(["cell": cell, "value": formula])
                if let rowHeight, let range = A1Range(cell, defaultSheet: nil), let row = range.startRow {
                    var entry: [String: Any] = ["from": row + 1, "height": rowHeight]
                    if let sheet = range.sheet { entry["sheet"] = sheet }
                    rows.append(entry)
                }
            }
        }
        if !misses.isEmpty {
            let found = results.count - misses.values.reduce(0, +)
            let summary = misses.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
            lines.insert("\(found) of \(results.count) found; \(summary).", at: 0)
        }
        if let id = input["spreadsheet_id"] as? String, !id.isEmpty, !cells.isEmpty {
            var patch: [String: Any] = ["spreadsheet_id": id, "cells": cells, "read_back": false]
            if let sheet = input["sheet"] { patch["sheet"] = sheet }
            if !rows.isEmpty { patch["rows"] = rows }
            do {
                let result = try await SheetsPatch.apply(patch)
                lines.append("Wrote \(cells.count) image formula(s) to the sheet in one request (\(result.requests) change(s)).")
            } catch {
                lines.append("Not written to the sheet: \(error.localizedDescription)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
