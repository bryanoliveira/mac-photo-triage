import XCTest
import CoreImage
import ImageIO
@testable import PhotoTriage

/// Edits whose tone source is the RAW are developed from it and written to the paired JPEG;
/// crop-only edits stay on the camera JPEG; RAW-only photos get their JPEG from the first edit.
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

    func testPairStartsOnTheCameraJPEGAndOffersTheRAW() {
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        XCTAssertTrue(plan.canEdit)
        XCTAssertTrue(plan.canChooseSource)
        XCTAssertFalse(plan.usesRAW, "crop and straighten must not re-develop the photo")
        XCTAssertNil(plan.sourceURL(usingRAW: false), "the JPEG itself")
        XCTAssertEqual(plan.sourceURL(usingRAW: true), raw)
        XCTAssertEqual(plan.outputURL, jpeg)
        XCTAssertNil(plan.cropHint)
        XCTAssertTrue(plan.adjustments.isIdentity)
    }

    func testJPEGWithoutRAWHasNoSourceChoice() {
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: nil)
        XCTAssertTrue(plan.canEdit)
        XCTAssertFalse(plan.canChooseSource)
        XCTAssertNil(plan.sourceURL(usingRAW: true), "asking for a RAW that is not there edits the JPEG")
    }

    func testUndevelopableRAWIsNotOffered() throws {
        let junk = dir.appendingPathComponent("IMG_0009.DNG")
        try Data("not a raw file".utf8).write(to: junk)
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: junk)
        XCTAssertTrue(plan.canEdit)
        XCTAssertFalse(plan.canChooseSource)
        XCTAssertNil(plan.rawSourceURL)
    }

    func testCropOfAPairKeepsTheCameraRendering() async throws {
        // The default plan: geometry only, straight on the camera JPEG
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 300, y: 100, width: 240, height: 200),
                                        rotation: 2, sourceURL: plan.sourceURL(usingRAW: plan.usesRAW))
        XCTAssertEqual(pixelSize(of: jpeg), CGSize(width: 240, height: 200))
        let color = try TestImages.averageColor(of: jpeg, in: CGRect(x: 80, y: 60, width: 80, height: 80))
        XCTAssertEqual(color.r, color.b, accuracy: 4, "still the grey camera JPEG, not the red RAW")
        XCTAssertFalse(try XCTUnwrap(service.cropMetadata(for: jpeg)).editedFromRAW)
    }

    func testReEditingRestoresThePreviousRAWEdit() async throws {
        var adj = ImageAdjustments(); adj.exposure = -0.5; adj.vibrance = 0.3
        let crop = CropRect(x: 50, y: 40, width: 400, height: 300)
        _ = try await service.applyCrop(to: jpeg, cropRect: crop, rotation: 1.5, adjustments: adj, sourceURL: raw)

        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        XCTAssertTrue(plan.usesRAW, "the edit was made from the RAW, so it reopens on the RAW")
        XCTAssertEqual(plan.sourceURL(usingRAW: plan.usesRAW), raw)
        XCTAssertEqual(plan.sourceURL(usingRAW: false), service.backupURL(for: jpeg), "JPEG = the camera original")
        XCTAssertEqual(plan.cropHint, crop)
        XCTAssertEqual(plan.rotation, 1.5)
        XCTAssertEqual(plan.adjustments, adj)
    }

    func testReEditingAJPEGEditOfAPairStaysOnTheJPEG() async throws {
        var adj = ImageAdjustments(); adj.shadows = 0.4
        let crop = CropRect(x: 10, y: 20, width: 300, height: 200)
        _ = try await service.applyCrop(to: jpeg, cropRect: crop, adjustments: adj)

        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        XCTAssertFalse(plan.usesRAW)
        XCTAssertTrue(plan.canChooseSource)
        XCTAssertEqual(plan.sourceURL(usingRAW: plan.usesRAW), service.backupURL(for: jpeg))
        XCTAssertEqual(plan.cropHint, crop)
        XCTAssertEqual(plan.adjustments, adj)
    }

    func testRAWEditWhoseRAWIsGoneReopensOnTheJPEG() async throws {
        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 50, y: 40, width: 400, height: 300), sourceURL: raw)
        let plan = EditPlan.make(jpegURL: jpeg, rawURL: nil)
        XCTAssertFalse(plan.usesRAW)
        XCTAssertEqual(plan.sourceURL(usingRAW: false), service.backupURL(for: jpeg))
        // The RAW-space crop is not trusted for the JPEG: a centred crop of the current size
        XCTAssertEqual(plan.cropHint, CropRect(x: 100, y: 50, width: 400, height: 300))
    }

    func testCropIsRescaledWhenTheSourcesDifferInSize() {
        // A RAW twice the size of the camera JPEG (the JPEG was shot at a smaller size)
        let inJPEG = CropRect(x: 100, y: 50, width: 300, height: 200)
        let inRAW = inJPEG.scaled(from: CGSize(width: 600, height: 400), to: CGSize(width: 1200, height: 800))
        XCTAssertEqual(inRAW, CropRect(x: 200, y: 100, width: 600, height: 400))
        XCTAssertEqual(inRAW.scaled(from: CGSize(width: 1200, height: 800), to: CGSize(width: 600, height: 400)), inJPEG)
        XCTAssertEqual(inJPEG.scaled(from: .zero, to: CGSize(width: 10, height: 10)), inJPEG)
    }

    // MARK: - RAW-only photos

    /// A folder holding just the RAW
    private func makeRAWOnly() throws -> (raw: URL, jpeg: URL) {
        try FileManager.default.removeItem(at: jpeg)
        return (raw, jpeg)
    }

    func testDevelopedJPEGIsNamedAfterTheRAW() {
        let folder = URL(fileURLWithPath: "/photos")
        XCTAssertEqual(RAWDeveloper.developedJPEGURL(for: folder.appendingPathComponent("IMG_1.CR3")).lastPathComponent, "IMG_1.JPG")
        XCTAssertEqual(RAWDeveloper.developedJPEGURL(for: folder.appendingPathComponent("dsc_2.nef")).lastPathComponent, "dsc_2.jpg")
    }

    func testRAWOnlyPhotoIsEditedFromItsRAW() throws {
        let (raw, jpeg) = try makeRAWOnly()
        let plan = EditPlan.make(jpegURL: nil, rawURL: raw)
        XCTAssertTrue(plan.canEdit)
        XCTAssertFalse(plan.canChooseSource)
        XCTAssertTrue(plan.usesRAW)
        XCTAssertTrue(plan.createsJPEG)
        XCTAssertEqual(plan.outputURL, jpeg)
        XCTAssertEqual(plan.sourceURL(usingRAW: false), raw, "there is no JPEG to fall back to")
    }

    func testUndevelopableRAWOnlyPhotoCannotBeEdited() throws {
        let junk = dir.appendingPathComponent("IMG_0009.DNG")
        try Data("not a raw file".utf8).write(to: junk)
        XCTAssertFalse(EditPlan.make(jpegURL: nil, rawURL: junk).canEdit)
    }

    func testFirstEditOfARAWOnlyPhotoCreatesItsJPEG() async throws {
        let (raw, jpeg) = try makeRAWOnly()
        let rawBefore = try Data(contentsOf: raw)
        _ = try await service.applyCrop(to: jpeg, cropRect: CropRect(x: 300, y: 100, width: 240, height: 200),
                                        sourceURL: raw)

        XCTAssertEqual(pixelSize(of: jpeg), CGSize(width: 240, height: 200))
        let color = try TestImages.averageColor(of: jpeg)
        XCTAssertGreaterThan(color.r, color.b + 40)
        XCTAssertEqual(try Data(contentsOf: raw), rawBefore, "the RAW is never modified")
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.backupURL(for: jpeg).path),
                       "there is no camera JPEG to back up")
        let meta = try XCTUnwrap(service.cropMetadata(for: jpeg))
        XCTAssertTrue(meta.editedFromRAW)
        XCTAssertEqual(meta.developedOnly, true)

        // Camera metadata comes from the RAW, and the file reads as a normal upright 8-bit JPEG
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        XCTAssertEqual(tiff[kCGImagePropertyTIFFModel] as? String, TestImages.dngModel)
        XCTAssertEqual(props[kCGImagePropertyDepth] as? Int, 8)
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? UInt32 ?? 1, 1)
    }

    func testReEditingADevelopedJPEGStartsFromTheRAWAgain() async throws {
        let (raw, jpeg) = try makeRAWOnly()
        var adj = ImageAdjustments(); adj.exposure = -1
        let full = CropRect(x: 0, y: 0, width: 600, height: 400)
        _ = try await service.applyCrop(to: jpeg, cropRect: full, adjustments: adj, sourceURL: raw)
        let once = try TestImages.averageColor(of: jpeg)

        let plan = EditPlan.make(jpegURL: jpeg, rawURL: raw)
        XCTAssertFalse(plan.canChooseSource, "its JPEG is our own development, not a camera rendering")
        XCTAssertFalse(plan.createsJPEG)
        XCTAssertEqual(plan.sourceURL(usingRAW: false), raw)
        XCTAssertEqual(plan.adjustments, adj)
        XCTAssertEqual(plan.cropHint, full)

        // Saving the restored settings again gives the same picture — the exposure is not stacked
        _ = try await service.applyCrop(to: jpeg, cropRect: full, adjustments: plan.adjustments,
                                        sourceURL: plan.sourceURL(usingRAW: plan.usesRAW))
        XCTAssertEqual(try TestImages.averageColor(of: jpeg).r, once.r, accuracy: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.backupURL(for: jpeg).path))
        XCTAssertEqual(service.cropMetadata(for: jpeg)?.developedOnly, true)
    }

    func testFailedDevelopmentLeavesNoJPEGBehind() async throws {
        let junk = dir.appendingPathComponent("IMG_0009.DNG")
        try Data("not a raw file".utf8).write(to: junk)
        let output = RAWDeveloper.developedJPEGURL(for: junk)
        do {
            _ = try await service.applyCrop(to: output, cropRect: CropRect(x: 0, y: 0, width: 100, height: 100), sourceURL: junk)
            XCTFail("expected rawDevelopFailed")
        } catch CropError.rawDevelopFailed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testEditingAMissingJPEGWithoutARAWFails() async throws {
        let missing = dir.appendingPathComponent("nope.JPG")
        do {
            _ = try await service.applyCrop(to: missing, cropRect: CropRect(x: 0, y: 0, width: 10, height: 10))
            XCTFail("expected loadFailed")
        } catch CropError.loadFailed {}
    }

    // MARK: - Through AppState (undo, pairs)

    @MainActor
    private func openFolder() async -> AppState {
        let appState = AppState()
        await appState.openFolder(dir)
        await appState.analysisTask?.value
        return appState
    }

    @MainActor
    func testRAWEditOfAPairIsUndoable() async throws {
        let cameraJPEG = try Data(contentsOf: jpeg)
        let appState = await openFolder()
        let asset = try XCTUnwrap(appState.folder?.images.first { $0.isPair })
        XCTAssertEqual(asset.rawURL?.lastPathComponent, "IMG_0001.DNG")

        let plan = await Task.detached { [jpeg, raw] in EditPlan.make(jpegURL: jpeg, rawURL: raw) }.value
        let ok = await appState.applyEdit(to: asset, cropRect: CropRect(x: 0, y: 0, width: 300, height: 300),
                                          rotation: 0, adjustments: .init(), sourceURL: plan.sourceURL(usingRAW: true))
        XCTAssertTrue(ok)
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(pixelSize(of: jpeg), CGSize(width: 300, height: 300))
        XCTAssertEqual(asset.imageSize, CGSize(width: 300, height: 300))
        XCTAssertGreaterThan(try TestImages.averageColor(of: jpeg).r, try TestImages.averageColor(of: jpeg).b + 40)

        appState.undo()
        XCTAssertEqual(try Data(contentsOf: jpeg), cameraJPEG)
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.backupURL(for: jpeg).path))
    }

    @MainActor
    func testEditingARAWOnlyPhotoTurnsItIntoAPair() async throws {
        let (raw, jpeg) = try makeRAWOnly()
        let appState = await openFolder()
        let asset = try XCTUnwrap(appState.folder?.images.first)
        XCTAssertNil(asset.jpegURL)
        XCTAssertEqual(asset.displayURL.lastPathComponent, raw.lastPathComponent)
        try asset.markKept()

        let ok = await appState.applyEdit(to: asset, cropRect: CropRect(x: 0, y: 0, width: 300, height: 200),
                                          rotation: 0, adjustments: .init(), sourceURL: raw)
        XCTAssertTrue(ok)
        XCTAssertNil(appState.errorMessage)
        XCTAssertTrue(asset.isPair)
        XCTAssertEqual(asset.displayURL.lastPathComponent, jpeg.lastPathComponent)
        XCTAssertEqual(asset.imageSize, CGSize(width: 300, height: 200))
        XCTAssertTrue(asset.isKept, "the decision made on the RAW carries over to the pair")
        XCTAssertTrue(FileManager.default.fileExists(atPath: jpeg.appendingPathExtension("keep").path))

        // Undo removes the developed JPEG; the photo is RAW-only again, decision intact
        appState.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: jpeg.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jpeg.appendingPathExtension("keep").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.sidecarURL(for: jpeg).path))
        XCTAssertNil(asset.jpegURL)
        XCTAssertEqual(asset.displayURL.lastPathComponent, raw.lastPathComponent)
        XCTAssertTrue(asset.isKept)

        appState.redo()
        XCTAssertEqual(pixelSize(of: jpeg), CGSize(width: 300, height: 200))
        XCTAssertTrue(asset.isPair)
        XCTAssertTrue(asset.isKept)

        // A rescan sees an ordinary pair
        await appState.folder?.scan()
        XCTAssertEqual(appState.folder?.images.count, 1)
        XCTAssertEqual(appState.folder?.images.first?.isPair, true)
    }

    @MainActor
    func testRotatingARAWOnlyPhotoAsksForAJPEGFirst() async throws {
        let (_, jpeg) = try makeRAWOnly()
        let appState = await openFolder()
        let asset = try XCTUnwrap(appState.folder?.images.first)
        await appState.rotate(asset, clockwise: true)
        XCTAssertNotNil(appState.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jpeg.path))
        XCTAssertFalse(appState.canUndo)
    }
}
