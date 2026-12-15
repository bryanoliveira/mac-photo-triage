import Foundation
import CryptoKit

/// Access to the folder the user picked, and remembering it between launches.
///
/// - **macOS**: the app is not sandboxed, so a plain path is enough.
/// - **iPadOS**: folders come from the Files picker (On My iPad, iCloud Drive, or any other
///   file provider) as security-scoped URLs. Access has to be explicitly started, and the only
///   way to get back in after a relaunch is a bookmark.
@MainActor
enum FolderAccess {
    private static let pathKey = "lastFolderPath"
    private static let bookmarkKey = "lastFolderBookmark"
    private static let nameKey = "lastFolderName"

    /// The folder whose security scope is currently held (iPadOS only)
    private static var scoped: URL?

    /// Start working in `url`. Returns false if the system refuses access.
    @discardableResult
    static func begin(_ url: URL) -> Bool {
        #if os(iOS)
        if scoped == url { return true }
        // A folder inside the app's own container is not security-scoped: starting access
        // fails, but reading it works anyway.
        let started = url.startAccessingSecurityScopedResource()
        if started {
            scoped?.stopAccessingSecurityScopedResource()
            scoped = url
        }
        return started || FileManager.default.isReadableFile(atPath: url.path)
        #else
        return true
        #endif
    }

    /// Remember `url` as the folder to reopen on next launch.
    static func remember(_ url: URL) {
        let defaults = UserDefaults.standard
        defaults.set(url.lastPathComponent, forKey: nameKey)
        #if os(iOS)
        if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(bookmark, forKey: bookmarkKey)
        }
        #else
        defaults.set(url.path, forKey: pathKey)
        #endif
    }

    /// The most recently opened folder, if it can still be reached.
    static func lastFolder() -> URL? {
        let defaults = UserDefaults.standard
        #if os(iOS)
        guard let data = defaults.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        guard begin(url), FileManager.default.fileExists(atPath: url.path) else { return nil }
        if stale { remember(url) }
        return url
        #else
        guard let path = defaults.string(forKey: pathKey),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
        #endif
    }

    /// Display name of the most recently opened folder (for the "Reopen …" link)
    static var lastFolderName: String? {
        let defaults = UserDefaults.standard
        #if os(iOS)
        guard defaults.data(forKey: bookmarkKey) != nil else { return nil }
        return defaults.string(forKey: nameKey)
        #else
        guard let path = defaults.string(forKey: pathKey),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
        #endif
    }
}

/// Where per-folder bookkeeping that is *not* meant to travel with the photos lives.
enum AppPaths {
    /// SQLite database holding the hash cache and resume position for `folderURL`.
    ///
    /// On macOS it sits inside the photo folder (`.photo-triage.db`). On iPadOS the folder is
    /// usually managed by a file provider (iCloud Drive, …): SQLite's locking and journal files
    /// do not work reliably there and would be synced to every device, so the database is kept
    /// in the app's own Application Support directory, keyed by the folder's path. Keep / trash /
    /// favorite decisions are unaffected — they are sentinel files next to the photos everywhere.
    static func databaseURL(forFolder folderURL: URL) -> URL {
        #if os(iOS)
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("FolderDatabases", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(folderURL.standardizedFileURL.path.utf8))
        let name = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(name).db")
        #else
        return folderURL.appendingPathComponent(".photo-triage.db")
        #endif
    }
}
