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

    private func rgbaBytes(of image: CGImage) throws -> [UInt8] {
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
        return bytes
    }

    // MARK: - A1.1 Vibrant Contrast & Chroma

    func testVibrantContrastPolarityFlipProtectsRichCloths() throws {
        // Dark ink on cherry red (#EE3642): near-black fails on cherry red (WCAG < 3.5),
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
        XCTAssertGreaterThan(SpineContrast.lab(skyResolved.background).chroma, 0.12)
        XCTAssertGreaterThanOrEqual(
            abs(
                SpineContrast.apca(text: skyResolved.foreground, background: skyResolved.background)
            ),
            60)
        XCTAssertGreaterThanOrEqual(
            skyResolved.foreground.contrast(with: skyResolved.background), 3.5)

        // Dark ink on rich amber (#D97A10) where neither near-black nor near-white passes unchanged:
        // flips straight to light ink and darkens the cloth gently while keeping full saturation.
        let amber = try XCTUnwrap(ColorValue(hex: "#D97A10"))
        let amberResolved = SpineContrast.resolve(foreground: darkInk, background: amber)
        XCTAssertEqual(amberResolved.foreground.hex, "#FCFAF6")
        XCTAssertLessThan(
            SpineContrast.lab(amberResolved.background).l, SpineContrast.lab(amber).l)
        XCTAssertGreaterThan(SpineContrast.lab(amberResolved.background).chroma, 0.13)
        XCTAssertGreaterThanOrEqual(
            abs(
                SpineContrast.apca(
                    text: amberResolved.foreground, background: amberResolved.background)),
            60)
        XCTAssertGreaterThanOrEqual(
            amberResolved.foreground.contrast(with: amberResolved.background), 3.5)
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
        XCTAssertGreaterThan(afterLab.chroma, 0.14)
        XCTAssertGreaterThanOrEqual(
            abs(SpineContrast.apca(text: resolved.foreground, background: resolved.background)), 60)
        XCTAssertGreaterThanOrEqual(resolved.foreground.contrast(with: resolved.background), 3.5)
    }

    func testMutedChromaCeilingPreservesTrueCoverHues() throws {
        let richRed = try XCTUnwrap(ColorValue(hex: "#C82828"))
        let mutedRed = BookAnalyzer.muted(richRed)
        let redChroma = SpineContrast.lab(mutedRed).chroma
        XCTAssertLessThanOrEqual(redChroma, 0.196)
        XCTAssertGreaterThan(redChroma, 0.16)

        // Very light neon tapers down above L = 0.78.
        let lightNeon = try XCTUnwrap(ColorValue(hex: "#80FF00"))
        let mutedNeon = BookAnalyzer.muted(lightNeon)
        let neonLab = SpineContrast.lab(mutedNeon)
        let expectedLimit = 0.195 - max(0, neonLab.l - 0.78) * 0.30
        XCTAssertLessThanOrEqual(neonLab.chroma, expectedLimit + 0.005)
    }

    // MARK: - A1.2 Cross-Genre Mood-Display Font Pool

    func testExpressiveMoodsAdmitSameStrokeDisplayAndKeepSubclassAndGimmickGuards() throws {
        let tags = try XCTUnwrap(SpineFontTags.shared)
        let plainSerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Calm"]))
        let fancySerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Fancy"]))
        let artisticSerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Artistic"]))
        let innovativeSerif = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "serif", subclass: "Serif / Old Style Garalde",
                themes: [], moods: ["Innovative"]))

        // Expressive mood expands a subclass-shortlisted serif pool ONLY with .display / non-gimmick
        // .themed faces, never re-admitting non-Garalde plain serif faces.
        XCTAssertGreaterThan(innovativeSerif.count, plainSerif.count)
        XCTAssertGreaterThan(artisticSerif.count, plainSerif.count)
        for pool in [fancySerif, artisticSerif, innovativeSerif] {
            for family in Set(pool).subtracting(plainSerif) {
                switch tags.identity(of: family) {
                case .display?:
                    break
                case .themed(let theme)?:
                    XCTAssertFalse(
                        [
                            "Pixel", "Stencil", "Woodtype", "Inline", "Shaded", "Distressed",
                            "Brush", "Wacky", "Blobby",
                        ]
                        .contains(theme), "\(family) leaked gimmick theme \(theme)")
                default:
                    XCTFail(
                        "Expressive expansion must not undo subclass shortlist by adding \(family)"
                    )
                }
            }
        }
        XCTAssertFalse(
            fancySerif.contains("Bodoni Moda"),
            "Non-Garalde plain serif must not leak back into Garalde shortlist under Fancy")

        let addedSerif = Set(innovativeSerif).subtracting(plainSerif)
        XCTAssertTrue(
            addedSerif.contains { tags.identity(of: $0) == .display },
            "Should admit same-stroke serif .display families (e.g. Agu Display)")
        XCTAssertTrue(
            Set(artisticSerif).subtracting(plainSerif).contains("Metamorphous"),
            "Should admit same-stroke non-gimmick serif .themed families (e.g. Metamorphous)")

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

        // Blobby (e.g. Chicle, Sour Gummy, Chewy, DynaPuff) and other gimmick themes stay excluded
        // on both non-playful expressive moods and playful moods.
        let gimmickThemes: Set<String> = [
            "Pixel", "Stencil", "Woodtype", "Inline", "Shaded", "Distressed", "Brush", "Wacky",
            "Blobby",
        ]
        for mood in ["Fancy", "Artistic", "Futuristic", "Innovative", "Playful"] {
            for category in ["serif", "sans serif", "decorative"] {
                let pool = BookAnalyzer.families(
                    for: BookAnalyzer.CoverReading(
                        making: "typeset font", category: category, themes: [], moods: [mood]))
                for family in pool {
                    if case .themed(let theme)? = tags.identity(of: family) {
                        XCTAssertFalse(
                            gimmickThemes.contains(theme),
                            "\(family) leaked gimmick theme \(theme) under \(category)/\(mood)")
                    }
                    XCTAssertTrue(BookAnalyzer.allowsFamily(family))
                    XCTAssertNotEqual(tags.identity(of: family), .blackletter)
                    XCTAssertNotEqual(tags.identity(of: family), .script)
                    XCTAssertNotEqual(tags.identity(of: family), .monospace)
                }
                XCTAssertFalse(
                    pool.contains("Chicle"), "Blobby face leaked under \(category)/\(mood)")
                XCTAssertFalse(
                    pool.contains("Sour Gummy"), "Blobby face leaked under \(category)/\(mood)")
            }
        }

        // Dedicated categories stay unchanged by expressive moods.
        let gothicPlain = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(making: "typeset font", category: "blackletter"))
        let gothicFancy = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "blackletter", moods: ["Fancy"]))
        XCTAssertEqual(gothicPlain, gothicFancy)

        // Explicit narrowing theme disables expressive expansion; non-narrowing themes do not.
        let explicitTheme = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: ["Techno"],
                moods: ["Futuristic"]))
        let explicitThemePlain = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: ["Techno"]))
        XCTAssertEqual(explicitTheme, explicitThemePlain)

        let nonNarrowingExpressive = BookAnalyzer.families(
            for: BookAnalyzer.CoverReading(
                making: "typeset font", category: "sans serif", themes: ["Distressed"],
                moods: ["Futuristic"]))
        XCTAssertEqual(nonNarrowingExpressive, futuristicSans)
    }

    func testCheckedStrippingFalseInlineActivatesExpressivePoolAndPenalties() throws {
        let tags = try XCTUnwrap(SpineFontTags.shared)
        let atlas = try XCTUnwrap(FontAtlas.shared)
        let oswald = try XCTUnwrap(atlas.fonts.first { $0.family == "Oswald" && $0.weight == 400 })
        let dummyImage = try makeImage(width: 8, height: 8) { _, _ in (0, 0, 0) }
        let thickLettering = TitleLettering.Measurement(
            text: "KESTRAN", crop: dummyImage,
            profile: try XCTUnwrap(oswald.compose("KESTRAN")?.profile()),
            ink: ColorValue(red: 255, green: 255, blue: 255),
            ground: ColorValue(red: 0, green: 0, blue: 0))

        let raw = BookAnalyzer.CoverReading(
            making: "typeset font", category: "sans serif", themes: ["Inline"],
            moods: ["Futuristic", "Calm"])
        let checked = try XCTUnwrap(BookAnalyzer.checked(raw, against: thickLettering))
        XCTAssertTrue(checked.themes.isEmpty, "Thick strokes should strip false Inline theme")

        let pool = BookAnalyzer.families(for: checked)
        let checkedPenalties = BookAnalyzer.moodPenalties(pool, for: checked, tags: tags)
        let rawPenalties = BookAnalyzer.moodPenalties(pool, for: raw, tags: tags)

        // A zero-mood sans family gets a stronger penalty (1.6 vs 1.0) once false Inline is stripped,
        // so genuinely Futuristic display/themed faces rank ahead of generic zero-mood faces.
        let generic = try XCTUnwrap(
            pool.first {
                tags.score($0, "Expressive/Futuristic") == 0
                    && tags.score($0, "Expressive/Calm") == 0
            })
        let expressive = try XCTUnwrap(
            pool.first { tags.score($0, "Expressive/Futuristic") >= 80 })
        let rawGeneric = try XCTUnwrap(rawPenalties[generic])
        let rawExpressive = try XCTUnwrap(rawPenalties[expressive])
        let checkedGeneric = try XCTUnwrap(checkedPenalties[generic])
        let checkedExpressive = try XCTUnwrap(checkedPenalties[expressive])
        XCTAssertEqual(rawGeneric, 1.0, accuracy: 1e-6)
        XCTAssertEqual(checkedGeneric, 1.6, accuracy: 1e-6)
        XCTAssertGreaterThan(checkedGeneric - checkedExpressive, rawGeneric - rawExpressive)

        // Non-narrowing themes like Distressed also keep expressive 1.6x penalties active.
        let distressed = BookAnalyzer.CoverReading(
            making: "typeset font", category: "sans serif", themes: ["Distressed"],
            moods: ["Futuristic", "Calm"])
        let distressedPenalties = BookAnalyzer.moodPenalties(pool, for: distressed, tags: tags)
        XCTAssertEqual(try XCTUnwrap(distressedPenalties[generic]), 1.6, accuracy: 1e-6)
    }

    // MARK: - A1.3 SpineSurfaceBuilder Classifier & Validation

    /// An edge with a cap of another color at each end, like The Fortress of Solitude's, is
    /// patchy; a smooth gradient and an edge whose cap is under a tenth of the spine are not.
    func testPatchyRuleCatchesCapsButNotGradients() throws {
        func grid(_ column: (Int) -> ColorValue) -> [ColorValue] {
            (0..<3).flatMap { _ in (0..<34).map(column) }
        }
        let brick = try XCTUnwrap(ColorValue(hex: "#7A3B2A"))
        let sky = try XCTUnwrap(ColorValue(hex: "#9FCBE0"))
        let sand = try XCTUnwrap(ColorValue(hex: "#D8B070"))
        let capped = grid { $0 < 5 ? brick : $0 >= 29 ? sand : sky }
        XCTAssertTrue(SpineSurfaceBuilder.isPatchy(capped, columns: 34))
        let thinCap = grid { $0 < 3 ? brick : sky }
        XCTAssertFalse(SpineSurfaceBuilder.isPatchy(thinCap, columns: 34))
        let gradient = grid {
            ColorValue(red: 20 + 40 * $0 / 33, green: 40 + 50 * $0 / 33, blue: 90 + 60 * $0 / 33)
        }
        XCTAssertFalse(SpineSurfaceBuilder.isPatchy(gradient, columns: 34))

        // The builder marks only patchy edges.
        let cover = try makeImage(width: 200, height: 300) { _, y in
            let t = Double(y) / 299
            return (UInt8(20 + 120 * t), UInt8(40 + 130 * t), UInt8(90 + 140 * t))
        }
        let ink = try XCTUnwrap(ColorValue(hex: "#F6F4EE"))
        let cloth = try XCTUnwrap(ColorValue(hex: "#28406E"))
        let built = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: ink))
        XCTAssertNotEqual(built.surface.style, "solidRuled")
        XCTAssertNil(built.surface.patchy)
        let cappedCover = try makeImage(width: 200, height: 300) { _, y in
            y < 60 ? (122, 59, 42) : (159, 203, 224)
        }
        let marked = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cappedCover, modelCloth: cloth, modelInk: ink))
        XCTAssertEqual(marked.surface.patchy, true)
    }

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

    func testScanMarginTrimAndHeadBoardSkipWhiteTopBorderAndCrease() throws {
        // 10px white scan border on left (x 0..<10), 2px dark page crease (x 10..<12),
        // 18px (6%) white scan border on top/bottom, and deep cobalt cover art inside.
        let cover = try makeImage(width: 200, height: 300) { x, y in
            if x < 10 || y < 18 || y >= 282 {
                return (250, 250, 250)
            }
            if x < 12 {
                return (18, 18, 18)
            }
            return (26, 54, 138)
        }
        let trim = try XCTUnwrap(SpineSurfaceBuilder.detectScanTrim(in: cover))
        XCTAssertGreaterThanOrEqual(
            trim.x0, 12, "Trim should step past the 10px border + 2px crease")
        XCTAssertGreaterThan(trim.leftTrimFraction, 0)
        XCTAssertGreaterThanOrEqual(trim.y0, 18)
        XCTAssertLessThanOrEqual(trim.y1, 282)

        // headBoard samples past trim.y0 so the 6% white top border never tints it white.
        let cloth = try XCTUnwrap(ColorValue(hex: "#1A368A"))
        let ink = try XCTUnwrap(ColorValue(hex: "#F6F4EE"))
        let built = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: ink))
        let headBoard = try XCTUnwrap(built.surface.headBoard.flatMap(ColorValue.init(hex:)))
        XCTAssertGreaterThan(
            headBoard.blue - headBoard.red, 40,
            "headBoard should reflect the cobalt art rather than the white top scan border")
        XCTAssertLessThan(headBoard.relativeLuminance, 0.25)
    }

    func testFullBleedHorizontalBandsProduceBandedEdgeWithTitleLeadAndAuthorInk() throws {
        // Full-bleed 3-band cover:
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
        XCTAssertEqual(seams[0], 0.19, accuracy: 0.02)
        XCTAssertEqual(seams[1], 0.78, accuracy: 0.02)

        let cloth = try XCTUnwrap(ColorValue(hex: "#182A4A"))
        let goldInk = try XCTUnwrap(ColorValue(hex: "#E8C35A"))
        let result = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: goldInk))

        XCTAssertEqual(result.surface.style, "bandedEdge")
        XCTAssertEqual(result.surface.columns, 34)
        XCTAssertEqual(result.surface.grid?.count, 102)
        let lead = try XCTUnwrap(result.surface.titleLead)
        XCTAssertTrue((0.10...0.28).contains(lead))
        XCTAssertGreaterThan(lead, seams[0])
        // Main navy band takes light ink; warm-gray tail band gets independent dark authorInk.
        XCTAssertGreaterThan(result.foreground.relativeLuminance, 0.35)
        let authorInkHex = try XCTUnwrap(result.surface.authorInk)
        let authorInk = try XCTUnwrap(ColorValue(hex: authorInkHex))
        XCTAssertLessThan(authorInk.relativeLuminance, 0.1)
        XCTAssertNotNil(result.surface.headBoard)
        XCTAssertTrue(
            result.surface.isValid(foreground: result.foreground, background: result.background))
    }

    func testHorizontalBandsAlignAccuratelyWithTopScanBorder() throws {
        // 6% (18px) white top scan border followed by 3 full-bleed bands:
        //   y = 18..<78: warm ochre top cap (clearly distinct from the white scan border)
        //   y = 78..<240: deep navy main band
        //   y = 240..<300: sage gray tail band
        let cover = try makeImage(width: 200, height: 300) { _, y in
            if y < 18 { return (252, 252, 252) }
            if y < 78 { return (186, 128, 44) }
            if y < 240 { return (22, 40, 74) }
            return (168, 162, 152)
        }
        let trim = try XCTUnwrap(SpineSurfaceBuilder.detectScanTrim(in: cover))
        XCTAssertGreaterThanOrEqual(trim.y0, 18)

        let expectedSeam0 = Double(78 - trim.y0) / Double(trim.y1 - trim.y0)
        let expectedSeam1 = Double(240 - trim.y0) / Double(trim.y1 - trim.y0)
        let seams = SpineSurfaceBuilder.detectHorizontalBands(in: cover)
        XCTAssertEqual(seams.count, 2, "Top scan border must not register as a third band seam")
        XCTAssertEqual(seams[0], expectedSeam0, accuracy: 0.015)
        XCTAssertEqual(seams[1], expectedSeam1, accuracy: 0.015)

        let cloth = try XCTUnwrap(ColorValue(hex: "#16284A"))
        let ink = try XCTUnwrap(ColorValue(hex: "#F6F4EE"))
        let built = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: ink))
        XCTAssertEqual(built.surface.style, "bandedEdge")
        // Verify grid cell right before seam 0 stays warm ochre and right after stays deep navy.
        let grid = try XCTUnwrap(built.surface.grid?.compactMap(ColorValue.init(hex:)))
        let cols = try XCTUnwrap(built.surface.columns)
        let seamCol = Int((seams[0] * Double(cols)).rounded(.down))
        XCTAssertGreaterThan(grid[max(0, seamCol - 1)].red, 140)
        XCTAssertLessThan(grid[min(cols - 1, seamCol + 1)].red, 60)
    }

    func testBandedEdgeWithConflictingTitleZonePolarityFallsBackToExtendedEdge() throws {
        // Two-band split right inside the title zone (at 40%, past the 0.25 top-cap threshold):
        // top 40% is bright cream (dark ink), bottom 60% is deep navy (light ink).
        let cover = try makeImage(width: 200, height: 300) { _, y in
            y < 120 ? (242, 236, 224) : (20, 34, 62)
        }
        let seams = SpineSurfaceBuilder.detectHorizontalBands(in: cover)
        XCTAssertEqual(seams.count, 1)
        XCTAssertEqual(seams[0], 0.40, accuracy: 0.02)

        let cloth = try XCTUnwrap(ColorValue(hex: "#14223E"))
        let ink = try XCTUnwrap(ColorValue(hex: "#F6F4EE"))
        let built = try XCTUnwrap(
            SpineSurfaceBuilder.build(from: cover, modelCloth: cloth, modelInk: ink))
        XCTAssertEqual(
            built.surface.style, "extendedEdge",
            "Opposite-polarity split inside title zone must fall back cleanly to extendedEdge")
        XCTAssertTrue(
            built.surface.isValid(foreground: built.foreground, background: built.background))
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
            id: 42, title: "The Glass Harbor", author: "Maren Halvorsen", coverURL: nil,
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

    // MARK: - Draw-Time Helpers, Surface Renderer, & SpineView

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
        XCTAssertLessThanOrEqual(SpineContrast.lab(band).chroma, 0.155)
        XCTAssertEqual(
            SpineSurface.headbandColor(accent: dimNavy, cloth: darkCloth), darkCloth)
        XCTAssertEqual(SpineSurface.headbandColor(accent: nil, cloth: darkCloth), darkCloth)
    }

    @MainActor func testSurfaceRendererSlicesKeepBandedEdgeSeamsRazorSharpAndOriented() throws {
        // 10 columns × 3 rows: cols 0..<3 pure cream, cols 3..<10 pure navy.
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
        let slices = try XCTUnwrap(SpineSurfaceRenderer.slices(for: surface))
        XCTAssertEqual(slices.count, 2)
        XCTAssertEqual(slices[0].image.width, 3)
        XCTAssertEqual(slices[0].image.height, 3)
        XCTAssertEqual(slices[0].start, 0.0)
        XCTAssertEqual(slices[0].end, 0.30)
        XCTAssertEqual(slices[1].image.width, 7)
        XCTAssertEqual(slices[1].image.height, 3)
        XCTAssertEqual(slices[1].start, 0.30)
        XCTAssertEqual(slices[1].end, 1.0)

        // Render via SwiftUI SpineView to verify GPU-style upscaling keeps seams razor-sharp and
        // row 0 at the top.
        let blankBook = CloudBook(id: 9, title: "", author: "", coverURL: nil, detailCoverURL: nil)
        let design = SpineDesignV1(
            version: 1, accountID: "a", bookID: 9,
            workItemHash: String(repeating: "a", count: 64),
            coverHash: String(repeating: "b", count: 64),
            generatorVersion: CloudContract.generatorVersion, generatedAt: Date(),
            backgroundHex: "#182C4E", foregroundHex: "#F6F4EE", accentHex: "#E5B94E",
            typeface: "serif", weight: 600, uppercase: false, surface: surface)
        let look = SpineLook(book: blankBook, design: design, face: nil)
        let rendered = try XCTUnwrap(
            BookFactory.render(
                SpineView(book: blankBook, look: look).frame(width: 200, height: 60), scale: 1))
        XCTAssertEqual(rendered.width, 200)
        XCTAssertEqual(rendered.height, 60)

        // Seam crispness: x = 58 stays bright cream, x = 62 stays deep navy (no cross-seam bleed).
        let leftOfSeam = try pixel(in: rendered, x: 58, y: 12)
        let rightOfSeam = try pixel(in: rendered, x: 62, y: 12)
        XCTAssertGreaterThan(leftOfSeam.red, 200)
        XCTAssertLessThan(rightOfSeam.red, 40)

        // Orientation check: row 0 (#182C4E) is at top (y = 8), row 2 (#0D182C) is at bottom (y = 52).
        let topRight = try pixel(in: rendered, x: 140, y: 8)
        let bottomRight = try pixel(in: rendered, x: 140, y: 52)
        XCTAssertGreaterThan(topRight.blue, bottomRight.blue + 10)

        // extendedEdge returns a single raw-grid slice; solidRuled returns nil.
        let extended = SpineSurface(style: "extendedEdge", grid: grid, columns: 10)
        let extSlices = try XCTUnwrap(SpineSurfaceRenderer.slices(for: extended))
        XCTAssertEqual(extSlices.count, 1)
        XCTAssertEqual(extSlices[0].image.width, 10)
        XCTAssertEqual(extSlices[0].image.height, 3)

        let solid = SpineSurface(style: "solidRuled", headBoard: "#182C4E")
        XCTAssertNil(SpineSurfaceRenderer.slices(for: solid))
    }

    @MainActor func testSpineViewSuppressesSolidRuledOrnamentOnBlankAndAuthorlessSpines() throws {
        let ruledSurface = SpineSurface(style: "solidRuled", headBoard: "#102030")
        let ruledDesign = SpineDesignV1(
            version: 1, accountID: "a", bookID: 11,
            workItemHash: String(repeating: "a", count: 64),
            coverHash: String(repeating: "b", count: 64),
            generatorVersion: CloudContract.generatorVersion, generatedAt: Date(),
            backgroundHex: "#102030", foregroundHex: "#F6F4EE", accentHex: "#FFDD00",
            typeface: "serif", weight: 600, uppercase: false, surface: ruledSurface)
        let flatDesign = SpineDesignV1(
            version: 1, accountID: "a", bookID: 11,
            workItemHash: String(repeating: "a", count: 64),
            coverHash: String(repeating: "b", count: 64),
            generatorVersion: CloudContract.generatorVersion, generatedAt: Date(),
            backgroundHex: "#102030", foregroundHex: "#F6F4EE", accentHex: "#FFDD00",
            typeface: "serif", weight: 600, uppercase: false, surface: nil)

        // Blank miniature YearInBooksCard slab: solidRuled draws identical pixels to flat cloth
        // (no hairline rules and no center dot).
        let blankBook = CloudBook(
            id: 11, title: "", author: "", coverURL: nil, detailCoverURL: nil)
        let ruledBlankLook = SpineLook(book: blankBook, design: ruledDesign, face: nil)
        let flatBlankLook = SpineLook(book: blankBook, design: flatDesign, face: nil)
        let ruledSlab = try XCTUnwrap(
            BookFactory.render(
                SpineView(book: blankBook, look: ruledBlankLook).frame(width: 120, height: 18),
                scale: 1))
        let flatSlab = try XCTUnwrap(
            BookFactory.render(
                SpineView(book: blankBook, look: flatBlankLook).frame(width: 120, height: 18),
                scale: 1))
        XCTAssertEqual(
            try rgbaBytes(of: ruledSlab), try rgbaBytes(of: flatSlab),
            "Blank YearInBooksCard slab must not draw solidRuled dots or hairline rules")

        // Authorless spine draws head/tail hairline rules, but NO center separator dot.
        let authorless = CloudBook(
            id: 12, title: "Lantern", author: "", coverURL: nil, detailCoverURL: nil)
        let authorlessLook = SpineLook(book: authorless, design: ruledDesign, face: nil)
        let authorlessImg = try XCTUnwrap(
            BookFactory.render(
                SpineView(book: authorless, look: authorlessLook).frame(width: 320, height: 36),
                scale: 1))
        // Middle-right empty area (x = 150...280, y = 12...24) must have zero bright gold pixels.
        for x in 150..<280 {
            let p = try pixel(in: authorlessImg, x: x, y: 18)
            XCTAssertLessThan(
                p.red, 80, "Authorless spine should not render a center separator dot at x=\(x)")
        }

        // A full titled and authored spine of a long book renders the center dot where it's on,
        // and leaves it out where the reader turned it off.
        var fullBook = CloudBook(
            id: 13, title: "Lantern Ward", author: "Soren Lind", coverURL: nil,
            detailCoverURL: nil)
        fullBook.pages = SeparatorDot.minimumPages
        func hasCenterGoldDot(_ choice: Bool) throws -> Bool {
            let look = SpineLook(
                book: fullBook, design: ruledDesign.with(.separatorDot, choice), face: nil)
            let image = try XCTUnwrap(
                BookFactory.render(
                    SpineView(book: fullBook, look: look).frame(width: 400, height: 40), scale: 1))
            return try (140..<280)
                .contains { x in
                    let p = try pixel(in: image, x: x, y: 20)
                    return p.red > 140 && p.green > 120 && p.blue < 80
                }
        }
        XCTAssertTrue(try hasCenterGoldDot(true), "A solidRuled spine with the dot on draws it")
        XCTAssertFalse(try hasCenterGoldDot(false), "A spine with the dot off leaves it out")
    }

    @MainActor func testBookDetailRecolorDraftPreviewShowsTheSurfaceTheRecolorSaves() throws {
        let book = CloudBook(
            id: 21, title: "Cinder Atlas", author: "Nadia Vermeer", coverURL: nil,
            detailCoverURL: nil)
        let surface = SpineSurface(
            style: "extendedEdge", grid: ["#182A4A", "#223860"], columns: 2, headBoard: "#182A4A")
        let design = SpineDesignV1(
            version: 1, accountID: "a", bookID: 21,
            workItemHash: String(repeating: "a", count: 64),
            coverHash: String(repeating: "b", count: 64),
            generatorVersion: CloudContract.generatorVersion, generatedAt: Date(),
            backgroundHex: "#182A4A", foregroundHex: "#F6F4EE", accentHex: "#E5B94E",
            typeface: "serif", weight: 600, uppercase: false, surface: surface)
        let look = SpineLook(book: book, design: design, face: nil)
        let originalColors = SpineColors(
            background: look.background, foreground: look.foreground, accent: look.accent)

        // Unchanged draft colors preserve the surface.
        XCTAssertEqual(look.previewing(originalColors).surface, surface)

        // Any edited draft color clears surface so the preview shows flat recolored cloth.
        var editedColors = originalColors
        editedColors.background = try XCTUnwrap(ColorValue(hex: "#4A182A"))
        let preview = look.previewing(editedColors)
        XCTAssertNil(preview.surface)
        XCTAssertEqual(preview.background, editedColors.background)

        // A cover edge drawn solid previews as the recolor saves it: flat, without the rules.
        let solidLook = SpineLook(book: book, design: design, face: nil, coverEdges: false)
        XCTAssertEqual(solidLook.surface?.style, "solidRuled")
        XCTAssertEqual(
            solidLook.previewing(editedColors).surface, design.recolored(editedColors).surface)
        XCTAssertNil(solidLook.previewing(editedColors).surface)

        // Plain ruled cloth keeps its rules through a recolor.
        var ruled = design
        ruled.surface = SpineSurface(style: "solidRuled", headBoard: "#182A4A")
        XCTAssertEqual(
            SpineLook(book: book, design: ruled, face: nil).previewing(editedColors).surface,
            ruled.recolored(editedColors).surface)
        XCTAssertNotNil(ruled.recolored(editedColors).surface)
    }

    @MainActor func testTitleLeadAndGapWidthInSpineLetteringAndLook() throws {
        let book = CloudBook(
            id: 7, title: "Lantern Ward", author: "Soren Lind", coverURL: nil, detailCoverURL: nil)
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
            title: "Lantern Ward", author: "Soren Lind", length: 400, thickness: 40,
            font: look.coreTextFont(size:))
        let shifted = SpineLettering.measure(
            title: "Lantern Ward", author: "Soren Lind", length: 400, thickness: 40,
            titleLead: 0.22, font: look.coreTextFont(size:))
        XCTAssertGreaterThan(plain.gapWidth, 16)
        XCTAssertLessThanOrEqual(shifted.gapWidth, plain.gapWidth)

        // Smoke-render 2D SpineView with solidRuled surface.
        let image = BookFactory.render(
            SpineView(book: book, look: look).frame(width: 400, height: 40), scale: 1)
        XCTAssertNotNil(image)
    }
}
