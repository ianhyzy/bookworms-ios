import SwiftUI

/// A book that **Stack** or **Shelf** pulls off the shelf to show its details, as the Pile lifts
/// a book and the Apple TV's Book Wall pulls one out.
///
/// The tapped spine, the flying book, and the shelf's bars share this state. The spine hides
/// while its book is out, leaving a shadowed gap, and reports the gap's frame. The details'
/// transparent stand-in reports the frame of their book stage, the pose a drag gives their
/// book, and how far its drift moves and turns it. One value, `progress`, drives the flight, and
/// `PullOutPath` turns it into the book's place, size, and pose, so **Back** during the flight
/// reverses it from where it is.
@MainActor
@Observable
final class ShelfPullOut {
    /// The share of the opening's time after which the details start to fade in, as the book
    /// settles on the stage, so they are readable about as it lands.
    nonisolated static let textStart = 0.85

    /// The book that is out, from the tap until it is back in its place.
    private(set) var book: CloudBook?
    /// Whether the book stood upright in its place, as on **Shelf**, or lay flat, as on **Stack**.
    private(set) var upright = true
    /// Set while the flying book stands in for the spine: from the flight's first frame until the
    /// book is back in its place.
    private(set) var isOut = false
    /// The spine's place in global coordinates, which the hidden spine reports.
    var home: CGRect?
    /// How the book lies in its place, which the hidden spine reports with `home`.
    var rest = PullOutPath.Rest()
    /// Where **Stack**'s camera sits across from the book in its place (`PullOutPath.eye`),
    /// which a 3D stacked book's place reports while the book is pulled, or `nil` until it does.
    var eye: SIMD2<Double>?
    /// The frame of **Shelf**'s lamp in global coordinates, which the lamp reports. While a book
    /// is out, the flight draws the lamp over the book, so the book keeps the light its spine had.
    var lampFrame: CGRect?
    /// How strongly **Shelf**'s lamp shines (`ShelfLamp.warmth`), which the lamp reports with
    /// its frame, so the flight's lamp matches it.
    var lampWarmth = ShelfLamp.warmth
    /// The details' book stage in global coordinates, which `HostedBook.place` reports.
    var stage: CGRect?
    /// How far the details' drift moves the book from `stage` and turns it from `pose`, which
    /// `HostedBook.float` reports on every frame of the drift. Only `PullOutFloat` reads it, so
    /// a frame of the drift updates only the book's render-time transform.
    var float = Drift.Offset.zero
    /// The pose the details give their book, which `HostedBook.turn` reports.
    var pose = BookPose.resting
    /// The flight's progress: 0 with the book in its place, 1 in the details' stage.
    private(set) var progress = 0.0
    /// The book whose neighbors in **Stack** make room for it (`StackRoom`). It is set with
    /// `book` and kept after the book is back, while they close in.
    private(set) var roomID: CloudBook.ID?
    /// How far the neighbors have opened, from 0 to 1 over `StackRoom.openingDuration`, which
    /// starts with the flight. They hold the room while the book is out.
    private(set) var room = 0.0
    /// How far the neighbors have closed in, from 0 to 1 over `StackRoom.closingDuration`,
    /// which starts once the book is back in its place.
    private(set) var closing = 0.0
    /// Whether the details show: set once the book lands, and cleared by **Back**.
    private(set) var showsText = false
    /// Set by **Back**, until the book is back in its place.
    private(set) var isReturning = false
    /// Counts the returns that slid their book back into its place, for the haptic as it seats.
    private(set) var seats = 0
    /// The book that **Space** peeks at on the Mac (`peek(_:)`), while it slides partway out
    /// of its place and back.
    private(set) var peekID: CloudBook.ID?
    /// The book that the pointer eases a little way out of its place (`SpineButton`), which a
    /// pull starts from and a return ends at, so the book never snaps back into its place first.
    @ObservationIgnored private(set) var nudgedID: CloudBook.ID?
    /// When the pointer started easing `nudgedID` out, so a pull during the ease starts where
    /// the book has got to.
    @ObservationIgnored private var nudgedAt = Date.distantPast
    /// Set by the book's **Share**, so the details stay while the Share tab shows.
    @ObservationIgnored var keepsForShare = false
    /// Counts pulls and returns, so a completion from an earlier one changes nothing.
    @ObservationIgnored private var revision = 0

