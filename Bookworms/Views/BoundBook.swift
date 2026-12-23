import ObjectiveC
import SwiftUI
import simd

#if canImport(UIKit)
    import UIKit
#endif

/// A book drawn as `Book3DView` draws its box, from the same camera and light, with the parts
/// of a bound book: boards as thick as `BookShape` makes them, which overhang the page block on
/// a hardcover, with a headband; a hardcover's French groove or a paperback's hinge score
/// beside the spine; rounded outer edges that catch the light; a contact shadow where the
/// leaves meet the boards; and the cover's art folding a little onto the spine's cloth.
///
/// Flat faces (board edges, page block) are polygons that one `Canvas` per run draws; faces
/// with lettering or art (covers and spine) are views mapped by a homography, as in
/// `Book3DView`. The book's parts are convex, so the parts draw back to front, as the camera's
/// side of the planes between them decides, and each part's back-facing faces are left out.
///
/// The shading, the fold, and the spine's squared corners grow with `lighting`, so a book
/// pulled off the shelf at `lighting` 0 starts as its 2D spine (`SpineView`).
struct BoundBook: View {
    let book: CloudBook
    let look: SpineLook
    let cover: UIImage?
    var height: CGFloat
    var yaw: Double
    var pitch: Double
    /// Whether the front cover takes the light's overall shade (`Book3DView.shadesCover`). Its
    /// rounded edges and joint keep their shading either way.
    var shadesCover = true
    var thicknessRatio: CGFloat?
    var lighting: Double
    /// `Book3DView.bindingRelief`.
    var bindingRelief: Double = 1
    /// `BookProjection`'s camera distance and eye, and the turn that the caller gives the drawn
    /// book in the screen's plane (`Book3DView.roll`).
    var distance: Double? = nil
    var eye = SIMD2<Double>.zero
    var roll = 0.0

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let ratio = thicknessRatio ?? Book3DView.thicknessRatio(of: book, cover: cover)
        let model = BoundBookModel(
            book: book, look: look, coverAspect: Book3DView.aspect(of: cover),
            height: Double(height),
            thickness: Double(height * ratio),
            yaw: yaw, pitch: pitch, lighting: lighting, bindingRelief: bindingRelief,
            distance: distance, eye: eye, roll: roll)
        let edge = cover?.spineEdgeColors ?? []
        let cachedSpine: CGImage? =
            model.usesCurvedSpine
            ? SpineSliceCache.image(
                book: book, look: look, thicknessRatio: ratio, lighting: lighting,
                spineReach: model.spineReach / Double(max(1, height)), edge: edge,
                scale: displayScale)
            : nil
        ZStack(alignment: .topLeading) {
            ForEach(model.items.indices, id: \.self) { index in
                switch model.items[index] {
                case .marks(let marks):
                    // An eye off the book's axis sees more of its ends than `bounds` holds, and a
                    // canvas clips what lies outside its frame.
                    let area = marks.reduce(CGRect.null) { $0.union($1.path.boundingRect) }
                        .insetBy(dx: -1, dy: -1).integral
                    Canvas { context, _ in
                        context.translateBy(x: -area.minX, y: -area.minY)
                        for mark in marks { mark.draw(in: &context) }
                    }
                    .frame(width: area.width, height: area.height)
                    .offset(x: area.minX, y: area.minY)
                case .sheet(let sheet):
                    sheetView(sheet, model, edge: edge, cachedSpine: cachedSpine)
                }
            }
        }
        .frame(width: model.bounds.width, height: model.bounds.height, alignment: .topLeading)
    }

    private func sheetView(
        _ sheet: BoundBookModel.Sheet, _ model: BoundBookModel, edge: [ColorValue],
        cachedSpine: CGImage?
    )
        -> some View
    {
        content(sheet, model, edge: edge, cachedSpine: cachedSpine)
            .frame(width: sheet.size.width, height: sheet.size.height)
            .overlay(Color.black.opacity(sheet.content == .front && !shadesCover ? 0 : sheet.base))
            .overlay {
                if let across = sheet.across {
                    LinearGradient(stops: across, startPoint: .leading, endPoint: .trailing)
                }
            }
            .overlay {
                if let along = sheet.along {
                    LinearGradient(stops: along, startPoint: .top, endPoint: .bottom)
                }
            }
            // Lettering that overflows the spine would otherwise show on the covers.
            .clipShape(.rect)
            // One layer, so the shading's edges match the content's under the projection;
            // drawn apart, an unshaded sliver shows at each edge.
            .compositingGroup()
            .projectionEffect(sheet.transform)
    }

    @ViewBuilder
    private func content(
        _ sheet: BoundBookModel.Sheet, _ model: BoundBookModel, edge: [ColorValue],
        cachedSpine: CGImage?
    )
        -> some View
    {
        switch sheet.content {
        case .front:
            if let cover {
                Image(uiImage: cover).resizable().scaledToFill()
                    .frame(width: sheet.size.width, height: sheet.size.height).clipped()
                    .overlay {
                        if !edge.isEmpty {
                            coverFold(edge, model, size: sheet.size).opacity(lighting)
                        }
                    }
            } else {
                BookFrontPlaceholder(book: book, look: look, width: sheet.size.width)
            }
        case .back:
            look.background.color
        case .spine:
            Self.spineFace(
                book: book, look: look, size: sheet.size, lighting: lighting,
                spineReach: model.spineReach, edge: edge)
        case .spineSlice(let vStart, let vEnd, let fullThickness):
            if let cachedSpine,
                let slice = SpineSliceCache.crop(cachedSpine, vStart: vStart, vEnd: vEnd)
            {
                Image(decorative: slice, scale: displayScale)
                    .resizable()
                    .frame(width: sheet.size.width, height: sheet.size.height)
            } else {
                let fullSize = CGSize(width: sheet.size.width, height: fullThickness)
                Self.spineFace(
                    book: book, look: look, size: fullSize, lighting: lighting,
                    spineReach: model.spineReach, edge: edge
                )
                .frame(width: fullSize.width, height: fullSize.height, alignment: .topLeading)
                .offset(y: -vStart * fullThickness)
                .frame(width: sheet.size.width, height: sheet.size.height, alignment: .topLeading)
                .clipped()
            }
        }
    }

    /// The book's spine view with squared corners and the cover-to-spine fold at `lighting`.
    static func spineFace(
        book: CloudBook, look: SpineLook, size: CGSize, lighting: Double, spineReach: Double,
        edge: [ColorValue]
    ) -> some View {
        let hasEdgeSurface = look.surface?.isCoverEdge == true
        // The cloth squares `SpineView`'s corners as the shading fades in.
        return SpineView(book: book, look: look)
            .background(
                RoundedRectangle(
                    cornerRadius: SpineView.cornerRadius(thickness: size.height) * (1 - lighting)
                )
                .fill(look.background.color)
            )
            .overlay(alignment: .top) {
                if !edge.isEmpty, !hasEdgeSurface {
                    LinearGradient(
                        colors: edge.map(\.color), startPoint: .leading, endPoint: .trailing
                    )
                    .mask(
                        Self.fade(
                            0.5, reach: spineReach, length: size.height, from: .top, to: .bottom)
                    )
                    .opacity(lighting)
                }
            }
    }

    /// The fold onto the front board: the cover's edge colors, then the cloth at half
    /// strength, fading out across `BoundBookModel.coverReach` from the joint.
    private func coverFold(_ edge: [ColorValue], _ model: BoundBookModel, size: CGSize)
        -> some View
    {
        let fade = { (opacity: Double) in
            Self.fade(
                opacity, reach: model.coverReach, length: size.width, from: .leading,
                to: .trailing)
        }
        return ZStack {
            LinearGradient(colors: edge.map(\.color), startPoint: .top, endPoint: .bottom)
                .mask(fade(1))
            look.background.color.mask(fade(0.5))
        }
    }

    /// A mask that eases from `opacity` to clear across `reach` points of a side `length` long.
    static func fade(
        _ opacity: Double, reach: Double, length: Double, from start: UnitPoint, to end: UnitPoint
    ) -> LinearGradient {
        let stops = stride(from: 0.0, through: 1, by: 0.125)
            .map { share in
                let eased = share * share * (3 - 2 * share)
                return Gradient.Stop(
                    color: .black.opacity(opacity * (1 - eased)),
                    location: min(1, reach * share / length))
            }
        return LinearGradient(
            stops: [.init(color: .black.opacity(opacity), location: 0)] + stops,
            startPoint: start, endPoint: end)
    }
}

