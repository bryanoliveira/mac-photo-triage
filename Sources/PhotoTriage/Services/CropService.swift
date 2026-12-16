import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Crop aspect ratio presets
enum CropPreset: String, CaseIterable, Identifiable {
    case free = "Free"
    case original = "Original"
    case square = "1:1"
    case fiveFour = "5:4"
    case fourThree = "4:3"
    case threeTwo = "3:2"
    case sixteenNine = "16:9"

    var id: String { rawValue }

    /// Long side : short side, for the fixed shapes
    private var proportions: (long: Int, short: Int)? {
        switch self {
        case .free, .original: return nil
        case .square: return (1, 1)
        case .fiveFour: return (5, 4)
        case .fourThree: return (4, 3)
        case .threeTwo: return (3, 2)
        case .sixteenNine: return (16, 9)
        }
    }

    /// Whether the shape reads differently upright and on its side (so flipping it means something)
    var hasOrientation: Bool { proportions.map { $0.long != $0.short } ?? false }

    /// Aspect ratio (width / height) to hold, or nil for a free crop.
    /// - Parameters:
    ///   - imageSize: the photo, whose own shape `.original` keeps
    ///   - portrait: which way round a fixed shape is — it follows the photo unless the user flips it
    func ratio(imageSize: CGSize, portrait: Bool) -> CGFloat? {
        switch self {
        case .free:
            return nil
        case .original:
            return imageSize.width > 0 && imageSize.height > 0 ? imageSize.width / imageSize.height : nil
        default:
            guard let p = proportions else { return nil }
            return portrait ? CGFloat(p.short) / CGFloat(p.long) : CGFloat(p.long) / CGFloat(p.short)
        }
    }

    /// Menu title: a fixed shape is written the way round it will be applied ("3:2" or "2:3")
    func title(portrait: Bool) -> String {
        guard let p = proportions, hasOrientation else { return rawValue }
        return portrait ? "\(p.short):\(p.long)" : "\(p.long):\(p.short)"
    }

    /// The preset (and orientation) an existing crop corresponds to — used to reopen an edit on
    /// the shape it was saved with. A crop of no known shape is `.free`.
    static func matching(_ crop: CropRect, imageSize: CGSize) -> (preset: CropPreset, portrait: Bool) {
        let imagePortrait = imageSize.height > imageSize.width
        guard crop.width > 0, crop.height > 0 else { return (.original, imagePortrait) }
        let ratio = crop.width / crop.height
        func close(_ other: CGFloat?) -> Bool { other.map { abs($0 - ratio) <= $0 * 0.01 } ?? false }
        if close(CropPreset.original.ratio(imageSize: imageSize, portrait: imagePortrait)) {
            return (.original, imagePortrait)
        }
        let portrait = ratio < 1
        for preset in allCases where preset.proportions != nil && close(preset.ratio(imageSize: imageSize, portrait: portrait)) {
            return (preset, preset.hasOrientation ? portrait : imagePortrait)
        }
        return (.free, imagePortrait)
    }
}

/// Saved edit parameters persisted alongside the original backup so that re-entering
/// Edit mode can restore the exact crop rect, horizon rotation, and tone adjustments.
struct CropMetadata: Codable {
    let cropX: CGFloat
    let cropY: CGFloat
    let cropWidth: CGFloat
    let cropHeight: CGFloat
    let rotation: Double
    let adjustments: ImageAdjustments?  // nil in sidecars written before adjustments were added
    /// "raw" when the edit was developed from the RAW partner — the crop is then in the RAW's
    /// pixel space, which can differ slightly from the camera JPEG's. nil = edited from the JPEG.
    var source: String? = nil
    /// true when the JPEG was developed from a RAW-only photo: no camera JPEG (and so no backup)
    /// exists, and re-editing must develop the RAW again rather than stack onto this file.
    var developedOnly: Bool? = nil

    var editedFromRAW: Bool { source == "raw" }
}

extension CropRect {
    /// The same region of the picture expressed in another pixel space — used when Edit switches
    /// between the JPEG and the RAW, whose dimensions can differ.
    func scaled(from old: CGSize, to new: CGSize) -> CropRect {
        guard old.width > 0, old.height > 0, old != new else { return self }
        let sx = new.width / old.width, sy = new.height / old.height
        return CropRect(x: x * sx, y: y * sy, width: width * sx, height: height * sy)
    }
}

