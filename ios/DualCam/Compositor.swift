import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics

/// The output shapes that can be recorded at the same time.
enum OutputShape: String, CaseIterable, Identifiable, Codable {
    case vertical, horizontal, square

    var id: String { rawValue }

    var label: String {
        switch self {
        case .vertical: return "Vertical 9:16"
        case .horizontal: return "Horizontal 16:9"
        case .square: return "Square 1:1"
        }
    }

    /// Pixel size for a given long side (1920, 1280 or 854).
    func size(long: Int) -> CGSize {
        let short = (long * 9 / 16) / 2 * 2
        switch self {
        case .vertical: return CGSize(width: short, height: long)
        case .horizontal: return CGSize(width: long, height: short)
        case .square: return CGSize(width: short, height: short)
        }
    }
}

enum DualLayout: String, CaseIterable, Identifiable, Codable {
    case pip, split
    var id: String { rawValue }
    var label: String { self == .pip ? "Picture-in-picture" : "Split screen" }
}

enum InsetCorner: String, CaseIterable, Identifiable, Codable {
    case topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var label: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }
    var isTop: Bool { self == .topLeft || self == .topRight }
    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
}

/// Builds each output frame with Core Image. Core Image's origin is bottom-left.
enum Compositor {

    /// Scales `image` to fill `rect` (cropping the overflow), like CSS object-fit: cover.
    /// `focus` 0...1 picks which part survives the crop (0.5 = centre).
    static func cover(_ image: CIImage, in rect: CGRect, focus: CGPoint = CGPoint(x: 0.5, y: 0.5), zoom: CGFloat = 1) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0, rect.width > 0, rect.height > 0 else { return CIImage.empty() }
        let s = max(rect.width / e.width, rect.height / e.height) * max(1, zoom)
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        let sw = e.width * s, sh = e.height * s
        let dx = rect.minX - (sw - rect.width) * focus.x
        let dy = rect.minY - (sh - rect.height) * focus.y
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: rect)
    }

    static func roundedRect(_ rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        let f = CIFilter.roundedRectangleGenerator()
        f.extent = rect
        f.radius = Float(radius)
        f.color = color
        return f.outputImage?.cropped(to: rect) ?? CIImage.empty()
    }

    /// One finished frame. `sub` is nil when only one camera is running.
    static func compose(main: CIImage?, sub: CIImage?, size: CGSize,
                        layout: DualLayout, corner: InsetCorner, insetScale: CGFloat,
                        focus: CGPoint, zoom: CGFloat = 1) -> CIImage {
        let full = CGRect(origin: .zero, size: size)
        var out = CIImage(color: .black).cropped(to: full)
        guard let main else { return out }
        guard let sub else {
            return cover(main, in: full, focus: focus, zoom: zoom).composited(over: out).cropped(to: full)
        }
        let w = size.width, h = size.height
        let portrait = h >= w

        switch layout {
        case .split:
            let gap = max(2, (min(w, h) * 0.006).rounded())
            if portrait {
                let half = ((h - gap) / 2).rounded(.down)
                let top = CGRect(x: 0, y: h - half, width: w, height: half)
                let bottom = CGRect(x: 0, y: 0, width: w, height: half)
                out = cover(main, in: top, zoom: zoom).composited(over: out)
                out = cover(sub, in: bottom, zoom: zoom).composited(over: out)
            } else {
                let half = ((w - gap) / 2).rounded(.down)
                let left = CGRect(x: 0, y: 0, width: half, height: h)
                let right = CGRect(x: w - half, y: 0, width: half, height: h)
                out = cover(main, in: left, zoom: zoom).composited(over: out)
                out = cover(sub, in: right, zoom: zoom).composited(over: out)
            }

        case .pip:
            out = cover(main, in: full, focus: focus, zoom: zoom).composited(over: out)
            let short = min(w, h)
            let margin = (short * 0.04).rounded()
            let iw = (short * insetScale * (portrait ? 1 : 1.2)).rounded()
            let ih = (iw * (portrait ? 4.0 / 3.0 : 3.0 / 4.0)).rounded()
            let x = corner.isLeft ? margin : w - iw - margin
            let y = corner.isTop ? h - ih - margin : margin
            let rect = CGRect(x: x, y: y, width: iw, height: ih)
            let radius = (iw * 0.08).rounded()
            let border = max(2, (w / 300).rounded())

            // White frame, then the inset clipped to a rounded rectangle.
            let frame = roundedRect(rect.insetBy(dx: -border, dy: -border), radius: radius + border,
                                    color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.9))
            out = frame.composited(over: out)
            let mask = roundedRect(rect, radius: radius, color: .white)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = cover(sub, in: rect)
            blend.backgroundImage = out
            blend.maskImage = mask
            out = blend.outputImage ?? out
        }
        return out.cropped(to: full)
    }
}
