import XCTest
import CoreImage
import ImageIO
@testable import PhotoTriage

/// Edits of a RAW+JPEG pair are developed from the RAW and written over the paired JPEG.
///
/// The fixtures are genuine RAW files (synthetic linear DNGs), so these run the real
/// `CIRAWFilter` path on both macOS and iPadOS.
final class RAWEditTests: XCTestCase {
    private var dir: URL!
    private var jpeg: URL!
    private var raw: URL!
    private let service = CropService()

    override func setUp() async throws {
        dir = try TestImages.makeTempDirectory("RAWEditTests")
        jpeg = dir.appendingPathComponent("IMG_0001.JPG")
        raw = dir.appendingPathComponent("IMG_0001.DNG")
        // The camera JPEG is flat grey; the RAW is a horizontal ramp that is clearly red. Anything
        // red in an edited JPEG can therefore only have come from the RAW.
        try TestImages.makeJPEG(at: jpeg, width: 600, height: 400, gray: 0.5,
                                captureDate: "2024:03:02 11:12:13")
        try Self.makeRamp(at: raw)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Linear ramp from black (left) to sensor white (right), with a red cast.
    private static func makeRamp(at url: URL, width: Int = 600, height: Int = 400, orientation: UInt16 = 1) throws {
        try TestImages.makeLinearDNG(at: url, width: width, height: height, orientation: orientation) { x, _ in
            let v = Double(x) / Double(width - 1)
            return (UInt16(v * 65535), UInt16(v * 0.45 * 65535), UInt16(v * 0.35 * 65535))
        }
    }

    private func pixelSize(of url: URL) -> CGSize? { ImagePipeline.orientedPixelSize(url: url) }

    // MARK: - Developing

    func testSyntheticDNGIsDevelopedAtItsNativeSize() throws {
        XCTAssertTrue(RAWDeveloper.canDevelop(raw))
        XCTAssertEqual(RAWDeveloper.orientedPixelSize(url: raw), CGSize(width: 600, height: 400))
    }

    func testDevelopedImageIsUpright() throws {
        let rotated = dir.appendingPathComponent("IMG_0002.DNG")
        try Self.makeRamp(at: rotated, orientation: 6)   // stored landscape, displayed portrait
        XCTAssertEqual(RAWDeveloper.orientedPixelSize(url: rotated), CGSize(width: 400, height: 600))
    }

    func testPreviewRenderIsDownscaled() throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let session = try XCTUnwrap(RAWPreviewSession(url: raw, maxPixel: 150, colorSpace: space))
        XCTAssertEqual(session.fullSize, CGSize(width: 600, height: 400))
        let preview = try XCTUnwrap(session.render(.init()))
        XCTAssertEqual(max(preview.width, preview.height), 150)
    }

    func testUnreadableRAWIsNotDevelopable() throws {
        let junk = dir.appendingPathComponent("IMG_0003.DNG")
        try Data("not a raw file".utf8).write(to: junk)
        XCTAssertFalse(RAWDeveloper.canDevelop(junk))
        XCTAssertFalse(RAWDeveloper.canDevelop(jpeg), "a JPEG is not a RAW source")
    }

    // MARK: - Splitting the edit

    func testNegativeExposureMovesToTheRAWStage() {
        var adj = ImageAdjustments()
        adj.exposure = -1.5; adj.shadows = 0.4
        let split = RAWDeveloper.split(adj)
        XCTAssertEqual(split.rawExposure, -1.5)
        XCTAssertEqual(split.remaining.exposure, 0)
        XCTAssertEqual(split.remaining.shadows, 0.4)
    }

    func testPositiveExposureStaysInTheToneStage() {
        var adj = ImageAdjustments()
        adj.exposure = 1
        let split = RAWDeveloper.split(adj)
        XCTAssertEqual(split.rawExposure, 0)
        XCTAssertEqual(split.remaining, adj, "the tone mapper's shoulder handles +EV without clipping")
    }

    // MARK: - Saving

