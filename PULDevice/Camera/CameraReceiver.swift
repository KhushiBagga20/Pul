//
//  CameraReceiver.swift
//  PULDevice
//
//  Phone camera → Mac. Decode and display.
//
//  DESIGN NOTE. PUL decodes scrcpy's video with an explicit
//  VTDecompressionSession, because it needs the CVPixelBuffers themselves.
//  This does not: it only has to put pixels on screen. AVSampleBufferDisplayLayer
//  accepts *compressed* H.264 sample buffers and decodes them itself, which
//  removes the whole session, its callback thread, and the pixel-buffer
//  lifetime problems that come with it. Fewer moving parts, one less copy.
//
//  WIRE → SCREEN
//
//      CAMERA_CONFIG  [w u16][h u16][SPS/PPS annex-b]
//          └─► CMVideoFormatDescription
//      CAMERA_FRAME   [flags u8][ptsUs u64][annex-b]
//          └─► annex-b → AVCC → CMSampleBuffer → display layer
//
//  Annex-B (start-code delimited) is what MediaCodec emits; CoreMedia wants
//  AVCC (4-byte length prefixed). The conversion is the bulk of this file.
//

import Foundation
import AVFoundation
import CoreMedia
import Observation

@Observable
final class CameraReceiver {

    // MARK: - Observable

    private(set) var isStreaming = false
    private(set) var frameCount = 0
    private(set) var width = 0
    private(set) var height = 0
    private(set) var errorMessage: String?

    /// The layer the UI displays. Recreated per stream so a stale format
    /// description can never outlive the session that produced it.
    private(set) var displayLayer: AVSampleBufferDisplayLayer?

    // MARK: - Private

    private var formatDescription: CMVideoFormatDescription?

    /// Frames arriving before the SPS/PPS cannot be decoded. Counted rather
    /// than logged per frame, which would flood.
    private var framesBeforeConfig = 0

    // MARK: - Lifecycle

    func reset() {
        displayLayer?.flush()
        displayLayer = nil
        formatDescription = nil
        isStreaming = false
        frameCount = 0
        framesBeforeConfig = 0
        errorMessage = nil
    }

    // MARK: - Config

    /// Handle CAMERA_CONFIG: build the format description from SPS/PPS.
    func receiveConfig(_ payload: Data) {
        var reader = PULReader(payload)
        guard let w = reader.u16(), let h = reader.u16() else { return }

        let csd = payload.dropFirst(4)
        let nalUnits = Self.splitAnnexB(Data(csd))

        // A parameter set is identified by nal_unit_type in the low 5 bits:
        // 7 = SPS, 8 = PPS. MediaCodec emits them together in csd-0.
        var sps: Data?
        var pps: Data?
        for nal in nalUnits {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7: sps = nal
            case 8: pps = nal
            default: break
            }
        }

        guard let spsData = sps, let ppsData = pps else {
            errorMessage = "Camera config missing SPS/PPS"
            return
        }

        var format: CMVideoFormatDescription?
        let status = spsData.withUnsafeBytes { spsRaw -> OSStatus in
            ppsData.withUnsafeBytes { ppsRaw -> OSStatus in
                let pointers = [
                    spsRaw.bindMemory(to: UInt8.self).baseAddress!,
                    ppsRaw.bindMemory(to: UInt8.self).baseAddress!,
                ]
                let sizes = [spsData.count, ppsData.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }

        guard status == noErr, let format else {
            errorMessage = "Could not build video format (OSStatus \(status))"
            return
        }

        width = Int(w)
        height = Int(h)
        formatDescription = format

        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        displayLayer = layer

        isStreaming = true
        errorMessage = nil
        NSLog("PULDevice Camera: format %dx%d ready", w, h)
    }

    // MARK: - Frames

    /// Handle CAMERA_FRAME.
    func receiveFrame(_ payload: Data) {
        guard let format = formatDescription, let layer = displayLayer else {
            framesBeforeConfig += 1
            return
        }

        var reader = PULReader(payload)
        guard reader.u8() != nil, let ptsMicros = reader.u64() else { return }

        let annexB = payload.dropFirst(9)
        guard let avcc = Self.annexBToAVCC(Data(annexB)) else { return }

        // CoreMedia must OWN this memory. Pointing a block buffer at the
        // Data's bytes with kCFAllocatorNull would be a use-after-free: the
        // pointer is only valid inside withUnsafeBytes, while the sample
        // buffer built from it outlives the call and is handed to the
        // renderer. So allocate through CoreMedia and copy in.
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        status = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard status == kCMBlockBufferNoErr else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsMicros), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?

        let makeSample = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard makeSample == noErr, let sampleBuffer else { return }

        // Display immediately rather than scheduling against a clock: this
        // is a live preview, where being current matters more than being
        // evenly paced.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }

        layer.sampleBufferRenderer.enqueue(sampleBuffer)
        frameCount += 1
    }

    // MARK: - Annex-B

    /// Split an Annex-B byte stream into NAL units, dropping start codes.
    static func splitAnnexB(_ data: Data) -> [Data] {
        var units: [Data] = []
        var index = data.startIndex
        var unitStart: Int? = nil

        func startCodeLength(at i: Int) -> Int? {
            if i + 3 < data.endIndex,
               data[i] == 0, data[i+1] == 0, data[i+2] == 0, data[i+3] == 1 { return 4 }
            if i + 2 < data.endIndex,
               data[i] == 0, data[i+1] == 0, data[i+2] == 1 { return 3 }
            return nil
        }

        while index < data.endIndex {
            if let length = startCodeLength(at: index) {
                if let start = unitStart, index > start {
                    units.append(Data(data[start..<index]))
                }
                index += length
                unitStart = index
            } else {
                index += 1
            }
        }
        if let start = unitStart, start < data.endIndex {
            units.append(Data(data[start..<data.endIndex]))
        }
        return units
    }

    /// Convert Annex-B to AVCC: replace each start code with a big-endian
    /// 4-byte length. CoreMedia requires this; MediaCodec never emits it.
    static func annexBToAVCC(_ data: Data) -> Data? {
        let units = splitAnnexB(data)
        guard !units.isEmpty else { return nil }

        var out = Data(capacity: data.count + units.count * 4)
        for unit in units {
            let length = UInt32(unit.count)
            out.append(UInt8(truncatingIfNeeded: length >> 24))
            out.append(UInt8(truncatingIfNeeded: length >> 16))
            out.append(UInt8(truncatingIfNeeded: length >> 8))
            out.append(UInt8(truncatingIfNeeded: length))
            out.append(unit)
        }
        return out
    }
}
