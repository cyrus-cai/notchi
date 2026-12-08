import Foundation

/// Persists the local mounted folder chosen for a folder-backed connector
/// (such as Google Drive for Desktop in `~/Library/CloudStorage`).
enum LocalDriveStore {
    private static let prefix = "mcp_local_folder."

    static func path(for id: String) -> String? {
        guard let raw = UserDefaults.standard.string(forKey: prefix + id), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    static func url(for id: String) -> URL? {
        guard let raw = path(for: id) else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    static func save(_ url: URL, for id: String) {
        let normalized = url.standardizedFileURL.path
        UserDefaults.standard.set(normalized, forKey: prefix + id)
    }

    static func delete(_ id: String) {
        UserDefaults.standard.removeObject(forKey: prefix + id)
    }

    /// Finds mounted Google Drive for Desktop folders on this Mac:
    /// modern FileProvider mounts under `~/Library/CloudStorage/GoogleDrive-*`
    /// and legacy mounts at `/Volumes/GoogleDrive` or `~/Google Drive`.
    static func discoverGoogleDrive() -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        let cloudStorage = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(
            at: cloudStorage,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let drives = entries
                .filter { url in
                    url.lastPathComponent.hasPrefix("GoogleDrive-")
                        && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            found.append(contentsOf: drives)
        }
        for legacy in [
            URL(fileURLWithPath: "/Volumes/GoogleDrive", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Google Drive", isDirectory: true),
        ] {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: legacy.path, isDirectory: &isDir), isDir.boolValue,
               !found.contains(where: { $0.standardizedFileURL == legacy.standardizedFileURL }) {
                found.append(legacy)
            }
        }
        return found
    }
}
