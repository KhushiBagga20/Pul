//
//  PULMessage.swift
//  PULDevice
//
//  M-D2 — Message bodies carried inside PULFrame payloads.
//
//  Frames say *which* channel; this file says *what*. Each channel has its
//  own small type enum, so message type 0 on .input means something
//  different from type 0 on .haptic — they never share a number space, and
//  a channel can grow new types without consulting the others.
//
//  Everything is big-endian, matching the framing header and Java's
//  DataOutputStream on the Android side (which is big-endian by definition,
//  so the Kotlin end needs no byte-swapping).
//

import Foundation

// MARK: - Binary Cursor

/// Sequential reader over a payload. Every read is bounds-checked and
/// returns nil rather than trapping: payloads come off a socket, and a
/// malformed one must fail the message, not the process.
struct PULReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }

    mutating func u8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func u16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        defer { offset += 2 }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    mutating func i16() -> Int16? {
        guard let raw = u16() else { return nil }
        return Int16(bitPattern: raw)
    }

    mutating func u32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        var v: UInt32 = 0
        for i in 0..<4 { v = v << 8 | UInt32(data[offset + i]) }
        offset += 4
        return v
    }

    mutating func u64() -> UInt64? {
        guard remaining >= 8 else { return nil }
        var v: UInt64 = 0
        for i in 0..<8 { v = v << 8 | UInt64(data[offset + i]) }
        offset += 8
        return v
    }

    mutating func f32() -> Float? {
        guard let bits = u32() else { return nil }
        return Float(bitPattern: bits)
    }

    mutating func utf8(length: Int) -> String? {
        guard remaining >= length else { return nil }
        defer { offset += length }
        return String(data: data[offset..<(offset + length)], encoding: .utf8)
    }
}

/// Sequential writer. Mirrors PULReader; big-endian throughout.
struct PULWriter {
    private(set) var data = Data()

    mutating func u8(_ v: UInt8)  { data.append(v) }
    mutating func u16(_ v: UInt16) {
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }
    mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    mutating func u32(_ v: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: v >> UInt32(shift)))
        }
    }
    mutating func u64(_ v: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: v >> UInt64(shift)))
        }
    }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func utf8(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
}

// MARK: - Control Channel

/// Message types on `.control`. Session lifecycle only.
enum PULControlType: UInt8 {
    case hello        = 0   // device → Mac: identity + protocol version
    case capabilities = 1   // device → Mac: what this device can do
    case ping         = 2
    case pong         = 3
    case error        = 4

    /// Phone → Mac: whether the phone can currently receive input at all.
    ///
    /// Android delivers touch and keys only to the foreground app, so a
    /// call or the notification shade stops the trackpad while sensors keep
    /// streaming. Reporting it turns a baffling intermittent failure into a
    /// visible state.
    case inputState   = 5

    /// Phone → Mac: pointer tuning owned by the device in your hand.
    ///
    ///     [sensitivity f32][flags u8]   bit0 = natural scrolling
    case config       = 6
}

/// Pointer preferences pushed by the phone.
struct PULConfig {
    let sensitivity: Double
    let naturalScroll: Bool

    static func decode(_ payload: Data) -> PULConfig? {
        var r = PULReader(payload)
        guard let sensitivity = r.f32(), let flags = r.u8() else { return nil }

        // Clamp rather than trust: a corrupt or hostile value here would
        // make the pointer uncontrollable, which is hard to recover from
        // precisely because the pointer is how you would fix it.
        let clamped = min(max(Double(sensitivity), 0.1), 8.0)
        return PULConfig(sensitivity: clamped, naturalScroll: flags & 1 != 0)
    }
}

/// The first message on every connection. Establishes who is calling and
/// which protocol version they speak, before anything else is trusted.
///
///     [version u16][capabilities u32][nameLength u8][name UTF-8]
struct PULHello {
    /// Bumped when the framing or an existing message layout changes.
    /// A mismatch is a hard failure, not a negotiation — silently coping
    /// with an unknown layout is how you get corrupt input events.
    /// v2 widened the frame length field from u16 to u32 for camera frames.
    static let currentVersion: UInt16 = 2

    let version: UInt16
    let capabilities: PULCapabilities
    let deviceName: String

    static func decode(_ payload: Data) -> PULHello? {
        var r = PULReader(payload)
        guard let version = r.u16(),
              let caps = r.u32(),
              let nameLength = r.u8(),
              let name = r.utf8(length: Int(nameLength))
        else { return nil }

        return PULHello(version: version,
                        capabilities: PULCapabilities(rawValue: caps),
                        deviceName: name)
    }
}

// MARK: - Input Channel

