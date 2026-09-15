//
//  PULLinkApp.swift
//  PULLink
//
//  The third sibling, and the only one without a window of its own.
//
//    PUL         phone → Mac.  See it. Control it.
//    PUL Device  phone → Mac.  Use it. Extend it. Map it.
//    PUL Link    phone → Mac.  Open the app on the phone; the Mac follows.
//
//  PUL Link lives in the menu bar, advertises itself on the local network,
//  and when a paired phone app opens it connects adb over Wi-Fi, starts the
//  right server and opens the right Mac app. It is unsandboxed because it
//  runs adb; PUL itself stays sandboxed and loopback-only, exactly as
//  before — nothing about its security posture changes.
//

import SwiftUI

@main
struct PULLinkApp: App {
    @State private var controller = LinkController()

    var body: some Scene {
        MenuBarExtra {
            MenuView(controller: controller)
        } label: {
            Image(systemName: controller.isHealthy
                  ? "iphone.radiowaves.left.and.right"
                  : "iphone.slash")
        }
        .menuBarExtraStyle(.window)

        Window("Pair a Phone", id: "pair") {
            PairingView(controller: controller)
        }
        .windowResizability(.contentSize)
    }
}
