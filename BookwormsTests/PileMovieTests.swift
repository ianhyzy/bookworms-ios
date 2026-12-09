import AVFoundation
import CoreMedia
import RealityKit
import XCTest

@testable import Bookworms

final class PileMovieTests: XCTestCase {
    func testFramesAdvanceTheSimulationAThirtiethOfASecond() {
        XCTAssertEqual(
            Double(PileMovieTiming.frameCount) / Double(PileMovieTiming.framesPerSecond), 6)
        XCTAssertEqual(
            PileMovieTiming.stepDuration * Double(PileMovieTiming.stepsPerFrame), 1.0 / 30,
            accuracy: 1e-12)
        XCTAssertEqual(PileMovieTiming.time(ofFrame: 0), .zero)
        XCTAssertEqual(PileMovieTiming.time(ofFrame: 45).seconds, 1.5, accuracy: 1e-12)
        XCTAssertEqual(PileMovieTiming.samplesPerFrame, 1_600)
        XCTAssertEqual(
            PileMovieTiming.samplesPerFrame * PileMovieTiming.frameCount,
            Int(ImpactSound.sampleRate) * 6)
    }

    func testAHitSoundsWithTheFirstFrameThatShowsIt() {
        // Frame f takes two steps and shows the simulation after them, so the hits of steps
        // 2f + 1 and 2f + 2 show in it. Times add up from steps, as the clock does.
        var time: TimeInterval = 0
        for step in 1...(PileMovieTiming.frameCount * PileMovieTiming.stepsPerFrame) {
            time += PileMovieTiming.stepDuration
            XCTAssertEqual(PileMovieTiming.frame(showing: time), (step - 1) / 2, "step \(step)")
        }
        XCTAssertEqual(PileMovieTiming.frame(showing: 0), 0)
        XCTAssertEqual(PileMovieTiming.frame(showing: 0.05), 1)
    }

    func testTheBooksSettleBeforeTheClipEnds() {
        // The first book leaves for its place after the clip has opened on the empty table.
        let leaves = DominoFinale.hoverTime + DominoFinale.firstLeave
        XCTAssertEqual(PileMovieTiming.gatherTime(at: 0.2), leaves, accuracy: 1e-5)
        // The latest slam and the settling after it leave frames that hold still.
        let slam =
            PileMovieTiming.gatherBudget - DominoFinale.flybyLead + DominoFinale.flybyTime
        let clip = Float(PileMovieTiming.frameCount) / Float(PileMovieTiming.framesPerSecond)
        XCTAssertEqual(PileMovieTiming.gatherTime(at: 4), slam, accuracy: 1e-5)
        XCTAssertLessThanOrEqual(
            slam + DominoFinale.settleTime, PileMovieTiming.gatherTime(at: clip - 0.5))
    }

    @MainActor
    func testAPlayLandsEachBookAndSettlesAfterTheSlam() {
        let size = SIMD3<Float>(1.4, 2.1, 0.3)
        let hops = (0..<4)
            .map { index in
                (
                    from: Transform(translation: [Float(index) * 4 - 6, 0.15, -12]),
                    to: Transform(translation: [Float(index) * 2 - 3, 0.15, 0]), size: size
                )
            }
        let gather = DominoFinale.Gather(hops, budget: 3)
        let books = hops.map { hop in
            let book = ModelEntity()
            book.components.set(PhysicsBodyComponent(mode: .kinematic))
            book.transform = hop.from
            return book
        }
        var play = DominoFinale.Play(
            gather, books: books, near: Transform(translation: [0, 8, 4]), size: size, radius: 6)
        var knocks: [(book: Int, firmly: Bool, time: Float)] = []
        var time: Float = 0
        var modes: Set<PhysicsBodyMode> = []
        while !play.isSettled, time < 10 {
            time += 1.0 / 60
            play.advance(to: time, by: 1.0 / 60, stage: DeskStage()) { book, firmly in
                knocks.append((books.firstIndex(of: book)!, firmly, time))
            }
            if play.slammed != nil, !play.isSettled {
                modes.formUnion(books.compactMap { $0.components[PhysicsBodyComponent.self]?.mode })
            }
        }
        // Every book lands once, at its flight's landing, the last one firmly, after its flyby.
        XCTAssertEqual(knocks.map(\.book).sorted(), [0, 1, 2, 3])
        XCTAssertEqual(knocks.last?.book, 3)
        XCTAssertEqual(knocks.map(\.firmly), [false, false, false, true])
        for knock in knocks.dropLast() {
            XCTAssertEqual(
                knock.time, gather.flights[knock.book].landing, accuracy: 1.0 / 60 + 1e-4)
            XCTAssertEqual(books[knock.book].transform.translation, hops[knock.book].to.translation)
        }
        let slam = play.flybyStart + DominoFinale.flybyTime
        XCTAssertEqual(play.slammed ?? 0, slam, accuracy: 1.0 / 60 + 1e-4)
        XCTAssertGreaterThan(play.kick, 0)
        XCTAssertLessThanOrEqual(play.kick, DominoFinale.tableKick)
        // Physics moves the books from the slam until they settle, and they then hold.
        XCTAssertEqual(modes, [.dynamic])
        XCTAssertEqual(time, slam + DominoFinale.settleTime, accuracy: 2.0 / 60)
        XCTAssertTrue(
            books.allSatisfy { $0.components[PhysicsBodyComponent.self]?.mode == .kinematic })
        // The slam shakes the view briefly.
        let view = Transform(translation: [0, 20, 10])
        XCTAssertNotEqual(play.jolted(view, at: slam + 0.03).translation, view.translation)
        XCTAssertEqual(play.jolted(view, at: slam + 1).translation, view.translation)
    }

