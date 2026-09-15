//
//  MacApps.swift
//  PULLink
//
//  Opens PUL and PUL Device and tells them to connect.
//
//  The instruction travels as a URL — pul://connect, puldevice://connect —
//  so it works both when the app is cold (it launches and connects) and
//  when it is already open (the running app receives the URL). Each app
//  declares its scheme in its own Info.plist.
//
//  Apps are addressed by bundle identifier rather than by path: during
//  development they live in DerivedData, and Launch Services already knows
//  where once they have run from Xcode.
//

import AppKit

enum MacApp {
    case pul
    case device

    init(_ product: LinkProduct) {
        switch product {
        case .pul:    self = .pul
        case .device: self = .device
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .pul:    return "com.khushi.Pul"
        case .device: return "com.khushi.PULDevice"
        }
    }

    var scheme: String {
        switch self {
        case .pul:    return "pul"
        case .device: return "puldevice"
        }
    }

    var displayName: String {
        switch self {
        case .pul:    return "PUL"
        case .device: return "PUL Device"
        }
    }

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    /// Launch (or bring forward) the app and ask it to connect.
    func openAndConnect(completion: @escaping (Result<Void, LinkError>) -> Void) {
        send("connect", activate: true, completion: completion)
    }

    /// Ask a running app to disconnect. Never launches it.
    func disconnectIfRunning() {
        guard isRunning else { return }
        send("disconnect", activate: false) { _ in }
    }

    private func send(_ verb: String, activate: Bool,
                      completion: @escaping (Result<Void, LinkError>) -> Void) {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
              let url = URL(string: "\(scheme)://\(verb)")
        else {
            completion(.failure(.appMissing(displayName)))
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate

        let name = displayName
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    completion(.failure(LinkError(code: "app_failed",
                                                  message: "\(name) didn't open: \(error.localizedDescription)")))
                } else {
                    completion(.success(()))
                }
            }
        }
    }
}