/// Message types on `.input`. Phone → Mac.
enum PULInputType: UInt8 {
    case pointerMove   = 0   // [dx i16][dy i16]
    case pointerButton = 1   // [button u8][down u8]
    case scroll        = 2   // [dx i16][dy i16]
    case key           = 3   // [key u16][down u8]
}

/// A physical control on the phone, described by intent rather than by
/// Android's keycode numbering. The Mac decides what it *does*; the phone
/// only reports which control moved.
enum PULKey: UInt16 {
    case volumeUp   = 0
    case volumeDown = 1
}

/// Which physical button a `.pointerButton` refers to.
enum PULPointerButton: UInt8 {
    case left   = 0
    case right  = 1
    case middle = 2
}

/// A decoded input event from the phone.
///
/// Movement is **relative**, not absolute. A trackpad reports deltas: the
/// phone has no idea how large the Mac's desktop is, and absolute mapping
/// would tie pointer travel to the phone's screen size and break the
/// moment a second display is attached.
enum PULInputEvent {
    case move(dx: Int, dy: Int)
    case button(PULPointerButton, down: Bool)
    case scroll(dx: Int, dy: Int)
    case key(PULKey, down: Bool)

    static func decode(type: UInt8, payload: Data) -> PULInputEvent? {
        guard let kind = PULInputType(rawValue: type) else { return nil }
        var r = PULReader(payload)

        switch kind {
        case .pointerMove:
            guard let dx = r.i16(), let dy = r.i16() else { return nil }
            return .move(dx: Int(dx), dy: Int(dy))

        case .pointerButton:
            guard let raw = r.u8(), let down = r.u8(),
                  let button = PULPointerButton(rawValue: raw) else { return nil }
            return .button(button, down: down != 0)

        case .scroll:
            guard let dx = r.i16(), let dy = r.i16() else { return nil }
            return .scroll(dx: Int(dx), dy: Int(dy))

        case .key:
            guard let raw = r.u16(), let down = r.u8() else { return nil }
            // An unknown key is not a parse failure — a newer phone may
            // send controls this build has no mapping for, and the frame
            // was still well-formed. Drop it and keep the stream.
            guard let key = PULKey(rawValue: raw) else { return nil }
            return .key(key, down: down != 0)
        }
    }
}

// MARK: - Sensor Channel

/// Message types on `.sensor`. Phone → Mac.
enum PULSensorType: UInt8 {
    case event = 0
}

/// Which sensor produced a reading.
///
/// Deliberately an open list rather than a gyroscope-shaped special case:
/// adding GPS or ambient light later means one enum case and one Android
/// registration, with no change to framing, transport, or the Mac's
/// dispatch path.
enum PULSensorKind: UInt8 {
    case accelerometer = 0
    case gyroscope     = 1
}

/// One sensor reading.
///
///     [kind u8][seq u16][timestampNanos u64][count u8][values f32…]
///
/// `sequence` lets the Mac see dropped or reordered readings; `timestamp`
/// is the device's own clock, so jitter introduced by the link can be
/// distinguished from jitter in the sampling itself.
struct PULSensorEvent {
    let kind: PULSensorKind
    let sequence: UInt16
    let timestampNanos: UInt64
    let values: [Float]

    static func decode(_ payload: Data) -> PULSensorEvent? {
        var r = PULReader(payload)
        guard let rawKind = r.u8(),
              let kind = PULSensorKind(rawValue: rawKind),
              let seq = r.u16(),
              let ts = r.u64(),
              let count = r.u8()
        else { return nil }

        var values: [Float] = []
        values.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let v = r.f32() else { return nil }
            values.append(v)
        }

        return PULSensorEvent(kind: kind, sequence: seq,
                              timestampNanos: ts, values: values)
    }
}

// MARK: - Camera Channel

/// Message types on `.camera`.
enum PULCameraType: UInt8 {
    case config = 0   // phone → Mac: [w u16][h u16][SPS/PPS annex-b]
    case frame  = 1   // phone → Mac: [flags u8][ptsUs u64][annex-b]
    case start  = 2   // Mac → phone
    case stop   = 3   // Mac → phone
}

// MARK: - Haptic Channel

/// Message types on `.haptic`. Mac → phone.
enum PULHapticType: UInt8 {
    case vibrate = 0
}

/// A haptic request. `amplitude` is 0…255; Android maps it onto whatever
/// its actuator supports, and older devices ignore it entirely.
///
///     [durationMs u16][amplitude u8]
struct PULHapticCommand {
    let durationMs: UInt16
    let amplitude: UInt8

    func frame() -> PULFrame {
        var w = PULWriter()
        w.u16(durationMs)
        w.u8(amplitude)
        return PULFrame(channel: .haptic,
                        type: PULHapticType.vibrate.rawValue,
                        payload: w.data)
    }
}
