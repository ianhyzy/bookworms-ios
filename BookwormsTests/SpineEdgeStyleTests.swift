import CoreGraphics
import XCTest

@testable import Bookworms

// Keep this file identical in `ios` and `tvos` (`BookwormsTests/SpineEdgeStyleTests.swift`), so
// both apps check the same fixtures: a book paints in the same style on every device.
final class SpineEdgeStyleTests: XCTestCase {
    /// Books and the style and strength every device must give them.
    private static let fixtures:
        [(bookID: Int, title: String, style: SpineEdgeStyle, strength: Double)] = [
            (175280, "Piranesi", .spilled, 0.685262),
            (337035, "The Truth", .soft, 0.077016),
            (42, "The Hitchhiker's Guide to the Galaxy", .soft, 0.130626),
            (9001, "House of Leaves", .soft, 0.382818),
            (123456, "Dungeon Crawler Carl", .soft, 0.637737),
            (2024, "Project Hail Mary", .soft, 0.860610),
            (3, "Short", .soft, 0.786713),
            (18, "Short", .soft, 0.564402),
            (8, "Short", .crisper, 0.363539),
            (24, "Short", .halftone, 0.519823),
            (2, "Short", .watercolor, 0.217025),
            (1, "Short", .watercolor, 0.127083),
            (14, "Short", .spilled, 0.335424),
        ]

    func testAutomaticStyleAndStrengthMatchTheSharedFixtures() {
        for fixture in Self.fixtures {
            XCTAssertEqual(
                SpineEdgeStyle.automatic(bookID: fixture.bookID, title: fixture.title),
                fixture.style, "book \(fixture.bookID)")
            XCTAssertEqual(
                SpineEdgeStyle.strength(bookID: fixture.bookID), fixture.strength,
                accuracy: 0.000001, "book \(fixture.bookID)")
        }
    }

    func testLongTitlesLeanTowardSimplerStyles() {
        func share(of styles: Set<SpineEdgeStyle>, title: String) -> Double {
            let ids = 1...4000
            let hits = ids.filter {
                styles.contains(SpineEdgeStyle.automatic(bookID: $0, title: title))
            }
            return Double(hits.count) / Double(ids.count)
        }
        let busy: Set<SpineEdgeStyle> = [.watercolor, .spilled]
        let short = share(of: busy, title: "Dune")
        let long = share(of: busy, title: String(repeating: "x", count: 40))
        // Weights 8 and 5 of 67 for a short title; a long title cuts them by e^-2.2 and e^-3.3.
        XCTAssertEqual(short, 13.0 / 67, accuracy: 0.03)
        XCTAssertLessThan(long, short / 4)
        XCTAssertGreaterThan(long, 0, "A long title still sometimes gets a busy style")
        // Spilled paint stays rare even for short titles.
        XCTAssertLessThan(share(of: [.spilled], title: "Dune"), 0.09)
    }

    func testParkedStylesAreNeitherPickedNorChosen() {
        let parked: Set<SpineEdgeStyle> = [.fade, .dragged]
        XCTAssertEqual(Set(SpineEdgeStyle.allCases).subtracting(SpineEdgeStyle.offered), parked)
        for id in 1...4000 {
            XCTAssertFalse(
                parked.contains(SpineEdgeStyle.automatic(bookID: id, title: "Dune")), "book \(id)")
        }
        // A stored pick of a parked style draws as Automatic.
        for style in parked {
            XCTAssertNil(SpineEdgeStyle.choice(in: "model:local \(style.token)"))
        }
    }

    func testReaderChoiceTokensRoundTrip() {
        for style in SpineEdgeStyle.offered {
            XCTAssertEqual(SpineEdgeStyle.choice(in: "model:local \(style.token)"), style)
        }
        XCTAssertNil(SpineEdgeStyle.choice(in: "model:local reader-edge"))
        XCTAssertNil(SpineEdgeStyle.choice(in: nil))
        XCTAssertNil(SpineEdgeStyle.choice(in: "reader-style-unknown"))
    }

