//
//  LinkController.swift
//  PULLink
//
//  Turns "the phone app just opened" into a running session:
//
//      PUL         adb over Wi-Fi → scrcpy-server → open PUL, connect
//      PUL Device  adb over Wi-Fi → forward 2740  → open PUL Device, connect
//
//  and owns the state the menu shows.
//

import AppKit
import ServiceManagement

@Observable
final class LinkController {

    struct Event: Identifiable {
        let id = UUID()
        let date = Date()
        let text: String
        let isError: Bool
    }

    let store = PairingStore()
    let server: LinkServer
    let launcher = ScrcpyLauncher()

    private(set) var adb: ADB?
    private(set) var events: [Event] = []
    private(set) var busy = false

    /// Serials already granted WRITE_SECURE_SETTINGS this run.
    private var grantedSerials: Set<String> = []

    var lowLatency: Bool {
        didSet { UserDefaults.standard.set(lowLatency, forKey: "lowLatency") }
    }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                log("Couldn't change Open at Login: \(error.localizedDescription)", error: true)
            }
        }
    }

    init() {
        lowLatency = UserDefaults.standard.bool(forKey: "lowLatency")
        server = LinkServer(store: store)

        server.onCommand = { [weak self] command, progress, completion in
            self?.perform(command, progress: progress, completion: completion)
        }

        launcher.shouldKeepAlive = { MacApp.pul.isRunning }
        launcher.onStopped = { [weak self] reason in self?.log(reason) }

        // Quitting PUL ends mirroring: stop the server rather than leave it
        // waiting on the phone for a client that is not coming back.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == MacApp.pul.bundleIdentifier else { return }
            MainActor.assumeIsolated {
                guard let self, self.launcher.isRunning else { return }
                self.launcher.stop()
                self.log("PUL closed — mirroring server stopped.")
            }
        }

        adb = ADB.locate()
        if let adb {
            Task.detached { adb.startServer() }
        } else {
            log(LinkError.adbMissing.message, error: true)
        }

        server.start()
    }

    // MARK: - Status

    var statusText: String {
        if adb == nil { return "adb not found" }
        switch server.state {
        case .stopped:              return "Starting…"
        case .listening:            return busy ? "Working…" : "Ready — open PUL on your phone"
        case .failed(let message):  return "Not listening: \(message)"
        }
    }

    var isHealthy: Bool {
        guard adb != nil, case .listening = server.state else { return false }
        return true
    }

    func log(_ text: String, error: Bool = false) {
        NSLog("PUL Link: %@", text)
        events.insert(Event(text: text, isError: error), at: 0)
        if events.count > 20 { events.removeLast(events.count - 20) }
    }

    // MARK: - Commands

    private func perform(_ command: LinkCommand,
                         progress: @escaping (String, String) -> Void,
                         completion: @escaping (Result<String, LinkError>) -> Void) {
        let finish: (Result<String, LinkError>) -> Void = { [weak self] result in
            self?.busy = false
            switch result {
            case .success(let text): self?.log(text)
            case .failure(let error): self?.log(error.message, error: true)
            }
            completion(result)
        }

        guard !busy else {
            completion(.failure(.busy))
            return
        }
        guard let adb else {
            finish(.failure(.adbMissing))
            return
        }

        busy = true
        let app = MacApp(command.product)
        log("\(command.device.name) asked to \(command.action == .wake ? "start" : "stop") \(app.displayName)")

        switch command.action {
        case .stop:
            stop(command.product, adb: adb, phoneIP: command.phoneIP)
            finish(.success("\(app.displayName) stopped"))

        case .wake:
            guard let ip = command.phoneIP else {
                finish(.failure(.adbUnreachable))
                return
            }

            progress("adb", "Connecting to your phone over Wi-Fi…")

            Task.detached {
                let resolution = adb.resolve(ip: ip, within: 15)
                await MainActor.run {
                    switch resolution {
                    case .unreachable:
                        finish(.failure(.adbUnreachable))
                    case .unauthorized:
                        finish(.failure(.adbUnauthorized))
                    case .online(let serial):
                        self.grantIfNeeded(adb: adb, serial: serial)
                        self.start(command.product, adb: adb, serial: serial,
                                   progress: progress, finish: finish)
                    }
                }
            }
        }
    }

    private func start(_ product: LinkProduct, adb: ADB, serial: String,
                       progress: @escaping (String, String) -> Void,
                       finish: @escaping (Result<String, LinkError>) -> Void) {
        let app = MacApp(product)

        let openApp = {
            progress("app", "Opening \(app.displayName) on your Mac…")
            app.openAndConnect { result in
                switch result {
                case .success: finish(.success("\(app.displayName) is connecting"))
                case .failure(let error): finish(.failure(error))
                }
            }
        }

        switch product {
        case .pul:
            progress("server", "Starting the mirroring server…")
            launcher.start(adb: adb, serial: serial, lowLatency: lowLatency) { result in
                switch result {
                case .success: openApp()
                case .failure(let error): finish(.failure(error))
                }
            }

        case .device:
            progress("server", "Linking PUL Device…")
            Task.detached {
                let out = adb.run(["-s", serial, "forward", "tcp:2740", "tcp:2740"], timeout: 10)
                await MainActor.run {
                    if out.ok {
                        openApp()
                    } else {
                        finish(.failure(.adbFailed(out.stderr.trimmingCharacters(in: .whitespacesAndNewlines))))
                    }
                }
            }
        }
    }

    private func stop(_ product: LinkProduct, adb: ADB, phoneIP: String?) {
        switch product {
        case .pul:
            MacApp.pul.disconnectIfRunning()
            launcher.stop()
        case .device:
            MacApp.device.disconnectIfRunning()
            Task.detached { adb.run(["forward", "--remove", "tcp:2740"], timeout: 5) }
        }
    }

    /// Once per phone per run: lets the phone apps switch Wireless debugging
    /// back on by themselves next time.
    private func grantIfNeeded(adb: ADB, serial: String) {
        guard !grantedSerials.contains(serial) else { return }
        grantedSerials.insert(serial)
        Task.detached { adb.grantSecureSettings(serial) }
    }

    // MARK: - Wireless debugging pairing

    enum WirelessPairingState: Equatable {
        case idle
        case waiting(qr: String)
        case paired
        case failed(String)
    }

    private(set) var wirelessPairing: WirelessPairingState = .idle
    private var wirelessPairingToken = UUID()

    /// Show a QR the phone scans from Developer options → Wireless
    /// debugging → Pair device with QR code. Needed once per phone.
    func beginWirelessPairing() {
        guard let adb else {
            wirelessPairing = .failed(LinkError.adbMissing.message)
            return
        }

        let name = "pul-" + Self.randomString(length: 8)
        let password = Self.randomString(length: 12)
        let token = UUID()
        wirelessPairingToken = token
        wirelessPairing = .waiting(qr: "WIFI:T:ADB;S:\(name);P:\(password);;")

        let cancelled = CancelFlag()
        Task.detached {
            let ok = adb.pairByQR(name: name, password: password, within: 180,
                                  isCancelled: { cancelled.isSet })
            await MainActor.run {
                guard self.wirelessPairingToken == token else { return }
                if ok {
                    self.wirelessPairing = .paired
                    self.log("Wireless debugging paired")
                } else {
                    self.wirelessPairing = .failed("No phone paired. Make sure it's on the same Wi-Fi, then try again.")
                }
            }
        }
        wirelessPairingCancel = cancelled
    }

    func cancelWirelessPairing() {
        wirelessPairingCancel?.set()
        wirelessPairingCancel = nil
        wirelessPairingToken = UUID()
        wirelessPairing = .idle
    }

    private var wirelessPairingCancel: CancelFlag?

    private static func randomString(length: Int) -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet.randomElement(using: &rng)! })
    }
}

nonisolated final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