/// How a hardcover's page block is finished, which the book's genres and ID pick (`init(of:)`),
/// so a book keeps its look everywhere.
enum BindingStyle {
    /// A rounded spine and a fore edge that curves in to match.
    case rounded
    /// A rounded spine with an untrimmed, rough fore edge.
    case deckle

    /// Publishers deckle mostly literary fiction and classics, and even then rarely, so one in
    /// five of the books whose genres name either has a deckle edge, and no other book does.
    init(of book: CloudBook) {
        self = Self.isLiterary(book) && ShareStyle.unit(0, book.id, 77) < 0.2 ? .deckle : .rounded
    }

    /// Genres that mark literary fiction or a classic. A Hardcover genre can join several with
    /// separators, such as "Fiction; Literary" or "FICTION/Classics", so each part counts alone,
    /// and genres such as "LitRPG (Literary Role-Playing Game)" or "Literary Criticism" don't.
    private static let literaryGenres: Set<String> = [
        "literary", "literary fiction", "classic", "classics", "classic literature",
        "classical fiction",
    ]

    private static func isLiterary(_ book: CloudBook) -> Bool {
        let parts = (book.genres ?? [])
            .flatMap {
                $0.lowercased().split(whereSeparator: { ";/|:,".contains($0) })
            }
        return parts.contains { literaryGenres.contains($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// The faces of `BoundBook`'s book, in drawing order, projected as `BookProjection` projects
/// its box: the same bounds, camera, and light.
///
/// Coordinates follow `BookProjection`: x from the spine (-x) to the fore edge, y from the
/// head (-y) to the tail, and z toward the front cover. Physical sizes (boards, squares) come
/// from `BookShape`, in proportion to the drawn height, so a thick stacked spine keeps boards
/// in proportion.
struct BoundBookModel {
    enum Item {
        case marks([Mark])
        case sheet(Sheet)
    }

    /// A projected polygon or line that a `Canvas` draws.
    struct Mark {
        enum Paint {
            case color(Color)
            case gradient(Gradient, CGPoint, CGPoint)
            case line(Color, CGFloat)
        }

        let path: Path
        let paint: Paint

        func draw(in context: inout GraphicsContext) {
            switch paint {
            case .color(let color):
                context.fill(path, with: .color(color))
                // Closes the hairline that antialiasing leaves between adjacent faces.
                context.stroke(path, with: .color(color), lineWidth: 0.6)
            case .gradient(let gradient, let start, let end):
                let shading = GraphicsContext.Shading.linearGradient(
                    gradient, startPoint: start, endPoint: end)
                context.fill(path, with: shading)
                context.stroke(path, with: shading, lineWidth: 0.6)
            case .line(let color, let width):
                context.stroke(path, with: .color(color), lineWidth: width)
            }
        }
    }

    enum Content: Equatable {
        case front, back, spine
        case spineSlice(vStart: Double, vEnd: Double, fullThickness: Double)
    }

    /// A face drawn as a view and mapped onto the book by `transform`.
    struct Sheet {
        let content: Content
        let size: CGSize
        let transform: ProjectionTransform
        /// The black overlay's opacity for the face's own normal.
        var base: Double
        /// Shading along the view's width and height: black for darker, white for lighter.
        var across: [Gradient.Stop]? = nil
        var along: [Gradient.Stop]? = nil
    }

    /// The share of the spine's thickness that the fold's colors cover from the front joint.
    /// It ends before `SpineView`'s bands and lettering, so `SpineContrast`'s check of the
    /// lettering against the flat cloth still holds.
    static let spineFold = 0.09

    private(set) var items: [Item] = []
    let bounds: CGSize
    /// How far the fold reaches onto the spine from the front joint, and onto the front board,
    /// in points.
    let spineReach: Double
    let coverReach: Double
    /// Whether the spine draws as curved strips following `BookGeometry.spineProfile` rather than
    /// a single flat face.
    let usesCurvedSpine: Bool

    init(
        book: CloudBook, look: SpineLook, coverAspect: CGFloat, height: Double,
        thickness: Double, yaw: Double, pitch: Double, lighting: Double, bindingRelief: Double = 1,
        distance: Double? = nil, eye: SIMD2<Double> = .zero, roll: Double = 0
    ) {
        let (bigX, bigY, bigZ) = (height * Double(coverAspect) / 2, height / 2, thickness / 2)
        let camera = BookCamera(
            width: 2 * bigX, height: height, thickness: thickness, yaw: yaw, pitch: pitch,
            lighting: lighting, distance: distance, eye: eye, roll: roll)
        bounds = camera.bounds
        let shape = BookShape(of: book, coverAspect: coverAspect)
        let hard = shape.binding == .hardcover
        let mm = height / Double(shape.size.y) / 100

        let board = Self.boardThickness(of: shape, height: height, thickness: thickness)
        let bindingRelief = min(1, max(0, bindingRelief))
        // How far a hardcover's boards overhang the page block, and its headbands' height.
        let square = hard ? 3.5 * mm * bindingRelief : 0
        let headband = 1.6 * mm * bindingRelief
        let bevel = max(1, 1.2 * mm)
        let cloth = look.background
        let headBoard = look.surface?.headBoard.flatMap(ColorValue.init(hex:)) ?? cloth
        spineReach = Self.spineFold * thickness
        coverReach = 3 * mm
        let style = BindingStyle(of: book)

        let roundedSpine = shape.hasRoundedSpine && bindingRelief > 0
        let spineDepth = roundedSpine ? thickness * 0.18 * bindingRelief : 0
        let spineX = -bigX + spineDepth
        let curveSegments = 12
        usesCurvedSpine = spineDepth >= 0.35
        let outerProfile: [(x: Double, z: Double, nx: Double, nz: Double)] =
            usesCurvedSpine
            ? BookGeometry.spineProfile(
                x: Float(spineX), depth: Float(spineDepth), half: Float(bigZ),
                exponent: shape.spineExponent, segments: curveSegments
            )
            .reversed()
            .map {
                (Double($0.point.x), Double($0.point.y), Double($0.normal.x), Double($0.normal.y))
            }
            : []
        let innerProfile: [(x: Double, z: Double, nx: Double, nz: Double)] =
            usesCurvedSpine
            ? BookGeometry.spineProfile(
                x: Float(spineX), depth: Float(max(0.001, spineDepth - board)),
                half: Float(bigZ - board), exponent: shape.spineExponent, segments: curveSegments
            )
            .reversed()
            .map {
                (Double($0.point.x), Double($0.point.y), Double($0.normal.x), Double($0.normal.y))
            }
            : []

        // MARK: Boards

        func boardPart(front: Bool) -> [Item] {
            let side: Double = front ? 1 : -1
            let (outside, inside) = (side * bigZ, side * (bigZ - board))
            let face = SIMD3<Double>(0, 0, side)
            var items: [Item] = []
            let width = bigX - spineX
            if camera.sees([0, 0, outside], facing: face) {
                let origin: SIMD3<Double> =
                    front ? [spineX, -bigY, outside] : [bigX, -bigY, outside]
                let u: SIMD3<Double> = [front ? width : -width, 0, 0]
                let v: SIMD3<Double> = [0, height, 0]
                // Along the width: the joint and the fold by the spine, and the fore edge's
                // rounding.
                let spineSide =
                    Self.groove(camera: camera, face: face, hard: hard, mm: mm)
                    + Self.bevel(camera: camera, face: face, toward: [-1, 0, 0], width: bevel)
                let foreSide = Self.bevel(
                    camera: camera, face: face, toward: [1, 0, 0], width: bevel)
                let size = CGSize(width: width, height: height)
                items.append(
                    .sheet(
                        Sheet(
                            content: front ? .front : .back, size: size,
                            transform: camera.transform(origin: origin, u: u, v: v, size: size),
                            base: camera.shade(face),
                            across: Self.stops(
                                length: width, start: front ? spineSide : foreSide,
                                end: front ? foreSide : spineSide),
                            along: Self.stops(
                                length: height,
                                start: Self.bevel(
                                    camera: camera, face: face, toward: [0, -1, 0], width: bevel),
                                end: Self.bevel(
                                    camera: camera, face: face, toward: [0, 1, 0], width: bevel))
                        )))
            }
            var marks: [Mark] = []
            // The board's rim: head, tail, and fore edge, each rounded across its thickness.
            func rim(
                _ normal: SIMD3<Double>, _ corners: [SIMD3<Double>], tint: ColorValue = cloth
            ) {
                guard camera.sees(corners.reduce(.zero, +) / 4, facing: normal) else { return }
                let out = simd_normalize(normal + face)
                let back = simd_normalize(normal - face)
                let shades = [out, normal, normal, back].map(camera.shade)
                let gradient = Gradient(
                    stops: zip(shades, [0, 0.35, 0.65, 1])
                        .map { .init(color: tint.shaded($0), location: $1) })
                marks.append(
                    Mark(
                        path: camera.path(corners),
                        paint: .gradient(
                            gradient, camera.point((corners[0] + corners[1]) / 2),
                            camera.point((corners[2] + corners[3]) / 2))))
            }
            for y in [-bigY, bigY] {
                rim(
                    [0, y.sign == .minus ? -1 : 1, 0],
                    [
                        [spineX, y, outside], [bigX, y, outside], [bigX, y, inside],
                        [spineX, y, inside],
                    ],
                    tint: y < 0 ? headBoard : cloth
                )
            }
            rim(
                [1, 0, 0],
                [
                    [bigX, -bigY, outside], [bigX, bigY, outside], [bigX, bigY, inside],
                    [bigX, -bigY, inside],
                ])
            // The board's inside, which shows where it overhangs the pages.
            if square > 0, camera.sees([0, 0, inside], facing: -face) {
                let outline: [SIMD3<Double>] = [
                    [spineX, -bigY, inside], [bigX, -bigY, inside], [bigX, bigY, inside],
                    [spineX, bigY, inside],
                ]
                marks.append(
                    Mark(
                        path: camera.path(outline),
                        paint: .color(
                            cloth.shaded(min(0.6, camera.shade(-face) + 0.12 * lighting)))))
            }
            if !marks.isEmpty { items.append(.marks(marks)) }
            return items
        }

        // MARK: Page block

        func blockPart() -> [Item] {
            var marks: [Mark] = []
            let half = bigZ - board
            let (head, tail, fore) = (-bigY + square, bigY - square, bigX - square)
            // A rounded hardcover's fore edge curves in as its spine rounds out: a parabola
            // that meets the boards at `fore` and sits `hollow` deep at the middle.
            let hollow = roundedSpine ? min(2.5 * mm, half * 0.3) * bindingRelief : 0
            func curveX(_ z: Double) -> Double { fore - hollow * (1 - (z / half) * (z / half)) }
            // A deckle edge: each bundle of leaves, about 1.25 points thick, stands a little in
            // or out, up to 0.45 mm behind the trimmed line, with soft steps between them.
            let deckle = hard && style == .deckle
            let strips = deckle ? max(10, Int(2 * half / 1.25)) : hollow > 0 ? 10 : 1
            let curve: [Double] = (0...strips)
                .map { -half + 2 * half * Double($0) / Double(strips) }
            var roughness: [Double] = []
            var seed: UInt32 = UInt32(truncatingIfNeeded: book.id) &* 2_654_435_761 | 1
            for index in curve.indices {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let ends = index == 0 || index == curve.count - 1
                roughness.append(deckle && !ends ? Double(seed >> 24) / 255 * 0.45 * mm : 0)
            }
            // The fore edge's depth at `z`: the curve, roughened between the profile's points.
            func foreX(_ z: Double) -> Double {
                guard deckle else { return curveX(z) }
                let position = (z + half) / (2 * half) * Double(strips)
                let index = min(strips - 1, max(0, Int(position)))
                let share = position - Double(index)
                return curveX(z) - roughness[index] * (1 - share) - roughness[index + 1] * share
            }
            // Contact shadow along the boards, where the leaves meet them, on the page face
            // with `corners`; `x`, when given, lays each band on a curved fore edge.
            func contactShadows(
                _ corners: [SIMD3<Double>], x: ((Double) -> Double)? = nil
            ) {
                for side: Double in [1, -1] {
                    let edge = corners.filter { abs($0.z - side * half) < 0.01 }
                    guard edge.count == 2 else { continue }
                    let reach = min(half * 0.5, 2.5 * mm + square * 0.5)
                    let inward = SIMD3<Double>(0, 0, -side * reach)
                    let band = [edge[0], edge[1], edge[1] + inward, edge[0] + inward]
                        .map { point in x.map { SIMD3($0(point.z), point.y, point.z) } ?? point }
                    let mid = (band[0] + band[1]) / 2
                    marks.append(
                        Mark(
                            path: camera.path(band),
                            paint: .gradient(
                                Gradient(colors: [
                                    .black.opacity(
                                        (hard ? 0.2 + 0.1 * bindingRelief : 0.2) * lighting),
                                    .clear,
                                ]), camera.point(mid), camera.point((band[2] + band[3]) / 2))))
                }
            }
            // Paints a page face that the camera sees, and returns whether it does.
            @discardableResult
            func pages(_ normal: SIMD3<Double>, _ corners: [SIMD3<Double>]) -> Bool {
                let center = corners.reduce(.zero, +) / Double(corners.count)
                guard camera.sees(center, facing: normal) else { return false }
                marks.append(
                    Mark(
                        path: camera.path(corners),
                        paint: .color(PageEdges.fresh.shaded(camera.shade(normal)))))
                return true
            }
            for (y, normal) in [(head, SIMD3<Double>(0, -1, 0)), (tail, SIMD3<Double>(0, 1, 0))] {
                let spineBack: [SIMD3<Double>] =
                    usesCurvedSpine
                    ? innerProfile.reversed().map { SIMD3($0.x, y, $0.z) }
                    : [[spineX, y, -half], [spineX, y, half]]
                let face = curve.reversed().map { SIMD3(foreX($0), y, $0) } + spineBack
                if pages(normal, face) {
                    marks += Self.leaves(in: face, half: half, camera: camera)
                    contactShadows(face)
                }
                if square > 0 {
                    if usesCurvedSpine {
                        marks += Self.curvedHeadband(
                            along: innerProfile.map { SIMD2($0.x, $0.z) },
                            y: y + (y < 0 ? -headband : headband) / 2, width: headband,
                            normal: normal,
                            look: look, camera: camera)
                    } else {
                        marks += Self.headband(
                            from: [spineX, half], to: [spineX, -half],
                            y: y + (y < 0 ? -headband : headband) / 2, width: headband,
                            normal: normal,
                            look: look, camera: camera)
                    }
                }
            }
            // The fore edge, strip by strip across the curve, then its leaves and contact shadows
            // in one pass, so they run on unbroken across the strips.
            var seesFore = false
            for index in 0..<strips {
                let (z0, z1) = (curve[index], curve[index + 1])
                // A deckle's steps shade at a third of their true slope, so its leaves differ
                // softly in tone.
                let slope = (foreX(z1) - foreX(z0)) / (z1 - z0) * (deckle ? 0.33 : 1)
                let normal = simd_normalize(SIMD3<Double>(1, 0, -slope))
                let strip: [SIMD3<Double>] = [
                    [foreX(z1), head, z1], [foreX(z1), tail, z1], [foreX(z0), tail, z0],
                    [foreX(z0), head, z0],
                ]
                if pages(normal, strip) { seesFore = true }
            }
            if seesFore {
                let face: [SIMD3<Double>] = [
                    [fore, head, half], [fore, tail, half], [fore, tail, -half],
                    [fore, head, -half],
                ]
                if !deckle { marks += Self.leaves(in: face, half: half, camera: camera, x: foreX) }
                contactShadows(face, x: foreX)
            }
            return marks.isEmpty ? [] : [.marks(marks)]
        }

        // MARK: Spine

        func spineInnerPart() -> [Item] {
            guard usesCurvedSpine, square > 0 else { return [] }
            var marks: [Mark] = []
            for (y0, y1) in [(-bigY, -bigY + square), (bigY - square, bigY)] {
                for index in 0..<curveSegments {
                    let (e, f) = (innerProfile[index], innerProfile[index + 1])
                    let mid = SIMD3((e.x + f.x) / 2, (y0 + y1) / 2, (e.z + f.z) / 2)
                    let inNormal = simd_normalize(SIMD3(-(e.nx + f.nx), 0, -(e.nz + f.nz)))
                    guard camera.sees(mid, facing: inNormal) else { continue }
                    marks.append(
                        Mark(
                            path: camera.path([
                                [e.x, y0, e.z], [f.x, y0, f.z], [f.x, y1, f.z], [e.x, y1, e.z],
                            ]),
                            paint: .color(
                                cloth.shaded(min(0.65, camera.shade(inNormal) + 0.12 * lighting)))))
                }
            }
            return marks.isEmpty ? [] : [.marks(marks)]
        }

        func spinePart() -> [Item] {
            if !usesCurvedSpine {
                let normal = SIMD3<Double>(-1, 0, 0)
                guard camera.sees([spineX, 0, 0], facing: normal) else { return [] }
                let size = CGSize(width: height, height: thickness)
                return [
                    .sheet(
                        Sheet(
                            content: .spine, size: size,
                            transform: camera.transform(
                                origin: [spineX, -bigY, bigZ], u: [0, height, 0],
                                v: [0, 0, -thickness], size: size),
                            base: 0,
                            // The head's and tail's rounding.
                            across: Self.stops(
                                length: height,
                                start: Self.bevel(
                                    camera: camera, face: normal, toward: [0, -1, 0], width: bevel),
                                end: Self.bevel(
                                    camera: camera, face: normal, toward: [0, 1, 0], width: bevel)),
                            // The folds into the covers, over the face's own shade.
                            along: Self.stops(
                                length: thickness,
                                start: Self.bevel(
                                    camera: camera, face: normal, toward: [0, 0, 1], width: bevel),
                                end: Self.bevel(
                                    camera: camera, face: normal, toward: [0, 0, -1], width: bevel),
                                base: camera.shade(normal))))
                ]
            }

            var along: [Double] = [0]
            for index in 1..<outerProfile.count {
                let dx = outerProfile[index].x - outerProfile[index - 1].x
                let dz = outerProfile[index].z - outerProfile[index - 1].z
                along.append(along[index - 1] + hypot(dx, dz))
            }
            let totalArc = max(0.001, along.last ?? 1)
            along = along.map { $0 / totalArc }

            let visible: [Bool] = (0..<curveSegments)
                .map { index in
                    let (a, b) = (outerProfile[index], outerProfile[index + 1])
                    let mid = SIMD3((a.x + b.x) / 2, 0, (a.z + b.z) / 2)
                    let chordNormal = simd_normalize(SIMD3(-(a.z - b.z), 0, a.x - b.x))
                    return camera.sees(mid, facing: chordNormal)
                }

            func shadeColor(_ value: Double) -> Color {
                value >= 0 ? Color.black.opacity(value) : .white.opacity(-value)
            }

            var strips: [(depth: Double, sheet: Sheet)] = []
            for index in 0..<curveSegments where visible[index] {
                let (a, b) = (outerProfile[index], outerProfile[index + 1])
                let v0 = along[index]
                let v1 = along[index + 1]
                let chord = hypot(b.x - a.x, b.z - a.z)
                // Extend interior edges on both sides by ~0.6 pt so whichever adjacent strip draws
                // on top blends its antialiased edge onto identical spine pixels, never the
                // backdrop.
                let padStart =
                    (index > 0 && visible[index - 1]) ? min(0.25, 0.6 / max(1, chord)) : 0
                let padEnd =
                    (index + 1 < curveSegments && visible[index + 1])
                    ? min(0.25, 0.6 / max(1, chord)) : 0
                let vStart = max(0, v0 - (v1 - v0) * padStart)
                let vEnd = min(1, v1 + (v1 - v0) * padEnd)
                let dx = b.x - a.x
                let dz = b.z - a.z
                let ox = a.x - dx * padStart
                let oz = a.z - dz * padStart
                let vx = dx * (1 + padStart + padEnd)
                let vz = dz * (1 + padStart + padEnd)
                let sliceSize = CGSize(width: height, height: thickness * (vEnd - vStart))
                let nA = SIMD3(a.nx, 0, a.nz)
                let nB = SIMD3(b.nx, 0, b.nz)
                let segNormal = simd_normalize(nA + nB)
                // The flat spine has no highlight, so it fades in with the curve.
                let shadeA = camera.shade(nA) - camera.gloss(nA) * bindingRelief
                let shadeB = camera.shade(nB) - camera.gloss(nB) * bindingRelief
                let mid = SIMD3((a.x + b.x) / 2, 0, (a.z + b.z) / 2)
                let depth = (camera.rotation * mid).z
                let sheet = Sheet(
                    content: .spineSlice(vStart: vStart, vEnd: vEnd, fullThickness: thickness),
                    size: sliceSize,
                    transform: camera.transform(
                        origin: [ox, -bigY, oz], u: [0, height, 0], v: [vx, 0, vz],
                        size: sliceSize),
                    base: 0,
                    across: Self.stops(
                        length: height,
                        start: Self.bevel(
                            camera: camera, face: segNormal, toward: [0, -1, 0], width: bevel),
                        end: Self.bevel(
                            camera: camera, face: segNormal, toward: [0, 1, 0], width: bevel)),
                    along: [
                        .init(color: shadeColor(shadeA), location: 0),
                        .init(color: shadeColor(shadeB), location: 1),
                    ])
                strips.append((depth, sheet))
            }
            strips.sort { $0.depth < $1.depth }

            var capMarks: [Mark] = []
            for (y, normal) in [(-bigY, SIMD3<Double>(0, -1, 0)), (bigY, SIMD3<Double>(0, 1, 0))] {
                guard camera.sees([spineX - spineDepth / 2, y, 0], facing: normal) else { continue }
                let tint = y < 0 ? headBoard : cloth
                for index in 0..<curveSegments {
                    let (a, b) = (outerProfile[index], outerProfile[index + 1])
                    let (e, f) = (innerProfile[index], innerProfile[index + 1])
                    let outNormal = simd_normalize(
                        normal + SIMD3((a.nx + b.nx) / 2, 0, (a.nz + b.nz) / 2))
                    let inNormal = simd_normalize(
                        normal - SIMD3((a.nx + b.nx) / 2, 0, (a.nz + b.nz) / 2))
                    let shades = [outNormal, normal, normal, inNormal].map(camera.shade)
                    let gradient = Gradient(
                        stops: zip(shades, [0, 0.35, 0.65, 1])
                            .map { .init(color: tint.shaded($0), location: $1) })
                    let corners: [SIMD3<Double>] = [
                        [a.x, y, a.z], [b.x, y, b.z], [f.x, y, f.z], [e.x, y, e.z],
                    ]
                    capMarks.append(
                        Mark(
                            path: camera.path(corners),
                            paint: .gradient(
                                gradient, camera.point((corners[0] + corners[1]) / 2),
                                camera.point((corners[2] + corners[3]) / 2))))
                }
            }

            var out = strips.map { Item.sheet($0.sheet) }
            if !capMarks.isEmpty { out.append(.marks(capMarks)) }
            return out
        }

        // MARK: Order

        let eye = camera.eye
        let front = boardPart(front: true)
        let back = boardPart(front: false)
        let spineInner = spineInnerPart()
        let block = blockPart()
        var stack: [Item]
        if eye.z > bigZ - board {
            stack = back + spineInner + block + front
        } else if eye.z < -(bigZ - board) {
            stack = front + spineInner + block + back
        } else {
            // Between the boards, the eye sees their insides only past the pages.
            stack = back + front + spineInner + block
        }
        let spine = spinePart()
        stack = eye.x < spineX ? stack + spine : spine + stack
        // Adjacent canvases merge into one.
        for item in stack {
            if case .marks(let marks) = item, case .marks(let previous)? = items.last {
                items[items.count - 1] = .marks(previous + marks)
            } else {
                items.append(item)
            }
        }
    }

    // MARK: Helpers

    /// How thick each cover board of a book drawn `height` tall and `thickness` thick is.
    static func boardThickness(of shape: BookShape, height: Double, thickness: Double) -> Double {
        let hard = shape.binding == .hardcover
        let mm = height / Double(shape.size.y) / 100
        return min(hard ? 2.8 * mm : 0.8 * mm, thickness * (hard ? 0.18 : 0.1))
    }

    /// Relative shading across a rounded edge `width` wide, from the edge inward: the normal
    /// turns from halfway to `toward` back to the face's.
    static func bevel(
        camera: BookCamera, face: SIMD3<Double>, toward: SIMD3<Double>, width: Double
    ) -> [(Double, Double)] {
        let base = camera.shade(face) - camera.gloss(face)
        return [0, 0.25, 0.5, 0.75, 1]
            .map { share in
                let angle = Double.pi / 4 * (1 - share)
                let normal = simd_normalize(face * cos(angle) + toward * sin(angle))
                return (
                    share * width, (camera.shade(normal) - camera.gloss(normal) - base) * 1.4
                )
            }
    }

    /// Relative shading across a hardcover's French groove, 6 mm wide and 1.2 mm deep, or a
    /// paperback's hinge score 5 mm from the spine, from the spine's side outward.
    static func groove(camera: BookCamera, face: SIMD3<Double>, hard: Bool, mm: Double)
        -> [(Double, Double)]
    {
        let (start, width, depth) = hard ? (0.0, 6 * mm, 1.2 * mm) : (5 * mm, 1.4 * mm, 0.3 * mm)
        let base = camera.shade(face)
        let away = SIMD3<Double>(1, 0, 0)
        return (0...10)
            .map { step in
                let share = Double(step) / 10
                // The groove's floor follows a cosine, so its walls meet the board smoothly.
                let slope = depth * .pi / width * sin(2 * .pi * share)
                let normal = simd_normalize(face + away * slope)
                let floor = 0.06 * camera.lighting * (1 - cos(2 * .pi * share)) / 2
                return (start + share * width, (camera.shade(normal) - base) * 1.3 + floor)
            }
    }

    /// Gradient stops along a side `length` long, from relative shading samples measured in
    /// from its `start` and `end`. `base` adds a face's own shade for a gradient that replaces
    /// the face's overlay.
    static func stops(
        length: Double, start: [(Double, Double)], end: [(Double, Double)], base: Double = 0
    ) -> [Gradient.Stop] {
        var samples = start.map { ($0.0 / length, $0.1) }
        samples += end.map { (1 - $0.0 / length, $0.1) }
        return samples.sorted { $0.0 < $1.0 }
            .map { location, shade in
                let value = shade + base
                let color = value >= 0 ? Color.black.opacity(value) : .white.opacity(-value)
                return Gradient.Stop(color: color, location: min(1, max(0, location)))
            }
    }

    /// The leaves of a page face: lines where planes parallel to the covers cut it, every 1.25
    /// points across the block, as `Book3DView`'s page edges draw them.
    /// `x`, when given, moves each line to that depth for its distance from the covers, for
    /// a curved fore edge.
    static func leaves(
        in corners: [SIMD3<Double>], half: Double, camera: BookCamera,
        x: ((Double) -> Double)? = nil
    ) -> [Mark] {
        var marks: [Mark] = []
        var seed: UInt32 = 0x9E37_79B9
        var z = -half + 0.6
        while z < half {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let alpha = Double(seed >> 24) / 255 * 0.12
            var cuts: [SIMD3<Double>] = []
            for index in corners.indices {
                let a = corners[index]
                let b = corners[(index + 1) % corners.count]
                guard (a.z - z) * (b.z - z) < 0 else { continue }
                cuts.append(a + (b - a) * ((z - a.z) / (b.z - a.z)))
            }
            if let x { cuts = cuts.map { SIMD3(x($0.z), $0.y, $0.z) } }
            if cuts.count >= 2 {
                marks.append(
                    Mark(
                        path: camera.path([cuts[0], cuts[1]], closed: false),
                        paint: .line(
                            Color(red: 0.45, green: 0.38, blue: 0.28, opacity: alpha), 0.5)))
            }
            z += 1.25
        }
        return marks
    }

    /// A curved hardcover's headband following `curve` in the x–z plane.
    static func curvedHeadband(
        along curve: [SIMD2<Double>], y: Double, width: Double,
        normal: SIMD3<Double>, look: SpineLook, camera: BookCamera
    ) -> [Mark] {
        guard let mid = curve.dropFirst(curve.count / 2).first,
            camera.sees([mid.x, y, mid.y], facing: normal)
        else { return [] }
        let shade = camera.shade(normal)
        let bandColor = SpineSurface.headbandColor(accent: look.accent, cloth: look.background)
        let colors = [bandColor.shaded(shade), look.foreground.shaded(shade)]
        var arc: [Double] = [0]
        for i in 1..<curve.count {
            arc.append(arc[i - 1] + simd_distance(curve[i - 1], curve[i]))
        }
        let total = arc.last ?? 0
        guard total > 0.1 else { return [] }
        func sample(_ s: Double) -> SIMD2<Double> {
            let target = s * total
            for i in 1..<arc.count where arc[i] >= target {
                let span = max(0.0001, arc[i] - arc[i - 1])
                let t = (target - arc[i - 1]) / span
                return curve[i - 1] + (curve[i] - curve[i - 1]) * t
            }
            return curve.last ?? .zero
        }
        let pieces = max(1, Int((total / 1.4).rounded()))
        return (0..<pieces)
            .map { piece in
                let p = sample(Double(piece) / Double(pieces))
                let q = sample(Double(piece + 1) / Double(pieces))
                let band: [SIMD2<Double>] = [p, q, q + [width, 0], p + [width, 0]]
                return Mark(
                    path: camera.path(band.map { [$0.x, y, $0.y] }),
                    paint: .color(colors[piece % 2]))
            }
    }

    /// A hardcover's headband: a striped cord along the page block's spine side, from `start`
    /// to `end` in the x–z plane, raised a little above the pages.
    static func headband(
        from start: SIMD2<Double>, to end: SIMD2<Double>, y: Double, width: Double,
        normal: SIMD3<Double>, look: SpineLook, camera: BookCamera
    ) -> [Mark] {
        guard camera.sees([start.x, y, 0], facing: normal) else { return [] }
        let shade = camera.shade(normal)
        let bandColor = SpineSurface.headbandColor(accent: look.accent, cloth: look.background)
        let colors = [bandColor.shaded(shade), look.foreground.shaded(shade)]
        let pieces = max(1, Int((simd_distance(start, end) / 1.4).rounded()))
        return (0..<pieces)
            .map { piece in
                let p = start + (end - start) * (Double(piece) / Double(pieces))
                let q = start + (end - start) * (Double(piece + 1) / Double(pieces))
                let band: [SIMD2<Double>] = [p, q, q + [width, 0], p + [width, 0]]
                return Mark(
                    path: camera.path(band.map { [$0.x, y, $0.y] }),
                    paint: .color(colors[piece % 2]))
            }
    }
}

/// `BookProjection`'s camera and light for a box of the given size, with a specular highlight
/// for rounded edges. Like `BookProjection`, it keeps the bounds of the camera on the axis when
/// `eye` moves it across the view.
struct BookCamera {
    /// `BookProjection.light(roll:)`, and the direction halfway between it and the view.
    let light: SIMD3<Double>
    let halfway: SIMD3<Double>
    let rotation: simd_double3x3
    let distance: Double
    let lighting: Double
    /// Shifts projected points into the view, as `BookProjection` does.
    let offset: SIMD2<Double>
    let bounds: CGSize
    /// The camera's offset across the view, and the depth of the plane it leaves in place
    /// (`BookProjection.Camera`).
    let across: SIMD2<Double>
    let anchor: Double

    init(
        width: Double, height: Double, thickness: Double, yaw: Double, pitch: Double,
        lighting: Double, distance: Double? = nil, eye: SIMD2<Double> = .zero, roll: Double = 0
    ) {
        light = BookProjection.light(roll: roll)
        halfway = simd_normalize(light + SIMD3<Double>(0, 0, 1))
        rotation = BookProjection.rotation(yaw: yaw, pitch: pitch)
        self.distance = distance ?? BookProjection.standardDistance * max(width, height)
        across = eye
        anchor = (rotation * SIMD3(-width / 2, 0, 0)).z
        self.lighting = lighting
        let (x, y, z) = (width / 2, height / 2, thickness / 2)
        var low = SIMD2<Double>(repeating: .infinity)
        var high = SIMD2<Double>(repeating: -.infinity)
        for cx in [-x, x] {
            for cy in [-y, y] {
                for cz in [-z, z] {
                    let q = rotation * SIMD3(cx, cy, cz)
                    let point = SIMD2(q.x, q.y) * (self.distance / (self.distance - q.z))
                    low = simd_min(low, point)
                    high = simd_max(high, point)
                }
            }
        }
        offset = -low
        bounds = CGSize(width: high.x - low.x, height: high.y - low.y)
    }

    /// The camera's position in the book's coordinates.
    var eye: SIMD3<Double> { rotation.transpose * SIMD3(across.x, across.y, distance) }

    /// `vector`, turned toward the camera and sheared as `BookProjection.Camera` shears it for
    /// `across`: a point by its depth in front of the spine's plane, a direction by its own.
    private func turned(_ vector: SIMD3<Double>, point: Bool) -> SIMD3<Double> {
        let q = rotation * vector
        let shift = -across * ((point ? q.z - anchor : q.z) / (distance - anchor))
        return SIMD3(q.x + shift.x, q.y + shift.y, q.z)
    }

    func point(_ p: SIMD3<Double>) -> CGPoint {
        let q = turned(p, point: true)
        let scale = distance / (distance - q.z)
        return CGPoint(x: q.x * scale + offset.x, y: q.y * scale + offset.y)
    }

    func path(_ points: [SIMD3<Double>], closed: Bool = true) -> Path {
        Path { path in
            path.addLines(points.map(point))
            if closed { path.closeSubpath() }
        }
    }

    func sees(_ point: SIMD3<Double>, facing normal: SIMD3<Double>) -> Bool {
        simd_dot(rotation * normal, SIMD3(across.x, across.y, distance) - rotation * point) > 0
    }

    /// `BookProjection`'s shade for a face with `normal`, scaled by `lighting`.
    func shade(_ normal: SIMD3<Double>) -> Double {
        let turned = simd_normalize(rotation * normal)
        return 0.42 * (1 - max(0, simd_dot(turned, light))) * lighting
    }

    /// A soft specular highlight, for rounded edges that catch the light.
    func gloss(_ normal: SIMD3<Double>) -> Double {
        let turned = simd_normalize(rotation * normal)
        return 0.3 * pow(max(0, simd_dot(turned, halfway)), 16) * lighting
    }

    func transform(origin: SIMD3<Double>, u: SIMD3<Double>, v: SIMD3<Double>, size: CGSize)
        -> ProjectionTransform
    {
        BookProjection.homography(
            origin: turned(origin, point: true), u: turned(u, point: false) / Double(size.width),
            v: turned(v, point: false) / Double(size.height), distance: distance, offset: offset)
    }
}

/// The colors down a cover's spine-side edge, head to tail, for `BoundBook`'s fold.
enum CoverEdge {
    /// Averages the art 2 to 4 percent in from the left edge, past the frame lines that scans
    /// often carry at the very edge, in 48 rows, and softens them along the height. It redraws
    /// the cover once at 50 by 48 pixels; an unreadable image gives no colors.
    nonisolated static func colors(of image: CGImage) -> [ColorValue] {
        let (width, rows) = (50, 48)
        var pixels = [UInt8](repeating: 0, count: width * rows * 4)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: rows, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: rows))
            return true
        }
        guard drew else { return [] }
        // The bitmap's first row is the image's top, the head.
        let column = (0..<rows)
            .map { row in
                let offset = (row * width + 1) * 4
                return SIMD3(
                    Double(pixels[offset]), Double(pixels[offset + 1]), Double(pixels[offset + 2]))
            }
        let weights: [Double] = [1, 4, 6, 4, 1]
        return (0..<rows)
            .map { row in
                var sum = SIMD3<Double>.zero
                for (index, weight) in weights.enumerated() {
                    sum += column[min(rows - 1, max(0, row + index - 2))] * weight
                }
                let color = (sum / 16).rounded(.toNearestOrAwayFromZero)
                return ColorValue(red: Int(color.x), green: Int(color.y), blue: Int(color.z))
            }
    }

    /// Holds an image's colors as its associated object.
    fileprivate final class Box: Sendable {
        let colors: [ColorValue]
        init(_ colors: [ColorValue]) { self.colors = colors }
    }

    /// The associated object's key: a unique address that nothing writes through.
    nonisolated(unsafe) fileprivate static let key = UnsafeRawPointer(
        UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))
}

