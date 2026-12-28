import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A file drag over the Notchi window: what letting go would do. The composer
/// shows it as an outline and in its placeholder.
@MainActor
final class WindowFileDrop: ObservableObject {
    static let shared = WindowFileDrop()

    enum Hint: Equatable {
        case attach
        case startTask

        var text: String {
            switch self {
            case .attach: L("window.drop.attach")
            case .startTask: L("window.drop.startTask")
            }
        }
    }

    @Published private(set) var hint: Hint?
    /// The window's own handler, for a drop the text field receives.
    var deliver: (([URL]) -> Void)?

    /// The drag `resolved` was worked out for.
    private var dragCount = -1
    private var resolved: Hint?

    /// Called on every move, so the files are looked at once per drag.
    func over(_ pasteboard: NSPasteboard = NSPasteboard(name: .drag)) {
        if dragCount != pasteboard.changeCount {
            dragCount = pasteboard.changeCount
            resolved = Self.hint(for: Self.files(on: pasteboard))
        }
        if hint != resolved { hint = resolved }
    }

    func left() {
        if hint != nil { hint = nil }
    }

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self],
                               options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// The same split as `NotchModel.handleWindowFileDrop`.
    static func hint(for urls: [URL]) -> Hint? {
        guard !urls.isEmpty else { return nil }
        if urls.count == 1, isFolder(urls[0]) {
            return AgentEngine.available.isEmpty ? .attach : .startTask
        }
        return urls.contains { !isFolder($0) } ? .attach : nil
    }

    static func isTheWindow(_ window: NSWindow?) -> Bool {
        #if DEBUG
        if window is OffscreenSettingsShot.ParkedWindow { return true }
        #endif
        return window is WorkspaceNSWindow
    }

    static func isFolder(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }
}

/// The drop on the Notchi window itself.
struct WindowFileDropDelegate: DropDelegate {
    let deliver: ([URL]) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { WindowFileDrop.shared.over() }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        WindowFileDrop.shared.over()
        return DropProposal(operation: .copy)
    }
    func dropExited(info: DropInfo) { WindowFileDrop.shared.left() }
    func performDrop(info: DropInfo) -> Bool {
        WindowFileDrop.shared.left()
        return WorkspaceFileDrop.load(info.itemProviders(for: [.fileURL]), then: deliver)
    }
}

/// The outline of the window's composer while a file is over the window.
struct ComposerDropOutline: View {
    @ObservedObject private var drop = WindowFileDrop.shared
    let radius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(Tokens.accent, lineWidth: 2)
            .opacity(drop.hint == nil ? 0 : 1)
            .animation(.easeOut(duration: 0.15), value: drop.hint)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A composer's placeholder. In the Notchi window it says what letting go of a
/// dragged file does.
struct ComposerPlaceholder: View {
    @ObservedObject private var drop = WindowFileDrop.shared
    @Environment(\.inNotchiWindow) private var inWindow
    let text: String

    var body: some View {
        Text(inWindow ? drop.hint?.text ?? text : text)
    }
}

#if DEBUG
/// `Notchi --check-window-drop <folder>`: drops sample files on the window's
/// real views, far off every screen, and checks the draft. Pictures go to
/// `<folder>`. Only `scripts/window-drop-check.sh` runs it, on a copy of the
/// app under another name: settings are kept by bundle id, whatever the home
/// folder, and a second Notchi makes the first one quit.
@MainActor
enum WindowFileDropCheck {
    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        weak var draggingDestinationWindow: NSWindow?
        let draggingLocation: NSPoint
        init(_ urls: [URL], in window: NSWindow, at point: NSPoint) {
            draggingPasteboard = NSPasteboard.withUniqueName()
            draggingPasteboard.clearContents()
            draggingPasteboard.writeObjects(urls as [NSURL])
            draggingDestinationWindow = window
            draggingLocation = point
        }
        let draggingSourceOperationMask: NSDragOperation = .every
        var draggedImageLocation: NSPoint { draggingLocation }
        let draggedImage: NSImage? = nil
        let draggingSource: Any? = nil
        let draggingSequenceNumber = Int.random(in: 1...1_000_000)
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        let springLoadingHighlight: NSSpringLoadingHighlight = .none
        func resetSpringLoading() {}
    }