    /// Whether the book's details, rather than the shelf, have the screen and its bars: from the
    /// tap until **Back**.
    var showsDetails: Bool { book != nil && !isReturning }

    /// Takes `book` out of its place. The flight starts once its spine reports where it stands.
    /// Does nothing while another book is out.
    func pull(_ book: CloudBook, upright: Bool) {
        guard self.book == nil else { return }
        revision &+= 1
        home = nil
        eye = nil
        pose = .resting
        float = .zero
        progress = start(of: book.id)
        showsText = false
        isReturning = false
        roomID = book.id
        room = 0
        closing = 0
        self.upright = upright
        self.book = book
    }

    /// Slides the book with `id` partway out of its place, straight toward the reader, and back,
    /// as a peek before a pull. Does nothing while a book is out or another peek runs.
    func peek(_ id: CloudBook.ID) {
        guard book == nil, peekID == nil else { return }
        withAnimation(.smooth(duration: 0.18)) {
            peekID = id
        } completion: { [self] in
            withAnimation(.smooth(duration: 0.3)) { peekID = nil }
        }
    }

    /// Flies the book from its place to the stage, and fades the details in as it settles there.
    /// The flying book calls this when it first appears, drawn over its spine.
    func fly() {
        guard book != nil, !isOut, !isReturning else { return }
        let revision = revision
        isOut = true
        var end = 1.0
        #if DEBUG
            // Check hook: `-BookwormsPullHold <progress>` stops the flight at that progress, so
            // a screenshot shows one moment of it.
            if let hold = UserDefaults.standard.string(forKey: "BookwormsPullHold")
                .flatMap(Double.init)
            {
                end = min(1, max(0, hold))
            }
        #endif
        withAnimation(.linear(duration: StackRoom.openingDuration)) { room = 1 }
        // The flight runs along one curve in two stretches, split where the details start to
        // fade in, so the fade overlaps the book's landing.
        let settling =
            progress + (end - progress) * PullOutTiming.opening.value(at: Self.textStart)
        withAnimation(
            PullOutTiming.openingStretch(from: 0, to: Self.textStart),
            completionCriteria: .logicallyComplete
        ) {
            progress = settling
        } completion: { [self] in
            guard self.revision == revision else { return }
            withAnimation(PullOutTiming.openingStretch(from: Self.textStart, to: 1)) {
                progress = end
            }
            guard end == 1 else { return }
            withAnimation(.easeOut(duration: 0.25)) { showsText = true }
            AccessibilityNotification.ScreenChanged(nil).post()
            #if DEBUG
                // Simulator hook: `-BookwormsPileBack <seconds>` goes back that long after the
                // details appear, as it does for the Pile.
                if let delay = UserDefaults.standard.string(forKey: "BookwormsPileBack")
                    .flatMap(Double.init)
                {
                    Task {
                        try? await Task.sleep(for: .seconds(delay))
                        if self.revision == revision { putBack() }
                    }
                }
            #endif
        }
    }

    /// **Back**: fades the details out and flies the book back into its place.
    func putBack() {
        guard book != nil, !isReturning else { return }
        revision &+= 1
        let revision = revision
        // The return flies from where the drift has taken the book, and `PullOutFloat` eases out
        // the sway it turned the book by as the book leaves the stage.
        stage = stage?.offsetBy(dx: float.translation.width, dy: float.translation.height)
        float.translation = .zero
        isReturning = true
        withAnimation(.easeIn(duration: 0.2)) { showsText = false }
        withAnimation(PullOutTiming.returnAnimation, completionCriteria: .logicallyComplete) {
            progress = start(of: book?.id)
        } completion: { [self] in
            guard self.revision == revision else { return }
            close(keepingRoom: true)
            seats &+= 1
            // The neighbors snap back into place now that the book is back between them.
            withAnimation(.linear(duration: StackRoom.closingDuration)) { closing = 1 }
            AccessibilityNotification.ScreenChanged(nil).post()
        }
    }

    /// Records that the pointer started easing the book with `id` out of its place, with
    /// `PullOutPath.nudgeSpring`, or with `nil`, that it left the book.
    func nudge(_ id: CloudBook.ID?) {
        nudgedID = id
        nudgedAt = .now
    }

    /// Where the book with `id` lies in its place: eased out a little while the pointer rests on
    /// it, as far as the ease has got (`PullOutPath.nudge(after:)`).
    private func start(of id: CloudBook.ID?) -> Double {
        id != nil && id == nudgedID
            ? PullOutPath.nudge(after: Date.now.timeIntervalSince(nudgedAt)) : 0
    }

