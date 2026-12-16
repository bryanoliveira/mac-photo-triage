import XCTest
import CoreGraphics
import ImageIO
@testable import PhotoTriage

/// A crop must only ever show photo: never the empty corners straightening opens up.
final class CropGeometryTests: XCTestCase {
    private let landscape = CGSize(width: 1800, height: 1200)
    private let portrait = CGSize(width: 1200, height: 1800)
    private let panorama = CGSize(width: 6000, height: 1000)

    private func inside(_ r: CropRect, _ size: CGSize, _ degrees: Double) -> Bool {
        CropGeometry.isInside(r, imageSize: size, degrees: degrees)
    }

    /// Independent check: sample points along the rectangle's border and map each back into the
    /// unrotated photo.
    private func showsOnlyPhoto(_ r: CropRect, _ size: CGSize, _ degrees: Double) -> Bool {
        let t = degrees * .pi / 180
        for i in 0...40 {
            let f = CGFloat(i) / 40
            let border = [CGPoint(x: r.x + f * r.width, y: r.y), CGPoint(x: r.x + f * r.width, y: r.y + r.height),
                          CGPoint(x: r.x, y: r.y + f * r.height), CGPoint(x: r.x + r.width, y: r.y + f * r.height)]
            for p in border {
                guard p.x >= -0.02, p.y >= -0.02, p.x <= size.width + 0.02, p.y <= size.height + 0.02 else { return false }
                let dx = p.x - size.width / 2, dy = p.y - size.height / 2
                let u = dx * cos(t) + dy * sin(t), v = -dx * sin(t) + dy * cos(t)
                if abs(u) > size.width / 2 + 0.02 || abs(v) > size.height / 2 + 0.02 { return false }
            }
        }
        return true
    }

    // MARK: - isInside

    func testUnrotatedPhotoAllowsTheWholeFrame() {
        XCTAssertTrue(inside(CropRect(x: 0, y: 0, width: 1800, height: 1200), landscape, 0))
        XCTAssertFalse(inside(CropRect(x: 1, y: 0, width: 1800, height: 1200), landscape, 0))
        XCTAssertFalse(inside(CropRect(x: -5, y: 0, width: 100, height: 100), landscape, 0))
    }

    func testRotatedPhotoDoesNotAllowTheWholeFrame() {
        let whole = CropRect(x: 0, y: 0, width: 1800, height: 1200)
        for degrees in [0.1, -0.1, 3, -7.5, 15] {
            XCTAssertFalse(inside(whole, landscape, degrees), "\(degrees)°")
        }
    }

    func testRotationDirectionMatters() {
        // Turned clockwise, the photo's left edge leans away from the top of the frame's left
        // side and its right edge away from the bottom of the right side; anticlockwise mirrors it.
        let upperLeft = CropRect(x: 5, y: 250, width: 100, height: 100)
        let upperRight = CropRect(x: 1695, y: 250, width: 100, height: 100)
        XCTAssertTrue(inside(upperRight, landscape, 10))
        XCTAssertFalse(inside(upperLeft, landscape, 10))
        XCTAssertTrue(inside(upperLeft, landscape, -10))
        XCTAssertFalse(inside(upperRight, landscape, -10))
    }

    // MARK: - largestCentered

    func testLargestCenteredFillsAnUnrotatedPhoto() {
        XCTAssertEqual(CropGeometry.largestCentered(ratio: nil, imageSize: landscape, degrees: 0),
                       CropRect(x: 0, y: 0, width: 1800, height: 1200))
        XCTAssertEqual(CropGeometry.largestCentered(ratio: 1, imageSize: landscape, degrees: 0),
                       CropRect(x: 300, y: 0, width: 1200, height: 1200))
    }

