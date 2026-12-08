import CoreGraphics
import Foundation

/// Un-averaged regional color swatch extractor for Bookworms book covers.
///
/// Platform-neutral Swift port of `spine-model/swatch_sampler.py`: extracts up to `maxSwatches`
/// distinct medoid colors from flat grounds, inner framing strips, vivid motifs, and top OCR title
/// boxes in OKLab (`SpineContrast.Lab`) so the local fine-tuned model picks deliberate cloth, ink,
/// and accent colors rather than muddy pixel-cluster averages.
enum CoverSwatchSampler {
    struct Swatch: Equatable, Sendable, Codable {
        let id: String
        let hex: String
        let region: String
        let lightness: Double
        let chroma: Double
        let share: Double
    }

    /// A normalized OCR line bounding box in Vision coordinates (origin at bottom-left).
    struct OCRBox: Equatable, Sendable, Codable {
        let x: Double
        let y: Double
        let w: Double
        let h: Double

        init(x: Double, y: Double, w: Double, h: Double) {
            self.x = x
            self.y = y
            self.w = w
            self.h = h
        }

        init(_ line: TitleLettering.Line) {
            self.init(
                x: Double(line.box.minX), y: Double(line.box.minY),
                w: Double(line.box.width), h: Double(line.box.height))
        }
    }

    private struct PixelSample {
        let color: ColorValue
        let lab: SpineContrast.Lab
    }

    private struct MedoidPick {
        let color: ColorValue
        let lab: SpineContrast.Lab
        let share: Double
    }

