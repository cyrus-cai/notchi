import AVFoundation
import Speech
import SwiftUI

/// Real-time dictation into the composer.
///
/// Engine selection (`APIKeyStore.preferredVoiceBackend`):
/// - `.notchi` (default): streams 16 kHz mono PCM16 audio over WebSocket to
///   Notchi's official gateway (`wss://api.notch.website/v1/voice/listen`),
///   which proxies to Deepgram Nova-3 Multilingual (`language=multi`, free).
///   Falls back to Apple `SFSpeechRecognizer` if no Notchi account token is
///   available.
/// - `.system`: Apple `SFSpeechRecognizer` fed from `AVAudioEngine`, on-device
///   when the system language supports it.
@MainActor
final class VoiceInput: ObservableObject {
    static let shared = VoiceInput()

    @Published private(set) var isRecording = false
    @Published private(set) var isTranscribing = false

    private enum ActiveBackend {
        case notchi(NotchiVoiceSession)
        case apple
    }

    /// Used only on `audioQueue`. The first `inputNode` access waits on an XPC
    /// reply from the audio component registrar; on the main thread that froze
    /// the whole UI for over 2 s.
    private let engine = AVAudioEngine()
    private let audioQueue = DispatchQueue(label: "notchi.voice-input.audio", qos: .userInitiated)
    private var isStarting = false
    private var activeBackend: ActiveBackend?

    // Apple SFSpeechRecognizer state
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    /// Auto-stop dictation if no new transcript arrives for this many seconds.
    private static let inactivityTimeoutSeconds: UInt64 = 15
    private var inactivityTask: Task<Void, Never>?
    private var lastTranscript = ""

    /// The composer text before the current uncommitted interim phrase.
    /// Re-anchored to `model.text` whenever the user manually edits or deletes text.
    private var committedBase = ""
    /// The last string written by `VoiceInput` into `model.text`, used to detect
    /// user manual edits/deletions between dictation updates.
    private var lastWrittenText = ""
    private weak var model: NotchModel?

