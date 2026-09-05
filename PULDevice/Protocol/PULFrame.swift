//
//  PULFrame.swift
//  PULDevice
//
//  M-D2 — Wire framing for the PUL Device protocol.
//
//  PUL (the mirroring app) speaks scrcpy's protocol, which is pinned to a
//  vendored server binary and cannot carry sensors, haptics or pointer
//  deltas. PUL Device therefore defines its own framing. It is deliberately
//  small: one length-prefixed header, multiplexed by channel, so a new
//  capability is a new channel rather than a new socket.
//
//      ┌────────┬────────┬──────────────┬───────────────┐
//      │ channel│  type  │  length (BE) │    payload    │
//      │  u8    │  u8    │     u32      │   0…4 MiB     │
//      └────────┴────────┴──────────────┴───────────────┘
//           0        1        2 … 5          6 …
//
//  Six bytes of header. A pointer move costs 6 + 4 = 10 bytes, so a 120 Hz
//  drag is ~1.2 KB/s — the reason this is binary and not JSON.
//
//  The length was u16 in protocol v1. Camera frames forced the change: a
//  720p keyframe is 50–100 KB and will not fit in 65535 bytes. Fragmenting
//  them would have kept the smaller header at the cost of a stateful
//  reassembly path on both ends; widening the field costs two bytes per
//  frame and no complexity at all. Hence protocol v2, and why HELLO
//  refuses a version mismatch instead of trying to cope.
//
//  There is no magic number. TCP does not lose or reorder bytes, so a
//  desync can only come from a bug on either end; the parser detects that
//  via unknown channel/type and refuses to guess, exactly as PUL's scrcpy
//  parsers do rather than silently resynchronising onto garbage.
//

import Foundation

// MARK: - Channels

/// Logical streams multiplexed over one connection.
///
/// Values are wire constants — never renumber a shipped case. Unassigned
/// numbers are reserved for the capabilities listed in the roadmap so that
/// an old build meeting a new one fails on an unknown channel rather than
/// misinterpreting a known one.
enum PULChannel: UInt8 {
    case control = 0
    case input   = 1
    case sensor  = 2
    case haptic  = 3
    case camera  = 4

    // Reserved, not yet implemented:
    //   5 microphone, 6 clipboard,
    //   7 file, 8 notification, 9 command
}

// MARK: - Frame

/// One decoded frame. `payload` is the channel-specific body.
struct PULFrame {
    let channel: PULChannel
    let type: UInt8
    let payload: Data

    /// Serialise for the wire.
    func encode() -> Data {
        precondition(payload.count <= PULFrameParser.maxPayloadSize,
                     "payload exceeds the u16 length field")
        var out = Data(capacity: 6 + payload.count)
        out.append(channel.rawValue)
        out.append(type)
        let length = UInt32(payload.count)
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(payload)
        return out
    }
}

// MARK: - Parser

/// Incremental frame parser.
///
/// TCP delivers arbitrary chunks: a frame may arrive split across three
/// reads, or six frames may arrive in one. `receive(_:)` buffers whatever
/// it is given and emits every complete frame it can, keeping the
/// remainder for next time.
///
/// Confined to a single queue by its owner; it holds no lock of its own.
final class PULFrameParser {

    /// Hard ceiling on a single payload. The u32 length field could ask
    /// for 4 GiB; this is what we are actually willing to allocate, so a
    /// corrupt length fails the stream instead of the process.
    static let maxPayloadSize = 4 * 1024 * 1024

    private var buffer = Data()
    private let onFrame: (PULFrame) -> Void

    /// Set when a frame names a channel this build does not know. The
    /// stream position can no longer be trusted — the next header might
    /// be mid-payload — so parsing stops until `reset()`.
    private(set) var isDesynchronised = false

    init(onFrame: @escaping (PULFrame) -> Void) {
        self.onFrame = onFrame
    }

    func reset() {
        buffer.removeAll(keepingCapacity: true)
        isDesynchronised = false
    }

    func receive(_ data: Data) {
        guard !isDesynchronised else { return }
        buffer.append(data)
        drain()
    }

    private func drain() {
        while true {
            guard buffer.count >= 6 else { return }

            // Data slices keep their parent's indices, so index from
            // startIndex rather than assuming a zero base.
            let base = buffer.startIndex
            let rawChannel = buffer[base]
            let type = buffer[base + 1]
            let length = Int(buffer[base + 2]) << 24
                       | Int(buffer[base + 3]) << 16
                       | Int(buffer[base + 4]) << 8
                       | Int(buffer[base + 5])

            guard let channel = PULChannel(rawValue: rawChannel) else {
                NSLog("PULDevice Frame: unknown channel %d — desynchronised", rawChannel)
                isDesynchronised = true
                buffer.removeAll(keepingCapacity: true)
                return
            }

            guard length <= Self.maxPayloadSize else {
                NSLog("PULDevice Frame: payload %d exceeds cap — desynchronised", length)
                isDesynchronised = true
                buffer.removeAll(keepingCapacity: true)
                return
            }

            let total = 6 + length
            guard buffer.count >= total else { return }   // wait for the rest

            let payload = Data(buffer[(base + 6)..<(base + total)])
            buffer.removeSubrange(base..<(base + total))

            onFrame(PULFrame(channel: channel, type: type, payload: payload))
        }
    }
}