    /// Puts the book back in its place at once, without the flight, and closes its details.
    /// The neighbors close in at once too, unless `keepingRoom`.
    func close(keepingRoom: Bool = false) {
        guard book != nil else { return }
        revision &+= 1
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !keepingRoom {
                roomID = nil
                room = 0
            }
            book = nil
            isOut = false
            home = nil
            stage = nil
            float = .zero
            progress = 0
            showsText = false
            isReturning = false
        }
    }
}

/// How a pulled book's flight runs over time: the curve that takes its progress from 0 to 1 on
/// the opening, and from 1 back to 0 on the return, and how long each takes. Both curves ramp up
/// briefly and slow over about the second half, so that, with the pace of the path itself
/// (`PullOutPath`), the book moves fastest partway through its flight and then slows into the
/// landing.
enum PullOutTiming {
    static let opening = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.35, y: 0), endControlPoint: UnitPoint(x: 0.25, y: 1))
    static let openingDuration = 0.8
    static let returning = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.55, y: 0), endControlPoint: UnitPoint(x: 0.3, y: 1))
    static let returnDuration = 0.7
    /// How long the return waits for the details to start fading out.
    static let returnDelay = 0.05

    /// The part of the opening from `start` to `end`, as shares of its time, so an opening split
    /// in two keeps the curve's pace across the split.
    static func openingStretch(from start: Double, to end: Double) -> Animation {
        Animation(
            CurveStretch(
                curve: opening, start: start, end: end,
                duration: openingDuration * (end - start)))
    }

    static var returnAnimation: Animation {
        .timingCurve(returning, duration: returnDuration).delay(Self.returnDelay)
    }

    /// Animates along the part of `curve` from `start` to `end`, rescaled to run from the
    /// animation's first value to its last over `duration`.
    private struct CurveStretch: CustomAnimation {
        let curve: UnitCurve
        let start: Double
        let end: Double
        let duration: TimeInterval

        func animate<V: VectorArithmetic>(
            value: V, time: TimeInterval, context: inout AnimationContext<V>
        ) -> V? {
            guard time < duration else { return nil }
            let (from, to) = (curve.value(at: start), curve.value(at: end))
            let now = curve.value(at: start + (end - start) * time / duration)
            return value.scaled(by: (now - from) / (to - from))
        }
    }
}

/// A pulled book's flight from its place on the shelf to the details' book stage, as a function
/// of the flight's progress, in one coordinate space.
///
/// Each part of the flight runs over its own share of the progress, with its own easing:
///
/// 1. The book slides out of its place, straight toward the reader, which shows as its spine
///    growing. On **Stack**, it comes out along the way its spine faces (`slide`), so a turned
///    book also moves a little to that side, and a flat one down the screen, so it stays clear
///    of the book above, while the books above make a little room (`StackRoom`). The
///    stack draws this part itself, over the books around it (`Rest.slidesInStack`). The book
///    casts a shadow on the shelf, and the faces' shading fades in.
/// 2. Once the book is mostly out of its place, it starts to float to the stage, growing or
///    shrinking to the stage's height, and to turn from the way it lay (`Rest`) to the details'
///    pose, while a book from **Stack** stands up from lying on its back. The float gathers speed
///    as the slide slows, so the book never stops between the two. On **Stack**, the flight
///    takes over from the stack's own drawing as the float starts, and the turn waits until the
///    shelf starts to dim: the book first comes on toward the reader, lying level, and only then
///    stands up, so it never tilts across the books it has just left.
/// 3. Once the book is on its way, the shelf dims behind it.
///
/// The return retraces the same path. Progress outside 0...1 leaves the book at that end. The
/// parts ease only where they hand over to each other; `PullOutTiming` sets the flight's overall
/// pace, with its ramp up and its long slowdown into the landing.
///
/// Until the float starts, `Book3DView` lays the spine out at the carousel spine's own size, so
/// its lettering matches the spine it replaces, and a uniform scale sizes it on screen. The float
/// then moves to the details' layout size and scale.
struct PullOutPath {
    /// The book at one moment of the flight.
    struct Pose: Equatable {
        /// The center of the book's drawn bounds, as the details center their book.
        var center: CGPoint
        /// The `Book3DView` height, which sets the size its faces are laid out at.
        var height: CGFloat
        /// The scale that sizes the laid-out book on screen.
        var scale: CGFloat
        /// The `Book3DView` thickness ratio.
        var thicknessRatio: CGFloat
        var yaw: Double
        var pitch: Double
        /// The `Book3DView` camera distance and eye.
        var distance: CGFloat
        var eye: SIMD2<Double>
        /// A turn in the screen's plane, in radians: -π/2 lays an upright book on its back with
        /// its head on the left, as **Stack** shows books.
        var roll: Double
        /// `Book3DView.lighting`: `Rest.lighting` in the book's place, 0 for an unshaded spine.
        var lighting: Double
        /// `Book3DView.bindingRelief`: 0 while sliding out of the shelf or stack, growing to 1 as
        /// the book turns toward the viewer.
        var bindingRelief: Double
        /// The opacity of the book's shadow on the shelf behind it.
        var shadow: Double
        /// How far the shelf has dimmed behind the book, 0...1, which also lights the stage.
        var lift: Double
    }

