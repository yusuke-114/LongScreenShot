//
//  VisionVerticalOffsetEstimator.swift
//  LongScreenshot
//

import CoreGraphics
import os
import Vision

nonisolated let stitchingLog = Logger(subsystem: "LongScreenshot", category: "stitching")

protocol VerticalOffsetEstimating {
    /// Returns the number of newly revealed rows after a verified downward scroll.
    func estimateDownwardOffset(from current: CGImage, to previous: CGImage) -> Int?
}

struct VisionVerticalOffsetEstimator: VerticalOffsetEstimating {
    private let maximumHorizontalMovement: CGFloat = 5
    private let minimumOverlapFraction: CGFloat = 0.15
    private let movementDeadZone: CGFloat = 3
    private let minimumConfidence: Float = 0.8
    private let registrar: any ImageTranslationRegistering

    init(registrar: any ImageTranslationRegistering = VisionImageTranslationRegistrar()) {
        self.registrar = registrar
    }

    func estimateDownwardOffset(from current: CGImage, to previous: CGImage) -> Int? {
        guard current.width == previous.width,
              current.height == previous.height,
              current.width >= 80,
              current.height >= 84 else {
            return nil
        }

        let rows = PixelRowOffsetEstimator(current: current, previous: previous)

        if let translation = registrar.translation(from: current, to: previous),
           isValid(translation, frameHeight: CGFloat(current.height)),
           translation.y > movementDeadZone {
            // Vision now and then reports high confidence for the wrong
            // offset: it locks onto the wrong line of repetitive content, or
            // matches two lists laid out alike across a jump of thousands of
            // points. Either stitches in a duplicated or missing band.
            let offset = Int(translation.y.rounded())
            let verified = rows.verify(offset)
            if verified != offset {
                stitchingLog.notice("Vision offset \(offset) overruled by rows: \(verified.map(String.init) ?? "frame skipped", privacy: .public)")
            }
            return verified
        }

        return rows.bestOffset()?.offset
    }

}

protocol ImageTranslationRegistering {
    func translation(from current: CGImage, to previous: CGImage) -> ImageTranslation?
}

struct VisionImageTranslationRegistrar: ImageTranslationRegistering {
    func translation(from current: CGImage, to previous: CGImage) -> ImageTranslation? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: previous)
        let handler = VNImageRequestHandler(cgImage: current, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        return ImageTranslation(
            x: observation.alignmentTransform.tx,
            y: observation.alignmentTransform.ty,
            confidence: observation.confidence
        )
    }
}

private extension VisionVerticalOffsetEstimator {
    private func isValid(
        _ translation: ImageTranslation,
        frameHeight: CGFloat
    ) -> Bool {
        let maximumVerticalMovement = frameHeight * (1 - minimumOverlapFraction)
        return translation.confidence >= minimumConfidence
            && abs(translation.x) <= maximumHorizontalMovement
            && abs(translation.y) <= maximumVerticalMovement
    }

}

struct ImageTranslation {
    let x: CGFloat
    let y: CGFloat
    let confidence: Float
}

/// Compares frames by horizontally downsampled RGB rows using tolerant pixel
/// matching instead of exact row hashes. Scrolling moves whole rows upward, so
/// the rows of the previous frame reappear `offset` rows higher in the current
/// one even across translucent backdrops, minor anti-aliasing drift, moving
/// scrollbars, or sticky top/bottom chrome.
private struct PixelRowOffsetEstimator {
    private static let sampledColumns = 48
    private static let bytesPerRow = sampledColumns * 4
    /// How far a sampled channel may drift and still be the same row. Text
    /// over a translucent window scrolls past a backdrop that stays put, so
    /// its background shades a little from one row to the next.
    private static let tolerance: UInt8 = 24
    private static let staticRowTolerance: UInt8 = 4
    /// Allow a small fraction of mismatched columns per row so a thin moving
    /// scrollbar or blinking caret does not reject an otherwise exact row match.
    private static let maxOutlierColumns = sampledColumns / 8
    private static let sampleCount = 32
    private static let refineSampleCount = 48
    private static let minimumDistinctMatches = 6

    private let height: Int
    private let currentPixels: [UInt8]
    private let previousPixels: [UInt8]
    private let currentLuma: [Int]
    private let previousLuma: [Int]
    private let topStaticRows: Int
    private let bottomStaticRows: Int

