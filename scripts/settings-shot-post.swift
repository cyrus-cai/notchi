// The helper of `settings-shot.sh`.
//   post key=value ...        sends a request to the running Notchi
//                             (`OffscreenSettingsShot`)
//   capture <window> <png>    saves that window's picture. `screencapture -l`
//                             refuses a window outside every display;
//                             CGWindowListCreateImage draws it.
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "capture", args.count == 3, let id = UInt32(args[1]) {
    typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
          // optionIncludingWindow, then boundsIgnoreFraming | bestResolution.
          let image = unsafeBitCast(symbol, to: Create.self)(.null, 1 << 3, id, 1 | 1 << 3)?.takeRetainedValue(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
          (try? png.write(to: URL(fileURLWithPath: args[2]))) != nil
    else { exit(1) }
    exit(0)
}
var info: [String: String] = [:]
for arg in args {
    let parts = arg.split(separator: "=", maxSplits: 1)
    if parts.count == 2, !parts[1].isEmpty { info[String(parts[0])] = String(parts[1]) }
}
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("notchi.debug.settingsshot"), object: nil, userInfo: info, deliverImmediately: true)
