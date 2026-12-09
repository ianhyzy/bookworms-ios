import RealityKit
import simd

extension DominoFinale {
    /// Plays a planned gathering (`Gather`) on a scene's books, for the dominoes' finale and the
    /// Desk video alike: moves each book along its way and lands it in its place with a soft
    /// knock, then flies the spread's last book past the camera
    /// (`flybyPose(from:to:near:time:)`), lit by the room where it leaves the lamp's beam
    /// (`boost(at:over:radius:)`), and slams it down with a firm knock and a puff of dust. The
    /// slam's blow knocks the table down (`table(after:kick:)`), and the books, dynamic from
    /// then on, hop as it springs back. `settleTime` after the slam they turn kinematic where
    /// they lie, so the spread holds, and the play is settled.
    ///
    /// Times are seconds after the books start to rise.
    @MainActor
    struct Play {
        let gather: Gather
        /// The books, kinematic, in the gather's order.
        let books: [ModelEntity]
        /// Where the last book passes the camera (`passPose(size:seenBy:in:of:)`), and its size.
        let near: Transform
        let size: SIMD3<Float>
        /// The radius of the lamp's pool, which the last book's light follows.
        let radius: Float
        /// Which books have landed, when the last book slammed down, how fast it came down, in
        /// units a second, and how fast that knocked the table down.
        private(set) var landed: [Bool]
        private(set) var slammed: Float?
        private(set) var slamSpeed: Float = 0
        private(set) var kick: Float = 0
        /// Whether the books have settled after the slam and hold where they lie.
        private(set) var isSettled = false

        init(
            _ gather: Gather, books: [ModelEntity], near: Transform, size: SIMD3<Float>,
            radius: Float
        ) {
            self.gather = gather
            self.books = books
            self.near = near
            self.size = size
            self.radius = radius
            landed = Array(repeating: false, count: books.count)
        }

        /// When the last book starts its flyby: `flybyLead` before the last of the other books
        /// lands, so one move flows into the next. A spread of one book has no other book to
        /// land, so its book still rises first.
        var flybyStart: Float { max(gather.landed - flybyLead, hoverTime) }

        /// `view` as the slam shakes it at `time` (`jolt(_:time:)`).
        func jolted(_ view: Transform, at time: Float) -> Transform {
            slammed.map { DominoFinale.jolt(view, time: time - $0) } ?? view
        }

        /// Moves the books to where they are at `time`, a step of `deltaTime` after the last,
        /// on `stage`, whose physics' clock runs `clockRate` times as fast. `knock` plays a
        /// book's landing: a soft knock, or, `firmly`, the slam's.
        mutating func advance(
            to time: Float, by deltaTime: Float, clockRate: Float = 1, stage: DeskStage,
            knock: (_ book: ModelEntity, _ firmly: Bool) -> Void
        ) {
            guard !isSettled, let last = books.indices.last else { return }
            let start = flybyStart
            for (order, flight) in gather.flights.enumerated() where !landed[order] {
                if order == last {
                    // The last book's flight ends in the air, where it waits for its flyby.
                    if time < start { books[order].transform = flight.pose(at: time) }
                } else if time < flight.landing {
                    books[order].transform = flight.pose(at: time)
                } else {
                    books[order].transform = flight.to
                    landed[order] = true
                    knock(books[order], false)
                }
            }
            if time >= start, !landed[last] {
                flyby(at: time - start, from: gather.flights[last].pose(at: start), stage: stage)
                if landed[last] {
                    slammed = time
                    knock(books[last], true)
                }
            }
            guard let slammed else { return }
            // The table gives under the slam and springs back, and the books ride along. A
            // stopped physics clock moves nothing.
            let speed = DominoFinale.tableSpeed(after: time - slammed + deltaTime / 2, kick: kick)
            stage.moveTable(at: clockRate > 0 ? speed / clockRate : 0)
            if time - slammed >= settleTime {
                stage.moveTable(at: nil)
                setMode(.kinematic)
                isSettled = true
            }
        }

        /// Moves the last book along its flyby, `time` seconds in, from `from`, where its
        /// flight left it, to its place, where it lands and its blow knocks the table down.
        /// Physics carries the books from there.
        private mutating func flyby(at time: Float, from: Transform, stage: DeskStage) {
            guard let book = books.last, let place = gather.flights.last?.to else { return }
            guard time < flybyTime else {
                let speed =
                    (flybyPose(from: from, to: place, near: near, time: flybyTime - 1e-3)
                        .translation.y - place.translation.y) / 1e-3
                let mass = book.components[PhysicsBodyComponent.self]?.massProperties.mass ?? 0
                book.transform = place
                stage.light(book, boost: 0)
                stage.puff(under: place, size: size)
                landed[landed.count - 1] = true
                slamSpeed = speed
                kick = min(mass * speed / tableMass, tableKick)
                setMode(.dynamic)
                return
            }
            book.transform = flybyPose(from: from, to: place, near: near, time: time)
            stage.light(
                book,
                boost: boost(
                    at: book.transform.translation, over: place.translation, radius: radius)
            )
        }

        /// Gives every book the body `mode`, at rest.
        private func setMode(_ mode: PhysicsBodyMode) {
            for book in books {
                book.components[PhysicsBodyComponent.self]?.mode = mode
                book.components.set(PhysicsMotionComponent())
            }
        }
    }
}
