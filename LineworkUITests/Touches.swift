import XCTest

/// Real finger paths for UI tests. XCUICoordinate can only drag in a
/// straight line; a lasso needs a loop and a shape needs a wobble.
enum Touches {
    /// One finger along `points` over `duration`, held still at the end
    /// for `hold`. Window coordinates.
    static func drag(_ points: [CGPoint], duration: TimeInterval = 0.6, hold: TimeInterval = 0,
                     orientation: UIInterfaceOrientation = .portrait,
                     file: StaticString = #filePath, line: UInt = #line) {
        let step = duration / Double(max(points.count - 1, 1))
        if let failure = LWSynthesizeFingerPath(points.map { NSValue(cgPoint: $0) }, step, hold, orientation.rawValue) {
            XCTFail("touch path: \(failure)", file: file, line: line)
        }
    }

    /// A closed loop around `rect`, starting and ending at its top middle.
    static func loop(around rect: CGRect, steps: Int = 40) -> [CGPoint] {
        (0...steps).map { i in
            let t = Double(i) / Double(steps) * 2 * .pi - .pi / 2
            return CGPoint(x: rect.midX + rect.width / 2 * CGFloat(cos(t)), y: rect.midY + rect.height / 2 * CGFloat(sin(t)))
        }
    }

    /// A hand-drawn line from a to b: a small wobble, many samples.
    static func wobblyLine(from a: CGPoint, to b: CGPoint, steps: Int = 30, wobble: CGFloat = 2) -> [CGPoint] {
        (0...steps).map { i in
            let t = CGFloat(i) / CGFloat(steps)
            let jitter = sin(t * 17) * wobble
            return CGPoint(x: a.x + (b.x - a.x) * t + jitter, y: a.y + (b.y - a.y) * t - jitter)
        }
    }
}
