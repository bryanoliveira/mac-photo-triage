import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Helpers shared by tests that need real image files on disk.
enum TestImages {
    struct WriteError: Error {}

    /// Write a solid-colour JPEG, optionally with an EXIF capture date and orientation tag.
    @discardableResult
    static func makeJPEG(at url: URL, width: Int = 64, height: Int = 48,
                         gray: CGFloat = 0.5, captureDate: String? = nil, orientation: Int? = nil) throws -> URL {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw WriteError()
        }
        ctx.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // A distinctive corner so edits/rotations are detectable
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: height - 8, width: 8, height: 8))
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw WriteError()
        }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if let captureDate {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: captureDate]
        }
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw WriteError() }
        return url
    }

    /// Camera model written into the synthetic DNGs
    static let dngModel = "Synthetic Linear"

    /// Write a minimal, genuine camera-RAW file: an uncompressed 16-bit linear DNG, which Apple's
    /// RAW engine develops like any other RAW. `pixel` returns linear sensor values (65535 = the
    /// sensor's white level) for column `x`, row `y`.
    @discardableResult
    static func makeLinearDNG(at url: URL, width: Int = 600, height: Int = 400, orientation: UInt16 = 1,
                              pixel: (Int, Int) -> (UInt16, UInt16, UInt16)) throws -> URL {
        var pixels = Data(capacity: width * height * 6)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = pixel(x, y)
                for v in [r, g, b] { pixels.append(UInt8(v & 0xff)); pixels.append(UInt8(v >> 8)) }
            }
        }

        struct Entry { let tag: UInt16; let type: UInt16; let count: UInt32; let value: Data }
        func u16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func i32(_ v: Int32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func short(_ tag: UInt16, _ v: [UInt16]) -> Entry {
            Entry(tag: tag, type: 3, count: UInt32(v.count), value: v.reduce(Data()) { $0 + u16($1) })
        }
        func long(_ tag: UInt16, _ v: [UInt32]) -> Entry {
            Entry(tag: tag, type: 4, count: UInt32(v.count), value: v.reduce(Data()) { $0 + u32($1) })
        }
        func bytes(_ tag: UInt16, _ v: [UInt8]) -> Entry {
            Entry(tag: tag, type: 1, count: UInt32(v.count), value: Data(v))
        }
        func ascii(_ tag: UInt16, _ s: String) -> Entry {
            let d = Data(s.utf8) + Data([0])
            return Entry(tag: tag, type: 2, count: UInt32(d.count), value: d)
        }
        func rational(_ tag: UInt16, _ v: [(UInt32, UInt32)]) -> Entry {
            Entry(tag: tag, type: 5, count: UInt32(v.count), value: v.reduce(Data()) { $0 + u32($1.0) + u32($1.1) })
        }
        func srational(_ tag: UInt16, _ v: [Double]) -> Entry {
            Entry(tag: tag, type: 10, count: UInt32(v.count),
                  value: v.reduce(Data()) { $0 + i32(Int32(($1 * 10000).rounded())) + i32(10000) })
        }

        // TIFF baseline tags + the DNG tags a LinearRaw image needs. Sorted by tag, as TIFF requires.
        let stripOffsetsTag: UInt16 = 273
        let entries: [Entry] = [
            long(254, [0]), long(256, [UInt32(width)]), long(257, [UInt32(height)]),
            short(258, [16, 16, 16]), short(259, [1]), short(262, [34892]),          // LinearRaw
            ascii(271, "PhotoTriage"), ascii(272, dngModel),
            long(stripOffsetsTag, [0]), short(274, [orientation]), short(277, [3]),
            long(278, [UInt32(height)]), long(279, [UInt32(pixels.count)]), short(284, [1]),
            bytes(50706, [1, 4, 0, 0]), bytes(50707, [1, 1, 0, 0]),                   // DNG version
            ascii(50708, "PhotoTriage Synthetic Linear"),
            long(50717, [65535]),                                                     // white level
            srational(50721, [3.2406, -1.5372, -0.4986, -0.9689, 1.8758, 0.0415,      // XYZ → sRGB
                              0.0557, -0.2040, 1.0570]),
            rational(50728, [(1, 1), (1, 1), (1, 1)]), short(50778, [21]),            // neutral, D65
        ].sorted { $0.tag < $1.tag }

        let ifdOffset = 8
        let ifdSize = 2 + entries.count * 12 + 4
        var extra = Data()
        var ifd = u16(UInt16(entries.count))
        var stripValueRange: Range<Int>?
        for entry in entries {
            ifd += u16(entry.tag) + u16(entry.type) + u32(entry.count)
            if entry.value.count <= 4 {
                if entry.tag == stripOffsetsTag { stripValueRange = ifd.count..<(ifd.count + 4) }
                ifd += entry.value + Data(count: 4 - entry.value.count)
            } else {
                ifd += u32(UInt32(ifdOffset + ifdSize + extra.count))
                extra += entry.value
                if extra.count % 2 == 1 { extra.append(0) }
            }
        }
        ifd += u32(0)
        guard let stripValueRange else { throw WriteError() }
        ifd.replaceSubrange(stripValueRange, with: u32(UInt32(ifdOffset + ifdSize + extra.count)))

        var file = Data([0x49, 0x49, 42, 0]) + u32(UInt32(ifdOffset))   // "II", little-endian TIFF
        file += ifd + extra + pixels
        try file.write(to: url)
        return url
    }

    /// Average 8-bit RGB of a region of an image file, decoded upright.
    static func averageColor(of url: URL, in region: CGRect? = nil) throws -> (r: Double, g: Double, b: Double) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw WriteError() }
        return try averageColor(of: image, in: region)
    }

    static func averageColor(of image: CGImage, in region: CGRect? = nil) throws -> (r: Double, g: Double, b: Double) {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw WriteError() }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { throw WriteError() }
        let buffer = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        // `region` uses a top-left origin, like crop rects; bitmap rows are stored top-down
        let rect = (region ?? CGRect(x: 0, y: 0, width: w, height: h)).integral
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        var sum = (r: 0.0, g: 0.0, b: 0.0), n = 0.0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let i = (y * w + x) * 4
                sum.r += Double(buffer[i]); sum.g += Double(buffer[i + 1]); sum.b += Double(buffer[i + 2])
                n += 1
            }
        }
        guard n > 0 else { throw WriteError() }
        return (sum.r / n, sum.g / n, sum.b / n)
    }

    /// Create a fresh temporary directory.
    static func makeTempDirectory(_ name: String = "PhotoTriageTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