    /// The progress at which the slide out of the shelf ends.
    static let pullEnd = 0.42
    /// The progress at which the float to the stage begins, with the book mostly out of its
    /// place and still sliding, and at which the flight takes over a book that slides out inside
    /// the stack (`Rest.slidesInStack`).
    static let floatStart = 0.28
    /// The progress at which a book from **Shelf** starts to turn, with its shading fully faded
    /// in. A book from **Stack** turns from `veilStart`.
    static let turnStart = 0.3
    /// The progress at which the shelf starts to dim.
    static let veilStart = 0.45
    /// How much larger a spine looks once its book has slid out toward the reader.
    static let pullScale = 1.15
    /// The progress along the slide out of the shelf that the pointer resting on a book eases
    /// it to: about 8% of the way out, which shows the spine about 1% larger.
    static let nudge = 0.06
    /// How the pointer eases a book to `nudge` and back.
    static let nudgeSpring = Spring.smooth(duration: 0.2)
    /// The most, in degrees, that the pointer resting on a book turns it to face the pointer,
    /// about the screen's vertical axis, as Delicious Library's shelf items face the cursor.
    static let pointerTurn = 2.0

    /// How far a book `width` points wide faces a pointer `x` points across it: from -1, facing
    /// its leading edge, to 1, facing its trailing edge, in tenths, so that small moves don't
    /// redraw the book.
    static func lean(atX x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return (min(max(Double(x / width) * 2 - 1, -1), 1) * 10).rounded() / 10
    }