    func testStylesFallBackToSoftWhereTheyCannotPaint() throws {
        let coarse = SpineSurface(
            style: "extendedEdge", grid: Array(repeating: "#203040", count: 34 * 3), columns: 34)
        let fine = SpineSurface(
            style: "extendedEdge", grid: Array(repeating: "#203040", count: 64 * 4), columns: 64)
        func paint(_ surface: SpineSurface, _ style: SpineEdgeStyle, cloth: String = "#203040")
            throws -> SpineEdgePaint
        {
            try XCTUnwrap(
                SpineEdgePaint(
                    surface: surface, source: SpineEdgeSource(bookID: 1, title: "Short"),
                    choice: style, cloth: cloth,
                    ink: "#F4EFE6", titleEnd: 0.4))
        }
        // Crisper needs the fine grid; a design made before it draws Soft until redesigned.
        XCTAssertEqual(try paint(coarse, .crisper).style, .soft)
        XCTAssertEqual(try paint(fine, .crisper).style, .crisper)
        // Fade shows the cloth under the lettering, so the ink must read on it.
        XCTAssertEqual(try paint(fine, .fade).style, .fade)
        XCTAssertEqual(try paint(fine, .fade, cloth: "#E8E4DC").style, .soft)
        XCTAssertEqual(try paint(fine, .watercolor, cloth: "#E8E4DC").style, .soft)
        // A banded edge always paints Soft, so its seams stay sharp.
        let banded = SpineSurface(
            style: "bandedEdge", grid: Array(repeating: "#203040", count: 34 * 3), columns: 34,
            seams: [0.3])
        XCTAssertEqual(try paint(banded, .spilled).style, .soft)
    }

    /// Every style keeps the lettering's contrast where the ink sits, on a grid of colors that
    /// only just pass it.
    func testEveryStyleKeepsTheLetteringContrast() throws {
        // Mid grays just dark enough for white ink, with a lighter band that effects can push
        // over the line.
        let grid = (0..<(64 * 4)).map { $0 % 64 < 32 ? "#757575" : "#5A5A5A" }
        let surface = SpineSurface(style: "extendedEdge", grid: grid, columns: 64)
        let ink = try XCTUnwrap(SpineEdgeRenderer.rgb("#FFFFFF"))
        for style in SpineEdgeStyle.allCases {
            var paint = try XCTUnwrap(
                SpineEdgePaint(
                    surface: surface, source: SpineEdgeSource(bookID: 7, title: "Short"),
                    choice: style, cloth: "#303030",
                    ink: "#FFFFFF", titleEnd: 0.4))
            paint.style = style
            let image = try XCTUnwrap(SpineEdgeRenderer.render(paint, width: 400, height: 48))
            let bytes = try XCTUnwrap(image.dataProvider?.data as Data?)
            var worst: Float = .infinity
            for y in 0..<48 {
                for x in 0..<400 {
                    let u = (Float(x) + 0.5) / 400
                    guard u < 0.65 || u >= 0.72 else { continue }
                    let i = (y * 400 + x) * 4
                    let color =
                        SIMD3(Float(bytes[i]), Float(bytes[i + 1]), Float(bytes[i + 2])) / 255
                    worst = min(worst, SpineEdgeRenderer.contrast(color, ink))
                }
            }
            // Dithering may move a pixel by one step.
            XCTAssertGreaterThanOrEqual(worst, SpineEdgeRenderer.minimumContrast - 0.05, "\(style)")
        }
    }

    func testRendersAreDeterministicAndCached() throws {
        let grid = (0..<(64 * 4)).map { $0 % 3 == 0 ? "#2B3A67" : "#496A81" }
        let surface = SpineSurface(style: "extendedEdge", grid: grid, columns: 64)
        let paint = try XCTUnwrap(
            SpineEdgePaint(
                surface: surface, source: SpineEdgeSource(bookID: 14, title: "Short"), choice: nil,
                cloth: "#2B3A67",
                ink: "#F4EFE6", titleEnd: 0.4))
        let first = try XCTUnwrap(SpineEdgeRenderer.render(paint, width: 300, height: 40))
        let second = try XCTUnwrap(SpineEdgeRenderer.render(paint, width: 300, height: 40))
        XCTAssertEqual(first.dataProvider?.data as Data?, second.dataProvider?.data as Data?)
        let cached = SpineEdgeRenderer.image(paint, width: 300, height: 40)
        XCTAssertTrue(cached === SpineEdgeRenderer.image(paint, width: 300, height: 40))
    }
}
