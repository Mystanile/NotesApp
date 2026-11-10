import XCTest
import SwiftData
import PencilKit
@testable import Mystnotes

/// Two-library sync tests: independent devices sharing one sync folder,
/// driving the real `SyncRunner`. See `SyncTestHarness`.
@MainActor
final class SyncTests: XCTestCase {
    private var harness: SyncTestHarness!

    override func setUpWithError() throws {
        harness = try SyncTestHarness()
    }

    override func tearDown() {
        harness.tearDown()
        harness = nil
    }

    // MARK: Harness control

    /// Not a merge test - this proves the harness is wired through the real
    /// engine and the real folder. If this fails, nothing else here means
    /// anything.
    func testHarness_notebookPushedByOneDeviceIsPulledByAnother() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")

        let notebook = try ipad.createNotebook(title: "Physics", pageCount: 8)
        let notebookID = notebook.id
        let pageIDs = try XCTUnwrap(ipad.pages(ofNotebook: notebookID)).map(\.id)

        harness.clock.advance()
        try ipad.sync()
        harness.clock.advance()
        try mac.sync()

        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID), "Mac never received the notebook")
        XCTAssertEqual(macPages.map(\.id), pageIDs, "page identities must survive the trip")
        for pageID in pageIDs {
            XCTAssertEqual(mac.ink(forPageID: pageID), ipad.ink(forPageID: pageID),
                           "Mac's ink for page \(pageID) differs from the iPad's")
        }

        // The two devices are genuinely separate libraries.
        XCTAssertNotEqual(ipad.filesDirectory, mac.filesDirectory)
        XCTAssertNotEqual(try ipad.context.fetchCount(FetchDescriptor<Page>()), 0)
    }

    // MARK: What the first real two-device run found (Sept 12, 2026)

    /// Invariant 10. The iPad's crash log showed SyncRunner.run on the main
    /// thread, inside a coordinated iCloud read, killed by the watchdog on
    /// entering Airplane Mode: with the module's default MainActor isolation
    /// every sync type was implicitly main-actor and Task.detached was
    /// inferred main-actor too. The runner must execute off main when
    /// started the way SyncEngine starts it.
    func testRunner_executesOffTheMainThread_whenDetached() async throws {
        let ipad = try harness.makeDevice("iPad")
        _ = try ipad.createNotebook(title: "A", pageCount: 2)
        harness.clock.advance()

        final class ThreadProbe: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var calls = 0
            private(set) var onMain = 0
            func record() { lock.lock(); calls += 1; if Thread.isMainThread { onMain += 1 }; lock.unlock() }
        }
        let probe = ThreadProbe()
        var environment = ipad.environment
        let clock = harness.clock
        environment.now = { probe.record(); return clock.now }
        let container = ipad.container
        let env = environment

        try await Task.detached(priority: .utility) {
            try SyncRunner(container: container, environment: env).run(pull: true, push: true)
        }.value

        XCTAssertGreaterThan(probe.calls, 0, "the runner consulted the clock")
        XCTAssertEqual(probe.onMain, 0, "the sync runner executed on the main thread \(probe.onMain) of \(probe.calls) times")

        // And through the engine's own entry point, called from the main
        // actor exactly as SyncEngine.start does. The first version of this
        // test passed while the app still hung, because the app's closure
        // captured the engine; this pins the code the app runs.
        let probe2 = ThreadProbe()
        var env2 = ipad.environment
        env2.now = { probe2.record(); return clock.now }
        harness.clock.advance()
        let outcome = await SyncEngine.runDetached(container: container, environment: env2, pull: true, push: true).value
        if case .failure(let error) = outcome { XCTFail("\(error)") }
        XCTAssertGreaterThan(probe2.calls, 0)
        XCTAssertEqual(probe2.onMain, 0, "SyncEngine.runDetached executed on the main thread \(probe2.onMain) of \(probe2.calls) times")
    }

    /// `Date()` has microseconds; the file has milliseconds. The content
    /// signature must be computed from what the file says, or every
    /// notebook file "doesn't match its index entry" after one round trip
    /// and stays pending on every device forever - which is exactly what
    /// happened on the iPad and the Mac.
    func testSubMillisecondDates_doNotLeaveNotebooksPendingForever() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Spike", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))

        // A real-clock edit: 0.4567 ms past the second.
        let realClock = harness.clock.advance().addingTimeInterval(0.0004567)
        try ipad.edit(page: pages[0], ink: Data("1".utf8))
        pages[0].markModified(at: realClock)
        try XCTUnwrap(try ipad.notebook(id: notebook.id)).markSettingsModified(at: realClock)
        try ipad.context.save()

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertNotNil(mac.state.lastAppliedRemoteSignature, "the Mac's pull must be complete, not pending")

        // And the Mac can now publish its own edit - the part that never
        // happened on the real devices.
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebook.id))
        let macInk = Data("M".utf8)
        harness.clock.advance(); try mac.edit(page: macPages[1], ink: macInk)
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        XCTAssertEqual(ipad.ink(forPageID: pages[1].id), macInk, "the Mac's edit reached the iPad")
        XCTAssertEqual(harness.pageInFolder(pages[1].id)?.drawingHash, PayloadHash.sha256(of: macInk))
    }

    /// iCloud delivers files in its own time. An index another device wrote
    /// *before* our last push can land *after* it. It must still be read:
    /// "already applied" is a matter of content, not of timestamps.
    func testIndexArrivingOutOfOrder_isStillApplied() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebook.id))

        // Mac edits page 2 and pushes - but its index is "in transit".
        let macInk = Data("Mac page 2".utf8)
        harness.clock.advance(); try mac.edit(page: macPages[1], ink: macInk)
        harness.clock.advance(); try mac.sync()
        let inTransit = try Data(contentsOf: harness.folderFile("index.json"))

        // iPad edits page 1 and pushes later; its index is now the file.
        harness.clock.advance(); try ipad.edit(page: ipadPages[0], ink: Data("iPad page 1".utf8))
        harness.clock.advance(); try ipad.sync()

        // Now the Mac's older index lands over it.
        try inTransit.write(to: harness.folderFile("index.json"))
        harness.clock.advance(); try ipad.sync()

        XCTAssertEqual(ipad.ink(forPageID: macPages[1].id), macInk, "the older-but-newly-arrived index must be applied")
        XCTAssertEqual(try ipad.pages(ofNotebook: notebook.id)?.count, 2)
    }

    /// The index's entries were written by a build that hashed differently
    /// (or the index and the notebook file came from different pushes). The
    /// file is here and readable, so it's applied *and* the notebook is
    /// republished with a current entry - otherwise no device could ever
    /// replace the stale one and every notebook would be pending forever.
    /// Exactly what the first real run hit after the signature fix shipped.
    func testStaleIndexEntry_isAppliedAndRepublished_notPendingForever() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        harness.clock.advance(); try ipad.sync()

        // Rewrite the entry's signature the way an old build would have.
        var index = try harness.readIndex()
        index.notebooks = index.notebooks.map { e in var e = e; e.contentSignature = "old-format-" + e.contentSignature.prefix(8); return e }
        try harness.writeJSON(index, to: "index.json")

        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.pages(ofNotebook: notebook.id)?.count, 2, "the file is applied despite the stale entry")
        let entry = try XCTUnwrap(try harness.readIndex().notebooks.first { $0.id == notebook.id })
        XCTAssertFalse(entry.contentSignature.hasPrefix("old-format"), "the Mac republished a current entry")
        XCTAssertEqual(try harness.readIndex().deviceName, "Mac")

        harness.clock.advance(); try mac.sync()
        XCTAssertNotNil(mac.state.lastAppliedRemoteSignature, "with a matching entry the pull completes")
    }

    /// A notebook that was pending at push time was published with the
    /// folder's own entry. Once its file is here, the next push must
    /// publish this library's version even though nothing changed
    /// locally in between. (It didn't: the push had recorded the local
    /// signature as "last pushed", so it thought it was done.)
    func testNotebookPendingAtPushTime_isPublishedByTheNextPush_withoutALocalChange() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let a = try ipad.createNotebook(title: "A", pageCount: 1)
        let b = try ipad.createNotebook(title: "B", pageCount: 2)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let macB = try XCTUnwrap(try mac.pages(ofNotebook: b.id))
        let macInk = Data("Mac on B".utf8)
        harness.clock.advance(); try mac.edit(page: macB[0], ink: macInk)

        // B's file goes missing (still downloading) for the Mac's push.
        let bFile = harness.folderFile("notebooks/\(b.id.uuidString).json")
        let parked = bFile.appendingPathExtension("notyet")
        try FileManager.default.moveItem(at: bFile, to: parked)
        harness.clock.advance(); try mac.sync()
        XCTAssertNotEqual(harness.pageInFolder(macB[0].id)?.drawingHash, PayloadHash.sha256(of: macInk), "B was pending: not published")
        try FileManager.default.moveItem(at: parked, to: bFile)

        // Nothing changes on the Mac. The next sync must still publish B.
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(harness.pageInFolder(macB[0].id)?.drawingHash, PayloadHash.sha256(of: macInk), "B published once its file was back")
        _ = a
    }

    // MARK: A notebook file that never arrives

    /// Two devices share notebook B; the Mac edits a page, then B's file is
    /// gone from the folder (and `placeholder` makes it look "downloading").
    private func setUpLostNotebook(placeholder: Bool = false) throws
        -> (mac: SyncTestDevice, ipad: SyncTestDevice, macPageID: UUID, ink: Data, bFile: URL) {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let b = try ipad.createNotebook(title: "B", pageCount: 2)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let macB = try XCTUnwrap(try mac.pages(ofNotebook: b.id))
        let ink = Data("Mac on B".utf8)
        harness.clock.advance(); try mac.edit(page: macB[0], ink: ink)
        let bFile = harness.folderFile("notebooks/\(b.id.uuidString).json")
        try FileManager.default.moveItem(at: bFile, to: harness.folderFile("lost-B.json"))
        if placeholder {
            let dot = bFile.deletingLastPathComponent().appendingPathComponent(".\(bFile.lastPathComponent).icloud")
            try Data().write(to: dot)
        }
        return (mac, ipad, macB[0].id, ink, bFile)
    }

    func testAbsentNotebook_overAnHour_isRepublishedFromThisLibrary() throws {
        let t = try setUpLostNotebook()
        harness.clock.advance(); try t.mac.sync()
        XCTAssertNotEqual(harness.pageInFolder(t.macPageID)?.drawingHash, PayloadHash.sha256(of: t.ink), "inside the grace period: still pending")
        harness.clock.advance(seconds: 3700); try t.mac.sync()
        XCTAssertEqual(harness.pageInFolder(t.macPageID)?.drawingHash, PayloadHash.sha256(of: t.ink), "absent for over an hour: republished")
        harness.clock.advance(); try t.ipad.sync()
        XCTAssertEqual(t.ipad.ink(forPageID: t.macPageID), t.ink, "the other device gets the republished page")
    }

    /// B pulled N with only P1; A then added P2 and pushed; N's file is
    /// lost. B republishes N with P1 only. The orphan pass must not move
    /// P2's payload to trash in that round, and A's next push restores P2.
    func testRepublishedNotebook_doesNotOrphanPagesTheRepublisherNeverSaw() throws {
        let a = try harness.makeDevice("A")
        let b = try harness.makeDevice("B")
        b.orphanGracePeriod = 3600
        let n = try a.createNotebook(title: "N", pageCount: 1)
        harness.clock.advance(); try a.sync()
        harness.clock.advance(); try b.sync()
        let p2 = try a.addPage(to: n)
        let p2Ink = try XCTUnwrap(a.ink(forPageID: p2.id))
        harness.clock.advance(); try a.sync()
        // B edits P1 so its copy differs from the folder's entry.
        let bP1 = try XCTUnwrap(try b.pages(ofNotebook: n.id)?.first)
        harness.clock.advance(); try b.edit(page: bP1, ink: Data("B edit".utf8))
        let nFile = harness.folderFile("notebooks/\(n.id.uuidString).json")
        // B must not see P2 yet: its pull only counts what it can read.
        let lost = harness.folderFile("lost-N.json")
        try FileManager.default.moveItem(at: nFile, to: lost)
        harness.clock.advance(); try b.sync()
        harness.clock.advance(seconds: 3700); try b.sync()   // republishes N with P1 only
        let p2Name = "\(PayloadHash.sha256(of: p2Ink)).drawing"
        XCTAssertTrue(harness.folderPayloadNames().contains(p2Name), "P2's payload was not orphaned by the republish round")

        harness.clock.advance(); try a.sync()
        XCTAssertEqual(a.ink(forPageID: p2.id), p2Ink, "A still has P2")
        XCTAssertNotNil(harness.pageInFolder(p2.id), "the folder's N lists P2 again")
        XCTAssertTrue(harness.folderPayloadNames().contains(p2Name), "…with its payload in files/, not only in trash")
        harness.clock.advance(); try b.sync()
        XCTAssertEqual(b.ink(forPageID: p2.id), p2Ink, "B gets P2")
    }

    func testAbsentNotebook_underAnHour_staysPending() throws {
        let t = try setUpLostNotebook()
        harness.clock.advance(); try t.mac.sync()
        harness.clock.advance(seconds: 1800); try t.mac.sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.bFile.path), "not written inside the hour")
        XCTAssertNotEqual(harness.pageInFolder(t.macPageID)?.drawingHash, PayloadHash.sha256(of: t.ink))
    }

    func testPlaceholderNotebook_overAnHour_staysPending() throws {
        let t = try setUpLostNotebook(placeholder: true)
        harness.clock.advance(); try t.mac.sync()
        harness.clock.advance(seconds: 7200); try t.mac.sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.bFile.path), "a downloading file is never replaced")
        XCTAssertNotEqual(harness.pageInFolder(t.macPageID)?.drawingHash, PayloadHash.sha256(of: t.ink))
    }

    func testAbsentNotebook_returningBeforeTheHour_clearsTheEntryAndMerges() throws {
        let t = try setUpLostNotebook()
        harness.clock.advance(); try t.mac.sync()
        XCTAssertNotNil(t.mac.state.absentNotebooksData, "first seen absent is remembered")
        try FileManager.default.moveItem(at: harness.folderFile("lost-B.json"), to: t.bFile)
        harness.clock.advance(seconds: 1800); try t.mac.sync()
        XCTAssertNil(t.mac.state.absentNotebooksData, "the file is back: entry cleared")
        XCTAssertEqual(harness.pageInFolder(t.macPageID)?.drawingHash, PayloadHash.sha256(of: t.ink), "normal merge and push happened")
        // And a later absence starts a fresh clock.
        try FileManager.default.moveItem(at: t.bFile, to: harness.folderFile("lost-B.json"))
        harness.clock.advance(seconds: 3700); try t.mac.sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.bFile.path), "fresh absence: still inside the grace period")
    }

    /// The folder holds something other than this library, but the device's
    /// stored "last pushed" marker happens to equal its own state (a
    /// leftover from a push that had to substitute the folder's entry).
    /// The marker must not decide; the folder must.
    func testStaleLastPushMarker_doesNotStopAPush() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebook.id))
        let macInk = Data("Mac's edit".utf8)
        harness.clock.advance(); try mac.edit(page: macPages[0], ink: macInk)
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(harness.pageInFolder(macPages[0].id)?.drawingHash, PayloadHash.sha256(of: macInk), "precondition: published")

        // The folder loses the Mac's write (an older index lands over it)
        // while the Mac's marker still says "I pushed exactly this".
        let older = harness.historyFileNames().first!
        try Data(contentsOf: harness.folderFile("index-history/\(older)")).write(to: harness.folderFile("index.json"))
        mac.state.lastAppliedRemoteSignature = nil
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(harness.pageInFolder(macPages[0].id)?.drawingHash, PayloadHash.sha256(of: macInk), "the Mac must publish again because the folder differs")
        XCTAssertEqual(try harness.readIndex().deviceName, "Mac")
    }

    // MARK: Conflict versions (M0 task 8)

    /// Both devices pushed while offline; iCloud kept the loser's index as
    /// an unresolved conflict version. Reading it as a second snapshot
    /// brings the loser's page edit in, and the conflict is marked
    /// resolved only once everything merged.
    func testConflictVersionOfTheIndex_isMergedAndResolved() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Spike", pageCount: 4)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebook.id))
        let iInk = Data("I".utf8), mInk = Data("M".utf8)

        // Offline: iPad draws on page 1, Mac on page 2. iPad "wins" the
        // folder; the Mac's write becomes a conflict version.
        harness.clock.advance(); try ipad.edit(page: ipadPages[0], ink: iInk)
        harness.clock.advance(); try mac.edit(page: macPages[1], ink: mInk)
        harness.clock.advance(); try mac.sync()           // Mac's index + notebook file land first...
        let macIndex = try Data(contentsOf: harness.folderFile("index.json"))
        let macNotebook = try Data(contentsOf: harness.folderFile("notebooks/\(notebook.id.uuidString).json"))
        // ...then iCloud replaces them with the iPad's (ignoring the Mac's), keeping the Mac's as conflicts.
        ipad.state.lastAppliedRemoteSignature = nil
        ipad.state.lastPushSignature = ""
        try harness.writeJSON(try harness.readIndex(), to: "index.json")  // no-op; iPad must not see Mac's yet
        harness.clock.advance()
        // Force the iPad to push without merging the Mac's write: park the Mac's files, push, then plant them as conflicts.
        let parkedIndex = harness.folderFile("index.json.mac"), parkedNotebook = harness.folderFile("notebooks/\(notebook.id.uuidString).json.mac")
        try macIndex.write(to: parkedIndex); try macNotebook.write(to: parkedNotebook)
        try Data(contentsOf: harness.folderFile("index-history/\(harness.historyFileNames().first!)")).write(to: harness.folderFile("index.json"))
        try ipad.sync()
        XCTAssertEqual(try harness.readIndex().deviceName, "iPad", "the iPad's index is current")
        for device in [ipad, mac] {
            device.plantedConflicts[harness.folderFile("index.json").standardizedFileURL] = [parkedIndex]
            device.plantedConflicts[harness.folderFile("notebooks/\(notebook.id.uuidString).json").standardizedFileURL] = [parkedNotebook]
        }

        harness.clock.advance(); try ipad.sync()
        XCTAssertEqual(ipad.ink(forPageID: macPages[1].id), mInk, "the Mac's edit came in through the conflict version")
        XCTAssertEqual(ipad.ink(forPageID: ipadPages[0].id), iInk, "the iPad kept its own")
        XCTAssertFalse(ipad.resolvedConflicts.isEmpty, "the conflict was marked resolved after a complete merge")

        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(mac.ink(forPageID: ipadPages[0].id), iInk)
        XCTAssertEqual(mac.ink(forPageID: macPages[1].id), mInk)
        let final = try XCTUnwrap(harness.pageInFolder(macPages[1].id))
        XCTAssertEqual(final.drawingHash, PayloadHash.sha256(of: mInk), "the folder now carries the union")
    }

    // MARK: Folder layout (M0 task 6)

    // MARK: A page's artwork stack (Sept 19, 2026)

    /// A page can hold several pieces of artwork - a PDF page as its paper
    /// with photos placed over it - and the other device must draw them in
    /// the same order. The stack travels per document with its position;
    /// every file behind it arrives; and a record written before ordering
    /// existed (no `stackOrder`) still draws first.
    func testArtworkStack_roundTripsWithItsOrderAndEveryFile() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")

        let notebook = try ipad.createNotebook(title: "Lecture", pageCount: 1)
        let page = try XCTUnwrap(ipad.pages(ofNotebook: notebook.id)?.first)
        // A photo that was there first, then a PDF imported *under* it as
        // the paper, then a second photo on top.
        let photo = try ipad.importArtwork(onto: page, named: "photo.png", bytes: Data("photo".utf8), stackOrder: nil)
        let paper = try ipad.importArtwork(onto: page, named: "paper.pdf", bytes: Data("%PDF-paper".utf8),
                                           sourceType: "pdf", stackOrder: -1)
        let sticker = try ipad.importArtwork(onto: page, named: "sticker.png", bytes: Data("sticker".utf8), stackOrder: 1)
        XCTAssertEqual(try ipad.artwork(onPageID: page.id).map(\.id), [paper.id, photo.id, sticker.id])

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try mac.artwork(onPageID: page.id)
        XCTAssertEqual(arrived.map(\.id), [paper.id, photo.id, sticker.id], "same stack, same order")
        XCTAssertEqual(arrived.map(\.stackOrder), [-1, nil, 1])
        XCTAssertEqual(arrived.map(\.sourceType), ["pdf", "image", "image"])
        for name in ["photo.png", "paper.pdf", "sticker.png"] {
            XCTAssertEqual(mac.payload(named: name), ipad.payload(named: name), "\(name) must arrive with the page")
        }
    }

    /// A recording travels inside its page: the other device gets the
    /// record with its dates, length and title, and the audio file itself,
    /// content-addressed in `files/`.
    func testRecording_roundTripsWithItsAudioFile() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")

        let notebook = try ipad.createNotebook(title: "Lecture", pageCount: 1)
        let page = try XCTUnwrap(ipad.pages(ofNotebook: notebook.id)?.first)
        let audio = Data("fake-aac-bytes".utf8)
        let started = Date(timeIntervalSince1970: 1_800_000_000.25)
        let recording = try ipad.addRecording(to: page, named: "\(UUID().uuidString).m4a", bytes: audio,
                                              startedAt: started, duration: 93.5, title: "Week 4")

        harness.clock.advance(); try ipad.sync()
        let stored = try FileManager.default.contentsOfDirectory(atPath: harness.folderFile("files").path)
        XCTAssertTrue(stored.contains { $0.hasSuffix(".m4a") }, "the audio is a payload in files/: \(stored)")

        harness.clock.advance(); try mac.sync()
        let arrived = try mac.recordings(onPageID: page.id)
        XCTAssertEqual(arrived.map(\.id), [recording.id])
        let copy = try XCTUnwrap(arrived.first)
        XCTAssertEqual(copy.duration, 93.5)
        XCTAssertEqual(copy.title, "Week 4")
        XCTAssertEqual(copy.fileRef, recording.fileRef)
        XCTAssertEqual(try XCTUnwrap(copy.startedAt).timeIntervalSince1970, started.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(mac.payload(named: recording.fileRef), audio, "the second device gets the file")
    }

    /// Deleting a recording is a page edit: it reaches the other device.
    func testRecording_deletionTravelsWithThePage() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Lecture", pageCount: 1)
        let page = try XCTUnwrap(ipad.pages(ofNotebook: notebook.id)?.first)
        let kept = try ipad.addRecording(to: page, named: "\(UUID().uuidString).m4a", bytes: Data("one".utf8))
        let gone = try ipad.addRecording(to: page, named: "\(UUID().uuidString).m4a", bytes: Data("two".utf8))
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.recordings(onPageID: page.id).count, 2)

        harness.clock.advance()
        Recording.delete(gone, in: ipad.context, store: DrawingStore.inDirectory(ipad.filesDirectory), now: harness.clock.now)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertEqual(try mac.recordings(onPageID: page.id).map(\.id), [kept.id])
    }

    /// The order is not incidental: reading the stack back from a decoded
    /// snapshot, ties between records with no position fall back to the id
    /// on both devices, so two pre-ordering imports never swap.
    func testArtworkStack_tiesAreStableAcrossDevices() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Old", pageCount: 1)
        let page = try XCTUnwrap(ipad.pages(ofNotebook: notebook.id)?.first)
        let first = try ipad.importArtwork(onto: page, named: "one.png", bytes: Data("one".utf8), stackOrder: nil)
        let second = try ipad.importArtwork(onto: page, named: "two.png", bytes: Data("two".utf8), stackOrder: nil)
        let expected = [first.id, second.id].sorted { $0.uuidString < $1.uuidString }
        XCTAssertEqual(try ipad.artwork(onPageID: page.id).map(\.id), expected)

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.artwork(onPageID: page.id).map(\.id), expected)
    }

    func testPush_writesIndexAndOneFilePerNotebook_neverLibraryJSON() throws {
        let ipad = try harness.makeDevice("iPad")
        let a = try ipad.createNotebook(title: "A", pageCount: 2)
        let b = try ipad.createNotebook(title: "B", pageCount: 1)
        harness.clock.advance(); try ipad.sync()

        XCTAssertTrue(harness.folderFileExists("index.json"))
        XCTAssertTrue(harness.folderFileExists("notebooks/\(a.id.uuidString).json"))
        XCTAssertTrue(harness.folderFileExists("notebooks/\(b.id.uuidString).json"))
        XCTAssertFalse(harness.folderFileExists("library.json"), "format 1 must never be written again")

        let index = try harness.readIndex()
        XCTAssertEqual(index.formatVersion, librarySnapshotFormatVersion)
        XCTAssertEqual(Set(index.notebooks.map(\.id)), [a.id, b.id])
    }

    func testPush_rewritesOnlyTheNotebookThatChanged() throws {
        let ipad = try harness.makeDevice("iPad")
        let a = try ipad.createNotebook(title: "A", pageCount: 2)
        let b = try ipad.createNotebook(title: "B", pageCount: 2)
        harness.clock.advance(); try ipad.sync()
        let aBefore = try Data(contentsOf: harness.folderFile("notebooks/\(a.id.uuidString).json"))
        let bBefore = try Data(contentsOf: harness.folderFile("notebooks/\(b.id.uuidString).json"))

        let aPages = try XCTUnwrap(try ipad.pages(ofNotebook: a.id))
        harness.clock.advance(); try ipad.edit(page: aPages[0], ink: Data("edit".utf8))
        harness.clock.advance(); try ipad.sync()

        XCTAssertNotEqual(try Data(contentsOf: harness.folderFile("notebooks/\(a.id.uuidString).json")), aBefore, "A changed and must be rewritten")
        XCTAssertEqual(try Data(contentsOf: harness.folderFile("notebooks/\(b.id.uuidString).json")), bBefore, "B did not change and must not be touched")
    }

    /// iCloud delivers files in no particular order. If the index lands
    /// before a notebook file it points at, the pull applies what is there,
    /// leaves the "pulled" marker alone, and finishes on a later pull.
    func testPull_indexBeforeNotebookFile_appliesTheRestAndCompletesLater() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let a = try ipad.createNotebook(title: "A", pageCount: 2)
        let b = try ipad.createNotebook(title: "B", pageCount: 2)
        harness.clock.advance(); try ipad.sync()

        // B's file hasn't "arrived" yet.
        let bFile = harness.folderFile("notebooks/\(b.id.uuidString).json")
        let parked = bFile.appendingPathExtension("notyet")
        try FileManager.default.moveItem(at: bFile, to: parked)

        harness.clock.advance(); try mac.sync()
        XCTAssertNotNil(try mac.notebook(id: a.id), "A arrived and must be applied")
        XCTAssertEqual(try mac.pages(ofNotebook: a.id)?.count, 2)
        XCTAssertNotNil(try mac.notebook(id: b.id), "B's settings are in the index; the notebook should exist")
        XCTAssertEqual(try mac.pages(ofNotebook: b.id)?.count, 0, "B's pages can't exist yet")
        XCTAssertNil(mac.state.lastAppliedRemoteSignature, "an incomplete pull must not be marked done")

        try FileManager.default.moveItem(at: parked, to: bFile)
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.pages(ofNotebook: b.id)?.count, 2, "B's pages must land once the file is here")
        XCTAssertNotNil(mac.state.lastAppliedRemoteSignature)
    }

    /// A folder written by the format-1 engine (one `library.json`) is read
    /// on the first sync, migrated on the first push, and left in place.
    func testLegacyLibraryJSON_isReadOnceAndLeftInPlace() throws {
        let pageID = UUID(), notebookID = UUID()
        let ink = Data("legacy ink".utf8)
        try FileManager.default.createDirectory(at: harness.folderFile("files"), withIntermediateDirectories: true)
        try ink.write(to: harness.folderFile("files/\(pageID.uuidString).drawing"))
        let legacy = LibrarySnapshot(
            formatVersion: 1,
            exportedAt: harness.clock.now,
            deviceName: "OldBuild",
            folders: [],
            notebooks: [NotebookDTO(
                formatVersion: nil, id: notebookID, title: "From the old format", coverStyle: "default",
                createdAt: harness.clock.now, modifiedAt: harness.clock.now, settingsModifiedAt: nil, folderID: nil,
                pages: [PageDTO(id: pageID, index: 0, type: "paged", template: "blank",
                                drawingFileRef: "\(pageID.uuidString).drawing", backgroundRef: nil,
                                recognizedTextCache: nil, ocrUpdatedAt: nil, modifiedAt: nil, aspectRatio: nil,
                                textBlocks: [], stickers: [], importedDocuments: [])],
                links: [])],
            notebookIndex: nil,
            tombstones: []
        )
        try harness.writeJSON(legacy, to: "library.json")
        let legacyBytes = try Data(contentsOf: harness.folderFile("library.json"))

        let mac = try harness.makeDevice("Mac")
        harness.clock.advance(); try mac.sync()

        XCTAssertEqual(try mac.notebook(id: notebookID)?.title, "From the old format")
        XCTAssertEqual(mac.ink(forPageID: pageID), ink)
        XCTAssertTrue(harness.folderFileExists("index.json"), "the push should have written the new layout")
        XCTAssertTrue(harness.folderFileExists("notebooks/\(notebookID.uuidString).json"))
        XCTAssertEqual(try Data(contentsOf: harness.folderFile("library.json")), legacyBytes, "library.json is never rewritten or removed")
    }

    /// A folder from a newer build is refused, and nothing local changes.
    func testNewerFormat_isRefusedAndTouchesNothing() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "Mine", pageCount: 1)
        try FileManager.default.createDirectory(at: harness.workingDirectory, withIntermediateDirectories: true)
        try Data("""
        {"formatVersion": 99, "exportedAt": "2030-01-01T00:00:00.000Z", "deviceName": "Future",
         "folders": [], "notebooks": [], "tombstones": [], "somethingNew": true}
        """.utf8).write(to: harness.folderFile("index.json"))

        XCTAssertThrowsError(try ipad.sync()) { error in
            XCTAssertTrue(error is SyncRunner.SyncFormatError, "expected the format gate, got \(error)")
        }
        XCTAssertEqual(try ipad.notebook(id: notebook.id)?.title, "Mine")
        XCTAssertEqual(try ipad.pages(ofNotebook: notebook.id)?.count, 1)
        XCTAssertFalse(harness.folderFileExists("notebooks/\(notebook.id.uuidString).json"), "must not write into a newer folder")
        XCTAssertNil(ipad.state.lastAppliedRemoteSignature)
    }

    /// Notebook settings merge on their own clock: a rename here survives a
    /// later page edit there.
    func testRenameOnOneDevice_survivesLaterPageEditOnTheOther() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 2).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        harness.clock.advance(); try ipad.rename(try XCTUnwrap(try ipad.notebook(id: notebookID)), to: "Physics 101")
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        let macInk = Data("Mac wrote later".utf8)
        harness.clock.advance(); try mac.edit(page: macPages[0], ink: macInk)

        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()

        for device in [ipad, mac] {
            XCTAssertEqual(try device.notebook(id: notebookID)?.title, "Physics 101", "\(device.name) lost the rename")
            XCTAssertEqual(device.ink(forPageID: macPages[0].id), macInk, "\(device.name) lost the page edit")
        }
    }

    // MARK: The index is rebuildable from the folder (M0 task 19)

    /// A smart folder is a folder with a saved search. The search travels
    /// with it, and an edit to it on one device reaches the other.
    func testSmartFolder_searchSyncs() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let exams = try ipad.createFolder(name: "Exams")
        exams.smartQuery = "exam"
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let onMac = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Folder>()).first { $0.id == exams.id })
        XCTAssertEqual(onMac.smartQuery, "exam")

        onMac.smartQuery = "midterm"
        try mac.context.save()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        let onIPad = try ModelContext(ipad.container).fetch(FetchDescriptor<Folder>()).first { $0.id == exams.id }
        XCTAssertEqual(onIPad?.smartQuery, "midterm")
    }

    /// Invariant 4. Build a library with folders, notebooks, pages, ink, a
    /// text block and a link; sync it; wipe the index; rebuild. Everything
    /// the index said before, it says again.
    func testRebuild_reconstructsTheIndexFromTheFolder() throws {
        let ipad = try harness.makeDevice("iPad")
        let school = try ipad.createFolder(name: "School")
        let physics = try ipad.createFolder(name: "Physics", parent: school)
        let mechanics = try ipad.createNotebook(title: "Mechanics", pageCount: 3)
        mechanics.folder = physics
        let loose = try ipad.createNotebook(title: "Loose notes", pageCount: 2)
        let mPages = try XCTUnwrap(try ipad.pages(ofNotebook: mechanics.id))
        let lPages = try XCTUnwrap(try ipad.pages(ofNotebook: loose.id))
        harness.clock.advance(); try ipad.addTextBlock(to: mPages[0], content: "F = ma")
        harness.clock.advance(); _ = try ipad.addLink(from: mPages[1], to: lPages[0])
        let store = DrawingStore.inDirectory(ipad.filesDirectory)
        harness.clock.advance()
        mPages[2].drawingFileRef = try store.save(InkFixtures.drawing(inkType: .pencil, strokes: 2), pageID: mPages[2].id)
        mPages[2].markModified(at: harness.clock.now)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()

        let before = try ipad.shape()
        let inkBefore = try XCTUnwrap(store.load(pageID: mPages[2].id))
        XCTAssertEqual(before.notebooks.count, 2, "precondition")

        try LibraryRebuild.rebuild(container: ipad.container, environment: ipad.environment)

        XCTAssertEqual(try ipad.shape(), before, "the rebuilt index must say exactly what the original did")
        let rebuiltStore = DrawingStore.inDirectory(ipad.filesDirectory)
        assertStrokesEqual(try XCTUnwrap(rebuiltStore.load(pageID: mPages[2].id)), inkBefore, "ink after rebuild")
        for page in lPages { XCTAssertNotNil(ipad.ink(forPageID: page.id), "raw ink for \(page.index) survived") }
        XCTAssertNotNil(ipad.state.lastAppliedRemoteSignature, "the rebuild is a complete pull")
    }

    /// No sync folder was ever chosen. The local mirror is enough to
    /// rebuild from, and it copies no payloads - the ink is already here.
    func testRebuild_fromTheLocalMirror_whenNoSyncFolderExists() throws {
        let ipad = try harness.makeDevice("iPad")
        let school = try ipad.createFolder(name: "School")
        let notebook = try ipad.createNotebook(title: "Mechanics", pageCount: 3)
        notebook.folder = school
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance(); try ipad.addTextBlock(to: pages[0], content: "F = ma")
        let store = DrawingStore.inDirectory(ipad.filesDirectory)
        harness.clock.advance()
        pages[1].drawingFileRef = try store.save(InkFixtures.drawing(inkType: .pen, strokes: 2), pageID: pages[1].id)
        pages[1].markModified(at: harness.clock.now)
        try ipad.context.save()

        harness.clock.advance(); try ipad.writeMirror()
        let before = try ipad.shape()
        let mirrorFiles = ipad.mirrorDirectory.appendingPathComponent("Mystnotes/files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipad.mirrorDirectory.appendingPathComponent("Mystnotes/index.json").path))
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: mirrorFiles.path)) ?? []).isEmpty,
                      "the mirror is metadata only; payloads are not duplicated")

        try LibraryRebuild.rebuild(container: ipad.container, environment: ipad.mirrorEnvironment)

        XCTAssertEqual(try ipad.shape(), before)
        XCTAssertEqual(DrawingStore.inDirectory(ipad.filesDirectory).load(pageID: pages[1].id)?.strokes.count, 2, "ink in place, untouched")
        XCTAssertNotNil(ipad.ink(forPageID: pages[0].id))
    }

    /// A page deleted after the mirror was last written must not come back
    /// from it: the mirror shares the device's tombstones.
    func testRebuild_fromTheMirror_doesNotResurrectADeletedPage() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 3)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance(); try ipad.writeMirror()

        harness.clock.advance(); try ipad.deletePage(pages[1])
        harness.clock.advance(); try ipad.writeMirror()   // the app writes it after every change
        try LibraryRebuild.rebuild(container: ipad.container, environment: ipad.mirrorEnvironment)
        XCTAssertEqual(try ipad.pages(ofNotebook: notebook.id)?.map(\.id), [pages[0].id, pages[2].id])

        // Even a mirror written *before* the deletion can't bring it back.
        try FileManager.default.removeItem(at: ipad.mirrorDirectory)
        // (Simulate: the older mirror is what's on disk, the tombstone is in state.)
        ipad.mirrorState.lastPushSignature = ""
        ipad.mirrorState.lastAppliedRemoteSignature = nil
        harness.clock.advance(); try ipad.writeMirror()
        try LibraryRebuild.rebuild(container: ipad.container, environment: ipad.mirrorEnvironment)
        XCTAssertFalse(try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)).contains { $0.id == pages[1].id })
    }

    /// A rebuild is a repair, not a merge: it must not push anything, and
    /// an edit that never reached the folder ends up in trash, not gone.
    func testRebuild_neverPushes_andKeepsUnpushedInkInTrash() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)?.first)
        harness.clock.advance(); try ipad.sync()
        let indexBefore = try Data(contentsOf: harness.folderFile("index.json"))

        let unpushed = Data("edited after the last push".utf8)
        harness.clock.advance(); try ipad.edit(page: page, ink: unpushed)

        try LibraryRebuild.rebuild(container: ipad.container, environment: ipad.environment)

        XCTAssertEqual(try Data(contentsOf: harness.folderFile("index.json")), indexBefore, "a rebuild reads; it never writes the folder")
        XCTAssertNotEqual(ipad.ink(forPageID: page.id), unpushed, "the folder's version is what the index now describes")
        XCTAssertTrue(ipad.trashedInk().contains(unpushed), "the unpushed edit is in trash, not lost")
    }

    // MARK: Ink travels as the neutral record (M0 task 16b)

    /// A real drawing saved through DrawingStore on one device loads through
    /// DrawingStore on the other with the same strokes and the same ids.
    func testNeutralInk_roundTripsBetweenDevices_withStableIDs() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Ink", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)?.first)

        let ipadStore = DrawingStore.inDirectory(ipad.filesDirectory)
        let drawing = InkFixtures.drawing(inkType: .pen, strokes: 3)
        harness.clock.advance()
        page.drawingFileRef = try ipadStore.save(drawing, pageID: page.id)
        page.markModified(at: harness.clock.now)
        try ipad.context.save()
        XCTAssertEqual(page.drawingFileRef, "\(page.id.uuidString).strokes")
        let ids = drawing.strokes.map { ipadStore.ids.map(for: page.id).existingID(for: $0)! }

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let macStore = DrawingStore.inDirectory(mac.filesDirectory)
        let loaded = try XCTUnwrap(macStore.load(pageID: page.id), "the record did not arrive")
        assertStrokesEqual(loaded, drawing, "across devices")
        XCTAssertEqual(loaded.strokes.map { macStore.ids.map(for: page.id).existingID(for: $0)! }, ids,
                       "stroke ids are the same on both devices")
        XCTAssertTrue(harness.folderPayloadNames().allSatisfy { $0.hasSuffix(".strokes") },
                      "only the neutral record is synced, never the PKDrawing cache: \(harness.folderPayloadNames())")
    }

    // MARK: Evicted files (M0 task 14)

    /// An evicted `index.json` is a dotted placeholder. That's "wait", not
    /// "no library here": nothing may be written over an index we couldn't
    /// read, and nothing local changes.
    func testEvictedIndex_isWaiting_notAnEmptyFolder() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "Mine", pageCount: 1)
        try FileManager.default.createDirectory(at: harness.workingDirectory, withIntermediateDirectories: true)
        try Data().write(to: harness.folderFile(".index.json.icloud"))

        XCTAssertThrowsError(try ipad.sync()) { error in
            XCTAssertTrue(error is SyncRunner.Waiting, "expected Waiting, got \(error)")
        }
        XCTAssertFalse(harness.folderFileExists("index.json"), "must not write an index over one it couldn't read")
        XCTAssertFalse(harness.folderFileExists("notebooks/\(notebook.id.uuidString).json"))
        XCTAssertEqual(try ipad.pages(ofNotebook: notebook.id)?.count, 1)
    }

    /// An evicted payload defers its page the same way a partial download
    /// does, and the sync itself completes without waiting.
    func testEvictedPayload_defersThePage_withoutBlocking() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let ink = Data("evicted on the Mac".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: ink)
        harness.clock.advance(); try ipad.sync()

        // iCloud evicted the payload on the Mac's side: placeholder only.
        let name = "\(PayloadHash.sha256(of: ink)).drawing"
        let payload = harness.folderFile("files/\(name)")
        try FileManager.default.moveItem(at: payload, to: harness.folderFile("files/.\(name).icloud"))

        let started = Date()
        harness.clock.advance(); try mac.sync()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "a missing download must not be waited for")
        XCTAssertEqual(try mac.pages(ofNotebook: notebook.id)?.count, 1)
        XCTAssertNil(mac.state.lastAppliedRemoteSignature)

        // It downloads.
        try FileManager.default.moveItem(at: harness.folderFile("files/.\(name).icloud"), to: payload)
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(mac.ink(forPageID: pages[1].id), ink)
    }

    // MARK: Nothing is ever deleted (M0 task 11)

    func testDeletePage_movesInkToLocalTrash() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let ink = Data("ink on the page about to go".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: ink)

        harness.clock.advance(); try ipad.deletePage(pages[1])

        XCTAssertNil(ipad.ink(forPageID: pages[1].id), "the live file is gone")
        XCTAssertTrue(ipad.trashedInk().contains(ink), "the ink is in trash, not destroyed")
    }

    /// Deleting a page on one device moves its ink to trash on the other
    /// as well - the tombstone never destroys anything.
    func testPageTombstone_trashesInkOnTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let ink = Data("Mac will have this".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: ink)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(mac.ink(forPageID: pages[1].id), ink, "precondition")

        harness.clock.advance(); try ipad.deletePage(pages[1])
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertNil(mac.ink(forPageID: pages[1].id))
        XCTAssertTrue(mac.trashedInk().contains(ink), "the Mac's copy went to its trash")
    }

    /// A payload nothing references any more is moved to the folder's
    /// trash - but only after the grace period, so a notebook file that
    /// hasn't arrived can't lose its ink.
    func testPush_movesOrphanedPayloadsToFolderTrash_onlyAfterGracePeriod() throws {
        let ipad = try harness.makeDevice("iPad")
        ipad.orphanGracePeriod = 3600
        let notebook = try ipad.createNotebook(title: "A", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)?.first)
        let oldInk = Data("first version".utf8), newInk = Data("second version".utf8)
        harness.clock.advance(); try ipad.edit(page: page, ink: oldInk)
        harness.clock.advance(); try ipad.sync()
        let oldName = "\(PayloadHash.sha256(of: oldInk)).drawing"
        let newName = "\(PayloadHash.sha256(of: newInk)).drawing"

        // Supersede it. The old payload is now unreferenced but fresh.
        harness.clock.advance(); try ipad.edit(page: page, ink: newInk)
        harness.clock.advance(); try ipad.sync()
        XCTAssertEqual(harness.folderPayloadNames(), [oldName, newName], "a fresh orphan is kept")
        XCTAssertTrue(harness.folderTrashNames().isEmpty)

        // Age it past the grace period (file mtime is what pruning reads;
        // the harness clock is what "now" is).
        try FileManager.default.setAttributes([.modificationDate: harness.clock.now.addingTimeInterval(-7200)],
                                              ofItemAtPath: harness.folderFile("files/\(oldName)").path)
        harness.clock.advance(); try ipad.edit(page: page, ink: Data("third".utf8))
        harness.clock.advance(); try ipad.sync()

        XCTAssertFalse(harness.folderPayloadNames().contains(oldName), "the aged orphan left files/")
        XCTAssertTrue(harness.folderTrashNames().contains { $0.hasPrefix(String(oldName.prefix(20))) }, "…and is in trash, not gone")
        XCTAssertTrue(harness.folderPayloadNames().contains(newName), "a fresh orphan is still kept")
    }

    /// A push writes the notebook that changed and no other. A notebook made
    /// on this device has a settings date finer than the millisecond the
    /// index stores, and comparing the two as dates made it look changed on
    /// every push (75 of 141 files rewritten each time, Nov 9, 2026).
    func testPush_doesNotRewriteANotebookWhoseDateHasMicroseconds() throws {
        let ipad = try harness.makeDevice("iPad")
        let quiet = try ipad.createNotebook(title: "Quiet", pageCount: 1)
        let busy = try ipad.createNotebook(title: "Busy", pageCount: 1)
        // What a notebook made in the app has: a date with microseconds.
        quiet.markSettingsModified(at: Date(timeIntervalSince1970: 1_790_000_000.123456))
        busy.markSettingsModified(at: Date(timeIntervalSince1970: 1_790_000_000.654321))
        try ipad.context.save()
        let busyPage = try XCTUnwrap(try ipad.pages(ofNotebook: busy.id)?.first)
        harness.clock.advance(); try ipad.sync()

        let quietFile = harness.folderFile("notebooks/\(quiet.id.uuidString).json")
        let busyFile = harness.folderFile("notebooks/\(busy.id.uuidString).json")
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        for file in [quietFile, busyFile] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
        harness.clock.advance(); try ipad.edit(page: busyPage, ink: Data("more".utf8))
        harness.clock.advance(); try ipad.sync()

        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        XCTAssertEqual(modified(quietFile), old, "the untouched notebook's file was written again")
        XCTAssertNotEqual(modified(busyFile), old, "the edited notebook's file was written")
    }

    /// The Nov 9, 2026 loop: a page's file changed bytes with no new edit
    /// date (a legacy `.drawing` rewritten as a render cache). Its
    /// notebook's file in the folder is unchanged and still names the old
    /// bytes, so the new ones must not go up: nothing in the folder would
    /// reference them, and the orphan pass would trash them on every push.
    func testPush_doesNotUploadAPayloadNoNotebookFileNames() throws {
        let ipad = try harness.makeDevice("iPad")
        ipad.orphanGracePeriod = 3600
        let quiet = try ipad.createNotebook(title: "Quiet", pageCount: 1)
        let busy = try ipad.createNotebook(title: "Busy", pageCount: 1)
        let quietPage = try XCTUnwrap(try ipad.pages(ofNotebook: quiet.id)?.first)
        let busyPage = try XCTUnwrap(try ipad.pages(ofNotebook: busy.id)?.first)
        let original = Data("legacy bytes".utf8), rewritten = Data("the same ink, re-encoded".utf8)
        harness.clock.advance(); try ipad.edit(page: quietPage, ink: original)
        harness.clock.advance(); try ipad.edit(page: busyPage, ink: Data("one".utf8))
        harness.clock.advance(); try ipad.sync()

        // The quiet page's file is rewritten behind sync's back: new bytes,
        // an old date, and `modifiedAt` untouched.
        let local = ipad.filesDirectory.appendingPathComponent(try XCTUnwrap(quietPage.drawingFileRef))
        try rewritten.write(to: local)
        try FileManager.default.setAttributes([.modificationDate: harness.clock.now.addingTimeInterval(-7200)],
                                              ofItemAtPath: local.path)

        // Something else changes, so there is a push.
        for round in ["two", "three"] {
            harness.clock.advance(); try ipad.edit(page: busyPage, ink: Data(round.utf8))
            harness.clock.advance(); try ipad.sync()
        }

        let rewrittenName = "\(PayloadHash.sha256(of: rewritten)).drawing"
        XCTAssertFalse(harness.folderPayloadNames().contains(rewrittenName), "no notebook file names these bytes")
        XCTAssertFalse(harness.folderTrashNames().contains { $0.hasPrefix(String(rewrittenName.prefix(20))) },
                       "and so nothing was uploaded only to be trashed")
        XCTAssertTrue(harness.folderPayloadNames().contains("\(PayloadHash.sha256(of: original)).drawing"),
                      "the bytes the folder's notebook file names are still there")
    }

    /// The retention decision, end to end through a real sync run: a
    /// payload that reached the folder's trash and has sat there for the
    /// whole period is finally removed, and one that hasn't is not. This
    /// is the only removal of a payload anywhere in the app.
    func testSync_sweepsTheFolderTrashAfterTheRetentionPeriod() throws {
        let ipad = try harness.makeDevice("iPad")
        ipad.orphanGracePeriod = 3600
        ipad.trashRetentionPeriod = 30 * 24 * 3600

        let notebook = try ipad.createNotebook(title: "A", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)?.first)
        let oldInk = Data("first version".utf8)
        harness.clock.advance(); try ipad.edit(page: page, ink: oldInk)
        harness.clock.advance(); try ipad.sync()
        let oldName = "\(PayloadHash.sha256(of: oldInk)).drawing"

        // Supersede it and age it, so the orphan prune puts it in trash/.
        harness.clock.advance(); try ipad.edit(page: page, ink: Data("second".utf8))
        harness.clock.advance(); try ipad.sync()
        try FileManager.default.setAttributes([.modificationDate: harness.clock.now.addingTimeInterval(-7200)],
                                              ofItemAtPath: harness.folderFile("files/\(oldName)").path)
        harness.clock.advance(); try ipad.edit(page: page, ink: Data("third".utf8))
        harness.clock.advance(); try ipad.sync()

        let trashed = try XCTUnwrap(harness.folderTrashNames().first { $0.hasPrefix(String(oldName.prefix(20))) },
                                    "precondition: the orphan is in the folder's trash")

        // A sync a fortnight later leaves it exactly where it is.
        harness.clock.advance(seconds: 14 * 24 * 3600)
        harness.clock.advance(); try ipad.edit(page: page, ink: Data("fourth".utf8))
        harness.clock.advance(); try ipad.sync()
        XCTAssertTrue(harness.folderTrashNames().contains(trashed),
                      "two weeks in, a deleted page is still recoverable")

        // Past thirty days, it goes.
        harness.clock.advance(seconds: 17 * 24 * 3600)
        harness.clock.advance(); try ipad.edit(page: page, ink: Data("fifth".utf8))
        harness.clock.advance(); try ipad.sync()
        XCTAssertFalse(harness.folderTrashNames().contains(trashed), "past the retention period it is removed")
    }

    /// Belt and braces on the same run: whatever the sweep takes, it never
    /// takes a payload a page still references.
    func testSync_sweepNeverTouchesLivePayloads() throws {
        let ipad = try harness.makeDevice("iPad")
        ipad.trashRetentionPeriod = 1
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let ink = Data("keep me".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[0], ink: ink)
        harness.clock.advance(); try ipad.sync()

        harness.clock.advance(seconds: 3600)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: Data("other".utf8))
        harness.clock.advance(); try ipad.sync()

        XCTAssertEqual(harness.inkInFolder(forPageID: pages[0].id), ink)
        XCTAssertEqual(ipad.ink(forPageID: pages[0].id), ink)
    }

    func testPush_movesTombstonedNotebookFileToFolderTrash() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "Gone", pageCount: 1)
        harness.clock.advance(); try ipad.sync()
        let file = "notebooks/\(notebook.id.uuidString).json"
        XCTAssertTrue(harness.folderFileExists(file), "precondition")

        harness.clock.advance(); try ipad.deleteNotebook(try XCTUnwrap(try ipad.notebook(id: notebook.id)))
        harness.clock.advance(); try ipad.sync()

        XCTAssertFalse(harness.folderFileExists(file))
        XCTAssertTrue(harness.folderTrashNames().contains { $0.hasPrefix(notebook.id.uuidString) })
    }

    // MARK: Payload hashes are remembered between runs

    func testPayloadHashes_arePersisted_validatedByStat_andPrunedForMissingFiles() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 3)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance(); try ipad.sync()

        let cacheURL = ipad.filesDirectory.appendingPathComponent(SyncRunner.PayloadHashCache.fileName)
        let first = try JSONDecoder().decode([String: SyncRunner.PayloadHashCache.Entry].self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(first.count, 3, "one entry per payload after the first push")

        // A rewritten payload is rehashed; the untouched ones are not.
        let newInk = Data("rewritten".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[0], ink: newInk)
        harness.clock.advance(); try ipad.sync()
        let second = try JSONDecoder().decode([String: SyncRunner.PayloadHashCache.Entry].self, from: Data(contentsOf: cacheURL))
        let name0 = try XCTUnwrap(pages[0].drawingFileRef), name1 = try XCTUnwrap(pages[1].drawingFileRef)
        XCTAssertEqual(second[name0]?.hash, PayloadHash.sha256(of: newInk))
        XCTAssertNotEqual(second[name0], first[name0])
        XCTAssertEqual(second[name1], first[name1], "an untouched payload keeps its entry")
        XCTAssertEqual(try XCTUnwrap(harness.pageInFolder(pages[0].id)).drawingHash, PayloadHash.sha256(of: newInk),
                       "the folder sees the new hash, so the cache was not trusted blindly")

        // A payload that disappears is dropped from the cache.
        harness.clock.advance(); try ipad.deletePage(pages[2])
        harness.clock.advance(); try ipad.sync()
        let third = try JSONDecoder().decode([String: SyncRunner.PayloadHashCache.Entry].self, from: Data(contentsOf: cacheURL))
        XCTAssertNil(third[try XCTUnwrap(pages[2].drawingFileRef)])
    }

    // MARK: Content-addressed payloads (M0 task 10)

    func testPayloads_areNamedByContentHash_andIdenticalInkIsStoredOnce() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let ink = Data("same ink on both pages".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[0], ink: ink)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: ink)
        harness.clock.advance(); try ipad.sync()

        let expected = "\(PayloadHash.sha256(of: ink)).drawing"
        XCTAssertEqual(harness.folderPayloadNames(), [expected], "one file, named by its hash")
        for page in pages {
            let dto = try XCTUnwrap(harness.pageInFolder(page.id))
            XCTAssertEqual(dto.drawingHash, PayloadHash.sha256(of: ink))
            XCTAssertEqual(dto.drawingFileRef, "\(page.id.uuidString).drawing", "local name is unchanged")
        }
        XCTAssertEqual(harness.inkInFolder(forPageID: pages[0].id), ink)
    }

    /// A payload still downloading rehashes to something other than its
    /// name. That page must not be applied, the notebook must not be
    /// republished from the incomplete side, and the next pull finishes.
    /// M1: what is still on its way is counted, so the app can say "waiting
    /// for 1 page" instead of looking finished. A half-downloaded page and a
    /// notebook whose file hasn't arrived are both reported, then cleared.
    func testRun_reportsWhatIsStillDownloading_thenNothing() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let a = try ipad.createNotebook(title: "A", pageCount: 2)
        let b = try ipad.createNotebook(title: "B", pageCount: 1)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: a.id))
        let ink = Data("slow ink".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: ink)
        harness.clock.advance(); try ipad.sync()

        let payload = harness.folderFile("files/\(PayloadHash.sha256(of: ink)).drawing")
        let complete = try Data(contentsOf: payload)
        try complete.prefix(complete.count / 2).write(to: payload)
        let bFile = harness.folderFile("notebooks/\(b.id.uuidString).json")
        let parked = bFile.appendingPathExtension("notyet")
        try FileManager.default.moveItem(at: bFile, to: parked)

        harness.clock.advance()
        let waiting = try mac.sync()
        XCTAssertEqual(waiting, SyncRunner.Outstanding(notebooks: 1, pages: 1))
        XCTAssertEqual(waiting.message, "Waiting for 1 notebook and 1 page to download")

        try complete.write(to: payload)
        try FileManager.default.moveItem(at: parked, to: bFile)
        harness.clock.advance()
        XCTAssertEqual(try mac.sync(), SyncRunner.Outstanding(notebooks: 0, pages: 0))
        XCTAssertNil(SyncRunner.Outstanding(notebooks: 0, pages: 0).message)
        XCTAssertEqual(SyncRunner.Outstanding(notebooks: 0, pages: 3).message, "Waiting for 3 pages to download")
    }

    func testPull_partialPayload_defersThePage_andCompletesLater() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "A", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let ink = Data("this ink takes a while to download".utf8)
        harness.clock.advance(); try ipad.edit(page: pages[1], ink: ink)
        harness.clock.advance(); try ipad.sync()

        // Simulate iCloud mid-download: the file exists but is truncated.
        let payload = harness.folderFile("files/\(PayloadHash.sha256(of: ink)).drawing")
        let complete = try Data(contentsOf: payload)
        try complete.prefix(complete.count / 2).write(to: payload)
        let notebookFileBefore = try Data(contentsOf: harness.folderFile("notebooks/\(notebook.id.uuidString).json"))

        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.pages(ofNotebook: notebook.id)?.count, 1, "the page whose ink is incomplete is not applied yet")
        XCTAssertNil(mac.ink(forPageID: pages[1].id), "no half-downloaded ink may land locally")
        XCTAssertNil(mac.state.lastAppliedRemoteSignature, "an incomplete pull is not marked done")
        XCTAssertEqual(try Data(contentsOf: harness.folderFile("notebooks/\(notebook.id.uuidString).json")), notebookFileBefore,
                       "the incomplete side must not republish the notebook")

        try complete.write(to: payload)
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.pages(ofNotebook: notebook.id)?.count, 2)
        XCTAssertEqual(mac.ink(forPageID: pages[1].id), ink)
        XCTAssertNotNil(mac.state.lastAppliedRemoteSignature)
    }

    // MARK: Index history (M0 task 7)

    func testPush_keepsTheLastNIndexes_andTheNewestMatchesIndexJSON() throws {
        let ipad = try harness.makeDevice("iPad", indexHistoryLimit: 3)
        let notebook = try ipad.createNotebook(title: "A", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)?.first)

        for round in 1...5 {
            harness.clock.advance(); try ipad.edit(page: page, ink: Data("round \(round)".utf8))
            harness.clock.advance(); try ipad.sync()
        }

        let history = harness.historyFileNames()
        XCTAssertEqual(history.count, 3, "history should be pruned to the limit, got \(history)")
        let newest = try XCTUnwrap(history.last)
        XCTAssertEqual(try Data(contentsOf: harness.folderFile("index-history/\(newest)")),
                       try Data(contentsOf: harness.folderFile("index.json")),
                       "the newest history entry is a copy of the current index")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = SnapshotDates.decoding
        let oldest = try decoder.decode(LibraryIndex.self, from: Data(contentsOf: harness.folderFile("index-history/\(history[0])")))
        XCTAssertEqual(oldest.notebooks.first?.id, notebook.id, "older entries must still decode")
    }

    // MARK: Tombstones in the folder (M0 task 9)

    /// A deletion is recorded in `tombstones.json`, not in the index, and
    /// a device that had the notebook removes it on pull.
    func testNotebookDeletion_travelsThroughTombstonesJSON() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let keep = try ipad.createNotebook(title: "Keep", pageCount: 1)
        let gone = try ipad.createNotebook(title: "Gone", pageCount: 1)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertNotNil(try mac.notebook(id: gone.id), "precondition")

        harness.clock.advance(); try ipad.deleteNotebook(try XCTUnwrap(try ipad.notebook(id: gone.id)))
        harness.clock.advance(); try ipad.sync()

        let file = try harness.readTombstoneFile()
        XCTAssertTrue(file.tombstones.contains { $0.id == gone.id && $0.kind == .notebook })
        XCTAssertNil(try harness.readIndex().tombstones, "the index no longer carries tombstones")
        XCTAssertFalse(try harness.readIndex().notebooks.contains { $0.id == gone.id })

        harness.clock.advance(); try mac.sync()
        XCTAssertNil(try mac.notebook(id: gone.id), "the Mac should have removed the deleted notebook")
        XCTAssertNotNil(try mac.notebook(id: keep.id))
        XCTAssertTrue(mac.trashedInk().count >= 1, "the deleted notebook's ink went to the Mac's trash, not away")
    }

    /// A fresh device (reinstall) that pulls a folder with a tombstone and
    /// then pushes must re-broadcast it - the folder is the record.
    func testTombstones_surviveAReinstallAndAreReBroadcast() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "Gone", pageCount: 1)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try ipad.deleteNotebook(try XCTUnwrap(try ipad.notebook(id: notebook.id)))
        harness.clock.advance(); try ipad.sync()

        let fresh = try harness.makeDevice("Reinstalled")
        harness.clock.advance(); try fresh.sync()
        XCTAssertTrue(SyncTombstones.load(from: fresh.state).contains { $0.id == notebook.id })

        // Its own push must keep the tombstone in the folder.
        _ = try fresh.createNotebook(title: "New here", pageCount: 1)
        harness.clock.advance(); try fresh.sync()
        XCTAssertTrue(try harness.readTombstoneFile().tombstones.contains { $0.id == notebook.id })
    }

    // MARK: Page.modifiedAt (M0 task 4)

    func testMarkModified_datesPageAndLiftsNotebookButNeverLowersIt() throws {
        let ipad = try harness.makeDevice("iPad")
        let notebook = try ipad.createNotebook(title: "Physics", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        let start = harness.clock.now

        let later = harness.clock.advance()
        pages[0].markModified(at: later)
        XCTAssertEqual(pages[0].modifiedAt, later)
        XCTAssertEqual(notebook.modifiedAt, later, "an edited page lifts its notebook")
        XCTAssertEqual(pages[1].modifiedAt, start, "the other page is untouched")

        // A backdated edit (clock skew, a replayed change) must not pull
        // the notebook back below its most recent page.
        let earlier = start.addingTimeInterval(-3600)
        pages[1].markModified(at: earlier)
        XCTAssertEqual(pages[1].modifiedAt, earlier)
        XCTAssertEqual(notebook.modifiedAt, later, "notebook.modifiedAt never goes backwards")
    }

    func testPageModifiedAt_reachesTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 3).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        let editedAt = harness.clock.advance()
        try ipad.edit(page: ipadPages[1], ink: Data("edit".utf8))
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        XCTAssertEqual(macPages[1].modifiedAt, editedAt, "the page's own date must travel with it")
        XCTAssertNotEqual(macPages[0].modifiedAt, editedAt, "an unedited page keeps its date")
    }

    /// A text block's typography (font design, size, bold, italic, colour)
    /// is part of the page and has to arrive on the other device intact.
    /// The DTO carries the new fields as optionals, so a snapshot written
    /// before typography existed must still decode - and land as the
    /// model's defaults, not as a rejected notebook file.
    func testTextBlockTypography_reachesTheOtherDevice_andOldSnapshotsStillDecode() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 2).id
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))

        harness.clock.advance(); try ipad.addTextBlock(to: ipadPages[0], content: "F = ma")
        let block = try XCTUnwrap(ipadPages[0].textBlocks?.first)
        block.fontSize = 28
        block.fontDesign = TextBlockFontDesign.serif.rawValue
        block.isBold = true
        block.isItalic = true
        block.textColorHex = "#FF0000"
        block.frameWidth = 320
        block.frameHeight = 120
        ipadPages[0].markModified(at: harness.clock.advance())
        try ipad.context.save()

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        let arrived = try XCTUnwrap(macPages[0].textBlocks?.first, "the block never reached the Mac")
        XCTAssertEqual(arrived.id, block.id)
        XCTAssertEqual(arrived.content, "F = ma")
        XCTAssertEqual(arrived.fontSize, 28)
        XCTAssertEqual(arrived.fontDesign, "serif")
        XCTAssertTrue(arrived.isBold)
        XCTAssertTrue(arrived.isItalic)
        XCTAssertEqual(arrived.textColorHex, "#FF0000")
        XCTAssertEqual(arrived.frameWidth, 320)
        XCTAssertEqual(arrived.frameHeight, 120)

        // A pre-typography snapshot: the block entry has no font fields.
        let legacy = """
        {"id": "\(UUID().uuidString)", "content": "old", "frameX": 1, "frameY": 2,
         "frameWidth": 200, "frameHeight": 44, "textColorHex": "#000000"}
        """
        let decoded = try JSONDecoder().decode(TextBlockDTO.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.fontSize)
        XCTAssertNil(decoded.fontDesign)
        XCTAssertNil(decoded.isBold)
        XCTAssertNil(decoded.isItalic)
        let fresh = TypedTextBlock()
        XCTAssertEqual(fresh.fontSize, 17)
        XCTAssertEqual(TextBlockFontDesign.from(fresh.fontDesign), .default)
        XCTAssertEqual(TextBlockFontDesign.from("comic-sans"), .default, "unknown designs render as the system font")
    }

    /// Stickers resize and rotate now (M1, Sept 25, 2026): the new size and
    /// turn reach the other device, and a sticker from before rotation
    /// existed decodes as unturned.
    func testStickerSizeAndRotation_reachTheOtherDevice_andOldSnapshotsStillDecode() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Chem", pageCount: 1).id
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID)?.first)

        let sticker = Sticker(assetRef: "flame.fill", page: page)
        (sticker.frameX, sticker.frameY, sticker.frameWidth, sticker.frameHeight) = (50, 60, 120, 120)
        sticker.rotationDegrees = 45
        ipad.context.insert(sticker)
        page.stickers?.append(sticker)
        page.markModified(at: harness.clock.advance())
        try ipad.context.save()

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try mac.pages(ofNotebook: notebookID)?.first?.stickers?.first, "no sticker on the Mac")
        XCTAssertEqual(arrived.id, sticker.id)
        XCTAssertEqual(arrived.frameWidth, 120)
        XCTAssertEqual(arrived.rotationDegrees, 45)

        let legacy = """
        {"id": "\(UUID().uuidString)", "assetRef": "star.fill", "frameX": 1, "frameY": 2, "frameWidth": 60, "frameHeight": 60}
        """
        XCTAssertNil(try JSONDecoder().decode(StickerDTO.self, from: Data(legacy.utf8)).rotationDegrees)
    }

    /// Favourites, bookmarks and page titles (M1, Sept 25, 2026) reach the
    /// other device, and a snapshot from before them decodes with none.
    func testFavouritesBookmarksAndPageTitles_reachTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Calculus", pageCount: 3)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))

        notebook.isFavorite = true
        notebook.settingsModifiedAt = harness.clock.advance()
        pages[1].isBookmarked = true
        pages[1].title = "Lecture 3: limits"
        pages[1].markModified(at: harness.clock.advance())
        try ipad.context.save()

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let macNotebook = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Notebook>()).first { $0.id == notebook.id })
        XCTAssertEqual(macNotebook.isFavorite, true)
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebook.id))
        XCTAssertEqual(macPages[1].isBookmarked, true)
        XCTAssertEqual(macPages[1].title, "Lecture 3: limits")
        XCTAssertNotEqual(macPages[0].isBookmarked, true)

        // And back: un-favourite on the Mac.
        macNotebook.isFavorite = false
        macNotebook.settingsModifiedAt = harness.clock.advance()
        try mac.context.save()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        let pulled = try XCTUnwrap(try ipad.context.fetch(FetchDescriptor<Notebook>()).first { $0.id == notebook.id })
        XCTAssertEqual(pulled.isFavorite, false)

        let legacyPage = """
        {"id": "\(UUID().uuidString)", "index": 0, "type": "paged", "template": "blank",
         "textBlocks": [], "stickers": [], "importedDocuments": []}
        """
        let page = try JSONDecoder().decode(PageDTO.self, from: Data(legacyPage.utf8))
        XCTAssertNil(page.isBookmarked)
        XCTAssertNil(page.title)
    }

    /// A notebook locked on one device is locked on the other.
    func testNotebookLock_reachesTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Diary", pageCount: 1)
        notebook.isLocked = true
        notebook.settingsModifiedAt = harness.clock.advance()
        try ipad.context.save()

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let arrived = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Notebook>()).first { $0.id == notebook.id })
        XCTAssertEqual(arrived.isLocked, true)
    }

    // MARK: PROJECT_PLAN §1.2 - the blocker

    /// Offline, the iPad writes on page 3 and the Mac writes on page 7 of the
    /// same notebook. After syncing, both edits must exist on both devices.
    ///
    /// Order follows §1.2: the Mac's `modifiedAt` is the newer one and it
    /// reaches the iPad, so the Mac pushes first. A final round on each side
    /// gives the engine every chance to converge before we look.
    func testEditsToDifferentPagesOnTwoDevicesBothSurvive() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")

        // Common starting point: one notebook, 8 pages, on both devices.
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 8).id
        harness.clock.advance()
        try ipad.sync()
        harness.clock.advance()
        try mac.sync()

        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        XCTAssertEqual(ipadPages.map(\.id), macPages.map(\.id), "precondition: both devices hold the same pages")
        let page3ID = ipadPages[2].id
        let page7ID = ipadPages[6].id

        // Offline edits, iPad first, Mac slightly later.
        let ipadInk = Data("iPad wrote on page 3".utf8)
        let macInk = Data("Mac wrote on page 7".utf8)
        harness.clock.advance()
        try ipad.edit(page: ipadPages[2], ink: ipadInk)
        harness.clock.advance()
        try mac.edit(page: macPages[6], ink: macInk)

        // Back online. Mac syncs first, then iPad, then one more round each.
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()

        // Both devices still have all 8 pages...
        let ipadAfter = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID), "iPad lost the notebook")
        let macAfter = try XCTUnwrap(try mac.pages(ofNotebook: notebookID), "Mac lost the notebook")
        XCTAssertEqual(ipadAfter.count, 8, "iPad lost pages")
        XCTAssertEqual(macAfter.count, 8, "Mac lost pages")
        XCTAssertTrue(ipadAfter.contains { $0.id == page3ID }, "iPad's page 3 vanished from the model")
        XCTAssertTrue(macAfter.contains { $0.id == page7ID }, "Mac's page 7 vanished from the model")

        // ...and both edits survived, everywhere.
        XCTAssertEqual(ipad.ink(forPageID: page3ID), ipadInk, "iPad lost its own page-3 edit")
        XCTAssertEqual(ipad.ink(forPageID: page7ID), macInk, "iPad never received the Mac's page-7 edit")
        XCTAssertEqual(mac.ink(forPageID: page7ID), macInk, "Mac lost its own page-7 edit")
        XCTAssertEqual(mac.ink(forPageID: page3ID), ipadInk, "Mac never received the iPad's page-3 edit")
        XCTAssertEqual(harness.inkInFolder(forPageID: page3ID), ipadInk, "sync folder holds a stale page 3")
        XCTAssertEqual(harness.inkInFolder(forPageID: page7ID), macInk, "sync folder holds a stale page 7")
    }

    /// Same scenario, other order: the iPad reaches the folder first. This
    /// passed even under whole-notebook merge, because payload files travel
    /// separately from metadata; it's pinned so both orders stay green.
    func testEditsToDifferentPages_iPadSyncsFirst_bothSurvive() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 8).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        let page3ID = ipadPages[2].id, page7ID = ipadPages[6].id
        let ipadInk = Data("iPad wrote on page 3".utf8), macInk = Data("Mac wrote on page 7".utf8)

        harness.clock.advance(); try ipad.edit(page: ipadPages[2], ink: ipadInk)
        harness.clock.advance(); try mac.edit(page: macPages[6], ink: macInk)

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        for device in [ipad, mac] {
            XCTAssertEqual(try device.pages(ofNotebook: notebookID)?.count, 8, "\(device.name) lost pages")
            XCTAssertEqual(device.ink(forPageID: page3ID), ipadInk, "\(device.name): page 3 wrong")
            XCTAssertEqual(device.ink(forPageID: page7ID), macInk, "\(device.name): page 7 wrong")
        }
    }

    /// Invariant 2, directly: a pull that changes one page must not replace
    /// the others. The untouched page's SwiftData identity survives.
    func testPull_updatesPagesInPlace_neverRebuildsTheTree() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 4).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let macBefore = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        let identitiesBefore = macBefore.map(\.persistentModelID)

        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        harness.clock.advance(); try ipad.edit(page: ipadPages[1], ink: Data("new".utf8))
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let macAfter = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        XCTAssertEqual(macAfter.map(\.persistentModelID), identitiesBefore,
                       "page objects were deleted and recreated - the tree was rebuilt")
    }

    // MARK: Same page, both devices - keep both versions

    /// Both devices write on page 3 offline; the Mac is later. Both must
    /// end up showing the Mac's ink, and the iPad's ink must still exist
    /// in the iPad's trash - the losing side is recoverable, never gone.
    func testSamePageEditedOnBothDevices_newerShows_olderIsKeptInTrash() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 4).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        let page3ID = ipadPages[2].id
        let ipadInk = Data("iPad's version of page 3".utf8)
        let macInk = Data("Mac's later version of page 3".utf8)

        harness.clock.advance(); try ipad.edit(page: ipadPages[2], ink: ipadInk)
        harness.clock.advance(); try mac.edit(page: macPages[2], ink: macInk)

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertEqual(ipad.ink(forPageID: page3ID), macInk, "iPad should show the newer (Mac) ink")
        XCTAssertEqual(mac.ink(forPageID: page3ID), macInk, "Mac should keep its own newer ink")
        XCTAssertEqual(harness.inkInFolder(forPageID: page3ID), macInk)
        XCTAssertTrue(ipad.trashedInk().contains(ipadInk), "the iPad's losing ink must be in its trash, not destroyed")
        XCTAssertEqual(try ipad.pages(ofNotebook: notebookID)?.count, 4)
    }

    // MARK: Deletion

    /// A page deleted on one device disappears on the other and does not
    /// come back on later rounds.
    func testPageDeletedOnOneDevice_isRemovedOnTheOther_andStaysRemoved() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 4).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        let deletedID = ipadPages[1].id

        harness.clock.advance(); try ipad.deletePage(ipadPages[1])
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        for device in [ipad, mac] {
            let pages = try XCTUnwrap(try device.pages(ofNotebook: notebookID))
            XCTAssertEqual(pages.count, 3, "\(device.name) has the wrong page count")
            XCTAssertFalse(pages.contains { $0.id == deletedID }, "\(device.name): the deleted page came back")
            XCTAssertEqual(pages.map(\.index), [0, 1, 2], "\(device.name): indices not contiguous")
        }
    }

    /// The other device edited the page *after* it was deleted. The edit is
    /// newer than the deletion, so the page - and its ink - survive on both.
    func testPageEditedAfterRemoteDeletion_survivesEverywhere() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Physics", pageCount: 4).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        let ipadPages = try XCTUnwrap(try ipad.pages(ofNotebook: notebookID))
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebookID))
        let pageID = ipadPages[1].id
        let macInk = Data("Mac kept writing on page 2".utf8)

        harness.clock.advance(); try ipad.deletePage(ipadPages[1])
        harness.clock.advance(); try mac.edit(page: macPages[1], ink: macInk)

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        for device in [ipad, mac] {
            let pages = try XCTUnwrap(try device.pages(ofNotebook: notebookID))
            XCTAssertTrue(pages.contains { $0.id == pageID }, "\(device.name): a page edited after deletion was lost")
            XCTAssertEqual(device.ink(forPageID: pageID), macInk, "\(device.name): the post-deletion ink was lost")
        }
    }

    // MARK: M2 - links as graph edges

    /// The council's M2 model (BACKLOG, Oct 10, 2026): `Link` grows optional
    /// kind, destination kind and id, and stroke ids. They travel with the
    /// source page like the rest of the link.
    func testLink_kindAndRegion_reachTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Graph", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance()
        let link = try ipad.addLink(from: pages[0], to: pages[1])
        link.kind = "explicit"
        link.destinationKind = "region"
        link.destinationID = pages[1].id.uuidString
        link.strokeIDs = ["A1", "B2"]
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Link>()).first { $0.id == link.id })
        XCTAssertEqual(arrived.destinationPageID, pages[1].id)
        XCTAssertEqual(arrived.kind, "explicit")
        XCTAssertEqual(arrived.destinationKind, "region")
        XCTAssertEqual(arrived.destinationID, pages[1].id.uuidString)
        XCTAssertEqual(arrived.strokeIDs, ["A1", "B2"])
    }

    /// A link written before M2 has none of the new keys and still decodes,
    /// as a plain page link.
    func testLinkDTO_fromBeforeM2_decodesAsAPageLink() throws {
        let json = """
        {"id":"\(UUID().uuidString)","sourcePageID":"\(UUID().uuidString)","destinationPageID":"\(UUID().uuidString)",
         "anchorX":1,"anchorY":2,"anchorWidth":44,"anchorHeight":44}
        """
        let dto = try JSONDecoder().decode(LinkDTO.self, from: Data(json.utf8))
        XCTAssertNil(dto.kind)
        XCTAssertNil(dto.destinationKind)
        XCTAssertNil(dto.destinationID)
        XCTAssertNil(dto.strokeIDs)
    }

    /// Format 3 carries the M2 link fields, 4 the smart folder search, 5 link
    /// titles and the notebook role. A build that predates a field would drop it on its next
    /// write, so it must refuse the folder.
    func testFormatVersion_isFive() {
        XCTAssertEqual(librarySnapshotFormatVersion, 5)
    }

    /// Format 5: a node's title travels with its source page.
    func testLinkTitle_reachesTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Nodes", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)).first!
        harness.clock.advance()
        let node = Links.makeNode(on: page, strokeIDs: ["S1"], title: "Chain rule",
                                  anchor: CGRect(x: 1, y: 2, width: 30, height: 40), in: ipad.context, now: harness.clock.now)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Link>()).first { $0.id == node.id })
        XCTAssertEqual(arrived.title, "Chain rule")
        XCTAssertEqual(arrived.kind, "node")
        XCTAssertEqual(arrived.strokeIDs, ["S1"])
    }

    // MARK: Transclusion (M2 task 9)

    private func transclusions(on device: SyncTestDevice) throws -> [Link] {
        try device.context.fetch(FetchDescriptor<Link>()).filter { Links.isTransclusion($0) }
    }

    /// The node is on the other device before the transclusion that shows it.
    func testTransclusion_syncs_whenItsNodeWasPushedFirst() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Transclude", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)).sorted { $0.index < $1.index }
        let owner = pages[0], host = pages[1]
        harness.clock.advance()
        let node = Links.makeNode(on: owner, strokeIDs: ["S1"], title: "Chain rule",
                                  anchor: CGRect(x: 1, y: 2, width: 30, height: 40), in: ipad.context, now: harness.clock.now)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        harness.clock.advance()
        let made = Links.addTransclusion(of: node, onto: host, frame: CGRect(x: 50, y: 60, width: 200, height: 100),
                                         in: ipad.context, now: harness.clock.now)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try transclusions(on: mac).first { $0.id == made.id })
        XCTAssertEqual(arrived.sourcePageID, host.id)
        XCTAssertEqual(arrived.destinationPageID, owner.id)
        XCTAssertEqual(arrived.destinationKind, "region")
        XCTAssertEqual(arrived.destinationID, node.id.uuidString)
        XCTAssertEqual(arrived.anchorWidth, 200)
        XCTAssertNil(arrived.strokeIDs, "the node owns the stroke list")
        let macLinks = try mac.context.fetch(FetchDescriptor<Link>())
        XCTAssertEqual(Links.node(for: arrived, in: macLinks)?.id, node.id, "resolves")
    }

    /// The transclusion is pushed while its node is not (the owner page was not
    /// touched), then the node follows: it resolves once both are there.
    func testTransclusion_syncs_beforeItsNode_andResolvesWhenTheNodeArrives() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Transclude", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)).sorted { $0.index < $1.index }
        let owner = pages[0], host = pages[1]
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        // A node inserted without marking its page: it does not travel yet.
        harness.clock.advance()
        let node = Link(sourcePageID: owner.id, destinationPageID: owner.id)
        node.kind = "node"
        node.destinationKind = "region"
        node.strokeIDs = ["S1"]
        node.title = "Late node"
        ipad.context.insert(node)
        let made = Links.addTransclusion(of: node, onto: host, frame: CGRect(x: 10, y: 10, width: 100, height: 80),
                                         in: ipad.context, now: harness.clock.now)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertNotNil(try transclusions(on: mac).first { $0.id == made.id }, "the transclusion arrived")

        harness.clock.advance()
        owner.markModified(at: harness.clock.now)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try transclusions(on: mac).first { $0.id == made.id })
        let macLinks = try mac.context.fetch(FetchDescriptor<Link>())
        XCTAssertEqual(Links.node(for: arrived, in: macLinks)?.title, "Late node")
    }

    /// Deleting the owner page removes the transclusion that shows its ink,
    /// on the other device too (`Links.removeAll(touching:)` covers a link's
    /// destination page, and marks the host so it ships).
    func testTransclusion_isRemovedOnTheOtherDevice_whenItsOwnerPageIsDeleted() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Transclude", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)).sorted { $0.index < $1.index }
        let owner = pages[0], host = pages[1]
        harness.clock.advance()
        let node = Links.makeNode(on: owner, strokeIDs: ["S1"], title: "Gone soon",
                                  anchor: CGRect(x: 0, y: 0, width: 30, height: 30), in: ipad.context, now: harness.clock.now)
        Links.addTransclusion(of: node, onto: host, frame: CGRect(x: 0, y: 0, width: 90, height: 90),
                              in: ipad.context, now: harness.clock.now)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try transclusions(on: mac).count, 1)

        harness.clock.advance()
        Links.removeAll(touching: [owner.id], in: ipad.context, now: harness.clock.now)
        try ipad.deletePage(owner)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertEqual(try transclusions(on: mac).count, 0, "the transclusion is gone with its owner")
        XCTAssertEqual(try transclusions(on: ipad).count, 0)
    }

    /// A format-4 link has no title key and still decodes.
    func testLinkDTO_fromFormat4_decodesWithNilTitle() throws {
        let json = """
        {"id":"\(UUID().uuidString)","sourcePageID":"\(UUID().uuidString)","destinationPageID":"\(UUID().uuidString)",
         "anchorX":1,"anchorY":2,"anchorWidth":44,"anchorHeight":44,"kind":"mention","destinationID":"k"}
        """
        let dto = try JSONDecoder().decode(LinkDTO.self, from: Data(json.utf8))
        XCTAssertNil(dto.title)
        XCTAssertEqual(dto.kind, "mention")
    }

    /// `Notebook.role` is a notebook setting: it rides the settings clock.
    func testNotebookRole_reachesTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Templates", pageCount: 1)
        harness.clock.advance()
        notebook.role = "templates"
        notebook.markSettingsModified(at: harness.clock.now)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Notebook>()).first { $0.id == notebook.id })
        XCTAssertEqual(arrived.role, "templates")
    }

    /// `Notebook.manualOrder` (the library's Custom sort) is a notebook setting: it rides
    /// the settings clock, and moving a cover is not an edit, so `modifiedAt` stays put.
    func testNotebookManualOrder_reachesTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Ordered", pageCount: 1)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        harness.clock.advance()
        let editedBefore = notebook.modifiedAt
        notebook.manualOrder = 2.5
        notebook.markSettingsModified(at: harness.clock.now, liftModifiedAt: false)
        try ipad.context.save()
        XCTAssertEqual(notebook.modifiedAt, editedBefore, "a position is not an edit")
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try mac.notebook(id: notebook.id))
        XCTAssertEqual(arrived.manualOrder, 2.5)
        XCTAssertEqual(arrived.modifiedAt, editedBefore, "the position must not lift the edit date over there either")
    }

    /// A notebook that first arrives already carries its position.
    func testNotebookManualOrder_arrivesWithANewNotebook() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Fresh", pageCount: 1)
        harness.clock.advance()
        notebook.manualOrder = -1
        notebook.markSettingsModified(at: harness.clock.now, liftModifiedAt: false)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertEqual(try mac.notebook(id: notebook.id)?.manualOrder, -1)
    }

    /// Two devices reorder the same notebook while apart: the later settings write wins on both.
    func testNotebookManualOrder_newerSettingsWins() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebookID = try ipad.createNotebook(title: "Contested", pageCount: 1).id
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        harness.clock.advance()
        let macNotebook = try XCTUnwrap(try mac.notebook(id: notebookID))
        macNotebook.manualOrder = 5
        macNotebook.markSettingsModified(at: harness.clock.now, liftModifiedAt: false)
        try mac.context.save()

        harness.clock.advance()
        let ipadNotebook = try XCTUnwrap(try ipad.notebook(id: notebookID))
        ipadNotebook.manualOrder = 9
        ipadNotebook.markSettingsModified(at: harness.clock.now, liftModifiedAt: false)
        try ipad.context.save()

        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()

        for device in [ipad, mac] {
            XCTAssertEqual(try device.notebook(id: notebookID)?.manualOrder, 9, "\(device.name) did not take the newer position")
        }
    }

    /// A format-5 index entry written before `manualOrder` existed still decodes, with no position.
    func testNotebookDTO_withoutManualOrder_decodesAsNil() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"Old","coverStyle":"default",
         "createdAt":"2026-01-01T00:00:00.000Z","modifiedAt":"2026-01-01T00:00:00.000Z",
         "pages":[],"links":[]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = SnapshotDates.decoding
        let dto = try decoder.decode(NotebookDTO.self, from: Data(json.utf8))
        XCTAssertNil(dto.manualOrder)
    }

    /// M2 link integrity: deleting a page deletes the links that point at
    /// it, and those links live on *other* pages. Those pages must count as
    /// changed, or the other device keeps a link to a page that is gone.
    func testDeletingAPage_removesLinksToIt_onTheOtherDeviceToo() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Links", pageCount: 3)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance()
        let link = try ipad.addLink(from: pages[0], to: pages[2])
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertTrue(try mac.context.fetch(FetchDescriptor<Link>()).contains { $0.id == link.id })

        harness.clock.advance()
        PageDeletion.delete(pages[2], from: notebook, in: ipad.context,
                            drawingStore: DrawingStore.inDirectory(ipad.filesDirectory),
                            tombstones: ipad.state, now: harness.clock.now)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertFalse(try mac.context.fetch(FetchDescriptor<Link>()).contains { $0.id == link.id },
                       "the Mac still links to a deleted page")
    }

    /// M2 tags: a page's tags travel with the page.
    func testPageTags_reachTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Tagged", pageCount: 1)
        let page = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id)?.first)
        harness.clock.advance()
        page.setTags(["Exam", " derivatives ", "exam"], at: harness.clock.now)
        try ipad.context.save()
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertEqual(try mac.pages(ofNotebook: notebook.id)?.first?.tags, ["derivatives", "Exam"])
    }

    /// M2 Page Map positions are a notebook setting: they sync, and moving a
    /// card never competes with ink - the page edited on the other device
    /// keeps its ink.
    func testPageMapPositions_sync_withoutTouchingPages() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Map", pageCount: 2)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        harness.clock.advance()
        let modifiedBefore = pages[0].modifiedAt
        notebook.setGraphPosition(CGPoint(x: 0.25, y: 0.75), forPageID: pages[0].id, at: harness.clock.now)
        try ipad.context.save()
        XCTAssertEqual(pages[0].modifiedAt, modifiedBefore, "a card move is not a page edit")
        let macPages = try XCTUnwrap(try mac.pages(ofNotebook: notebook.id))
        let ink = Data("Mac ink".utf8)
        harness.clock.advance(); try mac.edit(page: macPages[0], ink: ink)

        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        harness.clock.advance(); try ipad.sync()

        let macNotebook = try XCTUnwrap(try mac.notebook(id: notebook.id))
        XCTAssertEqual(macNotebook.graphPositions[pages[0].id], CGPoint(x: 0.25, y: 0.75))
        XCTAssertEqual(ipad.ink(forPageID: pages[0].id), ink, "the Mac's ink reached the iPad")
    }

    /// M2 task 1. Links in other notebooks that point INTO a deleted notebook
    /// live on pages that did not change, so they must be marked modified
    /// (via `Links.removeAll`, which the harness's `deleteNotebook` mirrors
    /// from `LibraryView`), or the other device keeps the dangling link.
    func testDeletingANotebook_removesIncomingLinksFromOtherNotebooks_onTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let keep = try ipad.createNotebook(title: "Keep", pageCount: 1)
        let doomed = try ipad.createNotebook(title: "Doomed", pageCount: 1)
        let keepPage = try XCTUnwrap(try ipad.pages(ofNotebook: keep.id)?.first)
        let doomedPage = try XCTUnwrap(try ipad.pages(ofNotebook: doomed.id)?.first)
        harness.clock.advance()
        let link = try ipad.addLink(from: keepPage, to: doomedPage)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()
        XCTAssertTrue(try mac.context.fetch(FetchDescriptor<Link>()).contains { $0.id == link.id })

        harness.clock.advance()
        try ipad.deleteNotebook(doomed)
        XCTAssertFalse(try ipad.context.fetch(FetchDescriptor<Link>()).contains { $0.id == link.id },
                       "the deleting device still holds the incoming link")
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        XCTAssertNotNil(try mac.notebook(id: keep.id), "the surviving notebook stays")
        XCTAssertFalse(try mac.context.fetch(FetchDescriptor<Link>()).contains { $0.id == link.id },
                       "the Mac still links into a deleted notebook")
    }

    /// M2 task 1. The picker's callback used to set `destinationPageID` and
    /// save without touching the source page, so after a push the new
    /// destination never synced. `Links.setDestination` marks the source.
    func testLinkDestinationPickedAfterAPush_reachesTheOtherDevice() throws {
        let ipad = try harness.makeDevice("iPad")
        let mac = try harness.makeDevice("Mac")
        let notebook = try ipad.createNotebook(title: "Picker", pageCount: 3)
        let pages = try XCTUnwrap(try ipad.pages(ofNotebook: notebook.id))
        harness.clock.advance()
        // The unfinished link, as "Link This To..." creates it: self-link.
        let link = try ipad.addLink(from: pages[0], to: pages[0])
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        harness.clock.advance()
        Links.setDestination(link, toPage: pages[2].id, in: ipad.context, now: harness.clock.now)
        harness.clock.advance(); try ipad.sync()
        harness.clock.advance(); try mac.sync()

        let arrived = try XCTUnwrap(try mac.context.fetch(FetchDescriptor<Link>()).first { $0.id == link.id })
        XCTAssertEqual(arrived.destinationPageID, pages[2].id, "the picked destination never reached the Mac")
    }
}
