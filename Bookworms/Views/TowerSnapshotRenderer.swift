import RealityKit
import SwiftUI

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// Renders the Tall Stack share image: a time frame's books in one tower (`BookTower`) on the
/// desk under the lamp, seen from a low camera, with a tape measure hooked over the top book, a
/// worm at the base, and a loupe that magnifies the newest books.
///
/// It renders as `PileSnapshotRenderer` does, offscreen in a `RealityRenderer`, and takes turns
/// with it (`PileSnapshotRenderer.claim()`), with the same books, spine designs, and lamp.
/// RealityKit draws the scene over a clear background, and SwiftUI draws it over the share
/// theme's backdrop (`ShareTheme`), under the headline.
@MainActor
enum TowerSnapshotRenderer {
    /// Renders `books`, oldest first, finished in the time frame named `title`, at the pixel
    /// size of `aspect`, with `username`'s profile link when there is one. `seed` varies each
    /// book's shift and turn. Covers face up, out of the low camera's view except on the
    /// shortest towers, so the image draws no redraw for a cover that misses the wait.
    ///
    /// - Throws: `CancellationError` when the task is cancelled, and `PileSnapshotError` when
    ///   Metal fails or the frame is blank.
    static func render(
        books: [CloudBook], title: String, aspect: ShareAspect, seed: UInt64,
        username: String? = nil, model: AppModel
    ) async throws -> UIImage {
        try await PileSnapshotRenderer.claim()
        defer { PileSnapshotRenderer.release() }
        let stage = try await TowerStage(books: books, aspect: aspect, seed: seed, model: model)
        defer { stage.renderer.entities.removeAll() }
        let frames = try await stage.renderStill()
        let renderer = ImageRenderer(
            content: TowerSnapshotCard(
                tower: frames.tower, loupe: frames.loupe, facts: stage.facts(title: title),
                layout: stage.layout, theme: stage.theme, topPoint: stage.topPoint,
                showsCredit: false, username: username))
        renderer.scale = 1
        renderer.isOpaque = true
        guard let image = renderer.uiImage else { throw PileSnapshotError.drawingFailed }
        return image
    }
}

/// What the headline says: the time frame, the height in the reader's units, and the count.
struct TowerFacts {
    let title: String
    let height: String
    let count: Int
    let pages: Int
    /// How the tower compares with the figure beside it, such as "Taller than a windmill", or
    /// nothing without a figure.
    let comparison: String?
}

/// The tower's scene, cameras, and frames, for a still image or a clip.
@MainActor
final class TowerStage {
    let tower: BookTower
    private(set) var layout: TowerLayout
    let scene: BookPileScene
    let renderer: RealityRenderer
    let theme: ShareTheme
    let props: TowerProps
    /// What stands beside the tower at true scale, if the tower is tall enough for one.
    let figure: TowerFigure?
    /// Points that bound the props and the figure, which the still's camera frames with the
    /// books.
    let extent: [SIMD3<Float>]
    /// The books' bodies, bottom up.
    let books: [ModelEntity]
    /// The camera that frames the tower in `layout.towerRect`.
    let camera: TowerCamera
    /// The camera of the loupe, or `nil` when every spine reads without one.
    let loupeCamera: TowerCamera?
    private let loupeEntity = PerspectiveCamera()
    let target: FrameTarget
    let loupeTarget: FrameTarget?

    /// The lamp, which differs from the Desk's on purpose. Its color is about 3,600 K, more
    /// neutral than the Desk's 2,700 K bulb, so the spines' colors read truer down the tall
    /// tower. It hangs in front of the tower, about 23 degrees up, not high above it: every
    /// spine faces the camera, and a lamp overhead lights the top of each spine's round and
    /// leaves its underside dark, which makes thick books look swollen. It is dimmer, with a
    /// brighter room, so the light from the front doesn't flatten the figure beside the tower.
    static let lamp = DeskStage.Lamp(
        color: UIColor(red: 1, green: 0.88, blue: 0.76, alpha: 1), offset: [0.8, 1.8, 4.2],
        brightness: 0.6, roomBoost: 0.7)