    /// How far the pointer's ease has brought a book `elapsed` seconds after it began, so a pull
    /// that starts during the ease starts where the book is.
    static func nudge(after elapsed: TimeInterval) -> Double {
        nudgeSpring.value(target: nudge, time: max(0, elapsed))
    }
    /// The progress that a peek (`ShelfPullOut.peek(_:)`) slides a book to: halfway out.
    static let peek = 0.15
    /// The slide gathers speed out of the place over most of its share and slows only at its
    /// end, once the float carries the book, so the book's speed rises without a dip on the way
    /// out and falls without a bump on the way back.
    static let pullCurve = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.2, y: 0), endControlPoint: UnitPoint(x: 0.85, y: 1))
    /// The float gathers speed quickly as the slide slows, then keeps its pace to the stage:
    /// `PullOutTiming` slows the whole flight as it lands, and an ease here would slow the
    /// landing twice.
    static let floatCurve = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.2, y: 0), endControlPoint: UnitPoint(x: 0.6, y: 0.6))
    /// The turn eases in and, like the float, keeps its pace to the stage.
    static let turnCurve = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.4, y: 0), endControlPoint: UnitPoint(x: 0.6, y: 0.6))

    /// The spine's frame in its place.
    let home: CGRect
    /// Whether the spine stands upright, as on **Shelf**, rather than lying flat, as on **Stack**.
    let upright: Bool
    /// The details' book stage: the frame of the book's height, centered where they draw it.
    let stage: CGRect
    /// The details' pose for the book.
    let pose: BookPose
    /// The cover's width-to-height ratio (`Book3DView.aspect(of:)`).
    let aspect: CGFloat
    /// How the book lay in its place, beyond facing its spine to the reader.
    var rest = Rest()
    /// Where **Stack**'s camera sat across from the book's center as it lay, in book heights, in
    /// the upright book's frame, before the roll that lays it down (`BookProjection`). The
    /// flight moves the camera onto the book's axis as the book turns, as the details see it.
    var eye = SIMD2<Double>.zero

    /// How a book lies in its place, as turns from facing its spine to the reader, upright on
    /// **Shelf** or on its back on **Stack**. The defaults lie straight, as a flat spine.
    struct Rest: Equatable {
        /// Added to the yaw that faces the spine to the reader. Negative shows the front cover,
        /// which lies on top of a book on its back.
        var yaw = 0.0
        var pitch = 0.0
        /// `Book3DView.lighting`, 0 for a flat spine.
        var lighting = 0.0
        /// The camera's distance from the book's center, in book heights; `nil` for the
        /// details' camera (`BookProjection.standardDistance`).
        var distance: Double? = nil
        /// Whether the stack draws the book's slide out of its place itself (`slide`), among the
        /// books making room for it and under the stack's fades. The flight takes over as the
        /// float starts (`floatStart`).
        var slidesInStack = false
    }

    /// How much larger than the book's height `Book3DView` draws a book that faces its spine to
    /// the viewer, with the camera `distance` book heights from its center (`Rest.distance`):
    /// the spine lies in front of the book's center, nearer the camera. A book drawn in place of
    /// a spine shrinks by this factor to match the spine's length.
    static func spineMagnification(
        aspect: CGFloat, thicknessRatio: CGFloat, distance: Double? = nil
    ) -> CGFloat {
        BookProjection(
            width: aspect, height: 1, thickness: thicknessRatio, yaw: .pi / 2, pitch: 0,
            distance: distance
        )
        .bounds.height
    }

    func pose(at progress: Double) -> Pose {
        let turnStart = upright ? Self.turnStart : Self.veilStart
        let float = Self.phase(progress, from: Self.floatStart, to: 1, Self.floatCurve)
        let turn = Self.phase(progress, from: turnStart, to: 1, Self.turnCurve)
        let lift = Self.phase(progress, from: Self.veilStart, to: 1, .easeInOut)
        let length = upright ? home.height : home.width
        let spineRatio = (upright ? home.width : home.height) / max(1, length)
        let magnification = Self.spineMagnification(
            aspect: aspect, thicknessRatio: spineRatio, distance: rest.distance)
        // The spine-on pose nearest the details' pose, so a book the reader spun turns back the
        // short way.
        let spineYaw = .pi / 2 + 2 * .pi * ((pose.yaw - .pi / 2) / (2 * .pi)).rounded()
        // On its back, a book comes out along the way its spine faces (`slide`). Its drawn width
        // runs down the screen, and in 3D includes the top board behind its spine.
        let slide =
            upright
            ? (offset: CGSize.zero, scale: Self.pulledScale(at: progress))
            : Self.slide(
                at: progress, length: length, thickness: home.height,
                extent: BookProjection(
                    width: length * aspect, height: length, thickness: length * spineRatio,
                    yaw: spineYaw + rest.yaw, pitch: rest.pitch,
                    distance: rest.distance.map { $0 * Double(length) }
                )
                .bounds.width / magnification, rest: rest)
        let pulled = slide.scale / magnification
        let height = Self.mix(length, stage.height, float)
        // A book that slides out inside the stack shades and casts its shadow once the flight
        // takes it over.
        let outStart = rest.slidesInStack ? Self.floatStart : 0
        return Pose(
            center: CGPoint(
                x: Self.mix(home.midX + slide.offset.width, stage.midX, float),
                y: Self.mix(home.midY + slide.offset.height, stage.midY, float)),
            height: height,
            scale: Self.mix(pulled, 1, float),
            thicknessRatio: spineRatio,
            yaw: Self.mix(spineYaw + rest.yaw, pose.yaw, turn),
            pitch: Self.mix(rest.pitch, pose.pitch, turn),
            distance: height
                * Self.mix(
                    rest.distance ?? BookProjection.standardDistance,
                    BookProjection.standardDistance, turn),
            eye: eye * Double(height) * (1 - turn),
            roll: Self.mix(upright ? 0 : -.pi / 2, 0, turn),
            lighting: Self.mix(
                rest.lighting, 1,
                Self.phase(
                    progress, from: outStart,
                    to: rest.slidesInStack ? Self.veilStart : Self.turnStart, .easeInOut)),
            bindingRelief: turn,
            shadow: Self.phase(progress, from: outStart, to: outStart + Self.pullEnd, .easeInOut)
                * (1 - lift),
            lift: lift)
    }

    /// How a book on its back has moved out of its place at `progress`, as an offset from its
    /// place and a scale, both relative to how it lay. The book comes straight toward the
    /// reader along the way its spine faces: it grows by up to `pullScale` and moves a little to
    /// the side it is turned to. A book seen by the 3D stack's camera (`Rest.distance`) grows
    /// about its middle, which lies about level with the camera's eye, as a book coming straight
    /// toward that eye does. A flat book, seen straight on, also moves down the screen as it
    /// grows, so its top edge stays on the top edge of its place, clear of the book above. The
    /// stack draws either over the books around it.
    ///
    /// - Parameters:
    ///   - length: The spine's length on screen.
    ///   - thickness: The height of the book's place on screen.
    ///   - extent: How far the drawn book reaches down the screen as it lay, including a 3D
    ///     book's top board, from the bottom edge of its place up.
    static func slide(
        at progress: Double, length: CGFloat, thickness: CGFloat, extent: CGFloat, rest: Rest
    ) -> (offset: CGSize, scale: CGFloat) {
        let pull = Self.pull(at: progress)
        // Growing by `pullScale` moves the book that much nearer the camera, which sits
        // `distance` lengths away.
        let distance = rest.distance ?? BookProjection.standardDistance
        let side = -sin(rest.pitch) * distance * (pullScale - 1) * length
        let down = rest.distance == nil ? max(0, extent * (1 + pullScale) / 2 - thickness) : 0
        return (CGSize(width: side * pull, height: down * pull), pulledScale(at: progress))
    }

    /// How much larger a spine looks at `progress`, while its book slides out of its place
    /// toward the reader, up to `pullScale`.
    static func pulledScale(at progress: Double) -> CGFloat {
        1 + (pullScale - 1) * pull(at: progress)
    }

    /// How far the book has slid out of its place at `progress`, from 0 in its place to 1 once
    /// it is out.
    static func pull(at progress: Double) -> Double {
        phase(progress, from: 0, to: pullEnd, pullCurve)
    }

    /// How far `curve` has gone at `progress` through the part of the flight from `start` to
    /// `end`: 0 before it, and 1 after it.
    private static func phase(
        _ progress: Double, from start: Double, to end: Double, _ curve: UnitCurve
    ) -> Double {
        curve.value(at: min(1, max(0, (progress - start) / (end - start))))
    }

    private static func mix<T: BinaryFloatingPoint>(_ from: T, _ to: T, _ amount: Double) -> T {
        from + (to - from) * T(amount)
    }
}