    func testEditIsDevelopedFromTheRAWAndReplacesTheJPEG() async throws {
        let cameraJPEG = try Data(contentsOf: jpeg)
        let rawBefore = try Data(contentsOf: raw)

        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 300, y: 100, width: 240, height: 200),
                                        sourceURL: raw)

        XCTAssertEqual(pixelSize(of: jpeg), CGSize(width: 240, height: 200))
        let color = try TestImages.averageColor(of: jpeg)
        XCTAssertGreaterThan(color.r, color.b + 40, "pixels came from the red RAW, not the grey JPEG")

        XCTAssertEqual(try Data(contentsOf: service.backupURL(for: jpeg)), cameraJPEG, "camera JPEG is backed up")
        XCTAssertEqual(try Data(contentsOf: raw), rawBefore, "the RAW is never modified")
        XCTAssertTrue(try XCTUnwrap(service.cropMetadata(for: jpeg)).editedFromRAW)
    }

    func testEditFromRAWKeepsTheJPEGsMetadata() async throws {
        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 0, y: 0, width: 600, height: 400),
                                        sourceURL: raw)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2024:03:02 11:12:13")
        let comment = try XCTUnwrap(exif[kCGImagePropertyExifUserComment] as? String)
        XCTAssertTrue(comment.contains("developed from IMG_0001.DNG"), comment)
    }

    func testCropIsTakenFromTheRightPartOfTheRAW() async throws {
        // The ramp brightens left → right, so a crop from the right must be brighter
        let left = dir.appendingPathComponent("left.JPG"), right = dir.appendingPathComponent("right.JPG")
        for url in [left, right] { try FileManager.default.copyItem(at: jpeg, to: url) }
        _ = try await service.applyCrop(to: left, cropRect: CropRect(x: 30, y: 0, width: 100, height: 400), sourceURL: raw)
        _ = try await service.applyCrop(to: right, cropRect: CropRect(x: 470, y: 0, width: 100, height: 400), sourceURL: raw)
        XCTAssertGreaterThan(try TestImages.averageColor(of: right).r, try TestImages.averageColor(of: left).r + 60)
    }

    func testToneAdjustmentsApplyToTheDevelopedRAW() async throws {
        let plain = dir.appendingPathComponent("plain.JPG"), lifted = dir.appendingPathComponent("lifted.JPG")
        for url in [plain, lifted] { try FileManager.default.copyItem(at: jpeg, to: url) }
        let shadows = CropRect(x: 20, y: 0, width: 80, height: 400)
        var adj = ImageAdjustments(); adj.shadows = 1
        _ = try await service.applyCrop(to: plain, cropRect: shadows, sourceURL: raw)
        _ = try await service.applyCrop(to: lifted, cropRect: shadows, adjustments: adj, sourceURL: raw)
        XCTAssertGreaterThan(try TestImages.averageColor(of: lifted).r, try TestImages.averageColor(of: plain).r + 10)
    }

    /// −EV must act on sensor data while the RAW is developed, not as a gain on the finished render.
    func testNegativeExposureIsAppliedWhileDeveloping() async throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let middle = CGRect(x: 280, y: 180, width: 40, height: 40)
        var adj = ImageAdjustments(); adj.exposure = -1

        // What each approach would produce for the middle of the ramp
        let filter = try XCTUnwrap(RAWDeveloper.filter(for: raw))
        let rawStage = try XCTUnwrap(RAWDeveloper.developedImage(from: filter, exposure: -1, maxPixel: nil))
        let plain = try XCTUnwrap(RAWDeveloper.developedImage(from: filter, exposure: 0, maxPixel: nil))
        func render(_ image: CIImage) throws -> Double {
            let cg = try XCTUnwrap(CIContext.shared.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space))
            return try TestImages.averageColor(of: cg, in: middle).r
        }
        let expected = try render(rawStage)
        let gainOnRender = try render(adj.applyingCI(to: plain, colorSpace: space))
        XCTAssertGreaterThan(abs(expected - gainOnRender), 8, "the two approaches must be distinguishable")

        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 0, y: 0, width: 600, height: 400),
                                        adjustments: adj, sourceURL: raw)
        let saved = try TestImages.averageColor(of: jpeg, in: middle).r
        XCTAssertLessThan(abs(saved - expected), 4)
        XCTAssertGreaterThan(abs(saved - gainOnRender), 4)
    }

    func testPreviewMatchesTheSavedFile() async throws {
        var adj = ImageAdjustments()
        adj.exposure = -0.7; adj.shadows = 0.5; adj.contrast = 0.3; adj.saturation = 0.2
        let space = RAWDeveloper.outputColorSpace(matching: jpeg)
        let session = try XCTUnwrap(RAWPreviewSession(url: raw, maxPixel: 600, colorSpace: space))
        let preview = try XCTUnwrap(session.render(adj))

        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 0, y: 0, width: 600, height: 400),
                                        adjustments: adj, sourceURL: raw)

        for x in stride(from: 60, through: 540, by: 120) {
            let region = CGRect(x: x - 15, y: 185, width: 30, height: 30)
            let shown = try TestImages.averageColor(of: preview, in: region)
            let saved = try TestImages.averageColor(of: jpeg, in: region)
            XCTAssertEqual(shown.r, saved.r, accuracy: 5, "red at x=\(x)")
            XCTAssertEqual(shown.g, saved.g, accuracy: 5, "green at x=\(x)")
            XCTAssertEqual(shown.b, saved.b, accuracy: 5, "blue at x=\(x)")
        }
    }

    func testUndevelopableRAWSourceFailsWithoutTouchingTheJPEG() async throws {
        let junk = dir.appendingPathComponent("IMG_0009.DNG")
        try Data("not a raw file".utf8).write(to: junk)
        let before = try Data(contentsOf: jpeg)
        do {
            _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 0, y: 0, width: 100, height: 100), sourceURL: junk)
            XCTFail("expected rawDevelopFailed")
        } catch CropError.rawDevelopFailed {
            XCTAssertEqual(try Data(contentsOf: jpeg), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: service.backupURL(for: jpeg).path),
                           "a failed edit must not leave the photo looking edited")
        }
    }

    // MARK: - Choosing the edit source

    func testPairIsEditedFromItsRAW() {
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        XCTAssertEqual(plan.sourceURL, raw)
        XCTAssertTrue(plan.editsRAW)
        XCTAssertNil(plan.cropHint)
        XCTAssertTrue(plan.adjustments.isIdentity)
    }

    func testJPEGWithoutRAWIsEditedInPlace() {
        XCTAssertEqual(EditPlan.make(jpegURL: jpeg, rawURL: nil), EditPlan())
    }

    func testUndevelopableRAWFallsBackToTheJPEG() throws {
        let junk = dir.appendingPathComponent("IMG_0009.DNG")
        try Data("not a raw file".utf8).write(to: junk)
        XCTAssertNil(EditPlan.make(jpegURL: jpeg, rawURL: junk).sourceURL)
    }

    func testReEditingRestoresThePreviousRAWEdit() async throws {
        var adj = ImageAdjustments(); adj.exposure = -0.5; adj.vibrance = 0.3
        let crop = CropRect(x: 50, y: 40, width: 400, height: 300)
        _ = try await service.applyCrop(to: jpeg, cropRect: crop, rotation: 1.5, adjustments: adj, sourceURL: raw)

        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        XCTAssertEqual(plan.sourceURL, raw)
        XCTAssertEqual(plan.cropHint, crop)
        XCTAssertEqual(plan.rotation, 1.5)
        XCTAssertEqual(plan.adjustments, adj)
    }

    func testPreviousJPEGEditIsRescaledIntoRAWSpace() async throws {
        // A RAW that is larger than the camera JPEG (cameras often crop a few sensor pixels,
        // or the JPEG was shot at a smaller size)
        let big = dir.appendingPathComponent("IMG_0001-big.DNG")
        try Self.makeRamp(at: big, width: 1200, height: 800)
        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 100, y: 50, width: 300, height: 200))

        let plan = EditPlan.make(jpegURL: jpeg, rawURL: big)
        XCTAssertEqual(plan.sourceURL, big)
        XCTAssertEqual(plan.cropHint, CropRect(x: 200, y: 100, width: 600, height: 400))
    }

    func testEditedJPEGWithoutRAWIsReEditedFromItsBackup() async throws {
        let crop = CropRect(x: 10, y: 20, width: 300, height: 200)
        _ = try await service.applyCrop(to: jpeg, cropRect: crop)
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: nil)
        XCTAssertEqual(plan.sourceURL, service.backupURL(for: jpeg))
        XCTAssertEqual(plan.cropHint, crop)
    }

    // MARK: - Through AppState (undo, pairs)

    @MainActor
    func testRAWEditOfAPairIsUndoable() async throws {
        let cameraJPEG = try Data(contentsOf: jpeg)
        let appState = AppState()
        await appState.openFolder(dir)
        await appState.analysisTask?.value
        let asset = try XCTUnwrap(appState.folder?.images.first { $0.isPair })
        XCTAssertEqual(asset.rawURL?.lastPathComponent, "IMG_0001.DNG")

        let plan = await Task.detached { [jpeg, raw] in EditPlan.make(jpegURL: jpeg!, rawURL: raw) }.value
        let ok = await appState.applyEdit(to: asset, cropRect: CropRect(x: 0, y: 0, width: 300, height: 300),
                                          rotation: 0, adjustments: .init(), sourceURL: plan.sourceURL)
        XCTAssertTrue(ok)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(pixelSize(of: jpeg), CGSize(width: 300, height: 300))
        XCTAssertEqual(asset.imageSize, CGSize(width: 300, height: 300))

        appState.undo()
        XCTAssertEqual(try Data(contentsOf: jpeg), cameraJPEG)
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.backupURL(for: jpeg).path))
    }
}
