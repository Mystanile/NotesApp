import XCTest

/// Shared setup: a fresh app past login and onboarding, drawing with a
/// finger (the simulator has no Pencil; with "Draw with finger" a finger
/// takes exactly the Pencil's path through the canvas and the lasso).
class LineworkUITestCase: XCTestCase {
    var app: XCUIApplication!
    static let probes = URL(fileURLWithPath: "/tmp/linework-probes/ui", isDirectory: true)

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += [
            "-hasSeenOnboarding", "YES",
            "-isGuestMode", "YES",
            "-fingerDrawing", "YES",
            "-pageStripVisible", "NO",
            "-uiTestProbe", "YES",
        ]
    }

    var canvas: XCUIElement { app.descendants(matching: .any).matching(identifier: "canvas").firstMatch }

    /// The open page's stroke count, from the canvas probe.
    var strokeCount: Int {
        let value = canvas.value as? String ?? ""
        return Int(value.split(separator: " ").first ?? "") ?? -1
    }

    /// Waits until the page holds `count` strokes.
    func expectStrokes(_ count: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(4)
        while strokeCount != count && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(strokeCount, count, "\(message) - \(canvas.value as? String ?? "no value")", file: file, line: line)
    }

    /// Launches and opens a new blank notebook named `title`.
    func openNewNotebook(_ title: String) {
        app.launch()
        app.buttons["Add"].firstMatch.tap()
        app.buttons["New Notebook"].tap()
        XCTAssertTrue(app.textFields["Notebook title"].waitForExistence(timeout: 8))
        let unique = "\(title) \(Int(Date().timeIntervalSince1970) % 100000)"
        app.textFields["Notebook title"].tap()
        app.typeText(unique)
        app.buttons["Create"].tap()
        if !canvas.waitForExistence(timeout: 5) {
            // Created but left in the library: open it.
            let cell = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", unique + ",")).firstMatch
            if cell.waitForExistence(timeout: 3) { cell.tap() }
        }
        if !canvas.waitForExistence(timeout: 8) { dump("no-canvas"); XCTFail("no canvas probe") }
    }

    /// Taps an edit-menu item, paging the menu forward if it is further on.
    func tapMenu(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let item = app.menuItems[title].firstMatch
        if !item.waitForExistence(timeout: 3) {
            for _ in 0..<4 where !item.exists {
                let next = app.buttons["Next Page"].firstMatch
                guard next.exists else { break }
                next.tap()
            }
        }
        guard item.waitForExistence(timeout: 2) else {
            dump("menu-missing-\(title)")
            return XCTFail("no menu item \(title)", file: file, line: line)
        }
        item.tap()
    }

    var middle: CGPoint {
        let frame = app.windows.firstMatch.frame
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    func tap(at point: CGPoint) {
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x, dy: point.y)).tap()
    }

    func save(_ name: String) {
        try? FileManager.default.createDirectory(at: Self.probes, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: Self.probes.appendingPathComponent("\(name).png"))
    }

    func dump(_ name: String) {
        try? FileManager.default.createDirectory(at: Self.probes, withIntermediateDirectories: true)
        try? app.debugDescription.write(to: Self.probes.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
    }
}

