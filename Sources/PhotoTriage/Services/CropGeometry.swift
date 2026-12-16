import Foundation
import CoreGraphics

/// Which corner of the crop rectangle a resize drags
enum CropCorner: String, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    /// Direction the corner points in, from the rectangle's centre (x right, y down)
    var direction: (x: CGFloat, y: CGFloat) {
        switch self {
        case .topLeft: return (-1, -1)
        case .topRight: return (1, -1)
        case .bottomLeft: return (-1, 1)
        case .bottomRight: return (1, 1)
        }
    }
}

/// Where a crop may be once the photo is straightened.
///
/// Straightening rotates the photo about its centre inside a canvas of the photo's own size
/// (`CropService.rotateImage`; the Edit overlay draws the same thing). The canvas corners the
/// rotated photo no longer covers are empty — black in a saved file — so a crop is only valid when
/// all four of its corners lie on the rotated photo, and inside the canvas. That set of valid
/// rectangles is convex (the conditions are linear in x, y, width, height), which is what lets
/// `advance` find the edge of it with a simple search along a straight line.
///
/// Coordinates: pixels of the upright photo, origin top-left, y down. Positive `degrees` is
/// clockwise, as shown on screen.
enum CropGeometry {
    /// Pixels kept clear of the rotated photo's edge: the edge itself is antialiased against
    /// black, and saving rounds a fractional crop outwards to whole pixels.
    static let rotatedEdgeMargin: CGFloat = 2

    private static let slack: CGFloat = 0.01

    /// Whether `rect` shows nothing but photo when the photo is rotated by `degrees`.
    static func isInside(_ rect: CropRect, imageSize: CGSize, degrees: Double) -> Bool {
        let W = imageSize.width, H = imageSize.height
        guard W > 0, H > 0, rect.width > 0, rect.height > 0 else { return false }
        guard rect.x >= -slack, rect.y >= -slack,
              rect.x + rect.width <= W + slack, rect.y + rect.height <= H + slack else { return false }
        guard abs(degrees) > 0.0001 else { return true }

        let radians = CGFloat(degrees) * .pi / 180
        let c = cos(radians), s = sin(radians)
        let halfW = W / 2 - rotatedEdgeMargin + slack, halfH = H / 2 - rotatedEdgeMargin + slack
        for px in [rect.x, rect.x + rect.width] {
            for py in [rect.y, rect.y + rect.height] {
                // The corner expressed in the rotated photo's own axes
                let dx = px - W / 2, dy = py - H / 2
                if abs(dx * c + dy * s) > halfW || abs(-dx * s + dy * c) > halfH { return false }
            }
        }
        return true
    }

    /// The largest centred rectangle of `ratio` (width / height; nil = the photo's own) that fits.
    static func largestCentered(ratio: CGFloat?, imageSize: CGSize, degrees: Double) -> CropRect {
        let W = imageSize.width, H = imageSize.height
        guard W > 0, H > 0 else { return CropRect(x: 0, y: 0, width: W, height: H) }
        let ratio = (ratio ?? 0) > 0 ? ratio! : W / H
        var w = W, h = w / ratio
        if h > H { h = H; w = h * ratio }
        let k = centeredScale(width: w, height: h, imageSize: imageSize, degrees: degrees)
        w *= k; h *= k
        return CropRect(x: (W - w) / 2, y: (H - h) / 2, width: w, height: h)
    }

    /// How far a centred `width` × `height` rectangle has to be scaled down to fit (≤ 1).
    private static func centeredScale(width: CGFloat, height: CGFloat, imageSize: CGSize, degrees: Double) -> CGFloat {
        guard abs(degrees) > 0.0001 else { return 1 }
        let radians = CGFloat(abs(degrees)) * .pi / 180
        let c = cos(radians), s = sin(radians)
        let a = width / 2, b = height / 2
        let halfW = imageSize.width / 2 - rotatedEdgeMargin, halfH = imageSize.height / 2 - rotatedEdgeMargin
        return max(0, min(1, halfW / (a * c + b * s), halfH / (a * s + b * c)))
    }

    /// The valid rectangle closest to `rect`: given `ratio` if one is locked, then moved towards
    /// the centre only as far as it has to be, and shrunk only if it still does not fit.
    static func fitted(_ rect: CropRect, imageSize: CGSize, degrees: Double, ratio: CGFloat? = nil) -> CropRect {
        let W = imageSize.width, H = imageSize.height
        guard W > 0, H > 0 else { return rect }
        var r = rect
        r.width = max(1, min(r.width, W))
        r.height = max(1, min(r.height, H))

        if let ratio, ratio > 0, abs(r.width / r.height - ratio) > ratio * 0.002 {
            // Re-shape about the rectangle's own centre, keeping its width where the photo allows
            let cx = r.x + r.width / 2, cy = r.y + r.height / 2
            var w = r.width, h = w / ratio
            if h > H { h = H; w = h * ratio }
            r = CropRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        }
        r.x = max(0, min(r.x, W - r.width))
        r.y = max(0, min(r.y, H - r.height))
        if isInside(r, imageSize: imageSize, degrees: degrees) { return r }

        // Same size, slid towards the centre
        let centered = CropRect(x: (W - r.width) / 2, y: (H - r.height) / 2, width: r.width, height: r.height)
        if isInside(centered, imageSize: imageSize, degrees: degrees) {
            return advance(from: centered, toward: r, imageSize: imageSize, degrees: degrees)
        }
        // Too big for this angle wherever it sits: centred, scaled down
        let k = centeredScale(width: r.width, height: r.height, imageSize: imageSize, degrees: degrees)
        let w = r.width * k, h = r.height * k
        return CropRect(x: (W - w) / 2, y: (H - h) / 2, width: w, height: h)
    }