/// Shows the book that `pullOut` has out, and its details, over the shelf, which VoiceOver skips
/// while the details show.
///
/// A modifier of its own, so a pull and a return update only it, not the shelf's body.
struct ShelfPullOutStage: ViewModifier {
    let pullOut: ShelfPullOut

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(pullOut.showsDetails)
            .overlay {
                if let book = pullOut.book { ShelfPullOutLayer(book: book, pullOut: pullOut) }
            }
            .onAppear { pullOut.keepsForShare = false }
            // Another tab closes the details at once, except for the book's Share, which
            // keeps them for the reader's return, as pushed details stay.
            .onDisappear { if !pullOut.keepsForShare { pullOut.close() } }
            // A light tap as the book leaves its place, and another as it seats again, as the
            // Desk's books knock. The Mac's trackpad has no impact, so it only marks the seat.
            #if os(iOS)
                .sensoryFeedback(trigger: pullOut.isOut) { _, isOut in
                    isOut ? .impact(weight: .light, intensity: 0.5) : nil
                }
                .sensoryFeedback(.impact(weight: .light, intensity: 0.5), trigger: pullOut.seats)
            #else
                .sensoryFeedback(.alignment, trigger: pullOut.seats)
            #endif
    }
}

/// Keeps the carousel from taking touches while `pullOut` has a book out, from the tap until the
/// book is back in its place, so the carousel neither scrolls the book's place away nor pulls
/// another book. A modifier of its own, for the same reason as `ShelfPullOutStage`.
struct ShelfPullOutWait: ViewModifier {
    let pullOut: ShelfPullOut

    func body(content: Content) -> some View {
        content.allowsHitTesting(pullOut.book == nil)
    }
}