    init(books: [CloudBook], aspect: ShareAspect, seed: UInt64, model: AppModel) async throws {
        let shown = BookTower.shown(books)
        let scene = BookPileScene(textureScale: shown.count <= 60 ? 2 : 1)
        await scene.prepareStill(shown, model: model)
        try Task.checkCancellation()
        let tower = BookTower(books: books, seed: seed) {
            scene.shape(of: $0.id) ?? BookShape(of: $0, coverAspect: 2 / 3)
        }
        self.tower = tower
        self.scene = scene
        theme = ShareTheme(looks: shown.map(model.look(for:)))
        let height = tower.stackHeight
        props = TowerProps(tower: tower)
        let readerMeters = ReaderHeight.meters
        var figure = TowerFigure.closest(to: tower.meters, readerMeters: readerMeters)
        #if DEBUG
            // `-BookwormsTowerFigure <name>` stands that figure beside any tower, for checking
            // every model with one library.
            if let name = UserDefaults.standard.string(forKey: "BookwormsTowerFigure") {
                figure = TowerFigure.ladder(readerMeters: readerMeters).first { $0.name == name }
            }
        #endif
        var extent = props.extent
        var figureEntity: Entity?
        if let figure {
            var face: UIImage?
            if figure.isReader, let url = model.social.owner?.avatarURL {
                face = await model.covers.image(at: [url], maximumPixelSize: 400)
            }
            // The drawn tower can leave books out (`BookTower.shown`), so the figure shrinks
            // with it and keeps the proportion between their real heights.
            figureEntity = await figure.entity(
                height: height * figure.meters / max(tower.meters, 0.001),
                left: (props.extent.map(\.x).max() ?? 0) + 0.3, face: face)
        }
        // A figure whose model can't load goes unnamed, so the line keeps the counts.
        self.figure = figureEntity == nil ? nil : figure
        if let figureEntity {
            let bounds = figureEntity.visualBounds(relativeTo: nil)
            extent += [
                bounds.min, bounds.max, [bounds.min.x, 0, bounds.max.z],
                [bounds.max.x, bounds.max.y, bounds.min.z],
            ]
        }
        self.extent = extent
        // The lamp's pool covers the tower and the figure beside it.
        let left = extent.map(\.x).min() ?? 0
        let right = extent.map(\.x).max() ?? 0
        let top = max(height, extent.map(\.y).max() ?? 0)
        let span = max(right - left, top)
        await scene.light(
            pool: [(left + right) / 2, top / 2, 0], radius: max(span * 0.6, 3),
            lamp: TowerStage.lamp)
        try Task.checkCancellation()
        self.books = scene.place(
            tower.slots.map { PileSlot(book: $0.book, transform: $0.transform) }, mode: .static)
        scene.addLit(props.root)
        if let figureEntity { scene.addLit(figureEntity) }

        var layout = TowerLayout(aspect: aspect, hasLoupe: false)
        let size = aspect.size
        let framed = tower.corners + extent
        let eyeHeight = max(0.8, height * 0.45)
        var camera = TowerCamera.framing(framed, eyeHeight: eyeHeight, in: layout.towerRect, of: size)
        // The headline sits above whichever is shorter, the tower or the figure, so the taller
        // one takes the image's whole height. A point that far above the shorter one holds the
        // room for it.
        let towerMiddle =
            ((tower.corners.map(\.x).min() ?? 0) + (tower.corners.map(\.x).max() ?? 0)) / 2
        let figureBounds = figureEntity?.visualBounds(relativeTo: nil)
        for _ in 0..<3 {
            let unit = abs(
                camera.pixel(of: [0, 1, 0], in: size).y - camera.pixel(of: .zero, in: size).y)
            let lift = Float((layout.headlineRect.height + 40) / max(unit, 0.001))
            var room: SIMD3<Float> = [towerMiddle, height + lift, 0]
            if let figureBounds, figureBounds.max.y < height {
                room = [figureBounds.center.x, figureBounds.max.y + lift, 0]
            }
            camera = TowerCamera.framing(
                framed + [room], eyeHeight: eyeHeight, in: layout.towerRect, of: size)
        }
        self.camera = camera
        // Spines thinner than this many pixels read as bands, so a loupe carries the titles.
        let unit = abs(
            camera.pixel(of: [0, 1, 0], in: size).y - camera.pixel(of: .zero, in: size).y)
        layout = TowerLayout(
            aspect: aspect,
            hasLoupe: unit * CGFloat(height) / CGFloat(max(tower.slots.count, 1)) < 20)
        self.layout = layout
        scene.look(from: camera.transform, aspect: Float(size.width / size.height))
        // The clip's camera backs away and rises to look down on the fallen books, which spread
        // about as far as the tower stood tall; four times the still's farthest point leaves
        // room for that.
        let eye = camera.eye
        let farthest = framed.map { simd_distance($0, eye) }.max() ?? 0
        scene.see(upTo: farthest * 4)
        target = try FrameTarget(width: Int(size.width), height: Int(size.height))
        if layout.hasLoupe {
            let loupe = CGRect(
                x: 0, y: 0, width: layout.loupeRenderSide, height: layout.loupeRenderSide)
            let top = tower.slots.suffix(TowerLayout.loupeBooks)
            let corners = top.flatMap(\.corners)
            let middle = corners.reduce(SIMD3<Float>.zero, +) / Float(max(corners.count, 1))
            let square = CGSize(width: loupe.width, height: loupe.height)
            loupeCamera = TowerCamera.framing(
                corners, eyeHeight: middle.y + 0.3,
                in: CGRect(origin: .zero, size: square)
                    .insetBy(dx: loupe.width * 0.12, dy: loupe.height * 0.12),
                of: square, standsOnBottom: false)
            loupeTarget = try FrameTarget(width: Int(loupe.width), height: Int(loupe.height))
            loupeEntity.camera = scene.camera.camera
            scene.root.addChild(loupeEntity)
        } else {
            loupeCamera = nil
            loupeTarget = nil
        }

        renderer = try RealityRenderer()
        renderer.entities.append(scene.root)
        renderer.activeCamera = scene.camera
        renderer.cameraSettings.antialiasing = .multisample4X
        renderer.cameraSettings.isToneMappingEnabled = true
        renderer.cameraSettings.colorBackground = .color(CGColor(gray: 0, alpha: 0))
    }

