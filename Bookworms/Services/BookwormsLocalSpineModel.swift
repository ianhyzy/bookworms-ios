#if os(macOS)
    import CoreGraphics
    import CoreImage
    import Foundation
    import MLX
    import MLXLMCommon
    import MLXVLM
    import os

    /// Runs the fine-tuned local `Qwen3.5-2B` (`qwen35_2b_vis_bf16` + bundled `MacModelAdapter`
    /// LoRA) on Apple silicon Macs via `mlx-swift-lm`.
    ///
    /// Loads lazily on first spine design, serializes inference on this actor, clears the MLX
    /// buffer cache after every cover, and unloads the weights after `idleUnloadDelay` of
    /// inactivity so GPU memory returns to the system.
    actor BookwormsLocalSpineModel {
        static let shared = BookwormsLocalSpineModel()

        /// Reclaims GPU memory after 60 seconds without a request.
        static let idleUnloadDelay: Duration = .seconds(60)

        struct Result: Sendable {
            let reading: BookAnalyzer.CoverReading
            let colors: SpineColors
            let titleLine: TitleLettering.Line?
        }

        private static let log = Logger(
            subsystem: "gay.ian.Bookworms.iOS", category: "local-model")
        private static let generateParameters = GenerateParameters(
            maxTokens: 380, temperature: 0.0)

        private var container: ModelContainer?
        private var loadedModelDirectory: URL?
        private var unloadTask: Task<Void, Never>?
        private var activeRequests = 0
        private var unloadGeneration: UInt64 = 0

        /// Reads `cover` with the fine-tuned local VLM and returns its typography reading,
        /// swatch-informed spine colors, and chosen OCR title line.
        func readCover(
            _ cover: CGImage, lines: [TitleLettering.Line], book: CloudBook
        ) async throws -> Result {
            activeRequests += 1
            unloadGeneration &+= 1
            unloadTask?.cancel()
            unloadTask = nil
            defer {
                activeRequests -= 1
                if activeRequests == 0 {
                    scheduleIdleUnload()
                }
            }

            let container = try await loadContainerIfNeeded()
            try Task.checkCancellation()

            let listed = TitleLettering.listed(lines, in: cover)
            let ocrBoxes = lines.map(CoverSwatchSampler.OCRBox.init)
            let swatches = CoverSwatchSampler.sample(cover, ocrLines: ocrBoxes)
            let swatchesText = CoverSwatchSampler.format(swatches)
            let listedLines = LocalSpinePrompt.listedLines(from: listed)
            let prompt = LocalSpinePrompt.buildSingleBookCompactPrompt(
                title: book.title, author: book.author,
                listedLines: listedLines, swatchesText: swatchesText)

            // CRITICAL: Pass an explicit empty `UserInput.Processing()` (`resize: nil`) so
            // `ChatSession` does not apply its default 512x512 square crop/resize and distort
            // cover aspect ratios.
            let session = ChatSession(
                container,
                instructions: LocalSpinePrompt.systemPrompt,
                generateParameters: Self.generateParameters,
                processing: UserInput.Processing(),
                additionalContext: ["enable_thinking": false]
            )
            let ciImage = CIImage(cgImage: cover)
            var rawOutput = ""
            do {
                for try await event in session.streamDetails(
                    to: prompt, images: [.ciImage(ciImage)])
                {
                    try Task.checkCancellation()
                    switch event {
                    case .chunk(let chunk):
                        rawOutput += chunk
                    case .reasoning(let reasoning):
                        rawOutput += reasoning
                    default:
                        break
                    }
                }
            } catch {
                Memory.clearCache()
                throw error
            }
            Memory.clearCache()

            guard let parsed = LocalSpinePrompt.extractJSONObject(from: rawOutput) else {
                throw CompanionError.providerRefused(
                    "The local model's answer wasn't the JSON Bookworms asked for.")
            }
            let validLineIDs = listedLines.map(\.id) + ["none"]
            let (singleReading, validJSON) = LocalSpinePrompt.sanitizeSingleReading(
                parsed, validLineIDs: validLineIDs)
            guard validJSON else {
                throw CompanionError.providerRefused(
                    "The local model's answer wasn't valid JSON.")
            }
            let decoded = LocalSpinePrompt.decode(singleReading, lineCount: listed.count)
            let titleLine = decoded.coverReading.titleLine.map { listed[$0] }
            return Result(
                reading: decoded.coverReading, colors: decoded.colors, titleLine: titleLine)
        }

        /// Releases the loaded model and clears MLX's GPU cache immediately.
        func unload() {
            unloadGeneration &+= 1
            unloadTask?.cancel()
            unloadTask = nil
            if container != nil {
                container = nil
                loadedModelDirectory = nil
                Memory.clearCache()
                Self.log.info("Unloaded local spine model to reclaim GPU memory")
            }
        }

        private func loadContainerIfNeeded() async throws -> ModelContainer {
            let paths = try await BookwormsModelStore.resolveModelAndAdapter()
            if let container, loadedModelDirectory == paths.model {
                return container
            }
            unload()
            let started = ContinuousClock.now
            do {
                let modelContext = try await VLMModelFactory.shared.load(
                    from: paths.model, using: LocalTokenizerLoader())
                let adapter = try LoRAContainer.from(directory: paths.adapter)
                try adapter.load(into: modelContext.model)
                modelContext.model.train(false)
                let loaded = ModelContainer(context: modelContext)
                self.container = loaded
                self.loadedModelDirectory = paths.model
                Self.log.info(
                    "Loaded local Qwen3.5-2B + LoRA in \(started.duration(to: .now), privacy: .public)"
                )
                return loaded
            } catch let error as CancellationError {
                Memory.clearCache()
                throw error
            } catch {
                Self.log.error(
                    "Failed to load local spine model: \(String(describing: error), privacy: .public)"
                )
                Memory.clearCache()
                throw CompanionError.providerRejected(
                    "Couldn't load the local Bookworms model. Try downloading it again in Settings."
                )
            }
        }

        private func scheduleIdleUnload() {
            unloadTask?.cancel()
            unloadGeneration &+= 1
            let generation = unloadGeneration
            unloadTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: Self.idleUnloadDelay)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.unloadIfIdle(generation: generation)
            }
        }

        private func unloadIfIdle(generation: UInt64) {
            guard activeRequests == 0, unloadGeneration == generation else { return }
            unload()
        }
    }
#endif
