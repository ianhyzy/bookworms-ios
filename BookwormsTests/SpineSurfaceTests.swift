import CoreGraphics
import SwiftUI
import XCTest

@testable import Bookworms

final class SpineSurfaceTests: XCTestCase {

    // MARK: - Synthetic Cover Helpers

    private func makeImage(
        width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = pixel(x, y)
                let offset = (y * width + x) * 4
                bytes[offset] = r
                bytes[offset + 1] = g
                bytes[offset + 2] = b
                bytes[offset + 3] = 255
            }
        }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
    }

    private func pixel(in image: CGImage, x: Int, y: Int) throws -> ColorValue {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        XCTAssertTrue(ok)
        let offset = (y * image.width + x) * 4
        return ColorValue(
            red: Int(bytes[offset]), green: Int(bytes[offset + 1]), blue: Int(bytes[offset + 2]))
    }

    // MARK: - A1.1 Vibrant Contrast & Chroma

    func testVibrantContrastPolarityFlipProtectsRichCloths() throws {
        // Dark ink on cherry red (#EE3642): pure black fails on cherry red (WCAG < 3.5),
        // while near-white passes without washing the red into pastel pink.
        let cherryRed = try XCTUnwrap(ColorValue(hex: "#EE3642"))
        let darkInk = try XCTUnwrap(ColorValue(hex: "#1A1412"))
        let cherryResolved = SpineContrast.resolve(foreground: darkInk, background: cherryRed)
        XCTAssertEqual(cherryResolved.background, cherryRed)
        XCTAssertEqual(cherryResolved.foreground.hex, "#FCFAF6")
        XCTAssertGreaterThanOrEqual(
            abs(
                SpineContrast.apca(
                    text: cherryResolved.foreground, background: cherryResolved.background)),
            60)
        XCTAssertGreaterThanOrEqual(
            cherryResolved.foreground.contrast(with: cherryResolved.background), 3.5)

        // Dark ink on vibrant sky blue (#0085DE): flips cleanly to light ink and keeps the blue rich.
        let skyBlue = try XCTUnwrap(ColorValue(hex: "#0085DE"))
        let skyResolved = SpineContrast.resolve(foreground: darkInk, background: skyBlue)
        XCTAssertEqual(skyResolved.foreground.hex, "#FCFAF6")
        let skyLab = SpineContrast.lab(skyResolved.background)
        XCTAssertGreaterThan(hypot(skyLab.a, skyLab.b), 0.12)
        XCTAssertGreaterThanOrEqual(
            abs(
                SpineContrast.apca(text: skyResolved.foreground, background: skyResolved.background)
            ),
            60)
        XCTAssertGreaterThanOrEqual(
            skyResolved.foreground.contrast(with: skyResolved.background), 3.5)
    }

    func testVibrantContrastGentleSteppingPreservesChroma() throws {
        // White ink on bright orange (#F5841A) needs gentle cloth darkening while preserving hue/chroma.
        let orange = try XCTUnwrap(ColorValue(hex: "#F5841A"))
        let white = try XCTUnwrap(ColorValue(hex: "#FFFFFF"))
        let resolved = SpineContrast.resolve(foreground: white, background: orange)
        XCTAssertEqual(resolved.foreground.hex, "#FCFAF6")
        let beforeLab = SpineContrast.lab(orange)
        let afterLab = SpineContrast.lab(resolved.background)
        XCTAssertLessThan(afterLab.l, beforeLab.l)
        // Keeps strong saturation instead of washing out to muddy gray.
        XCTAssertGreaterThan(hypot(afterLab.a, afterLab.b), 0.14)
        XCTAssertGreaterThanOrEqual(
            abs(SpineContrast.apca(text: resolved.foreground, background: resolved.background)), 60)
        XCTAssertGreaterThanOrEqual(resolved.foreground.contrast(with: resolved.background), 3.5)
    }

    func testMutedChromaCeilingPreservesTrueCoverHues() throws {
        let richRed = try XCTUnwrap(ColorValue(hex: "#C82828"))
        let mutedRed = BookAnalyzer.muted(richRed)
        let redLab = SpineContrast.lab(mutedRed)
        XCTAssertLessThanOrEqual(hypot(redLab.a, redLab.b), 0.196)
        XCTAssertGreaterThan(hypot(redLab.a, redLab.b), 0.16)

        // Very light neon tapers down above L = 0.78.
        let lightNeon = try XCTUnwrap(ColorValue(hex: "#80FF00"))
        let mutedNeon = BookAnalyzer.muted(lightNeon)
        let neonLab = SpineContrast.lab(mutedNeon)
        let expectedLimit = 0.195 - max(0, neonLab.l - 0.78) * 0.30
        XCTAssertLessThanOrEqual(hypot(neonLab.a, neonLab.b), expectedLimit + 0.005)
    }

    // MARK: - A1.2 Cross-Genre Mood-Display Font Pool

    func testExpressiveMoodsAdmitSameStrokeDisplayAndNonGimmickThemedFamilies() throws {
        let tags = try XCTUnwrap(SpineFontTags.shared)
        let plainSerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Calm"]))
        let fancySerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Fancy"]))

        // Expressive mood expands even a subclass-shortlisted serif pool while keeping serif/slab stroke.
        XCTAssertGreaterThan(fancySerif.count, plainSerif.count)

        let innovativeSerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Innovative"]))
        let addedSerif = Set(innovativeSerif).subtracting(plainSerif)
        XCTAssertTrue(
            addedSerif.contains { tags.identity(of: $0) == .display },
            "Should admit same-stroke serif .display families (e.g. Agu Display)")

        // Serif stays serif, sans stays sans.
        let serifGroups = Set(fancySerif.compactMap(tags.group(of:)))
        XCTAssertEqual(serifGroups.subtracting([.serif, .slab]), [])

        let plainSans = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: [], moods: ["Calm"]))
        let futuristicSans = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: [], moods: ["Futuristic"]))
        let addedSans = Set(futuristicSans).subtracting(plainSans)
        XCTAssertTrue(
            addedSans.contains { tags.identity(of: $0) == .display },
            "Should admit same-stroke sans .display families (e.g. Bruno Ace)")
        XCTAssertTrue(
            addedSans.contains {
                if case .themed = tags.identity(of: $0) { return true }
                return false
            }, "Should admit same-stroke non-gimmick .themed families (e.g. Anta / Audiowide)")
        let sansGroups = Set(futuristicSans.compactMap(tags.group(of:)))
        XCTAssertEqual(sansGroups, [.sans])

        // Gimmick themes & name words stay out unless explicitly named in reading.themes.
        let gimmickThemes: Set<String> = [
            "Pixel", "Stencil", "Woodtype", "Inline", "Outline", "Shaded",
            "Distressed", "Graffiti", "Horror", "Blackletter", "Brush", "Wacky",
            "Notdef", "Lombardic",
        ]
        let gimmickWords = [
            "Stencil", "Pixel", "Tint", "Bubbles", "Burned", "Moonrocks", "Doodle", "Puddles",
            "Inline", "Outline",
        ]
        for pool in [fancySerif, futuristicSans] {
            for family in pool {
                if case .themed(let theme)? = tags.identity(of: family) {
                    XCTAssertFalse(
                        gimmickThemes.contains(theme),
                        "\(family) leaked gimmick theme \(theme)")
                }
                XCTAssertFalse(
                    gimmickWords.contains { family.contains($0) },
                    "\(family) leaked gimmick name word")
                XCTAssertTrue(BookAnalyzer.allowsFamily(family))
                XCTAssertNotEqual(tags.identity(of: family), .blackletter)
                XCTAssertNotEqual(tags.identity(of: family), .script)
                XCTAssertNotEqual(tags.identity(of: family), .monospace)
            }
        }

        // Dedicated categories stay unchanged by expressive moods.
        let gothicPlain = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(making: "typeset font", category: "blackletter"))
        let gothicFancy = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "blackletter", moods: ["Fancy"]))
        XCTAssertEqual(gothicPlain, gothicFancy)

        // Explicit theme disables expressive expansion.
        let explicitTheme = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: ["Techno"],
                moods: ["Futuristic"]))
        let explicitThemePlain = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: ["Techno"]))
        XCTAssertEqual(explicitTheme, explicitThemePlain)
    }

    func testExpressiveMoodPenaltiesUseBlended16xFormula() throws {
        let tags = try XCTUnwrap(SpineFontTags.shared)
        let reading = BookAnalyzer.CoverReading(
            making: "typeset font", category: "sans serif", themes: [],
            moods: ["Futuristic", "Calm"])
        let pool = BookAnalyzer.families(for: reading)
        let penalties = BookAnalyzer.moodPenalties(pool, for: reading, tags: tags)
        for family in pool.prefix(20) {
            let fut = Double(tags.score(family, "Expressive/Futuristic"))
            let calm = Double(tags.score(family, "Expressive/Calm"))
            let meanAll = (fut + calm) / 2.0
            let expected = (1.0 - (0.45 * meanAll + 0.55 * fut) / 100.0) * 1.6
            XCTAssertEqual(try XCTUnwrap(penalties[family]), expected, accuracy: 1e-6)
        }

        // Plain non-expressive moods keep the original 1 - mean / 100 formula.
        let calmReading = BookAnalyzer.CoverReading(
            making: "typeset font", category: "sans serif", themes: [], moods: ["Calm", "Sincere"])
        let calmPool = BookAnalyzer.families(for: calmReading)
        let calmPenalties = BookAnalyzer.moodPenalties(calmPool, for: calmReading, tags: tags)
        for family in calmPool.prefix(10) {
            let mean =
                Double(
                    tags.score(family, "Expressive/Calm")
                        + tags.score(family, "Expressive/Sincere")) / 2.0
            XCTAssertEqual(try XCTUnwrap(calmPenalties[family]), 1.0 - mean / 100.0, accuracy: 1e-6)
        }
    }

    // MARK: - A1.3 SpineSurfaceBuilder Classifier & Validation

    func testFlatCoverProducesSolidRuledAndPreservesChromaticInk() throws {
        let cover = try makeImage(width: 160, height: 240) { _, _ in (244, 239, 228) }
        let cloth = try XCTUnwrap(ColorValue(hex: "#F4EFE4"))
        let crimson = try XCTUnwrap(ColorValue(hex: "#9E1B1B"))

        let result = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: crimson))
        XCTAssertEqual(result.surface.style, "solidRuled")
        XCTAssertNil(result.surface.grid)
        XCTAssertNil(result.surface.columns)
        XCTAssertNil(result.surface.seams)
        XCTAssertNotNil(result.surface.headBoard)
        // Crimson ink stays chromatic (red dominant over green/blue) instead of collapsing to black.
        XCTAssertGreaterThan(result.foreground.red - result.foreground.green, 50)
        XCTAssertTrue(
            result.surface.isValid(foreground: result.foreground, background: result.background))
    }

    func testPictureInPictureInsetFrameProducesSolidRuled() throws {
        // Pale uniform outer frame on left (0..5%) and right (95..100%), dark artwork inset inside.
        let cover = try makeImage(width: 200, height: 300) { x, y in
            let inOuterX = x < 10 || x >= 190
            let inOuterY = y < 12 || y >= 288
            if inOuterX || inOuterY {
                return (242, 238, 230)
            }
            // Richly varied artwork inside the inset frame.
            return (UInt8(20 + (x * 3) % 40), UInt8(30 + (y * 2) % 50), UInt8(70 + (x + y) % 60))
        }
        XCTAssertTrue(SpineSurfaceBuilder.hasPictureInPictureBorder(in: cover))

        let cloth = try XCTUnwrap(ColorValue(hex: "#F2EEE6"))
        let ink = try XCTUnwrap(ColorValue(hex: "#1C1A18"))
        let result = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: ink))
        XCTAssertEqual(result.surface.style, "solidRuled")
        XCTAssertNil(result.surface.grid)
        XCTAssertNotNil(result.surface.headBoard)
        XCTAssertTrue(
            result.surface.isValid(foreground: result.foreground, background: result.background))
    }

    func testExtremeEdgeTextOrFrameProducesSolidRuled() throws {
        // Alternating stark black/white vertical stripes along the left edge strip (high totalStd & horizStd85).
        let cover = try makeImage(width: 200, height: 300) { x, y in
            if x < 30 {
                return ((x / 3 + y / 20) % 2 == 0) ? (250, 250, 250) : (10, 10, 10)
            }
            return (40, 50, 80)
        }
        let cloth = try XCTUnwrap(ColorValue(hex: "#283250"))
        let ink = try XCTUnwrap(ColorValue(hex: "#F6F4EE"))
        let result = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: ink))
        XCTAssertEqual(result.surface.style, "solidRuled")
        XCTAssertTrue(
            result.surface.isValid(foreground: result.foreground, background: result.background))
    }

    func testScanMarginTrimSkipsWhiteBorderAndDarkCrease() throws {
        // 10px white scan border on left (x 0..<10), 2px dark page crease (x 10..<12),
        // then deep blue cover art (x >= 12); plus 8px white scan border on top/bottom.
        let cover = try makeImage(width: 200, height: 300) { x, y in
            if x < 10 || y < 8 || y >= 292 {
                return (250, 250, 250)
            }
            if x < 12 {
                return (18, 18, 18)
            }
            return (26, 54, 118)
        }
        let trim = try XCTUnwrap(SpineSurfaceBuilder.detectScanTrim(in: cover))
        XCTAssertGreaterThanOrEqual(
            trim.x0, 12, "Trim should step past the 10px border + 2px crease")
        XCTAssertGreaterThan(trim.leftTrimFraction, 0)
        XCTAssertGreaterThanOrEqual(trim.y0, 8)
        XCTAssertLessThanOrEqual(trim.y1, 292)
    }

    func testFullBleedHorizontalBandsProduceBandedEdgeWithTitleLeadAndAuthorInk() throws {
        // Full-bleed 3-band cover (like Richard Yates):
        //   0%..19%: light cream top cap
        //   19%..78%: deep navy main band
        //   78%..100%: warm-gray light tail band (luminance >= 0.27 -> dark author ink)
        let cover = try makeImage(width: 200, height: 300) { _, y in
            let frac = Double(y) / 300.0
            if frac < 0.19 {
                return (236, 228, 214)
            } else if frac < 0.78 {
                return (24, 42, 74)
            } else {
                return (165, 160, 152)
            }
        }
        let seams = SpineSurfaceBuilder.detectHorizontalBands(in: cover)
        XCTAssertEqual(seams.count, 2)
        XCTAssertEqual(seams[0], 0.19, accuracy: 0.03)
        XCTAssertEqual(seams[1], 0.78, accuracy: 0.03)

        let cloth = try XCTUnwrap(ColorValue(hex: "#182A4A"))
        let goldInk = try XCTUnwrap(ColorValue(hex: "#E8C35A"))
        let result = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: goldInk))

        XCTAssertEqual(result.surface.style, "bandedEdge")
        XCTAssertEqual(result.surface.columns, 34)
        XCTAssertEqual(result.surface.grid?.count, 102)
        let lead = try XCTUnwrap(result.surface.titleLead)
        XCTAssertTrue((0.10...0.28).contains(lead))
        XCTAssertEqual(
            lead, min(0.28, ((seams[0] + 0.032) * 1000).rounded() / 1000), accuracy: 0.001)
        // Main navy band takes light ink; warm-gray tail band gets independent dark authorInk.
        XCTAssertGreaterThan(result.foreground.relativeLuminance, 0.35)
        let authorInkHex = try XCTUnwrap(result.surface.authorInk)
        let authorInk = try XCTUnwrap(ColorValue(hex: authorInkHex))
        XCTAssertLessThan(authorInk.relativeLuminance, 0.1)
        XCTAssertNotNil(result.surface.headBoard)
        XCTAssertTrue(
            result.surface.isValid(foreground: result.foreground, background: result.background))
    }

    func testIllustratedGradientCoverProducesExtendedEdgeAndValidDesign() throws {
        // Smooth vertical & horizontal illustrated gradient (no sharp band seams, std >= 0.08):
        // deep twilight navy at head -> warm golden glow in middle -> dark forest at tail.
        let cover = try makeImage(width: 200, height: 300) { x, y in
            let fy = Double(y) / 299.0
            let fx = Double(x) / 199.0
            let glow = sin(fy * .pi)
            let r = UInt8(max(0, min(255, 16 + 215 * glow + 18 * fx)))
            let g = UInt8(max(0, min(255, 24 + 165 * glow + 12 * (1 - fx))))
            let b = UInt8(max(0, min(255, 68 * (1 - fy) + 45 * glow + 20)))
            return (r, g, b)
        }
        let palette = try CoverPalette.sample(cover)
        let choice = BookAnalyzer.DesignChoice(
            background: palette[0], ink: try XCTUnwrap(ColorValue(hex: "#F4DC62")),
            accent: palette.last ?? palette[0], weight: 600)
        let book = CloudBook(
            id: 42, title: "The Starless Sea", author: "Erin Morgenstern", coverURL: nil,
            detailCoverURL: nil)
        let hash = String(repeating: "a", count: 64)
        let design = try BookAnalyzer.design(
            choice: choice, style: .bookSerif, font: nil, uppercase: false, palette: palette,
            book: book, accountID: "acct", workItemHash: hash, coverHash: hash, coverImage: cover)

        let surface = try XCTUnwrap(design.surface)
        XCTAssertEqual(surface.style, "extendedEdge")
        XCTAssertEqual(surface.columns, 34)
        XCTAssertEqual(surface.grid?.count, 102)
        XCTAssertNil(surface.seams)
        XCTAssertNotNil(surface.headBoard)
        XCTAssertNoThrow(try design.validate())

        // Accent hex is preserved from the resolved design palette.
        let (_, resolvedBg) = SpineContrast.resolve(
            foreground: choice.ink, background: choice.background)
        let expectedAccent = CoverPalette.readableAccent(
            for: resolvedBg, proposed: choice.accent, palette: palette)
        XCTAssertEqual(design.accentHex, expectedAccent.hex)
    }

    // MARK: - Draw-Time Helpers & Surface Renderer

    func testDrawTimeSolidRuleColorAndHeadbandColor() throws {
        let darkCloth = try XCTUnwrap(ColorValue(hex: "#1C2A44"))
        let lightInk = try XCTUnwrap(ColorValue(hex: "#F6F4EE"))
        let brightGold = try XCTUnwrap(ColorValue(hex: "#E5B94E"))
        let dimNavy = try XCTUnwrap(ColorValue(hex: "#20304C"))

        // Accent with contrast >= 2.2 wins; otherwise falls back to ink.
        XCTAssertEqual(
            SpineSurface.solidRuleColor(cloth: darkCloth, ink: lightInk, accent: brightGold),
            brightGold)
        XCTAssertEqual(
            SpineSurface.solidRuleColor(cloth: darkCloth, ink: lightInk, accent: dimNavy),
            lightInk)
        XCTAssertEqual(
            SpineSurface.solidRuleColor(cloth: darkCloth, ink: lightInk, accent: nil),
            lightInk)

        // Headband: distant vivid accent is softly muted to <= 0.15 chroma; near-cloth accent falls back to cloth.
        let vividRed = try XCTUnwrap(ColorValue(hex: "#FF1020"))
        let band = SpineSurface.headbandColor(accent: vividRed, cloth: darkCloth)
        XCTAssertNotEqual(band, darkCloth)
        let bandLab = SpineContrast.lab(band)
        XCTAssertLessThanOrEqual(hypot(bandLab.a, bandLab.b), 0.155)
        XCTAssertEqual(
            SpineSurface.headbandColor(accent: dimNavy, cloth: darkCloth), darkCloth)
        XCTAssertEqual(SpineSurface.headbandColor(accent: nil, cloth: darkCloth), darkCloth)
    }

    func testSurfaceRendererKeepsBandedEdgeSeamsRazorSharpAndOriented() throws {
        // 10 columns × 3 rows: cols 0..<3 pure cream (#F0EAE0), cols 3..<10 pure navy (#122038).
        // Seam at 0.30 -> on width 200, seam sits at x = 60.
        var grid: [String] = []
        for row in 0..<3 {
            for col in 0..<10 {
                if col < 3 {
                    grid.append(row == 0 ? "#F2ECE2" : "#DCD4C6")
                } else {
                    grid.append(row == 0 ? "#182C4E" : "#0D182C")
                }
            }
        }
        let surface = SpineSurface(
            style: "bandedEdge", grid: grid, columns: 10, seams: [0.30],
            authorInk: nil, titleLead: nil, headBoard: "#F2ECE2")
        let rendered = try XCTUnwrap(
            SpineSurfaceRenderer.image(for: surface, size: CGSize(width: 200, height: 60)))
        XCTAssertEqual(rendered.width, 200)
        XCTAssertEqual(rendered.height, 60)

        // Seam crispness: x = 58 stays bright cream, x = 62 stays deep navy (no cross-seam bleed).
        let leftOfSeam = try pixel(in: rendered, x: 58, y: 10)
        let rightOfSeam = try pixel(in: rendered, x: 62, y: 10)
        XCTAssertGreaterThan(leftOfSeam.red, 200)
        XCTAssertLessThan(rightOfSeam.red, 40)

        // Orientation check: row 0 (#182C4E) is at top (y = 2), row 2 (#0D182C) is at bottom (y = 57).
        let topRight = try pixel(in: rendered, x: 140, y: 2)
        let bottomRight = try pixel(in: rendered, x: 140, y: 57)
        XCTAssertGreaterThan(topRight.blue, bottomRight.blue + 15)

        // solidRuled produces no image.
        let solid = SpineSurface(style: "solidRuled", headBoard: "#182C4E")
        XCTAssertNil(SpineSurfaceRenderer.image(for: solid, size: CGSize(width: 200, height: 60)))
    }

    @MainActor func testTitleLeadAndGapWidthInSpineLetteringAndLook() throws {
        let book = CloudBook(
            id: 7, title: "Richard Yates", author: "Tao Lin", coverURL: nil, detailCoverURL: nil)
        let surface = SpineSurface(style: "solidRuled", titleLead: 0.22, headBoard: "#E8E0D4")
        let design = SpineDesignV1(
            version: 1, accountID: "a", bookID: 7,
            workItemHash: String(repeating: "a", count: 64),
            coverHash: String(repeating: "b", count: 64),
            generatorVersion: CloudContract.generatorVersion, generatedAt: Date(),
            backgroundHex: "#182A4A", foregroundHex: "#F6F4EE", accentHex: "#E5B94E",
            typeface: "serif", weight: 600, uppercase: false, surface: surface)
        let look = SpineLook(book: book, design: design, face: nil)
        XCTAssertEqual(look.surface, surface)

        let baseInset = SpineLettering.inset(length: 400, thickness: 40)
        let leadInset = SpineLettering.leadingInset(length: 400, thickness: 40, titleLead: 0.22)
        XCTAssertGreaterThan(leadInset, baseInset)
        XCTAssertEqual(leadInset, 88, accuracy: 0.01)

        let plain = SpineLettering.measure(
            title: "Richard Yates", author: "Tao Lin", length: 400, thickness: 40,
            font: look.coreTextFont(size:))
        let shifted = SpineLettering.measure(
            title: "Richard Yates", author: "Tao Lin", length: 400, thickness: 40,
            titleLead: 0.22, font: look.coreTextFont(size:))
        XCTAssertGreaterThan(plain.gapWidth, 16)
        XCTAssertLessThanOrEqual(shifted.gapWidth, plain.gapWidth)

        // Smoke-render 2D SpineView with solidRuled surface.
        let image = BookFactory.render(
            SpineView(book: book, look: look).frame(width: 400, height: 40), scale: 1)
        XCTAssertNotNil(image)
    }
}