    private func resetInactivityTimer() {
        inactivityTask?.cancel()
        inactivityTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.inactivityTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self, self.isRecording else { return }
            NSLog("[VoiceInput] stopping after \(Self.inactivityTimeoutSeconds)s of inactivity")
            self.stop()
        }
    }

    private func cancelInactivityTimer() {
        inactivityTask?.cancel()
        inactivityTask = nil
    }

    func toggle(into model: NotchModel) {
        if isRecording {
            stop()
        } else if !isTranscribing {
            Task { await start(into: model) }
        }
    }

    func start(into model: NotchModel) async {
        guard !isRecording, !isStarting, !isTranscribing else { return }
        isStarting = true
        defer { isStarting = false }

        if APIKeyStore.preferredVoiceBackend == .notchi {
            let token = APIKeyStore.stored(for: .nono)
            if !token.isEmpty, let url = Self.notchiVoiceEndpoint {
                await startNotchiVoice(url: url, token: token, into: model)
                return
            }
            NSLog("[VoiceInput] no Notchi account token, falling back to macOS speech")
        }

        await startAppleSpeech(into: model)
    }

    func stop() {
        guard isRecording, let backend = activeBackend else { return }
        switch backend {
        case .notchi(let session):
            stopNotchiVoice(session: session)
        case .apple:
            stopAppleSpeech()
        }
    }

    // MARK: - Notchi Gateway Voice (Deepgram Nova-3 via /v1/voice/listen)

    private static var notchiVoiceEndpoint: URL? {
        let endpoint = Provider.nonoEndpoint
        let base: String
        if let range = endpoint.range(of: "/chat/completions", options: .backwards) {
            base = String(endpoint[endpoint.startIndex..<range.lowerBound])
        } else {
            base = endpoint
        }
        let wsBase: String
        if base.hasPrefix("https://") {
            wsBase = "wss://" + base.dropFirst("https://".count)
        } else if base.hasPrefix("http://") {
            wsBase = "ws://" + base.dropFirst("http://".count)
        } else {
            wsBase = base
        }
        var components = URLComponents(string: "\(wsBase)/voice/listen")
        components?.queryItems = [
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
        ]
        return components?.url
    }

    private func startNotchiVoice(url: URL, token: String, into model: NotchModel) async {
        guard await Self.authorizeMicrophone() else {
            NSLog("[VoiceInput] microphone not authorized")
            return
        }

        // Play start cue immediately so feedback is instant and precedes mic capture.
        MessageTone.playDictation(MessageTone.dictationStart)

        let current = model.text
        self.committedBase = current
        self.lastWrittenText = current

        let session = NotchiVoiceSession(url: url, bearerToken: token) { [weak self, weak model] newFinal, interim in
            Task { @MainActor in
                guard let self, let model else { return }
                let hasFinal = !(newFinal?.isEmpty ?? true)
                let hasInterim = !interim.isEmpty
                guard hasFinal || hasInterim else { return }

                // If the user manually edited or deleted text in the composer,
                // respect their edit and anchor subsequent dictation to it.
                if model.text != self.lastWrittenText {
                    self.committedBase = model.text
                }

                if let newFinal, !newFinal.isEmpty {
                    self.committedBase = Self.joinText(self.committedBase, newFinal)
                }

                let nextText = hasInterim
                    ? Self.joinText(self.committedBase, interim)
                    : self.committedBase

                model.text = nextText
                self.lastWrittenText = nextText

                let signature = "\(newFinal ?? "")|\(interim)"
                if signature != self.lastTranscript {
                    self.lastTranscript = signature
                    if self.isRecording { self.resetInactivityTimer() }
                }
            }
        } onClosed: { [weak self] closedSession, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    NSLog("[VoiceInput] Notchi voice stream ended: \(error.localizedDescription)")
                }
                if case .notchi(let currentSession) = self.activeBackend, currentSession === closedSession {
                    self.stopNotchiVoice(session: closedSession, sendClose: false)
                }
            }
        }
        session.start()

        let engine = engine
        let started: Bool = await withCheckedContinuation { continuation in
            audioQueue.async {
                let input = engine.inputNode
                let inputFormat = input.outputFormat(forBus: 0)
                guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                       sampleRate: 16_000,
                                                       channels: 1,
                                                       interleaved: true),
                      let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
                else {
                    NSLog("[VoiceInput] failed to create 16 kHz PCM16 converter from \(inputFormat)")
                    continuation.resume(returning: false)
                    return
                }

                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
                    if let pcmData = PCM16Converter.convert(buffer: buffer, converter: converter, targetFormat: targetFormat) {
                        session.sendAudio(pcmData)
                    }
                }
                engine.prepare()
                do {
                    try engine.start()
                    continuation.resume(returning: true)
                } catch {
                    input.removeTap(onBus: 0)
                    NSLog("[VoiceInput] audio engine failed to start: \(error.localizedDescription)")
                    continuation.resume(returning: false)
                }
            }
        }
        guard started else {
            session.cancel()
            return
        }

        self.model = model
        self.lastTranscript = ""
        self.activeBackend = .notchi(session)
        self.isRecording = true
        self.resetInactivityTimer()
        NSLog("[VoiceInput] streaming via Notchi Voice (/v1/voice/listen)")
    }

    private func stopNotchiVoice(session: NotchiVoiceSession, sendClose: Bool = true) {
        let engine = engine
        cancelInactivityTimer()
        activeBackend = nil
        isRecording = false
        MessageTone.playDictation(MessageTone.dictationEnd)

        audioQueue.async {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }

        if sendClose {
            isTranscribing = true
            Task {
                await session.finishAndClose()
                self.isTranscribing = false
            }
        } else {
            session.cancel()
        }
    }

    // MARK: - Apple SFSpeechRecognizer (macOS system)

    private func startAppleSpeech(into model: NotchModel) async {
        guard await Self.authorizeAppleSpeech() else {
            NSLog("[VoiceInput] microphone or speech recognition not authorized")
            return
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            NSLog("[VoiceInput] no recognizer for the current locale")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.addsPunctuation = true

        let engine = engine
        let started: Bool = await withCheckedContinuation { continuation in
            audioQueue.async {
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    request.append(buffer)
                }
                engine.prepare()
                do {
                    try engine.start()
                    continuation.resume(returning: true)
                } catch {
                    input.removeTap(onBus: 0)
                    NSLog("[VoiceInput] audio engine failed to start: \(error.localizedDescription)")
                    continuation.resume(returning: false)
                }
            }
        }
        guard started else { return }

        self.model = model
        self.request = request
        self.activeBackend = .apple
        self.lastTranscript = ""
        let current = model.text
        committedBase = current
        lastWrittenText = current
        isRecording = true
        resetInactivityTimer()
        MessageTone.playDictation(MessageTone.dictationStart)

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            Task { @MainActor in
                guard let self, self.request === request else { return }
                if let text, !text.isEmpty, let model = self.model {
                    // If the user manually edited/deleted text mid-utterance,
                    // only append the newly recognized suffix instead of restoring deleted text.
                    if model.text != self.lastWrittenText {
                        self.committedBase = model.text
                        if text.hasPrefix(self.lastTranscript) {
                            let suffix = String(text.dropFirst(self.lastTranscript.count))
                                .trimmingCharacters(in: .whitespaces)
                            if !suffix.isEmpty {
                                let next = Self.joinText(self.committedBase, suffix)
                                model.text = next
                                self.lastWrittenText = next
                            }
                        }
                    } else {
                        let next = Self.joinText(self.committedBase, text)
                        model.text = next
                        self.lastWrittenText = next
                    }
                    if text != self.lastTranscript {
                        self.lastTranscript = text
                        if self.isRecording { self.resetInactivityTimer() }
                    }
                }
                if isFinal || error != nil { self.stop() }
            }
        }
    }

    private func stopAppleSpeech() {
        cancelInactivityTimer()
        let engine = engine
        audioQueue.async {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        // Let the task deliver its last result; the request check in the
        // handler ignores anything after the next start.
        request = nil
        task = nil
        activeBackend = nil
        isRecording = false
        MessageTone.playDictation(MessageTone.dictationEnd)
    }

    // MARK: - Permissions

    private static func authorizeMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    private static func authorizeAppleSpeech() async -> Bool {
        guard await authorizeMicrophone() else { return false }
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        return speech == .authorized
    }

    /// Joins two text chunks without inserting spaces around CJK characters or existing whitespace.
    fileprivate static func joinText(_ lhs: String, _ rhs: String) -> String {
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }
        if lhs.hasSuffix(" ") || lhs.hasSuffix("\n") || lhs.hasSuffix("\t") {
            return lhs + rhs
        }
        guard let last = lhs.unicodeScalars.last, let first = rhs.unicodeScalars.first else {
            return lhs + rhs
        }
        if isCJK(last) || isCJK(first) {
            return lhs + rhs
        }
        return lhs + " " + rhs
    }

    private static func isCJK(_ s: UnicodeScalar) -> Bool {
        switch s.value {
        case 0x3000...0x303F, 0x3040...0x30FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }
}

