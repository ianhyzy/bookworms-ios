import CloudKit
import Foundation
import os

let generationLog = Logger(subsystem: "gay.ian.Bookworms.iOS", category: "generation")

/// How a run spends network data and the user's daily Private Cloud Compute quota.
enum RunMode: Sendable {
    /// A user-started run: any network, until the daily limit.
    case foreground
    /// The charging task: no cellular or constrained network, and it stops when the quota nears
    /// its limit so the user keeps headroom for the day.
    case background
}

/// The generator's progress, as the Spines tab and the continued-processing activity show it.
///
/// The counts cover the whole run, across the passes that start again when the work changes, so
/// `completed + failed + queue` is the run's work as known, which changes only when a later pass
/// finds more or fewer books. The last run's outcome is saved across launches, because the
/// charging task usually runs in a process that iOS ends before the user opens the app.
struct WorkerSnapshot: Sendable, Codable {
    var isRunning = false
    var phase = "Not run yet"
    /// Books left in the current or last run's queue.
    var queue = 0
    /// Books the run checked: new designs, series copies, and designs that stay.
    var completed = 0
    var failed = 0
    /// The checked books the run's model designed anew.
    var designed = 0
    /// The checked books that saved a copy of a series' design without a request.
    var fromSeries = 0
    /// The book being designed, or with several books in flight, the one that started first. It
    /// stays set while a later pass checks the library, so the bindery header keeps it in view;
    /// `designingBook` is `nil` then.
    var currentBook: CloudBook?
    var error: String?
    var model: ModelStatus?
    /// When a stopped run should resume: the quota reset or a service's retry delay.
    var retryAfter: Date?
    /// Whether the run paused for the system's battery rate limit, so plugging in resumes it.
    var waitsForPower = false
    var startedAt: Date?
    var lastRunAt: Date?
    /// The time between the run's latest finished books, in seconds, oldest first: each book's
    /// own time when the run checks one book at a time, and the run's pace when it designs
    /// several at once (`SpineWorker.backupConcurrency`).
    var durations: [TimeInterval] = []
    /// The time left after the pass's latest book, in seconds
    /// (`timeLeft(remaining:durations:elapsed:previous:)`).
    var timeLeft: TimeInterval?
    /// The bar's `fraction` and the books done when the current pass began.
    var passStart = (fraction: 0.0, done: 0)
    /// The library redesign this run continues, counted over the books it covers; `nil` for a
    /// run without one, or one whose redesign waits for its model.
    var batch: RedesignBatch?
    /// Whether the pass checks books outside the library redesign's batch, such as new books or
    /// the reader's **Redesign spine** book, so the tally names the book it checks.
    var checksOtherBooks = false

    // The model status is read fresh, and a saved snapshot describes a finished run.
    private enum CodingKeys: String, CodingKey {
        case phase, queue, completed, failed, designed, fromSeries, error, retryAfter, startedAt,
            lastRunAt, waitsForPower, batch
    }

    /// Clears a stop reason whose retry date has passed, such as a quota that has since reset,
    /// so the Spines tab does not report it as current.
    mutating func dropExpiredStop(now: Date = Date()) {
        guard !isRunning, let retryAfter, retryAfter <= now else { return }
        phase = "Ready to continue"
        error = nil
        self.retryAfter = nil
        waitsForPower = false
    }
}

