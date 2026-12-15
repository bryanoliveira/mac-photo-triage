import Foundation
import CoreImage
import CoreGraphics
import ImageIO

/// Develops camera RAW files so edits start from sensor data instead of the camera's 8-bit JPEG.
///
/// For a RAW+JPEG pair, Edit mode and `CropService.applyCrop` read the RAW through here and write
/// the result over the paired JPEG (whose camera original is backed up first). The RAW file itself
/// is never modified.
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

/// What Edit mode starts from for one photo: which file supplies the pixels and the settings of
/// the previous edit, if there was one.
struct EditPlan: Equatable {
    /// File whose pixels are edited; nil = the JPEG itself (never edited, no usable RAW)
    var sourceURL: URL?
    /// Crop of the previous edit, in the source's upright pixel space
    var cropHint: CropRect?
    var rotation: Double = 0
    var adjustments = ImageAdjustments()

    var editsRAW: Bool { sourceURL?.isRAW == true }

    /// Decide the source for editing `jpegURL`. Reads files (and may download a RAW from iCloud),
    /// so call it off the main thread.
    /// - A developable RAW partner is always the source.
    /// - Otherwise a previously-edited JPEG is re-edited from its pristine backup.
    static func make(jpegURL: URL, rawURL: URL?) -> EditPlan {
        let service = CropService()
        let backup = service.backupURL(for: jpegURL)
        let hasBackup = FileManager.default.fileExists(atPath: backup.path)
        let meta = hasBackup ? service.cropMetadata(for: jpegURL) : nil

        var plan = EditPlan()
        var sourceSize: CGSize?
        if let rawURL, let size = RAWDeveloper.orientedPixelSize(url: rawURL) {
            plan.sourceURL = rawURL
            sourceSize = size
        } else if hasBackup {
            plan.sourceURL = backup
            sourceSize = ImagePipeline.orientedPixelSize(url: backup)
        }
        guard hasBackup, let sourceSize else { return plan }

        if let meta {
            plan.rotation = meta.rotation
            plan.adjustments = meta.adjustments ?? .init()
            let saved = CropRect(x: meta.cropX, y: meta.cropY, width: meta.cropWidth, height: meta.cropHeight)
            if meta.editedFromRAW == plan.editsRAW {
                plan.cropHint = saved
            } else if !meta.editedFromRAW, let jpegSize = ImagePipeline.orientedPixelSize(url: backup),
                      jpegSize.width > 0, jpegSize.height > 0 {
                // The earlier edit was made from the JPEG; the RAW can be a few pixels larger
                let sx = sourceSize.width / jpegSize.width, sy = sourceSize.height / jpegSize.height
                plan.cropHint = CropRect(x: saved.x * sx, y: saved.y * sy,
                                         width: saved.width * sx, height: saved.height * sy)
            }
        }
        if plan.cropHint == nil, let current = ImagePipeline.orientedPixelSize(url: jpegURL) {
            // No usable record of the last crop (e.g. it was a 90° rotation): centre one of the
            // current size on the source
            let width = min(current.width, sourceSize.width), height = min(current.height, sourceSize.height)
            plan.cropHint = CropRect(x: max(0, (sourceSize.width - width) / 2),
                                     y: max(0, (sourceSize.height - height) / 2),
                                     width: width, height: height)
        }
        return plan
    }
}
