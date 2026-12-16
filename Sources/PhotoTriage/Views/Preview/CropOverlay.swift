import SwiftUI
import ImageIO
import CoreImage

/// Edit overlay: crop handles, right sidebar with preset picker, horizon slider, and tone adjustments.
struct CropOverlay: View {
    /// What the photo can be edited from: the camera JPEG and/or its RAW
    let plan: EditPlan
    /// Tone source chosen in the sidebar: the RAW's data (developed through `RAWDeveloper`) or
    /// the camera JPEG. Crop and straighten apply to whichever is shown.
    @Binding var usesRAW: Bool
    @Binding var cropRect: CropRect?
    @Binding var preset: CropPreset
    @Binding var imageSize: CGSize
    @Binding var fineRotation: Double   // degrees, ±15°, baked in on apply
    @Binding var adjustments: ImageAdjustments
    /// Exact crop rect (in original pixel space) to restore when re-entering Edit mode.
    var initialCropHint: CropRect? = nil
    /// Show red/blue clipping on the *adjusted* preview
    var showClippingWarnings: Bool = false

    // Base image (thumbnail at display resolution, EXIF-corrected)
    @State private var image: PlatformImage?
    @State private var baseCGImage: CGImage?
    /// The RAW held open for the preview when `url` is a RAW file
    @State private var rawSession: RAWPreviewSession?
    /// True while a source is being opened (a RAW can take a moment to develop)
    @State private var isLoadingSource = false
    /// Bumped whenever a source finishes loading, so the adjusted preview re-renders from it
    @State private var loadGeneration = 0
    // CI-adjusted version of `image`, updated asynchronously when adjustments change
    @State private var adjustedImage: PlatformImage?
    @State private var histogram: Histogram?
    @State private var clippingMasks: ClippingAnalyzer.ClippingMasks?
    @State private var containerSize: CGSize = .zero
    @State private var dragStartCrop: CropRect?
    // True while the user holds the preview-original button or backtick key
    @State private var showingOriginalPreview = false
    /// The photo to compare against: the camera's original JPEG (nil = `image`, when the source
    /// being edited is that JPEG, or there is none because the photo is RAW-only)
    @State private var originalImage: PlatformImage?
    /// Touch: a tap on the photo leaves the original up until the next tap
    @State private var originalPinned = false
    /// Touch: a finger resting on the photo shows the original until it lifts
    @State private var originalHeldByTouch = false
    @State private var pressStart: Date?
    @State private var pressMoved = false
    @State private var holdTask: Task<Void, Never>?
    /// Which way round a fixed crop shape is; follows the photo until the user flips it
    @State private var portrait = false

    /// Visible corner-handle diameter, and the (larger, on touch screens) area that grabs it
    private let handleSize: CGFloat = Platform.isTouch ? 20 : 12
    private let handleHitSize: CGFloat = Platform.isTouch ? 48 : 12
    /// Margin around the photo while editing, so on a touch screen the corner handles stay
    /// clear of the screen edges (and their system edge gestures)
    private let canvasInset: CGFloat = Platform.isTouch ? 24 : 0
    private let minCropSize: CGFloat = 50
    private let sidebarWidth: CGFloat = 260

    private var displayImage: PlatformImage? { adjustedImage ?? image }

    private var showsOriginal: Bool { showingOriginalPreview || originalPinned || originalHeldByTouch }

    /// Aspect ratio the crop is locked to (nil = free)
    private var lockedRatio: CGFloat? { preset.ratio(imageSize: imageSize, portrait: portrait) }

    /// The file whose pixels are being edited
    private var url: URL { plan.sourceURL(usingRAW: usesRAW) ?? plan.outputURL }

    private var displayedImageRect: CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else { return .zero }
        let available = CGSize(width: max(1, containerSize.width - 2 * canvasInset),
                               height: max(1, containerSize.height - 2 * canvasInset))
        let imageAspect = imageSize.width / imageSize.height
        let containerAspect = available.width / available.height
        let (w, h): (CGFloat, CGFloat)
        if imageAspect > containerAspect {
            w = available.width; h = w / imageAspect
        } else {
            h = available.height; w = h * imageAspect
        }
        return CGRect(
            x: (containerSize.width - w) / 2,
            y: (containerSize.height - h) / 2,
            width: w, height: h
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack {
                    Color.black

                    if showsOriginal {
                        originalPreviewLayer
                    } else {
                        editLayer
                    }
                }
                .clipped()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(showsOriginal ? nil : moveCropGesture())
                // Touch: tap the photo to flip to the original and back, or rest a finger on it
                .simultaneousGesture(compareGesture(), including: Platform.isTouch ? .all : .subviews)
                .onAppear { containerSize = geometry.size }
                .onChange(of: geometry.size) { _, size in containerSize = size }
            }

