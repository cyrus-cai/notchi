import AVFoundation
import Speech
import SwiftUI

/// Streaming dictation into the composer. The mic button starts it; partial
/// results replace the dictated part of `NotchModel.text` as they arrive, so the
/// text typed before the button was pressed stays in front. A second press, or
/// a final result, stops it.
///
/// Engine: Apple `SFSpeechRecognizer` fed from `AVAudioEngine`, on-device when
/// the system language supports it, Apple's server otherwise. Language is the
/// system locale.
@MainActor
final class VoiceInput: ObservableObject {
    static let shared = VoiceInput()

    @Published private(set) var isRecording = false

    /// Used only on `audioQueue`. The first `inputNode` access waits on an XPC
    /// reply from the audio component registrar; on the main thread that froze
    /// the whole UI for over 2 s.
    private let engine = AVAudioEngine()
    private let audioQueue = DispatchQueue(label: "notchi.voice-input.audio", qos: .userInitiated)
    private var isStarting = false
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// The composer text when dictation started.
    private var prefix = ""
    private weak var model: NotchModel?

    func toggle(into model: NotchModel) {
        if isRecording { stop() } else { Task { await start(into: model) } }
    }

    func start(into model: NotchModel) async {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        guard await Self.authorize() else {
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
        let current = model.text
        prefix = current.isEmpty || current.hasSuffix(" ") || current.hasSuffix("\n") ? current : current + " "
        isRecording = true

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            Task { @MainActor in
                guard let self, self.request === request else { return }
                if let text, let model = self.model {
                    model.text = self.prefix + text
                }
                if isFinal || error != nil { self.stop() }
            }
        }
    }

    func stop() {
        guard isRecording else { return }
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
        isRecording = false
    }

    private static func authorize() async -> Bool {
        let mic: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = true
        case .notDetermined: mic = await AVCaptureDevice.requestAccess(for: .audio)
        default: mic = false
        }
        guard mic else { return false }
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        return speech == .authorized
    }
}

/// The mic chip beside + in the composer row. Shows a stop glyph while recording.
struct VoiceInputChip: View {
    @ObservedObject var model: NotchModel
    @ObservedObject private var voice = VoiceInput.shared
    var flat: Bool
    var chipSize: CGFloat = Tokens.Control.chip

    var body: some View {
        ComposerRoundChip(mark: voice.isRecording ? PhosphorIcons.stopCircle : PhosphorIcons.microphone,
                          flat: flat, chipSize: chipSize) {
            voice.toggle(into: model)
        }
        .accessibilityLabel(L(voice.isRecording ? "voice.stop" : "voice.dictate"))
    }
}
