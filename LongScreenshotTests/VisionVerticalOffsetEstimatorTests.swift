import CoreGraphics
import Foundation
import Testing
@testable import LongScreenshot

@Suite(.serialized)
struct VisionVerticalOffsetEstimatorTests {
    private static let width = 96
    private static let viewportHeight = 120

    @Test func aConfirmedVisionOffsetIsKept() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 47))

        let offset = estimator.estimateDownwardOffset(
            from: page.frame(top: 47, height: Self.viewportHeight).image,
            to: page.frame(top: 0, height: Self.viewportHeight).image
        )

        #expect(offset == 47)
    }

    /// Vision can lock onto the wrong line of repetitive content with full
    /// confidence; the rows know better and must win.
    @Test func aVisionOffsetTheRowsContradictIsReplacedByTheRows() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 80))

        let offset = estimator.estimateDownwardOffset(
            from: page.frame(top: 47, height: Self.viewportHeight).image,
            to: page.frame(top: 0, height: Self.viewportHeight).image
        )

        #expect(offset == 47)
    }

    /// On a Retina screen every row of content is two rows of pixels. One row
    /// off, Vision's answer still lines up half the rows, too many to call
    /// it contradicted; the right offset lining up all of them must win.
    @Test func aVisionOffsetOneRetinaRowOffIsCorrected() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 49))

        let offset = estimator.estimateDownwardOffset(
            from: doubled(page.frame(top: 24, height: Self.viewportHeight / 2).image),
            to: doubled(page.frame(top: 0, height: Self.viewportHeight / 2).image)
        )

        #expect(offset == 48)
    }

    /// A sticky header or an animation changes some rows at the right offset;
    /// with nothing better on offer, Vision's answer must survive that.
    @Test func aVisionOffsetWithAFewChangedRowsIsKept() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 47))

        let offset = estimator.estimateDownwardOffset(
            from: withSolidBand(page.frame(top: 47, height: Self.viewportHeight).image, rows: 30),
            to: page.frame(top: 0, height: Self.viewportHeight).image
        )

        #expect(offset == 47)
    }

    /// A video or an animated banner in the overlap changes much more than a
    /// sticky header does, and not to one colour; half the overlap changing
    /// is still a scroll.
    @Test func aVisionOffsetWithHalfTheOverlapChangingIsKept() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 47))

        let offset = estimator.estimateDownwardOffset(
            from: withBand(
                from: page.frame(top: 400, height: Self.viewportHeight).image,
                over: page.frame(top: 47, height: Self.viewportHeight).image,
                rows: 36
            ),
            to: page.frame(top: 0, height: Self.viewportHeight).image
        )

        #expect(offset == 47)
    }

    /// On a blank page every offset lines up, so the rows cannot judge and
    /// Vision's answer stands, as it did before rows were consulted.
    @Test func aVisionOffsetTheRowsCannotJudgeIsKept() {
        let blank = solidImage(width: Self.width, height: Self.viewportHeight)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 30))

        #expect(estimator.estimateDownwardOffset(from: blank, to: blank) == 30)
    }

    /// Two lists laid out alike can fool Vision across a jump of the whole
    /// page: only the white between items lines up, and that is no scroll.
    @Test func aVisionOffsetOnlyTheBackgroundAgreesWithIsRejected() {
        let page = SyntheticPage(width: Self.width, height: 600, blankRowsPerItem: 16)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 48))

        // 312 rows down rather than 48: the white bands still line up at 48.
        let offset = estimator.estimateDownwardOffset(
            from: page.frame(top: 312, height: Self.viewportHeight).image,
            to: page.frame(top: 0, height: Self.viewportHeight).image
        )

        #expect(offset == nil)
    }

    @Test func aVisionOffsetOnAListPageIsKept() {
        let page = SyntheticPage(width: Self.width, height: 600, blankRowsPerItem: 16)
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 48))

        let offset = estimator.estimateDownwardOffset(
            from: page.frame(top: 48, height: Self.viewportHeight).image,
            to: page.frame(top: 0, height: Self.viewportHeight).image
        )

        #expect(offset == 48)
    }

    /// A translucent window blurs the desktop behind it: the text scrolls
    /// while that backdrop stays put, so no row is ever pixel-for-pixel what
    /// it was. A scroll must still stand.
    @Test func aVisionOffsetOverATranslucentBackdropIsKept() {
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 47))

        let offset = estimator.estimateDownwardOffset(
            from: translucentFrame(top: 47),
            to: translucentFrame(top: 0)
        )

        #expect(offset == 47)
    }

    /// Over the same backdrop a jump elsewhere on the page lines up nothing
    /// but the gaps between lines, and is still no scroll.
    @Test func aJumpOverATranslucentBackdropIsRejected() {
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 48))

        let offset = estimator.estimateDownwardOffset(
            from: translucentFrame(top: 312),
            to: translucentFrame(top: 0)
        )

        #expect(offset == nil)
    }

    /// Even when Vision cannot align a translucent window, tolerant row
    /// matching must recover the real downward scroll distance.
    @Test func pixelFallbackRecoversScrollOverATranslucentBackdrop() {
        let estimator = VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())

        let offset = estimator.estimateDownwardOffset(
            from: translucentFrame(top: 47),
            to: translucentFrame(top: 0)
        )

        #expect(offset == 47)
    }

    /// A sticky header and footer stay put at offset 0; masking those static
    /// bands lets the fallback match the scrolling content in between.
    @Test func pixelFallbackHandlesStickyHeaderAndFooter() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())

        let current = withTexturedFooter(
            withTexturedHeader(page.frame(top: 47, height: Self.viewportHeight).image, rows: 22),
            rows: 20
        )
        let previous = withTexturedFooter(
            withTexturedHeader(page.frame(top: 0, height: Self.viewportHeight).image, rows: 22),
            rows: 20
        )

        #expect(estimator.estimateDownwardOffset(from: current, to: previous) == 47)
    }

    /// A thin scrollbar thumb shifts independently along the right edge and
    /// must not prevent the row fallback from finding the scroll offset.
    @Test func pixelFallbackToleratesAMovingScrollbar() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())

        let current = withScrollbar(page.frame(top: 47, height: Self.viewportHeight).image, width: 8, thumbTop: 40, thumbHeight: 24)
        let previous = withScrollbar(page.frame(top: 0, height: Self.viewportHeight).image, width: 8, thumbTop: 14, thumbHeight: 24)

        #expect(estimator.estimateDownwardOffset(from: current, to: previous) == 47)
    }

    /// Minor rounding drift from Vision (1–2 rows off) should be snapped to
    /// the pixel-exact offset within the ±3 row refinement window.
    @Test func aVisionOffsetTwoRowsOffOverATranslucentBackdropIsRefined() {
        let estimator = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 49))

        let offset = estimator.estimateDownwardOffset(
            from: translucentFrame(top: 47),
            to: translucentFrame(top: 0)
        )

        #expect(offset == 47)
    }

    /// A page that does not move while a narrow strip of it animates, like
    /// a spinner or a video in a sidebar, lines up at every offset outside
    /// that strip. The strip alone must not pass for content that scrolled.
    @Test(arguments: [false, true])
    func aStandingPageWithANarrowAnimationIsNoScroll(overText: Bool) {
        let width = 960
        let height = 600
        let current = animatedStrip(width: width, height: height, stripWidth: 80, phase: 7, overText: overText)
        let previous = animatedStrip(width: width, height: height, stripWidth: 80, phase: 0, overText: overText)

        for registrar in [UnavailableTranslationRegistrar() as any ImageTranslationRegistering, VisionImageTranslationRegistrar()] {
            let offset = VisionVerticalOffsetEstimator(registrar: registrar)
                .estimateDownwardOffset(from: current, to: previous)
            #expect(offset == nil || offset! < height / 10, "\(type(of: registrar)) stitched \(offset!) rows")
        }
    }

    /// A page that is mostly white space keeps most rows in place when it
    /// scrolls; that must not be taken for a page standing still.
    @Test func aMostlyWhitePageThatScrollsIsStillAScroll() {
        let page = SyntheticPage(width: Self.width, height: 600, blankRowsPerItem: 20)
        let current = page.frame(top: 47, height: Self.viewportHeight).image
        let previous = page.frame(top: 0, height: Self.viewportHeight).image

        #expect(VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 47))
            .estimateDownwardOffset(from: current, to: previous) == 47)
        #expect(VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())
            .estimateDownwardOffset(from: current, to: previous) == 47)
    }

    /// On a list whose items look alike, the rows line up again one item
    /// further on. A frame that did not move, or moved too little to stitch,
    /// must not be taken for a scroll of whole items.
    @Test(arguments: [0, 5])
    func aListOfLookalikeItemsThatBarelyMovedIsNoScroll(scrolled: Int) {
        let height = 600
        let current = lookalikeList(width: 480, height: height, top: scrolled)
        let previous = lookalikeList(width: 480, height: height, top: 0)

        for registrar in [UnavailableTranslationRegistrar() as any ImageTranslationRegistering, VisionImageTranslationRegistrar()] {
            let offset = VisionVerticalOffsetEstimator(registrar: registrar)
                .estimateDownwardOffset(from: current, to: previous)
            #expect(offset == nil || offset! < height / 10, "\(type(of: registrar)) stitched \(offset!) rows")
        }
    }

    /// Vision can answer a whole number of items for a lookalike list that
    /// barely moved; the rows must turn that down just as they turn down
    /// their own whole-item matches.
    @Test(arguments: [false, true])
    func aWholeItemVisionOffsetOnALookalikeListThatBarelyMovedIsNoScroll(numbered: Bool) {
        let height = 600
        let current = lookalikeList(width: 480, height: height, top: 5, numbered: numbered)
        let previous = lookalikeList(width: 480, height: height, top: 0, numbered: numbered)

        let offset = VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 445))
            .estimateDownwardOffset(from: current, to: previous)

        #expect(offset == nil || offset! < height / 10)
    }

    /// Items that look alike but for their number line up a whole item off
    /// as often as at the real scroll, only less closely; the real scroll
    /// must still be found.
    @Test func aLookalikeListWithNumberedItemsStillStitchesARealScroll() {
        let height = 600
        let current = lookalikeList(width: 480, height: height, top: 91, numbered: true)
        let previous = lookalikeList(width: 480, height: height, top: 0, numbered: true)

        #expect(VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())
            .estimateDownwardOffset(from: current, to: previous) == 91)
        #expect(VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: 91))
            .estimateDownwardOffset(from: current, to: previous) == 91)
    }

    /// At screen size the sampled rows of a list can all land in the white
    /// between items. White space lining up a few rows off is no rival to a
    /// real scroll, which must still be found.
    @Test(arguments: [216, 240, 312, 480])
    func aListAtScreenSizeStitchesARealScroll(scrolled: Int) {
        let page = SyntheticPage(width: 1400, height: 3000, blankRowsPerItem: 16)
        let current = page.frame(top: scrolled, height: 1600).image
        let previous = page.frame(top: 0, height: 1600).image

        #expect(VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())
            .estimateDownwardOffset(from: current, to: previous) == scrolled)
        #expect(VisionVerticalOffsetEstimator(registrar: FixedTranslationRegistrar(y: CGFloat(scrolled)))
            .estimateDownwardOffset(from: current, to: previous) == scrolled)
    }

    /// Captured surfaces often pad their rows; the signatures must step by the
    /// image's real stride rather than by its width.
    @Test func paddedRowsAreReadAtTheirRealStride() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let estimator = VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())

        let offset = estimator.estimateDownwardOffset(
            from: padded(page.frame(top: 47, height: Self.viewportHeight).image),
            to: padded(page.frame(top: 0, height: Self.viewportHeight).image)
        )

        #expect(offset == 47)
    }

    /// A cropped image hands out its parent's whole buffer; reading it as the
    /// crop's own pixels would compare the wrong rows.
    @Test func croppedImagesAreNotReadThroughTheirParentsBuffer() {
        let page = SyntheticPage(width: Self.width, height: 600)
        let whole = page.frame(top: 0, height: 600).image
        let estimator = VisionVerticalOffsetEstimator(registrar: UnavailableTranslationRegistrar())

        let offset = estimator.estimateDownwardOffset(
            from: whole.cropping(to: CGRect(x: 0, y: 147, width: Self.width, height: Self.viewportHeight))!,
            to: whole.cropping(to: CGRect(x: 0, y: 100, width: Self.width, height: Self.viewportHeight))!
        )

        #expect(offset == 47)
    }

    // MARK: - Helpers

    /// A white page, or one with lines of text, that stands still while the
    /// left `stripWidth` columns animate: their colours shift with `phase`.
    private func animatedStrip(width: Int, height: Int, stripWidth: Int, phase: Int, overText: Bool) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let offset = (row * width + column) * 4
                if column < stripWidth {
                    bytes[offset] = UInt8(truncatingIfNeeded: (row + phase) &* 37)
                    bytes[offset + 1] = UInt8(truncatingIfNeeded: (row + phase) &* 11 &+ column)
                    bytes[offset + 2] = UInt8(truncatingIfNeeded: (row + phase) &* 5)
                } else if overText, row % 24 >= 8, (row &* 31 &+ column &* 17) % 7 == 0 {
                    bytes[offset] = 30
                    bytes[offset + 1] = 30
                    bytes[offset + 2] = 30
                }
            }
        }
        let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }

    /// A list `top` rows down whose items, 40 rows each, all look the same,
    /// or, when `numbered`, differ only in a narrow number at their left.
    private func lookalikeList(width: Int, height: Int, top: Int, numbered: Bool = false) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            let item = (top + row) / 40
            let itemRow = (top + row) % 40
            for column in 0..<width where itemRow >= 6 && itemRow < 34 {
                let offset = (row * width + column) * 4
                if numbered, column < 24 {
                    bytes[offset] = UInt8(truncatingIfNeeded: item &* 67)
                    bytes[offset + 1] = UInt8(truncatingIfNeeded: item &* 151 &+ itemRow)
                    bytes[offset + 2] = UInt8(truncatingIfNeeded: item &* 29)
                    continue
                }
                bytes[offset] = UInt8(truncatingIfNeeded: itemRow &* 7 &+ column / 9)
                bytes[offset + 1] = UInt8(truncatingIfNeeded: itemRow &* 13)
                bytes[offset + 2] = UInt8(truncatingIfNeeded: 200 &- itemRow &* 3)
            }
        }
        let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }

    private func padded(_ image: CGImage) -> CGImage {
        let bytesPerRow = image.width * 4 + 64
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let result = context.makeImage()!
        precondition(result.bytesPerRow == bytesPerRow)
        return result
    }

    /// Paints the top `rows` rows of `image` one colour, like a sticky header.
    private func withSolidBand(_ image: CGImage, rows: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: image.height - rows, width: image.width, height: rows))
        return context.makeImage()!
    }

    /// Paints a textured sticky header over the top `rows` rows of `image`.
    private func withTexturedHeader(_ image: CGImage, rows: Int) -> CGImage {
        editingPixels(of: image) { bytes, width, _ in
            for row in 0..<rows {
                for column in 0..<width {
                    let offset = (row * width + column) * 4
                    bytes[offset] = UInt8((row * 29 + column * 11) % 200)
                    bytes[offset + 1] = UInt8((row * 17 + column * 5) % 180)
                    bytes[offset + 2] = 210
                    bytes[offset + 3] = 255
                }
            }
        }
    }

    /// Paints a textured sticky footer over the bottom `rows` rows of `image`.
    private func withTexturedFooter(_ image: CGImage, rows: Int) -> CGImage {
        editingPixels(of: image) { bytes, width, height in
            for index in 0..<rows {
                let row = height - rows + index
                for column in 0..<width {
                    let offset = (row * width + column) * 4
                    bytes[offset] = UInt8((index * 23 + column * 13) % 190)
                    bytes[offset + 1] = UInt8(90 + (index * 11) % 100)
                    bytes[offset + 2] = UInt8((column * 7) % 220)
                    bytes[offset + 3] = 255
                }
            }
        }
    }

    private func editingPixels(
        of image: CGImage,
        _ edit: (inout [UInt8], Int, Int) -> Void
    ) -> CGImage {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        edit(&bytes, width, height)
        let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }

    /// Paints a scrollbar track and thumb along the right edge of `image`.
    private func withScrollbar(_ image: CGImage, width barWidth: Int, thumbTop: Int, thumbHeight: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(CGColor(red: 0.94, green: 0.94, blue: 0.94, alpha: 1))
        context.fill(CGRect(x: image.width - barWidth, y: 0, width: barWidth, height: image.height))
        context.setFillColor(CGColor(red: 0.55, green: 0.55, blue: 0.57, alpha: 1))
        context.fill(CGRect(x: image.width - barWidth, y: image.height - thumbTop - thumbHeight, width: barWidth, height: thumbHeight))
        return context.makeImage()!
    }

    /// Paints the top `rows` rows of `source` over the top of `image`, like a
    /// video playing there.
    private func withBand(from source: CGImage, over image: CGImage, rows: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let band = source.cropping(to: CGRect(x: 0, y: 0, width: source.width, height: rows))!
        context.draw(band, in: CGRect(x: 0, y: image.height - rows, width: image.width, height: rows))
        return context.makeImage()!
    }

    /// Stretches `image` to twice its height, each row drawn twice.
    private func doubled(_ image: CGImage) -> CGImage {
        let context = CGContext(
            data: nil, width: image.width, height: image.height * 2, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height * 2))
        return context.makeImage()!
    }

    /// Lines of text `top` rows down a page, over a backdrop that shades
    /// a little from top to bottom and left to right and does not scroll.
    private func translucentFrame(top: Int) -> CGImage {
        let width = Self.width
        let height = Self.viewportHeight
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            let pageRow = top + row
            for column in 0..<width {
                let offset = (row * width + column) * 4
                let isText = pageRow % SyntheticPage.itemHeight >= 8
                    && (pageRow &* 31 &+ column &* 17 &+ (pageRow / 3) &* column) % 5 == 0
                if isText {
                    bytes[offset] = UInt8(150 + pageRow % 100)
                    bytes[offset + 1] = UInt8(150 + (pageRow &* 7) % 100)
                    bytes[offset + 2] = 230
                } else {
                    bytes[offset] = UInt8(60 + row * 12 / height + column * 4 / width)
                    bytes[offset + 1] = UInt8(66 + row * 10 / height)
                    bytes[offset + 2] = UInt8(76 + column * 6 / width)
                }
            }
        }
        let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }

    private func solidImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