/// Represents a crop region
struct CropRect: Equatable {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    var aspectRatio: CGFloat {
        width / height
    }
}

/// Service for applying crops to JPEG images
actor CropService {
    /// Backup directory name
    private nonisolated let backupDirName = ".photo-triage-originals"

    /// Apply a 90-degree rotation to a JPEG image and save it to disk.
    /// The dimensions swap (portrait ↔ landscape). The original is backed up on first edit.
    func applyRotation(to url: URL, clockwise: Bool) async throws -> URL {
        guard url.isJPEG else { throw CropError.rawNotSupported }

        try backupOriginal(url: url)

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CropError.loadFailed
        }

        // CGImageSourceCreateImageAtIndex ignores the EXIF orientation tag, so camera files that
        // store a rotation in metadata (rather than baked-upright pixels) would otherwise rotate
        // from the wrong starting orientation. Bake the display orientation in first; writeJPEG
        // then saves with orientation reset to Up.
        let cgImage = raw.applyingExifOrientation(source.exifOrientation) ?? raw

        let rotated = try rotate90(cgImage, clockwise: clockwise)
        try writeJPEG(rotated, to: url, metadataFrom: backupURL(for: url),
                      editNote: "Rotated 90° \(clockwise ? "clockwise" : "counter-clockwise")")
        try? FileManager.default.removeItem(at: sidecarURL(for: url))
        return url
    }

    /// Rotate a CGImage by exactly 90°, swapping width and height.
    private func rotate90(_ image: CGImage, clockwise: Bool) throws -> CGImage {
        let w = image.width, h = image.height
        // New canvas dimensions swap: width becomes h, height becomes w
        guard let ctx = CGContext(
            data: nil,
            width: h,
            height: w,
            bitsPerComponent: image.bitsPerComponent,
            bytesPerRow: 0,
            space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: image.bitmapInfo.rawValue
        ) else { throw CropError.cropFailed }

        if clockwise {
            // CW visual: translate to (0, w) then rotate -π/2 in y-up context
            ctx.translateBy(x: 0, y: CGFloat(w))
            ctx.rotate(by: -.pi / 2)
        } else {
            // CCW visual: translate to (h, 0) then rotate +π/2 in y-up context
            ctx.translateBy(x: CGFloat(h), y: 0)
            ctx.rotate(by: .pi / 2)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))

        guard let result = ctx.makeImage() else { throw CropError.cropFailed }
        return result
    }

    /// Apply crop, fine rotation, and tone adjustments to a JPEG image in a single pass.
    /// Pipeline: EXIF orientation → tone adjustments → fine rotation → crop.
    ///
    /// When `sourceURL` is a RAW file (the JPEG's partner), the pixels are developed from it by
    /// `RAWDeveloper` — the adjustments then act on sensor data rather than the camera's 8-bit
    /// JPEG — and the result replaces the JPEG at `url`. The RAW itself is never written to.
    ///
    /// For a RAW-only photo `url` does not exist yet: the edit creates it. Such a JPEG has no
    /// camera original, so no backup is made for it (now or on later edits) and its sidecar is
    /// marked `developedOnly`.
    /// - Parameters:
    ///   - url: Destination URL (always written here; original is backed up on first edit)
    ///   - cropRect: Crop region in image coordinates (display space after EXIF orientation)
    ///   - rotation: Fine rotation in degrees to apply before cropping (default 0)
    ///   - adjustments: Tone adjustments baked via CoreImage (default = identity)
    ///   - sourceURL: If provided, load pixels from here instead of `url`: the RAW partner, or the
    ///     backup/original when re-editing a previously-edited image. The backup of `url` is still
    ///     created first.
    /// - Returns: URL of saved image (same as `url`; original is backed up)
    func applyCrop(to url: URL, cropRect: CropRect, rotation: Double = 0,
                   adjustments: ImageAdjustments = .init(), sourceURL: URL? = nil) async throws -> URL {
        // Only JPEG supported (RAW kept pristine)
        guard url.isJPEG else {
            throw CropError.rawNotSupported
        }

        let fm = FileManager.default
        let existed = fm.fileExists(atPath: url.path)
        let hadBackup = fm.fileExists(atPath: backupURL(for: url).path)
        let fromRAW = sourceURL?.isRAW == true
        // A JPEG developed from a RAW-only photo (being created now, or created by an earlier edit)
        let developedOnly = fromRAW && !hadBackup
            && (!existed || cropMetadata(for: url)?.developedOnly == true)
        guard existed || developedOnly else { throw CropError.loadFailed }

        // Backup the current file at `url` (no-op if backup already exists)
        if !developedOnly { try backupOriginal(url: url) }
        do {
            return try renderEdit(to: url, cropRect: cropRect, rotation: rotation,
                                  adjustments: adjustments, sourceURL: sourceURL, developedOnly: developedOnly)
        } catch {
            // Nothing usable was written, so a backup (or a half-written new file) made just for
            // this attempt would only make an untouched photo look edited
            if !hadBackup { try? fm.removeItem(at: backupURL(for: url)) }
            if !existed { try? fm.removeItem(at: url) }
            throw error
        }
    }

    private func renderEdit(to url: URL, cropRect: CropRect, rotation: Double,
                            adjustments: ImageAdjustments, sourceURL: URL?, developedOnly: Bool) throws -> URL {

        // Load from sourceURL when re-editing from original, otherwise from url.
        // CGImageSourceCreateImageAtIndex gives native pixel dimensions (no DPI scaling), but
        // ignores the EXIF orientation tag. We apply orientation first so that the crop rect
        // (drawn in display space by CropOverlay, which applies the same transform) aligns
        // correctly with the pixel data written to disk.
        let loadURL = sourceURL ?? url
        let fromRAW = loadURL.isRAW
        var cgImage: CGImage
        if fromRAW {
            // Develop the RAW partner and tone it in one render; the output is already upright.
            // It is written in the camera JPEG's own colour space so the pair stays consistent.
            let space = RAWDeveloper.outputColorSpace(matching: developedOnly ? nil : backupURL(for: url))
            guard let developed = RAWDeveloper.render(url: loadURL, adjustments: adjustments,
                                                      colorSpace: space, cubeDimension: 64) else {
                throw CropError.rawDevelopFailed
            }
            cgImage = developed
        } else {
            guard let source = CGImageSourceCreateWithURL(loadURL as CFURL, nil),
                  let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw CropError.loadFailed
            }
            let orientation = source.exifOrientation
            cgImage = raw.applyingExifOrientation(orientation) ?? raw

            // Apply tone adjustments via CoreImage (before geometric operations). The tone math and
            // the render both use the photo's own RGB space so wide-gamut (Adobe RGB / P3) files are
            // not silently clipped to sRGB.
            if !adjustments.isIdentity {
                let space = cgImage.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
                    ?? CGColorSpace(name: CGColorSpace.sRGB)!
                let adjusted = adjustments.applyingCI(to: CIImage(cgImage: cgImage), colorSpace: space,
                                                      cubeDimension: 64)
                if let rendered = CIContext.shared.createCGImage(adjusted, from: adjusted.extent,
                                                                 format: .RGBA8, colorSpace: space) {
                    cgImage = rendered
                }
            }
        }

        // Apply fine rotation (keeps original canvas size, clips tiny corners)
        if abs(rotation) > 0.001 {
            cgImage = try rotateImage(cgImage, byDegrees: rotation)
        }

        // Whatever was asked for, never save pixels from outside the photo: a crop that reaches
        // past the (straightened) picture would bake black corners into the file.
        let cropRect = CropGeometry.fitted(cropRect, imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                                           degrees: rotation)

        // CGImage.cropping(to:) uses upper-left origin (matching JPEG file storage order),
        // so CropRect coordinates map directly — no Y-flip needed.
        guard let croppedCGImage = cgImage.cropping(to: cropRect.cgRect) else {
            throw CropError.cropFailed
        }

        var note = editNote(cropRect: cropRect, rotation: rotation, adjustments: adjustments)
        if fromRAW { note = "developed from \(loadURL.lastPathComponent), " + note }
        // Camera metadata comes from the camera JPEG; a developed-only JPEG takes it from the RAW
        try writeJPEG(croppedCGImage, to: url, metadataFrom: developedOnly ? loadURL : backupURL(for: url),
                      editNote: note)

        let meta = CropMetadata(cropX: cropRect.x, cropY: cropRect.y,
                                cropWidth: cropRect.width, cropHeight: cropRect.height,
                                rotation: rotation, adjustments: adjustments,
                                source: fromRAW ? "raw" : nil,
                                developedOnly: developedOnly ? true : nil)
        if let data = try? JSONEncoder().encode(meta) {
            let sidecar = sidecarURL(for: url)
            try? FileManager.default.createDirectory(at: sidecar.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: sidecar)
        }

        return url
    }

    /// Rotate a CGImage by the given degrees, keeping the original canvas dimensions.
    /// For small angles (horizon correction), the clipped corners are negligible.
    private func rotateImage(_ image: CGImage, byDegrees degrees: Double) throws -> CGImage {
        let radians = CGFloat(degrees * .pi / 180.0)
        let w = image.width
        let h = image.height

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: image.bitsPerComponent,
            bytesPerRow: 0,
            space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: image.bitmapInfo.rawValue
        ) else { throw CropError.cropFailed }

        // Rotate around the centre; CoreGraphics Y-axis is flipped so negate angle
        ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        ctx.rotate(by: -radians)
        ctx.translateBy(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        guard let rotated = ctx.makeImage() else { throw CropError.cropFailed }
        return rotated
    }

    /// Restore original from backup
    func restoreOriginal(for url: URL) throws {
        let backupURL = backupURL(for: url)

        guard FileManager.default.fileExists(atPath: backupURL.path) else {
            throw CropError.noBackup
        }

        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: backupURL, to: url)
        try? FileManager.default.removeItem(at: sidecarURL(for: url))
    }

    /// Check if backup exists
    func hasBackup(for url: URL) -> Bool {
        FileManager.default.fileExists(atPath: backupURL(for: url).path)
    }

    // MARK: - Private

    nonisolated func backupURL(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        let backupDir = folder.appendingPathComponent(backupDirName)
        return backupDir.appendingPathComponent(url.lastPathComponent)
    }

    nonisolated func sidecarURL(for url: URL) -> URL {
        backupURL(for: url).appendingPathExtension("json")
    }

    /// Read saved crop metadata for `url`, or nil if none exists.
    nonisolated func cropMetadata(for url: URL) -> CropMetadata? {
        guard let data = try? Data(contentsOf: sidecarURL(for: url)) else { return nil }
        return try? JSONDecoder().decode(CropMetadata.self, from: data)
    }

    private func backupOriginal(url: URL) throws {
        let backup = backupURL(for: url)
        let backupDir = backup.deletingLastPathComponent()

        // Create backup directory
        try FileManager.default.createDirectory(
            at: backupDir,
            withIntermediateDirectories: true
        )

        // Copy if not already backed up
        if !FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.copyItem(at: url, to: backup)
        }
    }

    /// Write `image` as JPEG to `url`, carrying the EXIF/TIFF/GPS metadata from `metadataFrom`
    /// (the pristine original) so camera/lens/exposure/capture info survives the edit.
    ///
    /// The edit bakes display-upright, cropped/rotated pixels, so the saved file's orientation is
    /// reset to `.up` to prevent viewers from re-applying the original tag. The TIFF DateTime
    /// (modify time) is bumped to now and the editor stamps `Software`/`UserComment`, while the
    /// original capture date (`DateTimeOriginal`/`DateTimeDigitized`) is left untouched. After the
    /// file is written, the original's filesystem creation date is restored from the backup so
    /// Finder and photo importers keep showing when the shot was taken; the filesystem modification
    /// date is left at "now" to reflect that the file was edited.
    private func writeJPEG(_ image: CGImage, to url: URL, metadataFrom metadataURL: URL?,
                           editNote: String?) throws {
        // Start from the original's full property set (EXIF, TIFF, GPS, IPTC, …) when available.
        var props: [CFString: Any] = [:]
        if let metadataURL,
           let src = CGImageSourceCreateWithURL(metadataURL as CFURL, nil),
           let original = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            if metadataURL.isRAW {
                // From a RAW, carry only the standard metadata groups — not its sensor-format
                // keys (bit depth, colour model, maker/DNG dictionaries), which describe the RAW
                for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary,
                            kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary,
                            kCGImagePropertyExifAuxDictionary] {
                    if let group = original[key] { props[key] = group }
                }
            } else {
                props = original
            }
        }

        // Encode quality and orientation. Pixels are already display-upright + cropped, so the
        // stored dimensions and orientation must reflect the new image, not the original.
        props[kCGImageDestinationLossyCompressionQuality] = 0.9
        props[kCGImagePropertyOrientation] = CGImagePropertyOrientation.up.rawValue
        props[kCGImagePropertyPixelWidth] = image.width
        props[kCGImagePropertyPixelHeight] = image.height

        let now = exifDateString(Date())

        // TIFF: orientation/dimensions mirror the top-level keys; DateTime tracks modify time.
        var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation] = CGImagePropertyOrientation.up.rawValue
        tiff[kCGImagePropertyTIFFDateTime] = now
        tiff[kCGImagePropertyTIFFSoftware] = Self.editorSignature
        props[kCGImagePropertyTIFFDictionary] = tiff

        // EXIF: keep original capture timestamps; record the edit in UserComment.
        var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        exif[kCGImagePropertyExifPixelXDimension] = image.width
        exif[kCGImagePropertyExifPixelYDimension] = image.height
        if let editNote {
            exif[kCGImagePropertyExifUserComment] = "Edited with \(Self.editorSignature): \(editNote)"
        }
        props[kCGImagePropertyExifDictionary] = exif

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw CropError.saveFailed
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CropError.saveFailed
        }

        // Rewriting the file in place stamps it with the current filesystem creation date, which is
        // what Finder's "Created" column (and most photo importers) surface — not the EXIF capture
        // date. Restore the original's creation date from the pristine backup so an edited photo
        // keeps showing when it was actually taken. The modification date is deliberately left at
        // "now": the file genuinely changed, and the edit itself is recorded in TIFF Software /
        // EXIF UserComment.
        if let metadataURL,
           let originalAttrs = try? FileManager.default.attributesOfItem(atPath: metadataURL.path),
           let created = originalAttrs[.creationDate] as? Date {
            try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        }
    }

    /// Editor name stamped into TIFF Software / EXIF UserComment.
    private static let editorSignature = "Photo Triage"

    /// Format a date as an EXIF/TIFF datetime string ("yyyy:MM:dd HH:mm:ss").
    private nonisolated func exifDateString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }

    /// Build a human-readable summary of a crop edit for the UserComment tag.
    private nonisolated func editNote(cropRect: CropRect, rotation: Double,
                                      adjustments: ImageAdjustments) -> String {
        var parts = ["cropped to \(Int(cropRect.width.rounded()))×\(Int(cropRect.height.rounded()))"]
        if abs(rotation) > 0.001 {
            parts.append(String(format: "rotated %.2f°", rotation))
        }
        if !adjustments.isIdentity {
            parts.append("tone adjustments applied")
        }
        return parts.joined(separator: ", ")
    }
}

extension CIContext {
    /// One context for the whole app — creating a CIContext is expensive (it compiles and
    /// caches GPU state), and contexts are safe to use from multiple threads.
    static let shared = CIContext(options: [.cacheIntermediates: false])
}

/// Crop operation errors
enum CropError: Error, LocalizedError {
    case rawNotSupported
    case loadFailed
    case rawDevelopFailed
    case cropFailed
    case saveFailed
    case noBackup

    var errorDescription: String? {
        switch self {
        case .rawNotSupported:
            return "This needs a JPEG. Use Edit to develop the RAW into a JPEG first."
        case .loadFailed:
            return "Failed to load the image."
        case .rawDevelopFailed:
            return "The RAW file could not be developed."
        case .cropFailed:
            return "Failed to apply the crop."
        case .saveFailed:
            return "Failed to save the cropped image."
        case .noBackup:
            return "No backup found for this image."
        }
    }
}