/// The pulled-out book's flight and details, over the shelf.
///
/// The details join the hierarchy at the tap, hidden, since the book flies to their stand-in's
/// frame. They fade in once the book lands, and their stand-in then places, floats, and turns
/// the flying book, so the book scrolls, drifts, and turns with them. Their bottom scroll edge
/// effect stays hidden: the walnut veil already darkens the tab bar's backdrop, and an edge
/// effect that switched on as the details faded in would flip the tab bar's glass from light to
/// dark in one frame. The top edge's effect, under the bar, shows once the details' text does, so
/// text that scrolls under the bar fades into the walnut.
private struct ShelfPullOutLayer: View {
    let book: CloudBook
    let pullOut: ShelfPullOut

    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack(alignment: .leading) {
            // The library's current copy, so a new cover or design shows at once. Looked up here,
            // since the flight's host updates on every frame of a scroll or a turn.
            PullOutFlightHost(
                book: model.book(id: book.id) ?? book, pullOut: pullOut)
            BookDetailView(
                book: book,
                thicknessRatio: book.librarySpineRatio(upright: pullOut.upright),
                hostedBook: HostedBook(
                    // The return flies from the stage where **Back** found the book. On the
                    // iPhone, the bar hides then, which moves the details' layout up and would
                    // otherwise carry the book with it.
                    place: { [pullOut] in if !pullOut.isReturning { pullOut.stage = $0 } },
                    float: { [pullOut] in if !pullOut.isReturning { pullOut.float = $0 } },
                    // The return starts from the pose on screen and ignores the rest of a coast,
                    // which could otherwise carry the book past a fore-edge-on pose and flip the
                    // spine it turns back to.
                    turn: { [pullOut] in if !pullOut.isReturning { pullOut.pose = $0 } },
                    hasLanded: pullOut.showsText)
            )
            .scrollEdgeEffectHidden(for: .bottom)
            .scrollEdgeEffectHidden(!pullOut.showsText, for: .top)
            .opacity(pullOut.showsText ? 1 : 0)
            .allowsHitTesting(pullOut.showsText)
            .accessibilityHidden(!pullOut.showsText)
            // Pushed details close with VoiceOver's escape gesture through the navigation stack.
            .accessibilityAction(.escape) { pullOut.putBack() }
            // A swipe in from the leading edge goes back, as it pops pushed details.
            Color.clear
                .frame(width: 20)
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onEnded { drag in
                            let width = max(
                                drag.translation.width, drag.predictedEndTranslation.width)
                            if width > 80, drag.translation.width > abs(drag.translation.height) {
                                pullOut.putBack()
                            }
                        }
                )
                .allowsHitTesting(pullOut.showsText)
                .accessibilityHidden(true)
        }
    }
}

/// Draws the flight from the shared state. It reads the frames and pose that change as the
/// details scroll and turn, so only this view, not the details, updates for them.
private struct PullOutFlightHost: View {
    /// The library's current copy of the pulled book.
    let book: CloudBook
    let pullOut: ShelfPullOut

    @Environment(AppModel.self) private var model
    /// The view's origin in global coordinates, which the reported frames convert from.
    @State private var origin: CGPoint?
    @State private var cover: UIImage?