// MARK: - Notchi Gateway live WebSocket session (Deepgram Nova-3 protocol)

private final class NotchiVoiceSession: @unchecked Sendable {
    private let url: URL
    private let bearerToken: String
    /// Called with `(newFinalSegment, currentInterim)`.
    private let onUpdate: @Sendable (String?, String) -> Void
    private let onClosed: @Sendable (NotchiVoiceSession, Error?) -> Void

    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var isClosing = false
    private var isClosed = false

    init(url: URL,
         bearerToken: String,
         onUpdate: @escaping @Sendable (String?, String) -> Void,
         onClosed: @escaping @Sendable (NotchiVoiceSession, Error?) -> Void) {
        self.url = url
        self.bearerToken = bearerToken
        self.onUpdate = onUpdate
        self.onClosed = onClosed
    }

    func start() {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let task = ProxyConfig.urlSession.webSocketTask(with: request)
        lock.lock()
        socket = task
        lock.unlock()

        task.resume()
        let reader = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.receiveLoop(task: task)
        }
        lock.lock()
        receiveTask = reader
        lock.unlock()
    }

    func sendAudio(_ pcmData: Data) {
        lock.lock()
        let task = (isClosing || isClosed) ? nil : socket
        lock.unlock()
        guard let task else { return }
        task.send(.data(pcmData)) { error in
            if let error {
                NSLog("[VoiceInput] Notchi voice send error: \(error.localizedDescription)")
            }
        }
    }

    /// Sends Deepgram's `CloseStream` so the server flushes any buffered audio
    /// into final `Results` messages, waits briefly, then closes.
    func finishAndClose() async {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        isClosing = true
        let task = socket
        let reader = receiveTask
        lock.unlock()

        if let task {
            try? await task.send(.string(#"{"type":"CloseStream"}"#))
        }

        if let reader {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await reader.value }
                group.addTask { try? await Task.sleep(nanoseconds: 1_500_000_000) }
                await group.next()
                group.cancelAll()
            }
        }
        cancel()
    }

    func cancel() {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        isClosed = true
        let task = socket
        let reader = receiveTask
        socket = nil
        receiveTask = nil
        lock.unlock()

        reader?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        var streamError: Error?
        loop: while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .string(let text):
                    if let data = text.data(using: .utf8), handleServerPayload(data) {
                        break loop
                    }
                case .data(let data):
                    if handleServerPayload(data) {
                        break loop
                    }
                @unknown default:
                    break
                }
            } catch {
                streamError = error
                break loop
            }
        }

        lock.lock()
        let wasClosing = isClosing || isClosed
        isClosed = true
        socket = nil
        receiveTask = nil
        lock.unlock()

        onClosed(self, wasClosing ? nil : streamError)
    }

    /// Returns `true` when Deepgram signals stream end (`Metadata` after `CloseStream`).
    private func handleServerPayload(_ data: Data) -> Bool {
        struct Envelope: Decodable {
            let type: String?
            let is_final: Bool?
            let channel: Channel?
            struct Channel: Decodable {
                let alternatives: [Alternative]?
            }
            struct Alternative: Decodable {
                let transcript: String?
            }
        }

        guard let msg = try? JSONDecoder().decode(Envelope.self, from: data) else { return false }
        if msg.type == "Metadata" {
            lock.lock()
            let closing = isClosing
            lock.unlock()
            return closing
        }
        guard msg.type == "Results",
              let transcript = msg.channel?.alternatives?.first?.transcript
        else { return false }

        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFinal = msg.is_final ?? false

        if isFinal {
            if !trimmed.isEmpty {
                onUpdate(trimmed, "")
            }
        } else if !trimmed.isEmpty {
            onUpdate(nil, trimmed)
        }
        return false
    }
}

