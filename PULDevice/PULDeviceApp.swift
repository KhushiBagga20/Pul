//
//  PULDeviceApp.swift
//  PULDevice
//
//  Sibling to PUL, not a replacement for it.
//
//    PUL         phone → Mac.  See it. Control it.
//    PUL Device  phone → Mac.  Use it. Extend it. Map it.
//
//  The two share a protocol philosophy and, eventually, a transport core.
//  They deliberately do not share a UI, a target, or an entitlements file:
//  PUL is sandboxed and needs only loopback networking, while PUL Device
//  must post CGEvents and cannot be. Merging them would drag PUL's
//  security posture down to this one's.
//

import SwiftUI

@main
struct PULDeviceApp: App {
    var body: some Scene {
        WindowGroup("PUL Device") {
            PULDeviceView()
                .frame(minWidth: 340, minHeight: 460)
        }
        .windowResizability(.contentMinSize)
    }
}
