import AcePlayer
import AppKit
import SwiftUI

struct MPVVideoRepresentable: NSViewRepresentable {
    let hostView: MPVVideoHostView

    func makeNSView(context: Context) -> MPVVideoHostView {
        hostView.autoresizingMask = [.width, .height]
        return hostView
    }

    func updateNSView(_ nsView: MPVVideoHostView, context: Context) {
        // Host view is managed directly by MPVPlayerController
    }
}
