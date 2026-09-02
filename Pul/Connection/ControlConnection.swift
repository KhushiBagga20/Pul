//
//  ControlConnection.swift
//  Pul
//
//  M5.0 — Control channel transport.
//
//  TCP client for the scrcpy v4.1 control socket. The control socket
//  is the SECOND connection to the same ADB-forwarded port — the server
//  assigns sockets in order: video first, then control.
//
//  The control channel has NO handshake — once connected, it is
//  immediately ready for bidirectional binary control messages.
//
//  M5.1 — Sends control messages (touch, scroll, keys, text).
//  Does NOT read device messages yet (clipboard/ack are M5.2+).
//

import Foundation
import Network
import Observation

/// TCP client for the scrcpy v4.1 control channel.
///
/// Mirrors the StreamConnection pattern (NWConnection, generation counter,
/// lifecycle-safe callbacks) but is independent and has no protocol parsing —
/// the control socket has no handshake or initial metadata.
@Observable
final class ControlConnection {

    // MARK: - Configuration

    /// Same host/port as the video connection — scrcpy-server exposes
    /// both video and control on a single LocalServerSocket.
    static let defaultPort: UInt16 = 27183
    static let defaultHost = "127.0.0.1"

    // MARK: - Observable State

    private(set) var state: ConnectionState = .disconnected
    private(set) var errorMessage: String?

    // MARK: - Private

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.pul.control-connection", qos: .userInitiated)

    /// Generation counter — same M4 pattern as StreamConnection.
    /// Prevents stale NWConnection callbacks from a previous connection
    /// from affecting the current one.
    private var generation: Int = 0

    // MARK: - Public API

    /// Connect to the scrcpy control socket.
    /// MUST be called AFTER the video connection (StreamConnection) is
    /// established — the server accepts video first, then control.
    func connect(host: String = defaultHost, port: UInt16 = defaultPort) {
        disconnect()

        generation += 1
        let gen = generation

        state = .connecting
        errorMessage = nil

        NSLog("PUL ControlConnection: connecting to %@:%d (gen %d)", host, port, gen)

        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port)!

        let connection = NWConnection(host: nwHost, port: nwPort, using: .tcp)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] newState in
            DispatchQueue.main.async {
                guard let self = self, self.generation == gen else { return }
                self.handleStateChange(newState, generation: gen)
            }
        }

        connection.start(queue: queue)
    }

    /// Cleanly tear down the control connection.
    func disconnect() {
        connection?.cancel()
        connection = nil
        if state != .failed {
            state = .disconnected
        }
    }

    // MARK: - Sending (M5.1)

    /// Serialise and write a control message to the socket.
    ///
    /// Silently drops the message if the control channel is not connected —
    /// input events are transient, and queueing them would replay a stale
    /// gesture once the channel came back.
    ///
    /// Safe to call from the main thread: NWConnection.send is thread-safe
    /// and returns immediately, writing on the connection's own queue.
    func send(_ message: ScrcpyControlMessage) {
        guard state == .connected, let connection = connection else { return }

        let data = message.encode()
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error = error else { return }
            NSLog("PUL ControlConnection: send failed — %@", error.localizedDescription)
            DispatchQueue.main.async {
                self?.errorMessage = error.localizedDescription
            }
        })
    }

    // MARK: - Connection State

    private func handleStateChange(_ newState: NWConnection.State, generation gen: Int) {
        switch newState {
        case .ready:
            state = .connected
            errorMessage = nil
            NSLog("PUL ControlConnection: connected ✓ (gen %d)", gen)
            // No handshake — control socket is immediately ready.
            // Future milestones will start reading device messages here.

        case .failed(let error):
            NSLog("PUL ControlConnection: failed — %@", error.localizedDescription)
            connection?.cancel()
            connection = nil
            state = .failed
            errorMessage = error.localizedDescription

        case .cancelled:
            if state != .failed {
                state = .disconnected
            }
            NSLog("PUL ControlConnection: cancelled")

        case .preparing:
            state = .connecting

        case .waiting(let error):
            state = .connecting
            NSLog("PUL ControlConnection: waiting — %@", error.localizedDescription)

        case .setup:
            break

        @unknown default:
            break
        }
    }
}
