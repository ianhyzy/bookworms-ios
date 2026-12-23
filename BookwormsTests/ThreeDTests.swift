import Foundation
import SwiftUI
import XCTest
import simd

@testable import Bookworms

/// The shared 3D pieces: book shapes and meshes, page edges, the lamp, and impact feedback.
final class ThreeDTests: XCTestCase {
    private func book(_ id: Int, pages: Int? = 320) -> CloudBook {
        var book = CloudBook(
            id: id, title: "Fictional Book \(id)", author: "An Author", coverURL: nil,
            detailCoverURL: nil)
        book.pages = pages
        return book
    }

    func testShapesSnapToTheMeshGrid() {
        let shape = BookShape(size: [1.51, 2.26, 0.171], binding: .hardcover)
        XCTAssertEqual(shape.cells, [30, 45, 9])
        XCTAssertEqual(shape.size.x, 1.5, accuracy: 0.0001)
        XCTAssertEqual(shape.size.y, 2.25, accuracy: 0.0001)
        XCTAssertEqual(shape.size.z, 0.18, accuracy: 0.0001)
        // Nearby sizes share a shape, and so a mesh.
        XCTAssertEqual(shape, BookShape(size: [1.49, 2.24, 0.179], binding: .hardcover))
        XCTAssertNotEqual(shape, BookShape(size: [1.51, 2.26, 0.171], binding: .paperback))
    }

    func testLikelyBindingIsStableAndFavorsHardcoversForNewReleases() {
        let books = (1...400).map { book($0) }
        // The book's ID decides the guess, so these stay put from launch to launch.
        XCTAssertEqual(
            books.prefix(12).map { $0.likelyBinding == .hardcover ? "h" : "p" }.joined(),
            "phphphpphphp")
        func hardcovers(_ books: [CloudBook]) -> Int {
            books.filter { $0.likelyBinding == .hardcover }.count
        }
        let old = hardcovers(books)
        let new = hardcovers(
            books.map { book in
                var book = book
                book.finished = "2025-06-01"
                book.publicationYear = 2025
                return book
            })
        XCTAssertGreaterThan(old, 100)
        XCTAssertLessThan(old, 220)
        XCTAssertGreaterThan(new, 250)
    }

    func testPrintEditionSetsTheLikelyBindingAndOtherFormatsKeepTheGuess() {
        let guessed = (1...50).map { book($0) }
        // The guesses include both bindings, so each print format overrides some of them.
        XCTAssertEqual(Set(guessed.map(\.likelyBinding)), [.hardcover, .paperback])
        let cases: [(format: String?, binding: BookBinding?)] = [
            ("Hardcover", .hardcover), ("Hardback", .hardcover), ("Library Binding", .hardcover),
            ("Paperback", .paperback), ("Mass Market Paperback", .paperback),
            ("Trade Paperback", .paperback), ("softcover", .paperback),
            (nil, nil), ("", nil), ("Ebook", nil), ("Kindle Edition", nil), ("Audiobook", nil),
            ("Audible Audio", nil), ("Audio CD", nil), ("Board book", nil),
        ]
        for (format, expected) in cases {
            let label = format ?? "nil"
            XCTAssertEqual(BookBinding(editionFormat: format), expected, label)
            for guess in guessed {
                var picked = guess
                picked.editionFormat = format
                XCTAssertEqual(
                    picked.likelyBinding, expected ?? guess.likelyBinding, "\(label), \(guess.id)")
            }
        }
        // Every book draws as a hardcover, also a picked paperback.
        var paperback = book(1)
        paperback.editionFormat = "Paperback"
        XCTAssertEqual(paperback.likelyBinding, .paperback)
        XCTAssertEqual(paperback.binding, .hardcover)
    }

