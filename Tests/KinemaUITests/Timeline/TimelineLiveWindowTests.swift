// OWNER: Timeline workstream. The on-screen path, which offscreen tests can't see: in a real window the
// Metal clip area asks for its own frames (display link, one tick per change), presents them, and then
// stops. Runs only with KINEMA_LIVE=1 (it shows a window for under a second); skips, saying so, when the
// window isn't visible: screen locked or covered (the system draws nothing then), or a test runner the
// window server doesn't show windows for — then W7's in-app self-test is the check.
import AppKit
import Foundation
import Testing
@testable import KinemaUI

@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KINEMA_LIVE"] == "1"))
struct TimelineLiveWindowTests {
    @Test func presentsOnChangeAndThenGoesQuiet() async throws {
        let session = try TL.session(TL.project())
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1000, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let panel = TimelinePanelView(session: session)
        window.contentView = panel
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.close() }
        let deadline = Date().addingTimeInterval(3)
        while panel.presentedFrameCount == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        guard window.occlusionState.contains(.visible) else {
            print("TIMELINE-LIVE skipped: the window isn't visible (screen locked or covered)")
            return
        }
        #expect(panel.presentedFrameCount > 0)
        // Settle (thumbnail loads for the fake assets fail fast), then nothing more is drawn.
        let settle = Date().addingTimeInterval(3)
        while !panel.isIdle, Date() < settle { try await Task.sleep(nanoseconds: 10_000_000) }
        let settled = panel.presentedFrameCount
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(panel.isIdle && panel.presentedFrameCount == settled)
        // A change asks for exactly one more frame.
        panel.zoomIn()
        let more = Date().addingTimeInterval(2)
        while panel.presentedFrameCount == settled, Date() < more { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(panel.presentedFrameCount == settled + 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(panel.presentedFrameCount == settled + 1 && panel.isIdle)
        print("TIMELINE-LIVE presented \(panel.presentedFrameCount) frames, last CPU \(String(format: "%.3f", panel.lastFrameCPUSeconds * 1000)) ms")
    }
}