    init(current: CGImage, previous: CGImage) {
        if let sampledCurrent = Self.sampledPixels(for: current),
           let sampledPrevious = Self.sampledPixels(for: previous),
           sampledCurrent.count == sampledPrevious.count,
           current.height > 0 {
            height = current.height
            currentPixels = sampledCurrent
            previousPixels = sampledPrevious
            currentLuma = Self.rowLuma(for: sampledCurrent, height: current.height)
            previousLuma = Self.rowLuma(for: sampledPrevious, height: current.height)
            let bands = Self.detectStaticBands(
                current: sampledCurrent,
                previous: sampledPrevious,
                height: current.height
            )
            topStaticRows = bands.top
            bottomStaticRows = bands.bottom
        } else {
            height = 0
            currentPixels = []
            previousPixels = []
            currentLuma = []
            previousLuma = []
            topStaticRows = 0
            bottomStaticRows = 0
        }
    }

    /// Checks an offset found some other way. The rows have the final say when
    /// they make a clear case, and otherwise refine Vision's estimate within
    /// ±3 rows to eliminate rounding or Retina half-row drift.
    func verify(_ candidate: Int) -> Int? {
        guard height > 0, candidate > 0, candidate < height else {
            return candidate
        }
        if isContradicted(candidate) {
            return bestOffset()?.offset
        }
        let rows = sampleRows(for: candidate, maximumCount: Self.sampleCount)
        let candidateScore = score(at: candidate, rows: rows)
        let minimumRequired = Self.minimumMatchCount(for: rows.count)
        if candidateScore.matchedCount < minimumRequired,
           let best = bestOffset(),
           best.offset != candidate,
           best.matches >= candidateScore.matchedCount + max(4, rows.count / 3) {
            return best.offset
        }
        return refine(candidate)
    }

    func bestOffset() -> (offset: Int, matches: Int)? {
        guard height > 0 else {
            return nil
        }

        let minimumOffset = max(4, height / 10)
        let maximumOffset = height - max(2, Int((CGFloat(height) * 0.15).rounded(.up)))
        guard minimumOffset <= maximumOffset else {
            return nil
        }

        var best: (offset: Int, matches: Int, ratio: Double, meanMAD: Double)?
        currentLuma.withUnsafeBufferPointer { curLuma in
            previousLuma.withUnsafeBufferPointer { prevLuma in
                for offset in minimumOffset...maximumOffset {
                    let rows = sampleRows(for: offset, maximumCount: Self.sampleCount)
                    guard !rows.isEmpty else {
                        continue
                    }
                    let minimumRequired = Self.minimumMatchCount(for: rows.count)
                    var lumaHits = 0
                    for row in rows where abs(curLuma[row] - prevLuma[row + offset]) <= Int(Self.tolerance) {
                        lumaHits += 1
                    }
                    guard lumaHits >= minimumRequired else {
                        continue
                    }

                    let candidateScore = score(at: offset, rows: rows)
                    guard candidateScore.matchedCount >= minimumRequired,
                          candidateScore.distinct >= Self.minimumDistinctMatches else {
                        continue
                    }
                    let ratio = Double(candidateScore.matchedCount) / Double(rows.count)
                    let isBetter: Bool
                    if let currentBest = best {
                        isBetter = ratio > currentBest.ratio + 1e-6
                            || (abs(ratio - currentBest.ratio) <= 1e-6 && candidateScore.meanMAD < currentBest.meanMAD)
                    } else {
                        isBetter = true
                    }
                    if isBetter && !isContradicted(offset) {
                        best = (offset, candidateScore.matchedCount, ratio, candidateScore.meanMAD)
                    }
                }
            }
        }

        guard let candidate = best else {
            return nil
        }
        let refined = refine(candidate.offset)
        if refined != candidate.offset {
            let rows = sampleRows(for: refined, maximumCount: Self.sampleCount)
            let refinedScore = score(at: refined, rows: rows)
            if refinedScore.distinct >= Self.minimumDistinctMatches,
               refinedScore.matchedCount >= Self.minimumMatchCount(for: rows.count),
               !isContradicted(refined) {
                return (refined, refinedScore.matchedCount)
            }
        }
        return (candidate.offset, candidate.matches)
    }

    /// Whether the active overlap has enough different rows to judge by, yet
    /// hardly any of them line up at `offset`. A frame from somewhere else on
    /// the page matches background at best; a scroll keeps at least a third.
    private func isContradicted(_ offset: Int) -> Bool {
        let rows = sampleRows(for: offset, maximumCount: Self.sampleCount)
        guard !rows.isEmpty else {
            return false
        }
        var present: [Int] = []
        var matched: [Int] = []
        for row in rows {
            if !present.contains(where: { isAlike(currentPixels, row, currentPixels, $0, tolerance: Self.tolerance, maxBadColumns: 0) }) {
                present.append(row)
            }
            if isAlike(currentPixels, row, previousPixels, row + offset, tolerance: Self.tolerance, maxBadColumns: Self.maxOutlierColumns),
               !matched.contains(where: { isAlike(currentPixels, row, currentPixels, $0, tolerance: Self.tolerance, maxBadColumns: 0) }) {
                matched.append(row)
            }
        }
        return present.count >= Self.minimumDistinctMatches && matched.count * 3 < present.count
    }

