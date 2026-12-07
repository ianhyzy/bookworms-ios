import CoreGraphics
import Foundation
import Synchronization

/// Deterministic cover-edge classifier and spine-surface builder.
///
/// Inspects a book's front cover to produce a compact `SpineSurface` (`extendedEdge`,
/// `bandedEdge`, or `solidRuled`) alongside contrast-safe title/author inks and a cover-matched
/// top-board edge tint (`headBoard`). Runs identically on iPhone, Mac, and simulator tests without
/// network or model calls.
enum SpineSurfaceBuilder {
    static let gridColumns = 34
    static let gridRows = 3

    private static let canvasWidth = gridColumns * 10  // 340
    private static let canvasHeight = gridRows * 16  // 48
    private static let maxAnalysisDimension = 640

    struct Result: Equatable, Sendable {
        let background: ColorValue
        let foreground: ColorValue
        let surface: SpineSurface
    }

    struct ScanTrim: Equatable, Sendable {
        let x0: Int
        let x1: Int
        let y0: Int
        let y1: Int
        let leftTrimFraction: Double
    }

    private struct RGB: Sendable {
        var r: Double
        var g: Double
        var b: Double

        var colorValue: ColorValue {
            ColorValue(
                red: Int(max(0, min(255, r)).rounded()),
                green: Int(max(0, min(255, g)).rounded()),
                blue: Int(max(0, min(255, b)).rounded()))
        }

        var relativeLuminance: Double {
            func linear(_ value: Double) -> Double {
                let x = max(0, min(1, value / 255.0))
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }

        init(r: Double, g: Double, b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        init(_ color: ColorValue) {
            self.r = Double(color.red)
            self.g = Double(color.green)
            self.b = Double(color.blue)
        }
    }

    private struct Lab: Sendable {
        var l: Double
        var a: Double
        var b: Double

        var chroma: Double { hypot(a, b) }

        func distance(to other: Lab) -> Double {
            let dl = l - other.l
            let da = a - other.a
            let db = b - other.b
            return sqrt(dl * dl + da * da + db * db)
        }
    }

    private struct PixelBuffer: Sendable {
        let width: Int
        let height: Int
        let bytes: [UInt8]  // RGBA, 4 bytes per pixel

        func rgb(x: Int, y: Int) -> RGB {
            let offset = (y * width + x) * 4
            return RGB(
                r: Double(bytes[offset]),
                g: Double(bytes[offset + 1]),
                b: Double(bytes[offset + 2]))
        }

        func lab(x: Int, y: Int) -> Lab {
            rgbToOKLab(rgb(x: x, y: y))
        }
    }

    // MARK: - Public API

    /// Analyzes `cover` and builds a validated `SpineSurface` together with updated `background`
    /// and `foreground` colors. Returns `nil` only if `cover` cannot be rasterized.
    static func build(
        from cover: CGImage, modelCloth: ColorValue, modelInk: ColorValue
    ) -> Result? {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return nil }
        let trim = detectScanTrim(in: image)
        let headBoard = sampleHeadBoard(in: image)
        let headBoardHex = headBoard.hex

        let stripStats = measureStrip(in: image, trim: trim)

        // Guard 1: Pure flat solid cover -> solidRuled with chromatic ink check.
        if stripStats.totalStd < 0.08 {
            return solidResult(
                modelCloth: modelCloth, modelInk: modelInk, headBoardHex: headBoardHex,
                checkChromatic: true)
        }

        // Guard 2: Extreme high-contrast left-edge text/frame or symmetrical PiP inset frame
        // -> clean solidRuled cloth.
        if (stripStats.totalStd > 0.35 && stripStats.horizStd85 > 0.30)
            || hasPictureInPictureBorder(in: image)
        {
            return solidResult(
                modelCloth: modelCloth, modelInk: modelInk, headBoardHex: headBoardHex,
                checkChromatic: false)
        }

        // Rule 1: Crisp full-bleed horizontal band splits -> bandedEdge.
        let seams = detectHorizontalBands(in: cover)
        if !seams.isEmpty,
            let banded = buildBandedEdge(
                from: cover, image: image, trim: trim, seams: seams,
                preferredInk: modelInk, headBoardHex: headBoardHex)
        {
            return banded
        }

        // Default for illustrated / gradient / photographic covers -> extendedEdge.
        if let extended = buildExtendedEdge(
            from: cover, image: image, trim: trim, preferredInk: modelInk,
            headBoardHex: headBoardHex)
        {
            return extended
        }

        return solidResult(
            modelCloth: modelCloth, modelInk: modelInk, headBoardHex: headBoardHex,
            checkChromatic: false)
    }

    /// Gently caps OKLab chroma so spine textures and accents stay within dyed-cloth saturation.
    static func softMute(_ color: ColorValue, maxChroma: Double = 0.14) -> ColorValue {
        softMute(RGB(color), maxChroma: maxChroma).colorValue
    }

    /// Detects uniform achromatic scanner margins on the left, top, and bottom of `cover` and
    /// returns the safe edge-sampling window past any border or thin dark crease.
    static func detectScanTrim(in cover: CGImage) -> ScanTrim? {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return nil }
        return detectScanTrim(in: image)
    }

