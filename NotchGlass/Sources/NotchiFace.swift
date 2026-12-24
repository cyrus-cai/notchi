import SwiftUI

/// Notchi's face: the app icon's two eyes (`NotchiMarkEyes`) at the outer edge
/// of the resting notch's left ear. The camera housing has no pixels, so the
/// face never sits in the middle; it rides the ear that grows out of the
/// housing's left side and slides back behind it when the ear folds. It shows
/// only while the panel is closed and the ears are out (background work, copy
/// sense). With the panel open the panel's own content says what is happening,
/// so there is no face.
///
/// Redraws only on expression changes, gaze steps and blinks; each of those
/// is a SwiftUI animation, drawn at the display's refresh rate.
struct NotchiFace: View {
    enum Expression: Equatable {
        /// Looking toward the offer in the right ear ("⌘C").
        case offer
        /// Background work under way: glancing up and to the right, the
        /// gaze stepping between a few spots. The same pose as
        /// the panel's `NotchiMark.Mood.composing`.
        case think
        /// A write landed: eyes shut while the head dips once.
        case saved
        /// Something failed: eyes wide apart, one short shake.
        case alert
    }

    let expression: Expression

    /// The face's slot width at the ear's outer edge.
    static let slotWidth: CGFloat = 26
    /// Height of one open eye; the pair is about 14pt wide.
    private static let eyeHeight: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var pose = NotchiMarkPose()
    @State private var blink: CGFloat = 1
    @State private var shake: CGFloat = 0

    var body: some View {
        NotchiMarkEyes(pose: pose, blink: blink, eyeHeight: Self.eyeHeight)
            .offset(x: shake)
            .frame(width: Self.slotWidth)
            .task(id: expression) { await run(expression) }
            .accessibilityHidden(true)
    }

    // MARK: - Driving the expressions

    private func set(_ p: NotchiMarkPose, _ animation: Animation = .spring(response: 0.42, dampingFraction: 0.86)) {
        if reduceMotion { pose = p } else { withAnimation(animation) { pose = p } }
    }

    private func run(_ e: Expression) async {
        switch e {
        case .offer:
            set(NotchiMarkPose(lookX: 1.4))
            await blinkLoop()
        case .think:
            // Fast saccade to a spot, hold, then the next: how eyes move, not a
            // continuous drift. Spots and holds are random, so no two runs of
            // the loop match; each spot is at least a small step from the last.
            var x: CGFloat = 0.9, y: CGFloat = -0.9
            async let blinking: Void = blinkLoop()
            while !Task.isCancelled {
                set(NotchiMarkPose(lookX: x, lookY: y),
                    .spring(response: 0.16, dampingFraction: 0.95))
                try? await Task.sleep(for: .seconds(Double.random(in: 0.9...2.4)))
                if reduceMotion { break }
                var nx = x, ny = y
                while hypot(nx - x, ny - y) < 0.25 {
                    nx = .random(in: 0.5...1.25)
                    ny = .random(in: -1.0 ... -0.5)
                }
                x = nx; y = ny
            }
            await blinking
        case .saved:
            blink = 1
            set(NotchiMarkPose(lookY: 1, lidL: 0.12, lidR: 0.12), .easeOut(duration: 0.18))
            try? await Task.sleep(for: .seconds(0.7))
            guard !Task.isCancelled else { return }
            set(NotchiMarkPose(lookY: 0.3), .spring(response: 0.5, dampingFraction: 0.9))
        case .alert:
            blink = 1
            set(NotchiMarkPose(spread: 1.18), .spring(response: 0.26, dampingFraction: 0.9))
            guard !reduceMotion else { return }
            for amp in [1.6, -1.3, 1.0, -0.6, 0.3, 0] as [CGFloat] {
                withAnimation(.easeInOut(duration: 0.07)) { shake = amp }
                try? await Task.sleep(for: .seconds(0.07))
                if Task.isCancelled { shake = 0; return }
            }
        }
    }

    /// Blinks every 3–6.5s, sometimes twice in a row. Closes fast, opens slower.
    private func blinkLoop() async {
        guard !reduceMotion else { return }
        var wait = 1.5
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(wait))
            if Task.isCancelled { break }
            withAnimation(.easeIn(duration: 0.07)) { blink = 0.08 }
            try? await Task.sleep(for: .seconds(0.07))
            withAnimation(.easeOut(duration: 0.13)) { blink = 1 }
            wait = Double.random(in: 0..<1) < 0.2 ? 0.3 : .random(in: 3...6.5)
        }
        blink = 1
    }
}

// MARK: - The user's own picture

/// The picture the user gave the bot, in place of the two eyes wherever the
/// bot has an avatar: the sidebar, the menu bar icon, its Signal chat and the
/// picture saved for Telegram. The eyes in the notch show what is running and
/// stay the eyes.
@MainActor
final class BotAvatar: ObservableObject {
    static let shared = BotAvatar()

    /// Square, `side` pixels. Nil is the eyes.
    @Published private(set) var image: CGImage?
    /// Names the picture's file; empty is the eyes.
    private(set) var id: String

    private static let key = "botAvatar"
    private static let side = 640

    private init() {
        id = UserDefaults.standard.string(forKey: Self.key) ?? "" // internal-state: the picture's file name
        if !id.isEmpty, let url = Self.file(id) { image = Self.square(url) }
        // The file is gone: the eyes again.
        if image == nil { id = "" }
    }

    private static func file(_ id: String) -> URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = dir.appendingPathComponent("Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("bot-avatar-\(id).png")
    }

    /// Takes a copy of the picture at `url`, so the original can move or go.
    /// False when it is not a picture or cannot be saved.
    @discardableResult
    func set(from url: URL, tellsSignal: Bool = true) -> Bool {
        let new = UUID().uuidString
        guard let picture = Self.square(url), let target = Self.file(new),
              let data = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]),
              (try? data.write(to: target, options: .atomic)) != nil
        else { return false }
        change(to: new, picture, tellsSignal: tellsSignal)
        return true
    }

    func restoreStandard(tellsSignal: Bool = true) {
        guard !id.isEmpty else { return }
        change(to: "", nil, tellsSignal: tellsSignal)
    }

    private func change(to new: String, _ picture: CGImage?, tellsSignal: Bool) {
        if !id.isEmpty, let old = Self.file(id) { try? FileManager.default.removeItem(at: old) }
        id = new
        image = picture
        UserDefaults.standard.set(new, forKey: Self.key) // internal-state: the picture's file name
        if tellsSignal { Task { await SignalBridge.shared.botAvatarChanged() } }
    }

    /// The middle square of a picture, upright, at most `side` pixels.
    private static func square(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Double, let h = info[kCGImagePropertyPixelHeight] as? Double,
              min(w, h) > 0
        else { return nil }
        // The limit is on the longer edge; the shorter one is to reach `side`.
        let longest = min(max(w, h), (Double(side) * max(w, h) / min(w, h)).rounded(.up), 8192)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
        ]
        guard let whole = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let edge = min(whole.width, whole.height)
        return whole.cropping(to: CGRect(x: (whole.width - edge) / 2, y: (whole.height - edge) / 2,
                                         width: edge, height: edge))
    }
}
