//
//  PULCapability.swift
//  PULDevice
//
//  M-D2 — What a connected device can actually do.
//
//  The point of capability negotiation is that PUL Device must not offer
//  the user a control it cannot deliver. A phone with no gyroscope, or an
//  Android version that refuses a vibration API, should surface as a
//  greyed-out row rather than a button that silently does nothing.
//
//  Sent once in HELLO as a u32 bitmask. A bitmask rather than a list
//  because it is fixed-width, costs four bytes, and an unknown bit is
//  harmless — an older Mac build simply ignores capabilities it has no
//  code for, which is what makes forward compatibility work.
//

import Foundation

/// Capabilities advertised by the Android device.
///
/// Bit positions are wire constants — never reassign one. The reserved
/// block is spoken for by the roadmap so that two builds of different ages
/// can never disagree about what bit 6 means.
struct PULCapabilities: OptionSet {
    let rawValue: UInt32

    static let trackpad   = PULCapabilities(rawValue: 1 << 0)
    static let accelerometer = PULCapabilities(rawValue: 1 << 1)
    static let gyroscope  = PULCapabilities(rawValue: 1 << 2)
    static let haptics    = PULCapabilities(rawValue: 1 << 3)
    static let volumeKeys = PULCapabilities(rawValue: 1 << 4)
    static let camera     = PULCapabilities(rawValue: 1 << 5)

    // Reserved for the roadmap, not yet negotiated:
    //   1 << 6  microphone
    //   1 << 7  flashlight
    //   1 << 8  biometric
    //   1 << 9  location

    /// Human-readable list, for the UI's device panel.
    var descriptions: [(name: String, available: Bool)] {
        [
            ("Trackpad",      contains(.trackpad)),
            ("Accelerometer", contains(.accelerometer)),
            ("Gyroscope",     contains(.gyroscope)),
            ("Haptics",       contains(.haptics)),
            ("Volume keys",   contains(.volumeKeys)),
            ("Camera",        contains(.camera)),
        ]
    }
}