    var body: some View {
        Color.clear
            .overlay {
                if let origin, let home = pullOut.home {
                    let shift = CGAffineTransform(translationX: -origin.x, y: -origin.y)
                    let home = home.applying(shift)
                    // Until the details report their stage, the float keeps the book where it
                    // is, at its spine's length.
                    let length = max(home.width, home.height)
                    let stage =
                        pullOut.stage?.applying(shift)
                        ?? CGRect(x: home.midX, y: home.midY - length / 2, width: 0, height: length)
                    PullOutFlight(
                        pullOut: pullOut, book: book, look: model.look(for: book), cover: cover,
                        path: PullOutPath(
                            home: home, upright: pullOut.upright, stage: stage,
                            pose: pullOut.pose, aspect: Book3DView.aspect(of: cover),
                            rest: pullOut.rest, eye: pullOut.eye ?? .zero),
                        lamp: pullOut.upright ? pullOut.lampFrame?.applying(shift) : nil,
                        lampWarmth: pullOut.lampWarmth,
                        progress: pullOut.progress
                    )
                    .onAppear { pullOut.fly() }
                }
            }
            .onGeometryChange(for: CGPoint.self) {
                $0.frame(in: .global).origin
            } action: {
                origin = $0
            }
            .task(id: book.coverCandidates) {
                // The download is shared and finishes even when a new cover cancels this task.
                let image = await model.covers.image(for: book)
                if !Task.isCancelled { cover = image }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The book in flight, with its shadow on the shelf, the walnut veil that dims the shelf behind
/// it, the lamp's glow that the details show behind their book, and **Shelf**'s lamp over it.
///
/// SwiftUI animates `progress`, and the body samples `path` at each value, so the book follows
/// the path rather than a straight blend of its endpoints.
private struct PullOutFlight: View, Animatable {
    let pullOut: ShelfPullOut
    let book: CloudBook
    let look: SpineLook
    let cover: UIImage?
    let path: PullOutPath
    /// The frame of **Shelf**'s lamp, which the shelf hides while the book is out, and how
    /// strongly it shines.
    let lamp: CGRect?
    let lampWarmth: Double
    var progress: Double

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let pose = path.pose(at: progress)
        let projection = BookProjection(
            width: pose.height * path.aspect, height: pose.height,
            thickness: pose.height * pose.thicknessRatio, yaw: pose.yaw, pitch: pose.pitch,
            distance: Double(pose.distance), eye: pose.eye
        )
        let bounds = projection.bounds
        Book3DView(
            book: book, look: look, cover: cover, height: pose.height, yaw: pose.yaw,
            pitch: pose.pitch, thicknessRatio: pose.thicknessRatio, lighting: pose.lighting,
            bindingRelief: pose.bindingRelief,
            distance: pose.distance, eye: pose.eye, roll: pose.roll
        )
        .modifier(PullOutFloat(pullOut: pullOut, projection: projection, share: pose.lift))
        .scaleEffect(pose.scale)
        .rotationEffect(.radians(pose.roll))
        .position(pose.center)
        // The stack draws a book that slides out inside it until the float starts.
        .opacity(path.rest.slidesInStack && progress < PullOutPath.floatStart ? 0 : 1)
        .background {
            // Below and behind the book, as the lamp above the shelf would cast it.
            EllipticalGradient(
                stops: [
                    .init(color: .black.opacity(0.55), location: 0.5),
                    .init(color: .clear, location: 1),
                ]
            )
            .frame(
                width: bounds.width * pose.scale + 28, height: bounds.height * pose.scale + 28
            )
            .rotationEffect(.radians(pose.roll))
            .position(x: pose.center.x + 3, y: pose.center.y + 9)
            .opacity(pose.shadow)
        }
        .background {
            RadialGradient(
                colors: [ShelfPalette.lamp.opacity(0.22), .clear], center: .center,
                startRadius: 0, endRadius: 280
            )
            .frame(width: 640, height: 640)
            .position(x: path.stage.midX, y: path.stage.midY)
            .opacity(pose.lift)
        }
        // The pushed details' backdrop, which covers the shelf once the book lands.
        .background { WalnutWall(opacity: pose.lift).ignoresSafeArea() }
        .overlay {
            if let lamp {
                ShelfLamp(warmth: lampWarmth)
                    .frame(width: lamp.width, height: lamp.height)
                    .position(x: lamp.midX, y: lamp.midY)
                    .opacity(1 - pose.lift)
            }
        }
        .transaction { $0.animation = nil }
    }
}

/// Moves and turns the flying book by the details' drift (`ShelfPullOut.float`) at render time.
/// It reads the drift alone, so a frame of the drift updates only this effect, not the book's
/// faces or layout, and it moves the drawn book by fractions of a pixel, where layout would step
/// the slow drift a whole pixel at a time. It applies before the flight's scale and roll, so it
/// turns the book in the book's own coordinates throughout the flight.
private struct PullOutFloat: ViewModifier {
    let pullOut: ShelfPullOut
    /// The flying book's projection, which turns it (`BookProjection.turn(by:)`).
    let projection: BookProjection
    /// The share of the drift's sway to turn the book by: 1 on the stage, falling to 0 as a
    /// returning book reaches its place, so the book seats square to the shelf.
    let share: Double

    func body(content: Content) -> some View {
        let float = pullOut.float
        let sway = projection.turn(by: float.yaw * share)
        content.visualEffect { content, _ in
            content.transformEffect(sway).offset(float.translation)
        }
    }
}