    /// The headline's facts for the time frame `title`, in the reader's units.
    func facts(title: String) -> TowerFacts {
        TowerFacts(
            title: title, height: BookTower.heightText(tower.height), count: tower.count,
            pages: tower.pages, comparison: figure?.comparison(to: tower.meters))
    }

    /// Renders the tower and the loupe once.
    func renderStill() async throws -> (tower: CGImage, loupe: CGImage?) {
        for _ in 0..<3 { try renderer.update(1.0 / 60) }
        let tower = try await frame(target, from: scene.camera, value: 1)
        layout.fit(around: tower, headlineLength: 14 + BookTower.heightText(self.tower.height).count)
        var loupe: CGImage?
        if let loupeTarget, let loupeCamera {
            loupeEntity.transform = loupeCamera.transform
            loupe = try await frame(loupeTarget, from: loupeEntity, value: 2)
        }
        return (tower, loupe)
    }

    /// Renders one frame through `camera` into `target`, and copies it into an image with
    /// premultiplied alpha.
    ///
    /// - Throws: `PileSnapshotError` when the frame is blank.
    private func frame(_ target: FrameTarget, from camera: Entity, value: UInt64) async throws
        -> CGImage
    {
        renderer.activeCamera = camera
        defer { renderer.activeCamera = scene.camera }
        try renderer.updateAndRender(
            deltaTime: 1.0 / 60, cameraOutput: target.output,
            actionsAfterRender: [.signal(target.event, value: value)])
        try await target.read(after: value, before: .now + .seconds(10))
        return try target.image(alpha: true)
    }

    /// Where the top book's tail end shows in the image, in pixels, which the loupe's line
    /// points at.
    var topPoint: CGPoint {
        let end = tower.slots.last.flatMap { $0.corners.map(\.x).max() } ?? 0
        return camera.pixel(of: [end, tower.stackHeight, 0], in: layout.aspect.size)
    }
}

/// Where a Tall Stack image puts its headline, its tower, and its loupe.
struct TowerLayout: Equatable {
    /// How many of the newest books the loupe magnifies.
    static let loupeBooks = 4
    /// The most books a tower stacks without a loupe: up to about this many, a Story image
    /// letters every spine at least as large as the loupe does.
    static let loupeThreshold = 16

