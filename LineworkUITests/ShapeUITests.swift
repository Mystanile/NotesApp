import XCTest

/// Hold-to-snap lines, the way the iPad reported them failing: a line
/// that seemed not to register, then copies stacked on top of each other.
final class ShapeUITests: LineworkUITestCase {
    /// "ink page x,y,w,h" from the canvas probe.
    var inkPage: CGRect {
        let value = canvas.value as? String ?? ""
        guard let range = value.range(of: "ink page ") else { return .null }
        let numbers = value[range.upperBound...].prefix { $0 != ";" }.split(separator: ",").compactMap { Double($0) }
        guard numbers.count == 4 else { return .null }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }

    /// Each stroke's height in page points, from the probe.
    var strokeHeights: [Int] {
        let value = canvas.value as? String ?? ""
        guard let range = value.range(of: "heights ") else { return [] }
        return value[range.upperBound...].split(separator: ",").compactMap { Int($0) }
    }

    func testHeldLinesSnapOncePerStroke() {
        openNewNotebook("Shapes")
        let mid = middle
        for i in 0..<5 {
            let y = mid.y - 300 + CGFloat(i) * 120
            Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 200, y: y), to: CGPoint(x: mid.x + 200, y: y + 4), wobble: 7),
                         duration: 0.5, hold: 0.9)
            expectStrokes(i + 1, "line \(i + 1)")
            save("shape-line-\(i + 1)")
        }
        // Drawn with a 7pt wobble (about 11 page points tall); snapped,
        // one ink width.
        XCTAssertTrue(strokeHeights.allSatisfy { $0 < 8 }, "not every line snapped: \(strokeHeights)")
    }

    func testHeldLineIsStraightAndVisible() {
        openNewNotebook("Line")
        let mid = middle
        Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 200, y: mid.y), to: CGPoint(x: mid.x + 200, y: mid.y + 2), wobble: 8),
                     duration: 0.5, hold: 0.9)
        expectStrokes(1)
        let bounds = inkPage
        print("PROBE line", canvas.value as? String ?? "")
        // Drawn with an 8pt wobble; snapped, it is one ink width tall.
        XCTAssertLessThan(bounds.height, 10, "line did not snap: \(bounds)")
        XCTAssertGreaterThan(bounds.width, 250, "line lost its length: \(bounds)")
        save("shape-straight")
    }

    /// Quick lines, some held and some not, with the autosave landing in
    /// between: every line stays, once, and is still there after the save.
    func testQuickLines_surviveTheAutosave() {
        openNewNotebook("Burst")
        let mid = middle
        for i in 0..<6 {
            let y = mid.y - 300 + CGFloat(i) * 100
            Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 200, y: y), to: CGPoint(x: mid.x + 200, y: y + 3), wobble: 5),
                         duration: 0.3, hold: i.isMultiple(of: 2) ? 0.7 : 0)
            if i == 2 { sleep(2) }   // let one autosave land mid-burst
        }
        expectStrokes(6, "right after the burst")
        sleep(4)
        expectStrokes(6, "after the autosave")
        save("burst-after-save")
        let heights = strokeHeights
        XCTAssertTrue([0, 2, 4].allSatisfy { heights.indices.contains($0) && heights[$0] < 8 }, "held lines didn't all snap: \(heights)")
    }

    /// A fast stroke that ends just before the hold timer's first check
    /// used to lose its snap however long it was held. Five in a row, each
    /// on a fresh page row, each must come out straight.
    func testHoldAfterAFastStroke() {
        openNewNotebook("Fast")
        let mid = middle
        for i in 0..<5 {
            let y = mid.y - 300 + CGFloat(i) * 120
            Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 200, y: y), to: CGPoint(x: mid.x + 200, y: y + 3), wobble: 5),
                         duration: 0.3, hold: 0.8)
            expectStrokes(i + 1)
        }
        save("fast-holds")
        XCTAssertTrue(strokeHeights.allSatisfy { $0 < 8 }, "a fast held stroke stayed freehand: \(strokeHeights)")
    }
}
