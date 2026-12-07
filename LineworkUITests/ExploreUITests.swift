import XCTest

final class ExploreUITests: LineworkUITestCase {
    func testExploreLasso() {
        app.launch()
        app.buttons["Add"].firstMatch.tap()
        app.buttons["New Notebook"].tap()
        XCTAssertTrue(app.textFields["Notebook title"].waitForExistence(timeout: 8))
        app.textFields["Notebook title"].tap()
        app.typeText("Lasso")
        app.buttons["Create"].tap()
        sleep(2)
        dump("explore-notebook")
        save("explore-notebook")
        let frame = app.windows.firstMatch.frame
        let mid = CGPoint(x: frame.midX, y: frame.midY)
        Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 150, y: mid.y), to: CGPoint(x: mid.x + 150, y: mid.y + 40)))
        sleep(1)
        save("explore-drawn")
        app.buttons["Lasso"].firstMatch.tap()
        Touches.drag(Touches.loop(around: CGRect(x: mid.x - 200, y: mid.y - 80, width: 400, height: 200)), duration: 1)
        sleep(2)
        save("explore-lassoed")
        dump("explore-lassoed")
    }
}
