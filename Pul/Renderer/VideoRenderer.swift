//
//  VideoRenderer.swift
//  Pul
//
//  M3 — Native rendering of decoded CVPixelBuffers.
//
//  Wraps AVSampleBufferDisplayLayer with a CMTimebase for presentation
//  timing. Accepts CVPixelBuffers from the H264Decoder callback,
//  wraps them in CMSampleBuffers, and enqueues them for display.
//
//  Thread-safe for enqueue() — called from the VideoToolbox callback thread.
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

final class VideoRenderer {

    // MARK: - Display Layer

    /// The layer that renders decoded video frames.
    /// Add this as a sublayer (or backing layer) of an NSView.
    let displayLayer: AVSampleBufferDisplayLayer

    // MARK: - Private

    private var timebase: CMTimebase?

    // MARK: - Init

    init() {
        displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor.black

        // AVSampleBufferDisplayLayer requires a controlTimebase to
        // know when to present enqueued sample buffers.
        var tb: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb
        )
        if status == noErr, let tb = tb {
            timebase = tb
            CMTimebaseSetRate(tb, rate: 1.0)
            CMTimebaseSetTime(tb, time: .zero)
            displayLayer.controlTimebase = tb
        } else {
            NSLog("PUL Renderer: CMTimebaseCreateWithSourceClock failed — %d", status)
        }
    }

    // MARK: - Public API

    /// Enqueue a decoded pixel buffer for display.
    ///
    /// Safe to call from any thread (VideoToolbox callback thread in practice).
    /// The frame is displayed as soon as possible — the timebase is advanced
    /// to the frame's PTS to minimise latency for real-time mirroring.
    func enqueue(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        // Advance the timebase to this frame's PTS so the layer considers
        // the frame presentable "now". This gives minimum-latency display
        // for live screen mirroring.
        if let tb = timebase {
            CMTimebaseSetTime(tb, time: pts)
        }

        guard let sampleBuffer = createSampleBuffer(from: pixelBuffer, pts: pts) else {
            return
        }

        let renderer = displayLayer.sampleBufferRenderer

        if renderer.status == .failed {
            NSLog("PUL Renderer: layer failed — %@",
                  renderer.error?.localizedDescription ?? "unknown")
            renderer.flush()
        }

        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
        }
    }

    /// Flush all enqueued frames and reset the timebase.
    /// Call on disconnect or before a new stream.
    func flush() {
        NSLog("PUL Renderer: flushing display layer")
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true) { }
        if let tb = timebase {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 1.0)
        }
    }

    // MARK: - CMSampleBuffer Creation

    /// Wrap a CVPixelBuffer + PTS into a CMSampleBuffer suitable for
    /// AVSampleBufferDisplayLayer.
    private func createSampleBuffer(
        from pixelBuffer: CVPixelBuffer,
        pts: CMTime
    ) -> CMSampleBuffer? {
        // Create a format description from the pixel buffer dimensions/format.
        var formatDescription: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fdStatus == noErr, let fd = formatDescription else { return nil }

        // Wrap the pixel buffer in a CMSampleBuffer with the given PTS.
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: fd,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        return sbStatus == noErr ? sampleBuffer : nil
    }
}
