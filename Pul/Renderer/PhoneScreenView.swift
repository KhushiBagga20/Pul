//
//  PhoneScreenView.swift
//  Pul
//
//  M3 — SwiftUI wrapper for the AVSampleBufferDisplayLayer.
//
//  NSViewRepresentable that hosts a VideoRenderer's display layer
//  inside a SwiftUI layout. The layer maintains aspect ratio via
//  .resizeAspect and automatically tracks the view's bounds.
//

import SwiftUI
import AVFoundation

// MARK: - SwiftUI Wrapper

/// Displays the phone's mirrored screen using the VideoRenderer's
/// AVSampleBufferDisplayLayer.
struct PhoneScreenView: NSViewRepresentable {
    let renderer: VideoRenderer

    func makeNSView(context: Context) -> VideoHostView {
        VideoHostView(displayLayer: renderer.displayLayer)
    }

    func updateNSView(_ nsView: VideoHostView, context: Context) {
        // The layer frame is updated in VideoHostView.layout().
        // Nothing to do here.
    }
}

// MARK: - NSView Host

/// NSView that hosts an AVSampleBufferDisplayLayer as a sublayer
/// and keeps its frame in sync with the view's bounds.
final class VideoHostView: NSView {
    private let displayLayer: AVSampleBufferDisplayLayer

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Not implemented")
    }

    override func layout() {
        super.layout()
        // Resize the display layer to fill the view without animation.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }
}