    func testLargestCenteredIsValidAndTightAtEveryAngle() {
        for size in [landscape, portrait, panorama] {
            for ratio: CGFloat in [size.width / size.height, 1, 1.5, 2.0 / 3.0, 16.0 / 9.0] {
                for degrees in stride(from: -15.0, through: 15.0, by: 2.5) {
                    let r = CropGeometry.largestCentered(ratio: ratio, imageSize: size, degrees: degrees)
                    let label = "\(size) ratio \(ratio) at \(degrees)°"
                    XCTAssertEqual(r.width / r.height, ratio, accuracy: 0.001, label)
                    XCTAssertEqual(r.x + r.width / 2, size.width / 2, accuracy: 0.001, label)
                    XCTAssertTrue(showsOnlyPhoto(r, size, degrees), label)
                    // Tight: a few pixels larger no longer fits
                    let grown = CropRect(x: r.x - 4 * ratio, y: r.y - 4, width: r.width + 8 * ratio, height: r.height + 8)
                    XCTAssertFalse(inside(grown, size, degrees), label)
                }
            }
        }
    }

    // MARK: - fitted

    func testFittedLeavesAValidCropAlone() {
        let crop = CropRect(x: 500, y: 400, width: 600, height: 400)
        XCTAssertEqual(CropGeometry.fitted(crop, imageSize: landscape, degrees: 5), crop)
        XCTAssertEqual(CropGeometry.fitted(crop, imageSize: landscape, degrees: 5, ratio: 1.5), crop)
    }

    func testFittedAlwaysShowsOnlyPhoto() {
        var rng = SystemRandomNumberGenerator()
        for size in [landscape, portrait, panorama] {
            for _ in 0..<400 {
                let w = CGFloat.random(in: 20...size.width * 1.2, using: &rng)
                let h = CGFloat.random(in: 20...size.height * 1.2, using: &rng)
                let crop = CropRect(x: CGFloat.random(in: -200...size.width, using: &rng),
                                    y: CGFloat.random(in: -200...size.height, using: &rng), width: w, height: h)
                let degrees = Double.random(in: -15...15, using: &rng)
                let ratio: CGFloat? = [nil, 1, 1.5, 2.0 / 3.0, 16.0 / 9.0, 9.0 / 16.0].randomElement(using: &rng)!
                let fitted = CropGeometry.fitted(crop, imageSize: size, degrees: degrees, ratio: ratio)
                let label = "\(crop) in \(size) at \(degrees)° ratio \(String(describing: ratio)) → \(fitted)"
                XCTAssertTrue(showsOnlyPhoto(fitted, size, degrees), label)
                XCTAssertGreaterThan(fitted.width, 0, label)
                if let ratio { XCTAssertEqual(fitted.width / fitted.height, ratio, accuracy: 0.01, label) }
            }
        }
    }

