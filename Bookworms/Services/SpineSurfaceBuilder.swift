import CoreGraphics
import Foundation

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
            ColorValue.relativeLuminance(red: r, green: g, blue: b)
        }

        var lab: SpineContrast.Lab {
            SpineContrast.lab(red: r, green: g, blue: b)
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

        init(lab: SpineContrast.Lab) {
            let (r, g, b) = SpineContrast.srgbChannels(lab)
            self.r = r
            self.g = g
            self.b = b
        }
    }

    private struct LabStats {
        var sumL = 0.0
        var sumA = 0.0
        var sumB = 0.0
        var sumL2 = 0.0
        var sumA2 = 0.0
        var sumB2 = 0.0
        var count = 0

        mutating func add(_ lab: SpineContrast.Lab) {
            sumL += lab.l
            sumA += lab.a
            sumB += lab.b
            sumL2 += lab.l * lab.l
            sumA2 += lab.a * lab.a
            sumB2 += lab.b * lab.b
            count += 1
        }

        mutating func merge(_ other: LabStats) {
            sumL += other.sumL
            sumA += other.sumA
            sumB += other.sumB
            sumL2 += other.sumL2
            sumA2 += other.sumA2
            sumB2 += other.sumB2
            count += other.count
        }

        var mean: SpineContrast.Lab {
            guard count > 0 else { return SpineContrast.Lab(l: 0, a: 0, b: 0) }
            let c = Double(count)
            return SpineContrast.Lab(l: sumL / c, a: sumA / c, b: sumB / c)
        }

        var std: Double {
            guard count > 0 else { return 0 }
            let c = Double(count)
            let mL = sumL / c
            let mA = sumA / c
            let mB = sumB / c
            let vL = max(0, sumL2 / c - mL * mL)
            let vA = max(0, sumA2 / c - mA * mA)
            let vB = max(0, sumB2 / c - mB * mB)
            return sqrt(vL + vA + vB)
        }
    }

    private struct InkScrimProfile {
        let darkCrossover: Double
        let darkRefScale: Double
        let lightMaxAlpha: Double

        static let extended = InkScrimProfile(
            darkCrossover: 0.46, darkRefScale: 0.85,
            lightMaxAlpha: 0.55)

        // 0.27 luminance crossover gives warm-gray caps crisp dark charcoal ink.
        static let banded = InkScrimProfile(
            darkCrossover: 0.27, darkRefScale: 0.90,
            lightMaxAlpha: 0.50)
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

        func lab(x: Int, y: Int) -> SpineContrast.Lab {
            rgb(x: x, y: y).lab
        }
    }

    // MARK: - Public API

    /// Analyzes `cover` and builds a validated `SpineSurface` together with updated `background`
    /// and `foreground` colors (`modelCloth` and `modelInk` are expected to be already contrast-
    /// resolved). Returns `nil` only if `cover` cannot be rasterized.
    static func build(
        from cover: CGImage, modelCloth: ColorValue, modelInk: ColorValue
    ) -> Result? {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return nil }
        let trim = detectScanTrim(in: image)
        let headBoard = sampleHeadBoard(in: image, trim: trim)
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
        let seams = detectHorizontalBands(in: image, trim: trim)
        if !seams.isEmpty,
            let banded = buildBandedEdge(
                image: image, trim: trim, seams: seams,
                preferredInk: modelInk, headBoardHex: headBoardHex)
        {
            return markingPatchy(banded)
        }

        // Default for illustrated / gradient / photographic covers -> extendedEdge.
        if let extended = buildExtendedEdge(
            image: image, trim: trim, preferredInk: modelInk, headBoardHex: headBoardHex)
        {
            return markingPatchy(extended)
        }

        return solidResult(
            modelCloth: modelCloth, modelInk: modelInk, headBoardHex: headBoardHex,
            checkChromatic: false)
    }

    /// Marks `result`'s edge surface `patchy` when its grid columns split into two color groups
    /// at least `patchyDistance` apart in OKLab, the smaller group covering `patchyShare` of the
    /// spine, such as a cap of another color at one end. In a review of 451 cover edges, these
    /// thresholds caught 23 edges that looked worse than cloth, such as The Fortress of
    /// Solitude's, and 4 that looked better.
    private static func markingPatchy(_ result: Result) -> Result {
        guard let grid = result.surface.grid, let columns = result.surface.columns,
            isPatchy(grid.compactMap(ColorValue.init(hex:)), columns: columns)
        else { return result }
        var surface = result.surface
        surface.patchy = true
        return Result(
            background: result.background, foreground: result.foreground, surface: surface)
    }

    static let patchyDistance = 0.30
    static let patchyShare = 0.10...0.45

    /// Splits the grid's column means (head to tail) into two groups with 2-means, seeded with
    /// the two farthest columns, and tests the groups' distance and the smaller group's share.
    static func isPatchy(_ cells: [ColorValue], columns: Int) -> Bool {
        guard columns >= 2, !cells.isEmpty, cells.count.isMultiple(of: columns) else {
            return false
        }
        let labs = cells.map(SpineContrast.lab)
        let rows = labs.count / columns
        let means = (0..<columns)
            .map { meanLab(stride(from: $0, to: rows * columns, by: columns).map { labs[$0] }) }
        var seeds = (0, 0, -1.0)
        for i in means.indices {
            for j in means.indices where means[i].distance(to: means[j]) > seeds.2 {
                seeds = (i, j, means[i].distance(to: means[j]))
            }
        }
        var centers = [means[seeds.0], means[seeds.1]]
        var inSecond = [Bool](repeating: false, count: columns)
        for _ in 0..<10 {
            inSecond = means.map { $0.distance(to: centers[0]) > $0.distance(to: centers[1]) }
            for group in [false, true] {
                let members = means.indices.filter { inSecond[$0] == group }.map { means[$0] }
                if !members.isEmpty { centers[group ? 1 : 0] = meanLab(members) }
            }
        }
        let share = Double(inSecond.filter(\.self).count) / Double(columns)
        return centers[0].distance(to: centers[1]) >= patchyDistance
            && patchyShare.contains(min(share, 1 - share))
    }

    private static func meanLab(_ labs: [SpineContrast.Lab]) -> SpineContrast.Lab {
        let count = Double(labs.count)
        return SpineContrast.Lab(
            l: labs.map(\.l).reduce(0, +) / count, a: labs.map(\.a).reduce(0, +) / count,
            b: labs.map(\.b).reduce(0, +) / count)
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

    /// Detects picture-in-picture covers where an inset rectangular graphic sits inside a
    /// symmetrical pale/uniform outer margin on both left and right edges.
    static func hasPictureInPictureBorder(in cover: CGImage) -> Bool {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return false }
        return hasPictureInPictureBorder(in: image)
    }

    /// Detects 1 to 3 crisp full-bleed horizontal band seams in `0.08...0.92` (head-to-tail, in
    /// trimmed `trim.y0..<trim.y1` coordinates) that cross both outer margins.
    static func detectHorizontalBands(in cover: CGImage) -> [Double] {
        guard let image = decode(cover, maxDimension: maxAnalysisDimension) else { return [] }
        let trim = detectScanTrim(in: image)
        return detectHorizontalBands(in: image, trim: trim)
    }

    // MARK: - Surface Builders

    private static func solidResult(
        modelCloth: ColorValue, modelInk: ColorValue, headBoardHex: String,
        checkChromatic: Bool
    ) -> Result {
        let surface = SpineSurface(style: "solidRuled", headBoard: headBoardHex)
        guard checkChromatic else {
            return Result(background: modelCloth, foreground: modelInk, surface: surface)
        }
        let clothLum = modelCloth.relativeLuminance
        let useDark = clothLum >= 0.42
        let (chromatic, kept) = resolveChromaticInk(
            modelInk, useDarkInk: useDark, backgroundLuminance: clothLum,
            backgroundColor: modelCloth, isSolid: true)
        guard kept else {
            return Result(background: modelCloth, foreground: modelInk, surface: surface)
        }
        let (fg, bg) = SpineContrast.resolve(foreground: chromatic, background: modelCloth)
        return Result(background: bg, foreground: fg, surface: surface)
    }

    private static func buildExtendedEdge(
        image: PixelBuffer, trim: ScanTrim, preferredInk: ColorValue, headBoardHex: String
    ) -> Result? {
        guard var canvas = makeOrientedCanvas(from: image, trim: trim) else { return nil }
        canvas = gaussianBlur(
            canvas, width: canvasWidth, height: canvasHeight, sigmaX: 9.0, sigmaY: 10.0)
        for index in canvas.indices {
            canvas[index] = clothMute(canvas[index])
        }

        let (ink, _) = applyInkAndScrim(
            &canvas, width: canvasWidth, height: canvasHeight,
            preferredInk: preferredInk, hasText: true, profile: .extended)

        var cells = downsampleGrid(canvas, width: canvasWidth, height: canvasHeight, cuts: nil)
        enforceGridContrast(
            &cells, columns: gridColumns, rows: gridRows, seams: nil, titleLead: nil,
            foreground: ink, authorInk: nil)

        let bg = safeBackgroundColor(
            from: cells, columns: gridColumns, titleRange: 0..<gridColumns, foreground: ink)
        let surface = SpineSurface(
            style: "extendedEdge", grid: cells.map(\.hex), columns: gridColumns,
            headBoard: headBoardHex)
        guard surface.isValid(foreground: ink, background: bg) else { return nil }
        return Result(background: bg, foreground: ink, surface: surface)
    }

    private static func buildBandedEdge(
        image: PixelBuffer, trim: ScanTrim, seams: [Double],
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

        // Place title cleanly past a top cap when seams[0] is in 0.08...0.25.
        let titleLead: Double?
        let titleBandIdx: Int
        if let first = sortedSeams.first, (0.08...0.25).contains(first) {
            let lead = min(0.28, first + 0.032)
            titleLead = min(0.28, max(0.10, (lead * 1000.0).rounded() / 1000.0))
            titleBandIdx = 1
        } else {
            titleLead = nil
            titleBandIdx = 0
        }
        let titleBounds = SpineSurface.titleZoneBounds(seams: sortedSeams, titleLead: titleLead)

        let authorProbeX = Int(0.88 * Double(canvasWidth))
        var authorBandIdx = cuts.count - 2
        for bi in 0..<(cuts.count - 1) where cuts[bi] <= authorProbeX && authorProbeX < cuts[bi + 1]
        {
            authorBandIdx = bi
        }

        var out = oriented
        var bandInks: [Int: ColorValue] = [:]
        var bandDarkInks: [Int: Bool] = [:]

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
                seg[index] = clothMute(seg[index])
            }

            let hasText = (bi == titleBandIdx || bi == authorBandIdx)
            let bandPreferred = (bi == titleBandIdx) ? preferredInk : nil
            let (ink, useDarkInk) = applyInkAndScrim(
                &seg, width: segWidth, height: canvasHeight,
                preferredInk: bandPreferred, hasText: hasText, profile: .banded)
            bandInks[bi] = ink
            bandDarkInks[bi] = useDarkInk

            for y in 0..<canvasHeight {
                for x in 0..<segWidth {
                    out[y * canvasWidth + (c0 + x)] = seg[y * segWidth + x]
                }
            }
        }

        // If a seam falls inside the title zone (not cleared by titleLead) and separates bands
        // whose optimal inks have opposite polarity, fall back cleanly to extendedEdge instead of
        // bleaching or crushing a band inside enforceGridContrast.
        for (index, seam) in sortedSeams.enumerated()
        where seam >= titleBounds.start && seam < titleBounds.end {
            if bandDarkInks[index] != bandDarkInks[index + 1] {
                return nil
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

    /// Picks title/band ink (preserving chromatic ink when contrast passes) and applies a light or
    /// dark adaptive scrim to `pixels` when `hasText` needs extra legibility headroom.
    private static func applyInkAndScrim(
        _ pixels: inout [RGB], width: Int, height: Int,
        preferredInk: ColorValue?, hasText: Bool, profile: InkScrimProfile
    ) -> (ink: ColorValue, useDarkInk: Bool) {
        let lums = pixels.map(\.relativeLuminance)
        let medLum = median(lums)
        let useDarkInk = medLum >= profile.darkCrossover
        if useDarkInk {
            let p10 = percentile(lums, 0.10)
            let refLum = max(p10, medLum * profile.darkRefScale)
            let ink =
                resolveChromaticInk(
                    preferredInk, useDarkInk: true, backgroundLuminance: refLum
                )
                .ink
            // The lightest wash that lets the ink read on the darkest cells.
            let target = RGB(r: 245, g: 242, b: 236)
            let darkest = RGB(grayColor(forLuminance: p10))
            let alpha =
                stride(from: 0.0, through: profile.lightMaxAlpha, by: 0.02)
                .first {
                    reads(ink, on: blend(darkest, toward: target, alpha: $0).colorValue)
                } ?? profile.lightMaxAlpha
            if hasText, alpha > 0 {
                for index in pixels.indices {
                    pixels[index] = blend(pixels[index], toward: target, alpha: alpha)
                }
            }
            return (ink, true)
        } else {
            let p92 = percentile(lums, 0.92)
            let ink =
                resolveChromaticInk(
                    preferredInk, useDarkInk: false, backgroundLuminance: p92
                )
                .ink
            // The lightest scrim that lets the ink read on the brightest cells. Scaling sRGB
            // channels by `keep` scales luminance by about `keep`^2.2.
            let needed =
                stride(from: 0.0, through: 0.68, by: 0.02)
                .first {
                    reads(ink, on: grayColor(forLuminance: p92 * pow(1 - $0, 2.2)))
                } ?? 0.68
            if hasText, needed > 0 {
                applyDarkScrim(&pixels, width: width, height: height, needed: needed)
            }
            return (ink, false)
        }
    }

    /// Whether `ink` reads on `cloth` by the shared rule (`SpineContrast.passes`), with a margin
    /// over 3.5:1 for the rounding that averaging cells adds.
    private static func reads(_ ink: ColorValue, on cloth: ColorValue) -> Bool {
        SpineContrast.passes(ink, on: cloth, minimumWCAG: 3.6)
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

    /// Preserves distinctive chromatic title inks (gold, amber, lime, crimson) when contrast can
    /// reach APCA Lc >= 60 and WCAG >= 4.5:1 (or >= 3.5:1 on solid cloth), nudging OKLab lightness
    /// before falling back to warm charcoal (`#161513`) or cream white (`#F6F4EE`).
    private static func resolveChromaticInk(
        _ preferredInk: ColorValue?, useDarkInk: Bool, backgroundLuminance: Double,
        backgroundColor: ColorValue? = nil, isSolid: Bool = false
    ) -> (ink: ColorValue, keptChromatic: Bool) {
        let fallback =
            useDarkInk
            ? ColorValue(red: 22, green: 21, blue: 19)
            : ColorValue(red: 246, green: 244, blue: 238)
        guard let preferredInk else { return (fallback, false) }
        let lab = SpineContrast.lab(preferredInk)
        let chroma = lab.chroma
        guard chroma >= 0.055 else { return (fallback, false) }

        let minWCAG = isSolid ? 3.5 : 4.5
        let refBgColor = backgroundColor ?? grayColor(forLuminance: backgroundLuminance)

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
            for step in 0..<11 {
                let scale = targetC / max(chroma, 1e-6)
                let cand = SpineContrast.color(
                    SpineContrast.Lab(l: targetL, a: lab.a * scale, b: lab.b * scale))
                let inkLum = cand.relativeLuminance
                let minLum = step == 10 ? 0.36 : 0.37
                let wcag = ColorValue.contrastRatio(inkLum, darkBgRefLum)
                let apca = abs(SpineContrast.apca(text: cand, background: darkBgRefColor))
                if inkLum >= minLum && wcag >= minWCAG && apca >= 60 {
                    return (cand, true)
                }
                targetL = min(0.90, targetL + 0.035)
                targetC = max(0.11, targetC * 0.97)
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
                let cand = SpineContrast.color(
                    SpineContrast.Lab(l: targetL, a: lab.a * scale, b: lab.b * scale))
                let wcag = ColorValue.contrastRatio(backgroundLuminance, cand.relativeLuminance)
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
                    RGB(r: sumR / denom, g: sumG / denom, b: sumB / denom).colorValue
            }
        }
        return result
    }

    /// Guarantees every cell in both `ios` (`CloudContract.swift`) and `tvos`
    /// (`SpineCloudStore.swift`) title and tail zones reads against its
    /// respective ink (`reads(_:on:)`), gently blending any lagging cell toward the light/dark scrim target.
    private static func enforceGridContrast(
        _ cells: inout [ColorValue], columns: Int, rows: Int,
        seams: [Double]?, titleLead: Double?,
        foreground: ColorValue, authorInk: ColorValue?
    ) {
        let zones = SpineSurface.contrastZoneColumns(
            columns: columns, seams: seams, titleLead: titleLead, inclusive: true)
        let tailInk = authorInk ?? foreground

        for row in 0..<rows {
            let rowOffset = row * columns
            for col in zones.title {
                cells[rowOffset + col] = nudgedCell(cells[rowOffset + col], against: foreground)
            }
            for col in zones.tail {
                cells[rowOffset + col] = nudgedCell(cells[rowOffset + col], against: tailInk)
            }
        }
    }

    private static func nudgedCell(_ cell: ColorValue, against ink: ColorValue) -> ColorValue {
        guard !reads(ink, on: cell) else { return cell }
        let darkInk = ink.relativeLuminance < 0.25
        let target = darkInk ? RGB(r: 245, g: 242, b: 236) : RGB(r: 10, g: 10, b: 10)
        let base = RGB(cell)
        for step in 1...20 {
            let alpha = Double(step) / 20.0
            let candidate = blend(base, toward: target, alpha: alpha).colorValue
            if reads(ink, on: candidate) {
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

    private static func detectHorizontalBands(in image: PixelBuffer, trim: ScanTrim) -> [Double] {
        let stripH = trim.y1 - trim.y0
        guard stripH >= 12, image.width >= 12 else { return [] }

        // Crop vertically to trim.y0..<trim.y1 so seam fractions match the oriented canvas and
        // scan borders at the top/bottom never shift seams or masquerade as band splits.
        let rowBytes = image.width * 4
        let sliceData = Data(image.bytes[(trim.y0 * rowBytes)..<(trim.y1 * rowBytes)])
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: sliceData as CFData),
            let cropped = CGImage(
                width: image.width, height: stripH, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: rowBytes, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
            let small = decode(cropped, width: 120, height: 180, quality: .medium)
        else { return [] }

        let w = 120
        let h = 180
        var labs = [SpineContrast.Lab](
            repeating: SpineContrast.Lab(l: 0, a: 0, b: 0), count: w * h)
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

        // 1-row interior jump to localize each seam precisely to the transition center.
        var step1 = [Double](repeating: 0, count: h - 1)
        for r in 0..<(h - 1) {
            var sumDist = 0.0
            let rowA = r * w
            let rowB = (r + 1) * w
            for x in 6..<(w - 6) {
                sumDist += labs[rowB + x].distance(to: labs[rowA + x])
            }
            step1[r] = sumDist / Double(innerCount)
        }

        // Outer left and right margin jumps (full-bleed requirement), stepping past any trimmed
        // left scan border so a white scanner margin doesn't hide a genuine full-bleed band.
        let leftStart = max(1, min(w - 12, Int((trim.leftTrimFraction * Double(w)).rounded())))
        let leftRange = leftStart..<min(w - 6, leftStart + 5)
        let rightRange = (w - 6)..<(w - 1)
        let edgeLen = h - 4
        var leftEdgeJ = [Double](repeating: 0, count: edgeLen)
        var rightEdgeJ = [Double](repeating: 0, count: edgeLen)
        for y in 0..<edgeLen {
            let lA = meanLab(labs, width: w, y: y, xRange: leftRange)
            let lB = meanLab(labs, width: w, y: y + 4, xRange: leftRange)
            leftEdgeJ[y] = lB.distance(to: lA)
            let rA = meanLab(labs, width: w, y: y, xRange: rightRange)
            let rB = meanLab(labs, width: w, y: y + 4, xRange: rightRange)
            rightEdgeJ[y] = rB.distance(to: rA)
        }

        // Group adjacent qualifying rows into transition clusters, then localize each cluster to
        // its exact transition center before filtering to 0.08...0.92 with >= 0.09 spacing.
        var clusters: [[(y: Int, frac: Double)]] = []
        for y in 10..<(h - 12) {
            let idx = min(y, edgeLen - 1)
            guard frac[y] >= 0.80 && leftEdgeJ[idx] > 0.14 && rightEdgeJ[idx] > 0.14 else {
                continue
            }
            if let lastY = clusters.last?.last?.y, y - lastY <= 6 {
                clusters[clusters.count - 1].append((y, frac[y]))
            } else {
                clusters.append([(y, frac[y])])
            }
        }

        var localized: [(pos: Double, strength: Double)] = []
        for cluster in clusters {
            guard let maxFrac = cluster.map(\.frac).max() else { continue }
            let plateau = cluster.filter { $0.frac >= maxFrac - 1e-6 }
            guard let firstY = plateau.first?.y, let lastY = plateau.last?.y else { continue }
            let searchEnd = min(h - 2, lastY + 2)
            let searchRange = firstY...searchEnd
            let maxStep1 = searchRange.map { step1[$0] }.max() ?? 0
            let seamRow: Double
            if maxStep1 > 0.04 {
                let peaks = searchRange.filter { step1[$0] >= maxStep1 * 0.95 }
                seamRow = Double(peaks.reduce(0, +)) / Double(peaks.count) + 1.0
            } else {
                seamRow = 0.5 * Double(firstY + lastY) + 1.5
            }
            let pos = seamRow / Double(h)
            guard (0.08...0.92).contains(pos) else { continue }
            if let last = localized.last, pos - last.pos <= 0.09 {
                if maxFrac > last.strength {
                    localized[localized.count - 1] = (pos, maxFrac)
                }
            } else {
                localized.append((pos, maxFrac))
            }
        }

        let rounded = localized.prefix(3).map { ($0.pos * 1000.0).rounded() / 1000.0 }
            .filter { (0.08...0.92).contains($0) }
        guard zip(rounded, rounded.dropFirst()).allSatisfy(<) else { return [] }
        return rounded
    }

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
        var leftMeans = [SpineContrast.Lab]()
        var leftStds = [Double]()
        leftMeans.reserveCapacity(probeW)
        leftStds.reserveCapacity(probeW)
        for x in 0..<probeW {
            var stats = LabStats()
            for y in leftY0..<leftY1 {
                stats.add(image.lab(x: x, y: y))
            }
            leftMeans.append(stats.mean)
            leftStds.append(stats.std)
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

        func rowProfile(reversed: Bool) -> (means: [SpineContrast.Lab], stds: [Double]) {
            var means = [SpineContrast.Lab]()
            var stds = [Double]()
            means.reserveCapacity(probeH)
            stds.reserveCapacity(probeH)
            for i in 0..<probeH {
                let y = reversed ? (h - 1 - i) : i
                var stats = LabStats()
                for x in midX0..<midX1 {
                    stats.add(image.lab(x: x, y: y))
                }
                means.append(stats.mean)
                stds.append(stats.std)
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
        means: [SpineContrast.Lab], stds: [Double], maxScan: Int, minScan: Int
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

    /// Samples the softly muted median color along the cover's trimmed top head edge so top scan
    /// borders never tint `headBoard`.
    private static func sampleHeadBoard(in image: PixelBuffer, trim: ScanTrim) -> ColorValue {
        let w = image.width
        let h = image.height
        let y0 = trim.y0
        let y1 = min(h, max(y0 + 1, trim.y0 + max(1, Int(Double(h) * 0.06))))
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
        var totalStats = LabStats()
        var rowStds = [Double]()
        rowStds.reserveCapacity(stripH)

        for y in trim.y0..<trim.y1 {
            var rowStats = LabStats()
            for x in trim.x0..<trim.x1 {
                rowStats.add(image.lab(x: x, y: y))
            }
            totalStats.merge(rowStats)
            rowStds.append(rowStats.std)
        }
        return (totalStats.std, percentile(rowStds, 0.85))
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

        func stripMean(y: Int, xRange: Range<Int>) -> SpineContrast.Lab {
            var stats = LabStats()
            for x in xRange {
                stats.add(image.lab(x: x, y: y))
            }
            return stats.mean
        }

        let rowCount = y1 - y0
        var oLs: [SpineContrast.Lab] = []
        oLs.reserveCapacity(rowCount)
        var frameOL: [SpineContrast.Lab] = []
        var frameOR: [SpineContrast.Lab] = []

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

    private static func softMute(_ rgb: RGB, maxChroma: Double) -> RGB {
        var lab = rgb.lab
        let chroma = lab.chroma
        let limit = max(0.0, maxChroma - max(0.0, lab.l - 0.72) * 0.28)
        guard chroma > limit else { return rgb }
        let scale = limit / max(chroma, 1e-6)
        lab.a *= scale
        lab.b *= scale
        return RGB(lab: lab)
    }

    private static func clothMute(_ rgb: RGB) -> RGB {
        SpineContrast.clothMuted(rgb.lab).map(RGB.init(lab:)) ?? rgb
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

    private static func meanLab(
        _ labs: [SpineContrast.Lab], width: Int, y: Int, xRange: Range<Int>
    ) -> SpineContrast.Lab {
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
        return SpineContrast.Lab(l: sL / count, a: sA / count, b: sB / count)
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
        if let accent, SpineContrast.lab(accent).distance(to: SpineContrast.lab(cloth)) >= 0.08 {
            return SpineSurfaceBuilder.softMute(accent, maxChroma: 0.15)
        }
        return cloth
    }
}

// MARK: - Lightweight Surface Slice Renderer

/// Builds tiny raw-grid `CGImage` slices from a `SpineSurface` so SwiftUI upscales them directly
/// on the GPU with `.high` interpolation and zero large CPU buffers or caches.
///
/// For `extendedEdge`, `slices(for:)` produces a single full-grid `CGImage` (`0...1`, ~408 bytes
/// for a 34×3 grid). For `bandedEdge`, it produces one independent `CGImage` per seam-bounded band
/// (`start...end`) so each band interpolates smoothly inside its own slice while seam boundaries
/// stay razor-sharp with zero cross-band bleed.
enum SpineSurfaceRenderer {
    struct BandSlice: Sendable {
        let image: CGImage
        let start: Double
        let end: Double
    }

    static func slices(for surface: SpineSurface) -> [BandSlice]? {
        guard let grid = surface.grid, let columns = surface.columns,
            columns >= 1, !grid.isEmpty, grid.count.isMultiple(of: columns)
        else { return nil }

        let cells = grid.compactMap(ColorValue.init(hex:))
        guard cells.count == grid.count else { return nil }
        let rows = cells.count / columns
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        if surface.style == "bandedEdge", let seams = surface.seams, !seams.isEmpty {
            let edges = [0.0] + seams + [1.0]
            var result: [BandSlice] = []
            result.reserveCapacity(edges.count - 1)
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
                    let image = makeGridImage(
                        cells: cells, rows: rows, totalColumns: columns, selectedColumns: bandCols,
                        space: space)
                else { return nil }
                result.append(BandSlice(image: image, start: start, end: end))
            }
            return result.isEmpty ? nil : result
        }

        guard
            let image = makeGridImage(
                cells: cells, rows: rows, totalColumns: columns,
                selectedColumns: Array(0..<columns), space: space)
        else { return nil }
        return [BandSlice(image: image, start: 0, end: 1)]
    }

    static func makeGridImage(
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