            EditSidebarPanel(
                preset: $preset,
                portrait: $portrait,
                fineRotation: $fineRotation,
                adjustments: $adjustments,
                showingOriginalPreview: $showingOriginalPreview,
                histogram: histogram,
                plan: plan,
                usesRAW: $usesRAW,
                isLoadingSource: isLoadingSource
            )
            .frame(width: sidebarWidth)
            .background(Color.windowBackground)
        }
        // Backtick key (key code 50 on standard keyboards) — hold for original preview
        .background(
            HoldKeyMonitor(keyCode: 50, isPressed: $showingOriginalPreview)
        )
        .task(id: url) {
            // Switching the tone source swaps the picture under the same edit: the crop is carried
            // over (rescaled if the RAW and the JPEG differ in size) and the old picture stays up
            // until the new one is ready.
            let carried = cropRect.map { (rect: $0, size: imageSize) }
            if carried == nil {
                image = nil
                baseCGImage = nil
                adjustedImage = nil
                rawSession = nil
            }
            isLoadingSource = true
            let loaded = url.isRAW ? await loadRAW() : await loadImage()
            guard !Task.isCancelled else { return }
            isLoadingSource = false
            guard loaded else {
                // The RAW could not be opened after all: stay on the camera JPEG
                if usesRAW, plan.jpegAvailable { usesRAW = false }
                return
            }
            loadGeneration += 1
            guard imageSize.width > 0, imageSize.height > 0 else { return }
            if let carried {
                cropRect = CropGeometry.fitted(carried.rect.scaled(from: carried.size, to: imageSize),
                                               imageSize: imageSize, degrees: fineRotation, ratio: lockedRatio)
            } else if let hint = initialCropHint {
                // Re-editing: reopen on the shape the crop was saved with
                let match = CropPreset.matching(hint, imageSize: imageSize)
                preset = match.preset
                portrait = match.portrait
                cropRect = CropGeometry.fitted(hint, imageSize: imageSize, degrees: fineRotation,
                                               ratio: match.preset.ratio(imageSize: imageSize, portrait: match.portrait))
            } else {
                // A new edit starts on the whole photo, locked to the photo's own shape, and the
                // fixed shapes are offered the same way round as the photo
                preset = .original
                portrait = imageSize.height > imageSize.width
                cropRect = CropGeometry.largestCentered(ratio: nil, imageSize: imageSize, degrees: fineRotation)
            }
        }
        .task(id: PreviewRenderKey(adjustments: adjustments, clipping: showClippingWarnings,
                                   hasImage: baseCGImage != nil, generation: loadGeneration)) {
            await renderAdjustmentPreview()
        }
        .onChange(of: preset)   { _, _ in originalPinned = false; reshapeCropToPreset() }
        .onChange(of: portrait) { _, _ in originalPinned = false; reshapeCropToPreset() }
        .onChange(of: fineRotation) { old, new in originalPinned = false; refitCrop(from: old, to: new) }
        // Touching a control means "show me what it does", not the original
        .onChange(of: adjustments) { _, _ in originalPinned = false }
        .onChange(of: usesRAW) { _, _ in originalPinned = false }
        .onDisappear { holdTask?.cancel() }
    }

    // MARK: - Image layers

    @ViewBuilder
    private var originalPreviewLayer: some View {
        if let img = originalImage ?? image {
            Image(platformImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(canvasInset)

            // "Original" badge
            VStack {
                HStack {
                    Text(originalPinned ? "ORIGINAL · TAP TO RETURN" : "ORIGINAL")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(10)
                    Spacer()
                }
                Spacer()
            }
        } else {
            ProgressView()
        }
    }

    /// The adjusted image with (optional) clipping masks stacked exactly on top of it
    @ViewBuilder
    private func adjustedImageStack(_ img: PlatformImage) -> some View {
        ZStack {
            Image(platformImage: img).resizable()
            if showClippingWarnings, let masks = clippingMasks {
                Image(platformImage: masks.highlights).resizable().opacity(0.85)
                Image(platformImage: masks.shadows).resizable().opacity(0.85)
            }
        }
        .aspectRatio(img.size, contentMode: .fit)
    }

    @ViewBuilder
    private var editLayer: some View {
        if let img = displayImage {
            adjustedImageStack(img)
                .rotationEffect(.degrees(fineRotation))
                .padding(canvasInset)

            if let crop = cropRect {
                let displayCrop = toDisplay(crop)
                Canvas { ctx, size in
                    var combined = Path(CGRect(origin: .zero, size: size))
                    combined.addRect(displayCrop)
                    ctx.fill(combined, with: .color(Color.black.opacity(0.5)),
                             style: FillStyle(eoFill: true))
                }
            } else {
                Color.black.opacity(0.5)
            }

            if let crop = cropRect {
                let displayCrop = toDisplay(crop)
                let r = displayedImageRect
                adjustedImageStack(img)
                    .rotationEffect(.degrees(fineRotation))
                    .mask {
                        Canvas { ctx, _ in
                            ctx.fill(
                                Path(CGRect(x: displayCrop.minX - r.minX,
                                            y: displayCrop.minY - r.minY,
                                            width: displayCrop.width,
                                            height: displayCrop.height)),
                                with: .color(.white)
                            )
                        }
                    }
                    .padding(canvasInset)

                Rectangle()
                    .stroke(Color.white, lineWidth: 2)
                    .frame(width: displayCrop.width, height: displayCrop.height)
                    .position(x: displayCrop.midX, y: displayCrop.midY)

                ruleOfThirdsGrid(displayCrop: displayCrop)
                cropHandles(displayCrop: displayCrop)
            }

            GuidingGridOverlay()
        } else {
            ProgressView()
        }
    }

    // MARK: - Adjustment preview

    /// Identity of one preview render; `.task(id:)` cancels the previous render when it changes,
    /// so a slow render can never overwrite a newer one.
    private struct PreviewRenderKey: Equatable {
        let adjustments: ImageAdjustments
        let clipping: Bool
        let hasImage: Bool
        let generation: Int
    }

    private func renderAdjustmentPreview() async {
        guard let base = baseCGImage else { return }
        // Coalesce rapid slider movement into one render per frame or so
        try? await Task.sleep(nanoseconds: 12_000_000)
        guard !Task.isCancelled else { return }

        let adj = adjustments
        let clipping = showClippingWarnings
        let session = rawSession
        let result = await Task.detached(priority: .userInitiated) {
            if let session {
                // RAW: re-develop, so exposure acts on sensor data exactly as the saved file will
                return Self.analysed(session.render(adj) ?? base, clipping: clipping)
            }
            return Self.renderPreview(base, adjustments: adj, clipping: clipping)
        }.value
        guard !Task.isCancelled else { return }
        adjustedImage = adj.isIdentity ? image : PlatformImage.from(cgImage: result.image)
        histogram = result.histogram
        clippingMasks = result.masks
    }

    private struct PreviewRender: @unchecked Sendable {
        let image: CGImage
        let histogram: Histogram
        let masks: ClippingAnalyzer.ClippingMasks?
    }

    /// Apply adjustments to the preview-sized base image, plus its histogram and clipping masks.
    private nonisolated static func renderPreview(_ base: CGImage, adjustments: ImageAdjustments,
                                                  clipping: Bool) -> PreviewRender {
        var output = base
        if !adjustments.isIdentity {
            let space = base.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
                ?? CGColorSpace(name: CGColorSpace.sRGB)!
            let adjusted = adjustments.applyingCI(to: CIImage(cgImage: base), colorSpace: space, cubeDimension: 32)
            if let rendered = CIContext.shared.createCGImage(adjusted, from: adjusted.extent,
                                                             format: .RGBA8, colorSpace: space) {
                output = rendered
            }
        }
        return analysed(output, clipping: clipping)
    }

    private nonisolated static func analysed(_ output: CGImage, clipping: Bool) -> PreviewRender {
        PreviewRender(image: output,
                      histogram: Histogram.compute(from: output),
                      masks: clipping ? ClippingAnalyzer.buildMasks(from: output) : nil)
    }

    /// Open a RAW edit source: the plain developed image is the "original" the adjustments start from.
    private func loadRAW() async -> Bool {
        let url = url
        // Same colour space the save will use: the camera JPEG's, when there is one
        let cameraJPEG = plan.jpegAvailable ? (plan.jpegSourceURL ?? plan.outputURL) : nil
        let loaded: (RAWPreviewSession, CGImage)? = await Task.detached(priority: .userInitiated) {
            let space = RAWDeveloper.outputColorSpace(matching: cameraJPEG)
            guard let session = RAWPreviewSession(url: url, maxPixel: 1500, colorSpace: space),
                  let base = session.render(.init()) else { return nil }
            return (session, base)
        }.value
        guard !Task.isCancelled, let (session, base) = loaded else { return false }
        rawSession = session
        image = PlatformImage.from(cgImage: base)
        baseCGImage = base
        imageSize = session.fullSize
        // "Original" means the camera's JPEG, not the RAW as the system develops it
        if let cameraJPEG {
            if originalImage == nil {
                let original = await Task.detached(priority: .userInitiated) { Self.loadJPEGPreview(cameraJPEG) }.value
                originalImage = original.map { PlatformImage.from(cgImage: $0.0) }
            }
        } else {
            originalImage = nil   // RAW-only: the plain developed RAW is all there is
        }
        return true
    }

    // MARK: - Crop decorations

    @ViewBuilder
    private func ruleOfThirdsGrid(displayCrop: CGRect) -> some View {
        let w3 = displayCrop.width / 3
        let h3 = displayCrop.height / 3
        ZStack {
            ForEach(1..<3, id: \.self) { i in
                Rectangle()
                    .fill(Color.white.opacity(0.5))
                    .frame(width: 1, height: displayCrop.height)
                    .position(x: displayCrop.minX + w3 * CGFloat(i), y: displayCrop.midY)
            }
            ForEach(1..<3, id: \.self) { i in
                Rectangle()
                    .fill(Color.white.opacity(0.5))
                    .frame(width: displayCrop.width, height: 1)
                    .position(x: displayCrop.midX, y: displayCrop.minY + h3 * CGFloat(i))
            }
        }
    }

    @ViewBuilder
    private func cropHandles(displayCrop: CGRect) -> some View {
        ForEach(CropCorner.allCases, id: \.self) { corner in
            Circle()
                .fill(Color.white)
                .shadow(color: .black.opacity(Platform.isTouch ? 0.4 : 0), radius: 1.5)
                .frame(width: handleSize, height: handleSize)
                .frame(width: handleHitSize, height: handleHitSize)
                .contentShape(Rectangle())
                .position(handlePosition(corner, in: displayCrop))
                .gesture(resizeCropGesture(corner: corner))
        }
    }

    private func handlePosition(_ corner: CropCorner, in displayCrop: CGRect) -> CGPoint {
        CGPoint(x: corner.direction.x < 0 ? displayCrop.minX : displayCrop.maxX,
                y: corner.direction.y < 0 ? displayCrop.minY : displayCrop.maxY)
    }

    // MARK: - Gestures

    private func moveCropGesture() -> some Gesture {
        // On touch the first few points of a press belong to tap / hold (compare with original)
        DragGesture(minimumDistance: Platform.isTouch ? 10 : 2)
            .onChanged { value in
                guard !showsOriginal else { return }
                if dragStartCrop == nil { dragStartCrop = cropRect }
                guard let start = dragStartCrop else { return }
                moveCropRectFromStart(start, by: value.translation)
            }
            .onEnded { _ in dragStartCrop = nil }
    }

    private func resizeCropGesture(corner: CropCorner) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragStartCrop == nil { dragStartCrop = cropRect }
                guard let start = dragStartCrop else { return }
                resizeCropRectFromStart(start, corner: corner, translation: value.translation)
            }
            .onEnded { _ in dragStartCrop = nil }
    }

    /// Touch comparison with the original: a tap flips to it (and back); a finger held still on
    /// the photo shows it until the finger lifts. Anything that moves is a crop drag instead.
    private func compareGesture() -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if pressStart == nil {
                    pressStart = Date()
                    // A press on a crop handle is a resize, never a comparison
                    pressMoved = startsOnHandle(value.startLocation)
                    holdTask?.cancel()
                    if !pressMoved, !originalPinned {
                        holdTask = Task {
                            try? await Task.sleep(nanoseconds: 350_000_000)
                            guard !Task.isCancelled, !pressMoved else { return }
                            originalHeldByTouch = true
                        }
                    }
                }
                if hypot(value.translation.width, value.translation.height) > 8 {
                    pressMoved = true
                    holdTask?.cancel()
                }
            }
            .onEnded { _ in
                holdTask?.cancel()
                holdTask = nil
                let quick = pressStart.map { Date().timeIntervalSince($0) < 0.35 } ?? false
                pressStart = nil
                if originalHeldByTouch {
                    originalHeldByTouch = false
                } else if !pressMoved, quick {
                    originalPinned.toggle()
                }
            }
    }

    private func startsOnHandle(_ point: CGPoint) -> Bool {
        guard !showsOriginal, let crop = cropRect else { return false }
        let displayCrop = toDisplay(crop)
        return CropCorner.allCases.contains { corner in
            let p = handlePosition(corner, in: displayCrop)
            return abs(p.x - point.x) <= handleHitSize / 2 && abs(p.y - point.y) <= handleHitSize / 2
        }
    }

    // MARK: - Coordinate conversion

    private func toDisplay(_ crop: CropRect) -> CGRect {
        let r = displayedImageRect
        guard r.width > 0, r.height > 0, imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let sx = r.width / imageSize.width
        let sy = r.height / imageSize.height
        return CGRect(x: r.minX + crop.x * sx, y: r.minY + crop.y * sy,
                      width: crop.width * sx, height: crop.height * sy)
    }

    // MARK: - Crop operations

    private func moveCropRectFromStart(_ start: CropRect, by translation: CGSize) {
        let r = displayedImageRect
        guard r.width > 0, r.height > 0 else { return }
        let sx = imageSize.width / r.width
        let sy = imageSize.height / r.height
        cropRect = CropGeometry.moved(cropRect ?? start, toX: start.x + translation.width * sx,
                                      y: start.y + translation.height * sy,
                                      imageSize: imageSize, degrees: fineRotation)
    }

    private func resizeCropRectFromStart(_ start: CropRect, corner: CropCorner, translation: CGSize) {
        let r = displayedImageRect
        guard r.width > 0, r.height > 0 else { return }
        let sx = imageSize.width / r.width
        let sy = imageSize.height / r.height
        cropRect = CropGeometry.resized(cropRect ?? start, from: start, corner: corner,
                                        dx: translation.width * sx, dy: translation.height * sy,
                                        ratio: lockedRatio, minSize: minCropSize,
                                        imageSize: imageSize, degrees: fineRotation)
    }

    /// A new shape (or the same one turned on its side) was chosen: re-shape the crop where it is
    private func reshapeCropToPreset() {
        guard let crop = cropRect else { return }
        cropRect = CropGeometry.fitted(crop, imageSize: imageSize, degrees: fineRotation, ratio: lockedRatio)
    }

    /// The straighten angle changed. The crop must stay on the photo — never over the empty
    /// corners the rotation opens up — so it is pulled in as far as the new angle requires. A crop
    /// that was filling the photo keeps filling it, growing back as the angle returns to zero.
    private func refitCrop(from oldDegrees: Double, to newDegrees: Double) {
        guard let crop = cropRect, crop.width > 0, crop.height > 0 else { return }
        let shape = lockedRatio ?? crop.width / crop.height
        let fullBefore = CropGeometry.largestCentered(ratio: shape, imageSize: imageSize, degrees: oldDegrees)
        let wasFull = abs(crop.x - fullBefore.x) < 1.5 && abs(crop.y - fullBefore.y) < 1.5
            && abs(crop.width - fullBefore.width) < 1.5 && abs(crop.height - fullBefore.height) < 1.5
        cropRect = wasFull
            ? CropGeometry.largestCentered(ratio: shape, imageSize: imageSize, degrees: newDegrees)
            : CropGeometry.fitted(crop, imageSize: imageSize, degrees: newDegrees, ratio: lockedRatio)
    }

    // MARK: - Image loading

    /// Open a JPEG edit source at preview size, upright. `imageSize` is the native pixel size, so
    /// crop coordinates stay in full-resolution pixels.
    private func loadImage() async -> Bool {
        let url = url
        let loaded = await Task.detached(priority: .userInitiated) { Self.loadJPEGPreview(url) }.value
        guard !Task.isCancelled, let (cgImage, size) = loaded else { return false }
        rawSession = nil
        image = PlatformImage.from(cgImage: cgImage)
        baseCGImage = cgImage
        imageSize = size
        originalImage = nil   // this source is the camera's JPEG: `image` is the original
        return true
    }

    /// A ≤1500 px upright preview of a JPEG, with its native (upright) pixel size.
    private nonisolated static func loadJPEGPreview(_ url: URL) -> (CGImage, CGSize)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let orientation = source.exifOrientation

        var nativeSize: CGSize = .zero
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pw = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let ph = props[kCGImagePropertyPixelHeight] as? CGFloat {
            switch orientation {
            case .right, .left, .rightMirrored, .leftMirrored:
                nativeSize = CGSize(width: ph, height: pw)
            default:
                nativeSize = CGSize(width: pw, height: ph)
            }
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1500
        ]
        var cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
        if cgImage == nil, let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            // Fallback: full image with EXIF orientation applied
            cgImage = raw.applyingExifOrientation(orientation) ?? raw
        }
        guard let cgImage else { return nil }
        return (cgImage, nativeSize.width > 0 ? nativeSize : CGSize(width: cgImage.width, height: cgImage.height))
    }
}