    private struct BinKey: Hashable, Comparable {
        let l: Int32
        let a: Int32
        let b: Int32

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.l != rhs.l { return lhs.l < rhs.l }
            if lhs.a != rhs.a { return lhs.a < rhs.a }
            return lhs.b < rhs.b
        }
    }

    /// Extract up to `maxSwatches` distinct, un-averaged swatches across cover regions.
    static func sample(
        _ image: CGImage,
        ocrLines: [OCRBox] = [],
        maxSwatches: Int = 12
    ) -> [Swatch] {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return [] }

        let scale = 192.0 / Double(max(w, h))
        let rw = max(32, Int((Double(w) * scale).rounded(.toNearestOrEven)))
        let rh = max(32, Int((Double(h) * scale).rounded(.toNearestOrEven)))

        guard let samples = renderSRGBSamples(image: image, width: rw, height: rh) else {
            return []
        }

        let mx = max(2, Int(Double(rw) * 0.04))
        let my = max(2, Int(Double(rh) * 0.04))
        let iw = rw - 2 * mx
        let ih = rh - 2 * my
        guard iw > 2, ih > 2 else { return [] }

        var inner = [PixelSample]()
        inner.reserveCapacity(iw * ih)
        for y in my..<(rh - my) {
            let rowOffset = y * rw
            for x in mx..<(rw - mx) {
                inner.append(samples[rowOffset + x])
            }
        }

        // 1. Flat-region swatches: pixels with low local OKLab gradient.
        var grad = [Double](repeating: 0, count: inner.count)
        for iy in 0..<ih {
            let rowOffset = iy * iw
            for ix in 0..<iw {
                let idx = rowOffset + ix
                let cur = inner[idx].lab
                let gx = ix == 0 ? 0.0 : cur.distance(to: inner[idx - 1].lab)
                let gy = iy == 0 ? 0.0 : cur.distance(to: inner[idx - iw].lab)
                grad[idx] = hypot(gx, gy)
            }
        }
        let flatThresh = max(percentile(grad, p: 35.0), 0.015)
        let flatSamples = zip(inner, grad).compactMap { $1 <= flatThresh ? $0 : nil }
        let flatPicks = medoidClusters(flatSamples, k: 4, minDist: 0.07)

        // 2. Inner framing / spine-edge swatches (left + top/bottom inner strips).
        let strip = min(min(iw, ih), max(3, Int(Double(min(rw, rh)) * 0.06)))
        var edgeSamples = [PixelSample]()
        edgeSamples.reserveCapacity(ih * strip + 2 * iw * strip)
        for iy in 0..<ih {
            let rowOffset = iy * iw
            edgeSamples.append(contentsOf: inner[rowOffset..<(rowOffset + strip)])
        }
        edgeSamples.append(contentsOf: inner[0..<(strip * iw)])
        edgeSamples.append(contentsOf: inner[((ih - strip) * iw)..<(ih * iw)])
        let edgePicks = medoidClusters(edgeSamples, k: 2, minDist: 0.08)

        // 3. High-chroma focal / motif accents.
        let vividSamples = inner.filter {
            $0.lab.chroma >= 0.07 && $0.lab.l >= 0.18 && $0.lab.l <= 0.90
        }
        let motifPicks =
            vividSamples.count >= 16
            ? medoidClusters(vividSamples, k: 4, minDist: 0.08)
            : medoidClusters(inner, k: 3, minDist: 0.09)

        // 4. Title-ink candidates from the 2 tallest OCR boxes.
        var inkPicks = [MedoidPick]()
        if !ocrLines.isEmpty {
            let sortedLines = ocrLines.sorted { $0.h > $1.h }.prefix(2)
            for line in sortedLines {
                let x0 = max(0, min(rw - 2, Int(line.x * Double(rw))))
                let x1 = max(x0 + 2, min(rw, Int((line.x + line.w) * Double(rw))))
                let y0 = max(0, min(rh - 2, Int((1.0 - (line.y + line.h)) * Double(rh))))
                let y1 = max(y0 + 2, min(rh, Int((1.0 - line.y) * Double(rh))))
                let pw = x1 - x0
                let ph = y1 - y0
                guard pw * ph >= 6 else { continue }

                var patch = [PixelSample]()
                patch.reserveCapacity(pw * ph)
                for py in y0..<y1 {
                    let rowOffset = py * rw
                    patch.append(contentsOf: samples[(rowOffset + x0)..<(rowOffset + x1)])
                }

                var border = [SpineContrast.Lab]()
                border.reserveCapacity(2 * pw + 2 * ph)
                for px in 0..<pw {
                    border.append(patch[px].lab)
                }
                for px in 0..<pw {
                    border.append(patch[(ph - 1) * pw + px].lab)
                }
                for py in 0..<ph {
                    border.append(patch[py * pw].lab)
                }
                for py in 0..<ph {
                    border.append(patch[py * pw + (pw - 1)].lab)
                }

                let bgMed = channelMedian(border)
                let dist = patch.map { $0.lab.distance(to: bgMed) }
                let hiThresh = percentile(dist, p: 82.0)
                let hiSamples = zip(patch, dist).compactMap { $1 >= hiThresh ? $0 : nil }
                if !hiSamples.isEmpty {
                    inkPicks.append(contentsOf: medoidClusters(hiSamples, k: 1, minDist: 0.05))
                }
            }
        }

        // Deduplicate across regions while preserving priority order.
        var combined = [(region: String, pick: MedoidPick)]()
        let groups: [(String, [MedoidPick])] = [
            ("flat-bg", flatPicks),
            ("border", edgePicks),
            ("title-ink", inkPicks),
            ("motif", motifPicks),
        ]
        for (region, group) in groups {
            for pick in group {
                if combined.contains(where: { pick.lab.distance(to: $0.pick.lab) < 0.055 }) {
                    continue
                }
                combined.append((region, pick))
                if combined.count >= maxSwatches { break }
            }
            if combined.count >= maxSwatches { break }
        }

        return combined.enumerated()
            .map { idx, entry in
                let lab = entry.pick.lab
                return Swatch(
                    id: "S\(idx + 1)",
                    hex: entry.pick.color.hex,
                    region: entry.region,
                    lightness: round2(lab.l),
                    chroma: round2(lab.chroma),
                    share: round2(entry.pick.share)
                )
            }
    }

    static func format(_ swatches: [Swatch]) -> String {
        guard !swatches.isEmpty else { return "No swatches extracted." }
        return
            swatches.map { s in
                let tone = s.lightness < 0.38 ? "dark" : (s.lightness > 0.72 ? "light" : "mid")
                return String(
                    format: "%@ %@ (%@, %@, L=%.2f, C=%.2f)",
                    s.id, s.hex, s.region, tone, s.lightness, s.chroma
                )
            }
            .joined(separator: "\n")
    }

    static func hexToOKLab(_ hex: String) -> SpineContrast.Lab? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalized = trimmed.hasPrefix("#") ? trimmed : "#\(trimmed)"
        return ColorValue(hex: normalized).map(SpineContrast.lab)
    }

    private static func renderSRGBSamples(
        image: CGImage,
        width: Int,
        height: Int
    ) -> [PixelSample]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let drew = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard
                let ctx = CGContext(
                    data: buf.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }

        var samples = [PixelSample]()
        samples.reserveCapacity(width * height)
        for i in 0..<(width * height) {
            let offset = i * 4
            let color = ColorValue(
                red: Int(bytes[offset]), green: Int(bytes[offset + 1]),
                blue: Int(bytes[offset + 2]))
            samples.append(PixelSample(color: color, lab: SpineContrast.lab(color)))
        }
        return samples
    }

    private static func medoidClusters(
        _ samples: [PixelSample],
        k: Int,
        minDist: Double
    ) -> [MedoidPick] {
        let n = samples.count
        guard n > 0 else { return [] }

        var bins = [BinKey: [Int]]()
        bins.reserveCapacity(min(n, 256))
        for (idx, sample) in samples.enumerated() {
            let key = BinKey(
                l: Int32((sample.lab.l / 0.06).rounded(.toNearestOrEven)),
                a: Int32((sample.lab.a / 0.035).rounded(.toNearestOrEven)),
                b: Int32((sample.lab.b / 0.035).rounded(.toNearestOrEven))
            )
            bins[key, default: []].append(idx)
        }

        let orderedBins = bins.sorted { lhs, rhs in
            if lhs.value.count != rhs.value.count {
                return lhs.value.count > rhs.value.count
            }
            return lhs.key < rhs.key
        }

        var picked = [MedoidPick]()
        for (_, indices) in orderedBins {
            let labs = indices.map { samples[$0].lab }
            let med = channelMedian(labs)
            var bestIdx = indices[0]
            var bestD2 = Double.infinity
            for idx in indices {
                let d2 = samples[idx].lab.squaredDistance(to: med)
                if d2 < bestD2 {
                    bestD2 = d2
                    bestIdx = idx
                }
            }
            let cand = samples[bestIdx]
            if picked.contains(where: { cand.lab.distance(to: $0.lab) < minDist }) {
                continue
            }
            picked.append(
                MedoidPick(
                    color: cand.color, lab: cand.lab, share: Double(indices.count) / Double(n))
            )
            if picked.count >= k { break }
        }
        return picked
    }

    private static func channelMedian(_ labs: [SpineContrast.Lab]) -> SpineContrast.Lab {
        SpineContrast.Lab(
            l: percentile(labs.map(\.l), p: 50.0),
            a: percentile(labs.map(\.a), p: 50.0),
            b: percentile(labs.map(\.b), p: 50.0)
        )
    }

    private static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        if sorted.count == 1 { return sorted[0] }
        let idx = (p / 100.0) * Double(sorted.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return sorted[lo] }
        let frac = idx - Double(lo)
        return sorted[lo] + frac * (sorted[hi] - sorted[lo])
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded(.toNearestOrEven) / 100.0
    }
}
