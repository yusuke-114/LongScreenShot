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
    private let maximumHorizontalMovement: CGFloat = 3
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
    /// Rows closer than this in every channel count as the same row when
    /// judging how many different rows lined up. They may differ in as many
    /// columns as a match may miss: a narrow strip that animates on its own
    /// is not content that scrolled, so it must not make rows different.
    private static let distinctRowTolerance: UInt8 = 6
    /// Mean channel difference below which an offset is an exact match.
    private static let exactMatchMAD = 1.0

    private let height: Int
    private let currentPixels: [UInt8]
    private let previousPixels: [UInt8]
    private let currentLuma: [Int]
    private let previousLuma: [Int]
    private let topStaticRows: Int
    private let bottomStaticRows: Int
    private let hasEnoughDistinctRows: Bool
    private let isStandingStill: Bool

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
            hasEnoughDistinctRows = Self.hasDistinctRows(
                sampledCurrent,
                from: bands.top,
                to: current.height - bands.bottom
            )
            isStandingStill = Self.standsStill(
                current: sampledCurrent,
                previous: sampledPrevious,
                from: bands.top,
                to: current.height - bands.bottom
            )
        } else {
            height = 0
            currentPixels = []
            previousPixels = []
            currentLuma = []
            previousLuma = []
            topStaticRows = 0
            bottomStaticRows = 0
            hasEnoughDistinctRows = false
            isStandingStill = false
        }
    }

    /// Checks an offset found some other way. The rows have the final say when
    /// they make a clear case, and otherwise refine Vision's estimate within
    /// ±3 rows to eliminate rounding or Retina half-row drift.
    func verify(_ candidate: Int) -> Int? {
        guard height > 0, candidate > 0, candidate < height else {
            return candidate
        }
        if isStandingStill {
            return nil
        }
        if isContradicted(candidate) {
            return bestOffset()?.offset
        }
        let rows = sampleRows(for: candidate, maximumCount: Self.sampleCount)
        let candidateMatches = matchScore(at: candidate, rows: rows).matchedCount
        // Vision can answer a whole number of lookalike items for a frame
        // that barely moved; the rows turn that down as they do their own.
        let minimumOffset = max(4, height / 10)
        if hasEnoughDistinctRows,
           !rows.isEmpty,
           candidate >= minimumOffset,
           smallOffsetLinesUp(
               asWellAs: Double(candidateMatches) / Double(rows.count),
               meanMAD: meanMAD(at: candidate, rows: rows),
               below: minimumOffset
           ) {
            return nil
        }
        if candidateMatches < Self.minimumMatchCount(for: rows.count),
           let best = bestOffset(),
           best.offset != candidate,
           best.matches >= candidateMatches + max(4, rows.count / 3) {
            return best.offset
        }
        return refine(candidate)
    }

    func bestOffset() -> (offset: Int, matches: Int)? {
        // A frame with hardly any different rows lines up everywhere, so no
        // offset could pass the distinct-row check; skip the whole search.
        guard height > 0, hasEnoughDistinctRows, !isStandingStill else {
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
                    let allowedLumaMisses = rows.count - minimumRequired
                    var lumaMisses = 0
                    for row in rows where abs(curLuma[row] - prevLuma[row + offset]) > Int(Self.tolerance) {
                        lumaMisses += 1
                        if lumaMisses > allowedLumaMisses {
                            break
                        }
                    }
                    guard lumaMisses <= allowedLumaMisses else {
                        continue
                    }

                    let candidateScore = matchScore(at: offset, rows: rows, required: minimumRequired)
                    guard candidateScore.matchedCount >= minimumRequired,
                          candidateScore.distinct >= Self.minimumDistinctMatches else {
                        continue
                    }
                    let ratio = Double(candidateScore.matchedCount) / Double(rows.count)
                    // The mean difference only breaks ties, so it is worked
                    // out for offsets that can still win.
                    if let currentBest = best, ratio < currentBest.ratio - 1e-6 {
                        continue
                    }
                    let meanMAD = meanMAD(at: offset, rows: rows)
                    let isBetter: Bool
                    if let currentBest = best {
                        isBetter = ratio > currentBest.ratio + 1e-6 || meanMAD < currentBest.meanMAD
                    } else {
                        isBetter = true
                    }
                    if isBetter && !isContradicted(offset) {
                        best = (offset, candidateScore.matchedCount, ratio, meanMAD)
                    }
                }
            }
        }

        guard let candidate = best,
              !smallOffsetLinesUp(asWellAs: candidate.ratio, meanMAD: candidate.meanMAD, below: minimumOffset) else {
            return nil
        }
        let refined = refine(candidate.offset)
        if refined != candidate.offset {
            let rows = sampleRows(for: refined, maximumCount: Self.sampleCount)
            let refinedScore = matchScore(at: refined, rows: rows)
            if refinedScore.distinct >= Self.minimumDistinctMatches,
               refinedScore.matchedCount >= Self.minimumMatchCount(for: rows.count),
               !isContradicted(refined) {
                return (refined, refinedScore.matchedCount)
            }
        }
        return (candidate.offset, candidate.matches)
    }

    /// Whether the frame lines up at least as well where it was, or a few
    /// rows from there, as at an offset whose rows matched at `ratio` with
    /// `meanMAD`. Items that look alike line up again one item further on, so
    /// a frame that did not move, or moved too little to stitch, would
    /// otherwise pass for a scroll of whole items. Where as many rows match,
    /// the closer match wins: items told apart only by a narrow number line
    /// up less closely a whole item off than at the real scroll.
    private func smallOffsetLinesUp(asWellAs ratio: Double, meanMAD: Double, below limit: Int) -> Bool {
        for offset in 0..<limit {
            let rows = sampleRows(for: offset, maximumCount: Self.sampleCount)
            guard !rows.isEmpty else {
                continue
            }
            let minimumRequired = Self.minimumMatchCount(for: rows.count)
            // White space lines up anywhere; only an offset that lines up
            // different rows is a rival, as for the offsets searched above.
            let score = matchScore(at: offset, rows: rows, required: minimumRequired)
            let matches = score.matchedCount
            guard matches >= minimumRequired, score.distinct >= Self.minimumDistinctMatches else {
                continue
            }
            let smallRatio = Double(matches) / Double(rows.count)
            if smallRatio > ratio + 1e-6 {
                return true
            }
            if smallRatio >= ratio - 1e-6, self.meanMAD(at: offset, rows: rows) <= meanMAD + 0.5 {
                return true
            }
        }
        return false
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
            if !present.contains(where: { Self.isAlike(currentPixels, row, currentPixels, $0, tolerance: Self.tolerance, maxBadColumns: 0) }) {
                present.append(row)
            }
            if Self.isAlike(currentPixels, row, previousPixels, row + offset, tolerance: Self.tolerance, maxBadColumns: Self.maxOutlierColumns),
               !matched.contains(where: { Self.isAlike(currentPixels, row, currentPixels, $0, tolerance: Self.tolerance, maxBadColumns: 0) }) {
                matched.append(row)
            }
        }
        return present.count >= Self.minimumDistinctMatches && matched.count * 3 < present.count
    }

    /// Nudges `candidate` up to 3 rows either way when a neighbour lines up
    /// clearly better. An offset whose rows already line up exactly is left
    /// alone, so a correct Vision answer is never moved.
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

        let initialRows = sampleRows(for: candidate, maximumCount: Self.refineSampleCount)
        guard !initialRows.isEmpty else {
            return candidate
        }
        let initialMatches = matchScore(at: candidate, rows: initialRows).matchedCount
        var bestOffset = candidate
        var bestRatio = Double(initialMatches) / Double(initialRows.count)
        var bestMAD = meanMAD(at: candidate, rows: initialRows)
        if initialMatches == initialRows.count, bestMAD <= Self.exactMatchMAD {
            return candidate
        }

        for offset in lower...upper where offset != candidate {
            let rows = sampleRows(for: offset, maximumCount: Self.refineSampleCount)
            guard !rows.isEmpty else {
                continue
            }
            let ratio = Double(matchScore(at: offset, rows: rows).matchedCount) / Double(rows.count)
            guard ratio >= bestRatio - 1e-6 else {
                continue
            }
            let mad = meanMAD(at: offset, rows: rows)
            if (mad + 0.5 < bestMAD) || (ratio > bestRatio + 1e-6 && mad <= bestMAD + 0.5) {
                bestOffset = offset
                bestRatio = ratio
                bestMAD = mad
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

    /// How many of `rows` line up at `offset`, and how many different rows
    /// those were - a blank page lines up everywhere, so matches alone prove
    /// nothing. Stops early once `required` matches are out of reach.
    private func matchScore(
        at offset: Int,
        rows: [Int],
        required: Int = 0
    ) -> (matchedCount: Int, distinct: Int) {
        var matchedCount = 0
        var misses = 0
        var distinct: [Int] = []
        distinct.reserveCapacity(Self.minimumDistinctMatches)
        for row in rows {
            guard Self.isAlike(
                currentPixels,
                row,
                previousPixels,
                row + offset,
                tolerance: Self.tolerance,
                maxBadColumns: Self.maxOutlierColumns
            ) else {
                misses += 1
                if rows.count - misses < required {
                    return (matchedCount, distinct.count)
                }
                continue
            }
            matchedCount += 1
            if distinct.count < Self.minimumDistinctMatches,
               !distinct.contains(where: { Self.isAlike(currentPixels, row, currentPixels, $0, tolerance: Self.distinctRowTolerance, maxBadColumns: Self.maxOutlierColumns) }) {
                distinct.append(row)
            }
        }
        return (matchedCount, distinct.count)
    }

    private func meanMAD(at offset: Int, rows: [Int]) -> Double {
        guard !rows.isEmpty else {
            return 255
        }
        var total = 0.0
        for row in rows {
            total += rowMAD(row, row + offset)
        }
        return total / Double(rows.count)
    }

    /// Whether every row lines up with the previous frame where it is, changed
    /// only in a few columns: a page standing still while a narrow strip of it
    /// animates. Every row, not most: a page that is mostly white space keeps
    /// most rows in place when it scrolls. Identical frames do not count, so a
    /// blank page still leaves the call to Vision.
    private static func standsStill(
        current: [UInt8],
        previous: [UInt8],
        from start: Int,
        to end: Int
    ) -> Bool {
        let span = end - start
        guard span > 0 else {
            return false
        }
        let count = min(refineSampleCount, span)
        var matched = 0
        var isIdentical = true
        for sample in 1...count {
            let row = start + (sample * span) / (count + 1)
            if isAlike(current, row, previous, row, tolerance: tolerance, maxBadColumns: maxOutlierColumns) {
                matched += 1
            }
            if isIdentical, !isAlike(current, row, previous, row, tolerance: staticRowTolerance, maxBadColumns: 0) {
                isIdentical = false
            }
        }
        return !isIdentical && matched == count
    }

    /// Whether the scrolling part of the current frame shows enough different
    /// rows for any offset to be told apart from the others.
    private static func hasDistinctRows(
        _ pixels: [UInt8],
        from start: Int,
        to end: Int
    ) -> Bool {
        let span = end - start
        guard span > 0 else {
            return false
        }
        let count = min(64, span)
        var distinct: [Int] = []
        for sample in 1...count {
            let row = start + (sample * span) / (count + 1)
            if !distinct.contains(where: { isAlike(pixels, row, pixels, $0, tolerance: distinctRowTolerance, maxBadColumns: maxOutlierColumns) }) {
                distinct.append(row)
                if distinct.count >= minimumDistinctMatches {
                    return true
                }
            }
        }
        return false
    }

    private func rowMAD(_ row: Int, _ otherRow: Int) -> Double {
        let start = row * Self.bytesPerRow
        let otherStart = otherRow * Self.bytesPerRow
        var total = 0
        currentPixels.withUnsafeBufferPointer { lhs in
            previousPixels.withUnsafeBufferPointer { rhs in
                for column in 0..<Self.sampledColumns {
                    let base = column * 4
                    total += Int(Self.absDiff(lhs[start + base], rhs[otherStart + base]))
                    total += Int(Self.absDiff(lhs[start + base + 1], rhs[otherStart + base + 1]))
                    total += Int(Self.absDiff(lhs[start + base + 2], rhs[otherStart + base + 2]))
                }
            }
        }
        return Double(total) / Double(Self.sampledColumns * 3)
    }

    private static func isAlike(
        _ pixels: [UInt8],
        _ row: Int,
        _ otherPixels: [UInt8],
        _ otherRow: Int,
        tolerance: UInt8,
        maxBadColumns: Int
    ) -> Bool {
        let start = row * bytesPerRow
        let otherStart = otherRow * bytesPerRow
        var badColumns = 0
        return pixels.withUnsafeBufferPointer { lhs in
            otherPixels.withUnsafeBufferPointer { rhs in
                for column in 0..<sampledColumns {
                    let base = column * 4
                    if absDiff(lhs[start + base], rhs[otherStart + base]) > tolerance
                        || absDiff(lhs[start + base + 1], rhs[otherStart + base + 1]) > tolerance
                        || absDiff(lhs[start + base + 2], rhs[otherStart + base + 2]) > tolerance {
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

    private static func absDiff(_ a: UInt8, _ b: UInt8) -> UInt8 {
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
        while top < maxBand && isAlike(current, top, previous, top, tolerance: staticRowTolerance, maxBadColumns: 1) {
            top += 1
        }
        if !bandHasTexture(from: 0, to: top, pixels: current) {
            top = 0
        }

        var bottom = 0
        while bottom < maxBand && isAlike(current, height - 1 - bottom, previous, height - 1 - bottom, tolerance: staticRowTolerance, maxBadColumns: 1) {
            bottom += 1
        }
        if !bandHasTexture(from: height - bottom, to: height, pixels: current) {
            bottom = 0
        }
        return (top, bottom)
    }

    private static func bandHasTexture(from start: Int, to end: Int, pixels: [UInt8]) -> Bool {
        guard end - start >= 2 else {
            return false
        }
        return ((start + 1)..<end).contains {
            !isAlike(pixels, $0, pixels, start, tolerance: 8, maxBadColumns: 0)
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
