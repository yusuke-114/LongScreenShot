import CoreGraphics
import Foundation
import Testing
@testable import LongScreenshot

@Suite(.serialized)
struct ScrollingCaptureContentUpdateTests {
    private static let width = 96
    private static let viewportHeight = 120

    /// A video or animation in the selection changes pixels without the page
    /// moving; once such a frame stitches nothing, content updates must stop
    /// taking frames until something is stitched again.
    @Test @MainActor func contentUpdatesPauseAfterAFrameThatStitchedNothing() async throws {
        let page = SyntheticPage(width: Self.width, height: 600)
        let service = CountingCaptureService(frames: [
            page.frame(top: 0, height: Self.viewportHeight),
            page.frame(top: 5, height: Self.viewportHeight),
            page.frame(top: 40, height: Self.viewportHeight)
        ])
        let store = ScrollingCaptureStore(
            captureService: service,
            offsetEstimator: ScriptedOffsetEstimator(offsets: [0, 40])
        )
        defer { store.cancelCapture() }

        try await store.beginCapture(selection: makeSelection())
        try await waitUntil { store.capturedFrameCount == 1 }

        #expect(store.captureAfterContentUpdate())
        try await waitUntil { service.capturedFrameCount == 1 }
        try await Task.sleep(for: .milliseconds(300))

        #expect(!store.captureAfterContentUpdate())
        #expect(store.capturedFrameCount == 1)

        // A real scroll still captures, and stitching resumes content updates.
        store.captureAfterScrollActivity()
        try await waitUntil { store.capturedFrameCount == 2 }
        #expect(store.captureAfterContentUpdate())
    }

    /// A scroll made while content updates are paused, say by Page Down
    /// right after a nudge too small to stitch, must still be captured once
    /// the pause is over, even if the page stops changing before then.
    @Test @MainActor func aContentUpdateDuringThePauseIsCapturedWhenItEnds() async throws {
        let page = SyntheticPage(width: Self.width, height: 600)
        let service = CountingCaptureService(frames: [
            page.frame(top: 0, height: Self.viewportHeight),
            page.frame(top: 5, height: Self.viewportHeight),
            page.frame(top: 40, height: Self.viewportHeight)
        ])
        let store = ScrollingCaptureStore(
            captureService: service,
            offsetEstimator: ScriptedOffsetEstimator(offsets: [0, 40])
        )
        defer { store.cancelCapture() }

        try await store.beginCapture(selection: makeSelection())
        try await waitUntil { store.capturedFrameCount == 1 }

        store.captureAfterContentUpdate()
        try await waitUntil { service.capturedFrameCount == 1 }
        try await Task.sleep(for: .milliseconds(300))

        // Page Down while paused; the page then stands still.
        #expect(!store.captureAfterContentUpdate())
        try await waitUntil(timeout: 3) { store.capturedHeight == 160 }
        #expect(store.capturedHeight == 160)
    }

    /// Finishing while a change made during the pause still waits to be
    /// captured must capture it first, or the last Page Down is lost.
    @Test @MainActor func finishingDuringThePauseCapturesTheWaitingChange() async throws {
        let page = SyntheticPage(width: Self.width, height: 600)
        let service = CountingCaptureService(frames: [
            page.frame(top: 0, height: Self.viewportHeight),
            page.frame(top: 5, height: Self.viewportHeight),
            page.frame(top: 40, height: Self.viewportHeight)
        ])
        let store = ScrollingCaptureStore(
            captureService: service,
            offsetEstimator: ScriptedOffsetEstimator(offsets: [0, 40])
        )
        defer { store.cancelCapture() }

        try await store.beginCapture(selection: makeSelection())
        try await waitUntil { store.capturedFrameCount == 1 }

        store.captureAfterContentUpdate()
        try await waitUntil { service.capturedFrameCount == 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!store.captureAfterContentUpdate())

        var finished: ScrollingCaptureArtifact?
        store.finishCapture { finished = $0 }
        try await waitUntil { finished != nil }
        #expect(finished?.height == 160)
        finished?.removeTemporaryFiles()
    }

    private func makeSelection() -> ScrollingCaptureSelection {
        ScrollingCaptureSelection(
            displayID: 1,
            sourceRect: CGRect(x: 0, y: 0, width: Self.width, height: Self.viewportHeight),
            backingScale: 1
        )
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for the capture pipeline to make progress.")
    }
}

@MainActor
private final class CountingCaptureService: ScreenRegionCapturing {
    private let frames: [ScrollingCaptureFrame]
    private var nextIndex = 0
    private(set) var capturedFrameCount = 0

    init(frames: [ScrollingCaptureFrame]) {
        self.frames = frames
    }

    func requestPermission() -> Bool { true }

    func startCapture(
        selection: ScrollingCaptureSelection,
        onFrame: @escaping (ScrollingCaptureFrame) -> Void
    ) async throws {
        nextIndex = 1
        onFrame(frames[0])
    }

    func captureFrame() async throws -> ScrollingCaptureFrame? {
        guard nextIndex < frames.count else { return nil }
        defer { nextIndex += 1 }
        capturedFrameCount += 1
        return frames[nextIndex]
    }

    func stopCapture() {}
}