    /// Checks that a mesh lies within `half` of the origin, faces outward from it, and uses
    /// only `slots`.
    private func checkMesh(
        _ mesh: BookGeometry, within half: SIMD3<Float>, slots: Set<UInt32>,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(mesh.indices.count, mesh.slots.count * 3, file: file, line: line)
        XCTAssertEqual(mesh.positions.count, mesh.normals.count, file: file, line: line)
        XCTAssertEqual(mesh.positions.count, mesh.coordinates.count, file: file, line: line)
        XCTAssertEqual(Set(mesh.slots), slots, file: file, line: line)
        for position in mesh.positions {
            XCTAssertTrue(
                all(abs(position) .<= half + 0.0001), "\(position) outside \(half)", file: file,
                line: line)
        }
        for normal in mesh.normals {
            XCTAssertEqual(simd_length(normal), 1, accuracy: 0.001, file: file, line: line)
        }
        for triangle in stride(from: 0, to: mesh.indices.count, by: 3) {
            let corners = mesh.indices[triangle..<triangle + 3].map { mesh.positions[Int($0)] }
            let facing = simd_cross(corners[1] - corners[0], corners[2] - corners[0])
            let normal = mesh.indices[triangle..<triangle + 3].map { mesh.normals[Int($0)] }
                .reduce(.zero, +)
            XCTAssertGreaterThanOrEqual(simd_dot(facing, normal), 0, file: file, line: line)
        }
    }

    func testBookMeshesFillTheirBoxWithEveryMaterialSlot() {
        for binding in [BookBinding.hardcover, .paperback] {
            // A typical book, a thin one, a thick one, the largest, and a short paperback.
            for size: SIMD3<Float> in [
                [1.5, 2.25, 0.18], [1.2, 2.1, 0.1], [2.05, 2.4, 0.48], [2.4, 2.8, 0.52],
                [1.15, 1.7, 0.08],
            ] {
                let shape = BookShape(size: size, binding: binding)
                let mesh = BookGeometry.book(shape)
                checkMesh(mesh, within: shape.size / 2, slots: [0, 1, 2, 3])
                // The mesh reaches each face of its box.
                let low = mesh.positions.reduce(SIMD3(repeating: .infinity), pointwiseMin)
                let high = mesh.positions.reduce(SIMD3(repeating: -.infinity), pointwiseMax)
                XCTAssertLessThan(simd_length(low + shape.size / 2), 0.0001)
                XCTAssertLessThan(simd_length(high - shape.size / 2), 0.0001)
            }
        }
    }

    func testHardcoverPagesSitInsideTheBoardsAndPaperbackPagesAreFlush() {
        func pageTop(_ binding: BookBinding) -> Float {
            let mesh = BookGeometry.book(BookShape(size: [1.5, 2.25, 0.18], binding: binding))
            return zip(mesh.indices, mesh.indices.indices)
                .filter { mesh.slots[$1 / 3] == BookSlot.pages }
                .map { mesh.positions[Int($0.0)].y }
                .max() ?? 0
        }
        XCTAssertEqual(pageTop(.hardcover), 2.25 / 2 - 0.035, accuracy: 0.0001)
        XCTAssertEqual(pageTop(.paperback), 2.25 / 2, accuracy: 0.0001)
    }

    func testHardcoversStayFlatUpThrough28mmAndRoundAbove() {
        let flat = BookShape(size: [1.5, 2.25, 0.28], binding: .hardcover)
        XCTAssertFalse(flat.hasRoundedSpine)
        XCTAssertEqual(flat.spineDepth, 0.28 * 0.08, accuracy: 0.0001)
        XCTAssertEqual(flat.spineExponent, 4, accuracy: 0.0001)

        let rounded = BookShape(size: [1.5, 2.25, 0.32], binding: .hardcover)
        XCTAssertTrue(rounded.hasRoundedSpine)
        XCTAssertEqual(rounded.spineDepth, 0.32 * 0.18, accuracy: 0.0001)
        XCTAssertEqual(rounded.spineExponent, 2.1, accuracy: 0.0001)

        let thickPaperback = BookShape(size: [1.5, 2.25, 0.48], binding: .paperback)
        XCTAssertFalse(thickPaperback.hasRoundedSpine)
        XCTAssertEqual(thickPaperback.spineDepth, 0.48 * 0.08, accuracy: 0.0001)
        XCTAssertEqual(thickPaperback.spineExponent, 4, accuracy: 0.0001)
    }