    let aspect: ShareAspect
    /// The headline's type size, which shrinks until the headline fits beside the scene.
    private(set) var titleSize: CGFloat
    let hasLoupe: Bool
    /// Where the headline and the line under it draw: the top of the image until
    /// `fit(around:headlineLength:)` finds the room the rendered scene leaves.
    private(set) var headlineRect: CGRect
    /// The loupe's square, or `nil` without a loupe or without room for one.
    private(set) var loupeRect: CGRect?

    init(aspect: ShareAspect, hasLoupe: Bool) {
        self.aspect = aspect
        self.hasLoupe = hasLoupe
        titleSize = aspect == .story ? 104 : 84
        headlineRect = CGRect(
            x: aspect.insets.leading, y: aspect.insets.top,
            width: aspect.size.width - 2 * aspect.insets.leading,
            height: Self.headlineHeight(titleSize))
    }

    /// Two lines of the headline and the line under it.
    private static func headlineHeight(_ titleSize: CGFloat) -> CGFloat { titleSize * 2.3 + 60 }

    /// The side of the loupe's render, in pixels.
    var loupeRenderSide: CGFloat { (aspect.size.width * 0.38).rounded() }

    /// The part of the image the tower, the tape, the worm, and the figure are framed in: all
    /// of it inside the margins. The headline fits into the room they leave.
    var towerRect: CGRect {
        let size = aspect.size
        return CGRect(
            x: aspect.insets.leading, y: aspect.insets.top,
            width: size.width - 2 * aspect.insets.leading,
            height: size.height - aspect.insets.bottom - aspect.insets.top)
    }

