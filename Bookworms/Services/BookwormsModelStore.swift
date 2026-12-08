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

        nonisolated static let assetPackID = "gay.ian.Bookworms.mac-spine-model-qwen35-2b-v1"
        nonisolated static let variantDirectoryName = "qwen35_2b_vis_bf16"
        nonisolated static let minimumFreeDiskBytes: Int64 = 2_200_000_000

        /// Required files and exact byte sizes from `manifest_qwen35_2b_vis_bf16.json`.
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

        nonisolated static let requiredAdapterFiles: [String: Int64] = [
            "adapter_config.json": 479,
            "adapters.safetensors": 67_323_724,
        ]

        enum State: Equatable, Sendable {
            case notDownloaded
            case downloading(fraction: Double?)
            case ready
            case failed(String)
        }

        private static let log = Logger(
            subsystem: "gay.ian.Bookworms.iOS", category: "local-model")

        private(set) var state: State = .notDownloaded {
            didSet { Self.syncedState.withLock { $0 = state } }
        }

        /// Thread-safe mirror of `state` for synchronous `SpineDesigner.readiness()` calls off the
        /// main actor without crossing into `@MainActor`.
        nonisolated private static let syncedState = Mutex<State>(probeInitialState())
        @ObservationIgnored private var downloadTask: Task<Void, Never>?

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
            let current = syncedState.withLock { $0 }
            switch current {
            case .ready:
                // Re-check local dev or managed availability in case files were removed.
                if Self.validateDirectory(Self.devModelDirectory, expected: Self.requiredBaseFiles),
                    Self.hasValidBundledAdapter()
                {
                    return nil
                }
                if Self.hasManagedAssetPacks,
                    AssetPackManager.shared.assetPackIsAvailableLocally(withID: Self.assetPackID),
                    Self.hasValidBundledAdapter()
                {
                    return nil
                }
                return "Model not downloaded."
            case .downloading(let fraction):
                return Self.downloadingStatusText(fraction: fraction)
            case .notDownloaded:
                // Fast check in case files appeared in the dev folder after launch.
                if Self.validateDirectory(Self.devModelDirectory, expected: Self.requiredBaseFiles),
                    Self.hasValidBundledAdapter()
                {
                    return nil
                }
                if Self.hasManagedAssetPacks,
                    AssetPackManager.shared.assetPackIsAvailableLocally(withID: Self.assetPackID),
                    Self.hasValidBundledAdapter()
                {
                    return nil
                }
                return "Model not downloaded."
            case .failed(let message):
                return message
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
            Task {
                let ready = await Self.checkLocalReadiness()
                guard downloadTask == nil else { return }
                if ready {
                    state = .ready
                    await GenerationController.shared.refreshModelStatus()
                } else if case .ready = state {
                    state = .notDownloaded
                    await GenerationController.shared.refreshModelStatus()
                }
            }
        }

        /// Ensures the model is available locally, starting an `onDemand` Background Assets
        /// download if neither the dev directory nor the asset pack is ready yet.
        func ensureAvailable() {
            guard downloadTask == nil else { return }
            downloadTask = Task {
                defer { downloadTask = nil }
                if await Self.checkLocalReadiness() {
                    state = .ready
                    await GenerationController.shared.refreshModelStatus()
                    return
                }
                guard Self.hasValidBundledAdapter() else {
                    state = .failed("Model files are missing from this app.")
                    await GenerationController.shared.refreshModelStatus()
                    return
                }
                guard Self.hasManagedAssetPacks else {
                    state = .failed("Model download isn't available in this build.")
                    await GenerationController.shared.refreshModelStatus()
                    return
                }
                if let free = Self.availableDiskBytes(), free < Self.minimumFreeDiskBytes {
                    state = .failed("Not enough free disk space (needs 2.2 GB).")
                    await GenerationController.shared.refreshModelStatus()
                    return
                }
                await performManagedDownload()
            }
        }

        /// Cancels an in-flight download. `AssetPackManager` retains partial progress for resume.
        func cancelDownload() {
            downloadTask?.cancel()
            downloadTask = nil
            if case .downloading = state {
                state = .notDownloaded
                Task { await GenerationController.shared.refreshModelStatus() }
            }
        }

        /// Resolves the validated base model directory and bundled LoRA adapter directory off the
        /// main actor for inference. Never persists the asset-pack URL beyond the current process.
        @concurrent nonisolated static func resolveModelAndAdapter() async throws -> (
            model: URL, adapter: URL
        ) {
            guard let adapterDir = Self.bundledAdapterDirectory,
                Self.validateDirectory(adapterDir, expected: Self.requiredAdapterFiles)
            else {
                throw CompanionError.providerRejected("Model files are missing from this app.")
            }
            let devDir = Self.devModelDirectory
            if Self.validateDirectory(devDir, expected: Self.requiredBaseFiles) {
                return (devDir, adapterDir)
            }
            guard Self.hasManagedAssetPacks,
                AssetPackManager.shared.assetPackIsAvailableLocally(withID: Self.assetPackID)
            else {
                throw CompanionError.providerRejected("Model not downloaded.")
            }
            let packURL = try AssetPackManager.shared.url(for: FilePath(Self.variantDirectoryName))
            guard Self.validateDirectory(packURL, expected: Self.requiredBaseFiles) else {
                throw CompanionError.providerRejected(
                    "The downloaded model is incomplete. Download it again in Settings.")
            }
            return (packURL, adapterDir)
        }

        private func performManagedDownload() async {
            state = .downloading(fraction: nil)
            await GenerationController.shared.refreshModelStatus()

            let observerTask = Task { @MainActor [weak self] in
                var observation: NSKeyValueObservation?
                defer {
                    observation?.invalidate()
                    observation = nil
                }
                for await update in AssetPackManager.shared.statusUpdates(
                    forAssetPackWithID: Self.assetPackID)
                {
                    guard let self, !Task.isCancelled else { break }
                    switch update {
                    case .began:
                        if case .downloading = self.state {
                        } else {
                            self.state = .downloading(fraction: nil)
                        }
                    case .downloading(_, let progress):
                        observation?.invalidate()
                        observation = progress.observe(
                            \.fractionCompleted, options: [.initial, .new]
                        ) { [weak self] _, change in
                            guard let fraction = change.newValue else { return }
                            Task { @MainActor in
                                self?.updateProgress(fraction)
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
            defer { observerTask.cancel() }

            do {
                let manifest = try await AssetPackManager.shared.manifest
                guard let pack = manifest.assetPack(withID: Self.assetPackID) else {
                    state = .failed("Model download isn't available yet.")
                    await GenerationController.shared.refreshModelStatus()
                    return
                }
                try await AssetPackManager.shared.ensureLocalAvailability(of: pack)
                try Task.checkCancellation()
                let valid = await Self.checkLocalReadiness()
                if valid {
                    state = .ready
                } else {
                    state = .failed("The downloaded model is incomplete. Try again.")
                }
            } catch is CancellationError {
                state = .notDownloaded
            } catch {
                Self.log.error(
                    "Asset pack availability error: \(String(describing: error), privacy: .public)"
                )
                state = .failed(Self.friendlyErrorMessage(for: error))
            }
            await GenerationController.shared.refreshModelStatus()
        }

        private func updateProgress(_ fraction: Double) {
            guard case .downloading = state, fraction.isFinite else { return }
            let clamped = max(0, min(1, fraction))
            state = .downloading(fraction: clamped)
        }

        nonisolated private static func probeInitialState() -> State {
            guard hasValidBundledAdapter() else { return .notDownloaded }
            if validateDirectory(devModelDirectory, expected: requiredBaseFiles) {
                return .ready
            }
            if hasManagedAssetPacks,
                AssetPackManager.shared.assetPackIsAvailableLocally(withID: assetPackID)
            {
                return .ready
            }
            return .notDownloaded
        }

        @concurrent nonisolated private static func checkLocalReadiness() async -> Bool {
            guard hasValidBundledAdapter() else { return false }
            if validateDirectory(devModelDirectory, expected: requiredBaseFiles) {
                return true
            }
            guard hasManagedAssetPacks,
                AssetPackManager.shared.assetPackIsAvailableLocally(withID: assetPackID)
            else {
                return false
            }
            guard
                let packURL = try? AssetPackManager.shared.url(
                    for: FilePath(variantDirectoryName))
            else {
                return false
            }
            return validateDirectory(packURL, expected: requiredBaseFiles)
        }

        nonisolated static func hasValidBundledAdapter() -> Bool {
            guard let dir = bundledAdapterDirectory else { return false }
            return validateDirectory(dir, expected: requiredAdapterFiles)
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
                SpineWorker.offlineErrors.contains(urlError.code)
            {
                return "Connect to the internet to download the model."
            }
            if case ManagedBackgroundAssetsError.assetPackNotFound = error {
                return "Model download isn't available yet."
            }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain,
                nsError.code == NSURLErrorNotConnectedToInternet
                    || nsError.code == NSURLErrorNetworkConnectionLost
            {
                return "Connect to the internet to download the model."
            }
            return "Couldn't download the model. Try again."
        }
    }
#endif