// MARK: - Edit sidebar

private struct EditSidebarPanel: View {
    @Binding var preset: CropPreset
    @Binding var portrait: Bool
    @Binding var fineRotation: Double
    @Binding var adjustments: ImageAdjustments
    @Binding var showingOriginalPreview: Bool
    let histogram: Histogram?
    let plan: EditPlan
    @Binding var usesRAW: Bool
    var isLoadingSource = false

    var body: some View {
        VStack(spacing: 0) {
            HistogramView(histogram: histogram)
                .frame(height: 90)
                .padding([.horizontal, .top], 12)
                .padding(.bottom, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SidebarSection(title: "Crop") {
                        HStack(spacing: 8) {
                            Picker("Aspect ratio", selection: $preset) {
                                ForEach(CropPreset.allCases) { p in
                                    Text(p.title(portrait: portrait)).tag(p)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            Spacer(minLength: 0)
                            Button { portrait.toggle() } label: {
                                Image(systemName: portrait ? "rectangle.portrait" : "rectangle")
                            }
                            .buttonStyle(.borderless)
                            .disabled(!preset.hasOrientation)
                            .help(portrait ? "Portrait shape — switch to landscape" : "Landscape shape — switch to portrait")
                            .accessibilityLabel(portrait ? "Switch crop to landscape" : "Switch crop to portrait")
                        }
                    }

                    SidebarSection(title: "Straighten") {
                        HStack(spacing: 8) {
                            Button { fineRotation = max(-15, fineRotation - 0.5) } label: {
                                Image(systemName: "rotate.left")
                            }
                            .buttonStyle(.borderless)
                            .help("−0.5°")
                            // No `step:` — on macOS that draws a tick mark per step (300 here)
                            Slider(value: Binding(get: { fineRotation },
                                                  set: { fineRotation = ($0 * 10).rounded() / 10 }),
                                   in: -15...15)
                            Button { fineRotation = min(15, fineRotation + 0.5) } label: {
                                Image(systemName: "rotate.right")
                            }
                            .buttonStyle(.borderless)
                            .help("+0.5°")
                        }
                        HStack {
                            Text(String(format: "%+.1f°", fineRotation))
                                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                            Spacer()
                            Button("Reset") { fineRotation = 0 }
                                .buttonStyle(.borderless).font(.caption2)
                                .disabled(fineRotation == 0)
                        }
                    }

                    if plan.rawSourceURL != nil {
                        Divider()
                        toneSourceSection
                    }

                    SidebarSection(title: "Light", onReset: resetLight, canReset: !lightIsIdentity) {
                        AdjustmentRow(label: "Exposure", value: $adjustments.exposure, range: -3...3,
                                      display: { String(format: "%+.2f", $0) },
                                      help: "Brightens or darkens in linear light like changing the shutter speed; highlights roll off instead of clipping")
                        AdjustmentRow(label: "Contrast", value: $adjustments.contrast,
                                      help: "S-curve around mid-grey; never clips")
                        AdjustmentRow(label: "Highlights", value: $adjustments.highlights,
                                      help: "Drag left to recover detail in bright areas, right to brighten them")
                        AdjustmentRow(label: "Shadows", value: $adjustments.shadows,
                                      help: "Drag right to open up dark areas (keeps their colour), left to deepen them")
                        AdjustmentRow(label: "Whites", value: $adjustments.whites,
                                      help: "Sets the white point")
                        AdjustmentRow(label: "Blacks", value: $adjustments.blacks,
                                      help: "Sets the black point")
                        AdjustmentRow(label: "Brightness", value: $adjustments.brightness,
                                      help: "Midtone gamma — keeps pure black and white fixed")
                    }

                    SidebarSection(title: "Color", onReset: resetColor, canReset: !colorIsIdentity) {
                        AdjustmentRow(label: "Temp", value: $adjustments.temperature,
                                      track: [.blue, .yellow], help: "White balance: cooler ↔ warmer")
                        AdjustmentRow(label: "Tint", value: $adjustments.tint,
                                      track: [.green, .pink], help: "White balance: green ↔ magenta")
                        AdjustmentRow(label: "Vibrance", value: $adjustments.vibrance,
                                      help: "Boosts muted colours more than already-saturated ones")
                        AdjustmentRow(label: "Saturation", value: $adjustments.saturation,
                                      help: "Uniform saturation")
                    }

                    Text("\(Platform.doubleClick) a slider's name to reset it.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
            }

            Divider()

            HStack(spacing: 8) {
                // Original-preview button — hold to compare, release to return
                PreviewOriginalButton(isPressed: $showingOriginalPreview)
                Button("Reset All") { adjustments.reset(); fineRotation = 0 }
                    .disabled(adjustments.isIdentity && fineRotation == 0)
                    .help("Reset tone, colour and straighten")
            }
            .padding(12)
        }
    }

    /// Which file the light and colour tools work on. Crop and straighten (above it) are plain
    /// geometry: on the JPEG source they leave the camera's rendering untouched.
    @ViewBuilder
    private var toneSourceSection: some View {
        let rawName = plan.rawSourceURL?.lastPathComponent ?? "RAW"
        SidebarSection(title: "Light & Color Source") {
            if plan.canChooseSource {
                HStack(spacing: 8) {
                    Picker("Light & color source", selection: $usesRAW) {
                        Text("JPEG").tag(false)
                        Text("RAW").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isLoadingSource)
                    if isLoadingSource { ProgressView().controlSize(.small) }
                }
                Text(usesRAW
                     ? "Light and color are developed from \(rawName)'s sensor data — more room in highlights and shadows, but the system's RAW rendering replaces the camera's look. The RAW file is not changed."
                     : "Everything is applied to the camera's JPEG, keeping its look. Crop and straighten never re-develop the photo. Choose RAW to adjust light and color from \(rawName).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("RAW")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                    Text(plan.createsJPEG
                         ? "This photo has no JPEG. Apply develops \(rawName) into \(plan.outputURL.lastPathComponent) next to it; the RAW file is not changed."
                         : "\(plan.outputURL.lastPathComponent) was developed from \(rawName), so edits start from the RAW again. The RAW file is not changed.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var lightIsIdentity: Bool {
        var a = adjustments
        a.temperature = 0; a.tint = 0; a.vibrance = 0; a.saturation = 0
        return a.isIdentity
    }

    private var colorIsIdentity: Bool {
        adjustments.temperature == 0 && adjustments.tint == 0 && adjustments.vibrance == 0 && adjustments.saturation == 0
    }

    private func resetLight() {
        let color = adjustments
        adjustments.reset()
        adjustments.temperature = color.temperature
        adjustments.tint = color.tint
        adjustments.vibrance = color.vibrance
        adjustments.saturation = color.saturation
    }

    private func resetColor() {
        adjustments.temperature = 0
        adjustments.tint = 0
        adjustments.vibrance = 0
        adjustments.saturation = 0
    }
}

// MARK: - Sidebar sub-views

private struct SidebarSection<Content: View>: View {
    let title: String
    var onReset: (() -> Void)? = nil
    var canReset: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title.uppercased())
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                    .tracking(1)
                Spacer()
                if let onReset {
                    Button("Reset", action: onReset)
                        .buttonStyle(.borderless)
                        .font(.caption2)
                        .disabled(!canReset)
                }
            }
            content()
        }
    }
}

/// Labelled slider for one adjustment. Values are shown ×100 (−100…+100) except where a custom
/// `display` is given (exposure in EV). Double-click the label to reset to 0.
private struct AdjustmentRow: View {
    let label: String
    @Binding var value: Double
    var range: ClosedRange<Double> = -1...1
    var display: (Double) -> String = { String(format: "%+.0f", $0 * 100) }
    var track: [Color]? = nil
    var help: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(value == 0 ? .secondary : .primary)
                Spacer()
                Text(value == 0 ? "0" : display(value))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { value = 0 }

            Slider(value: $value, in: range)
                .controlSize(.small)
                .background(alignment: .center) {
                    if let track {
                        LinearGradient(colors: track, startPoint: .leading, endPoint: .trailing)
                            .frame(height: 3)
                            .clipShape(Capsule())
                            .opacity(0.6)
                            .allowsHitTesting(false)
                    }
                }
        }
        .help(help)
    }
}