    /// Puts the headline, and the loupe when there is one, where `scene`, the rendered tower
    /// over a clear background, leaves room: the headline as large and as high as it fits, a
    /// line of about `headlineLength` characters broken in two, and the loupe in the largest
    /// empty square left.
    mutating func fit(around scene: CGImage, headlineLength: Int) {
        let cell = 12
        let columns = scene.width / cell
        let rows = scene.height / cell
        guard
            let context = CGContext(
                data: nil, width: columns, height: rows, bitsPerComponent: 8,
                bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        context.interpolationQuality = .high
        context.draw(scene, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        guard let data = context.data else { return }
        let bytes = data.bindMemory(to: UInt8.self, capacity: columns * rows * 4)
        var drawn = [Bool](repeating: false, count: columns * rows)
        for index in 0..<(columns * rows) where bytes[index * 4 + 3] > 10 { drawn[index] = true }
        // Two cells of air around everything drawn.
        var taken = drawn
        for row in 0..<rows {
            for column in 0..<columns where drawn[row * columns + column] {
                for y in max(0, row - 2)...min(rows - 1, row + 2) {
                    for x in max(0, column - 2)...min(columns - 1, column + 2) {
                        taken[y * columns + x] = true
                    }
                }
            }
        }
        let insets = aspect.insets
        let firstColumn = Int(insets.leading) / cell
        let lastColumn = columns - 1 - Int(insets.trailing) / cell
        let firstRow = Int(insets.top) / cell
        let lastRow = rows - 1 - Int(insets.bottom) / cell

        search: for size in stride(from: titleSize, through: 56, by: -8) {
            let height = Self.headlineHeight(size)
            let needed = (CGFloat(headlineLength) / 2 + 2) * 0.36 * size
            let span = Int((height / CGFloat(cell)).rounded(.up))
            guard firstRow + span <= lastRow else { continue }
            for top in firstRow...(lastRow - span) {
                var best = (start: 0, length: 0)
                var run = 0
                for column in firstColumn...lastColumn {
                    let isFree = (top..<(top + span)).allSatisfy { !taken[$0 * columns + column] }
                    run = isFree ? run + 1 : 0
                    if run > best.length { best = (column - run + 1, run) }
                }
                if CGFloat(best.length * cell) >= needed {
                    titleSize = size
                    headlineRect = CGRect(
                        x: CGFloat(best.start * cell), y: CGFloat(top * cell),
                        width: min(CGFloat(best.length * cell), max(needed * 1.5, size * 8.5)),
                        height: height)
                    break search
                }
            }
        }
        guard hasLoupe else { return }
        let headline = headlineRect.insetBy(dx: -24, dy: -24)
        for row in 0..<rows {
            for column in 0..<columns
            where headline.contains(CGPoint(x: column * cell, y: row * cell)) {
                taken[row * columns + column] = true
            }
        }
        // The largest empty square, by the squares that end at each cell.
        var sides = [Int](repeating: 0, count: columns * rows)
        var best = (side: 0, row: 0, column: 0)
        for row in firstRow...lastRow {
            for column in (firstColumn / 2)...(lastColumn + firstColumn / 2)
            where !taken[row * columns + column] {
                let above = row > firstRow ? sides[(row - 1) * columns + column] : 0
                let before = column > firstColumn / 2 ? sides[row * columns + column - 1] : 0
                let corner =
                    row > firstRow && column > firstColumn / 2
                    ? sides[(row - 1) * columns + column - 1] : 0
                let side = min(above, before, corner) + 1
                sides[row * columns + column] = side
                if side > best.side { best = (side, row, column) }
            }
        }
        let found = CGFloat(best.side * cell)
        let side = min(found, aspect.size.width * 0.38)
        guard side >= aspect.size.width * 0.24 else { return }
        loupeRect = CGRect(
            x: CGFloat((best.column + 1) * cell) - found / 2 - side / 2,
            y: CGFloat((best.row + 1) * cell) - found / 2 - side / 2, width: side, height: side)
    }
}

/// A camera at a fixed eye height that looks at a target, with the pile's field of view.
struct TowerCamera: Equatable {
    var eye: SIMD3<Float>
    var target: SIMD3<Float>

    var rotation: simd_quatf {
        let back = simd_normalize(eye - target)
        let right = simd_normalize(simd_cross([0, 1, 0], back))
        let up = simd_cross(back, right)
        return simd_quatf(simd_float3x3(columns: (right, up, back)))
    }

    var transform: Transform { Transform(rotation: rotation, translation: eye) }

    /// Where `point` appears in normalized device coordinates, as `PileCamera.project` maps it.
    func project(_ point: SIMD3<Float>, aspect: Float) -> SIMD2<Float> {
        let local = rotation.inverse.act(point - eye)
        return SIMD2(local.x / aspect, local.y) / (-local.z * tan(PileCamera.fieldOfView / 2))
    }

    /// Where `point` appears in an image of `size`, in pixels from the top left.
    func pixel(of point: SIMD3<Float>, in size: CGSize) -> CGPoint {
        let ndc = project(point, aspect: Float(size.width / size.height))
        return CGPoint(
            x: CGFloat(ndc.x + 1) / 2 * size.width, y: CGFloat(1 - ndc.y) / 2 * size.height)
    }

    /// A camera at `eyeHeight` that frames `points` to fill as much of `rect`, in the pixels of
    /// an image of `size`, as they can while staying inside it.
    ///
    /// Each pass moves the eye nearer or farther by how much the points over- or underfill
    /// `rect`, and slides the target to center them, as `PileCamera.framing` slides its
    /// target. With `standsOnBottom`, the points sit on the rect's bottom instead of in its
    /// middle, so a short, wide tower leaves its spare room above it, under the headline,
    /// rather than an empty floor below. The eye keeps its height, so the camera looks up at a
    /// tall tower.
    static func framing(
        _ points: [SIMD3<Float>], eyeHeight: Float, in rect: CGRect, of size: CGSize,
        standsOnBottom: Bool = true
    ) -> TowerCamera {
        let aspect = Float(size.width / size.height)
        let low = SIMD2(
            Float(2 * rect.minX / size.width - 1), Float(1 - 2 * rect.maxY / size.height))
        let high = SIMD2(
            Float(2 * rect.maxX / size.width - 1), Float(1 - 2 * rect.minY / size.height))
        guard let first = points.first else {
            return TowerCamera(eye: [0, eyeHeight, 10], target: .zero)
        }
        let least = points.reduce(first, pointwiseMin)
        let most = points.reduce(first, pointwiseMax)
        let middle = (least + most) / 2
        var distance = max(most.y - least.y, most.x - least.x) * 2 + 4
        var camera = TowerCamera(
            eye: [middle.x, eyeHeight, most.z + distance], target: [middle.x, middle.y, middle.z])
        for _ in 0..<24 {
            let projected = points.map { camera.project($0, aspect: aspect) }
            let lowest = projected.reduce(projected[0], pointwiseMin)
            let highest = projected.reduce(projected[0], pointwiseMax)
            let fill = ((highest - lowest) / (high - low)).max()
            let centering = (lowest + highest - low - high) / 2
            let offset = SIMD2(centering.x, standsOnBottom ? lowest.y - low.y : centering.y)
            let reach = simd_distance(camera.eye, camera.target) * tan(PileCamera.fieldOfView / 2)
            camera.target.x += offset.x * reach * aspect
            camera.target.y += offset.y * reach
            distance = max(distance * fill / 0.97, 1)
            camera.eye = [camera.target.x, eyeHeight, middle.z + distance]
        }
        return camera
    }
}

/// The tape measure and the worm beside the tower, sized to it.
@MainActor
struct TowerProps {
    let root = Entity()
    /// The points that bound the tape's case and the worm, for framing. The tape's blade
    /// reaches no higher than the tower, and a clip retracts it.
    let extent: [SIMD3<Float>]
    /// Where the tape's hook ends over the top book, in x.
    let hookEnd: Float
    /// The tape's blade, which a clip retracts into its case.
    let blade: ModelEntity
    let hook: ModelEntity
    /// The height of the case's slot, where the blade leaves the case.
    let slotHeight: Float

    /// The tape's yellow.
    private static let yellow = UIColor(red: 0.98, green: 0.8, blue: 0.2, alpha: 1)
    /// The end hook's steel.
    private static let steel = UIColor(white: 0.78, alpha: 1)
    /// The case's rubber body.
    private static let rubber = UIColor(white: 0.12, alpha: 1)

    init(tower: BookTower) {
        let height = tower.stackHeight
        // Props grow with a tall tower so they stay visible in the frame, from life size at a
        // meter.
        let scale = min(max(height / 10, 1), 3)
        let corners = tower.corners
        let left = corners.map(\.x).min() ?? -1.2
        let right = corners.map(\.x).max() ?? 1.2

        // The blade hangs plumb beside the tower, clear of every book's shift, not leaning on
        // it, and its hook reaches over the top book's head end.
        let topLeft =
            tower.slots.last.flatMap { $0.corners.map(\.x).min() } ?? left
        let bladeWidth: Float = 0.19 * scale
        // Beside the spines, whose faces stand near z = 0, so the hook lies on the top book's
        // near corner.
        let tapeZ = -bladeWidth * 0.7
        let bladeX = left - 0.07 * scale - bladeWidth / 2
        // A short tower gets a smaller case, at most 60 percent of its height, so the blade
        // still rises from the case's slot to the hook over the top book.
        let caseSize = SIMD3<Float>(0.75, 0.75, 0.38) * min(scale, height * 0.8)
        // The case stands on its back end, so its slot faces up and the blade leaves its top.
        slotHeight = caseSize.y * 0.97
        let length = height - slotHeight
        blade = ModelEntity(
            mesh: Self.bladeMesh(width: bladeWidth), materials: [Self.bladeMaterial()])
        // The blade's mesh is one unit tall, scaled to its length, so a clip can retract it.
        blade.scale = [1, length, 1]
        blade.position = [bladeX, slotHeight + length / 2, tapeZ]
        Self.setLength(length, of: blade)
        // The end hook: a thin steel tab that rests on the top book.
        hookEnd = topLeft + 0.2
        let hookStart = bladeX - bladeWidth / 2
        let hookLength = hookEnd - hookStart
        hook = ModelEntity(
            mesh: .generateBox(
                width: hookLength, height: 0.028 * scale, depth: bladeWidth * 0.8),
            materials: [BookFactory.surface(nil, tint: Self.steel, roughness: 0.3, specular: 0.8)])
        hook.position = [hookStart + hookLength / 2, height + 0.014 * scale, tapeZ]
        // A yellow body with a rubber grip around its edge, a hub, and a lock.
        let tapeCase = ModelEntity(
            mesh: .generateBox(size: caseSize, cornerRadius: caseSize.x * 0.26),
            materials: [BookFactory.surface(nil, tint: Self.yellow, roughness: 0.5, specular: 0.3)])
        tapeCase.position = [bladeX - caseSize.x * 0.26, caseSize.y / 2, tapeZ]
        let sides = ModelEntity(
            mesh: .generateBox(
                size: [caseSize.x * 1.04, caseSize.y * 1.04, caseSize.z * 0.55],
                cornerRadius: caseSize.x * 0.27),
            materials: [BookFactory.surface(nil, tint: Self.rubber, roughness: 0.75)])
        tapeCase.addChild(sides)
        let hub = ModelEntity(
            mesh: .generateCylinder(height: caseSize.z * 1.06, radius: caseSize.x * 0.2),
            materials: [BookFactory.surface(nil, tint: Self.rubber, roughness: 0.5, specular: 0.5)])
        hub.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        tapeCase.addChild(hub)
        let lock = ModelEntity(
            mesh: .generateBox(
                size: [caseSize.x * 0.3, caseSize.y * 0.12, caseSize.z * 1.1],
                cornerRadius: caseSize.x * 0.04),
            materials: [BookFactory.surface(nil, tint: Self.rubber, roughness: 0.6)])
        lock.position = [-caseSize.x * 0.08, caseSize.y * 0.36, 0]
        tapeCase.addChild(lock)
        // The mouth the blade leaves the case by.
        let mouth = ModelEntity(
            mesh: .generateBox(
                size: [bladeWidth * 1.5, caseSize.y * 0.1, caseSize.z * 0.6],
                cornerRadius: caseSize.y * 0.02),
            materials: [BookFactory.surface(nil, tint: Self.rubber, roughness: 0.6)])
        mouth.position = [caseSize.x * 0.26, caseSize.y * 0.5, 0]
        tapeCase.addChild(mouth)
        for part in [sides, hub, lock, mouth] {
            part.components.set(GroundingShadowComponent(castsShadow: true))
        }

        let wormHeight = 1.8 * scale
        let worm = TowerWorm.make(height: wormHeight)
        let wormX = right + (TowerWorm.reach.left * wormHeight + 0.05 * scale)
        worm.position = [wormX, 0, 0]
        for entity in [blade, hook, tapeCase, worm] {
            entity.components.set(GroundingShadowComponent(castsShadow: true))
            root.addChild(entity)
        }
        // A clip's tower topples toward the tape, and its books land on the case.
        let caseShape = ShapeResource.generateBox(size: caseSize)
        tapeCase.components.set(CollisionComponent(shapes: [caseShape]))
        tapeCase.components.set(PhysicsBodyComponent(shapes: [caseShape], mass: 0, mode: .static))
        let caseLeft = tapeCase.position.x - caseSize.x / 2
        extent = [
            [caseLeft, 0, caseSize.z / 2], [caseLeft, caseSize.y, -caseSize.z / 2],
            [
                wormX + TowerWorm.reach.right * wormHeight, 0,
                worm.position.z + TowerWorm.reach.front * wormHeight,
            ],
            [wormX + TowerWorm.reach.right * wormHeight, wormHeight, worm.position.z],
        ]
    }

    /// A strip one unit long and `width` wide that faces the camera, cupped across its width
    /// as a steel blade is, with its edges forward.
    private static func bladeMesh(width: Float) -> MeshResource {
        let steps = 6
        let cup = width * 0.12
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var coordinates: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        for row in 0...1 {
            for step in 0...steps {
                let across = Float(step) / Float(steps)
                let bend = 2 * across - 1
                positions.append([(across - 0.5) * width, Float(row) - 0.5, cup * (bend * bend - 1)])
                normals.append(simd_normalize([-4 * cup * bend / width, 0, 1]))
                coordinates.append([across, Float(row)])
            }
        }
        for step in 0..<UInt32(steps) {
            let above = step + UInt32(steps) + 1
            indices += [step, step + 1, above + 1, step, above + 1, above]
        }
        var descriptor = MeshDescriptor(name: "blade")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.normals = MeshBuffers.Normals(normals)
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(coordinates)
        descriptor.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [descriptor]))
            ?? .generateBox(width: width, height: 1, depth: 0.004)
    }

