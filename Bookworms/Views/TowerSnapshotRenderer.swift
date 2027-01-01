import RealityKit
import SwiftUI

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// Renders the Tall Stack share image: a time frame's books in one tower (`BookTower`) on the
/// desk under the lamp, with a tape measure standing beside it and a worm at its base.
///
/// It renders as `PileSnapshotRenderer` does, offscreen in a `RealityRenderer`, and takes turns
/// with it (`PileSnapshotRenderer.claim()`), with the same books, spine designs, and lamp.
/// RealityKit draws the scene over a clear background, and SwiftUI draws it over the share
/// theme's backdrop (`ShareTheme`), under the headline.
@MainActor
enum TowerSnapshotRenderer {
    /// Renders `books`, oldest first, finished in the time frame named `title`, at the pixel
    /// size of `aspect`, with `username`'s profile link when there is one. `seed` varies each
    /// book's shift and turn. Covers face up, out of the camera's view except on the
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
        let facts = stage.facts(title: title)
        let still = try await stage.renderStill(facts: facts)
        let renderer = ImageRenderer(
            content: TowerSnapshotCard(
                tower: still.tower, facts: facts, layout: still.layout, theme: stage.theme,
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

    /// The comparison with the figure, or without one, the books and pages.
    var caption: String {
        if let comparison { return comparison }
        let books = count == 1 ? "1 book" : "\(count.formatted()) books"
        return pages > 0 ? "\(books) · \(pages.formatted()) pages" : books
    }

    /// The type size of the line under the headline.
    static let captionSize: CGFloat = 40

    /// The width the headline needs with its title at `size`: the longer of its two lines,
    /// broken where that is shortest, or the line under them. The height never breaks.
    func width(at size: CGFloat) -> CGFloat {
        func width(_ text: String, _ size: CGFloat, _ weight: UIFont.Weight) -> CGFloat {
            let sans = UIFont.systemFont(ofSize: size, weight: weight)
            let serif = sans.fontDescriptor.withDesign(.serif) ?? sans.fontDescriptor
            let font = CTFontCreateWithFontDescriptor(serif as CTFontDescriptor, size, nil)
            return (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        let words = ["My"] + title.split(separator: " ").map(String.init) + ["is", height, "tall"]
        let lines = (1..<words.count)
            .map { split in
                max(
                    width(words[..<split].joined(separator: " "), size, .semibold),
                    width(words[split...].joined(separator: " "), size, .semibold))
            }
        return max(lines.min() ?? 0, width(caption, Self.captionSize, .regular))
    }
}

/// The tower's scene, cameras, and frames, for a still image or a clip.
@MainActor
final class TowerStage {
    let tower: BookTower
    /// The layout before a still's render fits the headline (`renderStill(facts:)`).
    let layout: TowerLayout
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
    /// The camera that frames the tower: in `layout.towerRect`, or once a still's render finds
    /// no room for the headline, under it.
    private(set) var camera: TowerCamera
    /// The camera that frames the tower under a headline across the top (`TowerLayout.banner`).
    private let bannerCamera: TowerCamera
    let target: FrameTarget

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
        let figureBounds = figureEntity?.visualBounds(relativeTo: nil)
        if let bounds = figureBounds {
            // Only the figure's near half is framed: where the image's width would limit the
            // books' size, the figure's far side runs off the image's edge instead.
            let middle = bounds.center.x
            extent += [
                bounds.min, [middle, bounds.max.y, bounds.max.z], [bounds.min.x, 0, bounds.max.z],
                [middle, bounds.max.y, bounds.min.z],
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

        let layout = TowerLayout(aspect: aspect)
        let size = aspect.size
        let framed = tower.corners + extent
        let eyeHeight = max(0.8, height * 0.45)
        var camera = TowerCamera.framing(
            framed, eyeHeight: eyeHeight, in: layout.towerRect, of: size)
        // The headline sits above whichever is shorter, the tower or the figure, so the taller
        // one takes the image's whole height. A point above the shorter one holds room for the
        // headline at its smallest, under the top margin, so the books are as large as they
        // can be; `TowerLayout.fit` then letters it as large as the room allows.
        let towerMiddle =
            ((tower.corners.map(\.x).min() ?? 0) + (tower.corners.map(\.x).max() ?? 0)) / 2
        for _ in 0..<3 {
            let unit = abs(
                camera.pixel(of: [0, 1, 0], in: size).y - camera.pixel(of: .zero, in: size).y)
            let room =
                TowerLayout.headlineHeight(TowerLayout.smallestTitle) + 40
                + aspect.insets.top - layout.towerRect.minY
            let lift = Float(room / max(unit, 0.001))
            var above: SIMD3<Float> = [towerMiddle, height + lift, 0]
            if let figureBounds, figureBounds.max.y < height {
                above = [figureBounds.center.x, figureBounds.max.y + lift, 0]
            }
            camera = TowerCamera.framing(
                framed + [above], eyeHeight: eyeHeight, in: layout.towerRect, of: size)
        }
        self.camera = camera
        self.layout = layout
        let banner = TowerLayout.banner(aspect)
        bannerCamera = TowerCamera.framing(
            framed, eyeHeight: eyeHeight, in: banner.towerRect, of: size)
        scene.look(from: camera.transform, aspect: Float(size.width / size.height))
        // The clip's camera backs away and rises to look down on the fallen books, which spread
        // about as far as the tower stood tall; four times the still's farthest point leaves
        // room for that.
        let eye = bannerCamera.eye
        let farthest = framed.map { simd_distance($0, eye) }.max() ?? 0
        scene.see(upTo: farthest * 4)
        target = try FrameTarget(width: Int(size.width), height: Int(size.height))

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

    /// Renders the tower, as an image with premultiplied alpha, and returns it with the layout
    /// whose headline, which states `facts`, fits the room the tower leaves. When the tower
    /// and the figure leave no room, it frames them under a headline across the top instead
    /// (`TowerLayout.banner`), and renders again.
    ///
    /// - Throws: `PileSnapshotError` when the frame is blank.
    func renderStill(facts: TowerFacts) async throws -> (tower: CGImage, layout: TowerLayout) {
        for _ in 0..<3 { try renderer.update(1.0 / 60) }
        var frames: UInt64 = 0
        func shoot() async throws -> CGImage {
            frames += 1
            try renderer.updateAndRender(
                deltaTime: 1.0 / 60, cameraOutput: target.output,
                actionsAfterRender: [.signal(target.event, value: frames)])
            try await target.read(after: frames, before: .now + .seconds(10))
            return try target.image(alpha: true)
        }
        let tower = try await shoot()
        var layout = layout
        if layout.fit(around: tower, width: facts.width(at:)) { return (tower, layout) }
        camera = bannerCamera
        let size = layout.aspect.size
        scene.look(from: camera.transform, aspect: Float(size.width / size.height))
        return (try await shoot(), .banner(layout.aspect))
    }
}

/// Where a Tall Stack image puts its headline and its tower.
struct TowerLayout: Equatable {
    let aspect: ShareAspect
    /// The headline's type size, which shrinks until the headline fits beside the scene.
    private(set) var titleSize: CGFloat
    /// Where the headline and the line under it draw: the top of the image until
    /// `fit(around:width:)` finds the room the rendered scene leaves.
    private(set) var headlineRect: CGRect

    /// How far down the image the scene is framed from: just under the top edge, or for a
    /// banner, under the headline.
    private let sceneTop: CGFloat

    init(aspect: ShareAspect) {
        self.aspect = aspect
        titleSize = aspect == .story ? 104 : 84
        headlineRect = CGRect(
            x: aspect.insets.leading, y: aspect.insets.top,
            width: aspect.size.width - 2 * aspect.insets.leading,
            height: Self.headlineHeight(titleSize))
        sceneTop = 36
    }

    /// The layout for a tower and figure that leave the headline no room: the headline across
    /// the top, at a size every time frame's name fits, and the scene under it.
    static func banner(_ aspect: ShareAspect) -> TowerLayout {
        var layout = TowerLayout(aspect: aspect)
        layout.titleSize = 72
        layout.headlineRect.size.height = headlineHeight(layout.titleSize)
        return TowerLayout(layout, sceneTop: layout.headlineRect.maxY + 24)
    }

    private init(_ layout: TowerLayout, sceneTop: CGFloat) {
        aspect = layout.aspect
        titleSize = layout.titleSize
        headlineRect = layout.headlineRect
        self.sceneTop = sceneTop
    }

    /// The smallest type the headline shrinks to.
    static let smallestTitle: CGFloat = 56

    /// Two lines of the headline and the line under it.
    static func headlineHeight(_ titleSize: CGFloat) -> CGFloat { titleSize * 2.3 + 60 }

    /// The part of the image the tower, the tape, the worm, and the figure are framed in: from
    /// `sceneTop` to the bottom margin, so the taller of the tower and the figure is as large
    /// as the image allows. The headline fits into the room they leave.
    var towerRect: CGRect {
        let size = aspect.size
        return CGRect(
            x: aspect.insets.leading, y: sceneTop, width: size.width - 2 * aspect.insets.leading,
            height: size.height - aspect.insets.bottom - sceneTop)
    }

    /// Puts the headline where `scene`, the rendered tower over a clear background, leaves
    /// room in the image's upper half: as large as it fits, and at that size as high as it
    /// fits. `width` gives the width the headline needs at a type size.
    ///
    /// - Returns: `false`, and changes nothing, when even the smallest headline has no room.
    mutating func fit(around scene: CGImage, width: (CGFloat) -> CGFloat) -> Bool {
        let cell = 12
        let columns = scene.width / cell
        let rows = scene.height / cell
        guard
            let context = CGContext(
                data: nil, width: columns, height: rows, bitsPerComponent: 8,
                bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.interpolationQuality = .high
        context.draw(scene, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        guard let data = context.data else { return false }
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
        // The headline ends in the image's upper half, so it reads as a headline and a clip's
        // falling books have room under it.
        let lastRow = rows / 2

        let sizes = Array(stride(from: titleSize, to: Self.smallestTitle, by: -8))
        for size in sizes + [Self.smallestTitle] {
            let height = Self.headlineHeight(size)
            let needed = width(size)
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
                        x: CGFloat(best.start * cell), y: CGFloat(top * cell), width: needed,
                        height: height)
                    return true
                }
            }
        }
        return false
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
    /// `rect`, and slides the target, as `PileCamera.framing` slides its target, until the
    /// points sit in the rect's bottom leading corner. A short, wide tower then leaves its
    /// spare room above it, for the headline, rather than an empty floor below, and a tall one
    /// leaves its spare room on the figure's side. The eye keeps its height.
    static func framing(
        _ points: [SIMD3<Float>], eyeHeight: Float, in rect: CGRect, of size: CGSize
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
            let offset = lowest - low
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
    /// The tape's blade, which a clip retracts into its case.
    let blade: ModelEntity
    let hook: ModelEntity
    /// The height of the case's slot, where the blade leaves the case.
    let slotHeight: Float

    /// The tape's yellow.
    private static let yellow = UIColor(red: 0.98, green: 0.8, blue: 0.2, alpha: 1)
    /// The end hook's steel.
    private static let steel = UIColor(white: 0.6, alpha: 1)
    /// The case's rubber grip, hub, lock, and mouth.
    private static let rubber = UIColor(white: 0.12, alpha: 1)

    init(tower: BookTower) {
        let height = tower.stackHeight
        // Props grow with a tall tower so they stay visible in the frame, from life size at a
        // meter.
        let scale = min(max(height / 10, 1), 3)
        let corners = tower.corners
        let left = corners.map(\.x).min() ?? -1.2
        let right = corners.map(\.x).max() ?? 1.2

        // The blade stands plumb beside the tower, clear of every book's shift, not leaning on
        // it, to the height of the top book.
        let bladeWidth: Float = 0.19 * scale
        // Beside the spines, whose faces stand near z = 0.
        let tapeZ = -bladeWidth * 0.7
        let bladeX = left - 0.07 * scale - bladeWidth / 2
        // A short tower gets a smaller case, at most 60 percent of its height, so the blade
        // still rises from the case's slot to its hook.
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
        // The end hook: a short steel tab across the blade's tip, toward the tower.
        let hookStart = bladeX - bladeWidth / 2
        let hookLength = bladeWidth * 1.5
        hook = ModelEntity(
            mesh: .generateBox(
                width: hookLength, height: 0.045 * scale, depth: bladeWidth * 0.8),
            materials: [BookFactory.surface(nil, tint: Self.steel, roughness: 0.3, specular: 0.8)])
        hook.position = [hookStart + hookLength / 2, height + 0.0225 * scale, tapeZ]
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
                positions.append([
                    (across - 0.5) * width, Float(row) - 0.5, cup * (bend * bend - 1),
                ])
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

/// The Tall Stack image: the headline over the share theme's backdrop, the rendered tower.
struct TowerSnapshotCard: View {
    /// The rendered tower over a clear background, or `nil` for the rest alone, over a clear
    /// background, which a clip draws over each frame.
    let tower: CGImage?
    let facts: TowerFacts
    let layout: TowerLayout
    let theme: ShareTheme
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
            Text(facts.caption)
                .font(ShareStyle.serif(TowerFacts.captionSize))
                .opacity(0.8)
        }
        .foregroundStyle(ShareStyle.cream.color)
        .shadow(color: .black.opacity(0.4), radius: 8, y: 2)
    }

}
