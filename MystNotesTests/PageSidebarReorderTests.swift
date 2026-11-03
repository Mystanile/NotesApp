import XCTest
import SwiftUI
@testable import Mystnotes

/// The sidebar is a `List` with `.onMove` since Nov 3, 2026. The one piece
/// of our own logic left is turning its insert-before slot into the page's
/// final index.
final class PageSidebarReorderTests: XCTestCase {
    typealias List = PageSidebarReorderList<EmptyView, EmptyView>

    func testFinalIndex_movingDownLandsBeforeTheSlot() {
        // [A B C D], A dropped before D (slot 3) ends at index 2.
        XCTAssertEqual(List.finalIndex(from: 0, destination: 3), 2)
        // Dropped after the last page (slot 4) ends last.
        XCTAssertEqual(List.finalIndex(from: 0, destination: 4), 3)
    }

    func testFinalIndex_movingUpIsTheSlot() {
        XCTAssertEqual(List.finalIndex(from: 3, destination: 0), 0)
        XCTAssertEqual(List.finalIndex(from: 2, destination: 1), 1)
    }

    func testFinalIndex_droppedInPlaceStays() {
        XCTAssertEqual(List.finalIndex(from: 1, destination: 1), 1)
        XCTAssertEqual(List.finalIndex(from: 1, destination: 2), 1)
    }
}
