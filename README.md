# Linework

A handwriting-first notebook app for iPad and Mac, written in Swift.

I built it because GoodNotes is very good and also closed. My notes lived in a format I couldn't read without the app, on a sync system I didn't control. Linework keeps them in a folder I choose.

> The Xcode project, the scheme and most file names still say **MystNotes**, which was the app's first name.

## What it does

**Writing**
- Five kinds of ink, a highlighter, two erasers, a lasso and a fill tool, all from its own toolbar on top of Apple's PencilKit
- Rough shapes snap into clean ones when you hold the pencil still
- Pages with blank, lined, grid or dotted paper, and large whiteboard pages

**Organizing**
- Nested folders, notebooks with covers, and a page strip
- PDF and image import. You can write on top, and an imported PDF stays sharp when you zoom
- Search across typed text, PDF text and your own handwriting. The handwriting is read on the device

**Keeping it safe**
- Sync between devices through any folder you pick, for example one in iCloud Drive
- Export of pages and notebooks
- Works fully offline and without an account

## The hard part: sync that never loses a page

The first version of sync compared whole notebooks and kept the newer one. That sounds fine until you write on page 3 on the iPad and page 7 on the Mac while both are offline. The Mac's notebook is newer, so the iPad's page 3 disappears without a warning.

Now it works like this:

- **Pages are merged one by one.** Edits to different pages both survive.
- **If both devices changed the same page, the newer one is shown** and the other version goes to a trash folder for 30 days. Ink is never thrown away directly.
- **The folder is the truth.** The SwiftData database is only an index, and it can be rebuilt from the folder.
- **Drawings are named by their content,** so a half-synced file is noticed and never replaces a good one.

The tests simulate two devices with two separate libraries and one shared folder. They run the page 3 and page 7 case in both orders.

## Other decisions

- **Ink is stored in its own simple stroke format.** Apple's `PKDrawing` is only a cache that can be made again, so the notes don't depend on it.
- **Slow work stays off the main thread,** so the pen doesn't lag: saving ink, text recognition, thumbnails and sync. Text recognition skips pages whose ink has not changed.
- **No CloudKit.** It needs a paid developer account, and a plain folder can be opened without the app.

[Docs/PROJECT_PLAN.md](Docs/PROJECT_PLAN.md) has the full reasoning.

## Run it

You need a Mac with Xcode and the iOS 26.5 SDK or newer.

1. Open `MystNotes.xcodeproj`.
2. Pick an iPad, an iPad simulator or "My Mac (Mac Catalyst)".
3. Press Run.

An Apple Pencil is best, but a finger, mouse or trackpad works too.

To run the tests, press Command U with an iPad simulator selected.

## Where things are

| Path | What is in it |
|---|---|
| `MystNotes/SyncEngine.swift`, `SyncModels.swift` | Sync and the folder format |
| `MystNotes/StrokeCodec.swift`, `DrawingStore.swift` | The ink format, and all reading and writing of ink |
| `MystNotes/PencilCanvasView.swift`, `CanvasGestures.swift` | The canvas |
| `MystNotes/ShapeRecognizer.swift` | Shape clean-up |
| `MystNotes/HandwritingRecognizer.swift`, `SearchIndex.swift` | Search |
| `MystNotesTests/` | Tests |
| `Docs/` | Plan, file format, measurements and backlog |

## Not done yet

- Handwriting search is English only.
- Stickers and page links don't show in exports.
- There is no sharing or live collaboration.

## Built with

Swift, SwiftUI, PencilKit, SwiftData, Vision and PDFKit. No third-party packages.
