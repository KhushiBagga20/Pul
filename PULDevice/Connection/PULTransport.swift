//
//  PULTransport.swift
//  PULDevice
//
//  M-D1 — The byte pipe, and the one implementation of it that exists today.
//
//  WHY THIS IS AN ABSTRACTION
//
//  v1 rides `adb forward`, exactly as PUL does: the phone listens, the Mac
//  connects to 127.0.0.1. That is not a stopgap chosen for laziness — it
//  inherits adb's authentication and pairing wholesale, works identically
//  over USB and Wi-Fi, and keeps the Mac talking only to loopback (so no
//  Local Network permission, and no unauthenticated LAN control surface).
//
//  It also has a real cost: adb must be installed and the phone must be in
//  developer mode. Direct Wi-Fi with PUL's own pairing is the eventual
//  answer, and it needs a session key, device identity and replay
//  protection that do not exist yet. Everything above this file is written
//  against `PULTransport`, so that work lands here and nowhere else.
//
//  LIFECYCLE
//
//  The generation-counter discipline is carried over from PUL's
//  StreamConnection, and so is a specific measured finding: NWConnection
//  to a closed local port reports `.waiting(ECONNREFUSED)` indefinitely
//  and does NOT recover when the port later opens. Treating `.waiting` as
//  a failed attempt — rather than a state to sit in — is what makes
//  reconnect work at all. See Pul/Connection/StreamConnection.swift.
//

import Foundation
import Network

/// Connection state, mirrored into the UI.
enum PULTransportState: String {
    case disconnected = "Disconnected"
    case connecting   = "Connecting…"
    case connected    = "Connected"
    case failed       = "Failed"
}

/// A bidirectional byte pipe to the Android device.
///
/// Implementations own reconnection of the *socket*; session semantics
/// (handshake, capabilities) live a layer above in PULSession.
protocol PULTransport: AnyObject {
    var onStateChange: ((PULTransportState) -> Void)? { get set }
    var onData: ((Data) -> Void)? { get set }

    func connect()
    func disconnect()
    func send(_ data: Data)
}

// MARK: - ADB Loopback

/// Connects to a phone-side listener exposed on loopback by `adb forward`.
///
/// Deliberately unaware of framing: it moves bytes and reports state.
/// PULSession decides what they mean.
final class ADBLoopbackTransport: PULTransport {

    /// Distinct from PUL's 27183 so both products can be connected at once
    /// — they are siblings, not alternatives, and sharing a port would make
    /// running them together an obscure "address already in use".
    static let defaultPort: UInt16 = 2740
    static let defaultHost = "127.0.0.1"

    var onStateChange: ((PULTransportState) -> Void)?
    var onData: ((Data) -> Void)?

    private let host: String
    private let port: UInt16
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.pul.device.transport", qos: .userInteractive)

    /// Incremented on every connect(). Async callbacks capture the value
    /// they were created under and return early if it has moved on, so a
    /// cancelled connection's callbacks cannot touch the live one.
    private var generation = 0

    init(host: String = defaultHost, port: UInt16 = defaultPort) {
        self.host = host
        self.port = port
    }

    // MARK: Public API

    func connect() {
        disconnect()

        generation += 1
        let gen = generation

        report(.connecting)

        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            // Interactive input: Nagle would coalesce pointer deltas into
            // bursts and add exactly the latency this product exists to avoid.
            using: {
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                return NWParameters(tls: nil, tcp: tcp)
            }()
        )
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == gen else { return }
            self.handle(state, generation: gen)
        }

        connection.start(queue: queue)
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
    }

    func send(_ data: Data) {
        guard let connection else { return }
        connection.send(content: data, completion: .contentProcessed { error in
            guard let error else { return }
            NSLog("PULDevice Transport: send failed — %@", error.localizedDescription)
        })
    }

    // MARK: State

    private func report(_ state: PULTransportState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }

    private func handle(_ state: NWConnection.State, generation gen: Int) {
        switch state {
        case .ready:
            NSLog("PULDevice Transport: connected to %@:%d", host, port)
            report(.connected)
            receive(generation: gen)

        case .failed(let error):
            NSLog("PULDevice Transport: failed — %@", error.localizedDescription)
            teardown(.failed)

        case .waiting(let error):
            // See the file header: .waiting on loopback means "nothing is
            // listening", and NWConnection will not recover on its own.
            // Fail the attempt so the session layer can retry with a fresh
            // connection rather than waiting forever.
            NSLog("PULDevice Transport: waiting (%@) — treating as attempt failure",
                  error.localizedDescription)
            teardown(.failed)

        case .cancelled:
            report(.disconnected)

        case .preparing, .setup:
            break

        @unknown default:
            break
        }
    }

    private func teardown(_ state: PULTransportState) {
        connection?.cancel()
        connection = nil
        report(state)
    }

    // MARK: Receive Loop

    private func receive(generation gen: Int) {
        guard let connection else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self, self.generation == gen else { return }

            if let data, !data.isEmpty {
                self.onData?(data)
            }

            if isComplete {
                NSLog("PULDevice Transport: device closed the connection")
                self.teardown(.disconnected)
                return
            }

            if let error {
                NSLog("PULDevice Transport: receive error — %@", error.localizedDescription)
                self.teardown(.failed)
                return
            }

            self.receive(generation: gen)
        }
    }
}