extension UIImage {
    /// The colors down the cover's spine-side edge (`CoverEdge.colors(of:)`), sampled once per
    /// image and kept with it. `CoverStore` samples them as it decodes a cover, off the main
    /// actor; another image samples them where it is first drawn, which takes about a
    /// millisecond.
    nonisolated var spineEdgeColors: [ColorValue] {
        if let box = objc_getAssociatedObject(self, CoverEdge.key) as? CoverEdge.Box {
            return box.colors
        }
        let colors = cgImage.map(CoverEdge.colors(of:)) ?? []
        objc_setAssociatedObject(
            self, CoverEdge.key, CoverEdge.Box(colors), .OBJC_ASSOCIATION_RETAIN)
        return colors
    }
}

extension ColorValue {
    /// The color under a black overlay of opacity `shade`.
    fileprivate func shaded(_ shade: Double) -> Color {
        let light = 1 - min(1, max(0, shade))
        return Color(
            red: Double(red) / 255 * light, green: Double(green) / 255 * light,
            blue: Double(blue) / 255 * light)
    }
}

/// Caches one rasterized spine image per book so curved-spine strips slice it with zero-copy
/// `CGImage.cropping(to:)` during pull-out flight and interactive book turns.
@MainActor
private enum SpineSliceCache {
    /// Everything the image shows: the book's text, its look, its cover's edge, and its size.
    private final class Key: NSObject {
        let book: CloudBook
        let look: SpineLook
        let edge: [ColorValue]
        let numbers: [Int]

