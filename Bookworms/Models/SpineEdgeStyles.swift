import CoreGraphics
import Foundation

// Keep this file identical in `ios` and `tvos` (`Bookworms/Models/SpineEdgeStyles.swift` in
// both), so every device picks and paints the same style for a book.

/// How a cover-edge spine (`SpineSurface` style `"extendedEdge"`) paints the colors its grid
/// samples from the cover.
///
/// Each book gets a style from a stable hash of its edge source's ID (`automatic(bookID:title:)`,
/// `SpineEdgeSource`), so the iPhone, Mac, and Apple TV agree and a series' volumes match, unless
/// the reader picked one for the book, which the book's own design's `provenance` carries as a
/// `edge:` token (`choice(in:)`). Series looks carry no pick. Subtle styles come up often
/// and busy ones rarely, and a long title nudges the pick toward simpler styles. A
/// `"bandedEdge"` surface always paints `soft`, so its seams stay sharp.
enum SpineEdgeStyle: String, CaseIterable, Sendable, Hashable {
    case soft, fade, crisper, dragged, halftone, watercolor, spilled

    /// The style's name in the style picker.
    var name: String {
        switch self {
        case .soft: "Soft"
        case .fade: "Fade"
        case .crisper: "Crisper"
        case .dragged: "Dragged"
        case .halftone: "Halftone"
        case .watercolor: "Watercolor"
        case .spilled: "Spilled paint"
        }
    }

    /// How often the style comes up, relative to the others, and how busy it looks (0 to 3),
    /// which a long title weighs against (`automatic(bookID:title:)`).
    var odds: (weight: Double, busyness: Double) {
        switch self {
        case .soft: (24, 0)
        case .fade: (15, 0)
        case .crisper: (20, 1)
        case .dragged: (13, 1)
        case .halftone: (10, 1)
        case .watercolor: (8, 2)
        case .spilled: (5, 3)
        }
    }

    /// The styles that Automatic picks from and the style picker lists, in picker order.
    // Intentional exception: Fade and Dragged are parked on purpose until Ian finishes tweaking
    // them. Their rendering code and odds stay, but no book picks or lists them, and a stored
    // pick of either draws as Automatic (`choice(in:)`). Add them back here to bring them back.
    static let offered = allCases.filter { $0 != .fade && $0 != .dragged }

    /// The style the book `bookID` gets when the reader hasn't picked one. `title` is the
    /// spine's title as the book records it (`spineTitle`, before any capitals), so every device
    /// counts the same characters: its length, from 8 to 30 characters, lowers busy styles'
    /// odds by up to `exp(-1.1 × busyness)`, a nudge toward easy reading rather than a rule.
    static func automatic(bookID: Int, title: String) -> SpineEdgeStyle {
        let length = title.count
        let k = min(1, max(0, Double(length - 8) / 22))
        let weights = offered.map { $0.odds.weight * exp(-1.1 * k * $0.odds.busyness) }
        var pick = unitHash("bookworms-edge-style:\(bookID)") * weights.reduce(0, +)
        for (style, weight) in zip(offered, weights) {
            if pick < weight { return style }
            pick -= weight
        }
        return .soft
    }

    /// The book's strength, 0 to 1, for the subtle styles: Crisper's sharpness, where Fade
    /// starts, and Dragged's smear and streaks. It hashes the ID apart from the style pick.
    static func strength(bookID: Int) -> Double {
        unitHash("bookworms-edge-strength:\(bookID)")
    }

    /// The `provenance` token of the reader's pick, such as `edge:h` for Halftone. It's short
    /// because `provenance` holds at most 80 characters beside the reader's other tokens.
    static let tokenPrefix = "edge:"
    var token: String { Self.tokenPrefix + code }

    /// The one-letter code `token` stores.
    private var code: String {
        switch self {
        case .soft: "s"
        case .fade: "f"
        case .crisper: "c"
        case .dragged: "d"
        case .halftone: "h"
        case .watercolor: "w"
        case .spilled: "p"
        }
    }

