import SwiftUI

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

// The app is one SwiftUI code base built for macOS (Swift Package) and iPadOS (Xcode project
// generated from project.yml). Everything that differs between AppKit and UIKit is funnelled
// through this folder so the views and services stay platform-neutral.

extension PlatformImage {
    /// Wrap a decoded `CGImage` so that `size` equals its pixel dimensions on both platforms.
    static func from(cgImage: CGImage) -> PlatformImage {
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        #endif
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

extension Color {
    /// Toolbars, status bars and side panels
    static var windowBackground: Color {
        #if os(macOS)
        return Color(NSColor.windowBackgroundColor)
        #else
        return Color(UIColor.secondarySystemBackground)
        #endif
    }

    /// Raised controls and thumbnail placeholders
    static var controlBackground: Color {
        #if os(macOS)
        return Color(NSColor.controlBackgroundColor)
        #else
        return Color(UIColor.tertiarySystemBackground)
        #endif
    }

    /// The area behind the thumbnail grid
    static var underPageBackground: Color {
        #if os(macOS)
        return Color(NSColor.underPageBackgroundColor)
        #else
        return Color(UIColor.systemBackground)
        #endif
    }
}

enum Platform {
    /// True on iPadOS, where fingers are the primary input and controls need larger targets
    static var isTouch: Bool {
        #if os(macOS)
        return false
        #else
        return true
        #endif
    }

    /// Long edge of the largest attached screen, in pixels. Screen APIs are main-thread only,
    /// so this returns nil when called from any other thread.
    static var longestScreenEdgeInPixels: CGFloat? {
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated {
            #if os(macOS)
            return NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max()
            #else
            let screens = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }
            let all = screens.isEmpty ? [UIScreen.main] : screens
            return all.map { max($0.nativeBounds.width, $0.nativeBounds.height) }.max()
            #endif
        }
    }

    /// Where "Empty Trash" sends files, for user-facing text
    static var systemTrashName: String {
        #if os(macOS)
        return "the macOS Trash"
        #else
        return "Recently Deleted"
        #endif
    }

    /// In-memory image cache budgets (bytes): iPads have far less RAM than Macs
    static var thumbnailCacheLimit: Int { isTouch ? 96 * 1024 * 1024 : 256 * 1024 * 1024 }
    static var largeImageCacheLimit: Int { isTouch ? 320 * 1024 * 1024 : 900 * 1024 * 1024 }

    /// Verb for pointer/finger instructions ("Double-click" vs "Double-tap")
    static var doubleClick: String { isTouch ? "Double-tap" : "Double-click" }
}

extension View {
    /// Apply a modifier on iPadOS only.
    @ViewBuilder
    func touchOnly<V: View>(@ViewBuilder _ transform: (Self) -> V) -> some View {
        if Platform.isTouch { transform(self) } else { self }
    }

    /// Apply a modifier on macOS only.
    @ViewBuilder
    func desktopOnly<V: View>(@ViewBuilder _ transform: (Self) -> V) -> some View {
        if Platform.isTouch { self } else { transform(self) }
    }
}
