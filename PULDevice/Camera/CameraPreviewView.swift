//
//  CameraPreviewView.swift
//  PULDevice
//
//  Hosts the AVSampleBufferDisplayLayer that shows the phone's camera.
//
//  An NSViewRepresentable rather than anything SwiftUI-native because the
//  layer is handed to us already built by CameraReceiver — it is created
//  when the SPS/PPS arrive and replaced whenever the format changes, so the
//  view has to be able to swap layers rather than own one for its lifetime.
//

import SwiftUI
import AVFoundation

struct CameraPreviewView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> CameraHostView {
        let view = CameraHostView()
        view.setDisplayLayer(layer)
        return view
    }

    func updateNSView(_ nsView: CameraHostView, context: Context) {
        nsView.setDisplayLayer(layer)
    }
}

final class CameraHostView: NSView {

    private var displayLayer: AVSampleBufferDisplayLayer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setDisplayLayer(_ newLayer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== newLayer else { return }
        displayLayer?.removeFromSuperlayer()
        newLayer.frame = bounds
        layer?.addSublayer(newLayer)
        displayLayer = newLayer
    }

    override func layout() {
        super.layout()
        // The sublayer is positioned manually, so its frame must track ours
        // on every resize. CATransaction disables the implicit animation
        // that would otherwise make the video lag the window edge.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer?.frame = bounds
        CATransaction.commit()
    }
}
