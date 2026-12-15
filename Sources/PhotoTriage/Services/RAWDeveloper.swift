import Foundation
import CoreImage
import CoreGraphics
import ImageIO

/// Develops camera RAW files so edits start from sensor data instead of the camera's 8-bit JPEG.
///
/// When the user points the tone tools at the RAW (or the photo is RAW-only), Edit mode and
/// `CropService.applyCrop` read the RAW through here and write the result to the paired JPEG
/// (whose camera original is backed up first). The RAW file itself is never modified.
///
/// The edit is split in two stages:
/// 1. **RAW stage** — applied by Apple's RAW engine (`CIRAWFilter`) on linear sensor data, before
///    its tone curve and before anything is clipped to 8 bits. Negative exposure goes here, which
///    is what lets it pull back highlights the camera JPEG had already flattened.
/// 2. **Tone stage** — every other adjustment (and positive exposure, which wants the tone
///    mapper's highlight shoulder rather than a hard clip) runs through the same `ToneMapper` LUT
///    as JPEG edits, but on the developed image at full precision.
///
/// The live preview (`RAWPreviewSession`) and the saved file use the same split and the same
/// filters, so what Edit mode shows is what gets written.
enum RAWDeveloper {
    /// How an edit is divided between the RAW engine and the tone LUT
    struct Split: Equatable {
        /// EV applied while developing (≤ 0)
        let rawExposure: Double
        /// Adjustments left for `ImageAdjustments.applyingCI`
        let remaining: ImageAdjustments
    }

    static func split(_ adjustments: ImageAdjustments) -> Split {
        var remaining = adjustments
        let rawExposure = min(0, adjustments.exposure)
        if rawExposure < 0 { remaining.exposure = 0 }
        return Split(rawExposure: rawExposure, remaining: remaining)
    }

    /// A RAW filter for `url`, or nil when the file is not a RAW this system can develop
    /// (unsupported camera, damaged file, or an iCloud file that could not be downloaded).
    static func filter(for url: URL) -> CIRAWFilter? {
        guard url.isRAW, CloudFiles.ensureLocal(url),
              let filter = CIRAWFilter(imageURL: url),
              filter.nativeSize.width > 0, filter.nativeSize.height > 0,
              filter.outputImage != nil else { return nil }
        return filter
    }

    static func canDevelop(_ url: URL) -> Bool {
        filter(for: url) != nil
    }

    /// Upright pixel size of the developed image (the space crop rects are expressed in).
    static func orientedPixelSize(url: URL) -> CGSize? {
        filter(for: url).flatMap { developedImage(from: $0, exposure: 0, maxPixel: nil)?.extent.size }
    }

    /// The developed, upright image with its origin at zero.
    /// - Parameters:
    ///   - exposure: RAW-stage exposure in EV
    ///   - maxPixel: long-edge limit for previews (nil = full resolution)
    static func developedImage(from filter: CIRAWFilter, exposure: Double, maxPixel: Int?) -> CIImage? {
        filter.exposure = Float(exposure)
        if let maxPixel {
            let long = max(filter.nativeSize.width, filter.nativeSize.height)
            filter.scaleFactor = Float(min(1, CGFloat(maxPixel) / long))
        } else {
            filter.scaleFactor = 1
        }
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard !extent.isInfinite, extent.width >= 1, extent.height >= 1 else { return nil }
        return output.cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }

    /// Develop `url` and apply `adjustments`, rendered to 8 bits in `colorSpace`.
    static func render(url: URL, adjustments: ImageAdjustments, maxPixel: Int? = nil,
                       colorSpace: CGColorSpace, cubeDimension: Int = 64) -> CGImage? {
        guard let filter = filter(for: url) else { return nil }
        return render(filter: filter, adjustments: adjustments, maxPixel: maxPixel,
                      colorSpace: colorSpace, cubeDimension: cubeDimension)
    }