    func testBoundBookCurvesOnlyThickHardcoversWhenSpineCurveIsNonzero() {
        let thick = book(1, pages: 900)
        let thin = book(2, pages: 350)
        let look = SpineLook(book: thick, design: nil, face: nil)

        let curved = BoundBookModel(
            book: thick, look: look, coverAspect: 2 / 3, height: 340, thickness: 90,
            yaw: 0.45, pitch: -0.12, lighting: 1, bindingRelief: 1)
        XCTAssertTrue(curved.usesCurvedSpine)

        let flatOnShelf = BoundBookModel(
            book: thick, look: look, coverAspect: 2 / 3, height: 340, thickness: 90,
            yaw: .pi / 2, pitch: 0, lighting: 0, bindingRelief: 0)
        XCTAssertFalse(flatOnShelf.usesCurvedSpine)

        let thinAtRest = BoundBookModel(
            book: thin, look: look, coverAspect: 2 / 3, height: 340, thickness: 50,
            yaw: 0.45, pitch: -0.12, lighting: 1, bindingRelief: 1)
        XCTAssertFalse(thinAtRest.usesCurvedSpine)
    }

    /// The spine changes from one flat face to curved strips partway through a pull, so the two
    /// must look alike there, or the book flickers.
    @MainActor
    func testSpineKeepsItsBrightnessAsItStartsToCurve() throws {
        let thick = book(1, pages: 900)
        let look = SpineLook(book: thick, design: nil, face: nil)
        func brightness(curve: Double) throws -> Double {
            let renderer = ImageRenderer(
                content: BoundBook(
                    book: thick, look: look, cover: nil, height: 340, yaw: .pi / 2, pitch: 0,
                    thicknessRatio: 0.26, lighting: 1, bindingRelief: curve))
            let image = try XCTUnwrap(renderer.cgImage)
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try XCTUnwrap(
                CGContext(
                    data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])
        }
        let flat = try brightness(curve: 0)
        XCTAssertEqual(try brightness(curve: 0.03), flat, accuracy: flat * 0.03)
    }