    /// Yellow tape with ticks along both edges: every half centimeter, longer every
    /// centimeter and every 5, and a line across every 10. One tile of the texture spans a
    /// decimeter.
    private static func bladeMaterial() -> PhysicallyBasedMaterial {
        let width = 96
        let height = 960
        var texture: TextureResource?
        if let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        {
            context.setFillColor(yellow.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(UIColor(white: 0.08, alpha: 1).cgColor)
            for half in 0..<20 {
                let y = CGFloat(half * height / 20)
                let reach: CGFloat =
                    half == 0 ? 0.5 : half == 10 ? 0.34 : half.isMultiple(of: 2) ? 0.18 : 0
                let thickness: CGFloat = half == 0 ? 22 : 14
                let run = CGFloat(width) * reach
                context.fill(CGRect(x: 0, y: y, width: run, height: thickness))
                context.fill(CGRect(x: CGFloat(width) - run, y: y, width: run, height: thickness))
            }
            if let image = context.makeImage() {
                texture = try? TextureResource(image: image, options: .init(semantic: .color))
            }
        }
        var material = BookFactory.surface(texture, roughness: 0.45, specular: 0.3)
        if let texture {
            material.baseColor.texture = .init(texture, sampler: BookFactory.repeatingSampler())
        }
        material.faceCulling = .none
        return material
    }

    /// Repeats the blade's ticks along `length` units of tape.
    static func setLength(_ length: Float, of blade: ModelEntity) {
        guard var model = blade.model,
            var material = model.materials.first as? PhysicallyBasedMaterial
        else { return }
        material.textureCoordinateTransform = .init(scale: [1, max(length, 0.01)])
        model.materials = [material]
        blade.model = model
    }
}

/// The Tall Stack image: the headline over the share theme's backdrop, the rendered tower, and
/// the loupe.
struct TowerSnapshotCard: View {
    /// The rendered tower over a clear background, or `nil` for the rest alone, over a clear
    /// background, which a clip draws over each frame.
    let tower: CGImage?
    let loupe: CGImage?
    let facts: TowerFacts
    let layout: TowerLayout
    let theme: ShareTheme
    /// Where the tower's top shows, which the loupe's line points at.
    var topPoint: CGPoint?
    var showsBackdrop = true
    var showsHeadline = true
    var showsCredit = true
    var username: String?

