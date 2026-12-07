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
        ]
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

