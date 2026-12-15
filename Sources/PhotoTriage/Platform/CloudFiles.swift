import Foundation

/// Helpers for folders that live in iCloud Drive (or another file provider), where a file can
/// be listed in a folder without its contents being on the device yet.
///
/// Two on-disk representations exist in the wild and both are handled:
/// - *dataless files*: the file has its real name and is fetched when first read
/// - *placeholders*: a hidden `.IMG_1234.JPG.icloud` stub stands in for `IMG_1234.JPG`
///
/// On macOS these are all no-ops, so call sites stay unconditional.
enum CloudFiles {
    private static let placeholderSuffix = ".icloud"

    /// Options for listing a photo folder. On iPadOS hidden entries are included so iCloud
    /// placeholders can be seen; `resolvingPlaceholders` filters the rest back out.
    static var directoryListingOptions: FileManager.DirectoryEnumerationOptions {
        #if os(iOS)
        return []
        #else
        return [.skipsHiddenFiles]
        #endif
    }

    /// Turn a raw directory listing into the logical files it represents: placeholders are
    /// mapped to the name they stand for, other hidden entries are dropped.
    static func resolvingPlaceholders(_ contents: [URL]) -> [URL] {
        #if os(iOS)
        var seen = Set<String>()
        var result: [URL] = []
        for url in contents {
            let name = url.lastPathComponent
            let logical: URL
            if name.hasPrefix(".") {
                guard let real = logicalURL(forPlaceholder: url) else { continue }
                logical = real
            } else {
                logical = url
            }
            if seen.insert(logical.lastPathComponent).inserted { result.append(logical) }
        }
        return result
        #else
        return contents
        #endif
    }

    /// `…/.IMG_1234.JPG.icloud` → `…/IMG_1234.JPG`; nil if `url` is not a placeholder.
    static func logicalURL(forPlaceholder url: URL) -> URL? {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(placeholderSuffix),
              name.count > placeholderSuffix.count + 1 else { return nil }
        let real = String(name.dropFirst().dropLast(placeholderSuffix.count))
        return url.deletingLastPathComponent().appendingPathComponent(real)
    }

    /// `…/IMG_1234.JPG` → `…/.IMG_1234.JPG.icloud`
    static func placeholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("." + url.lastPathComponent + placeholderSuffix)
    }

    /// The URL that actually exists on disk for `url`: itself, or its placeholder.
    static func onDiskURL(for url: URL) -> URL {
        #if os(iOS)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let placeholder = placeholderURL(for: url)
            if fm.fileExists(atPath: placeholder.path) { return placeholder }
        }
        #endif
        return url
    }

    /// Whether `url` exists, either as a real file or as a not-yet-downloaded placeholder.
    static func exists(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }
        #if os(iOS)
        return fm.fileExists(atPath: placeholderURL(for: url).path)
        #else
        return false
        #endif
    }

    /// Whether the contents of `url` can be read right now without a download.
    static func isLocal(_ url: URL) -> Bool {
        #if os(iOS)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey,
                                                               .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true else { return true }
        return values.ubiquitousItemDownloadingStatus == .current
        #else
        return true
        #endif
    }

    #if os(iOS)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var knownLocal = Set<URL>()
    #endif

    /// Make sure the contents of `url` are on the device, downloading from iCloud if needed.
    /// **Blocks** until the download finishes, so never call it on the main thread.
    /// Returns false if the file could not be made available.
    @discardableResult
    static func ensureLocal(_ url: URL) -> Bool {
        #if os(iOS)
        if lock.withLock({ knownLocal.contains(url) }) { return true }
        if !isLocal(url) {
            let fm = FileManager.default
            try? fm.startDownloadingUbiquitousItem(at: onDiskURL(for: url))
            // A coordinated read is the supported way to wait for a file provider: the block
            // only runs once the item has been delivered.
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [],
                                                             error: &coordinationError) { _ in }
            guard coordinationError == nil, fm.fileExists(atPath: url.path) else { return false }
        }
        lock.withLock { _ = knownLocal.insert(url) }
        #endif
        return true
    }

    /// Forget what is known about `url` (after it was deleted or replaced).
    static func forget(_ url: URL) {
        #if os(iOS)
        lock.withLock { _ = knownLocal.remove(url) }
        #endif
    }
}
