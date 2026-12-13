import XCTest
@testable import Linework

/// The main-thread watchdog's stack capture: while the main thread is
/// stuck, another thread can obtain its frames. Without this, a launch
/// hang reported "(none)" and nothing could say where it was.
final class HangCaptureTests: XCTestCase {
    func testMainThreadStack_isCapturedWhileItIsBlocked() {
        XCTAssertTrue(Thread.isMainThread)
        MainThreadWatchdog.start()   // idempotent; the host app may have started it

        let captured = expectation(description: "stack captured")
        nonisolated(unsafe) var stack: String?
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            stack = MainThreadWatchdog.captureMainThreadStack()
            captured.fulfill()
        }
        // Block main the way a stuck coordinated read would.
        deliberatelyBlockMainThread(seconds: 1.0)

        wait(for: [captured], timeout: 3)
        let frames = try? XCTUnwrap(stack)
        XCTAssertNotNil(frames, "no stack came back")
        XCTAssertTrue(frames?.contains("deliberatelyBlockMainThread") == true,
                      "the captured stack should show the blocking frame:\n\(frames ?? "")")
    }

    func testPollInterval_isCoarse_butStillResolvesStalls() {
        XCTAssertGreaterThanOrEqual(MainThreadWatchdog.pollInterval, 0.2, "polling 20x/s drains the battery")
        XCTAssertLessThan(MainThreadWatchdog.pollInterval, MainThreadWatchdog.stallThreshold,
                          "a stall must be seen within a poll or two")
    }

    func testPause_stopsPings_andResumeRestartsThem() async throws {
        MainThreadWatchdog.start()
        defer { MainThreadWatchdog.resume() }
        let interval = MainThreadWatchdog.pollInterval

        MainThreadWatchdog.pause()
        // The thread may be mid-sleep; let it reach the pause.
        try await Task.sleep(nanoseconds: UInt64((interval * 2 + 0.3) * 1_000_000_000))
        let before = MainThreadWatchdog.pingsSent
        try await Task.sleep(nanoseconds: UInt64((interval * 4) * 1_000_000_000))
        XCTAssertEqual(MainThreadWatchdog.pingsSent, before, "no pings while paused")

        MainThreadWatchdog.resume()
        // Pings go only to a main thread that is busy: keep it busy.
        deliberatelyBlockMainThread(seconds: interval * 4 + 0.3)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertGreaterThan(MainThreadWatchdog.pingsSent, before, "pings resume")
    }

    /// An idle app is not woken: a main run loop asleep waiting for events
    /// gets no pings (it used to get four a second, forever).
    func testNoPings_whileTheMainRunLoopSleeps() async throws {
        MainThreadWatchdog.start()
        let interval = MainThreadWatchdog.pollInterval
        try await Task.sleep(nanoseconds: UInt64((interval * 2) * 1_000_000_000))
        let before = MainThreadWatchdog.pingsSent
        nonisolated(unsafe) var wakes = 0
        let counter = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in wakes += 1 }
        CFRunLoopAddObserver(CFRunLoopGetMain(), counter, .commonModes)
        try await Task.sleep(nanoseconds: UInt64((interval * 8) * 1_000_000_000))
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), counter, .commonModes)
        print("WAKES \(wakes) in \(interval * 8) s; pings \(MainThreadWatchdog.pingsSent - before)")
        XCTAssertLessThanOrEqual(MainThreadWatchdog.pingsSent - before, 2, "an idle main thread was pinged")
    }

    @inline(never)
    private func deliberatelyBlockMainThread(seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}
