import XCTest

/// Every lasso action, driven by a finger the way the Pencil drives it,
/// counted on the page.
final class LassoUITests: LineworkUITestCase {
    func testLassoActions() {
        openNewNotebook("Lasso")
        let mid = middle
        Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 150, y: mid.y), to: CGPoint(x: mid.x + 150, y: mid.y + 40)))
        expectStrokes(1, "drawn")

        app.buttons["Lasso"].firstMatch.tap()
        let around = CGRect(x: mid.x - 200, y: mid.y - 80, width: 400, height: 200)
        Touches.drag(Touches.loop(around: around), duration: 1)
        save("lasso-1-selected")
        print("PROBE", canvas.value as? String ?? "")

        tapMenu("Duplicate")
        expectStrokes(2, "duplicate")
        save("lasso-2-duplicated")

        // The copy is selected; a tap inside it brings the menu back.
        tap(at: CGPoint(x: mid.x + 24, y: mid.y + 44))
        tapMenu("Copy")
        tap(at: CGPoint(x: mid.x + 24, y: mid.y + 44))
        tapMenu("Paste")
        expectStrokes(3, "paste")
        save("lasso-3-pasted")

        tap(at: CGPoint(x: mid.x + 48, y: mid.y + 68))
        tapMenu("Delete")
        expectStrokes(2, "delete")

        // Cut the original, paste it back on an empty spot.
        Touches.drag(Touches.loop(around: around), duration: 1)
        tapMenu("Cut")
        expectStrokes(0, "cut")
        tap(at: CGPoint(x: mid.x, y: mid.y - 250))
        tapMenu("Paste")
        expectStrokes(2, "paste after cut")
        save("lasso-4-cut-pasted")
    }

    func testLassoMovesInk() {
        openNewNotebook("Move")
        let mid = middle
        Touches.drag(Touches.wobblyLine(from: CGPoint(x: mid.x - 100, y: mid.y), to: CGPoint(x: mid.x + 100, y: mid.y)))
        expectStrokes(1)
        app.buttons["Lasso"].firstMatch.tap()
        Touches.drag(Touches.loop(around: CGRect(x: mid.x - 150, y: mid.y - 60, width: 300, height: 120)), duration: 1)
        XCTAssertTrue(app.menuItems["Duplicate"].waitForExistence(timeout: 3), "nothing selected")
        save("move-0-selected")
        print("PROBE before", canvas.value as? String ?? "")
        // Drag from inside the box 200pt down.
        Touches.drag((0...20).map { CGPoint(x: mid.x, y: mid.y + CGFloat($0) * 10) }, duration: 0.8)
        save("move-1-moved")
        print("PROBE after", canvas.value as? String ?? "")
        expectStrokes(1)
        // Nothing is left where it was...
        tap(at: CGPoint(x: mid.x, y: mid.y - 300))
        Touches.drag(Touches.loop(around: CGRect(x: mid.x - 150, y: mid.y - 60, width: 300, height: 120)), duration: 1)
        XCTAssertFalse(app.menuItems["Duplicate"].waitForExistence(timeout: 2), "ink still at the old spot")
        // ...and it is where it went.
        Touches.drag(Touches.loop(around: CGRect(x: mid.x - 150, y: mid.y + 140, width: 300, height: 120)), duration: 1)
        XCTAssertTrue(app.menuItems["Duplicate"].waitForExistence(timeout: 3), "ink not at the new spot")
        save("move-2-reselected")
    }
}