    static func render(filter: CIRAWFilter, adjustments: ImageAdjustments, maxPixel: Int?,
                       colorSpace: CGColorSpace, cubeDimension: Int) -> CGImage? {
        let parts = split(adjustments)
        guard let developed = developedImage(from: filter, exposure: parts.rawExposure, maxPixel: maxPixel) else {
            return nil
        }
        let toned = parts.remaining.applyingCI(to: developed, colorSpace: colorSpace, cubeDimension: cubeDimension)
        return CIContext.shared.createCGImage(toned, from: developed.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    /// Where the JPEG developed from a RAW-only photo goes: beside the RAW, same name. Matches the
    /// RAW's extension case (IMG_1.CR3 → IMG_1.JPG, img_1.dng → img_1.jpg).
    static func developedJPEGURL(for rawURL: URL) -> URL {
        let ext = rawURL.pathExtension
        let upper = !ext.isEmpty && ext == ext.uppercased()
        return rawURL.deletingPathExtension().appendingPathExtension(upper ? "JPG" : "jpg")
    }

    /// The colour space a RAW edit is written in: the paired JPEG's own RGB space (so an Adobe RGB
    /// or P3 shooter keeps their gamut), falling back to sRGB.
    static func outputColorSpace(matching jpegURL: URL?) -> CGColorSpace {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let jpegURL,
              let source = CGImageSourceCreateWithURL(jpegURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = image.colorSpace, space.model == .rgb, space.supportsOutput else { return sRGB }
        return space
    }
}

/// One RAW file held open for the Edit preview, so dragging sliders re-renders from the same
/// decoded sensor data instead of reopening the file each time.
final class RAWPreviewSession: @unchecked Sendable {
    let url: URL
    /// Full-resolution upright size — crop rects are in this space
    let fullSize: CGSize
    let colorSpace: CGColorSpace

    private let filter: CIRAWFilter
    private let maxPixel: Int
    private let lock = NSLock()

    init?(url: URL, maxPixel: Int, colorSpace: CGColorSpace) {
        guard let filter = RAWDeveloper.filter(for: url),
              let full = RAWDeveloper.developedImage(from: filter, exposure: 0, maxPixel: nil) else { return nil }
        self.url = url
        self.filter = filter
        self.maxPixel = maxPixel
        self.colorSpace = colorSpace
        self.fullSize = full.extent.size
    }

    /// Preview-sized render of `adjustments` (identity = the plain developed RAW).
    func render(_ adjustments: ImageAdjustments) -> CGImage? {
        lock.withLock {
            RAWDeveloper.render(filter: filter, adjustments: adjustments, maxPixel: maxPixel,
                                colorSpace: colorSpace, cubeDimension: 32)
        }
    }
}

/// What Edit mode can start from for one photo, and the settings of its previous edit.
///
/// A photo offers up to two sources:
/// - **JPEG** — the camera's own JPEG (its pristine backup once the photo has been edited). Crop,
///   straighten and tone are applied to the camera's rendering, which is therefore kept.
/// - **RAW** — the RAW partner, developed by `RAWDeveloper`. Tone adjustments then work on sensor
///   data; the price is the system's rendering instead of the camera's.
///
/// A new edit starts on the JPEG, so cropping and levelling never re-develop the photo; the user
/// switches the tone tools to the RAW when they want its data. A RAW-only photo has no camera JPEG
/// at all: it can only be developed, and its first edit creates the JPEG.
struct EditPlan: Equatable {
    /// The JPEG the edit is written to (for a RAW-only photo it does not exist yet)
    var outputURL: URL
    /// Whether a camera JPEG exists to edit
    var jpegAvailable = false
    /// Where the camera JPEG's pixels are read from: its backup once edited; nil = `outputURL` itself
    var jpegSourceURL: URL?
    /// The RAW partner, when this system can develop it
    var rawSourceURL: URL?
    /// Source selected when Edit opens (the previous edit's source; JPEG for a first edit)
    var usesRAW = false
    /// Crop of the previous edit, in the upright pixel space of the selected source
    var cropHint: CropRect?
    var rotation: Double = 0
    var adjustments = ImageAdjustments()

    var canEdit: Bool { jpegAvailable || rawSourceURL != nil }
    /// Both sources exist, so the tone tools can be pointed at either
    var canChooseSource: Bool { jpegAvailable && rawSourceURL != nil }
    /// True when saving will create the JPEG (RAW-only photo)
    var createsJPEG: Bool { !jpegAvailable && !FileManager.default.fileExists(atPath: outputURL.path) }

    /// The file an edit reads its pixels from, to pass to `CropService.applyCrop(sourceURL:)`.
    /// nil means the JPEG at `outputURL` itself.
    func sourceURL(usingRAW: Bool) -> URL? {
        if usingRAW || !jpegAvailable, let rawSourceURL { return rawSourceURL }
        return jpegSourceURL
    }

    /// Work out the sources for a photo. Reads files (and may download a RAW from iCloud), so
    /// call it off the main thread.
    static func make(jpegURL: URL?, rawURL: URL?) -> EditPlan {
        let rawSize = rawURL.flatMap { RAWDeveloper.orientedPixelSize(url: $0) }
        let rawSource = rawSize != nil ? rawURL : nil

        // RAW-only: nothing to edit but the RAW; saving develops it into a new JPEG beside it
        guard let jpegURL else {
            let output = rawURL.map { RAWDeveloper.developedJPEGURL(for: $0) } ?? URL(fileURLWithPath: "/dev/null")
            return EditPlan(outputURL: output, rawSourceURL: rawSource, usesRAW: rawSource != nil)
        }

        let service = CropService()
        let backup = service.backupURL(for: jpegURL)
        let hasBackup = FileManager.default.fileExists(atPath: backup.path)
        let meta = service.cropMetadata(for: jpegURL)
        // A JPEG this app developed from a RAW-only photo: there is no camera rendering behind it,
        // so it is always re-developed (editing it as a JPEG would apply its adjustments twice)
        let developedOnly = meta?.developedOnly == true && !hasBackup && rawSource != nil

        var plan = EditPlan(outputURL: jpegURL, jpegAvailable: !developedOnly,
                            jpegSourceURL: hasBackup ? backup : nil, rawSourceURL: rawSource)
        guard hasBackup || developedOnly else { return plan }   // never edited: start clean, on the JPEG

        plan.usesRAW = developedOnly || (meta?.editedFromRAW == true && rawSource != nil)
        let sourceSize = plan.usesRAW ? rawSize : ImagePipeline.orientedPixelSize(url: backup)
        if let meta {
            plan.rotation = meta.rotation
            plan.adjustments = meta.adjustments ?? .init()
            if meta.editedFromRAW == plan.usesRAW {
                plan.cropHint = CropRect(x: meta.cropX, y: meta.cropY, width: meta.cropWidth, height: meta.cropHeight)
            }
        }
        if plan.cropHint == nil, let sourceSize, let current = ImagePipeline.orientedPixelSize(url: jpegURL) {
            // No usable record of the last crop (it was a 90° rotation, or it was made from a RAW
            // that is no longer readable): centre one of the current size on the source
            let width = min(current.width, sourceSize.width), height = min(current.height, sourceSize.height)
            plan.cropHint = CropRect(x: max(0, (sourceSize.width - width) / 2),
                                     y: max(0, (sourceSize.height - height) / 2),
                                     width: width, height: height)
        }
        return plan
    }
}
