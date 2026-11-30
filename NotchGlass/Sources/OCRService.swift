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
    static func recognizeWithNotchi(at url: URL) -> Result {
        let token = APIKeyStore.stored(for: .nono)
        guard !token.isEmpty else { return .failed("no-token") }
        guard let prepared = imageDataWithMime(at: url) else {
            return .failed("unreadable-image")
        }
        return callNotchiOCR(imageData: prepared.data, mimeType: prepared.mimeType, token: token)
    }

    /// Runs OCR via Notchi's official gateway on an in-memory `CGImage`.
    static func recognizeWithNotchi(in image: CGImage) -> Result {
        let token = APIKeyStore.stored(for: .nono)
        guard !token.isEmpty else { return .failed("no-token") }
        guard let data = encodeJPEG(image) else {
            return .failed("encode-failed")
        }
        return callNotchiOCR(imageData: data, mimeType: "image/jpeg", token: token)
    }

    /// Runs Google Cloud Vision OCR on an image file when Google OCR is active.
    static func recognizeWithGoogle(at url: URL) -> Result {
        guard let apiKey = APIKeyStore.currentGoogleOCRKey() else {
            return .failed("no-api-key")
        }
        guard let prepared = imageDataWithMime(at: url) else {
            return .failed("unreadable-image")
        }
        return callGoogleVision(imageData: prepared.data, apiKey: apiKey)
    }

    /// Runs Google Cloud Vision OCR on an in-memory `CGImage` when Google OCR is active.
    static func recognizeWithGoogle(in image: CGImage) -> Result {
        guard let apiKey = APIKeyStore.currentGoogleOCRKey() else {
            return .failed("no-api-key")
        }
        guard let data = encodeJPEG(image) else {
            return .failed("encode-failed")
        }
        return callGoogleVision(imageData: data, apiKey: apiKey)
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

    private static func callNotchiOCR(imageData: Data, mimeType: String, token: String) -> Result {
        guard !Thread.isMainThread else {
            return .failed("main-thread")
        }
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

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        var transportError: Error?

        let task = ProxyConfig.urlSession.dataTask(with: request) { data, response, error in
            responseData = data
            httpResponse = response as? HTTPURLResponse
            transportError = error
            semaphore.signal()
        }
        task.resume()

        if semaphore.wait(timeout: .now() + timeout + 1) == .timedOut {
            task.cancel()
            recordFailure("timeout", provider: "OCR/Notchi")
            return .failed("timeout")
        }

        if let transportError {
            recordFailure("transport", provider: "OCR/Notchi", error: transportError)
            return .failed(transportError.localizedDescription)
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

    private static func callGoogleVision(imageData: Data, apiKey: String) -> Result {
        guard !Thread.isMainThread else {
            return .failed("main-thread")
        }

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

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        var transportError: Error?

        let task = ProxyConfig.urlSession.dataTask(with: request) { data, response, error in
            responseData = data
            httpResponse = response as? HTTPURLResponse
            transportError = error
            semaphore.signal()
        }
        task.resume()

        if semaphore.wait(timeout: .now() + timeout + 1) == .timedOut {
            task.cancel()
            recordFailure("timeout")
            return .failed("timeout")
        }

        if let transportError {
            recordFailure("transport", error: transportError)
            return .failed(transportError.localizedDescription)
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