    func testLockedPortraitShapeOnALandscapePhotoStaysInside() {
        // The reported bug: a locked shape taller than the straightened photo allowed spilled
        // over the bottom edge
        let whole = CropRect(x: 0, y: 0, width: 1800, height: 1200)
        let fitted = CropGeometry.fitted(whole, imageSize: landscape, degrees: 6, ratio: 2.0 / 3.0)
        XCTAssertTrue(showsOnlyPhoto(fitted, landscape, 6))
        XCTAssertEqual(fitted.width / fitted.height, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertLessThan(fitted.height, 1200)
    }

    func testFittedMovesBeforeItShrinks() {
        // Valid size for this angle, just sitting too far into a corner
        let crop = CropRect(x: 0, y: 0, width: 600, height: 400)
        let fitted = CropGeometry.fitted(crop, imageSize: landscape, degrees: 8)
        XCTAssertEqual(fitted.width, 600, accuracy: 0.001)
        XCTAssertEqual(fitted.height, 400, accuracy: 0.001)
        XCTAssertTrue(showsOnlyPhoto(fitted, landscape, 8))
    }

    // MARK: - Dragging

    func testMovingStopsAtTheEdgeOfTheRotatedPhoto() {
        var crop = CropGeometry.largestCentered(ratio: 1.5, imageSize: landscape, degrees: 10)
        crop = CropGeometry.fitted(CropRect(x: 700, y: 500, width: 400, height: 200), imageSize: landscape, degrees: 10)
        let start = crop
        // Drag far off towards every corner, in steps as a finger would
        for (dx, dy) in [(-3000.0, -3000.0), (3000.0, -3000.0), (3000.0, 3000.0), (-3000.0, 3000.0)] {
            crop = start
            for step in 1...20 {
                let f = CGFloat(step) / 20
                crop = CropGeometry.moved(crop, toX: start.x + CGFloat(dx) * f, y: start.y + CGFloat(dy) * f,
                                          imageSize: landscape, degrees: 10)
                XCTAssertTrue(showsOnlyPhoto(crop, landscape, 10))
                XCTAssertEqual(crop.width, 400, accuracy: 0.001)
                XCTAssertEqual(crop.height, 200, accuracy: 0.001)
            }
            XCTAssertNotEqual(crop, start, "it did move")
        }
    }

    func testMovingAnUnrotatedCropReachesTheFrameEdges() {
        let start = CropRect(x: 700, y: 500, width: 400, height: 200)
        let moved = CropGeometry.moved(start, toX: 5000, y: -5000, imageSize: landscape, degrees: 0)
        XCTAssertEqual(moved, CropRect(x: 1400, y: 0, width: 400, height: 200))
    }

    func testResizingNeverLeavesThePhoto() {
        var rng = SystemRandomNumberGenerator()
        for size in [landscape, portrait] {
            for _ in 0..<200 {
                let degrees = Double.random(in: -15...15, using: &rng)
                let ratio: CGFloat? = [nil, nil, 1, 1.5, 2.0 / 3.0].randomElement(using: &rng)!
                let start = CropGeometry.fitted(CropRect(x: size.width * 0.3, y: size.height * 0.3,
                                                         width: size.width * 0.3, height: size.height * 0.3),
                                                imageSize: size, degrees: degrees, ratio: ratio)
                let corner = CropCorner.allCases.randomElement(using: &rng)!
                let dx = CGFloat.random(in: -2500...2500, using: &rng), dy = CGFloat.random(in: -2500...2500, using: &rng)
                var crop = start
                for step in 1...10 {
                    let f = CGFloat(step) / 10
                    crop = CropGeometry.resized(crop, from: start, corner: corner, dx: dx * f, dy: dy * f, ratio: ratio,
                                                minSize: 50, imageSize: size, degrees: degrees)
                    let label = "\(corner) by (\(dx), \(dy)) at \(degrees)° ratio \(String(describing: ratio)) → \(crop)"
                    XCTAssertTrue(showsOnlyPhoto(crop, size, degrees), label)
                    XCTAssertGreaterThanOrEqual(crop.width, 49.9, label)
                    if let ratio { XCTAssertEqual(crop.width / crop.height, ratio, accuracy: 0.01, label) }
                    // The opposite corner is the anchor
                    let d = corner.direction
                    XCTAssertEqual(d.x > 0 ? crop.x : crop.x + crop.width, d.x > 0 ? start.x : start.x + start.width, accuracy: 0.01, label)
                    XCTAssertEqual(d.y > 0 ? crop.y : crop.y + crop.height, d.y > 0 ? start.y : start.y + start.height, accuracy: 0.01, label)
                }
            }
        }
    }

    func testResizingAFreeCropFollowsTheFingerInAnUnrotatedPhoto() {
        let start = CropRect(x: 400, y: 300, width: 600, height: 400)
        let r = CropGeometry.resized(start, from: start, corner: .bottomRight, dx: 200, dy: -100, ratio: nil,
                                     minSize: 50, imageSize: landscape, degrees: 0)
        XCTAssertEqual(r, CropRect(x: 400, y: 300, width: 800, height: 300))
        let far = CropGeometry.resized(start, from: start, corner: .topLeft, dx: -5000, dy: -5000, ratio: nil,
                                       minSize: 50, imageSize: landscape, degrees: 0)
        XCTAssertEqual(far, CropRect(x: 0, y: 0, width: 1000, height: 700))
    }

    // MARK: - Presets

    func testOriginalPresetKeepsThePhotosShape() {
        XCTAssertEqual(CropPreset.original.ratio(imageSize: landscape, portrait: false), 1.5)
        XCTAssertEqual(CropPreset.original.ratio(imageSize: portrait, portrait: true)!, 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertNil(CropPreset.free.ratio(imageSize: landscape, portrait: false))
    }

    func testFixedShapesFollowTheChosenOrientation() {
        XCTAssertEqual(CropPreset.threeTwo.ratio(imageSize: portrait, portrait: true)!, 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(CropPreset.threeTwo.ratio(imageSize: portrait, portrait: false), 1.5)
        XCTAssertEqual(CropPreset.sixteenNine.title(portrait: true), "9:16")
        XCTAssertEqual(CropPreset.sixteenNine.title(portrait: false), "16:9")
        XCTAssertEqual(CropPreset.square.title(portrait: true), "1:1")
        XCTAssertFalse(CropPreset.square.hasOrientation)
        XCTAssertFalse(CropPreset.original.hasOrientation)
        XCTAssertTrue(CropPreset.fourThree.hasOrientation)
    }

    func testSavedCropReopensOnItsShape() {
        func match(_ w: CGFloat, _ h: CGFloat, _ size: CGSize) -> String {
            let m = CropPreset.matching(CropRect(x: 10, y: 10, width: w, height: h), imageSize: size)
            return m.preset.title(portrait: m.portrait)
        }
        XCTAssertEqual(match(900, 600, landscape), "Original")
        XCTAssertEqual(match(600, 900, portrait), "Original")
        XCTAssertEqual(match(600, 900, landscape), "2:3", "a portrait crop of a landscape photo")
        XCTAssertEqual(match(800, 800, landscape), "1:1")
        XCTAssertEqual(match(1600, 900, landscape), "16:9")
        XCTAssertEqual(match(450, 800, portrait), "9:16")
        XCTAssertEqual(match(1000, 371, landscape), "Free")
        // Orientation offered for the next shape follows the photo when the crop has none
        XCTAssertTrue(CropPreset.matching(CropRect(x: 0, y: 0, width: 800, height: 800), imageSize: portrait).portrait)
    }

    // MARK: - Saved files

    /// Every pixel of a white photo, straightened and cropped as large as allowed, is still white.
    func testStraightenedCropsNeverContainBlack() async throws {
        let dir = try TestImages.makeTempDirectory("CropGeometryTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = CropService()
        let size = CGSize(width: 600, height: 400)
        var index = 0
        for degrees in [-15.0, -6, -0.5, 0.3, 4, 15] {
            for ratio: CGFloat in [1.5, 2.0 / 3.0, 1] {
                // The largest centred crop, and one pushed as far into a corner as it will go
                let largest = CropGeometry.largestCentered(ratio: ratio, imageSize: size, degrees: degrees)
                let small = CropRect(x: 250, y: 150, width: 120 * min(1, ratio), height: 120 * min(1, ratio) / ratio)
                let cornered = CropGeometry.moved(CropGeometry.fitted(small, imageSize: size, degrees: degrees),
                                                  toX: 2000, y: -2000, imageSize: size, degrees: degrees)
                for crop in [largest, cornered] {
                    index += 1
                    let url = dir.appendingPathComponent("white-\(index).jpg")
                    try Self.makeWhiteJPEG(at: url, width: 600, height: 400)
                    _ = try await service.applyCrop(to: url, cropRect: crop, rotation: degrees)
                    XCTAssertGreaterThan(try Self.darkestValue(of: url), 235, "\(crop) at \(degrees)°")
                }
            }
        }
    }

    func testOversizedCropRequestIsPulledBackOntoThePhoto() async throws {
        let dir = try TestImages.makeTempDirectory("CropGeometryTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("white.jpg")
        try Self.makeWhiteJPEG(at: url, width: 600, height: 400)
        let service = CropService()
        // The whole frame at 10° would have four black corners
        _ = try await service.applyCrop(to: url, cropRect: CropRect(x: 0, y: 0, width: 600, height: 400), rotation: 10)
        XCTAssertGreaterThan(try Self.darkestValue(of: url), 235)
        let saved = try XCTUnwrap(service.cropMetadata(for: url))
        XCTAssertLessThan(saved.cropWidth, 600, "the sidecar records the crop that was really used")
        let pixels = try XCTUnwrap(ImagePipeline.orientedPixelSize(url: url))
        XCTAssertEqual(pixels.width, saved.cropWidth, accuracy: 1.5)
    }

    /// A plain white photo: anything darker in an edit of it came from outside the picture
    private static func makeWhiteJPEG(at url: URL, width: Int, height: Int) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// The darkest channel value (0–255) anywhere in the image
    private static func darkestValue(of url: URL) throws -> Int {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var darkest = 255
        for i in stride(from: 0, to: bytes.count, by: 4) {
            darkest = min(darkest, Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        }
        return darkest
    }
}