    func testEachSoundStartsOnItsFrameWithItsVolumeAndPan() {
        let hit = record(time: 0.05, variant: 2, volume: 0.5, pan: -1)
        let sound = ImpactSound.bank[2]
        let frame = PileMovieTiming.samplesPerFrame
        XCTAssertTrue(ImpactMix.samples([hit], in: 0..<frame).allSatisfy { $0 == 0 })
        let mix = ImpactMix.samples([hit], in: frame..<frame * 2)
        XCTAssertEqual(mix.count, frame * 2)
        for index in [0, 10, 500] {
            XCTAssertEqual(
                mix[index * 2], sound[index] * 0.5 * ImpactSound.level, accuracy: 1e-6)
            // Panned fully left, nothing plays on the right.
            XCTAssertEqual(mix[index * 2 + 1], 0, accuracy: 1e-6)
        }
        let center = ImpactMix.gains(pan: 0)
        XCTAssertEqual(center.left, 0.7071, accuracy: 0.0001)
        XCTAssertEqual(center.right, 0.7071, accuracy: 0.0001)
        // As the live mixer plays the scene's widest pan.
        XCTAssertEqual(ImpactMix.gains(pan: 0.8).right, 0.99, accuracy: 0.005)
        XCTAssertEqual(ImpactMix.gains(pan: 1).left, 0, accuracy: 1e-6)
    }

    func testMixingFrameByFrameMatchesMixingWhole() {
        let hits = [
            record(time: 0.02, variant: 0, volume: 1, pan: 0.3),
            // Starts before the first ends, and runs across several frames.
            record(time: 0.06, variant: 1, volume: 0.8, pan: -0.5),
            record(time: 0.3, variant: 3, volume: 0.4, pan: 0.8),
        ]
        let frame = PileMovieTiming.samplesPerFrame
        let whole = ImpactMix.samples(hits, in: 0..<frame * 20)
        let pieces = (0..<20).flatMap { ImpactMix.samples(hits, in: $0 * frame..<($0 + 1) * frame) }
        XCTAssertEqual(whole, pieces)
        XCTAssertGreaterThan(whole.map(abs).max() ?? 0, 0.1)
    }

    func testTheMixStaysWithinFullScale() {
        let pileUp = (0..<20)
            .map {
                record(time: 0.01, variant: $0 % 4, volume: 1, pan: 1)
            }
        let mix = ImpactMix.samples(pileUp, in: 0..<PileMovieTiming.samplesPerFrame * 4)
        XCTAssertEqual(mix.map(abs).max() ?? 0, 1, accuracy: 1e-6)
    }

    /// A held last frame lengthens the movie and its soundtrack by the hold, in frames a
    /// thirtieth of a second long, as a dominoes recording ends.
    @MainActor
    func testAHeldFrameLengthensTheMovieAndItsSoundtrack() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "held.mp4")
        let writer = try PileMovieWriter(url: url, width: 64, height: 64)
        try writer.start()
        let picture = CVReadOnlyPixelBuffer(try writer.framePool().makeMutablePixelBuffer())
        let deadline = ContinuousClock.now + PileMovieWriter.finishTimeout
        for frame in 0..<3 { try await writer.append(picture, at: frame, before: deadline) }
        try await writer.repeatFrame(picture, for: 1, before: deadline)
        XCTAssertEqual(writer.frameCount, 33)
        try await writer.finish(hits: [], before: deadline)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1.1, accuracy: 0.02)
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let sound = try await audio?.load(.timeRange).duration
        XCTAssertEqual(sound?.seconds ?? 0, 1.1, accuracy: 0.03)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let samples = reader.outputProvider(
            for: AVAssetReaderTrackOutput(track: video, outputSettings: nil))
        try reader.start()
        var count = 0
        // The reader also hands out marker buffers that hold no frames.
        while let sample = try await samples.next() {
            count += sample.withUnsafeSampleBuffer(\.numSamples)
        }
        XCTAssertEqual(count, 33)
    }

    private func record(
        time: TimeInterval, variant: Int, volume: Float, pan: Float
    ) -> ImpactRecord {
        ImpactRecord(
            time: time, variant: variant, volume: volume, pan: pan)
    }
}
