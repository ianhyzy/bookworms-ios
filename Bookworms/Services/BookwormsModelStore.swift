#if os(macOS)
    import BackgroundAssets
    import Foundation
    import Observation
    import Synchronization
    import System
    import os

    /// Manages local availability and Apple-Hosted Background Assets delivery of the Mac-only
    /// `Qwen3.5-2B` spine model (`qwen35_2b_vis_bf16`, `1,668 MiB` on-demand asset pack) paired
    /// with the bundled LoRA adapter in `MacModelAdapter/`.
    ///
    /// Resolution order:
    /// 1. Container-local dev directory (`Application Support/Bookworms/Models/qwen35_2b_vis_bf16`)
    ///    so local `gay.ian.Bookworms.Mac` builds work without App Store Connect hosting.
    /// 2. Apple-Hosted Background Assets (`AssetPackManager.shared`, `onDemand` policy) for
    ///    TestFlight, App Store, and `xcrun ba-serve` builds.
    @MainActor
    @Observable
    final class BookwormsModelStore {
        static let shared = BookwormsModelStore()

        // App Store Connect `assetPackIdentifier` allows only ASCII letters, digits, and hyphens
        // (no dots or underscores).
        nonisolated static let assetPackID = "mac-spine-model-qwen35-2b-v1"
        nonisolated static let variantDirectoryName = "qwen35_2b_vis_bf16"
        nonisolated static let minimumFreeDiskBytes: Int64 = 2_200_000_000

        /// Required base model files and their expected byte sizes.
        nonisolated static let requiredBaseFiles: [String: Int64] = [
            "config.json": 3_113,
            "model.safetensors": 1_722_271_785,
            "model.safetensors.index.json": 81_722,
            "chat_template.jinja": 7_755,
            "preprocessor_config.json": 390,
            "processor_config.json": 1_300,
            "tokenizer.json": 19_989_343,
            "tokenizer_config.json": 1_139,
            "video_preprocessor_config.json": 385,
            "vocab.json": 6_722_759,
        ]

        nonisolated static let requiredAdapterFiles: [String] = [
            "adapter_config.json",
            "adapters.safetensors",
        ]

        enum State: Equatable, Sendable {
            case notDownloaded
            case downloading(fraction: Double?)
            case ready
            case failed(String)

            var isDownloading: Bool {
                if case .downloading = self { true } else { false }
            }
        }

        nonisolated private static let log = Logger(
            subsystem: "gay.ian.Bookworms.iOS", category: "local-model")

        private(set) var state: State = .notDownloaded {
            didSet { Self.syncedState.withLock { $0 = state } }
        }

        /// Thread-safe mirror of `state` for synchronous `SpineDesigner.readiness()` calls off the
        /// main actor without crossing into `@MainActor`.
        nonisolated private static let syncedState = Mutex<State>(probeInitialState())
        @ObservationIgnored private var downloadTask: Task<Void, Never>?
        @ObservationIgnored private var observerTask: Task<Void, Never>?
        @ObservationIgnored private var activeDownloadID: UInt64 = 0

        private init() {
            state = Self.syncedState.withLock { $0 }
        }

        /// Container-local development override directory for `gay.ian.Bookworms.Mac` builds.
        nonisolated static var devModelDirectory: URL {
            URL.applicationSupportDirectory.appending(
                path: "Bookworms/Models/\(variantDirectoryName)", directoryHint: .isDirectory)
        }

        /// Bundled LoRA adapter directory inside the Mac app's Resources.
        nonisolated static var bundledAdapterDirectory: URL? {
            Bundle.main.resourceURL?
                .appending(
                    path: "MacModelAdapter", directoryHint: .isDirectory)
        }

        /// Whether this bundle declares managed Background Assets in its Info.plist (false in
        /// ad-hoc test/visual-check copies without entitlements).
        nonisolated static var hasManagedAssetPacks: Bool {
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                && (Bundle.main.object(forInfoDictionaryKey: "BAHasManagedAssetPacks") as? Bool)
                    == true
        }

        /// Synchronous readiness problem for `SpineDesigner.readiness()`, or `nil` when ready.
        nonisolated static func readinessProblem() -> String? {
            switch syncedState.withLock({ $0 }) {
            case .ready, .notDownloaded:
                // Re-check local availability in case dev files appeared or were removed.
                Self.isLocallyAvailable(verifyPackFiles: false) ? nil : "Model not downloaded."
            case .downloading(let fraction):
                Self.downloadingStatusText(fraction: fraction)
            case .failed(let message):
                message
            }
        }

        /// Short status text for Settings' **Model** row subtitle; `nil` when ready so normal state
        /// shows no extra status label.
        var settingsStatusText: String? {
            switch state {
            case .ready: nil
            case .notDownloaded: "Model not downloaded."
            case .downloading(let fraction): Self.downloadingStatusText(fraction: fraction)
            case .failed(let message): message
            }
        }

        nonisolated static func downloadingStatusText(fraction: Double?) -> String {
            if let fraction, fraction.isFinite, fraction > 0 {
                let percent = max(1, min(99, Int((fraction * 100).rounded())))
                return "Downloading model… \(percent)%"
            }
            return "Downloading model…"
        }

        /// Refreshes local availability without starting a network download.
        func refreshStatus() {
            guard downloadTask == nil else { return }
            let startID = activeDownloadID
            Task {
                let ready = await Self.checkLocalReadiness()
                guard downloadTask == nil, activeDownloadID == startID else { return }
                if ready {
                    let wasReady = state == .ready
                    state = .ready
                    await notifyModelStatus(becameReady: !wasReady)
                } else if case .ready = state {
                    state = .notDownloaded
                    await notifyModelStatus()
                }
            }
        }

        /// Ensures the model is available locally, starting an `onDemand` Background Assets
        /// download if neither the dev directory nor the asset pack is ready yet.
        func ensureAvailable() {
            guard downloadTask == nil else { return }
            activeDownloadID &+= 1
            let id = activeDownloadID
            downloadTask = Task {
                defer {
                    if activeDownloadID == id {
                        downloadTask = nil
                        observerTask?.cancel()
                        observerTask = nil
                    }
                }
                let ready = await Self.checkLocalReadiness()
                guard !Task.isCancelled, activeDownloadID == id else { return }
                if ready {
                    state = .ready
                    await notifyModelStatus(becameReady: true)
                    return
                }
                guard Self.hasValidBundledAdapter() else {
                    state = .failed("Model files are missing from this app.")
                    await notifyModelStatus()
                    return
                }
                guard Self.hasManagedAssetPacks else {
                    state = .failed("Model download isn't available in this build.")
                    await notifyModelStatus()
                    return
                }
                if let free = Self.availableDiskBytes(), free < Self.minimumFreeDiskBytes {
                    state = .failed("Not enough free disk space (needs 2.2 GB).")
                    await notifyModelStatus()
                    return
                }
                await performManagedDownload(id: id)
            }
        }

        /// Cancels an in-flight download. `AssetPackManager` retains partial progress for resume.
        func cancelDownload() {
            activeDownloadID &+= 1
            downloadTask?.cancel()
            downloadTask = nil
            observerTask?.cancel()
            observerTask = nil
            if state.isDownloading {
                state = .notDownloaded
                Task { await GenerationController.shared.refreshModelStatus() }
            }
        }

        /// Resolves the validated base model directory and bundled LoRA adapter directory off the
        /// main actor for inference. Never persists the asset-pack URL beyond the current process.
        @concurrent nonisolated static func resolveModelAndAdapter() async throws -> (
            model: URL, adapter: URL
        ) {
            guard let adapterDir = Self.validBundledAdapterDirectory() else {
                throw CompanionError.providerRejected("Model files are missing from this app.")
            }
            let devDir = Self.devModelDirectory
            if Self.validateDirectory(devDir, expected: Self.requiredBaseFiles) {
                return (devDir, adapterDir)
            }
            guard Self.isManagedPackAvailableLocally else {
                throw CompanionError.providerRejected("Model not downloaded.")
            }
            let packURL: URL
            do {
                packURL = try AssetPackManager.shared.url(for: FilePath(Self.variantDirectoryName))
            } catch let error as CancellationError {
                throw error
            } catch {
                Self.log.error(
                    "Asset pack URL lookup failed: \(String(describing: error), privacy: .public)"
                )
                throw CompanionError.providerRejected(
                    "Couldn't open the downloaded model. Download it again in Settings.")
            }
            guard Self.validateDirectory(packURL, expected: Self.requiredBaseFiles) else {
                throw CompanionError.providerRejected(
                    "The downloaded model is incomplete. Download it again in Settings.")
            }
            return (packURL, adapterDir)
        }

        private func notifyModelStatus(becameReady: Bool = false) async {
            if becameReady, SpineDesigner.current.provider == .bookworms {
                await GenerationController.shared.backupSettingsChanged()
            } else {
                await GenerationController.shared.refreshModelStatus()
            }
        }

        private func performManagedDownload(id: UInt64) async {
            guard !Task.isCancelled, activeDownloadID == id else { return }
            state = .downloading(fraction: nil)
            await notifyModelStatus()
            guard !Task.isCancelled, activeDownloadID == id else { return }

            observerTask?.cancel()
            let observer = Task { @MainActor [weak self] in
                var observation: NSKeyValueObservation?
                defer {
                    observation?.invalidate()
                    observation = nil
                }
                for await update in AssetPackManager.shared.statusUpdates(
                    forAssetPackWithID: Self.assetPackID)
                {
                    guard let self, !Task.isCancelled, self.activeDownloadID == id else { break }
                    switch update {
                    case .began:
                        if !self.state.isDownloading {
                            self.state = .downloading(fraction: nil)
                        }
                    case .downloading(_, let progress):
                        observation?.invalidate()
                        observation = progress.observe(
                            \.fractionCompleted, options: [.initial, .new]
                        ) { [weak self] _, change in
                            guard let fraction = change.newValue else { return }
                            Task { @MainActor in
                                self?.updateProgress(fraction, for: id)
                            }
                        }
                    case .paused:
                        break
                    case .finished:
                        observation?.invalidate()
                        observation = nil
                        return
                    case .failed(_, let error):
                        observation?.invalidate()
                        observation = nil
                        Self.log.error(
                            "Asset pack download failed: \(error.localizedDescription, privacy: .public)"
                        )
                        return
                    @unknown default:
                        break
                    }
                }
            }
            observerTask = observer
            defer {
                observer.cancel()
                if activeDownloadID == id {
                    observerTask = nil
                }
            }

            await withTaskCancellationHandler {
                var becameReady = false
                do {
                    let manifest = try await AssetPackManager.shared.manifest
                    guard !Task.isCancelled, activeDownloadID == id else { return }
                    guard let pack = manifest.assetPack(withID: Self.assetPackID) else {
                        state = .failed("Model download isn't available yet.")
                        await notifyModelStatus()
                        return
                    }
                    try await AssetPackManager.shared.ensureLocalAvailability(of: pack)
                    guard !Task.isCancelled, activeDownloadID == id else { return }
                    let valid = await Self.checkLocalReadiness()
                    guard !Task.isCancelled, activeDownloadID == id else { return }
                    if valid {
                        state = .ready
                        becameReady = true
                    } else {
                        state = .failed("The downloaded model is incomplete. Try again.")
                    }
                } catch is CancellationError {
                    guard activeDownloadID == id else { return }
                    state = .notDownloaded
                } catch {
                    guard !Task.isCancelled, activeDownloadID == id else { return }
                    Self.log.error(
                        "Asset pack availability error: \(String(describing: error), privacy: .public)"
                    )
                    state = .failed(Self.friendlyErrorMessage(for: error))
                }
                guard activeDownloadID == id else { return }
                await notifyModelStatus(becameReady: becameReady)
            } onCancel: {
                observer.cancel()
            }
        }

        private func updateProgress(_ fraction: Double, for id: UInt64) {
            guard activeDownloadID == id, state.isDownloading, fraction.isFinite else { return }
            let clamped = max(0, min(1, fraction))
            state = .downloading(fraction: clamped)
        }

        nonisolated private static var isManagedPackAvailableLocally: Bool {
            hasManagedAssetPacks
                && AssetPackManager.shared.assetPackIsAvailableLocally(withID: assetPackID)
        }

        nonisolated private static func isLocallyAvailable(verifyPackFiles: Bool) -> Bool {
            guard hasValidBundledAdapter() else { return false }
            if validateDirectory(devModelDirectory, expected: requiredBaseFiles) {
                return true
            }
            guard isManagedPackAvailableLocally else { return false }
            guard verifyPackFiles else { return true }
            guard
                let packURL = try? AssetPackManager.shared.url(
                    for: FilePath(variantDirectoryName))
            else {
                return false
            }
            return validateDirectory(packURL, expected: requiredBaseFiles)
        }

        nonisolated private static func probeInitialState() -> State {
            isLocallyAvailable(verifyPackFiles: false) ? .ready : .notDownloaded
        }

        @concurrent nonisolated private static func checkLocalReadiness() async -> Bool {
            isLocallyAvailable(verifyPackFiles: true)
        }

        nonisolated static func validBundledAdapterDirectory() -> URL? {
            guard let dir = bundledAdapterDirectory,
                validateNonEmptyFiles(dir, names: requiredAdapterFiles)
            else { return nil }
            return dir
        }

        nonisolated static func hasValidBundledAdapter() -> Bool {
            validBundledAdapterDirectory() != nil
        }

        nonisolated static func validateNonEmptyFiles(_ directory: URL, names: [String]) -> Bool {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue
            else { return false }
            for name in names {
                let file = directory.appending(path: name)
                guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                    let size = (attrs[.size] as? NSNumber)?.int64Value,
                    size > 0
                else { return false }
            }
            return true
        }

        nonisolated static func validateDirectory(_ directory: URL, expected: [String: Int64])
            -> Bool
        {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue
            else { return false }
            for (name, expectedBytes) in expected {
                let file = directory.appending(path: name)
                guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                    let size = (attrs[.size] as? NSNumber)?.int64Value,
                    size == expectedBytes
                else { return false }
            }
            return true
        }

        nonisolated private static func availableDiskBytes() -> Int64? {
            let probe = URL.applicationSupportDirectory
            let target =
                FileManager.default.fileExists(atPath: probe.path)
                ? probe : URL.homeDirectory
            let values = try? target.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ])
            if let important = values?.volumeAvailableCapacityForImportantUsage {
                return important
            }
            return values?.volumeAvailableCapacity.map(Int64.init)
        }

        nonisolated private static func friendlyErrorMessage(for error: any Error) -> String {
            if let urlError = error as? URLError,
                urlError.code != .cancelled,
                SpineWorker.offlineErrors.contains(urlError.code)
                    || urlError.code == .networkConnectionLost
            {
                return "Connect to the internet to download the model."
            }
            if case ManagedBackgroundAssetsError.assetPackNotFound = error {
                return "Model download isn't available yet."
            }
            return "Couldn't download the model. Try again."
        }
    }
#endif
