import XCTest

/// Phases for an outside CPU sampler: idle on a page, steady drawing, idle
/// in the library. Each phase start is appended to /tmp/linework-probes/phases.
final class PerfUITests: LineworkUITestCase {
    func mark(_ phase: String) {
        let line = "\(Date().timeIntervalSince1970) \(phase)\n"
        let url = URL(fileURLWithPath: "/tmp/linework-probes/phases")
        if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(line.data(using: .utf8)!); try? handle.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    func testPhasesForProfiling() {
        openNewNotebook("Perf")
        let mid = middle
        for i in 0..<15 {
            let y = mid.y - 400 + CGFloat(i) * 50
            Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 250, y: y), to: CGPoint(x: mid.x + 250, y: y + 10), steps: 60, wobble: 6), duration: 0.6)
        }
        sleep(5)
        mark("page-idle")
        sleep(20)
        mark("drawing")
        for i in 0..<30 {
            let y = mid.y - 420 + CGFloat(i) * 28
            Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 250, y: y), to: CGPoint(x: mid.x + 250, y: y + 8), steps: 60, wobble: 8), duration: 0.6)
        }
        mark("after-drawing")
        sleep(15)
        mark("library")
        app.buttons["My Library"].firstMatch.tap()
        sleep(20)
        mark("end")
    }
}