    /// The reader's pick in a design or look's `provenance`, or `nil` for Automatic, which a
    /// pick of a style outside `offered` also draws.
    static func choice(in provenance: String?) -> SpineEdgeStyle? {
        for token in provenance?.split(separator: " ") ?? [] where token.hasPrefix(tokenPrefix) {
            let code = token.dropFirst(tokenPrefix.count)
            return allCases.first { $0.code == code && offered.contains($0) }
        }
        return nil
    }

    /// A value in `0..<1` from `key`'s hash (`hash(_:)`). Swift's `hashValue` changes between
    /// launches, so it can't pick a style.
    static func unitHash(_ key: String) -> Double {
        Double(hash(key) >> 11) / Double(UInt64(1) << 53)
    }

    /// The 64-bit FNV-1a hash of `key`'s UTF-8 bytes, mixed by SplitMix64's finalizer: FNV-1a
    /// alone barely changes its top bits between keys that differ in their last byte, such as
    /// consecutive book IDs.
    static func hash(_ key: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        hash = (hash ^ (hash >> 30)) &* 0xbf58_476d_1ce4_e5b9
        hash = (hash ^ (hash >> 27)) &* 0x94d0_49bb_1331_11eb
        return hash ^ (hash >> 31)
    }
}

/// The book whose ID picks a spine's automatic edge style and strength, and whose title weighs
/// the pick (`SpineEdgeStyle.automatic(bookID:title:)`): the book itself, or the source volume of
/// the series look or series design it draws, so every volume of a series paints alike. A source
/// outside the library has an empty title.
struct SpineEdgeSource: Hashable, Sendable {
    var bookID: Int
    var title: String
}

/// Everything `SpineEdgeRenderer` needs to paint one book's cover-edge spine.
struct SpineEdgePaint: Hashable, Sendable {
    var grid: [String]
    var columns: Int
    var seams: [Double]?
    /// The style that paints, after `resolved` falls back to `soft` where a style can't.
    var style: SpineEdgeStyle
    var strength: Double
    var seed: UInt64
    /// The design's cloth (`backgroundHex`), which Fade and Watercolor paint over.
    var cloth: String
    var titleInk: String
    var tailInk: String
    var titleLead: Double?
    /// Where the title's letters end, as a share of the spine's length from the head.
    var titleEnd: Double

    /// The paint for `surface`, an `"extendedEdge"` or `"bandedEdge"` surface with a grid,
    /// lettered in `ink` on `cloth`, with `source`'s automatic style, strength, and seed. The
    /// reader's `choice` wins over the automatic style. Returns `nil` for a surface without a grid.
    init?(
        surface: SpineSurface, source: SpineEdgeSource, choice: SpineEdgeStyle?,
        cloth: String, ink: String, titleEnd: Double
    ) {
        guard let grid = surface.grid, let columns = surface.columns, columns >= 1,
            !grid.isEmpty, grid.count.isMultiple(of: columns)
        else { return nil }
        self.grid = grid
        self.columns = columns
        seams = surface.style == "bandedEdge" ? surface.seams : nil
        self.cloth = cloth
        titleInk = ink
        tailInk = surface.authorInk ?? ink
        titleLead = surface.titleLead
        self.titleEnd = min(1, max(0, titleEnd))
        strength = SpineEdgeStyle.strength(bookID: source.bookID)
        seed = SpineEdgeStyle.hash("bookworms-edge-seed:\(source.bookID)")
        let wanted = choice ?? .automatic(bookID: source.bookID, title: source.title)
        style = surface.style == "extendedEdge" ? wanted : .soft
        style = resolved
    }

    /// `style`, or `soft` where it can't paint: Crisper needs a fine grid (`fineColumns`),
    /// which designs made before it lack until they're redesigned, and Fade and Watercolor show
    /// the cloth under the lettering, so both inks must read on it.
    var resolved: SpineEdgeStyle {
        switch style {
        case .crisper where columns < Self.fineColumns:
            return .soft
        case .fade, .watercolor:
            guard let cloth = SpineEdgeRenderer.rgb(cloth),
                let title = SpineEdgeRenderer.rgb(titleInk),
                let tail = SpineEdgeRenderer.rgb(tailInk),
                SpineEdgeRenderer.contrast(cloth, title) >= SpineEdgeRenderer.minimumContrast,
                SpineEdgeRenderer.contrast(cloth, tail) >= SpineEdgeRenderer.minimumContrast
            else { return .soft }
            return style
        default:
            return style
        }
    }