    var body: some View {
        let size = layout.aspect.size
        ZStack(alignment: .topLeading) {
            Color.clear
            if showsBackdrop {
                LinearGradient(
                    colors: [theme.backdropLight.color, theme.backdropDark.color],
                    startPoint: .top, endPoint: .bottom)
            }
            if let tower { Image(decorative: tower, scale: 1).resizable() }
            if let loupe, let rect = layout.loupeRect {
                loupeView(loupe, in: rect)
            }
            if showsHeadline {
                headline
                    .frame(
                        width: layout.headlineRect.width, height: layout.headlineRect.height,
                        alignment: .topLeading
                    )
                    .offset(x: layout.headlineRect.minX, y: layout.headlineRect.minY)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .bottom) {
            if showsCredit { ShareCredit() }
        }
        .overlay(alignment: .bottom) {
            if let username { ShareProfileLink(username: username, aspect: layout.aspect) }
        }
        .environment(\.colorScheme, .dark)
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("My \(facts.title) is \(Text(facts.height).foregroundStyle(ShareStyle.gold)) tall")
                .font(ShareStyle.serif(layout.titleSize, .semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.5)
            Text(countLine)
                .font(ShareStyle.serif(40))
                .opacity(0.8)
        }
        .foregroundStyle(ShareStyle.cream.color)
        .shadow(color: .black.opacity(0.4), radius: 8, y: 2)
    }

    /// The comparison with the figure, or without one, the books and pages.
    private var countLine: String {
        if let comparison = facts.comparison { return comparison }
        let books = facts.count == 1 ? "1 book" : "\(facts.count.formatted()) books"
        return facts.pages > 0 ? "\(books) · \(facts.pages.formatted()) pages" : books
    }

    private func loupeView(_ loupe: CGImage, in rect: CGRect) -> some View {
        ZStack {
            if let topPoint {
                Path { path in
                    path.move(to: topPoint)
                    let reach = hypot(topPoint.x - rect.midX, topPoint.y - rect.midY)
                    path.addLine(
                        to: CGPoint(
                            x: rect.midX + (topPoint.x - rect.midX) / max(reach, 1) * rect.width / 2,
                            y: rect.midY + (topPoint.y - rect.midY) / max(reach, 1) * rect.width / 2))
                }
                .stroke(ShareStyle.cream.color.opacity(0.7), lineWidth: 3)
            }
            Image(decorative: loupe, scale: 1)
                .resizable()
                .background(theme.backdropLight.color)
                .clipShape(.circle)
                .overlay(Circle().stroke(ShareStyle.cream.color, lineWidth: 8))
                .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
        }
        .frame(width: layout.aspect.size.width, height: layout.aspect.size.height)
    }
}
