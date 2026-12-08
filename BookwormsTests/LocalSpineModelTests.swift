import CoreGraphics
import Foundation
import XCTest

@testable import Bookworms

/// Covers the platform-neutral pieces of Mac's local fine-tuned spine model: regional cover swatch
/// sampling, compact prompt formatting, JSON extraction/sanitization, `.bookworms` provider rules,
/// and the local-model color resolution pipeline through `BookAnalyzer.design`.
final class LocalSpineModelTests: XCTestCase {
    func testCoverSwatchSamplerExtractsDistinctRegionalSwatches() throws {
        let image = try makeSyntheticCover()
        let titleLine = TitleLettering.Line(
            text: "THE CLOCKWORK GARDEN",
            box: CGRect(x: 0.14, y: 0.72, width: 0.72, height: 0.14))
        let swatches = CoverSwatchSampler.sample(
            image, ocrLines: [CoverSwatchSampler.OCRBox(titleLine)])

        XCTAssertFalse(swatches.isEmpty)
        XCTAssertLessThanOrEqual(swatches.count, 12)
        XCTAssertEqual(swatches.first?.id, "S1")
        XCTAssertTrue(swatches.allSatisfy { ColorValue.isValidHex($0.hex) })
        // Distinct in OKLab: no two swatches closer than the 0.055 deduplication threshold.
        for i in 0..<swatches.count {
            for j in (i + 1)..<swatches.count {
                let a = try XCTUnwrap(hexToOKLab(swatches[i].hex))
                let b = try XCTUnwrap(hexToOKLab(swatches[j].hex))
                XCTAssertGreaterThanOrEqual(a.distance(to: b), 0.05)
            }
        }
        let formatted = CoverSwatchSampler.format(swatches)
        XCTAssertTrue(formatted.hasPrefix("S1 #"))
        XCTAssertTrue(formatted.contains("L="))
        XCTAssertTrue(formatted.contains("C="))
        XCTAssertEqual(CoverSwatchSampler.format([]), "No swatches extracted.")
    }