    /// The column count from which a grid counts as fine, such as the builder's 128-column grid
    /// (`SpineSurfaceBuilder.fineGridColumns`), which Soft blurs back to the look of the older
    /// 34-column one.
    static let fineColumns = 60
}

/// Paints a `SpineEdgePaint` into a bitmap, lying flat: the head at the left, the cover's hinge
/// edge at the top, width along the spine and height across its thickness.
///
/// The grid is sampled with a cubic B-spline, which has no kinks between cells, and dithered by
/// up to half a step of 8-bit color, so a gradient shows neither bands nor steps. Each style's
/// effect works in units of the spine's thickness, so it looks the same at any size. Every pixel
/// under the lettering keeps `minimumContrast` against its ink, or as much as its smooth color or
/// grid cell has, which the record's validation passed: a pixel short of it moves toward black or
/// white only as far as it must (`scrimmed(_:against:reaching:)`), so the effect still shows
/// under the lettering.
enum SpineEdgeRenderer {
    static let minimumContrast: Float = 3.5

    // NSCache is thread-safe. ponytail: keyed by the paint's hashValue, which could in theory
    // collide within a launch; key by the paint itself if a wrong spine ever shows.
    nonisolated(unsafe) private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 96 << 20
        return cache
    }()

    /// The painted spine `width` by `height` pixels, cached, or `nil` when the grid doesn't parse.
    /// It paints on the caller's thread, so a view on screen calls it from a background task.
    static func image(_ paint: SpineEdgePaint, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        if let cached = cached(paint, width: width, height: height) { return cached }
        guard let image = render(paint, width: width, height: height) else { return nil }
        cache.setObject(
            image, forKey: key(paint, width: width, height: height), cost: width * height * 4)
        return image
    }

    /// The painted spine if `image(_:width:height:)` made it already, without painting.
    static func cached(_ paint: SpineEdgePaint, width: Int, height: Int) -> CGImage? {
        cache.object(forKey: key(paint, width: width, height: height))
    }

    private static func key(_ paint: SpineEdgePaint, width: Int, height: Int) -> NSString {
        "\(paint.hashValue) \(width)x\(height)" as NSString
    }

    /// The bitmap size for a spine drawn `length` by `thickness` points at `scale` pixels per
    /// point: full resolution across the thickness up to 96 pixels, and the length in proportion,
    /// up to 1,536 pixels. The renderer's effects scale with the thickness, so a smaller bitmap
    /// only softens them.
    static func pixelSize(length: CGFloat, thickness: CGFloat, scale: CGFloat) -> (Int, Int) {
        guard length > 0, thickness > 0 else { return (0, 0) }
        let height = min(96, max(8, (thickness * scale).rounded(.up)))
        let width = min(1536, max(16, (height * length / thickness).rounded()))
        // Round the thickness to steps of 8 pixels, so nearby sizes share a bitmap.
        return (Int(width), Int((height / 8).rounded(.up) * 8))
    }

    // MARK: Rendering

    typealias RGB = SIMD3<Float>

    static func render(_ paint: SpineEdgePaint, width: Int, height: Int) -> CGImage? {
        let parsed = paint.grid.compactMap(rgb)
        guard parsed.count == paint.grid.count, let cloth = rgb(paint.cloth),
            let titleInk = rgb(paint.titleInk), let tailInk = rgb(paint.tailInk)
        else { return nil }
        let columns = paint.columns
        let rows = parsed.count / columns
        let bands = bandRanges(columns: columns, seams: paint.seams)
        let t = Float(paint.strength)

        // Blur in grid cells: every style but Crisper returns a fine grid to the 34-column grid's
        // softness, and Crisper keeps at most a trace of blur, less the stronger the book's
        // strength.
        var cells = parsed
        if paint.style == .crisper {
            let sigma = (columns >= 128 ? 0.4 : 0.9) * (1 - t)
            cells = blurred(
                cells, columns: columns, rows: rows, bands: bands, sx: sigma, sy: sigma * 0.5)
        } else if let (sx, sy) = softening(columns: columns) {
            cells = blurred(cells, columns: columns, rows: rows, bands: bands, sx: sx, sy: sy)
        }
        let base = splineField(
            cells, columns: columns, rows: rows, bands: bands, width: width, height: height)
        var field = base
        let h = Float(height)
        let w = Float(width)
        let noise = Noise(seed: paint.seed)

        switch paint.style {
        case .soft, .crisper:
            break
        case .fade:
            let start = max(0.45 + 0.25 * t, Float(paint.titleEnd) + 0.04)
            for y in 0..<height {
                let wobble = (noise.fbm(Float(y) / h * 2.5, 0.37, octaves: 3) - 0.5) * 0.08
                for x in 0..<width {
                    let u = Float(x) / w
                    let mix = smoothstep(start - 0.06 + wobble, start + 0.06 + wobble, u)
                    let i = y * width + x
                    field[i] = base[i] + (cloth - base[i]) * mix
                }
            }
        case .dragged:
            // A smear along the length, streaks across the thickness that each run several
            // thicknesses long, and darker pigment dragged past the tail end of bright areas.
            let radius = max(1, Int(w * (0.05 + 0.07 * t)))
            let strength = 0.14 + 0.1 * t
            var smear = [RGB](repeating: .zero, count: width)
            for y in 0..<height {
                var sums = [RGB](repeating: .zero, count: width + 1)
                for x in 0..<width { sums[x + 1] = sums[x] + base[y * width + x] }
                for x in 0..<width {
                    let lo = max(0, x - radius)
                    let hi = min(width, x + radius + 1)
                    smear[x] = (sums[hi] - sums[lo]) / Float(hi - lo)
                }
                for x in 0..<width {
                    // Two octaves of value noise rarely stray 0.2 from 0.5; stretch them to
                    // about ±0.5, so a streak swings the brightness by up to `2 × strength`.
                    let n = noise.fbm(Float(y) / h * 9, Float(x) / h * 0.08, octaves: 2) - 0.5
                    let streak = min(0.5, max(-0.5, n * 2.5))
                    let drag = min(
                        0.1, 0.5 * max(0, luma(smear[max(0, x - radius)]) - luma(smear[x])))
                    field[y * width + x] = smear[x] * (1 + streak * 2 * strength) * (1 - drag)
                }
            }
        case .halftone:
            // About 18 cells across the thickness, on a 45-degree screen.
            let cell = h / 18
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * width + x
                    let px = Float(x) + 0.5
                    let py = Float(y) + 0.5
                    let u = (px + py) * 0.70710678 / cell
                    let v = (px - py) * 0.70710678 / cell
                    let du = u - u.rounded(.down) - 0.5
                    let dv = v - v.rounded(.down) - 0.5
                    let distance = (du * du + dv * dv).squareRoot() * cell
                    let color = base[i]
                    let radius = cell * (0.26 + 0.2 * (1 - luma(color)))
                    let dot = 1 - smoothstep(radius - 0.6, radius + 0.6, distance)
                    let paper = color + (RGB(repeating: 1) - color) * 0.06
                    field[i] = paper + (color * 0.82 - paper) * dot
                }
            }
        case .watercolor:
            // Hard-edged pools of pigment, about 0.6 to 1.5 thicknesses across, on bare cloth,
            // each darker in a rim a few hundredths of a thickness wide inside its edge.
            let scale: Float = 1.1
            let step = 1 / h
            let rimWidth = 0.04 * h
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * width + x
                    let px = Float(x) / h * scale
                    let py = Float(y) / h * scale
                    let n = noise.fbm(px, py, octaves: 4)
                    let pigment = smoothstep(0.44, 0.48, n)
                    // The distance in pixels to the pool's edge, from the noise's slope.
                    let dx = noise.fbm(px + step * scale, py, octaves: 4) - n
                    let dy = noise.fbm(px, py + step * scale, octaves: 4) - n
                    let distance = (n - 0.46) / max(1e-4, (dx * dx + dy * dy).squareRoot())
                    let rim = pigment * exp(-max(0, distance) / rimWidth)
                    var color = cloth + (base[i] - cloth) * pigment
                    color *= 1 - 0.3 * rim
                    let grain = (noise.value(Float(x) * 0.9, Float(y) * 0.9) - 0.5) * 0.07
                    field[i] = color * (1 + grain)
                }
            }
        case .spilled:
            for y in 0..<height {
                for x in 0..<width {
                    let px = Float(x) / h * 0.8
                    let py = Float(y) / h * 0.8
                    let qx = noise.fbm(px, py, octaves: 4)
                    let qy = noise.fbm(px + 5.2, py + 1.3, octaves: 4)
                    let rx = noise.fbm(px + 4 * qx + 1.7, py + 4 * qy + 9.2, octaves: 4)
                    let ry = noise.fbm(px + 4 * qx + 8.3, py + 4 * qy + 2.8, octaves: 4)
                    let sx = Float(x) + (rx - 0.5) * h * 7
                    let sy = Float(y) + (ry - 0.5) * h * 2
                    field[y * width + x] = sample(base, width: width, height: height, x: sx, y: sy)
                }
            }
        }

        // Keep the lettering's contrast, then dither and pack.
        // Every pixel from the title's start to the tail lies under or between letters: the
        // title's ink up to where its letters end, the tail's ink after.
        let titleStart = Float(paint.titleLead ?? 0)
        let titleEnd = Float(paint.titleEnd) + 0.02
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var state = paint.seed | 1
        for y in 0..<height {
            let row = min(rows - 1, y * rows / height)
            for x in 0..<width {
                let i = y * width + x
                let u = (Float(x) + 0.5) / w
                var color = field[i]
                let ink: RGB? = u < titleStart ? nil : (u < titleEnd ? titleInk : tailInk)
                if let ink, contrast(color, ink) < minimumContrast {
                    // Never ask more than the smooth color or its grid cell gives, so a spine
                    // whose record has light patches away from its letters keeps them.
                    let column = min(columns - 1, Int(u * Float(columns)))
                    let floor = min(
                        minimumContrast,
                        max(contrast(base[i], ink), contrast(parsed[row * columns + column], ink)))
                    color = scrimmed(color, against: ink, reaching: floor)
                }
                let offset = i * 4
                for channel in 0..<3 {
                    // Triangular dither of up to half an 8-bit step.
                    let a = Float(xorshift(&state) >> 40) / Float(1 << 24)
                    let b = Float(xorshift(&state) >> 40) / Float(1 << 24)
                    let value = color[channel] * 255 + (a - b) * 0.5
                    bytes[offset + channel] = UInt8(min(255, max(0, value.rounded())))
                }
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: Data(bytes) as CFData)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// `color` moved toward black or white, whichever contrasts more with `ink`, just far enough
    /// to reach the contrast `floor`, at most `minimumContrast`, with a margin for dithering.
    /// Black or white itself always reaches it: no ink contrasts less than 4.5 with both.
    static func scrimmed(_ color: RGB, against ink: RGB, reaching floor: Float) -> RGB {
        guard contrast(color, ink) < floor else { return color }
        let black = RGB.zero
        let white = RGB(repeating: 1)
        let target = contrast(black, ink) > contrast(white, ink) ? black : white
        var lo: Float = 0
        var hi: Float = 1
        for _ in 0..<12 {
            let mid = (lo + hi) / 2
            if contrast(color + (target - color) * mid, ink) >= floor + 0.03 {
                hi = mid
            } else {
                lo = mid
            }
        }
        return color + (target - color) * hi
    }

    /// The grid columns of each band: one band without seams, else one per seam-bounded span,
    /// each column in the band that holds its center.
    static func bandRanges(columns: Int, seams: [Double]?) -> [Range<Int>] {
        guard let seams, !seams.isEmpty else { return [0..<columns] }
        let stops = [0.0] + seams + [1.0]
        var ranges: [Range<Int>] = []
        var start = 0
        for stop in stops.dropFirst() {
            var end = start
            while end < columns, (Double(end) + 0.5) / Double(columns) < stop || stop == 1 {
                end += 1
            }
            if end > start { ranges.append(start..<end) }
            start = end
        }
        return ranges
    }

    /// The Gaussian, in columns and rows, that takes a fine grid back to the 34-by-3 grid's
    /// softness: about 9 by 10 pixels of the builder's 340-by-48 canvas, less the lighter blur
    /// that the builder's detail pass kept (`SpineSurfaceBuilder.buildExtendedEdge`): 1.5 by 2
    /// pixels on the 128-by-8 grid and 4 by 5 on the 64-by-4 grid that came before it. `nil` for a
    /// grid that isn't fine.
    static func softening(columns: Int) -> (sx: Float, sy: Float)? {
        if columns >= 128 { return (3.35, 1.6) }
        if columns >= SpineEdgePaint.fineColumns { return (1.5, 0.75) }
        return nil
    }

    /// `cells` blurred by a Gaussian of `sx` columns and `sy` rows, within each band.
    private static func blurred(
        _ cells: [RGB], columns: Int, rows: Int, bands: [Range<Int>], sx: Float, sy: Float
    ) -> [RGB] {
        func kernel(_ sigma: Float) -> [Float] {
            guard sigma > 0.05 else { return [1] }
            let radius = Int((sigma * 3).rounded(.up))
            let weights = (-radius...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
            let total = weights.reduce(0, +)
            return weights.map { $0 / total }
        }
        let kx = kernel(sx)
        let ky = kernel(sy)
        var across = cells
        for band in bands {
            for row in 0..<rows {
                for col in band {
                    var sum = RGB.zero
                    for (k, weight) in kx.enumerated() {
                        let c = min(
                            band.upperBound - 1, max(band.lowerBound, col + k - kx.count / 2))
                        sum += cells[row * columns + c] * weight
                    }
                    across[row * columns + col] = sum
                }
            }
        }
        var result = across
        for row in 0..<rows {
            for col in 0..<columns {
                var sum = RGB.zero
                for (k, weight) in ky.enumerated() {
                    let r = min(rows - 1, max(0, row + k - ky.count / 2))
                    sum += across[r * columns + col] * weight
                }
                result[row * columns + col] = sum
            }
        }
        return result
    }

    /// The uniform cubic B-spline weights of the four samples around a point `f` past the
    /// second of them.
    private static func splineWeights(_ f: Float) -> SIMD4<Float> {
        let f2 = f * f
        let f3 = f2 * f
        return SIMD4(
            (1 - f) * (1 - f) * (1 - f) / 6, (3 * f3 - 6 * f2 + 4) / 6,
            (-3 * f3 + 3 * f2 + 3 * f + 1) / 6, f3 / 6)
    }

    /// The grid sampled with a cubic B-spline at each pixel's center, cell centers clamped to
    /// the edges of the pixel's band so no color crosses a seam.
    private static func splineField(
        _ cells: [RGB], columns: Int, rows: Int, bands: [Range<Int>], width: Int, height: Int
    ) -> [RGB] {
        // Each pixel column's four grid columns and weights, within its band.
        var taps: [(SIMD4<Int32>, SIMD4<Float>)] = []
        taps.reserveCapacity(width)
        for x in 0..<width {
            let u = (Float(x) + 0.5) / Float(width) * Float(columns) - 0.5
            let center = min(columns - 1, max(0, Int((u + 0.5).rounded(.down))))
            let band = bands.first { $0.contains(center) } ?? 0..<columns
            let lo = Float(band.lowerBound)
            let hi = Float(band.upperBound - 1)
            let clamped = min(hi, max(lo, u))
            let i = clamped.rounded(.down)
            let w = splineWeights(clamped - i)
            func index(_ d: Int) -> Int32 {
                Int32(min(band.upperBound - 1, max(band.lowerBound, Int(i) + d)))
            }
            taps.append((SIMD4(index(-1), index(0), index(1), index(2)), w))
        }
        var lines = [RGB](repeating: .zero, count: rows * width)
        for row in 0..<rows {
            for x in 0..<width {
                let (index, w) = taps[x]
                var sum = RGB.zero
                for k in 0..<4 { sum += cells[row * columns + Int(index[k])] * w[k] }
                lines[row * width + x] = sum
            }
        }
        var field = [RGB](repeating: .zero, count: width * height)
        for y in 0..<height {
            let v = min(
                Float(rows - 1), max(0, (Float(y) + 0.5) / Float(height) * Float(rows) - 0.5))
            let i = v.rounded(.down)
            let w = splineWeights(v - i)
            let r = (-1...2).map { min(rows - 1, max(0, Int(i) + $0)) }
            for x in 0..<width {
                var sum = RGB.zero
                for k in 0..<4 { sum += lines[r[k] * width + x] * w[k] }
                field[y * width + x] = sum
            }
        }
        return field
    }

    /// `field` sampled bilinearly at `(x, y)` pixels, clamped at the left and right ends and
    /// reflected across the thickness, so a warp folds the colors back rather than smearing an
    /// edge.
    private static func sample(_ field: [RGB], width: Int, height: Int, x: Float, y: Float) -> RGB {
        let fx = min(Float(width - 1), max(0, x - 0.5))
        let period = Float(2 * height)
        var fy = (y - 0.5).truncatingRemainder(dividingBy: period)
        if fy < 0 { fy += period }
        if fy > Float(height - 1) { fy = max(0, period - 1 - fy) }
        fy = min(Float(height - 1), fy)
        let x0 = Int(fx)
        let y0 = Int(fy)
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let ax = fx - Float(x0)
        let ay = fy - Float(y0)
        let top = field[y0 * width + x0] * (1 - ax) + field[y0 * width + x1] * ax
        let bottom = field[y1 * width + x0] * (1 - ax) + field[y1 * width + x1] * ax
        return top * (1 - ay) + bottom * ay
    }

    // MARK: Color

    static func rgb(_ hex: String) -> RGB? {
        guard hex.count == 7, hex.first == "#", let value = UInt32(hex.dropFirst(), radix: 16)
        else { return nil }
        return RGB(
            Float((value >> 16) & 0xFF), Float((value >> 8) & 0xFF), Float(value & 0xFF)) / 255
    }

    private static func luma(_ c: RGB) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    private static func linear(_ c: Float) -> Float {
        let c = min(1, max(0, c))
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// The WCAG contrast ratio of two sRGB colors, as the records' validation measures it.
    static func contrast(_ a: RGB, _ b: RGB) -> Float {
        func luminance(_ c: RGB) -> Float {
            0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
        }
        let la = luminance(a)
        let lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    private static func xorshift(_ state: inout UInt64) -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    /// Seeded value noise in `0...1`, smooth between integer lattice points.
    struct Noise {
        let seed: UInt64

        func hash(_ x: Int32, _ y: Int32) -> Float {
            var h = seed ^ (UInt64(UInt32(bitPattern: x)) &* 0x9E37_79B9_7F4A_7C15)
            h ^= UInt64(UInt32(bitPattern: y)) &* 0xC2B2_AE3D_27D4_EB4F
            h ^= h >> 29
            h = h &* 0xBF58_476D_1CE4_E5B9
            h ^= h >> 32
            return Float(h >> 40) / Float(1 << 24)
        }

        func value(_ x: Float, _ y: Float) -> Float {
            let x0 = x.rounded(.down)
            let y0 = y.rounded(.down)
            let fx = x - x0
            let fy = y - y0
            let sx = fx * fx * (3 - 2 * fx)
            let sy = fy * fy * (3 - 2 * fy)
            let ix = Int32(truncatingIfNeeded: Int(x0))
            let iy = Int32(truncatingIfNeeded: Int(y0))
            let a = hash(ix, iy)
            let b = hash(ix &+ 1, iy)
            let c = hash(ix, iy &+ 1)
            let d = hash(ix &+ 1, iy &+ 1)
            return a + (b - a) * sx + (c - a) * sy + (a - b - c + d) * sx * sy
        }

        func fbm(_ x: Float, _ y: Float, octaves: Int) -> Float {
            var sum: Float = 0
            var amplitude: Float = 0.5
            var frequency: Float = 1
            var total: Float = 0
            for _ in 0..<octaves {
                sum += value(x * frequency, y * frequency) * amplitude
                total += amplitude
                amplitude *= 0.5
                frequency *= 2.03
            }
            return sum / total
        }
    }
}