        init(
            book: CloudBook, look: SpineLook, ratio: CGFloat, lighting: Double,
            edge: [ColorValue], scale: CGFloat
        ) {
            self.book = book
            self.look = look
            self.edge = edge
            numbers = [Double(ratio) * 1000, lighting * 20, Double(scale) * 10]
                .map { Int($0.rounded()) }
        }

        override var hash: Int { book.id.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? Key else { return false }
            return numbers == other.numbers && look == other.look && edge == other.edge
                && book == other.book
        }
    }

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private static let cache: NSCache<Key, Entry> = {
        let c = NSCache<Key, Entry>()
        c.countLimit = 16
        return c
    }()

    static func image(
        book: CloudBook, look: SpineLook, thicknessRatio: CGFloat, lighting: Double,
        spineReach: Double, edge: [ColorValue], scale: CGFloat
    ) -> CGImage? {
        let key = Key(
            book: book, look: look, ratio: thicknessRatio, lighting: lighting, edge: edge,
            scale: scale)
        if let hit = cache.object(forKey: key) { return hit.image }
        let refHeight: CGFloat = 440
        let size = CGSize(width: refHeight, height: refHeight * thicknessRatio)
        let view =
            BoundBook.spineFace(
                book: book, look: look, size: size, lighting: lighting,
                spineReach: spineReach * Double(refHeight), edge: edge
            )
            .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = max(2, scale)
        renderer.isOpaque = true
        guard let cg = renderer.cgImage else { return nil }
        cache.setObject(Entry(cg), forKey: key)
        return cg
    }

    static func crop(_ image: CGImage, vStart: Double, vEnd: Double) -> CGImage? {
        let h = Double(image.height)
        let y0 = max(0, min(h - 1, floor(vStart * h)))
        let y1 = max(y0 + 1, min(h, ceil(vEnd * h)))
        return image.cropping(to: CGRect(x: 0, y: y0, width: Double(image.width), height: y1 - y0))
    }
}