    /// The farthest rectangle on the straight way from `valid` to `target` that is still valid.
    /// `valid` is returned unchanged when it is not actually valid.
    static func advance(from valid: CropRect, toward target: CropRect, imageSize: CGSize, degrees: Double) -> CropRect {
        if isInside(target, imageSize: imageSize, degrees: degrees) { return target }
        guard isInside(valid, imageSize: imageSize, degrees: degrees) else { return valid }
        func lerp(_ t: CGFloat) -> CropRect {
            CropRect(x: valid.x + (target.x - valid.x) * t, y: valid.y + (target.y - valid.y) * t,
                     width: valid.width + (target.width - valid.width) * t,
                     height: valid.height + (target.height - valid.height) * t)
        }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<28 {
            let mid = (lo + hi) / 2
            if isInside(lerp(mid), imageSize: imageSize, degrees: degrees) { lo = mid } else { hi = mid }
        }
        return lerp(lo)
    }

    /// `current` dragged so that its origin would be at (`x`, `y`): goes as far as the photo
    /// allows, then slides along whichever axis is still free.
    static func moved(_ current: CropRect, toX x: CGFloat, y: CGFloat, imageSize: CGSize, degrees: Double) -> CropRect {
        let start = isInside(current, imageSize: imageSize, degrees: degrees)
            ? current : fitted(current, imageSize: imageSize, degrees: degrees)
        let tx = max(0, min(x, imageSize.width - start.width))
        let ty = max(0, min(y, imageSize.height - start.height))
        var r = advance(from: start, toward: CropRect(x: tx, y: ty, width: start.width, height: start.height),
                        imageSize: imageSize, degrees: degrees)
        r = advance(from: r, toward: CropRect(x: tx, y: r.y, width: r.width, height: r.height),
                    imageSize: imageSize, degrees: degrees)
        r = advance(from: r, toward: CropRect(x: r.x, y: ty, width: r.width, height: r.height),
                    imageSize: imageSize, degrees: degrees)
        return r
    }

    /// `current` after dragging `corner` of the rectangle the drag started from (`start`) by
    /// (`dx`, `dy`); the opposite corner stays where it is. `current` is the crop on screen now —
    /// the result is the farthest the photo allows on the way from it to where the finger is.
    static func resized(_ current: CropRect, from start: CropRect, corner: CropCorner, dx: CGFloat, dy: CGFloat,
                        ratio: CGFloat?, minSize: CGFloat, imageSize: CGSize, degrees: Double) -> CropRect {
        let W = imageSize.width, H = imageSize.height
        let dir = corner.direction
        // The corner that does not move
        let ax = dir.x > 0 ? start.x : start.x + start.width
        let ay = dir.y > 0 ? start.y : start.y + start.height
        // Room between it and the canvas edge the dragged corner moves towards
        let roomX = dir.x > 0 ? W - ax : ax
        let roomY = dir.y > 0 ? H - ay : ay

        var w = max(min(minSize, roomX), min(start.width + dir.x * dx, roomX))
        var h = max(min(minSize, roomY), min(start.height + dir.y * dy, roomY))
        if let ratio, ratio > 0 {
            h = w / ratio
            if h > roomY { h = roomY; w = h * ratio }
        }
        func rect(_ w: CGFloat, _ h: CGFloat) -> CropRect {
            CropRect(x: dir.x > 0 ? ax : ax - w, y: dir.y > 0 ? ay : ay - h, width: w, height: h)
        }

        let from = isInside(current, imageSize: imageSize, degrees: degrees)
            ? current : fitted(current, imageSize: imageSize, degrees: degrees, ratio: ratio)
        var r = advance(from: from, toward: rect(w, h), imageSize: imageSize, degrees: degrees)
        if ratio == nil {
            // One side has hit the edge of the photo; the other may still follow the finger
            r = advance(from: r, toward: CropRect(x: rect(w, h).x, y: r.y, width: w, height: r.height),
                        imageSize: imageSize, degrees: degrees)
            r = advance(from: r, toward: CropRect(x: r.x, y: rect(w, h).y, width: r.width, height: h),
                        imageSize: imageSize, degrees: degrees)
        }
        return r
    }
}
