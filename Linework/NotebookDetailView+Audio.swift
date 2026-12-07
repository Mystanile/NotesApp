import SwiftUI
import SwiftData
#if targetEnvironment(macCatalyst) || canImport(UIKit)
import PencilKit
import UIKit
#endif

/// Page audio (recording, playback, the ink-timeline veil) and Replay Page.
/// The state lives in `NotebookDetailView` (`audio`, `showAudioBar`,
/// `replaySource`); this is only the glue.
extension NotebookDetailView {
    #if targetEnvironment(macCatalyst) || canImport(UIKit)

    /// The bar, floating above the bottom edge. Shown on request or while
    /// recording (a recording must always be stoppable).
    @ViewBuilder
    var audioBarOverlay: some View {
        if (showAudioBar || audio.isRecording), let page = currentPage {
            AudioPlayerBar(audio: audio, page: page)
                .frame(maxWidth: 560)
                .padding(.horizontal, Space.l)
                .padding(.bottom, Space.s)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// The audio bar stacked over the Zoom Window panel, so neither covers the other.
    var bottomOverlays: some View {
        VStack(spacing: Space.s) {
            audioBarOverlay
            zoomWindowPanel
        }
    }

    /// A page turn stops playback of another page's recording. A recording
    /// in progress carries on (the controller keeps its own page).
    func audioPageChanged(to newID: UUID?) {
        guard !audio.isRecording, let loaded = audio.playingRecording,
              loaded.page?.id != newID else { return }
        audio.stopPlayback()
    }

    func openReplay(for page: Page) {
        let size = page.type == "whiteboard"
            ? CGSize(width: WhiteboardCanvasView.boardSize, height: WhiteboardCanvasView.boardSize)
            : PageGeometry.contentSize(for: page)
        replaySource = ReplaySource.make(drawing: canvasView.drawing, pageSize: size,
                                         isWhiteboard: page.type == "whiteboard")
    }

    #endif
}