    /// A pulled book takes over from the stack's plain box, so its page edges must fill as much of
    /// its head as the box's do, or the book seems to lose half its depth in one frame.
    @MainActor
    func testPulledBookKeepsTheStackBoxsPageEdges() throws {
        let thick = book(1, pages: 900)
        let look = SpineLook(book: thick, design: nil, face: nil)
        func pageArea(
            bound: Bool, bindingRelief: Double, pitch: Double = 0.3,
            eye: SIMD2<Double> = .zero
        ) throws -> Double {
            let renderer = ImageRenderer(
                content: Book3DView(
                    book: thick, look: look, cover: nil, height: 340, yaw: .pi / 2, pitch: pitch,
                    thicknessRatio: 0.26, lighting: 0, bindingRelief: bindingRelief, bound: bound,
                    eye: eye
                )
                .padding(150))
            let image = try XCTUnwrap(renderer.cgImage)
            var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let context = try XCTUnwrap(
                CGContext(
                    data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(
                image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            // The paper's color, with its leaves' lines.
            return Double(
                stride(from: 0, to: pixels.count, by: 4)
                    .count { pixels[$0] > 200 && pixels[$0 + 1] > 190 && pixels[$0 + 2] > 165 })
        }
        let box = try pageArea(bound: false, bindingRelief: 0)
        XCTAssertGreaterThan(box, 0)
        XCTAssertEqual(try pageArea(bound: true, bindingRelief: 0), box, accuracy: box * 0.1)
        XCTAssertEqual(try pageArea(bound: true, bindingRelief: 0.02), box, accuracy: box * 0.1)
        // A level book off to one side shows an end that one straight ahead hides.
        let aside = SIMD2(0.0, -400)
        let asideBox = try pageArea(bound: false, bindingRelief: 0, pitch: 0, eye: aside)
        XCTAssertGreaterThan(asideBox, 0)
        XCTAssertEqual(
            try pageArea(bound: true, bindingRelief: 0, pitch: 0, eye: aside), asideBox,
            accuracy: asideBox * 0.1)
    }

    func testSpineImageKeepsOneScaleAcrossTheCurve() {
        for shape in [
            BookShape(size: [1.5, 2.25, 0.18], binding: .hardcover),
            BookShape(size: [1.5, 2.25, 0.48], binding: .hardcover),
            BookShape(size: [1.5, 2.25, 0.18], binding: .paperback),
        ] {
            let mesh = BookGeometry.book(shape)
            // The spine face's corners along its tail edge, in order around the curve.
            let tail = -shape.size.y / 2 + shape.bevel
            var corners: [(point: SIMD2<Float>, v: Float)] = []
            for (triangle, slot) in mesh.slots.enumerated() where slot == BookSlot.spine {
                for index in mesh.indices[triangle * 3..<triangle * 3 + 3].map(Int.init) {
                    let position = mesh.positions[index]
                    guard abs(position.y - tail) < 0.0001,
                        !corners.contains(where: { $0.v == mesh.coordinates[index].y })
                    else { continue }
                    corners.append((SIMD2(position.x, position.z), mesh.coordinates[index].y))
                }
            }
            corners.sort { $0.v < $1.v }
            XCTAssertEqual(corners.count, 15)
            let lengths = zip(corners, corners.dropFirst())
                .map { simd_distance($0.point, $1.point) }
            let total = lengths.reduce(0, +)
            for (index, length) in lengths.enumerated() {
                XCTAssertEqual(
                    corners[index + 1].v - corners[index].v, length / total, accuracy: 0.002,
                    "\(shape.binding) \(shape.size.z) segment \(index)")
            }
        }
    }

    func testCoverFillsTheFrontBoardAndFoldsOverItsEdges() {
        let shape = BookShape(size: [1.5, 2.25, 0.3], binding: .hardcover)
        XCTAssertEqual(shape.coverAspect, (1.5 - shape.spineDepth) / 2.25, accuracy: 0.0001)
        let mesh = BookGeometry.book(shape)
        let half = shape.size / 2
        var front: [SIMD2<Float>] = []
        var head: [Float] = []
        for (triangle, slot) in mesh.slots.enumerated() where slot == BookSlot.cover {
            for index in mesh.indices[triangle * 3..<triangle * 3 + 3].map(Int.init) {
                let position = mesh.positions[index]
                if abs(position.z - half.z) < 0.0001 { front.append(mesh.coordinates[index]) }
                if abs(position.y - half.y) < 0.0001 { head.append(mesh.coordinates[index].y) }
            }
        }
        // The front face spans the image from the spine's joint to the fore edge.
        XCTAssertEqual(front.map(\.x).min() ?? 1, 0, accuracy: 0.0001)
        XCTAssertGreaterThan(front.map(\.x).max() ?? 0, 0.99)
        // The head's edge shows a band inside the image's top border as deep as the board.
        let fold = (head.max() ?? 0) - (head.min() ?? 0)
        XCTAssertEqual(fold, (shape.board - shape.bevel) / shape.size.y, accuracy: 0.0001)
    }

    func testSpineProfileMeetsTheCoversSquare() {
        for exponent: Float in [2, 2.1, 4] {
            let profile = BookGeometry.spineProfile(
                x: -0.6, depth: 0.04, half: 0.09, exponent: exponent, segments: 14)
            XCTAssertEqual(profile.first?.point.y ?? 0, -0.09, accuracy: 0.0001)
            XCTAssertEqual(profile.last?.point.y ?? 0, 0.09, accuracy: 0.0001)
            XCTAssertEqual(profile[7].point.x, -0.64, accuracy: 0.0001)
            XCTAssertEqual(profile.first?.normal.y ?? 0, -1, accuracy: 0.0001)
            XCTAssertEqual(profile.last?.normal.y ?? 0, 1, accuracy: 0.0001)
            XCTAssertEqual(profile[7].normal.x, -1, accuracy: 0.0001)
        }
    }

    func testRibbonHangsFromTheTailToTheBackCover() {
        let shape = BookShape(size: [1.5, 2.25, 0.3], binding: .hardcover)
        let half = shape.size / 2
        for progress: Float in [0, 0.5, 1] {
            let ribbon = BookGeometry.ribbon(shape, progress: progress)
            checkMesh(ribbon, within: half + [0, 0.5, 0], slots: [0])
            let low = ribbon.positions.reduce(SIMD3(repeating: .infinity), pointwiseMin)
            XCTAssertLessThan(low.y, -half.y - 0.4)
            XCTAssertGreaterThan(low.z, -half.z)
        }
        // A ribbon further into the book leaves the pages closer to the back cover.
        func start(_ progress: Float) -> Float {
            BookGeometry.ribbon(shape, progress: progress).positions[0].z
        }
        XCTAssertGreaterThan(start(0.2), start(0.8))
    }

    func testPageEdgesYellowWithAgeAndFiveStarBooksAreSprayed() {
        let accent = ColorValue(red: 180, green: 30, blue: 40)
        let now = try! Date("2026-10-01T12:00:00Z", strategy: .iso8601)
        var fresh = book(1)
        XCTAssertEqual(PageEdges.color(of: fresh, accent: accent, now: now), PageEdges.fresh)
        fresh.finished = "2026-09-01"
        var old = fresh
        old.finished = "2014-01-01"
        var ancient = fresh
        ancient.finished = "1990-01-01"
        let recent = PageEdges.color(of: fresh, accent: accent, now: now)
        let aged = PageEdges.color(of: old, accent: accent, now: now)
        XCTAssertLessThan(aged.blue, recent.blue)
        XCTAssertEqual(PageEdges.color(of: ancient, accent: accent, now: now), PageEdges.aged)
        var loved = old
        loved.rating = 5
        XCTAssertTrue(PageEdges.isSprayed(loved))
        XCTAssertEqual(
            PageEdges.color(of: loved, accent: accent, now: now),
            accent.mixed(with: PageEdges.fresh, 0.12))
    }

    @MainActor
    func testTallStackLampHangsInFrontOfTheTower() {
        let pool: SIMD3<Float> = [0, 4, 0]
        let desk = DeskStage.lampPlacement(pool: pool, radius: 5)
        let tower = DeskStage.lampPlacement(pool: pool, radius: 5, offset: TowerStage.lamp.offset)
        func elevation(_ position: SIMD3<Float>) -> Float {
            let ray = position - pool
            return atan2(ray.y, simd_length(SIMD2(ray.x, ray.z))) * 180 / .pi
        }
        // Low enough to light a spine's whole round, where the Desk's lamp lights its top.
        XCTAssertGreaterThan(elevation(desk.position), 55)
        XCTAssertLessThan(elevation(tower.position), 30)
        XCTAssertGreaterThan(tower.position.z, desk.position.z)
        XCTAssertEqual(tower.aim, pool)
    }

    func testLampLightsThePoolAndTheFacesTowardTheCamera() {
        let pool: SIMD3<Float> = [0, 0, 1]
        let placement = DeskStage.lampPlacement(pool: pool, radius: 7)
        // High above the camera, and so above every book in view, and toward the camera, so
        // faces turned toward the camera (+z) catch its light.
        XCTAssertGreaterThan(placement.position.y, PileCamera().transform.translation.y + 4)
        XCTAssertGreaterThan(placement.position.z, pool.z + 7)
        XCTAssertEqual(placement.aim, pool)
        func angle(to point: SIMD3<Float>) -> Float {
            let axis = simd_normalize(placement.aim - placement.position)
            return acos(simd_dot(axis, simd_normalize(point - placement.position))) * 180 / .pi
        }
        // Full light spans the middle of the pool, and light reaches every edge.
        XCTAssertLessThan(angle(to: pool + [0, 0, 3]), placement.innerAngle / 2)
        XCTAssertLessThan(angle(to: pool + [3, 0, 0]), placement.innerAngle / 2)
        for edge: SIMD3<Float> in [[0, 0, -7], [0, 0, 7], [-7, 0, 0], [7, 0, 0]] {
            XCTAssertGreaterThan(angle(to: pool + edge), placement.innerAngle / 2)
            XCTAssertLessThan(angle(to: pool + edge), placement.outerAngle / 2)
        }
    }

    func testImpactStrengthFollowsSpeedAndMass() {
        XCTAssertEqual(ImpactSound.strength(impulse: 0.5, mass: 0.5), 0)
        let light = ImpactSound.strength(impulse: 0.3 * 10, mass: 0.3)
        let heavy = ImpactSound.strength(impulse: 0.9 * 10, mass: 0.9)
        XCTAssertGreaterThan(heavy, light)
        XCTAssertLessThan(
            ImpactSound.strength(impulse: 0.5 * 6, mass: 0.5),
            ImpactSound.strength(impulse: 0.5 * 12, mass: 0.5))
        XCTAssertEqual(ImpactSound.strength(impulse: 100, mass: 1), 1)
    }

    func testImpactSoundsAreRepeatableShortAndNormalized() {
        XCTAssertEqual(ImpactSound.bank.count, ImpactSound.variants + 1)
        for variant in ImpactSound.bank.indices {
            let samples = ImpactSound.samples(variant: variant)
            XCTAssertEqual(samples, ImpactSound.bank[variant])
            XCTAssertLessThanOrEqual(
                Double(samples.count) / ImpactSound.sampleRate,
                variant == ImpactSound.deep ? 0.35 : 0.27)
            XCTAssertEqual(samples.map(abs).max() ?? 0, 0.9, accuracy: 0.0001)
            // It fades out rather than ending in a click.
            XCTAssertLessThan(samples.suffix(100).map(abs).max() ?? 1, 0.05)
        }
        // The versions differ a little in pitch and length, and the deep knock is lower and
        // longer than any of them.
        let shapes = (0..<ImpactSound.variants).map(ImpactSound.shape(of:))
        XCTAssertEqual(Set(shapes.map(\.pitch)).count, ImpactSound.variants)
        let deep = ImpactSound.shape(of: ImpactSound.deep)
        for shape in shapes {
            XCTAssertEqual(shape.pitch, 1, accuracy: 0.04 + 1e-5)
            XCTAssertEqual(shape.length, 1, accuracy: 0.12 + 1e-5)
            XCTAssertLessThan(deep.pitch, shape.pitch)
            XCTAssertGreaterThan(deep.length, shape.length)
        }
    }

    func testABurstOfImpactsLeavesHeadroom() {
        // Eight full-strength knocks 30 to 60 ms apart, the most that overlap, each a different
        // version, panned 0.8 to one side, where the mixer plays a sound at 0.99.
        for spacing in [0.03, 0.04, 0.06] {
            for first in 0..<ImpactSound.variants {
                let gap = Int(spacing * ImpactSound.sampleRate)
                var mix = [Float](repeating: 0, count: gap * 8 + 16_000)
                for hit in 0..<8 {
                    let samples = ImpactSound.bank[(first + hit) % ImpactSound.variants]
                    for (index, sample) in samples.enumerated() { mix[hit * gap + index] += sample }
                }
                let peak = (mix.map(abs).max() ?? 0) * ImpactSound.level * 0.99
                XCTAssertLessThan(peak, 0.92, "\(first) \(spacing)")
            }
        }
    }

    @MainActor
    func testKnocksNeverRepeatTwiceInARow() {
        let feedback = ImpactFeedback()
        feedback.startRecording()
        for _ in 0..<100 {
            feedback.advance(by: 0.1)
            feedback.impact(impulse: 10, mass: 0.5, position: .zero, pan: { _ in 0 })
        }
        feedback.advance(by: 0.1)
        feedback.slam(at: .zero, pan: { _ in 0 })
        let records = feedback.finishRecording()
        let variants = records.dropLast().map(\.variant)
        XCTAssertEqual(variants.count, 100)
        XCTAssertTrue(zip(variants, variants.dropFirst()).allSatisfy { $0 != $1 })
        XCTAssertEqual(Set(variants), Set(0..<ImpactSound.variants))
        // A slam plays the deep knock at full strength.
        XCTAssertEqual(records.last?.variant, ImpactSound.deep)
        XCTAssertEqual(records.last?.volume, 1)
    }

    @MainActor
    func testRecordingKeepsTheSoundsThatPlay() {
        let feedback = ImpactFeedback()
        feedback.startRecording()
        func hit(_ impulse: Float, mass: Float, after seconds: TimeInterval) {
            feedback.advance(by: seconds)
            feedback.impact(impulse: impulse, mass: mass, position: [1, 0, 0], pan: { $0.x / 2 })
        }
        hit(0.4 * 20, mass: 0.4, after: 0.1)
        // Too soon after the first, and no stronger: throttled.
        hit(0.4 * 20, mass: 0.4, after: 0.01)
        // Too weak to hear.
        hit(0.01, mass: 0.4, after: 0.1)
        hit(0.8 * 20, mass: 0.8, after: 0.1)
        let records = feedback.finishRecording()
        XCTAssertEqual(records.count, 2)
        XCTAssertNotEqual(records[0].variant, records[1].variant)
        XCTAssertEqual(records[0].time, 0.1, accuracy: 0.0001)
        XCTAssertEqual(records[1].time, 0.31, accuracy: 0.0001)
        XCTAssertEqual(records.map(\.pan), [0.5, 0.5])
        XCTAssertEqual(
            records[0].volume, ImpactSound.strength(impulse: 8, mass: 0.4), accuracy: 0.0001)
        XCTAssertEqual(feedback.finishRecording(), [])
    }

    func testWearFollowsTheReadingHistory() {
        let accent = ColorValue(red: 180, green: 30, blue: 40)
        var reading = book(1)
        reading.isReading = true
        reading.progress = 0.42
        let wear = BookFactory.Wear(reading, accent: accent)
        XCTAssertEqual(wear.ribbon, 4)
        reading.progress = 0.61
        XCTAssertNotEqual(BookFactory.Wear(reading, accent: accent), wear)
        reading.isReading = false
        XCTAssertNil(BookFactory.Wear(reading, accent: accent).ribbon)
        var loved = book(2)
        loved.rating = 5
        XCTAssertTrue(BookFactory.Wear(loved, accent: accent).pages.sprayed)
    }

    func testThrottleLetsBurstsThroughAtABoundedRate() {
        var throttle = ImpactThrottle(interval: 0.05)
        XCTAssertTrue(throttle.admit(0.4, at: 0))
        XCTAssertFalse(throttle.admit(0.5, at: 0.01))
        // Half again as strong breaks through.
        XCTAssertTrue(throttle.admit(0.7, at: 0.02))
        XCTAssertFalse(throttle.admit(0.2, at: 0.06))
        XCTAssertTrue(throttle.admit(0.2, at: 0.08))
    }

    /// In the details' resting three-quarter view, the spine shows at the book's left, so a tap
    /// on it or within the details' 10 points of it finds it, and a tap on the cover doesn't.
    func testATapFindsTheSpineInThreeQuarterView() {
        let resting = BookPose.resting
        let projection = BookProjection(
            width: 250, height: 380, thickness: 40, yaw: resting.yaw, pitch: resting.pitch)
        let middle = projection.bounds.height / 2
        XCTAssertTrue(projection.face(.spine, contains: CGPoint(x: 6, y: middle)))
        XCTAssertFalse(
            projection.face(.spine, contains: CGPoint(x: projection.bounds.width / 2, y: middle)))
        // The head, tipped toward the viewer, projects larger, so only the spine's back edge at
        // the head reaches the bounds' left side; at mid-height the edge lies about 2.5 points
        // in. These taps lie about 7.5 and 12.5 points from the spine.
        XCTAssertTrue(
            projection.face(.spine, contains: CGPoint(x: -5, y: middle), within: 10))
        XCTAssertFalse(
            projection.face(.spine, contains: CGPoint(x: -10, y: middle), within: 10))
    }
}