/// RGB + luminance histogram with highlight / shadow clipping indicators.
private struct HistogramView: View {
    let histogram: Histogram?

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.black.opacity(0.85))

            if let h = histogram, h.pixelCount > 0 {
                Canvas { ctx, size in
                    let peak = Self.peak(h)
                    func path(_ bins: [Int]) -> Path {
                        var p = Path()
                        p.move(to: CGPoint(x: 0, y: size.height))
                        for (i, count) in bins.enumerated() {
                            let x = CGFloat(i) / 255 * size.width
                            let y = size.height - min(1, CGFloat(count) / peak) * (size.height - 4)
                            p.addLine(to: CGPoint(x: x, y: y))
                        }
                        p.addLine(to: CGPoint(x: size.width, y: size.height))
                        p.closeSubpath()
                        return p
                    }
                    ctx.blendMode = .plusLighter
                    ctx.fill(path(h.red), with: .color(.red.opacity(0.55)))
                    ctx.fill(path(h.green), with: .color(.green.opacity(0.55)))
                    ctx.fill(path(h.blue), with: .color(.blue.opacity(0.6)))
                    ctx.blendMode = .normal
                    ctx.stroke(path(h.luminance), with: .color(.white.opacity(0.7)), lineWidth: 1)
                }
                .padding(.horizontal, 4)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                HStack {
                    clipIndicator(fraction: h.shadowClipFraction, color: .blue, label: "Shadows clipped")
                    Spacer()
                    clipIndicator(fraction: h.highlightClipFraction, color: .red, label: "Highlights clipped")
                }
                .padding(5)
            } else {
                ProgressView().controlSize(.small).frame(maxHeight: .infinity)
            }
        }
        .accessibilityLabel("Histogram")
    }

    private func clipIndicator(fraction: Double, color: Color, label: String) -> some View {
        let clipped = fraction > 0.0005
        return Image(systemName: clipped ? "triangle.fill" : "triangle")
            .font(.system(size: 8))
            .foregroundStyle(clipped ? color : Color.white.opacity(0.35))
            .help(clipped ? "\(label): \(String(format: "%.1f", fraction * 100))% of pixels (W shows where)" : "No clipping")
    }

    /// Scale to a robust peak (ignoring the extreme end bins, which spike on clipped images)
    private static func peak(_ h: Histogram) -> CGFloat {
        let inner = (1..<255).map { max(h.red[$0], h.green[$0], h.blue[$0], h.luminance[$0]) }
        return CGFloat(max(inner.max() ?? 1, 1))
    }
}

/// Button that stays highlighted while held down. Activates `isPressed` via DragGesture
/// (which fires on press/release) and via the backtick key monitor on the parent view.
private struct PreviewOriginalButton: View {
    @Binding var isPressed: Bool

    var body: some View {
        HStack {
            Image(systemName: isPressed ? "photo.fill" : "photo")
                .font(.caption)
            Text(isPressed ? "Original" : "Preview Original")
                .font(.caption)
        }
        .foregroundStyle(isPressed ? Color.white : Color.primary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(isPressed ? Color.accentColor : Color.controlBackground)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.3), lineWidth: 1))
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded   { _ in isPressed = false }
        )
        .help("Hold to compare against the original  (\u{60})")
    }
}