    private func refine(_ candidate: Int) -> Int {
        let minimumOffset = 4
        let maximumOffset = height - max(2, Int((CGFloat(height) * 0.15).rounded(.up)))
        guard minimumOffset <= maximumOffset else {
            return candidate
        }
        let lower = max(minimumOffset, candidate - 3)
        let upper = min(maximumOffset, candidate + 3)
        guard lower <= upper else {
            return candidate
        }

        var bestOffset = candidate
        let initialRows = sampleRows(for: candidate, maximumCount: Self.refineSampleCount)
        let initialScore = score(at: candidate, rows: initialRows)
        var bestRatio = initialRows.isEmpty ? 0 : Double(initialScore.matchedCount) / Double(initialRows.count)
        var bestMAD = initialScore.meanMAD

        for offset in lower...upper where offset != candidate {
            let rows = sampleRows(for: offset, maximumCount: Self.refineSampleCount)
            guard !rows.isEmpty else {
                continue
            }
            let candidateScore = score(at: offset, rows: rows)
            let ratio = Double(candidateScore.matchedCount) / Double(rows.count)
            if (ratio >= bestRatio - 1e-6 && candidateScore.meanMAD + 0.5 < bestMAD)
                || (ratio > bestRatio + 1e-6 && candidateScore.meanMAD <= bestMAD + 0.5) {
                bestOffset = offset
                bestRatio = ratio
                bestMAD = candidateScore.meanMAD
            }
        }
        return bestOffset
    }

    private func sampleRows(for offset: Int, maximumCount: Int) -> [Int] {
        // Exclude rows inside the current frame's sticky header/footer AND rows
        // whose partner `row + offset` lands inside the previous frame's sticky footer.
        var start = topStaticRows
        var end = height - bottomStaticRows - offset
        var span = end - start
        if span < 8 {
            start = 0
            end = height - offset
            span = end - start
        }
        guard span > 0 else {
            return []
        }
        let count = min(maximumCount, span)
        return (1...count).map { start + ($0 * span) / (count + 1) }
    }

    private func score(
        at offset: Int,
        rows: [Int]
    ) -> (matchedCount: Int, distinct: Int, meanMAD: Double) {
        guard !rows.isEmpty else {
            return (0, 0, 255)
        }
        var matchedCount = 0
        var distinct: [Int] = []
        distinct.reserveCapacity(Self.minimumDistinctMatches)
        var madSum = 0.0
        for row in rows {
            madSum += rowMAD(row, row + offset)
            guard isAlike(
                currentPixels,
                row,
                previousPixels,
                row + offset,
                tolerance: Self.tolerance,
                maxBadColumns: Self.maxOutlierColumns
            ) else {
                continue
            }
            matchedCount += 1
            if distinct.count < Self.minimumDistinctMatches,
               !distinct.contains(where: { isAlike(currentPixels, row, currentPixels, $0, tolerance: 6, maxBadColumns: 0) }) {
                distinct.append(row)
            }
        }
        return (matchedCount, distinct.count, madSum / Double(rows.count))
    }

    private func isAlike(
        _ pixels: [UInt8],
        _ row: Int,
        _ otherPixels: [UInt8],
        _ otherRow: Int,
        tolerance: UInt8,
        maxBadColumns: Int
    ) -> Bool {
        let start = row * Self.bytesPerRow
        let otherStart = otherRow * Self.bytesPerRow
        var badColumns = 0
        return pixels.withUnsafeBufferPointer { lhs in
            otherPixels.withUnsafeBufferPointer { rhs in
                for column in 0..<Self.sampledColumns {
                    let base = column * 4
                    let rDiff = absDiff(lhs[start + base], rhs[otherStart + base])
                    let gDiff = absDiff(lhs[start + base + 1], rhs[otherStart + base + 1])
                    let bDiff = absDiff(lhs[start + base + 2], rhs[otherStart + base + 2])
                    if rDiff > tolerance || gDiff > tolerance || bDiff > tolerance {
                        badColumns += 1
                        if badColumns > maxBadColumns {
                            return false
                        }
                    }
                }
                return true
            }
        }
    }

    private func rowMAD(_ row: Int, _ otherRow: Int) -> Double {
        let start = row * Self.bytesPerRow
        let otherStart = otherRow * Self.bytesPerRow
        var total = 0
        currentPixels.withUnsafeBufferPointer { lhs in
            previousPixels.withUnsafeBufferPointer { rhs in
                for column in 0..<Self.sampledColumns {
                    let base = column * 4
                    total += Int(absDiff(lhs[start + base], rhs[otherStart + base]))
                    total += Int(absDiff(lhs[start + base + 1], rhs[otherStart + base + 1]))
                    total += Int(absDiff(lhs[start + base + 2], rhs[otherStart + base + 2]))
                }
            }
        }
        return Double(total) / Double(Self.sampledColumns * 3)
    }