    func testLocalSpinePromptMatchesCompactSchemaAndSanitizesLines() {
        let lines = [
            TitleLettering.Line(
                text: "THE CLOCKWORK\n\"GARDEN\"",
                box: CGRect(x: 0.12, y: 0.75, width: 0.76, height: 0.15)),
            TitleLettering.Line(
                text: "CLARA VANCE",
                box: CGRect(x: 0.25, y: 0.10, width: 0.50, height: 0.06)),
        ]
        let listed = LocalSpinePrompt.listedLines(from: lines)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0].id, "L1")
        XCTAssertEqual(listed[0].text, "THE CLOCKWORK  GARDEN ")
        XCTAssertEqual(listed[0].minX, 0.12, accuracy: 0.001)
        XCTAssertEqual(listed[0].maxX, 0.88, accuracy: 0.001)
        XCTAssertEqual(listed[0].minYTop, 0.10, accuracy: 0.001)
        XCTAssertEqual(listed[0].maxYTop, 0.25, accuracy: 0.001)

        let prompt = LocalSpinePrompt.buildSingleBookCompactPrompt(
            title: "The Clockwork Garden", author: "Clara Vance",
            listedLines: listed, swatchesText: "S1 #18324A (flat-bg, dark, L=0.31, C=0.07)")
        XCTAssertTrue(
            prompt.hasPrefix(
                "Analyze this front cover of \"The Clockwork Garden\" by Clara Vance to design its hardcover book spine."
            ))
        XCTAssertTrue(prompt.contains("L1 \"THE CLOCKWORK  GARDEN \" x 0.12-0.88, y 0.10-0.25"))
        XCTAssertTrue(prompt.contains("Return ONLY Bookworms SingleBookReading JSON with keys:"))

        let emptyPrompt = LocalSpinePrompt.buildSingleBookCompactPrompt(
            title: "Quiet Water", author: "Nora Hale", listedLines: [],
            swatchesText: "No swatches extracted.")
        XCTAssertTrue(emptyPrompt.contains("No lines were found."))
    }

    func testExtractJSONObjectHandlesThinkTagsFencesAndProse() throws {
        let wrapped = """
            <think>Considering serif vs slab serif with {braces} inside reasoning.</think>
            ```json
            {"category": "serif", "clothHex": "#1c2d40", "note": "Crisp \\"roman\\" capitals."}
            ```
            """
        let obj = try XCTUnwrap(LocalSpinePrompt.extractJSONObject(from: wrapped))
        XCTAssertEqual(obj["category"] as? String, "serif")
        XCTAssertEqual(obj["clothHex"] as? String, "#1c2d40")
        XCTAssertEqual(obj["note"] as? String, "Crisp \"roman\" capitals.")

        let withProse =
            "Here is the design: {\"category\":\"sans serif\",\"clothHex\":\"#202428\"} done."
        let obj2 = try XCTUnwrap(LocalSpinePrompt.extractJSONObject(from: withProse))
        XCTAssertEqual(obj2["category"] as? String, "sans serif")

        XCTAssertNil(LocalSpinePrompt.extractJSONObject(from: "No JSON object present."))
    }

    func testSanitizeAndDecodeSingleReadingEnforcesVocabularyAndFallbacks() {
        let raw: [String: Any] = [
            "titleLine": "L2",
            "titleText": "  THE CLOCKWORK GARDEN  ",
            "titleCase": "all capitals",
            "making": "typeset font",
            "category": "serif",
            "subclass": "Sans / Geometric",  // mismatched with serif -> can't tell
            "themes": ["Art Deco", "Art Deco", "UnknownTheme", "Inline", "Pixel"],
            "moods": ["Fancy", "Bogus", "Fancy", "Vintage", "Calm", "Active"],
            "weight": "bold",
            "width": "condensed",
            "spineBackgroundStyle": "extendedEdge",
            "clothHex": " #1b365d ",
            "inkHex": "#f7e7b4",
            "accentHex": "#c88a3b",
            "coverQuality": "clean",
            "note": "   Tall   condensed   serif   capitals.  ",
        ]
        let (reading, valid) = LocalSpinePrompt.sanitizeSingleReading(
            raw, validLineIDs: ["L1", "L2", "none"])
        XCTAssertTrue(valid)
        XCTAssertEqual(reading.titleLine, "L2")
        XCTAssertEqual(reading.titleText, "THE CLOCKWORK GARDEN")
        XCTAssertEqual(reading.subclass, "can't tell")
        XCTAssertEqual(reading.themes, ["Art Deco", "Inline"])
        XCTAssertEqual(reading.moods, ["Fancy", "Vintage", "Calm"])
        XCTAssertEqual(reading.clothHex, "#1B365D")
        XCTAssertEqual(reading.inkHex, "#F7E7B4")
        XCTAssertEqual(reading.accentHex, "#C88A3B")
        XCTAssertEqual(reading.note, "Tall condensed serif capitals.")

        let decoded = LocalSpinePrompt.decode(reading, lineCount: 2)
        XCTAssertEqual(decoded.coverReading.titleLine, 1)
        XCTAssertEqual(decoded.coverReading.category, "serif")
        XCTAssertNil(decoded.coverReading.subclass)
        XCTAssertEqual(decoded.colors.background.hex, "#1B365D")
        XCTAssertEqual(decoded.colors.foreground.hex, "#F7E7B4")
        XCTAssertEqual(decoded.colors.accent.hex, "#C88A3B")

        // Missing valid category or clothHex marks validJSON false and falls back cleanly.
        let (invalidReading, isValid) = LocalSpinePrompt.sanitizeSingleReading(
            ["category": "unknown", "titleLine": "L99", "moods": []], validLineIDs: ["L1", "none"])
        XCTAssertFalse(isValid)
        XCTAssertEqual(invalidReading.titleLine, "none")
        XCTAssertEqual(invalidReading.category, "serif")
        XCTAssertEqual(invalidReading.moods, ["Competent"])
        XCTAssertEqual(invalidReading.clothHex, "#2A2B30")
    }

    func testSanitizeAndDecodeStripsNewlinesAndQuotesInTitleTextAndValidates() throws {
        let raw: [String: Any] = [
            "titleLine": "L1",
            "titleText": "  THE \"CLOCKWORK\"\nGARDEN\r\nOF GLASS  ",
            "titleCase": "all capitals",
            "making": "typeset font",
            "category": "serif",
            "subclass": "Serif / Old Style Garalde",
            "themes": [],
            "moods": ["Vintage"],
            "weight": "bold",
            "width": "normal",
            "clothHex": "#1B365D",
            "inkHex": "#F7E7B4",
            "accentHex": "#C88A3B",
            "note":
                "Classic serif lettering\nwith crisp capitals and warm gold ink across two lines of cover type.",
        ]
        let (reading, valid) = LocalSpinePrompt.sanitizeSingleReading(
            raw, validLineIDs: ["L1", "none"])
        XCTAssertTrue(valid)
        XCTAssertFalse(reading.titleText.contains(where: \.isNewline))
        XCTAssertFalse(reading.titleText.contains("\""))
        XCTAssertEqual(reading.titleText, "THE  CLOCKWORK  GARDEN OF GLASS")

        let decoded = LocalSpinePrompt.decode(reading, lineCount: 1)
        let choice = SpineChoice(
            reading: decoded.coverReading,
            titleLine: "THE CLOCKWORK GARDEN",
            candidates: ["EB Garamond"])
        let cover = try makeSyntheticCover()
        let book = CloudBook(
            id: 902, title: "The Clockwork Garden of Glass", author: "Clara Vance",
            coverURL: nil, detailCoverURL: nil)
        let design = try BookAnalyzer.design(
            choice: BookAnalyzer.localModelChoice(colors: decoded.colors, weight: 700),
            style: .bookSerif, font: nil, uppercase: true,
            palette: [decoded.colors.background, decoded.colors.accent], book: book,
            accountID: "acct-fictional",
            workItemHash: String(repeating: "c", count: 64),
            coverHash: String(repeating: "d", count: 64),
            coverImage: cover, provenance: "model:bookworms/qwen3.5-2b", reading: choice)
        try design.validate()
        XCTAssertEqual(design.choice?.titleText, "THE  CLOCKWORK  GARDEN OF GLASS")
    }

    func testTrimNoteWordWrapsCleanlyWithin80Characters() {
        XCTAssertEqual(
            LocalSpinePrompt.trimNote("  Tall\n  serif   capitals.  "),
            "Tall serif capitals.")

        let longNote =
            "Crisp high-contrast serif capitals stacked across two centered rows with wide tracking and delicate bracketed serifs."
        let wrapped = LocalSpinePrompt.trimNote(longNote)
        XCTAssertLessThanOrEqual(wrapped.count, 80)
        XCTAssertTrue(wrapped.hasSuffix("."))
        XCTAssertFalse(wrapped.contains(where: \.isNewline))
        XCTAssertEqual(
            wrapped,
            "Crisp high-contrast serif capitals stacked across two centered rows with wide.")

        // Word ending right at 79 chars followed by another word gets a period at char 80.
        let exact79 = String(repeating: "a", count: 79)
        let exactWrapped = LocalSpinePrompt.trimNote(exact79 + " extra")
        XCTAssertEqual(exactWrapped.count, 80)
        XCTAssertEqual(exactWrapped, exact79 + ".")

        // Unbroken token longer than 80 chars stays within 80 chars.
        let unbroken = String(repeating: "x", count: 100)
        XCTAssertEqual(LocalSpinePrompt.trimNote(unbroken).count, 80)
    }

    func testBookwormsRejectionRememberAndForgetLifecycle() {
        defer { _ = SpineDesigner.forgetRejection() }
        _ = SpineDesigner.forgetRejection()

        let designer = SpineDesigner(choosing: .bookworms)
        XCTAssertNil(designer.rejection)

        let message = "Couldn't load the local Bookworms model."
        XCTAssertTrue(designer.rememberRejection(message, sentKey: nil))
        XCTAssertEqual(designer.rejection, message)

        // Another provider's settings do not surface Bookworms' rejection.
        let other = SpineDesigner(choosing: .anthropic)
        XCTAssertNil(other.rejection)

        XCTAssertEqual(SpineDesigner.forgetRejection(), message)
        XCTAssertNil(designer.rejection)
        XCTAssertNil(SpineDesigner.forgetRejection())
    }

    func testBookwormsProviderDefaultsConsentAndFallbackBehavior() {
        let designer = SpineDesigner(choosing: .bookworms)
        XCTAssertEqual(designer.provider, .bookworms)
        XCTAssertEqual(designer.model, "qwen3.5-2b")
        XCTAssertEqual(designer.baseURL, "")
        XCTAssertEqual(designer.provenance, "model:bookworms/qwen3.5-2b")
        XCTAssertTrue(SpineDesigner.Provider.bookworms.isBuiltIn)
        XCTAssertFalse(SpineDesigner.Provider.bookworms.needsAPIKey)
        XCTAssertTrue(SpineDesigner.hasConsent(of: .bookworms))
        XCTAssertEqual(designer.requestKey(), .key(""))
        XCTAssertEqual(
            SpineDesignerSettings.saveChoice(for: .bookworms, closing: true), .store)
        XCTAssertEqual(SpineDesignerSettings.consentMessage(.bookworms), "")

        // On iPhone (where BookwormsTests runs), Bookworms stays hidden from the picker and
        // unavailable so `bestStatus` falls back cleanly to the next tier.
        XCTAssertFalse(SpineDesigner.Provider.pickerCases.contains(.bookworms))
        XCTAssertEqual(designer.readiness().problem, "Model not downloaded.")

        let pccUp = ModelStatus(
            tier: .privateCloudCompute, isAvailable: true, unavailableReason: nil,
            coverReader: .designModel)
        let pccDown = ModelStatus(
            tier: .privateCloudCompute, isAvailable: false,
            unavailableReason: "Private Cloud Compute isn't available.", coverReader: .designModel)
        let backupReady = ModelStatus(
            tier: .backup, isAvailable: true, unavailableReason: nil, coverReader: .designModel,
            designer: designer)
        let backupDown = ModelStatus(
            tier: .backup, isAvailable: false, unavailableReason: designer.readiness().problem,
            coverReader: .designModel, designer: designer)
        let onDeviceUp = ModelStatus(
            tier: .onDevice, isAvailable: true, unavailableReason: nil, coverReader: .onDevice)

        // When Bookworms is ready, it runs ahead of Private Cloud Compute.
        let chosenReady = BookAnalyzer.bestStatus(
            pcc: pccUp, backup: backupReady, onDevice: onDeviceUp)
        XCTAssertEqual(chosenReady.tier, .backup)
        XCTAssertEqual(chosenReady.designer.provider, .bookworms)

        // While Bookworms isn't downloaded yet, it falls back cleanly to PCC, then on-device.
        let fallbackToPCC = BookAnalyzer.bestStatus(
            pcc: pccUp, backup: backupDown, onDevice: onDeviceUp)
        XCTAssertEqual(fallbackToPCC.tier, .privateCloudCompute)
        XCTAssertEqual(fallbackToPCC.backupUnavailableReason, "Model not downloaded.")

        let fallbackToOnDevice = BookAnalyzer.bestStatus(
            pcc: pccDown, backup: backupDown, onDevice: onDeviceUp)
        XCTAssertEqual(fallbackToOnDevice.tier, .onDevice)
        XCTAssertEqual(fallbackToOnDevice.backupUnavailableReason, "Model not downloaded.")
    }

    func testLocalModelColorsRunThroughMutingContrastSurfaceAndValidation() throws {
        // Neon cloth + low-contrast ink from a hypothetical model output must be tamed by `muted`
        // and resolved to APCA Lc 60 / WCAG >= 3.5:1 with a valid `SpineSurface`.
        let rawColors = SpineColors(
            background: ColorValue(red: 0, green: 255, blue: 120),
            foreground: ColorValue(red: 40, green: 190, blue: 100),
            accent: ColorValue(red: 255, green: 0, blue: 180))
        let choice = BookAnalyzer.localModelChoice(colors: rawColors, weight: 700)
        XCTAssertLessThan(
            SpineContrast.lab(choice.background).chroma,
            SpineContrast.lab(rawColors.background).chroma)
        XCTAssertLessThan(
            SpineContrast.lab(choice.accent).chroma,
            SpineContrast.lab(rawColors.accent).chroma)

        let cover = try makeSyntheticCover()
        let book = CloudBook(
            id: 901, title: "The Clockwork Garden", author: "Clara Vance",
            coverURL: nil, detailCoverURL: nil)
        let design = try BookAnalyzer.design(
            choice: choice, style: .bookSerif, font: nil, uppercase: true,
            palette: [choice.background, choice.accent], book: book,
            accountID: "acct-fictional",
            workItemHash: String(repeating: "a", count: 64),
            coverHash: String(repeating: "b", count: 64),
            coverImage: cover, provenance: "model:bookworms/qwen3.5-2b")
        try design.validate()
        XCTAssertEqual(design.tier, .backup)
        XCTAssertEqual(design.madeBy, "Bookworms (qwen3.5-2b)")
        XCTAssertNotNil(design.surface)
        let bg = try XCTUnwrap(ColorValue(hex: design.backgroundHex))
        let fg = try XCTUnwrap(ColorValue(hex: design.foregroundHex))
        XCTAssertGreaterThanOrEqual(bg.contrast(with: fg), 3.5)
    }

    private func hexToOKLab(_ hex: String) -> SpineContrast.Lab? {
        ColorValue(hex: hex).map(SpineContrast.lab)
    }

    private func makeSyntheticCover() throws -> CGImage {
        let width = 160
        let height = 240
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                // Deep navy ground with warm gold title band and crimson lower motif.
                let r: UInt8
                let g: UInt8
                let b: UInt8
                if x < 16 || x >= width - 16 || y < 16 || y >= height - 16 {
                    // Cream border strip
                    (r, g, b) = (232, 224, 206)
                } else if y >= 32 && y <= 62 && x >= 26 && x <= 134 && (x % 8 < 4) {
                    // Gold lettering strokes in title box (top-left y ~ 0.13-0.26)
                    (r, g, b) = (236, 198, 92)
                } else if y >= 130 && y <= 190 && x >= 45 && x <= 115 {
                    // Crimson focal motif
                    (r, g, b) = (182, 42, 54)
                } else {
                    // Deep navy flat ground
                    (r, g, b) = (24, 48, 76)
                }
                bytes[offset] = r
                bytes[offset + 1] = g
                bytes[offset + 2] = b
                bytes[offset + 3] = 255
            }
        }
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
    }
}
