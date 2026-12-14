// Posts a scroll-bench request to the running Notchi (`OffscreenScrollBench`):
// key=value arguments become the notification's string user info.
import Foundation

var info: [String: String] = [:]
for arg in CommandLine.arguments.dropFirst() {
    let parts = arg.split(separator: "=", maxSplits: 1)
    if parts.count == 2, !parts[1].isEmpty { info[String(parts[0])] = String(parts[1]) }
}
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("notchi.debug.scrollbench"), object: nil, userInfo: info, deliverImmediately: true)
