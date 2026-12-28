import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Cloud OCR client supporting:
/// - **Notchi** (`POST /v1/ocr`, Cloudflare Workers AI `@cf/moondream/moondream3.1-9B-A2B`)
/// - **Google Cloud Vision** (`DOCUMENT_TEXT_DETECTION`, BYOK API key)
/// Callers fall back to macOS on-device Vision OCR whenever no backend is
/// configured or the remote request fails.
enum OCRService {

    enum Result {
        /// Remote OCR succeeded; `nil` means the image contained no readable text.
        case ok(String?)
        /// Remote OCR could not complete; caller should fall back to local Vision.
        case failed(String)
    }

    private static let googleEndpoint = URL(string: "https://vision.googleapis.com/v1/images:annotate")!
    private static let timeout: TimeInterval = 25
    private static let maxDirectBytes = 8 * 1024 * 1024
    private static let directExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "webp", "tif", "tiff",
    ]

    /// Runs OCR via Notchi's official gateway (`POST /v1/ocr`).
    static func recognizeWithNotchi(at url: URL) async -> Result {
        let token = APIKeyStore.stored(for: .nono)
        guard !token.isEmpty else { return .failed("no-token") }
        guard let prepared = imageDataWithMime(at: url) else {
            return .failed("unreadable-image")
        }
        return await callNotchiOCR(imageData: prepared.data, mimeType: prepared.mimeType, token: token)
    }

    /// Runs OCR via Notchi's official gateway on an in-memory `CGImage`.
    static func recognizeWithNotchi(in image: CGImage) async -> Result {
        let token = APIKeyStore.stored(for: .nono)
        guard !token.isEmpty else { return .failed("no-token") }
        guard let data = encodeJPEG(image) else {
            return .failed("encode-failed")
        }
        return await callNotchiOCR(imageData: data, mimeType: "image/jpeg", token: token)
    }

    /// Runs Google Cloud Vision OCR on an image file when Google OCR is active.
    static func recognizeWithGoogle(at url: URL) async -> Result {
        guard let apiKey = APIKeyStore.currentGoogleOCRKey() else {
            return .failed("no-api-key")
        }
        guard let prepared = imageDataWithMime(at: url) else {
            return .failed("unreadable-image")
        }
        return await callGoogleVision(imageData: prepared.data, apiKey: apiKey)
    }

    /// Runs Google Cloud Vision OCR on an in-memory `CGImage` when Google OCR is active.
    static func recognizeWithGoogle(in image: CGImage) async -> Result {
        guard let apiKey = APIKeyStore.currentGoogleOCRKey() else {
            return .failed("no-api-key")
        }
        guard let data = encodeJPEG(image) else {
            return .failed("encode-failed")
        }
        return await callGoogleVision(imageData: data, apiKey: apiKey)
    }

    // MARK: - Image preparation

    private static func imageDataWithMime(at url: URL) -> (data: Data, mimeType: String)? {
        let ext = url.pathExtension.lowercased()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if directExtensions.contains(ext), size > 0, size <= maxDirectBytes,
           let raw = try? Data(contentsOf: url) {
            return (raw, mimeType(for: ext))
        }
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let encoded = encodeJPEG(cgImage) else {
            return nil
        }
        return (encoded, "image/jpeg")
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "png":         return "image/png"
        case "gif":         return "image/gif"
        case "bmp":         return "image/bmp"
        case "webp":        return "image/webp"
        case "tif", "tiff": return "image/tiff"
        default:            return "image/jpeg"
        }
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Notchi Gateway OCR (Workers AI Moondream 3.1)

    private static var notchiOCREndpoint: URL? {
        let endpoint = Provider.nonoEndpoint
        let base: String
        if let range = endpoint.range(of: "/chat/completions", options: .backwards) {
            base = String(endpoint[endpoint.startIndex..<range.lowerBound])
        } else {
            base = endpoint
        }
        return URL(string: "\(base)/ocr")
    }

    private static func callNotchiOCR(imageData: Data, mimeType: String, token: String) async -> Result {
        guard let url = notchiOCREndpoint else {
            return .failed("bad-endpoint")
        }

        let dataURI = "data:\(mimeType);base64,\(imageData.base64EncodedString())"
        guard let body = try? JSONSerialization.data(withJSONObject: ["image": dataURI]) else {
            return .failed("json-encode")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        let responseData: Data?
        let httpResponse: HTTPURLResponse?
        do {
            let (data, response) = try await RequestAudit.shared.data(for: request, as: .ocr)
            responseData = data
            httpResponse = response as? HTTPURLResponse
        } catch {
            if (error as? URLError)?.code == .timedOut {
                recordFailure("timeout", provider: "OCR/Notchi")
                return .failed("timeout")
            }
            recordFailure("transport", provider: "OCR/Notchi", error: error)
            return .failed(error.localizedDescription)
        }

        let status = httpResponse?.statusCode ?? 0
        guard (200..<300).contains(status), let data = responseData else {
            let reason = parseAPIError(from: responseData) ?? "HTTP \(status)"
            recordFailure("http-error", provider: "OCR/Notchi", status: status)
            return .failed(reason)
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["text"] as? String else {
            recordFailure("invalid-response", provider: "OCR/Notchi")
            return .failed("invalid-response")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return .ok(trimmed.isEmpty ? nil : trimmed)
    }

    // MARK: - Google Cloud Vision REST API

    private static func callGoogleVision(imageData: Data, apiKey: String) async -> Result {

        let payload: [String: Any] = [
            "requests": [
                [
                    "image": ["content": imageData.base64EncodedString()],
                    "features": [["type": "DOCUMENT_TEXT_DETECTION"]],
                ]
            ]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failed("json-encode")
        }

        var request = URLRequest(url: googleEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        request.httpBody = body

        let responseData: Data?
        let httpResponse: HTTPURLResponse?
        do {
            let (data, response) = try await RequestAudit.shared.data(for: request, as: .ocr)
            responseData = data
            httpResponse = response as? HTTPURLResponse
        } catch {
            if (error as? URLError)?.code == .timedOut {
                recordFailure("timeout")
                return .failed("timeout")
            }
            recordFailure("transport", error: error)
            return .failed(error.localizedDescription)
        }

        let status = httpResponse?.statusCode ?? 0
        guard (200..<300).contains(status), let data = responseData else {
            let reason = parseAPIError(from: responseData) ?? "HTTP \(status)"
            recordFailure("http-error", status: status)
            return .failed(reason)
        }

        return parseResponse(data)
    }

    private static func parseResponse(_ data: Data) -> Result {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responses = root["responses"] as? [[String: Any]],
              let first = responses.first else {
            recordFailure("invalid-response")
            return .failed("invalid-response")
        }

        if let err = first["error"] as? [String: Any] {
            let message = (err["message"] as? String) ?? "API error"
            recordFailure(message)
            return .failed(message)
        }

        if let full = first["fullTextAnnotation"] as? [String: Any],
           let text = full["text"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .ok(trimmed.isEmpty ? nil : trimmed)
        }

        if let annotations = first["textAnnotations"] as? [[String: Any]],
           let firstAnnotation = annotations.first,
           let desc = firstAnnotation["description"] as? String {
            let trimmed = desc.trimmingCharacters(in: .whitespacesAndNewlines)
            return .ok(trimmed.isEmpty ? nil : trimmed)
        }

        return .ok(nil)
    }

    private static func parseAPIError(from data: Data?) -> String? {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = root["error"] as? [String: Any],
              let message = err["message"] as? String,
              !message.isEmpty else {
            return nil
        }
        return message
    }

    private static func recordFailure(_ kind: String, provider: String = "OCR/Google", status: Int? = nil, error: Error? = nil) {
        DiagnosticsLog.shared.record(
            provider: provider,
            status: status,
            kind: kind,
            error: error
        )
    }
}

/// `ocr`: extracts text verbatim from an image or scanned PDF using the
/// configured cloud OCR backend (Notchi Moondream 3.1 or BYOK Google Cloud
/// Vision) with macOS on-device Vision as fallback.
struct OCRTool: VisualTool {
    static let toolName = "ocr"
    /// Whether the answering model takes pictures (`look`).
    var canSee = false
    let name = toolName
    let description = """
    Extracts text verbatim from an image or scanned PDF using Notchi's OCR \
    service (cloud OCR with on-device Vision fallback). Pass a local file `path` \
    on this Mac (image or PDF), a public `http(s)` image `url`, or \
    `clipboard=true` to read an image currently on the macOS clipboard. With \
    `path` and `look=true` you get the picture itself instead of its text: use \
    it to see a picture from earlier in the conversation again.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "path": [
                "type": "string",
                "description": "Local image or PDF path on this Mac, e.g. ~/Desktop/screenshot.png or ~/Downloads/scan.pdf.",
            ],
            "url": [
                "type": "string",
                "description": "Public http(s) URL of an image to download and recognize.",
            ],
            "clipboard": [
                "type": "boolean",
                "description": "Set true to recognize text from an image currently on the macOS clipboard.",
            ],
            "look": [
                "type": "boolean",
                "description": "With path: return the picture itself, not its text.",
            ],
        ],
    ]

    private static let maxDownloadBytes = 12 * 1024 * 1024
    private static let textLimit = 200_000

    func runVisual(_ input: [String: Any]) async throws -> (text: String, images: [ChatImage]) {
        let look = (input["look"] as? Bool) ?? ((input["look"] as? NSNumber)?.boolValue ?? false)
        let rawPath = (input["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard look, canSee, !rawPath.isEmpty else { return (try await execute(input), []) }
        guard let url = FilePaths.resolve(rawPath) else {
            return ("Error: that path holds credentials and cannot be read.", [])
        }
        let jpeg = await Task.detached(priority: .userInitiated) {
            NSImage(contentsOf: url).flatMap { NotchModel.encodeJPEGForVision($0) }
        }.value
        guard let jpeg else { return ("Error: there is no picture that opens at \(rawPath).", []) }
        return ("The picture at \(rawPath) follows.",
                [ChatImage(base64: jpeg.base64EncodedString(), mediaType: "image/jpeg")])
    }

    func execute(_ input: [String: Any]) async throws -> String {
        let rawPath = (input["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawURL = (input["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useClipboard = (input["clipboard"] as? Bool) ?? ((input["clipboard"] as? NSNumber)?.boolValue ?? false)

        if !rawPath.isEmpty {
            return await recognizeLocalFile(rawPath)
        }
        if !rawURL.isEmpty {
            return await recognizeRemoteImage(rawURL)
        }
        if useClipboard {
            return await recognizeClipboardImage()
        }
        return "Error: pass path, url, or clipboard=true."
    }

    private func recognizeLocalFile(_ rawPath: String) async -> String {
        guard let url = FilePaths.resolve(rawPath) else {
            return "Error: that path holds credentials and cannot be read."
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return "Error: there is no file at \(rawPath)."
        }
        if isDir.boolValue {
            return "Error: \(rawPath) is a folder, not an image or PDF."
        }
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .pdf) == true {
            let text = await Task.detached(priority: .userInitiated) {
                await NotchModel.pdfText(url)
            }.value
            guard let text, !text.isEmpty else {
                return "No text found in \(url.lastPathComponent)."
            }
            return Self.clipped(text)
        }
        let isImage = type?.conforms(to: .image) == true || NSImage(contentsOf: url) != nil
        guard isImage else {
            return "Error: \(url.lastPathComponent) is not an image or PDF."
        }
        let text = await Task.detached(priority: .userInitiated) {
            await NotchModel.recognizedText(at: url)
        }.value
        guard let text, !text.isEmpty else {
            return "No text found in \(url.lastPathComponent)."
        }
        return Self.clipped(text)
    }

    private func recognizeRemoteImage(_ rawURL: String) async -> String {
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "Error: url must be a valid http(s) URL."
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await ProxyConfig.urlSession.data(for: request)
        } catch {
            return "Error: could not download image (\(error.localizedDescription))."
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return "Error: image URL returned HTTP \(http.statusCode)."
        }
        guard !data.isEmpty else {
            return "Error: image URL returned an empty response."
        }
        guard data.count <= Self.maxDownloadBytes else {
            return "Error: image exceeds the 12 MB size limit."
        }
        let ext = Self.inferredExtension(mimeType: response.mimeType, url: url)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchi-ocr-\(UUID().uuidString).\(ext)")
        do {
            try data.write(to: tempURL, options: .atomic)
        } catch {
            return "Error: could not stage downloaded image (\(error.localizedDescription))."
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard NSImage(data: data) != nil || UTType(filenameExtension: ext)?.conforms(to: .image) == true else {
            return "Error: URL did not return a readable image."
        }
        let text = await Task.detached(priority: .userInitiated) {
            await NotchModel.recognizedText(at: tempURL)
        }.value
        guard let text, !text.isEmpty else {
            return "No text found in that image."
        }
        return Self.clipped(text)
    }

    private func recognizeClipboardImage() async -> String {
        enum ClipboardImage {
            case cgImage(CGImage)
            case fileURL(URL)
        }
        let item: ClipboardImage? = await MainActor.run {
            let pb = NSPasteboard.general
            if let image = NSImage(pasteboard: pb),
               let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return .cgImage(cg)
            }
            if let urls = pb.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL],
               let first = urls.first {
                let type = UTType(filenameExtension: first.pathExtension)
                if type?.conforms(to: .image) == true {
                    return .fileURL(first)
                }
            }
            return nil
        }
        guard let item else {
            return "No image found on the clipboard."
        }
        let text: String? = await Task.detached(priority: .userInitiated) {
            switch item {
            case .cgImage(let cg): return await NotchModel.recognizedText(in: cg)
            case .fileURL(let url): return await NotchModel.recognizedText(at: url)
            }
        }.value
        guard let text, !text.isEmpty else {
            return "No text found in the clipboard image."
        }
        return Self.clipped(text)
    }

    private static func inferredExtension(mimeType: String?, url: URL) -> String {
        if let mime = mimeType?.lowercased() {
            if mime.contains("png") { return "png" }
            if mime.contains("webp") { return "webp" }
            if mime.contains("gif") { return "gif" }
            if mime.contains("tiff") { return "tiff" }
            if mime.contains("bmp") { return "bmp" }
            if mime.contains("heic") { return "heic" }
            if mime.contains("jpeg") || mime.contains("jpg") { return "jpg" }
        }
        let ext = url.pathExtension.lowercased()
        let allowed: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "webp", "tif", "tiff", "heic"]
        return allowed.contains(ext) ? ext : "jpg"
    }

    private static func clipped(_ text: String) -> String {
        guard text.count > textLimit else { return text }
        return String(text.prefix(textLimit)) + "\n…(OCR text truncated)"
    }
}