// MARK: - 16 kHz mono PCM16 converter

private enum PCM16Converter {
    static func convert(buffer: AVAudioPCMBuffer,
                        converter: AVAudioConverter,
                        targetFormat: AVAudioFormat) -> Data? {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return nil }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, converted.frameLength > 0,
              let channelData = converted.int16ChannelData
        else { return nil }

        return Data(bytes: channelData[0], count: Int(converted.frameLength) * 2)
    }
}

/// The mic chip on the right of the composer row. Shows a stop glyph while recording.
struct VoiceInputChip: View {
    @SurfaceObserved var model: NotchModel
    @ObservedObject private var voice = VoiceInput.shared
    var flat: Bool
    var chipSize: CGFloat = Tokens.Control.chip
    var hoverOnly: Bool = true

    var body: some View {
        ComposerRoundChip(mark: voice.isRecording ? PhosphorIcons.microphoneFill : PhosphorIcons.microphone,
                          flat: flat, chipSize: chipSize, hoverOnly: hoverOnly) {
            voice.toggle(into: model)
        }
        .opacity(voice.isTranscribing ? 0.5 : 1)
        .allowsHitTesting(!voice.isTranscribing)
        .accessibilityLabel(shortcutHelp(voice.isRecording ? "voice.stop" : "voice.dictate", action: .dictate))
    }
}