    private func absDiff(_ a: UInt8, _ b: UInt8) -> UInt8 {
        a > b ? a - b : b - a
    }

    private static func minimumMatchCount(for sampleCount: Int) -> Int {
        max(minimumDistinctMatches, (sampleCount * 3) / 4)
    }

    /// Detects contiguous textured bands at the top and bottom edges that stay
    /// unchanged at offset 0 (sticky headers and footers). Uniform blank
    /// margins are intentionally ignored so empty page edges keep full overlap.
    private static func detectStaticBands(
        current: [UInt8],
        previous: [UInt8],
        height: Int
    ) -> (top: Int, bottom: Int) {
        let maxBand = height / 4
        var top = 0
        while top < maxBand && isStaticRow(top, current: current, previous: previous) {
            top += 1
        }
        if !bandHasTexture(from: 0, to: top, pixels: current) {
            top = 0
        }

        var bottom = 0
        while bottom < maxBand && isStaticRow(height - 1 - bottom, current: current, previous: previous) {
            bottom += 1
        }
        if !bandHasTexture(from: height - bottom, to: height, pixels: current) {
            bottom = 0
        }
        return (top, bottom)
    }

    private static func isStaticRow(_ row: Int, current: [UInt8], previous: [UInt8]) -> Bool {
        let start = row * bytesPerRow
        var badColumns = 0
        return current.withUnsafeBufferPointer { lhs in
            previous.withUnsafeBufferPointer { rhs in
                for column in 0..<sampledColumns {
                    let base = start + column * 4
                    let r = lhs[base] > rhs[base] ? lhs[base] - rhs[base] : rhs[base] - lhs[base]
                    let g = lhs[base + 1] > rhs[base + 1] ? lhs[base + 1] - rhs[base + 1] : rhs[base + 1] - lhs[base + 1]
                    let b = lhs[base + 2] > rhs[base + 2] ? lhs[base + 2] - rhs[base + 2] : rhs[base + 2] - lhs[base + 2]
                    if r > staticRowTolerance || g > staticRowTolerance || b > staticRowTolerance {
                        badColumns += 1
                        if badColumns > 1 {
                            return false
                        }
                    }
                }
                return true
            }
        }
    }

    private static func bandHasTexture(from start: Int, to end: Int, pixels: [UInt8]) -> Bool {
        guard end - start >= 2 else {
            return false
        }
        let refStart = start * bytesPerRow
        return pixels.withUnsafeBufferPointer { buffer in
            for row in (start + 1)..<end {
                let rowStart = row * bytesPerRow
                for column in 0..<sampledColumns {
                    let base = column * 4
                    let r = buffer[rowStart + base] > buffer[refStart + base]
                        ? buffer[rowStart + base] - buffer[refStart + base]
                        : buffer[refStart + base] - buffer[rowStart + base]
                    let g = buffer[rowStart + base + 1] > buffer[refStart + base + 1]
                        ? buffer[rowStart + base + 1] - buffer[refStart + base + 1]
                        : buffer[refStart + base + 1] - buffer[rowStart + base + 1]
                    let b = buffer[rowStart + base + 2] > buffer[refStart + base + 2]
                        ? buffer[rowStart + base + 2] - buffer[refStart + base + 2]
                        : buffer[refStart + base + 2] - buffer[rowStart + base + 2]
                    if r > 8 || g > 8 || b > 8 {
                        return true
                    }
                }
            }
            return false
        }
    }

    private static func rowLuma(for pixels: [UInt8], height: Int) -> [Int] {
        pixels.withUnsafeBufferPointer { buffer in
            [Int](unsafeUninitializedCapacity: height) { luma, initializedCount in
                for row in 0..<height {
                    let start = row * bytesPerRow
                    var total = 0
                    for column in 0..<sampledColumns {
                        let base = start + column * 4
                        total += Int(buffer[base]) + Int(buffer[base + 1]) + Int(buffer[base + 2])
                    }
                    luma[row] = total / (sampledColumns * 3)
                }
                initializedCount = height
            }
        }
    }

    /// Lets CoreGraphics pick the sampled columns: drawing at full height into
    /// a context only `sampledColumns` wide keeps every row intact while lightly
    /// averaging neighboring horizontal pixels to resist thin-stroke aliasing.
    private static func sampledPixels(for image: CGImage) -> [UInt8]? {
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: sampledColumns,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: sampledColumns, height: height))
            return true
        }
        return drawn ? pixels : nil
    }
}