    static func run(_ out: String) {
        guard Bundle.main.bundleIdentifier == "notchi-drop-check" else {
            print("run scripts/window-drop-check.sh")
            Foundation.exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let failed = await steps(URL(fileURLWithPath: out))
            Foundation.exit(failed ? 1 : 0)
        }
        app.run()
    }

    private static func all<T: NSView>(_ type: T.Type, in view: NSView, deep: Bool = false) -> [T] {
        let own = (view as? T).map { [$0] } ?? []
        return own + (own.isEmpty || deep ? view.subviews.flatMap { all(type, in: $0, deep: deep) } : [])
    }

    private static func steps(_ out: URL) async -> Bool {
        var failed = false
        func check(_ name: String, _ ok: Bool, _ seen: Any = "") {
            print(ok ? "✓" : "✗", name, seen)
            if !ok { failed = true }
        }
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

        let files = out.appendingPathComponent("files"), folder = files.appendingPathComponent("site")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = files.appendingPathComponent("Budget.txt"), b = files.appendingPathComponent("Plan.txt")
        for f in [a, b] { try? Data("sample".utf8).write(to: f) }

        let model = NotchModel()
        let window = OffscreenSettingsShot.ParkedWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 760, height: 560),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        StandaloneWindowStyle.apply(to: window, toolbar: "NotchiDropCheckToolbar")
        window.contentView = StandaloneWindowStyle.content(
            WorkspaceRootView(model: model, sidePage: model.sidePage).environmentObject(Localization.shared), sizing: [])
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))

        func sample(_ line: String, quoted: Bool, attached: Bool, main: Bool = false) {
            while !model.droppedFiles.isEmpty { model.removeDroppedFile(at: 0) }
            model.agentComposeActive = false
            model.debugShow([NotchModel.Turn(role: "user", text: "What is left before the trip?"),
                             NotchModel.Turn(role: "assistant", text: "Book the hotel and print the tickets.")],
                            asMain: main)
            model.cancelReply()
            if quoted { model.beginReply(quote: "Book the hotel and print the tickets.") }
            if attached { model.handleWindowFileDrop([a]) }
            model.text = line
        }
        func picture(_ name: String) {
            typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
                  let image = unsafeBitCast(symbol, to: Create.self)(.null, 1 << 3, UInt32(window.windowNumber), 1 | 1 << 3)?
                    .takeRetainedValue() else { check("picture \(name)", false); return }
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: out.appendingPathComponent(name + ".png"))
        }
        /// The view AppKit hands the drag to: the deepest one under it that
        /// takes files.
        func target(at point: NSPoint) -> NSView? {
            all(NSView.self, in: window.contentView!.superview!, deep: true).last {
                $0.registeredDraggedTypes.contains { ["public.file-url", "NSFilenamesPboardType", "public.data", "public.item"].contains($0.rawValue) }
                    && $0.convert($0.bounds, to: nil).contains(point)
            }
        }
        await wait(2)
        let line = "Compare these budgets"

        for name in ["conversation", "main conversation"] {
            sample(line, quoted: true, attached: true, main: name.hasPrefix("main"))
            await wait(1)
            let before = (model.threadHistoryID, model.turns.map(\.id), model.inputFocusNonce)
            let drag = Drag([b], in: window, at: NSPoint(x: 200, y: 400))
            guard let view = target(at: drag.draggingLocation) else { 
                check("a view takes the drag", false, all(NSView.self, in: window.contentView!.superview!, deep: true)
                    .filter { !$0.registeredDraggedTypes.isEmpty }
                    .map { "\(type(of: $0)) \($0.convert($0.bounds, to: nil)) \($0.registeredDraggedTypes.map(\.rawValue))" })
                break
            }
            _ = view.draggingEntered(drag)
            WindowFileDrop.shared.over(drag.draggingPasteboard)
            check("\(name): outline", WindowFileDrop.shared.hint == .attach)
            view.draggingExited(drag)
            check("\(name): leaving clears it", WindowFileDrop.shared.hint == nil)
            _ = view.draggingEntered(drag)
            _ = view.prepareForDragOperation(drag)
            check("\(name): taken by \(type(of: view))", view.performDragOperation(drag))
            await wait(1)
            check("\(name): line kept", model.text == line, model.text)
            check("\(name): quote kept", model.activeReplyQuote == "Book the hotel and print the tickets.")
            check("\(name): two attachments", model.droppedFiles.map(\.name) == ["Budget.txt", "Plan.txt"], model.droppedFiles.map(\.name))
            check("\(name): conversation kept", model.threadHistoryID == before.0 && model.turns.map(\.id) == before.1)
            check("\(name): focus asked for", model.inputFocusNonce == before.2 + 1)
            check("\(name): outline gone", WindowFileDrop.shared.hint == nil)
        }

        // Over the text field: the window's drop, not a path typed into it.
        sample(line, quoted: false, attached: true)
        await wait(1)
        if let field = window.contentView.flatMap({ all(PromptTextView.self, in: $0).first }) {
            let drag = Drag([b], in: window, at: .zero)
            check("field: takes the drag", field.draggingEntered(drag) == .copy && WindowFileDrop.shared.hint == .attach)
            _ = field.performDragOperation(drag)
            field.concludeDragOperation(drag)
            await wait(0.5)
            check("field: line kept, file attached", model.text == line && model.droppedFiles.count == 2, model.text)
        } else { check("field found", false) }

        // The question as sent, and as its bubble reads it.
        let envelope = NotchModel.replyEnvelope(line: NotchModel.fileEnvelope(line: line, files: model.droppedFiles), quote: "Q")
        check("sent: bubble shows the line and the quote",
              NotchModel.quoteEnvelope(in: envelope).map { $0.instruction == line && $0.selection == "Q" } == true)

        for agents in [0, 1] {
        AgentEngine.sampleAvailable = agents == 0 ? [] : [.claude]
        sample(line, quoted: true, attached: true)
        model.handleWindowFileDrop([folder])
        await wait(1)
        check("folder (\(agents) agents): line kept", model.text == line, model.text)
        check("folder: quote kept", model.activeReplyQuote != nil)
        check("folder: attachments", model.droppedFiles.map(\.name) == (agents == 0 ? ["Budget.txt", "site/"] : ["Budget.txt"]),
              model.droppedFiles.map(\.name))
        check("folder: task armed", model.agentComposeActive == (agents > 0) && (agents == 0 || model.agentComposeFolder == folder))
        check("folder: hint", WindowFileDrop.hint(for: [folder]) == (agents == 0 ? .attach : .startTask))
        }
        await wait(0.5)
        picture("folder-dropped")
        print(NotchModel.agentPrompt(line, quote: "Q1\nQ2", files: model.droppedFiles))

        for look in ["light", "dark"] {
            window.appearance = NSAppearance(named: look == "light" ? .aqua : .darkAqua)
            NSApp.appearance = window.appearance
            for (name, text, urls) in [("file", "", [b]), ("file-draft", line, [b]), ("folder", "", [folder])] {
                sample(text, quoted: !text.isEmpty, attached: !text.isEmpty)
                WindowFileDrop.shared.show(name == "folder" ? .startTask : WindowFileDrop.hint(for: urls))
                await wait(1.5)
                picture("\(name)-\(look)")
                WindowFileDrop.shared.left()
            }
        }
        return failed
    }
}

extension WindowFileDrop {
    func show(_ hint: Hint?) { self.hint = hint }
}
#endif