extension WorkerSnapshot {
    /// Reads a saved outcome. One saved before runs kept a tally has no start date, which hides
    /// its tally.
    init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        phase = try saved.decode(String.self, forKey: .phase)
        queue = try saved.decode(Int.self, forKey: .queue)
        completed = try saved.decode(Int.self, forKey: .completed)
        failed = try saved.decode(Int.self, forKey: .failed)
        designed = try saved.decodeIfPresent(Int.self, forKey: .designed) ?? 0
        fromSeries = try saved.decodeIfPresent(Int.self, forKey: .fromSeries) ?? 0
        error = try saved.decodeIfPresent(String.self, forKey: .error)
        retryAfter = try saved.decodeIfPresent(Date.self, forKey: .retryAfter)
        startedAt = try saved.decodeIfPresent(Date.self, forKey: .startedAt)
        lastRunAt = try saved.decodeIfPresent(Date.self, forKey: .lastRunAt)
        waitsForPower = try saved.decodeIfPresent(Bool.self, forKey: .waitsForPower) ?? false
        batch = try saved.decodeIfPresent(RedesignBatch.self, forKey: .batch)
    }

    /// The phases that `designingBook` and `headline` read, which the worker sets.
    static let designingPhase = "Designing spines"
    static let finishedPhase = "Finished"
    static let upToDatePhase = "All spines are up to date"
    static let pausedPhase = "Paused"
    static let stoppedPhase = "Stopped"

    /// How many of the latest books' times the estimate averages: enough that a cluster of quick
    /// series copies or slow new designs doesn't swing it.
    static let estimateWindow = 40
    /// How many books a run times, and how many seconds it runs, before it estimates the time
    /// left, so a few quick checks of saved designs at the start don't promise a short run.
    static let estimateMinimum = (books: 5, seconds: 30.0)

    /// The book being designed, while the run designs it; `nil` while a pass checks the library
    /// or the run stops.
    var designingBook: CloudBook? {
        isRunning && phase == Self.designingPhase ? currentBook : nil
    }

    /// The snapshot as a run leaves it at `date`, with its counts: not running, and no book in
    /// flight. `phase` names the ending for a run that can't publish its own, such as one that
    /// iOS suspends before it unwinds.
    func ended(at date: Date, phase: String? = nil) -> WorkerSnapshot {
        var ended = self
        ended.isRunning = false
        ended.currentBook = nil
        ended.lastRunAt = date
        if let phase { ended.phase = phase }
        return ended
    }

    /// The bar's fraction of the run's work. Each pass continues from the fraction the run had
    /// reached, so the bar never moves backward when a later pass finds more books; the count
    /// shows the larger total.
    var fraction: Double {
        let done = completed + failed - passStart.done
        guard done + queue > 0 else { return passStart.fraction }
        return passStart.fraction + (1 - passStart.fraction) * Double(done) / Double(done + queue)
    }

    /// The part of `fraction` that the pass's next finished book adds; 0 with an empty queue.
    var bookShare: Double {
        guard queue > 0 else { return 0 }
        let done = completed + failed - passStart.done
        return (1 - passStart.fraction) / Double(done + queue)
    }

    /// The run's progress in a line: "Designing 12 of 48" while a book is designed, what a library
    /// redesign redesigns while it runs, such as "Redesigning Gemini spines", the phase while the
    /// run checks the library, and once it ends, its outcome, such as "Designed 48 spines in 6
    /// minutes" or "Paused until 3:15 PM", until the next run.
    ///
    /// A library redesign that also designs the library's other books, such as ones added since
    /// the last run, says so: "Redesigning Gemini spines and designing new books" while it runs,
    /// and "Redesigned 12 spines and designed 2 new spines in 6 minutes" once it ends.
    var headline: String {
        let done = completed + failed
        if isRunning {
            if let batch {
                let designsOthers = (checksOtherBooks && queue > 0) || batch.others > 0
                return designsOthers ? "\(batch.title) and designing new books" : batch.title
            }
            guard designingBook != nil else { return phase }
            return "Designing \(done + 1) of \(done + queue)"
        }
        switch phase {
        // A later pass finds the work up to date after an earlier pass checked books.
        case Self.finishedPhase, Self.upToDatePhase:
            guard let startedAt, let lastRunAt, done > 0 else { return phase }
            let took = Self.durationText(lastRunAt.timeIntervalSince(startedAt))
            if let batch, batch.redesigned > 0 {
                let redesigned = "Redesigned \(Self.count(batch.redesigned, "spine"))"
                guard batch.others > 0 else { return "\(redesigned) in \(took)" }
                let others = Self.count(batch.others, "new spine")
                return "\(redesigned) and designed \(others) in \(took)"
            }
            let saved = designed + fromSeries
            return saved > 0
                ? "Designed \(Self.count(saved, "spine")) in \(took)"
                : "Checked \(Self.count(done, "book")) in \(took)"
        case Self.pausedPhase:
            if waitsForPower { return "Paused until plugged in" }
            guard let retryAfter else { return phase }
            let time =
                Calendar.current.isDateInToday(retryAfter)
                ? retryAfter.formatted(date: .omitted, time: .shortened)
                : retryAfter.formatted(.dateTime.month().day().hour().minute())
            return "Paused until \(time)"
        default:
            return phase
        }
    }

    /// The run's tally so far, without zero entries: new designs, series copies, designs that
    /// stay, failures, and once the run stops, the books left.
    ///
    /// A library redesign's tally counts its own books instead (`RedesignBatch`). While it runs
    /// alongside other books' checks (`checksOtherBooks`), it also names the book the pass
    /// checks, so a bar that waits on other books shows why.
    var tally: [String] {
        guard startedAt != nil else { return [] }
        let done = completed + failed
        let ending = [
            failed > 0 ? "\(failed) failed" : nil,
            !isRunning && queue > 0 ? "\(queue) left" : nil,
        ]
        if let batch {
            let checking = isRunning && checksOtherBooks && queue > 0
            return
                ([
                    checking ? "Checking \(done + 1) of \(done + queue) books" : nil,
                    batch.redesigned > 0 ? "\(batch.redesigned) redesigned" : nil,
                    batch.unchanged > 0 ? "\(batch.unchanged) unchanged" : nil,
                    batch.others > 0 ? Self.count(batch.others, "new design") : nil,
                ] + ending)
                .compactMap { $0 }
        }
        let upToDate = completed - designed - fromSeries
        return
            ([
                designed > 0 ? Self.count(designed, "new design") : nil,
                fromSeries > 0 ? "\(fromSeries) from a series" : nil,
                upToDate > 0 ? "\(upToDate) up to date" : nil,
            ] + ending)
            .compactMap { $0 }
    }

    /// While a library redesign runs, its count and the time left, such as ["12 of 224 spines",
    /// "About 3 minutes left"]; `nil` for a run without one.
    var batchProgress: [String]? {
        guard isRunning, let batch else { return nil }
        return ["\(batch.checked) of \(Self.count(batch.total, "spine"))", timeLeftText]
            .compactMap { $0 }
    }

    /// `batchProgress` on one line, such as "12 of 224 spines · About 3 minutes left".
    var batchProgressText: String? { batchProgress?.joined(separator: " · ") }

    /// The time left while a book is designed, such as "About 3 minutes left"; `nil` before the
    /// run has an estimate, or while it checks the library or waits for a retry date.
    var timeLeftText: String? {
        guard designingBook != nil, retryAfter == nil, let timeLeft else { return nil }
        return Self.timeLeftText(timeLeft)
    }

    /// The time `remaining` books take at the average of `durations`, the latest books' times in
    /// seconds; `nil` until the run has timed `estimateMinimum` books and run for `elapsed`
    /// seconds, or with no books left. A rise of less than a quarter keeps the `previous`
    /// estimate, so the rounded text doesn't flip between two steps from book to book.
    static func timeLeft(
        remaining: Int, durations: [TimeInterval], elapsed: TimeInterval,
        previous: TimeInterval? = nil
    ) -> TimeInterval? {
        let recent = durations.suffix(estimateWindow)
        guard recent.count >= estimateMinimum.books, elapsed >= estimateMinimum.seconds,
            remaining > 0
        else { return nil }
        let estimate = recent.reduce(0, +) / Double(recent.count) * Double(remaining)
        if let previous, estimate > previous, estimate < previous * 1.25 { return previous }
        return estimate
    }

    /// `seconds` left, rounded so the estimate doesn't jump with each book: whole minutes under
    /// 10 minutes, then 5 minutes under an hour, then hours.
    static func timeLeftText(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        switch minutes {
        case ..<1: return "Less than a minute left"
        case 1: return "About a minute left"
        case ..<10: return "About \(minutes) minutes left"
        case ..<55: return "About \(Int((Double(minutes) / 5).rounded()) * 5) minutes left"
        case ..<90: return "About an hour left"
        default: return "About \(Int((Double(minutes) / 60).rounded())) hours left"
        }
    }

    /// How long a finished run took, in whole minutes, such as "6 minutes" or "1 hour, 20
    /// minutes".
    static func durationText(_ seconds: TimeInterval) -> String {
        guard seconds >= 30 else { return "under a minute" }
        let minutes = Duration.seconds(Int((seconds / 60).rounded()) * 60)
        return minutes.formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    private static func count(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}

#if DEBUG
    extension WorkerSnapshot {
        /// A Gemini library redesign that the `-BookwormsGenerationStatus` launch argument
        /// names, for visual checks: `redesigning`, in progress, or `redesigned`, finished. It
        /// also designs new books, so the checks show the longest progress lines.
        static var launchArgumentSample: WorkerSnapshot? {
            let now = Date()
            var sample = WorkerSnapshot(
                startedAt: now.addingTimeInterval(-360), lastRunAt: now)
            sample.batch = RedesignBatch(madeBy: "Google Gemini (gemini-3.8-flash)", total: 223)
            switch UserDefaults.standard.string(forKey: "BookwormsGenerationStatus") {
            case "redesigning":
                sample.isRunning = true
                sample.phase = designingPhase
                sample.completed = 12
                sample.queue = 211
                sample.batch?.checked = 12
                sample.batch?.redesigned = 12
                sample.batch?.others = 3
                sample.checksOtherBooks = true
                sample.durations = Array(repeating: 2, count: 40)
                sample.timeLeft = 180
            case "redesigned":
                sample.phase = finishedPhase
                sample.completed = 528
                sample.designed = 133
                sample.fromSeries = 89
                sample.batch?.checked = 223
                sample.batch?.redesigned = 222
                sample.batch?.others = 5
            default:
                return nil
            }
            return sample
        }
    }
#endif

/// A library redesign's progress over the books it covers (`LibraryRedesign.books`), as the
/// Spines tab shows it while the redesign runs and once it ends.
struct RedesignBatch: Sendable, Codable, Equatable {
    /// The model whose spines it redesigns, as **Saved designs** names it, or `nil` for every
    /// spine (`LibraryRedesign.madeBy`).
    var madeBy: String?
    /// The covered books in the run's library.
    var total: Int
    /// The covered books the run checked.
    var checked = 0
    /// The checked books that the run designed anew or copied from a remade series look, or
    /// that an earlier run of the same request did.
    var redesigned = 0
    /// The library's other books that the run gave a new design or series copy.
    var others = 0

    /// The checked books that kept their design, such as one the reader customized.
    var unchanged: Int { checked - redesigned }

    /// The bar's fraction of the covered books.
    var fraction: Double { total > 0 ? Double(checked) / Double(total) : 0 }

    /// What the redesign does, such as "Redesigning Gemini spines" for the spines that "Google
    /// Gemini (gemini-3.8-flash)" made: the line leaves out the model's ID and its company's
    /// name (`SpineDesigner.Provider.shortName`), which **Saved designs** shows.
    var title: String {
        guard let madeBy else { return "Redesigning all spines" }
        // A design's credit names a provider's model in parentheses
        // (`ModelTier.designerName(modelToken:)`).
        let credit = madeBy.firstRange(of: " (").map { String(madeBy[..<$0.lowerBound]) } ?? madeBy
        let provider = SpineDesigner.Provider.allCases.first { $0.name == credit }
        return "Redesigning \(provider?.shortName ?? credit) spines"
    }
}

enum WorkerUpdate: Sendable {
    case status(WorkerSnapshot)
    case saved(SpineDesignV1)
    /// A series look that a pass created, or found another device had created first.
    case savedLook(SeriesLookV1)
}

/// The reader's request to design the library anew with the chosen model: every design made
/// before `before` (**Redesign all spines**), or only the ones that the model `madeBy` names
/// made (`SpineDesignV1.madeBy`), as a **Saved designs** row asks.
struct LibraryRedesign: Codable, Equatable, Sendable {
    var before: Date
    var madeBy: String?
    /// The books with a cover whose drawn design the request covered when the reader made it
    /// (`covers(_:)`), which the run's progress counts (`RedesignBatch`). A look the reader
    /// edited counts too, and stays unchanged.
    var books: Set<Int> = []
    /// Whether the request also redesigns the designs and series looks that the reader edited,
    /// as **Redesign hand-edited books** asks.
    var includesReaderEdits = false

    /// Whether the request covers `design`: made before it, by the model it names if any, and
    /// without the reader's edits unless it includes them.
    func covers(_ design: SpineDesignV1) -> Bool {
        design.generatedAt < before && (includesReaderEdits || !design.hasReaderEdits)
            && (madeBy == nil || design.madeBy == madeBy)
    }

    /// Stops redesigning the reader's edits when **Redesign hand-edited books** is off
    /// (`redesignsReaderEdits`), so a run that continues an unfinished request follows the
    /// setting as it is now. Turning the setting on adds nothing to a request, whose `books`
    /// leave the edited spines out; **Redesign all spines** then starts a new one.
    mutating func follow(redesignsReaderEdits: Bool) {
        if !redesignsReaderEdits { includesReaderEdits = false }
    }

    /// Whether the request covers `look`, whose source book's design it covers: last made or
    /// edited before it, and without the reader's edits unless it includes them.
    func covers(_ look: SeriesLookV1) -> Bool {
        (look.editedAt ?? look.remadeAt ?? look.createdAt) < before
            && (includesReaderEdits || !look.hasReaderEdits)
    }
}

/// Serializes reconciliation so a push, the charging task, and **Generate now** cannot
/// duplicate work.
///
/// Status and saved designs go out through `updates` in the order they happen. A run stops when
/// its calling task is cancelled, for example when a background task expires.
///
/// At the backup tier a pass designs up to `backupConcurrency` books at once; Apple's tiers
/// design one at a time. Each book's design runs in a child task, and the pass saves the
/// finished books one at a time, in the order they finish, so a book's save, ledger entry, and
/// counts never interleave with another's. A slow book holds only its own place: the pass starts
/// the next book whenever any book finishes, and the analyzer reads covers' text off its actor
/// with a timeout (`CoverTextReader`), so a read that hangs neither holds the other books nor
/// keeps a cancelled run waiting.
actor SpineWorker {
    /// Designs a book from its cover with a tier's model: the analyzer's design
    /// (`BookAnalyzer.design(book:accountID:workItemHash:cover:using:)`), or a test's stand-in.
    typealias DesignBook =
        @Sendable (
            _ book: CloudBook, _ accountID: String, _ workItemHash: String, _ cover: CoverImage,
            _ model: ModelStatus
        ) async throws -> SpineDesignV1

    /// How many books a pass designs at once with the backup model, whose time per book is
    /// mostly the wait for the provider's answer. A rate limit or another stop from any of them
    /// stops the whole run (`disposition(of:)`), so a key whose limit is lower costs a pause
    /// until the provider's retry date, not a lost design. Apple's tiers design one book at a time:
    /// Private Cloud Compute counts each request against a daily limit, and the on-device model
    /// and local defaults run on this device.
    static let backupConcurrency = 8

    enum Disposition: Equatable {
        /// Stop the run. The next attempt should start no earlier than the date, when known.
        case stopRun(retryAfter: Date?)
        /// Record a failure for this book, which then waits out the ledger's backoff, and continue.
        case skipBook
        /// Record a failure for this book, then stop the run. The cause may be this book, its
        /// host, the network, or the model's service, so the next run moves past the book, and
        /// a failing service costs one book's backoff instead of the whole queue's. The next
        /// attempt should start no earlier than the date, when known.
        case skipBookAndStop(retryAfter: Date?)
    }

    nonisolated let updates: AsyncStream<WorkerUpdate>
    private let continuation: AsyncStream<WorkerUpdate>.Continuation
    private let store: any SpineStore
    private let ledger: WorkLedger
    private let analyzer: BookAnalyzer
    private let designBook: DesignBook
    /// Waits between a book's retries (`newDesign`); tests pass their own.
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Reads this device's **Match series spines** default (`AppModel.matchSeriesSpinesKey`).
    /// Tests pass their own so runs don't depend on user defaults.
    private let matchSeriesSpines: @Sendable () -> Bool
    /// The **Match series spines** default captured at the start of the active pass.
    private var passMatchesSeries = false
    // One session per network policy for the worker's lifetime: a URLSession lives until it is
    // invalidated, so a downloader per run would leak one.
    private let covers: CoverDownloader
    private let backgroundCovers = CoverDownloader(allowsExpensiveNetwork: false)
    /// The status that model reads return instead of the device's, for tests, until the backup's
    /// lasting rejection moves the run to another tier.
    private let pinnedStatus: ModelStatus?
    /// The status that the backup's lasting rejection moves a run to (`fallBack`) instead of the
    /// device's best tier without the backup, for tests.
    private let pinnedFallback: ModelStatus?
    private var snapshot: WorkerSnapshot
    private var isRunning = false
    // Saved designs of series books, looked up at most once per pass, and designs the pass
    // made.
    private var bookDesigns: [Int: SpineDesignV1] = [:]
    private var checkedBooks = Set<Int>()
    // The pass's look groups, and their saved looks, looked up at most once per pass; `nil`
    // records a group without a look.
    private var lookGroups: [SeriesLookKey: [CloudBook]] = [:]
    private var looks: [SeriesLookKey: SeriesLookV1?] = [:]
    /// The book that the reader asked to design anew in this run, until the run tries it.
    private var redesign: (bookID: Int, remakesLook: Bool)?
    /// The reader's request to design the library anew (**Redesign all spines**, or one model's
    /// spines from **Saved designs**), while this run continues it: the designs it covers give
    /// way to the chosen model (`redesignsAll(_:look:bookID:for:)`). `nil` between runs.
    private var libraryRedesign: LibraryRedesign?
    /// The books in flight that the library redesign designs anew, and whether each one's look
    /// group's look follows, until the run tries them.
    private var libraryRedesigns: [Int: Bool] = [:]
    /// The books the library redesign covers (`LibraryRedesign.books`) that the run checked, the
    /// ones among them that hold the redesign's design or series copy, including copies of a
    /// remade look (`refreshCopies(of:besides:)`), and the other books the run gave a new design
    /// or copy, by book, so a book that a later pass checks again counts once
    /// (`countForBatch(_:changed:holding:)`).
    private var batchChecked = Set<Int>()
    private var batchRedesigned = Set<Int>()
    private var batchOthers = Set<Int>()
    /// The model this run designs with: the best tier when the run first loaded the library, or
    /// the best one without the backup model after the backup's lasting rejection, including the
    /// same refusal of several books in a row (`newDesign`). `nil` between runs.
    private var runModel: ModelStatus?
    /// The backup model's refusals of this run's latest books, in the order their answers came.
    private var refusals = RefusalStreak()
    /// Whether the backup model's lasting rejection moved this run, or is moving it, to another
    /// tier. `fallBack` sets it before it reads that tier, so the other books in flight leave the
    /// move to it and wait for the new tier (`TierChanged`).
    private var backupRejected = false
    /// Ends when the book that Apple's model designs in the backup's place is done
    /// (`designWithoutBackup`); `nil` when none is.
    private var fallbackTurn: Task<Void, Never>?
    /// How many books in a row, in the order their answers came, couldn't reach the backup model
    /// after their retries (`newDesign`). Any other answer from it starts the count again.
    private var unreachableBooks = 0

    /// Thrown for a book whose check began at the backup tier when the backup's lasting
    /// rejection moved the run to another tier before the book's request could finish. The pass
    /// checks the book again at that tier, in its place in the queue.
    private struct TierChanged: Error {}

    /// Thrown for a book that another of the reader's devices claimed in the last few minutes
    /// (`SpineStore.claimDesign(accountID:bookID:)`): it is designing the book or just did. The
    /// pass leaves the book unrecorded, so the next run checks it and keeps that device's
    /// design, or designs it if that device failed.
    private struct ClaimedElsewhere: Error {}

    /// Counts the backup model's refusals of consecutive books in a run with one message.
    ///
    /// A refusal (`CompanionError.providerRefused`) usually fails one book's request, such as an
    /// HTTP 400 for its crop, but some repeat for every request with these settings: Anthropic
    /// reports an account without credit as an `invalid_request_error`, a text-only model
    /// refuses image input, an OpenAI-compatible endpoint answers HTTP 422 to the JSON schema
    /// format or ignores it, and a wrong base URL answers with a page that holds no answer. So
    /// the same refusal of `limit` books in a row counts as a lasting rejection. Books that
    /// send the backup no request, such as those that keep a saved design, leave the count
    /// alone.
    struct RefusalStreak {
        static let limit = 3
        private var message: String?
        private var count = 0

        /// Counts a book's refusal with `message`. Returns `true`, and starts counting again,
        /// when it makes `limit` refusals in a row with that message.
        mutating func isLasting(after message: String) -> Bool {
            count = message == self.message ? count + 1 : 1
            self.message = message
            guard count == Self.limit else { return false }
            self = RefusalStreak()
            return true
        }
    }

    static let busyRetryDelay: TimeInterval = 15 * 60
    /// How long a run that waits for a key the Keychain refused to read waits before the next
    /// background run reads it again. **Generate now** does not wait.
    static let keyRetryDelay: TimeInterval = 3 * 60 * 60
    /// How long a stop waits when its cause needs the user, such as a full iCloud storage plan.
    /// **Generate now** does not wait.
    static let lastingStopDelay: TimeInterval = 24 * 60 * 60
    /// URL error codes that stop the run with no retry date: no usable network, or a cancelled
    /// request.
    static let offlineErrors: Set<URLError.Code> = [
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
        .cancelled,
    ]
    /// URL error codes of a backup model request that may pass, which Hardcover queries also
    /// retry: a timeout, a dropped or refused connection, or a bad server reply. The book
    /// retries `unreachableRetries` times before another model designs it (`newDesign`).
    static let unreachableErrors: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .cannotConnectToHost, .badServerResponse,
    ]
    static let unreachableRetries = 2
    /// How many books in a row that can't reach the backup model pause the run, as many as the
    /// refusals in a row that count as a lasting rejection (`RefusalStreak.limit`).
    static let unreachableBookLimit = RefusalStreak.limit

    /// Creates a worker that starts from `lastRun`, the saved outcome of the previous run. Tests
    /// pass their own `ledger`, `analyzer`, and foreground `covers`, pin `modelStatus`, which
    /// model reads then return until a fallback (`fallBack`), and `fallbackStatus`, the tier the
    /// fallback moves to and that designs a book the backup can't reach
    /// (`designWithoutBackup`), so a run's tiers don't depend on the device, pass `designBook` to
    /// stand in for the model's designs, and pass `sleep` to skip the waits between a book's
    /// retries.
    init(
        store: any SpineStore, lastRun: WorkerSnapshot = WorkerSnapshot(),
        ledger: WorkLedger = WorkLedger(), analyzer: BookAnalyzer = BookAnalyzer(),
        covers: CoverDownloader = CoverDownloader(), modelStatus: ModelStatus? = nil,
        fallbackStatus: ModelStatus? = nil, designBook: DesignBook? = nil,
        matchSeriesSpines: @escaping @Sendable () -> Bool = {
            UserDefaults.standard.bool(forKey: AppModel.matchSeriesSpinesKey)
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.sleep = sleep
        self.matchSeriesSpines = matchSeriesSpines
        self.store = store
        self.ledger = ledger
        self.analyzer = analyzer
        self.designBook =
            designBook ?? { book, accountID, workItemHash, cover, model in
                try await analyzer.design(
                    book: book, accountID: accountID, workItemHash: workItemHash, cover: cover,
                    using: model)
            }
        self.covers = covers
        pinnedStatus = modelStatus
        pinnedFallback = fallbackStatus
        snapshot = lastRun
        (updates, continuation) = AsyncStream.makeStream()
    }

    /// Reads and publishes the best model tier's availability and quota. A run in progress keeps
    /// showing its own tier, which it publishes after each book, and reads the best tier again
    /// when it ends.
    func refreshModelStatus() async {
        if runModel == nil { snapshot.model = await bestStatus() }
        snapshot.dropExpiredStop()
        publish()
    }

    /// Clears the Spines tab's message about the backup model's `rejection` after the reader's
    /// change to its settings made the app forget it, so the tab no longer says that a lower
    /// tier designs until then. A run in progress keeps its tier.
    func clearMessage(about rejection: String) {
        guard snapshot.error?.contains(rejection) == true else { return }
        snapshot.error = nil
        publish()
    }

    /// Designs the books that need it, until the queue is empty or a stop condition.
    ///
    /// With `redesigning`, the run first designs that book anew at its tier even when its saved
    /// design is current, as **Redesign spine** asks: it skips the ledger, the saved design, and
    /// series reuse. With `remakesLook`, the book's look group's saved look then takes
    /// the new design's colors and type (`SeriesLookV1.remade(from:at:)`). A book outside the
    /// run's work, or without a cover, is not designed. A design or look from a better tier than
    /// the run's stays, and the run says why
    /// (`design(for:covers:workHash:context:redesign:mode:)`).
    ///
    /// A call made while another run is in progress waits for that run, then runs, so a
    /// background task never completes while work it asked for is still in flight.
    ///
    /// At the backup tier, the run designs up to `backupConcurrency` books at once. Books of one
    /// look group take turns, in rank order, so the group's first design decides its look before
    /// the next book reads it. A stop from any book, such as a rate limit, stops the run once:
    /// it cancels the other books in flight and saves nothing from them, and they stay queued
    /// for the next run.
    ///
    /// With `redesigningLibrary`, the reader's **Redesign all spines** or one model's redesign
    /// from **Saved designs**, when the chosen model designs, the run checks the request's books
    /// (`LibraryRedesign.books`) still in the library, then the books any run would check, and
    /// designs anew each design the request covers: made before it, by the model it names if
    /// any, and not customized by the reader (`redesignsAll(_:look:bookID:for:)`). A book that
    /// the request didn't list, such as one added since, gets only the ordinary check.
    /// Those books claim their designs as on any run, so two devices redesigning the library
    /// don't both design a book; a design another device made after the date counts as done. When another model designs, the redesign never falls back to
    /// it: the run designs as any other would and says that the redesign waits
    /// (`redesignsLibrary(at:)`).
    ///
    /// Returns whether the run checked every book it queued, as a finished or up-to-date run
    /// does, rather than stopping or pausing, and no library redesign waits for its model.
    @discardableResult
    func reconcile(
        mode: RunMode, redesigning: (bookID: Int, remakesLook: Bool)? = nil,
        redesigningLibrary: LibraryRedesign? = nil
    ) async -> Bool {
        // Overlapping runs are rare, and polling keeps the wait cancellable.
        while isRunning {
            do { try await Task.sleep(for: .seconds(1)) } catch { return false }
        }
        isRunning = true
        redesign = redesigning
        libraryRedesign = redesigningLibrary
        libraryRedesigns = [:]
        batchChecked = []
        batchRedesigned = []
        batchOthers = []
        runModel = nil
        refusals = RefusalStreak()
        unreachableBooks = 0
        backupRejected = false
        snapshot = WorkerSnapshot(
            isRunning: true, model: snapshot.model, startedAt: Date(),
            lastRunAt: snapshot.lastRunAt)
        // A pass ends early when the Apple TV or the reader changes the work; the next pass
        // reads it again.
        var changed = false
        for _ in 0..<3 {
            changed = await runPass(mode: mode)
            if !changed { break }
        }
        // The work kept changing. The books left in `queue` keep the charging task scheduled.
        if changed { snapshot.phase = "Ready to continue" }
        // The tier the run ended at, after any fallback, decides whether the redesign waits.
        let redesignWaits =
            libraryRedesign != nil
            && runModel.map { !Self.supportsRedesignAll($0.tier) } == true
        // A redesign that waits for its model redesigned nothing, so the run reports as any other.
        if redesignWaits { snapshot.batch = nil }
        if redesignWaits, snapshot.error == nil {
            snapshot.error =
                SpineDesigner.current.provider == .bookworms
                ? "To redesign spines, download the Bookworms model first."
                : "To redesign spines, add an API key."
        }
        redesign = nil
        libraryRedesign = nil
        libraryRedesigns = [:]
        runModel = nil
        // The best tier again, as the next run would pick it, such as below a backup model that
        // this run found rejected.
        snapshot.model = await bestStatus()
        snapshot = snapshot.ended(at: Date())
        isRunning = false
        publish()
        return !redesignWaits
            && [WorkerSnapshot.finishedPhase, WorkerSnapshot.upToDatePhase]
                .contains(snapshot.phase)
    }

    /// Whether `tier` redesigns the library: the backup tier (Bookworms on Mac, a preset cloud
    /// provider, or a custom endpoint). Apple's models never do, because the redesign exists to
    /// replace their designs with the reader's chosen model.
    private static func supportsRedesignAll(_ tier: ModelTier) -> Bool { tier == .backup }

    /// Whether the library redesign designs books anew at `tier`: only with a chosen model
    /// (`supportsRedesignAll(_:)`). At another tier, as when the model isn't downloaded or its
    /// key or consent is missing on this device or the provider rejected these settings, the run
    /// designs as any other would, and the redesign waits for a later run.
    private func redesignsLibrary(at tier: ModelTier) -> Bool {
        libraryRedesign != nil && Self.supportsRedesignAll(tier)
    }

    /// Whether this run designs the book `id` anew at the reader's request, as **Redesign
    /// spine** or the library redesign asked, and if so, whether its group's look follows.
    private func redesignRemakesLook(_ id: Int) -> Bool? {
        redesign?.bookID == id ? redesign?.remakesLook : libraryRedesigns[id]
    }

    /// Counts the checked book `id` toward the library redesign's progress
    /// (`WorkerSnapshot.batch`): `changed` when this run saved a new design or series copy for
    /// it, and `holding` the design iCloud holds for it after the check. A covered book counts as
    /// redesigned when the run changed it or an earlier run of the request did, as when a run
    /// paused at a quota and this one continues.
    private func countForBatch(_ id: Int, changed: Bool, holding: SpineDesignV1? = nil) {
        guard snapshot.batch != nil, let request = libraryRedesign else { return }
        if request.books.contains(id) {
            batchChecked.insert(id)
            if changed || holding.map({ $0.generatedAt >= request.before }) == true {
                batchRedesigned.insert(id)
            }
        } else if changed {
            batchOthers.insert(id)
        }
        tallyBatch()
    }

    /// Whether the save of `made` won, given the design `kept` that the store holds after it.
    /// The store keeps the saved design's reader choices, so `made` won when it matches `kept`
    /// with those choices applied.
    private static func saveWon(_ made: SpineDesignV1, kept: SpineDesignV1) -> Bool {
        kept == made.withChoices(of: kept)
    }

    /// Sets the library redesign's counts from the books the run checked.
    private func tallyBatch() {
        snapshot.batch?.checked = batchChecked.count
        snapshot.batch?.redesigned = batchRedesigned.intersection(batchChecked).count
        snapshot.batch?.others = batchOthers.count
    }

    /// Takes the book `id` out of the library redesign this run continues, if any, because the
    /// reader edited its design since asking for the redesign. A design already at the model
    /// saves only over the design its check read
    /// (`design(for:covers:workHash:context:redesign:mode:)`).
    func keepReaderEdit(of id: Int) {
        libraryRedesign?.books.remove(id)
    }

    /// Ends the reader's request to design the book `id` anew, once the run tried it or kept a
    /// better tier's design.
    private func dropRedesign(of id: Int) {
        if redesign?.bookID == id { redesign = nil }
        libraryRedesigns[id] = nil
    }

    /// Whether the library redesign `request` designs the book `bookID` anew over its `saved`
    /// design, and if so, whether its group's `look` follows (`SeriesLookV1.remade(from:at:)`);
    /// `nil` leaves the book to the tier rule.
    ///
    /// The request must cover the design and, in an active look group, the look
    /// (`LibraryRedesign.covers(_:)`). In an active look group (`inLookGroup || look != nil`),
    /// a series copy is never redesigned on its own — even if no `SeriesLookV1` exists yet —
    /// and when a look exists, only its source book is redesigned so the group's other books
    /// copy the remade look; a copy the reader edited keeps its edits
    /// (`BookAnalyzer.refreshedCopy(of:from:book:workItemHash:)`). Outside a look group, any
    /// covered design — including an earlier series copy — is redesigned on its own.
    static func redesignsAll(
        _ saved: SpineDesignV1, look: SeriesLookV1?, inLookGroup: Bool = false, bookID: Int,
        for request: LibraryRedesign
    ) -> Bool? {
        guard request.covers(saved) else { return nil }
        guard inLookGroup || look != nil else { return false }
        guard !saved.isSeriesReuse else { return nil }
        guard let look else { return false }
        guard look.sourceBookID == bookID, request.covers(look) else { return nil }
        return true
    }

    /// Returns `true` when the Apple TV or the reader's cover choice changed the work during the
    /// pass.
    private func runPass(mode: RunMode) async -> Bool {
        // The counts carry over from earlier passes, and the queue until this pass finds its own.
        snapshot.phase = "Checking the library"
        snapshot.timeLeft = nil
        snapshot.passStart = (snapshot.fraction, snapshot.completed + snapshot.failed)
        bookDesigns = [:]
        checkedBooks = []
        lookGroups = [:]
        looks = [:]
        passMatchesSeries = matchSeriesSpines()
        publish()
        do {
            guard let context = try await store.loadWork() else {
                // Signed in, the store waits only for the account's first download.
                snapshot.phase =
                    HardcoverAccount.signedInAccountID == nil
                    ? "Waiting for a Hardcover library in iCloud"
                    : "Waiting for your Hardcover library to download"
                return false
            }
            let accountID = context.accountID
            try await ledger.useCloudUser(context.cloudUserRecordName)
            lookGroups = SeriesDesigns.lookGroups(
                context.books, matchSeriesSpines: passMatchesSeries)
            let books = context.books.filter { !$0.coverCandidates.isEmpty }
            try await ledger.retain(Set(books.map { Self.recordName(accountID, $0) }))
            // The status read sends no model request. It comes before the queue so that a better
            // tier queues the books that local defaults or the on-device model last checked.
            let model = await readModel()
            let upgradeTier = Self.upgradeTier(model, mode: mode)
            let work = await Self.work(
                books, accountID: accountID, ledger: ledger, tier: model.tier,
                upgradeTier: upgradeTier)
            // A library redesign checks its own books first, then the ordinary work, which this
            // run would otherwise leave for the next one; `design` decides which it designs anew.
            // Its progress counts its books in this library.
            var batch: [CloudBook] = []
            if redesignsLibrary(at: model.tier), let request = libraryRedesign {
                batch = books.filter { request.books.contains($0.id) }
                snapshot.batch = RedesignBatch(madeBy: request.madeBy, total: batch.count)
                tallyBatch()
            }
            let batchIDs = Set(batch.map(\.id))
            var queue = SeriesDesigns.sourceFirst(
                batch + work.queue.filter { !batchIDs.contains($0.id) },
                matchSeriesSpines: passMatchesSeries)
            if let redesign, let book = books.first(where: { $0.id == redesign.bookID }) {
                queue.removeAll { $0.id == book.id }
                queue.insert(book, at: 0)
            }
            snapshot.queue = queue.count
            snapshot.checksOtherBooks = queue.contains { !batchIDs.contains($0.id) }
            guard !queue.isEmpty else {
                // Waiting upgrades keep the model's stop and its retry date, such as the quota
                // reset, so the charging task runs again then.
                if !work.upgradeWaits || !stopForModel(model, mode: mode) {
                    snapshot.phase = WorkerSnapshot.upToDatePhase
                }
                return false
            }
            if stopForModel(model, mode: mode) { return false }
            generationLog.info(
                "Run started with \(queue.count) books; tier \(String(describing: model.tier), privacy: .public); covers read by \(String(describing: model.coverReader), privacy: .public); quota \(String(describing: model.quota), privacy: .public)"
            )
            let covers = mode == .foreground ? self.covers : backgroundCovers
            // Each book's time runs from the end of the one before, skipped books included, so
            // the estimate's durations cover the same books its remaining count does. With
            // several books in flight, that is the time between finishes: the run's pace.
            var mark = ContinuousClock.now
            func timeBook() {
                let now = ContinuousClock.now
                let seconds = mark.duration(to: now) / .seconds(1)
                mark = now
                snapshot.durations = Array(
                    (snapshot.durations + [seconds]).suffix(WorkerSnapshot.estimateWindow))
                snapshot.timeLeft = WorkerSnapshot.timeLeft(
                    remaining: snapshot.queue, durations: snapshot.durations,
                    elapsed: snapshot.startedAt.map { Date().timeIntervalSince($0) } ?? 0,
                    previous: snapshot.timeLeft)
            }
            // A look group's books take turns, in the queue's rank order, so the group's first
            // design decides its look (`saveLook`) before the next book reads it.
            let groups = queue.reduce(into: [Int: SeriesLookKey]()) { groups, book in
                if SeriesDesigns.matchesSeries(link: book.seriesLink, default: passMatchesSeries) {
                    groups[book.id] = SeriesDesigns.lookKey(of: book, link: book.seriesLink)
                }
            }
            let places = Dictionary(
                queue.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
            var pending = queue
            var inFlight: [CloudBook] = []
            func waits(_ book: CloudBook) -> Bool {
                groups[book.id].map { group in inFlight.contains { groups[$0.id] == group } }
                    ?? false
            }
            return try await withThrowingTaskGroup(of: Checked.self) { group in
                while true {
                    while inFlight.count < concurrency,
                        let index = pending.firstIndex(where: { !waits($0) })
                    {
                        try Task.checkCancellation()
                        let book = pending.remove(at: index)
                        let workHash = CloudContract.workItemHash(accountID: accountID, book: book)
                        let redesigned = redesign?.bookID == book.id ? redesign : nil
                        // After the backup model's lasting rejection moved the run to another
                        // tier (`newDesign`), a book queued only to upgrade to the backup's tier
                        // is skipped without downloading its cover. A rejection of one book's
                        // request leaves the run's tier, so the other books still upgrade.
                        if redesigned == nil, let tier = runModel?.tier, tier < upgradeTier,
                            !(await ledger.needsCheck(
                                recordName: Self.recordName(accountID, book),
                                workItemHash: workHash, chosenCover: book.chosenCoverURL,
                                runTier: tier))
                        {
                            // Counted as checked, so the run's total holds.
                            snapshot.completed += 1
                            snapshot.queue -= 1
                            countForBatch(book.id, changed: false)
                            timeBook()
                            continue
                        }
                        inFlight.append(book)
                        snapshot.phase = WorkerSnapshot.designingPhase
                        snapshot.currentBook = inFlight.first
                        group.addTask {
                            let start = ContinuousClock.now
                            do {
                                let outcome = try await self.design(
                                    for: book, covers: covers, workHash: workHash,
                                    context: context, redesign: redesigned, mode: mode)
                                return (book, start, .success(outcome))
                            } catch {
                                return (book, start, .failure(error))
                            }
                        }
                    }
                    publish()
                    guard let finished = try await group.next() else { break }
                    let book = finished.book
                    inFlight.removeAll { $0.id == book.id }
                    if let next = inFlight.first { snapshot.currentBook = next }
                    // A stopped run saves nothing more, not even a design that finished.
                    try Task.checkCancellation()
                    let workHash = CloudContract.workItemHash(accountID: accountID, book: book)
                    let recordName = Self.recordName(accountID, book)
                    // `design` drops a redesign that would replace a better tier's design.
                    let redesigned = redesignRemakesLook(book.id)
                    let remakesLook = redesigned == true
                    // Whether iCloud now holds this run's new design or series copy of the book,
                    // and the design it holds after the check.
                    var changed = false
                    var held: SpineDesignV1?
                    do {
                        let outcome = try finished.outcome.get()
                        // The design iCloud holds for the book after this check.
                        var kept = outcome.design
                        // Whether iCloud holds this run's design for the book.
                        var won = false
                        if case .save(let made, let source, let replacing, let base, let standIn) =
                            outcome
                        {
                            guard try await store.isStillCurrent(context, book: book) else {
                                group.cancelAll()
                                return true
                            }
                            // Another device's design, saved since this book's check read the
                            // record, stays when it outlasts `made`, and only it shows. A
                            // refreshed copy replaces only the design the check read.
                            kept = try await store.save(
                                made, replacing: redesigned != nil || replacing,
                                ifUnchangedFrom: base)
                            won = Self.saveWon(made, kept: kept)
                            continuation.yield(.saved(kept))
                            bookDesigns[book.id] = kept
                            checkedBooks.insert(book.id)
                            // A stand-in decides a look only when the reader asked to remake it,
                            // because a later run designs the book again and Private Cloud
                            // Compute's looks stay. `standIn` is the stand-in that a redo
                            // replaces.
                            if source == .new || source == .standIn && remakesLook, won {
                                // `made` carries no choice, so the look keeps its own.
                                await saveLook(
                                    from: made, for: book, replacing: remakesLook,
                                    standIn: standIn,
                                    keepsNewerEdits: libraryRedesigns[book.id] != nil)
                            }
                            generationLog.info(
                                "Book \(book.id, privacy: .private(mask: .hash)) designed in \(finished.start.duration(to: .now), privacy: .public)"
                            )
                        }
                        // A design from a better tier than the run's, such as a kept Private
                        // Cloud Compute design, needs no recheck when that tier runs. A saved
                        // design that awaits its font is checked again after a day, and so is
                        // one that the store kept under the book's old metadata instead of the
                        // move, such as one the reader edited during the check, so a later check
                        // moves it.
                        var checksSoon = false
                        if case .save = outcome {
                            checksSoon = kept.awaitsFont || !won && kept.workItemHash != workHash
                        }
                        // A new design from a lower tier records that tier, which a better tier
                        // replaces. A stand-in for the backup model records the backup as the
                        // tier it stands in for, so the backup's next run designs it again,
                        // unless it remade the look the reader asked for.
                        var tier = runModel.map { max($0.tier, kept.tier) }
                        var standIn: (design: SpineDesignV1, tier: ModelTier)?
                        var designed = false
                        if case .save(let made, let source, _, _, _) = outcome,
                            source == .new || source == .standIn
                        {
                            designed = true
                            if let run = runModel?.tier, made.tier < run { tier = made.tier }
                            if source == .standIn, won, !remakesLook {
                                standIn = (kept, .backup)
                            }
                        }
                        // A check that keeps the stand-in, such as a run at Private Cloud
                        // Compute while the reader turned the backup off, keeps it marked. A
                        // stand-in the reader edited stays for good (`design(for:...)`), so its
                        // marker goes, and the backup stops checking it on every run.
                        if !designed, !kept.hasReaderEdits,
                            await ledger.standsIn(
                                recordName: recordName, for: .backup, design: kept)
                        {
                            standIn = (kept, .backup)
                        }
                        try await ledger.recordSuccess(
                            recordName: recordName, workItemHash: workHash,
                            chosenCover: book.chosenCoverURL, tier: tier, awaitsFont: checksSoon,
                            standIn: standIn, defaultCover: book.defaultCover)
                        snapshot.completed += 1
                        // A saved design moved to the book's new metadata counts as staying.
                        if designed { snapshot.designed += 1 }
                        var copied = false
                        if case .save(_, .seriesCopy, _, _, _) = outcome {
                            snapshot.fromSeries += 1
                            copied = true
                        }
                        changed = won && (designed || copied)
                        held = kept
                    } catch is TierChanged {
                        let place = places[book.id] ?? 0
                        let later = pending.firstIndex { (places[$0.id] ?? 0) > place }
                        pending.insert(book, at: later ?? pending.endIndex)
                        continue
                    } catch is ClaimedElsewhere {
                        // Neither checked nor failed: the book only leaves the run's total.
                    } catch {
                        try Task.checkCancellation()
                        // Error descriptions can carry a cover URL or quoted book content, which
                        // identify what the user reads, so only the domain and code are public.
                        let nsError = error as NSError
                        generationLog.error(
                            "Book \(book.id, privacy: .private(mask: .hash)) failed after \(finished.start.duration(to: .now), privacy: .public): \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public) \(String(describing: error), privacy: .private)"
                        )
                        // A stop cancels the other books in flight, and the group discards them
                        // as it waits for them, so they stay queued for the next run.
                        let disposition = Self.disposition(of: error)
                        if case .stopRun(let retryAfter) = disposition {
                            stop(Self.message(for: error), retryAfter: retryAfter, cause: error)
                            group.cancelAll()
                            return false
                        }
                        try await ledger.recordFailure(
                            recordName: recordName, workItemHash: workHash,
                            chosenCover: book.chosenCoverURL, defaultCover: book.defaultCover)
                        snapshot.failed += 1
                        if case .skipBookAndStop(let retryAfter) = disposition {
                            stop(Self.message(for: error), retryAfter: retryAfter)
                            group.cancelAll()
                            return false
                        }
                        // A backup model's rejection, which needs the reader, stays in view.
                        if snapshot.error == nil {
                            snapshot.error =
                                "Some books could not be designed. Bookworms tries them again tomorrow."
                        }
                    }
                    dropRedesign(of: book.id)
                    countForBatch(book.id, changed: changed, holding: held)
                    snapshot.queue -= 1
                    if stopForModel(await readModel(), mode: mode) {
                        group.cancelAll()
                        return false
                    }
                    timeBook()
                }
                snapshot.phase = WorkerSnapshot.finishedPhase
                return false
            }
        } catch {
            if Task.isCancelled {
                snapshot.phase = WorkerSnapshot.stoppedPhase
            } else {
                var retryAfter: Date?
                if case .stopRun(let date) = Self.disposition(of: error) { retryAfter = date }
                stop(Self.message(for: error), retryAfter: retryAfter, cause: error)
            }
        }
        return false
    }

    /// A book whose design finished in a pass's child task, when the design started, and its
    /// outcome or error, which the pass then saves or records.
    private typealias Checked = (
        book: CloudBook, start: ContinuousClock.Instant, outcome: Result<Outcome, any Error>
    )

    /// What a run does with a book's design (`design(for:covers:workHash:context:redesign:mode:)`).
    private enum Outcome: Sendable {
        /// Leaves this design, iCloud's, in place.
        case keep(SpineDesignV1)
        /// Saves this design, from `source`. `replacing` tells whether it replaces the saved
        /// design whatever that design's tier, as one from the cover the reader chose does
        /// (`SpineDesignV1.outlasts(_:replacing:)`). With `base`, the saved design that the
        /// book's check read, it replaces only that design, so a refreshed series copy or a
        /// redesign from a sharper default cover leaves colors or a font that the reader chose
        /// during the check (`SpineStore.save(_:replacing:ifUnchangedFrom:)`). `standIn` is the
        /// stand-in that a redo replaces, from which the group's look may upgrade
        /// (`saveLook(from:for:replacing:standIn:)`).
        case save(
            SpineDesignV1, source: Source, replacing: Bool = false, base: SpineDesignV1? = nil,
            standIn: SpineDesignV1? = nil)

        /// Where a saved design comes from.
        enum Source: Sendable {
            /// The book's saved design, moved to its new work-item hash.
            case moved
            /// A new copy of a series' design or look.
            case seriesCopy
            /// The run's tier, from the cover.
            case new
            /// Apple's model, from the cover, in place of the backup model, which couldn't
            /// answer (`designWithoutBackup`).
            case standIn
        }

        var design: SpineDesignV1 {
            switch self {
            case .keep(let design), .save(let design, _, _, _, _): design
            }
        }
    }

    /// Returns the design to save for `book`, or the saved design to keep when iCloud already
    /// has a design from the run's tier or better, or a design whose colors or font the reader
    /// chose (see
    /// `SpineDesignV1.action(workItemHash:coverHash:readerChoseCover:fromChosenCover:runTier:drawsSeriesLook:upgradesSeriesLook:)`).
    /// A kept design whose book's metadata changed is saved again under the new work-item hash
    /// when its face letters the book's title and author, and otherwise left as it is.
    ///
    /// `redesign`, the reader's **Redesign spine** of this book, makes a new design at the run's
    /// tier, except over a design from a better tier: the book's saved design or, when the
    /// redesign remakes the series look, that look. A chosen model ranks with Private Cloud
    /// Compute (`ModelTier.redesignRank`). Only a device with that tier, or a cover the reader
    /// chose since
    /// (`SpineDesignV1.comesFromAnotherCover(than:readerChoseCover:fromChosenCover:)`), replaces
    /// it, so the book is checked as on any run, and the run's message says why the spine stays
    /// (`keptMessage(for:)`). The same check runs again against the new design's tier when the
    /// backup model's lasting rejection lowered it (`newDesign`).
    ///
    /// A saved design without the reader's edits that another model made in place of the run's
    /// tier (`WorkLedger.standsIn(recordName:for:design:)`), such as Private Cloud Compute's or the
    /// on-device model's in the backup model's place, gives way to the run's tier as a weaker
    /// tier's design would. So does an unedited look made from it, as the app's catch-up makes
    /// one (`SeriesDesigns.missingLooks`) and a check that keeps the stand-in upgrades one: the
    /// book is designed as if its group had no look, and the new design upgrades the look unless
    /// it comes from a tier below both the backup model and the stand-in
    /// (`saveLook(from:for:replacing:standIn:)`). A redo whose design comes from a tier below the
    /// stand-in's, after the backup's lasting rejection, keeps the stand-in, still marked.
    ///
    /// The saved design is checked before the cover downloads with `covers`. While the book
    /// shows its default cover and the reader chose no other cover since its last check on this
    /// device, a saved design that stays is kept without a download, so a recheck of a current
    /// design costs one iCloud read: the default cover's hash decides nothing then. When the
    /// book's default cover URL changed since its last successful check on this device
    /// (`WorkLedger.defaultCoverChanged(recordName:defaultCover:)`), a design with the generator's
    /// colors and font that moves to new metadata downloads that cover first, since a sync
    /// changes a default cover only to replace a low-quality one, and a design of another image
    /// is then designed again (the one exception to keeping a design), unless it is a series
    /// copy or the book draws its series' look. When that cover is missing
    /// or unreadable, the design moves; a network or server error fails the book and leaves the
    /// design under its old work-item hash, so a later check downloads the cover again. A cover
    /// the reader chose is downloaded at every check.
    ///
    /// The book whose design upgrades its group's look (`SeriesLookV1.upgradeSource(among:)`) is
    /// designed as if the group had no look, so a look from local defaults or the on-device model
    /// gets a design from the run's better tier. When that book's own saved design stays, it
    /// upgrades the look with no request. A book draws its group's look whatever the look's face
    /// letters, as the app draws it (`SeriesDesigns`). A book that draws the look keeps its own
    /// saved design, but a saved copy of an older look, such as one a better tier upgraded or the
    /// reader remade or recolored since, gives way to a copy of the look as it is now, also with
    /// no request.
    ///
    /// At local defaults, a glyph check or series copy whose font can't download counts as one
    /// the face can't letter (`withoutFontOutage(at:else:_:)`), so the book keeps its saved
    /// design or gets one in its system typeface, and the run goes on.
    private func design(
        for book: CloudBook, covers: CoverDownloader, workHash: String, context: WorkContext,
        redesign: (bookID: Int, remakesLook: Bool)?, mode: RunMode
    ) async throws -> Outcome {
        // Looked up even for a redesign, so `saveLook` knows whether the group has a look.
        let savedLook = try await seriesLook(for: book, accountID: context.accountID)
        let runTier = runModel?.tier ?? .local
        let upgradesLook =
            savedLook.map { $0.isUpgraded(at: runTier) && isUpgradeSource(book, of: $0) } ?? false
        // A ledger miss is not proof: another device may have saved this work already. A
        // redesign reads it too, to keep a better tier's design.
        let saved = try await store.savedDesign(accountID: context.accountID, bookID: book.id)
        var redesign = redesign
        // A book requeued after a tier change is decided again at the new tier.
        libraryRedesigns[book.id] = nil
        let inLookGroup =
            SeriesDesigns.matchesSeries(link: book.seriesLink, default: passMatchesSeries)
            && SeriesDesigns.lookKey(of: book, link: book.seriesLink) != nil
        if redesign == nil, let request = libraryRedesign, redesignsLibrary(at: runTier),
            request.books.contains(book.id), let saved,
            let remakesLook = Self.redesignsAll(
                saved, look: savedLook, inLookGroup: inLookGroup, bookID: book.id, for: request)
        {
            redesign = (book.id, remakesLook)
            libraryRedesigns[book.id] = remakesLook
        }
        var forced = redesign != nil
        let recordName = Self.recordName(context.accountID, book)
        let readerChoseCover = await ledger.readerChoseCover(
            recordName: recordName, chosenCover: book.chosenCoverURL)
        // A design that stood in for the run's model when it couldn't answer, such as Private
        // Cloud Compute's or the on-device model's in the backup model's place
        // (`designWithoutBackup`), gives way to the run's model unless the reader edited it. An
        // on-device stand-in gives way by tier too, but while the backup still can't answer, a
        // known stand-in waits a day instead of getting another stand-in from its own tier or a
        // lower one (`newDesign`).
        let redoesStandIn: Bool
        if let saved, !saved.hasReaderEdits {
            redoesStandIn = await ledger.standsIn(
                recordName: recordName, for: runTier, design: saved)
        } else {
            redoesStandIn = false
        }
        let redoesStandInLook =
            redoesStandIn && savedLook.map { Self.isLook($0, madeFrom: saved) } == true
        let look = upgradesLook || redoesStandInLook ? nil : savedLook
        func savedAction(
            coverHash: String, fromChosenCover: Bool = false, newCover: Bool = false
        ) async throws -> SavedDesignAction {
            guard let saved, !redoesStandIn else { return .redesign }
            func action(drawsSeriesLook: Bool) -> SavedDesignAction {
                saved.action(
                    workItemHash: workHash, coverHash: coverHash,
                    readerChoseCover: readerChoseCover || newCover,
                    fromChosenCover: fromChosenCover,
                    runTier: runTier, drawsSeriesLook: drawsSeriesLook,
                    upgradesSeriesLook: upgradesLook)
            }
            // A book draws its group's look whatever its face letters (`SeriesDesigns`). The glyph
            // check waits until it decides, so kept designs cost no font download.
            var result = action(drawsSeriesLook: false)
            if result == .redesign, look != nil { result = action(drawsSeriesLook: true) }
            // A design moves to a new title or author only when its face letters them. Otherwise
            // it stays under its old work-item hash, which the iPhone and Mac still draw on its
            // book and the Apple TV ignores.
            if case .save(let moved) = result, moved.workItemHash != saved.workItemHash {
                let letters = try await withoutFontOutage(at: runTier, else: false) {
                    try await analyzer.letters(book, with: saved.withAllowedFont)
                }
                if !letters { return .keep }
            }
            return result
        }
        func kept(_ design: SpineDesignV1) async -> SpineDesignV1 {
            if upgradesLook, !design.hasReaderEdits {
                await saveLook(from: design, for: book, replacing: false)
            }
            return design
        }
        // A saved design that stays, `moved` to the book's new work-item hash or not. A copy of
        // an older look gives way to a copy of the look the book draws now
        // (`BookAnalyzer.refreshedCopy(of:from:book:workItemHash:)`), without a model request.
        // A moved copy's refresh replaces the copy under the old work-item hash, as the moved
        // copy would, but only while it is the saved design this check read, so colors or a font
        // the reader chose while the check waited for a font download stay, and a check a day
        // later moves the edited design (`runPass`). While Google Fonts is down, the copy stays
        // until a later check.
        func staying(_ design: SpineDesignV1, moved: Bool) async throws -> Outcome {
            var copy: SpineDesignV1?
            if let look {
                do {
                    copy = try await analyzer.refreshedCopy(
                        of: design, from: look, book: book, workItemHash: workHash)
                } catch CompanionError.fontServiceUnavailable {}
            }
            if let copy {
                return .save(copy, source: .seriesCopy, replacing: moved, base: saved ?? design)
            }
            let design = await kept(design)
            return moved ? .save(design, source: .moved) : .keep(design)
        }
        // A design of the book's own cover with the generator's colors and font may come from a
        // default cover that a sync replaced since this device's last check, so its cover
        // downloads below. A series copy's colors come from another book's cover, and a book that
        // draws its series' look shows no design of its own.
        let defaultCoverChanged = await ledger.defaultCoverChanged(
            recordName: recordName, defaultCover: book.defaultCover)
        let mayHaveNewCover =
            saved.map {
                $0.workItemHash != workHash && !$0.hasReaderEdits && !$0.isSeriesReuse
            } == true && look == nil && book.chosenCoverURL == nil
            && book.defaultCover != nil && defaultCoverChanged
        var movedDesign: SpineDesignV1?
        if !forced, let saved, book.chosenCoverURL == nil, !readerChoseCover {
            switch try await savedAction(coverHash: saved.coverHash) {
            case .keep: return try await staying(saved, moved: false)
            case .save(let design):
                guard mayHaveNewCover else { return try await staying(design, moved: true) }
                movedDesign = design
            case .redesign: break
            }
        }
        let cover: CoverImage
        do {
            cover = try await covers.fetch(book.coverCandidates)
        } catch {
            // A missing or unreadable cover leaves the design moved, as without the check. A
            // network or server error fails the book as for any cover download, so the design
            // keeps its old work-item hash and a later run downloads the cover again.
            guard let movedDesign, !Task.isCancelled, !(error is URLError) else { throw error }
            return try await staying(movedDesign, moved: true)
        }
        let fromChosenCover = cover.url == book.chosenCoverURL
        // The one exception to keeping a design: a sync changes a book's default cover only to
        // replace a low-quality cover with a sharper one
        // (`HardcoverClient.coverURLs(edition:book:otherEditions:editionIsInLanguage:previous:)`),
        // so a design of another default cover image, made before the URL changed, is designed
        // again from the new cover at the run's tier, as for a cover the reader chose. The
        // reader's colors and font stay.
        let upgradedCover = mayHaveNewCover && saved?.coverHash != cover.hash
        let choseCover = readerChoseCover || upgradedCover
        let newCover =
            saved?
            .comesFromAnotherCover(
                than: cover.hash, readerChoseCover: choseCover,
                fromChosenCover: fromChosenCover) ?? choseCover
        let remadeLook =
            redesign?.remakesLook == true
            ? savedLook.map { $0.design(bookID: $0.sourceBookID) } : nil
        if forced,
            let better = Self.betterDesign(
                than: runTier, saved: saved, remadeLook: remadeLook,
                newCover: newCover || redoesStandIn)
        {
            forced = false
            dropRedesign(of: book.id)
            snapshot.error = Self.keptMessage(for: better)
        }
        // A saved design from another cover than the reader's choice gives way at any tier, and
        // so do a stand-in for the run's model and, on the book that upgrades its group's look,
        // an untracked copy, whose tier is unknown. A stand-in gives way only while it is the
        // design this check read, so colors or a font the reader chose during the request stay,
        // and so does a redesign from a sharper default cover, which downloads and designs while
        // the reader may recolor the old design, and a library redesign, which leaves a spine
        // the reader edits after asking for it.
        let base =
            redoesStandIn || upgradedCover || libraryRedesigns[book.id] != nil ? saved : nil
        let replacing =
            redoesStandIn
            || saved.map {
                $0.comesFromAnotherCover(
                    than: cover.hash, readerChoseCover: choseCover,
                    fromChosenCover: fromChosenCover) || upgradesLook && $0.isUntrackedCopy
            } ?? false
        if !forced {
            switch (
                try await savedAction(
                    coverHash: cover.hash, fromChosenCover: fromChosenCover,
                    newCover: upgradedCover),
                saved
            ) {
            case (.keep, let saved?): return try await staying(saved, moved: false)
            case (.save(let design), _): return try await staying(design, moved: true)
            default: break
            }
            // Books in one look group share a design so their spines match on the shelf. A book
            // that draws its group's look saves a copy of it, whichever device made the look.
            let source: SpineDesignV1? =
                if let look {
                    look.design(bookID: look.sourceBookID)
                } else if upgradesLook || redoesStandInLook {
                    nil
                } else {
                    try await storedSeriesDesign(for: book, context: context)
                }
            // A copy replaces a saved design only as a new design would
            // (`SpineDesignV1.isOutranked(by:awaitingFont:)`), or for a cover the reader chose.
            // Otherwise the run's tier designs the book.
            if let source {
                let reused = try await withoutFontOutage(at: runTier, else: nil) {
                    try await analyzer.seriesDesign(
                        from: source, book: book, accountID: context.accountID,
                        workItemHash: workHash, coverHash: cover.hash)
                }
                if let reused,
                    replacing
                        || saved.map({
                            $0.isOutranked(by: reused.tier, awaitingFont: reused.awaitsFont)
                        }) ?? true
                {
                    return .save(reused, source: .seriesCopy, replacing: replacing, base: base)
                }
            }
        }
        // A model request is next. The reader's redesign and a design of the cover the reader
        // chose always make theirs, and local defaults send none. A sync's sharper default cover
        // claims like any other design, because every device finds it at once.
        let readerCover = newCover && (readerChoseCover || fromChosenCover)
        // A library redesign claims its books too, so two devices don't both redesign one.
        if !forced || libraryRedesigns[book.id] != nil, !readerCover, runTier > .local,
            !(await store.claimDesign(accountID: context.accountID, bookID: book.id))
        {
            throw ClaimedElsewhere()
        }
        let (made, standsIn) = try await newDesign(
            for: book, cover: cover, workHash: workHash, accountID: context.accountID,
            tier: runTier, standIn: redoesStandIn ? saved?.tier : nil, mode: mode)
        // A redo from a tier below the stand-in, as when the backup's lasting rejection moved the
        // run to the on-device model below a Private Cloud Compute stand-in, keeps the stand-in,
        // still marked (`runPass`), so a later backup run designs the book again. The backup's
        // own design replaces any stand-in, as in `saveLook(from:for:replacing:standIn:)`. A
        // reader's **Redesign spine** (`forced`), a new cover, or a changed work hash still
        // replaces it, as before the backup's rejection.
        if redoesStandIn, !forced, !newCover, let saved, saved.workItemHash == workHash,
            made.tier != .backup, made.tier < saved.tier
        {
            return .keep(await kept(saved))
        }
        // The backup model's lasting rejection moves the run to another tier (`newDesign`), so
        // the redesign is checked again against the tier that made `made`. Without it, the tier
        // rule decides, as on any run, and the fallback's message stays in view.
        if forced,
            Self.betterDesign(
                than: made.tier, saved: saved, remadeLook: remadeLook,
                newCover: newCover || redoesStandIn) != nil
        {
            dropRedesign(of: book.id)
            if let saved, saved.outlasts(made, replacing: replacing) {
                return .keep(await kept(saved))
            }
        }
        return .save(
            made, source: standsIn ? .standIn : .new, replacing: replacing, base: base,
            standIn: redoesStandIn ? saved : nil)
    }

    /// Runs `check`, a glyph check or a series copy that may download a font. At local defaults, a
    /// font that can't download, such as while Google Fonts or the network is unreachable,
    /// gives `fallback` instead of stopping the run, as a new design at that tier falls back to
    /// its system typeface (`BookAnalyzer.design(book:accountID:workItemHash:cover:using:)`).
    /// Other tiers stop the run, because their designs need the font too.
    private func withoutFontOutage<T>(
        at tier: ModelTier, else fallback: T, _ check: () async throws -> T
    ) async throws -> T {
        do {
            return try await check()
        } catch CompanionError.fontServiceUnavailable where tier == .local {
            return fallback
        } catch let error as URLError
            where tier == .local && error.code != .cancelled
            && Self.offlineErrors.contains(error.code)
        {
            return fallback
        }
    }

    /// The design that keeps a redesign at `tier` from replacing the book's `saved` design and
    /// the group's `remadeLook`: whichever of them comes from a tier above the redesign's rank
    /// (`ModelTier.redesignRank`), so a chosen model's redesign replaces Private Cloud Compute's
    /// designs too. A cover the reader chose since (`newCover`) lets the redesign replace both.
    static func betterDesign(
        than tier: ModelTier, saved: SpineDesignV1?, remadeLook: SpineDesignV1?, newCover: Bool
    ) -> SpineDesignV1? {
        let rank = tier.redesignRank
        return newCover ? nil : [saved, remadeLook].compactMap { $0 }.first { $0.tier > rank }
    }

    /// Designs `book` at the run's tier, and returns the design and whether Apple's model made it
    /// in the backup model's place (`designWithoutBackup`).
    ///
    /// A lasting rejection by the backup model, such as a revoked key, an unknown model name, or
    /// an account without credit (`ProviderError.isLasting`), would repeat for every book. The
    /// app remembers it until the reader changes the backup model's settings or starts
    /// **Generate now** (`SpineDesigner.rejection`), so this run and later ones design with the
    /// best tier below the backup, down to local defaults, and the Spines tab shows the
    /// rejection. When the tier found can take no request now, such as Private Cloud Compute at
    /// its daily limit, the rejection stops the run. A rejection that arrives after the reader
    /// replaced the key fails only this book, because it says nothing about the new key.
    ///
    /// A refusal, such as an HTTP 400 or a reply without an answer, fails only this book
    /// (`BookAnalyzer.modelFailure(_:)`), unless it is the third book in a row that the backup
    /// refuses with the same message (`RefusalStreak`). That refusal counts as a lasting
    /// rejection for later books, and the three books keep their failures. With several books
    /// in flight, the streak counts the answers in the order they arrive.
    ///
    /// A backup model request that may pass on a later try, such as after a timeout or a server
    /// error (`CompanionError.providerUnreachable`), retries `unreachableRetries` times, after
    /// about 2 and then 4 seconds. Then Apple's best model available designs the book, and
    /// without one the book alone fails (`designWithoutBackup`), so one slow request never stops
    /// the run. A book whose saved design already stands in for the backup (`standIn`, that
    /// design's tier) gets a new stand-in only from a better tier, such as Private Cloud Compute
    /// over the on-device model's stand-in. Otherwise it fails, so it keeps that design, still
    /// marked as a stand-in, rather than getting another one on every run until the backup
    /// answers. The `unreachableBookLimit`th book in a
    /// row that can't reach the backup, counted in the order the answers arrive, throws
    /// `CompanionError.modelBusy` instead, which pauses the run as a rate limit does and leaves
    /// the book queued for the next run. Any other answer from the backup starts the count again.
    ///
    /// `tier` is the run's tier when this book's check began. When another book's lasting
    /// rejection has moved the run below it, or is moving it, this throws `TierChanged`, and
    /// the pass checks the book again at the new tier, which designs one book at a time. So the
    /// run falls back once, however many books were in flight.
    private func newDesign(
        for book: CloudBook, cover: CoverImage, workHash: String, accountID: String,
        tier: ModelTier, standIn: ModelTier?, mode: RunMode
    ) async throws -> (design: SpineDesignV1, standsIn: Bool) {
        guard let model = runModel else { throw CompanionError.modelUnavailable }
        if model.tier != tier || model.tier == .backup && backupRejected { throw TierChanged() }
        func design(using model: ModelStatus) async throws -> SpineDesignV1 {
            try await designBook(book, accountID, workHash, cover, model)
        }
        guard model.tier == .backup else { return (try await design(using: model), false) }
        // Read as the book's design begins and held in memory, so a rejection that arrives after
        // the reader replaced the key isn't remembered for the new one. The provider's requests
        // read the Keychain again, so a key replaced during the design makes the rejection
        // count for this book alone.
        let key = model.designer.provider.isBuiltIn ? nil : model.designer.provider.key.read()
        // A request that timed out or got a server error may pass, so the book tries again
        // after growing waits, as Hardcover queries do.
        func retried() async throws -> SpineDesignV1 {
            for retry in 1...Self.unreachableRetries {
                do {
                    return try await design(using: model)
                } catch CompanionError.providerUnreachable {
                    try await sleep(.seconds(Double(1 << retry) + .random(in: 0...1)))
                    if backupRejected { throw TierChanged() }
                }
            }
            return try await design(using: model)
        }
        // Any outcome but another refusal ends the streak, which this request reads when its
        // answer arrives.
        do {
            let made = try await retried()
            refusals = RefusalStreak()
            unreachableBooks = 0
            return (made, false)
        } catch CompanionError.providerUnreachable {
            refusals = RefusalStreak()
            if backupRejected { throw TierChanged() }
            // Several books in a row point to an outage rather than one slow request.
            unreachableBooks += 1
            if unreachableBooks >= Self.unreachableBookLimit {
                throw CompanionError.modelBusy(nil)
            }
            return (
                try await designWithoutBackup(using: design, above: standIn ?? .local, mode: mode),
                true
            )
        } catch CompanionError.providerRejected(let reason) {
            refusals = RefusalStreak()
            unreachableBooks = 0
            if backupRejected { throw TierChanged() }
            // A rejection of a replaced key fails only this book, and the run keeps its tier.
            guard
                let next = try await fallBack(from: model, rejection: reason, key: key, mode: mode)
            else { throw CompanionError.providerRefused(reason) }
            return (try await design(using: next), false)
        } catch CompanionError.providerRefused(let reason) {
            unreachableBooks = 0
            // After the run's move to another tier, that tier designs the book, as it designs
            // every book after the refusal that moved the run.
            if backupRejected { throw TierChanged() }
            if refusals.isLasting(after: reason) {
                _ = try await fallBack(from: model, rejection: reason, key: key, mode: mode)
            }
            throw CompanionError.providerRefused(reason)
        } catch {
            refusals = RefusalStreak()
            unreachableBooks = 0
            throw error
        }
    }

    /// Designs one book that the backup model couldn't answer, after its retries, with the best of
    /// Apple's models available now: Private Cloud Compute or the on-device model. The run keeps
    /// its tier, and the pass records the design as a stand-in for the backup
    /// (`WorkLedger.Entry.standInFor`), so a later run's backup model designs the book again,
    /// even over Private Cloud Compute's design.
    /// Throws `CompanionError.providerUnreachable`, which fails only this book, when neither
    /// model can take the request, the best one available is not above `floor`, or the model
    /// can't design this book or doesn't answer within its limit. Other errors, such as a Google Fonts outage, a reached quota, or
    /// a lost network, stop the run as at any tier.
    ///
    /// Apple's tiers design one book at a time (`backupConcurrency`), so when several books in
    /// flight reach this, each waits for the one before it (`fallbackTurn`).
    private func designWithoutBackup(
        using design: (ModelStatus) async throws -> SpineDesignV1, above floor: ModelTier,
        mode: RunMode
    ) async throws -> SpineDesignV1 {
        while let turn = fallbackTurn { await turn.value }
        let (done, finish) = AsyncStream<Void>.makeStream()
        fallbackTurn = Task { for await _ in done {} }
        defer {
            finish.finish()
            fallbackTurn = nil
        }
        // The backup's lasting rejection, during the wait, moved the run to another tier.
        if backupRejected { throw TierChanged() }
        var next: ModelStatus
        if let pinnedFallback {
            next = pinnedFallback
        } else {
            next = await analyzer.status(for: .appleOnly)
        }
        guard next.tier > max(floor, .local), Self.modelStop(next, mode: mode) == nil else {
            throw CompanionError.providerUnreachable
        }
        do {
            return try await design(next)
        } catch CompanionError.modelUnavailable, CompanionError.modelTimedOut {
            throw CompanionError.providerUnreachable
        } catch let error where !Task.isCancelled && Self.disposition(of: error) == .skipBook {
            throw CompanionError.providerUnreachable
        }
    }

    /// Remembers `rejection` as the backup model's lasting rejection of `model`'s settings
    /// (`SpineDesigner.rememberRejection(_:sentKey:)`) and moves the run to the best tier without
    /// it, which it returns. Returns `nil`, and changes nothing, when this device's key is no
    /// longer `key`, the one it held when the rejected book's design began. Throws
    /// `CompanionError.providerRejected`, which stops the run, when that tier can take no request
    /// now.
    private func fallBack(
        from model: ModelStatus, rejection: String, key: String?, mode: RunMode
    ) async throws -> ModelStatus? {
        guard model.designer.rememberRejection(rejection, sentKey: key) else { return nil }
        // Set before the status read, so books in flight that the backup rejects meanwhile leave
        // the move to this one (`newDesign`).
        backupRejected = true
        var next: ModelStatus
        if let pinnedFallback {
            next = pinnedFallback
        } else {
            next = await analyzer.status(for: .appleOnly)
        }
        next.backupUnavailableReason = rejection
        guard Self.modelStop(next, mode: mode) == nil else {
            throw CompanionError.providerRejected(rejection)
        }
        runModel = next
        snapshot.model = next
        snapshot.error = Self.fallbackMessage(rejection: rejection, next: next)
        publish()
        return next
    }

    /// The Spines tab's message when the backup model's `rejection` moves runs to `next`.
    static func fallbackMessage(rejection: String, next: ModelStatus) -> String {
        let sentence = rejection.hasSuffix(".") ? rejection : rejection + "."
        return
            "\(sentence) Bookworms uses \(inSentence(next)) until you change your model settings or \(ThisDevice.press) Generate now."
    }

    /// The run's message when a redesign keeps `design`, which a better tier made.
    static func keptMessage(for design: SpineDesignV1) -> String {
        "\(design.madeBy) made this spine, so it stays. \(redesignAdvice)"
    }

    /// What the reader can do to redesign a spine whose model ranks above this device's
    /// (`ModelTier.redesignRank`), naming where the controls are, because a book's details show
    /// it away from the Spines tab. Every chosen model ranks with Private Cloud Compute for
    /// redesigns, so setting up a model under **Choose model** lets this device redesign any
    /// spine. The text sets labels off with quotes, because the run's message also shows it as
    /// plain text.
    static let redesignAdvice =
        "To redesign this spine here, open “Choose model” in the Spines tab and set up your own model."

    /// `status`'s model as a message names it within a sentence.
    static func inSentence(_ status: ModelStatus) -> String {
        switch status.tier {
        case .privateCloudCompute: "Private Cloud Compute"
        case .backup: status.designerName
        case .onDevice: "Apple's on-device model"
        case .local: "default styling"
        }
    }

    /// Returns the series look `book` draws: its look group's saved look, when `book` matches its
    /// series' spine (`SeriesDesigns.matchesSeries(link:default:)`).
    private func seriesLook(for book: CloudBook, accountID: String) async throws -> SeriesLookV1? {
        guard SeriesDesigns.matchesSeries(link: book.seriesLink, default: passMatchesSeries),
            let key = SeriesDesigns.lookKey(of: book, link: book.seriesLink)
        else { return nil }
        if let known = looks[key] { return known }
        let look = try await store.seriesLooks(accountID: accountID, keys: [key])[key]
        looks[key] = .some(look)
        return look
    }

    /// Makes `design`, a new design at the run's tier, the series look of `book`'s look group
    /// when the group has none, so the group's first design decides its look. A look another
    /// device saved first wins unless `design` outranks it. When `book` is the source that
    /// upgrades the group's look (`isUpgradeSource(_:of:)`), `design` replaces a look that the
    /// reader never edited and that `design` outranks, such as one from local defaults or the
    /// on-device model when `design` comes from a better tier, or one that awaits its font
    /// (`SeriesLookV1.isUpgraded(at:awaitingFont:)`), keeping its creation date. With
    /// `replacing`, a group's saved look is made again from `design` instead. After an upgrade
    /// or a remake, the group's other books copy the new look (`refreshCopies(of:besides:)`). A
    /// failed save leaves the group to the rank rule (`storedSeriesDesign`) or its old look
    /// until a later design or the app's catch-up saves one, or, for an upgrade, until the
    /// book's next check.
    ///
    /// `standIn` is the stand-in that `design` replaces. A saved look made from it
    /// (`isLook(_:madeFrom:)`) is upgraded from `design` when `design` comes from the backup
    /// model, which the stand-in stood in for, or from the stand-in's tier or better, while the
    /// group's record still holds the look this pass read. A design from a lower tier, such as
    /// one made after the backup's lasting rejection moved the run to the on-device model
    /// (`fallBack`), leaves the look to the tier rule.
    ///
    /// With `keepsNewerEdits`, for a library redesign, a remake saves only while the group's
    /// record holds the look this pass read, so a look the reader edited since stays.
    private func saveLook(
        from design: SpineDesignV1, for book: CloudBook, replacing: Bool,
        standIn: SpineDesignV1? = nil, keepsNewerEdits: Bool = false
    ) async {
        // `design(for:...)` looked up the group's look, when the book matches its series' spine.
        guard SeriesDesigns.matchesSeries(link: book.seriesLink, default: passMatchesSeries),
            let key = SeriesDesigns.lookKey(of: book, link: book.seriesLink),
            let saved = looks[key]
        else { return }
        do {
            var look: SeriesLookV1
            // Whether `look` replaces a look that the group's other books may have copied.
            var replaced = true
            if let saved, replacing {
                look = saved.remade(from: design, at: Date())
                if keepsNewerEdits {
                    try await store.saveEdited(look, replacing: saved)
                } else {
                    try await store.save(look)
                }
            } else if let saved, let standIn,
                design.tier == .backup || design.tier >= standIn.tier,
                Self.isLook(saved, madeFrom: standIn)
            {
                look = saved.upgraded(from: design, at: Date())
                // A look the reader edited, or another device remade, since this pass read it
                // stays: the save throws `designChanged` instead.
                try await store.saveEdited(look, replacing: saved)
            } else {
                if let saved {
                    look = saved
                } else {
                    look = try await store.createLook(
                        SeriesLookV1(design: design, key: key, createdAt: Date()))
                }
                // The saved look, or a look another device created first.
                if look.isUpgraded(at: design.tier, awaitingFont: design.awaitsFont),
                    isUpgradeSource(book, of: look)
                {
                    look = try await store.upgradeLook(look.upgraded(from: design, at: Date()))
                } else if saved != nil {
                    return
                } else {
                    replaced = false
                }
            }
            looks[key] = .some(look)
            continuation.yield(.savedLook(look))
            if replaced { await refreshCopies(of: look, besides: book.id) }
        } catch {
            let nsError = error as NSError
            generationLog.error(
                "Series look not saved: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)"
            )
        }
    }

    /// Saves a new copy of `look` for each other book of its group whose saved design copies an
    /// older look (`BookAnalyzer.refreshedCopy(of:from:book:workItemHash:)`), so the whole group
    /// follows a look that this run upgraded or remade without waiting for each book's next
    /// check. It sends no model request and downloads no cover. A failed read or save leaves that
    /// book's copy until its next check, which refreshes it the same way.
    private func refreshCopies(of look: SeriesLookV1, besides bookID: Int) async {
        for mate in lookGroups[look.key] ?? []
        where mate.id != bookID && !mate.coverCandidates.isEmpty {
            guard !Task.isCancelled else { return }
            do {
                guard
                    let saved = try await store.savedDesign(
                        accountID: look.accountID, bookID: mate.id),
                    let copy = try await analyzer.refreshedCopy(
                        of: saved, from: look, book: mate,
                        workItemHash: CloudContract.workItemHash(
                            accountID: look.accountID, book: mate))
                else { continue }
                // A copy under the book's new metadata replaces the old copy, as on its check,
                // but only while it is the design read above, so a recolor or font choice saved
                // since stays.
                let kept = try await store.save(
                    copy, replacing: copy.workItemHash != saved.workItemHash,
                    ifUnchangedFrom: saved)
                bookDesigns[mate.id] = kept
                continuation.yield(.saved(kept))
                // The mate's own check, later in the pass, counts it for a library redesign.
                if Self.saveWon(copy, kept: kept) {
                    batchRedesigned.insert(mate.id)
                }
            } catch {
                let nsError = error as NSError
                generationLog.error(
                    "Series copy not refreshed: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)"
                )
            }
        }
    }

    /// Whether `look` is an unedited copy of `design`, as the app's catch-up makes from a group's
    /// first design (`SeriesDesigns.missingLooks`) or an upgrade makes from a better tier's design
    /// (`SeriesLookV1.upgraded(from:at:)`). A look the reader remade or edited sets `editedAt`, so
    /// it never matches.
    static func isLook(_ look: SeriesLookV1, madeFrom design: SpineDesignV1?) -> Bool {
        guard let design, look.editedAt == nil else { return false }
        var copy = SeriesLookV1(design: design, key: look.key, createdAt: look.createdAt)
        copy.remadeAt = look.remadeAt
        return look == copy
    }

    /// Whether `book` is the book of this pass's library whose design upgrades `look`
    /// (`SeriesLookV1.upgradeSource(among:)`).
    private func isUpgradeSource(_ book: CloudBook, of look: SeriesLookV1) -> Bool {
        look.upgradeSource(among: lookGroups[look.key] ?? []) == book.id
    }

    /// Returns the saved design of `book`'s source in a look group without a saved look, by the
    /// rank rule the app draws with (`SeriesDesigns.sources(of:lends:)`), when that source is
    /// another book with a usable saved design, from any generator, made for that book as it is
    /// now (`SeriesDesigns.isCurrent(_:for:)`).
    ///
    /// A design lends here only when its stored font is allowed (`SeriesDesigns.isUsableSource`),
    /// while the app judges a design in its allowed upright face, so a run never saves a copy
    /// that names a blocked font, such as Impact. The later books of such a group get designs
    /// of their own.
    ///
    /// A source ranks before the books that draw with it and is always designed from its own
    /// cover: a redesign from a new cover, or a newly read first book, changes the group.
    private func storedSeriesDesign(
        for book: CloudBook, context: WorkContext
    ) async throws -> SpineDesignV1? {
        guard SeriesDesigns.matchesSeries(link: book.seriesLink, default: passMatchesSeries),
            let key = SeriesDesigns.lookKey(of: book, link: book.seriesLink)
        else { return nil }
        // Every earlier book in the group, usable or not, decides which of them are roots.
        let earlier = (lookGroups[key] ?? [])
            .filter {
                $0.id != book.id && SeriesDesigns.ranksBefore($0, book)
            }
        guard !earlier.isEmpty else { return nil }
        for mate in earlier where checkedBooks.insert(mate.id).inserted {
            bookDesigns[mate.id] = try await store.savedDesign(
                accountID: context.accountID, bookID: mate.id)
        }
        let designs = earlier.reduce(into: [Int: SpineDesignV1]()) { designs, mate in
            if let design = bookDesigns[mate.id], SeriesDesigns.isUsableSource(design),
                SeriesDesigns.isCurrent(design, for: mate)
            {
                designs[mate.id] = design
            }
        }
        let source =
            SeriesDesigns.sources(
                of: earlier + [book], matchSeriesSpines: passMatchesSeries
            ) { designs[$0.id] != nil }[book.id]
        return source.flatMap { designs[$0] }
    }

    /// Reads the run's model status, which sends no model request, and shows it in the snapshot.
    ///
    /// A run's first read picks its tier (`BookAnalyzer.status(for:)`). Later reads keep that
    /// tier and watch its availability and quota. Only the backup model's lasting rejection
    /// moves a run to another tier (`newDesign`); a tier that becomes unavailable stops the run
    /// (`stopForModel(_:mode:)`).
    private func readModel() async -> ModelStatus {
        var status: ModelStatus
        // A pin stands in for the device's best tier, so the tier that the backup's lasting
        // rejection moves the run to (`fallBack`) replaces it, as it replaces the device's.
        if let pinnedStatus, !backupRejected {
            status = pinnedStatus
        } else if let runModel {
            status = await analyzer.status(of: runModel.tier, designer: runModel.designer)
            // While a lasting rejection moves the run off the backup (`fallBack`), the backup's
            // status reads as rejected, and the move picks the run's next tier.
            if backupRejected, runModel.tier == .backup { return self.runModel ?? runModel }
            status.pccUnavailableReason = runModel.pccUnavailableReason
            status.backupUnavailableReason = runModel.backupUnavailableReason
            status.onDeviceUnavailableReason = runModel.onDeviceUnavailableReason
        } else {
            status = await bestStatus()
        }
        runModel = status
        snapshot.model = status
        return status
    }

    /// The best tier's status (`BookAnalyzer.status(for:)`), or the pinned status.
    private func bestStatus() async -> ModelStatus {
        if let pinnedStatus { return pinnedStatus }
        return await analyzer.status()
    }

    /// How many books the pass designs at once: `backupConcurrency` at the backup tier for remote
    /// providers until a lasting rejection, and one for Apple's tiers and Bookworms' local Mac
    /// model, which runs on this Mac's GPU.
    private var concurrency: Int {
        runModel?.tier == .backup && runModel?.designer.provider != .bookworms && !backupRejected
            ? Self.backupConcurrency : 1
    }

    /// Stops the run when `status` says its model should get no more requests.
    private func stopForModel(_ status: ModelStatus, mode: RunMode) -> Bool {
        guard let reason = Self.modelStop(status, mode: mode) else { return false }
        stop(reason.message, retryAfter: reason.retryAfter)
        return true
    }

    /// Returns the books of `books` that the ledger says a run checks at `upgradeTier`
    /// (`upgradeTier(_:mode:)`), and whether another book waits only for `tier`, the run's, to
    /// take requests again, such as an upgrade held back by Private Cloud Compute's daily limit.
    ///
    /// Books that need a check at any tier, such as new books or books whose metadata changed,
    /// come first, in library order, and books queued only to upgrade a weaker tier's design
    /// follow, so a daily limit spent on upgrades never holds back a new book's first spine.
    static func work(
        _ books: [CloudBook], accountID: String, ledger: WorkLedger, tier: ModelTier,
        upgradeTier: ModelTier
    ) async -> (queue: [CloudBook], upgradeWaits: Bool) {
        var queue: [CloudBook] = []
        var upgrades: [CloudBook] = []
        var upgradeWaits = false
        for book in books {
            let workHash = CloudContract.workItemHash(accountID: accountID, book: book)
            func needsCheck(at tier: ModelTier) async -> Bool {
                await ledger.needsCheck(
                    recordName: recordName(accountID, book), workItemHash: workHash,
                    chosenCover: book.chosenCoverURL, runTier: tier)
            }
            if await needsCheck(at: upgradeTier) {
                if await needsCheck(at: .local) {
                    queue.append(book)
                } else {
                    upgrades.append(book)
                }
            } else if !upgradeWaits, upgradeTier < tier {
                upgradeWaits = await needsCheck(at: tier)
            }
        }
        return (queue + upgrades, upgradeWaits)
    }

    /// The tier a run passes to `WorkLedger.needsCheck`, so that a book whose last check ran at
    /// a tier that the run's tier replaces (`ModelTier.isReplaced(by:)`) is checked again at
    /// once: the run's tier, or `.local`, which queues no upgrade, when the run would stop for
    /// its model (`modelStop(_:mode:)`), such as at Private Cloud Compute's daily limit. That
    /// run queues only the books it would queue without tiers. With none, it still stops for its
    /// model when upgrades wait, so the charging task runs again at the reset. The daily limit
    /// also stops a run partway through upgrades.
    static func upgradeTier(_ status: ModelStatus, mode: RunMode) -> ModelTier {
        modelStop(status, mode: mode) == nil ? status.tier : .local
    }

    private func stop(_ message: String, retryAfter: Date?, cause: (any Error)? = nil) {
        snapshot.phase = WorkerSnapshot.pausedPhase
        snapshot.error = message
        snapshot.retryAfter = retryAfter
        if case .batteryRateLimited = cause as? CompanionError { snapshot.waitsForPower = true }
    }

    private func publish() { continuation.yield(.status(snapshot)) }

    /// Returns why the run's model should get no more requests in this run, or `nil` to continue.
    /// Only Private Cloud Compute has a daily quota.
    ///
    /// A run's tier becomes unavailable during the run, or at its start only for a backup model
    /// whose saved key the Keychain refused to read (`ModelStatus.waitsForKey`), because a run
    /// otherwise starts with the best available tier and local defaults are always available.
    /// That stop sets no retry date, so the next run, which picks the best tier again, starts as
    /// soon as it is scheduled, except that a wait for the key retries after `keyRetryDelay`.
    static func modelStop(_ status: ModelStatus, mode: RunMode, now: Date = Date()) -> (
        message: String, retryAfter: Date?
    )? {
        guard status.isAvailable else {
            return (
                status.unavailableReason ?? CompanionError.modelUnavailable.localizedDescription,
                status.waitsForKey ? now.addingTimeInterval(keyRetryDelay) : nil
            )
        }
        switch status.quota {
        case .limitReached:
            return (
                CompanionError.quotaReached(status.quotaResetDate).localizedDescription,
                status.quotaResetDate
            )
        case .approachingLimit where mode == .background:
            return (
                "Paused near today's Private Cloud Compute limit. \(ThisDevice.press.capitalized) Generate now to keep designing.",
                status.quotaResetDate
            )
        default:
            return nil
        }
    }

    /// Decides whether an error stops the run or fails only the current book.
    ///
    /// Quota, model service, Google Fonts service, iCloud, and connectivity errors stop the run so
    /// later books are not spent on a request that cannot succeed now. A full iCloud storage plan
    /// waits `lastingStopDelay`, because it does not clear by itself. Errors tied to one book's
    /// cover or design fail that book. A cover host that is unreachable while the network works
    /// fails the book, so one dead link cannot block the queue on every run. A timeout or a
    /// dropped connection can come from either, so it fails the book and stops the run.
    static func disposition(of error: any Error, now: Date = Date()) -> Disposition {
        switch error {
        case let error as CompanionError:
            switch error {
            case .invalidCover, .coverTooLarge, .invalidDesign, .providerRefused,
                .providerUnreachable:
                return .skipBook
            case .coverTextTimedOut: return .skipBookAndStop(retryAfter: nil)
            // Apple's model didn't answer the request or its second sending. Its service is
            // likely stalled, so the run tries the other books later.
            case .modelTimedOut:
                return .skipBookAndStop(retryAfter: now.addingTimeInterval(busyRetryDelay))
            case .coverTextBusy: return .stopRun(retryAfter: now.addingTimeInterval(busyRetryDelay))
            case .quotaReached(let resetDate): return .stopRun(retryAfter: resetDate)
            case .keyUnreadable: return .stopRun(retryAfter: now.addingTimeInterval(keyRetryDelay))
            case .modelBusy(let retryAfter), .fontServiceUnavailable(let retryAfter),
                .batteryRateLimited(let retryAfter):
                return .stopRun(retryAfter: retryAfter ?? now.addingTimeInterval(busyRetryDelay))
            default: return .stopRun(retryAfter: nil)
            }
        case let error as CKError where error.code == .quotaExceeded:
            return .stopRun(retryAfter: now.addingTimeInterval(lastingStopDelay))
        case let error as CKError:
            let transient: Set<CKError.Code> = [
                .networkUnavailable, .networkFailure, .requestRateLimited, .zoneBusy,
                .serviceUnavailable, .notAuthenticated, .accountTemporarilyUnavailable,
            ]
            // Other codes, such as a schema the production container lacks, usually affect
            // every save, so stop after this book instead of spending the quota on the rest.
            guard transient.contains(error.code) else { return .skipBookAndStop(retryAfter: nil) }
            return .stopRun(retryAfter: error.retryAfterSeconds.map { now.addingTimeInterval($0) })
        case let error as URLError:
            if offlineErrors.contains(error.code) { return .stopRun(retryAfter: nil) }
            if [.timedOut, .networkConnectionLost].contains(error.code) {
                return .skipBookAndStop(retryAfter: nil)
            }
            return .skipBook
        case is CancellationError:
            return .stopRun(retryAfter: nil)
        default:
            return .skipBook
        }
    }

    /// The status message for an error that stops the run.
    ///
    /// A network that a policy refused, which only the background cover downloader sets, reads
    /// as waiting for Wi-Fi rather than as offline.
    static func message(for error: any Error) -> String {
        switch error {
        case let error as CompanionError:
            return error.errorDescription ?? error.localizedDescription
        case let error as CKError where error.code == .quotaExceeded:
            return "Your iCloud storage is full. Free up space so Bookworms can save spines."
        case let error as URLError where error.networkUnavailableReason != nil:
            return
                "Waiting for Wi-Fi. Generation while charging does not use cellular data or Low Data Mode."
        default:
            return iCloudMessage(for: error) ?? error.localizedDescription
        }
    }

    /// The reader's sentence for a CloudKit error whose own text isn't written for readers: no
    /// iCloud account, or no connection to iCloud. `nil` for any other error.
    static func iCloudMessage(for error: any Error) -> String? {
        switch (error as? CKError)?.code {
        case .notAuthenticated: CompanionError.noICloudAccount.errorDescription
        case .networkUnavailable, .networkFailure:
            "Bookworms couldn't reach iCloud. Check your connection and try again."
        default: nil
        }
    }

    private static func recordName(_ accountID: String, _ book: CloudBook) -> String {
        CloudContract.designRecordName(accountID: accountID, bookID: book.id)
    }
}