    /// Samples the softly muted median color along the cover's top head edge (`y = 1.5%...7.5%`,
    /// `x = 12%...88%`) for the 3D top board overhang.
    static func sampleHeadBoard(in cover: CGImage) -> ColorValue? {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return nil }
        return sampleHeadBoard(in: image)
    }

    /// Detects picture-in-picture covers where an inset rectangular graphic sits inside a
    /// symmetrical pale/uniform outer margin on both left and right edges.
    static func hasPictureInPictureBorder(in cover: CGImage) -> Bool {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return false }
        return hasPictureInPictureBorder(in: image)
    }

    /// Detects 1 to 3 crisp full-bleed horizontal band seams in `0.08...0.92` (head-to-tail)
    /// that cross both outer left (`1%...4%`) and right (`96%...99%`) margins.
    static func detectHorizontalBands(in cover: CGImage) -> [Double] {
        guard let small = decode(cover, width: 120, height: 180, quality: .medium) else {
            return []
        }
        let w = 120
        let h = 180
        var labs = [Lab](repeating: Lab(l: 0, a: 0, b: 0), count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                labs[y * w + x] = small.lab(x: x, y: y)
            }
        }

        // Interior horizontal-seam jump across x = 6..<(w - 6).
        let innerCount = w - 12
        var frac = [Double](repeating: 0, count: h - 3)
        for y in 0..<(h - 3) {
            var hits = 0
            let rowA = y * w
            let rowB = (y + 3) * w
            for x in 6..<(w - 6) {
                if labs[rowB + x].distance(to: labs[rowA + x]) > 0.14 {
                    hits += 1
                }
            }
            frac[y] = Double(hits) / Double(innerCount)
        }

        // Outer left (x = 1..<6) and right (x = 114..<119) margin jumps (full-bleed requirement).
        let edgeLen = h - 4
        var leftEdgeJ = [Double](repeating: 0, count: edgeLen)
        var rightEdgeJ = [Double](repeating: 0, count: edgeLen)
        for y in 0..<edgeLen {
            let lA = meanLab(labs, width: w, y: y, xRange: 1..<6)
            let lB = meanLab(labs, width: w, y: y + 4, xRange: 1..<6)
            leftEdgeJ[y] = lB.distance(to: lA)
            let rA = meanLab(labs, width: w, y: y, xRange: (w - 6)..<(w - 1))
            let rB = meanLab(labs, width: w, y: y + 4, xRange: (w - 6)..<(w - 1))
            rightEdgeJ[y] = rB.distance(to: rA)
        }

        // Restrict y to 15..<166 so normalized seam positions stay strictly inside 0.08...0.92.
        var seams: [(pos: Double, strength: Double)] = []
        for y in 15..<166 {
            let idx = min(y, edgeLen - 1)
            if frac[y] >= 0.80 && leftEdgeJ[idx] > 0.14 && rightEdgeJ[idx] > 0.14 {
                let pos = Double(y) / Double(h)
                if let last = seams.last, pos - last.pos <= 0.09 {
                    if frac[y] > last.strength {
                        seams[seams.count - 1] = (pos, frac[y])
                    }
                } else {
                    seams.append((pos, frac[y]))
                }
            }
        }
        let rounded = seams.prefix(3).map { ($0.pos * 1000.0).rounded() / 1000.0 }
            .filter { (0.08...0.92).contains($0) }
        guard zip(rounded, rounded.dropFirst()).allSatisfy(<) else { return [] }
        return rounded
    }

    /// Preserves distinctive chromatic title inks (gold, amber, lime, crimson) when contrast can
    /// reach APCA Lc >= 60 and WCAG >= 4.5:1 (or >= 3.5:1 on solid cloth), nudging OKLab lightness
    /// before falling back to warm charcoal (`#161513`) or cream white (`#F6F4EE`).
    static func resolveChromaticInk(
        _ preferredInk: ColorValue?, useDarkInk: Bool, backgroundLuminance: Double,
        backgroundColor: ColorValue? = nil, isSolid: Bool = false
    ) -> (ink: ColorValue, keptChromatic: Bool) {
        let fallback =
            useDarkInk
            ? ColorValue(red: 22, green: 21, blue: 19)
            : ColorValue(red: 246, green: 244, blue: 238)
        guard let preferredInk else { return (fallback, false) }
        let lab = rgbToOKLab(RGB(preferredInk))
        let chroma = lab.chroma
        guard chroma >= 0.055 else { return (fallback, false) }

        let minWCAG = isSolid ? 3.5 : 4.5
        let refBgColor: ColorValue
        if let backgroundColor {
            refBgColor = backgroundColor
        } else {
            refBgColor = grayColor(forLuminance: backgroundLuminance)
        }

        if !useDarkInk {
            // Dark/medium-dark edge: keep warm/bright chromatic inks (L >= 0.48), lifting L if
            // needed while preserving hue saturation.
            guard lab.l >= 0.48 else { return (fallback, false) }
            let darkBgRefLum = isSolid ? backgroundLuminance : min(backgroundLuminance, 0.05)
            let darkBgRefColor =
                isSolid
                ? refBgColor
                : (backgroundLuminance > 0.05 ? grayColor(forLuminance: 0.05) : refBgColor)
            var targetL = lab.l
            var targetC = min(chroma, 0.185)
            for _ in 0..<10 {
                let scale = targetC / max(chroma, 1e-6)
                let cand = oklabToSRGB(Lab(l: targetL, a: lab.a * scale, b: lab.b * scale))
                    .colorValue
                let inkLum = cand.relativeLuminance
                let wcag = contrastRatio(inkLum, darkBgRefLum)
                let apca = abs(SpineContrast.apca(text: cand, background: darkBgRefColor))
                if inkLum >= 0.37 && wcag >= minWCAG && apca >= 60 {
                    return (cand, true)
                }
                targetL = min(0.90, targetL + 0.035)
                targetC = max(0.11, targetC * 0.97)
            }
            let scale = targetC / max(chroma, 1e-6)
            let cand = oklabToSRGB(Lab(l: targetL, a: lab.a * scale, b: lab.b * scale)).colorValue
            let wcag = contrastRatio(cand.relativeLuminance, darkBgRefLum)
            let apca = abs(SpineContrast.apca(text: cand, background: darkBgRefColor))
            if cand.relativeLuminance >= 0.36 && wcag >= minWCAG && apca >= 60 {
                return (cand, true)
            }
            return (fallback, false)
        } else {
            // Light edge: keep rich chromatic inks (crimson, navy, forest, rust) if L <= 0.74,
            // deepening L so contrast passes cleanly.
            guard lab.l <= 0.74 else { return (fallback, false) }
            var targetL = lab.l
            var targetC = min(chroma, 0.165)
            for _ in 0..<12 {
                let scale = targetC / max(chroma, 1e-6)
                let cand = oklabToSRGB(Lab(l: targetL, a: lab.a * scale, b: lab.b * scale))
                    .colorValue
                let wcag = contrastRatio(backgroundLuminance, cand.relativeLuminance)
                let apca = abs(SpineContrast.apca(text: cand, background: refBgColor))
                if wcag >= minWCAG && apca >= 60 {
                    return (cand, true)
                }
                targetL = max(0.24, targetL - 0.045)
                targetC = max(0.07, targetC * 0.95)
            }
            return (fallback, false)
        }
    }

    // MARK: - Surface Builders

    private static func solidResult(
        modelCloth: ColorValue, modelInk: ColorValue, headBoardHex: String,
        checkChromatic: Bool
    ) -> Result {
        var proposedInk = modelInk
        if checkChromatic {
            let clothLum = modelCloth.relativeLuminance
            let useDark = clothLum >= 0.42
            let (chromatic, kept) = resolveChromaticInk(
                modelInk, useDarkInk: useDark, backgroundLuminance: clothLum,
                backgroundColor: modelCloth, isSolid: true)
            if kept {
                proposedInk = chromatic
            }
        }
        let (fg, bg) = SpineContrast.resolve(foreground: proposedInk, background: modelCloth)
        let surface = SpineSurface(style: "solidRuled", headBoard: headBoardHex)
        return Result(background: bg, foreground: fg, surface: surface)
    }

    private static func buildExtendedEdge(
        from cover: CGImage, image: PixelBuffer, trim: ScanTrim,
        preferredInk: ColorValue, headBoardHex: String
    ) -> Result? {
        guard var canvas = makeOrientedCanvas(from: image, trim: trim) else { return nil }
        canvas = gaussianBlur(
            canvas, width: canvasWidth, height: canvasHeight, sigmaX: 9.0, sigmaY: 10.0)
        for index in canvas.indices {
            canvas[index] = softMute(canvas[index], maxChroma: 0.15)
        }

        let lums = canvas.map(\.relativeLuminance)
        let medLum = median(lums)
        let useDarkInk = medLum >= 0.46
        let ink: ColorValue

        if useDarkInk {
            let p10 = percentile(lums, 0.10)
            let refLum = max(p10, medLum * 0.85)
            ink =
                resolveChromaticInk(
                    preferredInk, useDarkInk: true, backgroundLuminance: refLum
                )
                .ink
            let inkLum = ink.relativeLuminance
            if contrastRatio(p10, inkLum) < 6.0 {
                let alpha = min(0.55, max(0.15, (0.36 - p10) * 1.4))
                let target = RGB(r: 245, g: 242, b: 236)
                for index in canvas.indices {
                    canvas[index] = blend(canvas[index], toward: target, alpha: alpha)
                }
            }
        } else {
            let p92 = percentile(lums, 0.92)
            ink =
                resolveChromaticInk(
                    preferredInk, useDarkInk: false, backgroundLuminance: p92
                )
                .ink
            let inkLum = ink.relativeLuminance
            if contrastRatio(p92, inkLum) < 6.2 {
                let targetBg = max(0.015, (inkLum + 0.05) / 6.3 - 0.05)
                let needed = min(
                    0.68, max(0.22, 1.0 - pow(targetBg / max(p92, targetBg + 0.01), 0.55)))
                applyDarkScrim(&canvas, width: canvasWidth, height: canvasHeight, needed: needed)
            }
        }

        var cells = downsampleGrid(canvas, width: canvasWidth, height: canvasHeight, cuts: nil)
        enforceGridContrast(
            &cells, columns: gridColumns, rows: gridRows, seams: nil, titleLead: nil,
            foreground: ink, authorInk: nil)

        let bg = safeBackgroundColor(
            from: cells, columns: gridColumns, titleRange: 0..<gridColumns,
            foreground: ink)
        let surface = SpineSurface(
            style: "extendedEdge", grid: cells.map(\.hex), columns: gridColumns,
            headBoard: headBoardHex)
        guard surface.isValid(foreground: ink, background: bg) else { return nil }
        return Result(background: bg, foreground: ink, surface: surface)
    }

    private static func buildBandedEdge(
        from cover: CGImage, image: PixelBuffer, trim: ScanTrim, seams: [Double],
        preferredInk: ColorValue, headBoardHex: String
    ) -> Result? {
        guard let oriented = makeOrientedCanvas(from: image, trim: trim) else { return nil }
        let sortedSeams = seams.sorted()
        let cuts =
            [0]
            + sortedSeams.map {
                max(5, min(canvasWidth - 5, Int(($0 * Double(canvasWidth)).rounded())))
            }
            + [canvasWidth]
        guard zip(cuts, cuts.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }

        // Place title cleanly past a top cap when seams[0] is in 0.10...0.25.
        let titleLead: Double?
        let titleBandIdx: Int
        if let first = sortedSeams.first, (0.10...0.25).contains(first) {
            let lead = min(0.28, first + 0.032)
            titleLead = min(0.28, max(0.10, (lead * 1000.0).rounded() / 1000.0))
            titleBandIdx = 1
        } else {
            titleLead = nil
            titleBandIdx = 0
        }

        let authorProbeX = Int(0.88 * Double(canvasWidth))
        var authorBandIdx = cuts.count - 2
        for bi in 0..<(cuts.count - 1) where cuts[bi] <= authorProbeX && authorProbeX < cuts[bi + 1]
        {
            authorBandIdx = bi
        }

        var out = oriented
        var bandInks: [Int: ColorValue] = [:]

        for bi in 0..<(cuts.count - 1) {
            let c0 = cuts[bi]
            let c1 = cuts[bi + 1]
            let segWidth = c1 - c0
            var seg = [RGB](repeating: RGB(r: 0, g: 0, b: 0), count: segWidth * canvasHeight)
            for y in 0..<canvasHeight {
                for x in 0..<segWidth {
                    seg[y * segWidth + x] = oriented[y * canvasWidth + (c0 + x)]
                }
            }

            // Blur strictly inside this band so zero color bleeds across seams.
            let sigX = min(9.0, max(2.0, Double(segWidth) * 0.12))
            seg = gaussianBlur(
                seg, width: segWidth, height: canvasHeight, sigmaX: sigX, sigmaY: 9.0)
            for index in seg.indices {
                seg[index] = softMute(seg[index], maxChroma: 0.15)
            }

            let hasText = (bi == titleBandIdx || bi == authorBandIdx)
            let bandPreferred = (bi == titleBandIdx) ? preferredInk : nil
            let ink = applyBandInkAndScrim(
                &seg, width: segWidth, height: canvasHeight,
                preferredInk: bandPreferred, hasText: hasText)
            bandInks[bi] = ink

            for y in 0..<canvasHeight {
                for x in 0..<segWidth {
                    out[y * canvasWidth + (c0 + x)] = seg[y * segWidth + x]
                }
            }
        }

        guard let titleInk = bandInks[titleBandIdx], let authorInkVal = bandInks[authorBandIdx]
        else { return nil }
        let distinctAuthorInk: ColorValue? = authorInkVal != titleInk ? authorInkVal : nil

        // Downsample each column strictly inside its owning band so seams never bleed into grid cells.
        var cells = downsampleGrid(
            out, width: canvasWidth, height: canvasHeight, cuts: (seams: sortedSeams, cuts: cuts))
        enforceGridContrast(
            &cells, columns: gridColumns, rows: gridRows, seams: sortedSeams, titleLead: titleLead,
            foreground: titleInk, authorInk: distinctAuthorInk)

        let titleColStart = min(
            gridColumns - 1,
            max(
                0,
                Int(
                    (Double(cuts[titleBandIdx]) / Double(canvasWidth) * Double(gridColumns))
                        .rounded(.down))))
        let titleColEnd = min(
            gridColumns,
            max(
                titleColStart + 1,
                Int(
                    (Double(cuts[titleBandIdx + 1]) / Double(canvasWidth) * Double(gridColumns))
                        .rounded(.up))))
        let bg = safeBackgroundColor(
            from: cells, columns: gridColumns, titleRange: titleColStart..<titleColEnd,
            foreground: titleInk)
        let surface = SpineSurface(
            style: "bandedEdge", grid: cells.map(\.hex), columns: gridColumns,
            seams: sortedSeams, authorInk: distinctAuthorInk?.hex, titleLead: titleLead,
            headBoard: headBoardHex)
        guard surface.isValid(foreground: titleInk, background: bg) else { return nil }
        return Result(background: bg, foreground: titleInk, surface: surface)
    }

    private static func applyBandInkAndScrim(
        _ band: inout [RGB], width: Int, height: Int,
        preferredInk: ColorValue?, hasText: Bool
    ) -> ColorValue {
        let lums = band.map(\.relativeLuminance)
        let medLum = median(lums)
        // 0.27 luminance crossover gives warm-gray caps crisp dark charcoal ink.
        let useDarkInk = medLum >= 0.27
        if useDarkInk {
            let p10 = percentile(lums, 0.10)
            let refLum = max(p10, medLum * 0.90)
            let ink = resolveChromaticInk(
                preferredInk, useDarkInk: true, backgroundLuminance: refLum
            )
            .ink
            if hasText && contrastRatio(p10, ink.relativeLuminance) < 6.0 {
                let alpha = min(0.50, max(0.14, (0.34 - p10) * 1.25))
                let target = RGB(r: 245, g: 242, b: 236)
                for index in band.indices {
                    band[index] = blend(band[index], toward: target, alpha: alpha)
                }
            }
            return ink
        } else {
            let p92 = percentile(lums, 0.92)
            let ink = resolveChromaticInk(
                preferredInk, useDarkInk: false, backgroundLuminance: p92
            )
            .ink
            let inkLum = ink.relativeLuminance
            if hasText && contrastRatio(p92, inkLum) < 6.2 {
                let targetBg = max(0.015, (inkLum + 0.05) / 6.3 - 0.05)
                let needed = min(
                    0.68, max(0.22, 1.0 - pow(targetBg / max(p92, targetBg + 0.01), 0.55)))
                applyDarkScrim(&band, width: width, height: height, needed: needed)
            }
            return ink
        }
    }

    private static func applyDarkScrim(
        _ pixels: inout [RGB], width: Int, height: Int, needed: Double
    ) {
        let denom = Double(max(1, height - 1))
        for y in 0..<height {
            let yy = -1.0 + 2.0 * (Double(y) / denom)
            let bandWeight = 0.78 + 0.22 * exp(-(yy * yy) / 0.45)
            let scrim = min(0.74, max(0.0, needed * bandWeight))
            let keep = 1.0 - scrim
            let rowStart = y * width
            for x in 0..<width {
                let idx = rowStart + x
                pixels[idx].r *= keep
                pixels[idx].g *= keep
                pixels[idx].b *= keep
            }
        }
    }

    // MARK: - Grid Downsampling & Per-Cell Contrast Guarantee

    private static func downsampleGrid(
        _ canvas: [RGB], width: Int, height: Int,
        cuts: (seams: [Double], cuts: [Int])?
    ) -> [ColorValue] {
        var result = [ColorValue](
            repeating: ColorValue(red: 0, green: 0, blue: 0), count: gridColumns * gridRows)
        let rowStep = height / gridRows
        let colStep = width / gridColumns
        let edges: [Double]? = cuts.map { [0.0] + $0.seams + [1.0] }

        for col in 0..<gridColumns {
            var x0 = col * colStep
            var x1 = (col == gridColumns - 1) ? width : (col + 1) * colStep

            if let cuts, let edges {
                let center = (Double(col) + 0.5) / Double(gridColumns)
                var bandIdx = edges.count - 2
                for bi in 0..<(edges.count - 1) {
                    let isLast = (bi == edges.count - 2)
                    if center >= edges[bi]
                        && (isLast ? center <= edges[bi + 1] : center < edges[bi + 1])
                    {
                        bandIdx = bi
                        break
                    }
                }
                let bandX0 = cuts.cuts[bandIdx]
                let bandX1 = cuts.cuts[bandIdx + 1]
                let clampedX0 = max(bandX0, x0)
                let clampedX1 = min(bandX1, x1)
                if clampedX0 < clampedX1 {
                    x0 = clampedX0
                    x1 = clampedX1
                } else {
                    let mid = min(bandX1 - 1, max(bandX0, (x0 + x1) / 2))
                    x0 = mid
                    x1 = mid + 1
                }
            }

            for row in 0..<gridRows {
                let y0 = row * rowStep
                let y1 = (row == gridRows - 1) ? height : (row + 1) * rowStep
                var sumR = 0.0
                var sumG = 0.0
                var sumB = 0.0
                var count = 0
                for y in y0..<y1 {
                    let rowStart = y * width
                    for x in x0..<x1 {
                        let p = canvas[rowStart + x]
                        sumR += p.r
                        sumG += p.g
                        sumB += p.b
                        count += 1
                    }
                }
                let denom = Double(max(1, count))
                result[row * gridColumns + col] =
                    RGB(
                        r: sumR / denom, g: sumG / denom, b: sumB / denom
                    )
                    .colorValue
            }
        }
        return result
    }

    /// Guarantees every cell in both `ios` (`CloudContract.swift`) and `tvos`
    /// (`SpineCloudStore.swift`) title and tail zones meets >= 3.6:1 WCAG contrast against its
    /// respective ink, gently blending any lagging cell toward the light/dark scrim target.
    private static func enforceGridContrast(
        _ cells: inout [ColorValue], columns: Int, rows: Int,
        seams: [Double]?, titleLead: Double?,
        foreground: ColorValue, authorInk: ColorValue?
    ) {
        let tailBand: (start: Double, end: Double)?
        if let seams, !seams.isEmpty {
            let edges = [0.0] + seams + [1.0]
            tailBand = zip(edges, edges.dropFirst()).first { $0.0 <= 0.88 && 0.88 < $0.1 }
        } else {
            tailBand = nil
        }

        let tailStart = tailBand.map { max(0.72, $0.start) } ?? 0.72
        let tailEnd = tailBand?.end ?? 1.0
        let titleStart = titleLead ?? 0.0
        let titleEnd = (tailBand?.start).map { $0 >= 0.55 ? min(0.65, $0) : 0.65 } ?? 0.65
        let tailInk = authorInk ?? foreground

        let titleCols = zoneColumns(count: columns, lower: titleStart, upper: titleEnd)
        let tailCols = zoneColumns(count: columns, lower: tailStart, upper: tailEnd)

        for row in 0..<rows {
            let rowOffset = row * columns
            for col in titleCols {
                cells[rowOffset + col] = nudgedCell(cells[rowOffset + col], against: foreground)
            }
            for col in tailCols {
                cells[rowOffset + col] = nudgedCell(cells[rowOffset + col], against: tailInk)
            }
        }
    }

    private static func zoneColumns(count: Int, lower: Double, upper: Double) -> [Int] {
        let tol = 1e-9
        let matched = (0..<count)
            .filter { col in
                let center = (Double(col) + 0.5) / Double(count)
                return center >= lower - tol && center <= upper + tol
            }
        if !matched.isEmpty { return matched }
        let midpoint = (lower + upper) * 0.5
        return [min(count - 1, max(0, Int((midpoint * Double(count)).rounded(.down))))]
    }

    private static func nudgedCell(_ cell: ColorValue, against ink: ColorValue) -> ColorValue {
        guard cell.contrast(with: ink) < 3.55 else { return cell }
        let darkInk = ink.relativeLuminance < 0.25
        let target =
            darkInk
            ? RGB(r: 245, g: 242, b: 236)
            : RGB(r: 10, g: 10, b: 10)
        let base = RGB(cell)
        for step in 1...20 {
            let alpha = Double(step) / 20.0
            let candidate = blend(base, toward: target, alpha: alpha).colorValue
            if candidate.contrast(with: ink) >= 3.6 {
                return candidate
            }
        }
        return target.colorValue
    }

    /// Computes a representative cloth color for `backgroundHex` from the title region of `cells`,
    /// also nudging it if needed so older readers that ignore `surface` still see >= 3.5:1 contrast
    /// against `foreground`.
    private static func safeBackgroundColor(
        from cells: [ColorValue], columns: Int, titleRange: Range<Int>, foreground: ColorValue
    ) -> ColorValue {
        let rows = cells.count / columns
        var rs: [Double] = []
        var gs: [Double] = []
        var bs: [Double] = []
        for row in 0..<rows {
            for col in titleRange {
                let c = cells[row * columns + col]
                rs.append(Double(c.red))
                gs.append(Double(c.green))
                bs.append(Double(c.blue))
            }
        }
        let med = RGB(r: median(rs), g: median(gs), b: median(bs)).colorValue
        return nudgedCell(med, against: foreground)
    }

    // MARK: - Cover Analysis Helpers

    private static func detectScanTrim(in image: PixelBuffer) -> ScanTrim {
        let w = image.width
        let h = image.height
        let defaultX0 = min(max(0, w - 1), max(1, Int(Double(w) * 0.025)))
        let defaultX1 = min(w, max(defaultX0 + 6, Int(Double(w) * 0.125)))
        let defaultY0 = min(max(0, h - 1), max(0, Int(Double(h) * 0.015)))
        let defaultY1 = min(h, max(defaultY0 + 1, Int(Double(h) * 0.985)))

        guard w >= 12, h >= 12 else {
            return ScanTrim(x0: 0, x1: w, y0: 0, y1: h, leftTrimFraction: 0)
        }

        // Left edge scan border (0...9.5% width)
        let probeW = min(w, max(8, Int(Double(w) * 0.14)))
        let leftY0 = Int(Double(h) * 0.05)
        let leftY1 = max(leftY0 + 1, Int(Double(h) * 0.95))
        var leftMeans = [Lab](repeating: Lab(l: 0, a: 0, b: 0), count: probeW)
        var leftStds = [Double](repeating: 0, count: probeW)
        let rowCount = Double(leftY1 - leftY0)
        for x in 0..<probeW {
            var sumL = 0.0
            var sumA = 0.0
            var sumB = 0.0
            var sumL2 = 0.0
            var sumA2 = 0.0
            var sumB2 = 0.0
            for y in leftY0..<leftY1 {
                let lab = image.lab(x: x, y: y)
                sumL += lab.l
                sumA += lab.a
                sumB += lab.b
                sumL2 += lab.l * lab.l
                sumA2 += lab.a * lab.a
                sumB2 += lab.b * lab.b
            }
            let mL = sumL / rowCount
            let mA = sumA / rowCount
            let mB = sumB / rowCount
            leftMeans[x] = Lab(l: mL, a: mA, b: mB)
            let varL = max(0, sumL2 / rowCount - mL * mL)
            let varA = max(0, sumA2 / rowCount - mA * mA)
            let varB = max(0, sumB2 / rowCount - mB * mB)
            leftStds[x] = sqrt(varL + varA + varB)
        }
        let lTrim = trimEdge1D(
            means: leftMeans, stds: leftStds,
            maxScan: Int(Double(w) * 0.095),
            minScan: max(2, Int(Double(w) * 0.008)))

        let x0: Int
        let x1: Int
        let trimFrac: Double
        if lTrim > 0 {
            x0 = max(0, min(w - 10, lTrim + max(2, Int(Double(w) * 0.012))))
            x1 = min(w, max(x0 + 6, x0 + Int(Double(w) * 0.10)))
            trimFrac = (Double(x0) / Double(w) * 1000.0).rounded() / 1000.0
        } else {
            x0 = defaultX0
            x1 = defaultX1
            trimFrac = 0.0
        }

        // Top & bottom scan margins (0...7% height)
        let probeH = min(h, max(8, Int(Double(h) * 0.11)))
        let midX0 = min(w - 1, max(x0, Int(Double(w) * 0.08)))
        let midX1 = min(w, max(midX0 + 1, Int(Double(w) * 0.92)))
        let colCount = Double(midX1 - midX0)

        func rowProfile(reversed: Bool) -> (means: [Lab], stds: [Double]) {
            var means = [Lab](repeating: Lab(l: 0, a: 0, b: 0), count: probeH)
            var stds = [Double](repeating: 0, count: probeH)
            for i in 0..<probeH {
                let y = reversed ? (h - 1 - i) : i
                var sumL = 0.0
                var sumA = 0.0
                var sumB = 0.0
                var sumL2 = 0.0
                var sumA2 = 0.0
                var sumB2 = 0.0
                for x in midX0..<midX1 {
                    let lab = image.lab(x: x, y: y)
                    sumL += lab.l
                    sumA += lab.a
                    sumB += lab.b
                    sumL2 += lab.l * lab.l
                    sumA2 += lab.a * lab.a
                    sumB2 += lab.b * lab.b
                }
                let mL = sumL / colCount
                let mA = sumA / colCount
                let mB = sumB / colCount
                means[i] = Lab(l: mL, a: mA, b: mB)
                let varL = max(0, sumL2 / colCount - mL * mL)
                let varA = max(0, sumA2 / colCount - mA * mA)
                let varB = max(0, sumB2 / colCount - mB * mB)
                stds[i] = sqrt(varL + varA + varB)
            }
            return (means, stds)
        }

        let topProfile = rowProfile(reversed: false)
        let tTrim = trimEdge1D(
            means: topProfile.means, stds: topProfile.stds,
            maxScan: Int(Double(h) * 0.07),
            minScan: max(2, Int(Double(h) * 0.006)))

        let botProfile = rowProfile(reversed: true)
        let bTrim = trimEdge1D(
            means: botProfile.means, stds: botProfile.stds,
            maxScan: Int(Double(h) * 0.07),
            minScan: max(2, Int(Double(h) * 0.006)))

        let y0 = tTrim > 0 ? max(defaultY0, tTrim + max(2, Int(Double(h) * 0.01))) : defaultY0
        let y1 = bTrim > 0 ? min(defaultY1, h - bTrim - max(2, Int(Double(h) * 0.01))) : defaultY1
        let safeY0 = min(max(0, y0), max(0, h - 2))
        let safeY1 = max(safeY0 + 1, min(h, y1))
        let safeX0 = min(max(0, x0), max(0, w - 2))
        let safeX1 = max(safeX0 + 1, min(w, x1))
        return ScanTrim(
            x0: safeX0, x1: safeX1, y0: safeY0, y1: safeY1, leftTrimFraction: trimFrac)
    }

    private static func trimEdge1D(
        means: [Lab], stds: [Double], maxScan: Int, minScan: Int
    ) -> Int {
        guard means.count >= 8 else { return 0 }
        let c0 = means[0].chroma
        let l0 = means[0].l
        if c0 >= 0.035 || (0.14 <= l0 && l0 <= 0.86) || stds[0] >= 0.06 {
            return 0
        }
        var end = 0
        let scanLimit = min(means.count - 4, maxScan)
        for i in 0..<max(0, scanLimit) {
            let ci = means[i].chroma
            if stds[i] < 0.065 && ci < 0.045 && means[i].distance(to: means[0]) < 0.07 {
                end = i + 1
            } else {
                break
            }
        }
        if end < minScan || end >= means.count - 3 {
            return 0
        }
        var artStart = end
        if l0 > 0.86 {
            let creaseLimit = min(means.count - 2, end + max(3, Int(Double(maxScan) * 0.16)))
            for i in end..<max(end, creaseLimit) {
                if means[i].l < 0.25 && stds[i] < 0.14 {
                    artStart = i + 1
                } else {
                    break
                }
            }
        }
        let probe = min(means.count - 1, artStart + 3)
        if means[probe].distance(to: means[0]) <= 0.12 {
            return 0
        }
        return artStart
    }

    private static func sampleHeadBoard(in image: PixelBuffer) -> ColorValue {
        let w = image.width
        let h = image.height
        let y0 = max(0, Int(Double(h) * 0.015))
        let y1 = min(h, max(y0 + 1, Int(Double(h) * 0.075)))
        let x0 = max(0, Int(Double(w) * 0.12))
        let x1 = min(w, max(x0 + 1, Int(Double(w) * 0.88)))
        var rs: [Double] = []
        var gs: [Double] = []
        var bs: [Double] = []
        rs.reserveCapacity((y1 - y0) * (x1 - x0))
        gs.reserveCapacity((y1 - y0) * (x1 - x0))
        bs.reserveCapacity((y1 - y0) * (x1 - x0))
        for y in y0..<y1 {
            for x in x0..<x1 {
                let p = image.rgb(x: x, y: y)
                rs.append(p.r)
                gs.append(p.g)
                bs.append(p.b)
            }
        }
        let med = RGB(r: median(rs), g: median(gs), b: median(bs))
        return softMute(med, maxChroma: 0.14).colorValue
    }

    private static func measureStrip(in image: PixelBuffer, trim: ScanTrim)
        -> (totalStd: Double, horizStd85: Double)
    {
        let stripW = trim.x1 - trim.x0
        let stripH = trim.y1 - trim.y0
        guard stripW > 0, stripH > 0 else { return (0, 0) }
        var sumL = 0.0
        var sumA = 0.0
        var sumB = 0.0
        var sumL2 = 0.0
        var sumA2 = 0.0
        var sumB2 = 0.0
        var rowStds = [Double]()
        rowStds.reserveCapacity(stripH)
        let wCount = Double(stripW)

        for y in trim.y0..<trim.y1 {
            var rL = 0.0
            var rA = 0.0
            var rB = 0.0
            var rL2 = 0.0
            var rA2 = 0.0
            var rB2 = 0.0
            for x in trim.x0..<trim.x1 {
                let lab = image.lab(x: x, y: y)
                rL += lab.l
                rA += lab.a
                rB += lab.b
                rL2 += lab.l * lab.l
                rA2 += lab.a * lab.a
                rB2 += lab.b * lab.b
            }
            sumL += rL
            sumA += rA
            sumB += rB
            sumL2 += rL2
            sumA2 += rA2
            sumB2 += rB2
            let mL = rL / wCount
            let mA = rA / wCount
            let mB = rB / wCount
            let vL = max(0, rL2 / wCount - mL * mL)
            let vA = max(0, rA2 / wCount - mA * mA)
            let vB = max(0, rB2 / wCount - mB * mB)
            rowStds.append(sqrt(vL + vA + vB))
        }
        let total = Double(stripW * stripH)
        let mL = sumL / total
        let mA = sumA / total
        let mB = sumB / total
        let vL = max(0, sumL2 / total - mL * mL)
        let vA = max(0, sumA2 / total - mA * mA)
        let vB = max(0, sumB2 / total - mB * mB)
        return (sqrt(vL + vA + vB), percentile(rowStds, 0.85))
    }

    private static func hasPictureInPictureBorder(in image: PixelBuffer) -> Bool {
        let w = image.width
        let h = image.height
        guard w >= 40, h >= 40 else { return false }
        let y0 = Int(Double(h) * 0.04)
        let y1 = Int(Double(h) * 0.96)
        guard y1 - y0 >= 4 else { return false }

        let oL0 = max(1, Int(Double(w) * 0.01))
        let oL1 = max(oL0 + 1, max(2, Int(Double(w) * 0.038)))
        let iL0 = max(3, Int(Double(w) * 0.06))
        let iL1 = max(iL0 + 1, max(5, Int(Double(w) * 0.125)))
        let oR0 = min(w - 2, Int(Double(w) * 0.962))
        let oR1 = min(w, max(oR0 + 1, min(w - 1, Int(Double(w) * 0.99))))
        let iR0 = min(w - 5, Int(Double(w) * 0.875))
        let iR1 = min(w, max(iR0 + 1, min(w - 3, Int(Double(w) * 0.94))))
        guard oL1 <= w, iL1 <= w, oR0 >= 0, iR0 >= 0 else { return false }

        func stripMean(y: Int, xRange: Range<Int>) -> Lab {
            var sL = 0.0
            var sA = 0.0
            var sB = 0.0
            for x in xRange {
                let lab = image.lab(x: x, y: y)
                sL += lab.l
                sA += lab.a
                sB += lab.b
            }
            let c = Double(xRange.count)
            return Lab(l: sL / c, a: sA / c, b: sB / c)
        }

        let rowCount = y1 - y0
        var oLs: [Lab] = []
        oLs.reserveCapacity(rowCount)
        var frameOL: [Lab] = []
        var frameOR: [Lab] = []

        for y in y0..<y1 {
            let oL = stripMean(y: y, xRange: oL0..<oL1)
            let iL = stripMean(y: y, xRange: iL0..<iL1)
            let oR = stripMean(y: y, xRange: oR0..<oR1)
            let iR = stripMean(y: y, xRange: iR0..<iR1)
            oLs.append(oL)
            if iL.distance(to: oL) > 0.18 && iR.distance(to: oR) > 0.18 {
                frameOL.append(oL)
                frameOR.append(oR)
            }
        }
        guard Double(frameOL.count) / Double(rowCount) >= 0.20 else { return false }
        let medL = min(median(frameOL.map(\.l)), median(frameOR.map(\.l)))
        let medC = max(median(frameOL.map(\.chroma)), median(frameOR.map(\.chroma)))
        var diffs: [Double] = []
        diffs.reserveCapacity(max(0, oLs.count - 1))
        for i in 0..<(oLs.count - 1) {
            diffs.append(oLs[i + 1].distance(to: oLs[i]))
        }
        let rowSmooth = median(diffs)
        return medL > 0.72 && medC < 0.05 && rowSmooth < 0.025
    }

    /// Crops the trimmed left-edge strip, transposes it so head->tail runs left->right and
    /// hinge->interior runs top->bottom, and resizes cleanly to `canvasWidth × canvasHeight`.
    private static func makeOrientedCanvas(from image: PixelBuffer, trim: ScanTrim) -> [RGB]? {
        let stripW = trim.x1 - trim.x0
        let stripH = trim.y1 - trim.y0
        guard stripW > 0, stripH > 0 else { return nil }

        // Transpose strip into an RGBA buffer of size (stripH × stripW).
        var transposed = [UInt8](repeating: 255, count: stripH * stripW * 4)
        for y in 0..<stripH {
            let srcY = trim.y0 + y
            for x in 0..<stripW {
                let srcX = trim.x0 + x
                let srcOffset = (srcY * image.width + srcX) * 4
                let dstOffset = (x * stripH + y) * 4
                transposed[dstOffset] = image.bytes[srcOffset]
                transposed[dstOffset + 1] = image.bytes[srcOffset + 1]
                transposed[dstOffset + 2] = image.bytes[srcOffset + 2]
                transposed[dstOffset + 3] = 255
            }
        }

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: Data(transposed) as CFData),
            let stripImage = CGImage(
                width: stripH, height: stripW, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: stripH * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
            let resized = decode(
                stripImage, width: canvasWidth, height: canvasHeight, quality: .high)
        else { return nil }

        var canvas = [RGB](repeating: RGB(r: 0, g: 0, b: 0), count: canvasWidth * canvasHeight)
        for y in 0..<canvasHeight {
            for x in 0..<canvasWidth {
                canvas[y * canvasWidth + x] = resized.rgb(x: x, y: y)
            }
        }
        return canvas
    }

    // MARK: - Math & Image Primitives

    private static func decode(_ image: CGImage, maxDimension: Int) -> PixelBuffer? {
        guard image.width > 0, image.height > 0 else { return nil }
        let longest = max(image.width, image.height)
        if longest <= maxDimension {
            return decode(image, width: image.width, height: image.height, quality: .none)
        }
        let scale = Double(maxDimension) / Double(longest)
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        return decode(image, width: w, height: h, quality: .high)
    }

    private static func decode(
        _ image: CGImage, width: Int, height: Int, quality: CGInterpolationQuality
    ) -> PixelBuffer? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.interpolationQuality = quality
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? PixelBuffer(width: width, height: height, bytes: bytes) : nil
    }

    private static func gaussianKernel(sigma: Double) -> [Double] {
        guard sigma > 0.05 else { return [1.0] }
        let radius = max(1, Int((sigma * 3.0).rounded(.up)))
        var kernel = [Double](repeating: 0, count: radius * 2 + 1)
        let twoSigma2 = 2.0 * sigma * sigma
        var sum = 0.0
        for i in -radius...radius {
            let v = exp(-(Double(i * i)) / twoSigma2)
            kernel[i + radius] = v
            sum += v
        }
        return kernel.map { $0 / sum }
    }

    /// Separable 2D Gaussian blur with clamped (`nearest`) boundaries.
    private static func gaussianBlur(
        _ input: [RGB], width: Int, height: Int, sigmaX: Double, sigmaY: Double
    ) -> [RGB] {
        let kx = gaussianKernel(sigma: sigmaX)
        let rx = kx.count / 2
        var temp = [RGB](repeating: RGB(r: 0, g: 0, b: 0), count: width * height)

        // Horizontal pass
        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<width {
                var r = 0.0
                var g = 0.0
                var b = 0.0
                for d in -rx...rx {
                    let sx = min(width - 1, max(0, x + d))
                    let w = kx[d + rx]
                    let p = input[rowStart + sx]
                    r += p.r * w
                    g += p.g * w
                    b += p.b * w
                }
                temp[rowStart + x] = RGB(r: r, g: g, b: b)
            }
        }

        // Vertical pass
        let ky = gaussianKernel(sigma: sigmaY)
        let ry = ky.count / 2
        var out = [RGB](repeating: RGB(r: 0, g: 0, b: 0), count: width * height)
        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<width {
                var r = 0.0
                var g = 0.0
                var b = 0.0
                for d in -ry...ry {
                    let sy = min(height - 1, max(0, y + d))
                    let w = ky[d + ry]
                    let p = temp[sy * width + x]
                    r += p.r * w
                    g += p.g * w
                    b += p.b * w
                }
                out[rowStart + x] = RGB(r: r, g: g, b: b)
            }
        }
        return out
    }

    private static func rgbToOKLab(_ rgb: RGB) -> Lab {
        func linear(_ value: Double) -> Double {
            let x = max(0, min(1, value / 255.0))
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        let r = linear(rgb.r)
        let g = linear(rgb.g)
        let b = linear(rgb.b)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return Lab(
            l: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            a: 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            b: 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    private static func oklabToSRGB(_ lab: Lab) -> RGB {
        let l = lab.l + 0.3963377774 * lab.a + 0.2158037573 * lab.b
        let m = lab.l - 0.1055613458 * lab.a - 0.0638541728 * lab.b
        let s = lab.l - 0.0894841775 * lab.a - 1.2914855480 * lab.b
        let l3 = l * l * l
        let m3 = m * m * m
        let s3 = s * s * s
        let r = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let g = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let b = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3
        func srgb(_ x: Double) -> Double {
            let c = max(0.0, min(1.0, x))
            let v = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055
            return max(0.0, min(255.0, v * 255.0))
        }
        return RGB(r: srgb(r), g: srgb(g), b: srgb(b))
    }

    private static func softMute(_ rgb: RGB, maxChroma: Double) -> RGB {
        var lab = rgbToOKLab(rgb)
        let chroma = lab.chroma
        let limit = max(0.0, maxChroma - max(0.0, lab.l - 0.72) * 0.28)
        guard chroma > limit else { return rgb }
        let scale = limit / max(chroma, 1e-6)
        lab.a *= scale
        lab.b *= scale
        return oklabToSRGB(lab)
    }

    private static func contrastRatio(_ l1: Double, _ l2: Double) -> Double {
        let hi = max(l1, l2)
        let lo = min(l1, l2)
        return (hi + 0.05) / (lo + 0.05)
    }

    private static func blend(_ a: RGB, toward b: RGB, alpha: Double) -> RGB {
        let inv = 1.0 - alpha
        return RGB(
            r: a.r * inv + b.r * alpha,
            g: a.g * inv + b.g * alpha,
            b: a.b * inv + b.b * alpha)
    }

    private static func grayColor(forLuminance luminance: Double) -> ColorValue {
        let c = max(0.0, min(1.0, luminance))
        let s = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055
        let byte = Int(max(0, min(255, (s * 255.0).rounded())))
        return ColorValue(red: byte, green: byte, blue: byte)
    }

    private static func meanLab(_ labs: [Lab], width: Int, y: Int, xRange: Range<Int>) -> Lab {
        var sL = 0.0
        var sA = 0.0
        var sB = 0.0
        let rowStart = y * width
        for x in xRange {
            let lab = labs[rowStart + x]
            sL += lab.l
            sA += lab.a
            sB += lab.b
        }
        let count = Double(xRange.count)
        return Lab(l: sL / count, a: sA / count, b: sB / count)
    }

    private static func median(_ values: [Double]) -> Double {
        percentile(values, 0.5)
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let pos = max(0, min(1, fraction)) * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }
}

// MARK: - Draw-Time Helpers

extension SpineSurface {
    /// Delicate rule and separator-dot tint for clean `solidRuled` spines: uses `accent` when its
    /// WCAG contrast against `cloth` reaches at least 2.2:1, else falls back to `ink`.
    static func solidRuleColor(
        cloth: ColorValue, ink: ColorValue, accent: ColorValue?
    ) -> ColorValue {
        if let accent, accent.contrast(with: cloth) >= 2.2 {
            return accent
        }
        return ink
    }

    /// Woven 3D headband tint derived from `accent` and `cloth`: uses `accent` softly muted to
    /// chroma <= 0.15 when its OKLab distance from `cloth` is at least 0.08, else falls back to
    /// `cloth`. Works on older designs without a stored `SpineSurface` as well.
    static func headbandColor(accent: ColorValue?, cloth: ColorValue) -> ColorValue {
        if let accent {
            let aLab = SpineContrast.lab(accent)
            let cLab = SpineContrast.lab(cloth)
            let dl = aLab.l - cLab.l
            let da = aLab.a - cLab.a
            let db = aLab.b - cLab.b
            if sqrt(dl * dl + da * da + db * db) >= 0.08 {
                return SpineSurfaceBuilder.softMute(accent, maxChroma: 0.15)
            }
        }
        return cloth
    }
}

// MARK: - Shared Surface Image Renderer

/// Renders a `SpineSurface`'s compact grid into a `CGImage` for both 2D (`SpineView`) and 3D
/// (`BoundBook`, `BookFactory`) spines.
///
/// For `extendedEdge`, upscales the full grid smoothly with `.high` interpolation. For
/// `bandedEdge`, renders each band slice independently into its seam-bounded pixel rectangle so
/// horizontal seam transitions stay razor-sharp with zero color bleed across seams.
enum SpineSurfaceRenderer {
    private struct CacheKey: Hashable, Sendable {
        let surface: SpineSurface
        let width: Int
        let height: Int
    }

    private static let cache = Mutex<[CacheKey: CGImage]>([:])

    static func image(for surface: SpineSurface, size: CGSize) -> CGImage? {
        guard let grid = surface.grid, let columns = surface.columns,
            columns >= 1, !grid.isEmpty, grid.count.isMultiple(of: columns),
            size.width > 0, size.height > 0
        else { return nil }

        let width = max(1, Int(size.width.rounded()))
        let height = max(1, Int(size.height.rounded()))
        let key = CacheKey(surface: surface, width: width, height: height)

        if let cached = cache.withLock({ $0[key] }) {
            return cached
        }

        let cells = grid.compactMap(ColorValue.init(hex:))
        guard cells.count == grid.count else { return nil }
        let rows = cells.count / columns

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high

        if surface.style == "bandedEdge", let seams = surface.seams, !seams.isEmpty {
            let edges = [0.0] + seams + [1.0]
            for bi in 0..<(edges.count - 1) {
                let start = edges[bi]
                let end = edges[bi + 1]
                let isLast = (bi == edges.count - 2)
                var bandCols = (0..<columns)
                    .filter { col in
                        let center = (Double(col) + 0.5) / Double(columns)
                        return center >= start && (isLast ? center <= end : center < end)
                    }
                if bandCols.isEmpty {
                    let mid = (start + end) * 0.5
                    bandCols = [
                        min(columns - 1, max(0, Int((mid * Double(columns)).rounded(.down))))
                    ]
                }
                guard
                    let bandImage = makeGridImage(
                        cells: cells, rows: rows, totalColumns: columns, selectedColumns: bandCols,
                        space: space)
                else { continue }
                let x0 = bi == 0 ? 0 : Int((start * Double(width)).rounded())
                let x1 = isLast ? width : Int((end * Double(width)).rounded())
                guard x1 > x0 else { continue }
                let rect = CGRect(x: x0, y: 0, width: x1 - x0, height: height)
                context.saveGState()
                context.clip(to: rect)
                context.draw(bandImage, in: rect)
                context.restoreGState()
            }
        } else {
            guard
                let gridImage = makeGridImage(
                    cells: cells, rows: rows, totalColumns: columns,
                    selectedColumns: Array(0..<columns), space: space)
            else { return nil }
            context.draw(gridImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }

        guard let rendered = context.makeImage() else { return nil }
        cache.withLock { store in
            if store.count >= 256 { store.removeAll(keepingCapacity: true) }
            store[key] = rendered
        }
        return rendered
    }

    private static func makeGridImage(
        cells: [ColorValue], rows: Int, totalColumns: Int, selectedColumns: [Int],
        space: CGColorSpace
    ) -> CGImage? {
        let colCount = selectedColumns.count
        guard colCount > 0, rows > 0 else { return nil }
        var bytes = [UInt8](repeating: 255, count: colCount * rows * 4)
        for row in 0..<rows {
            let srcRow = row * totalColumns
            let dstRow = row * colCount
            for (dstCol, srcCol) in selectedColumns.enumerated() {
                let color = cells[srcRow + srcCol]
                let offset = (dstRow + dstCol) * 4
                bytes[offset] = UInt8(clamping: color.red)
                bytes[offset + 1] = UInt8(clamping: color.green)
                bytes[offset + 2] = UInt8(clamping: color.blue)
                bytes[offset + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: colCount, height: rows, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: colCount * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
