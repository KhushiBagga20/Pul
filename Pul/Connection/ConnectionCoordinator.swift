//
//  ConnectionCoordinator.swift
//  Pul
//
//  M5.0 — Sequences video and control connections.
//  M5.1 — Owns the InputController that drives the phone.
//
//  scrcpy v4.1 exposes video and control on a single LocalServerSocket.
//  The server calls accept() in order: video first, then control.
//  This coordinator ensures PUL connects in the correct order:
//
//    1. StreamConnection.connect()    → video socket (accept₁)
//    2. Wait for dummy byte (application-level handshake)
//    3. ControlConnection.connect()   → control socket (accept₂)
//
//  The dummy byte — not TCP .ready — is the sequencing barrier.
//  TCP .ready only means ADB forwarding is established, not that the
//  server has accepted the connection and is ready for the second socket.
//
//  Owns both connections. Exposes combined observable state for the UI.
//

import Foundation
import Observation

/// Coordinates the video (StreamConnection) and control (ControlConnection)
/// connections to the scrcpy server. Ensures correct socket ordering.
@Observable
final class ConnectionCoordinator {

    // MARK: - Connections

    let stream = StreamConnection()
    let control = ControlConnection()

    // MARK: - Input (M5.1)

    /// Translates Mac cursor/keyboard events into scrcpy control messages.
    /// Created once and reused across connect cycles — it holds no
    /// per-connection state beyond the in-flight gesture, which it drops
    /// on disconnect.
    let input: InputController

    // MARK: - Init

    init() {
        input = InputController(control: control, stream: stream)
    }

    // MARK: - Coordinator State

    /// Overall coordinator state — reflects the combined status.
    var coordinatorStatus: String {
        let v = stream.state.rawValue
        let c = control.state.rawValue
        return "Video: \(v) | Control: \(c)"
    }

    // MARK: - Private

    /// Generation counter for the coordinator itself.
    /// Prevents a stale onVideoHandshakeReady callback from a previous
    /// connect() cycle from triggering a control connection on a new cycle.
    private var generation: Int = 0

    // MARK: - Public API

    /// Connect to the scrcpy server: video first, then control.
    func connect(
        host: String = StreamConnection.defaultHost,
        port: UInt16 = StreamConnection.defaultPort
    ) {
        disconnect()

        generation += 1
        let gen = generation

        NSLog("PUL Coordinator: starting connection sequence (gen %d)", gen)

        // Start the video connection FIRST. The server's first accept()
        // will assign this as the video socket.
        stream.connect(host: host, port: port)

        // Install the handshake callback AFTER connect().
        //
        // Ordering is load-bearing: StreamConnection.connect() begins with
        // disconnect() → teardownPipeline(), which clears
        // onVideoHandshakeReady. Assigning before connect() would set the
        // callback and then immediately have it wiped, so the control
        // socket would never open.
        //
        // Assigning after is safe because connect() only reaches
        // NWConnection.start(); the dummy byte cannot be parsed and
        // delivered — it hops through the network queue and back to main —
        // before this synchronous main-thread statement completes.
        stream.onVideoHandshakeReady = { [weak self] in
            guard let self = self, self.generation == gen else {
                NSLog("PUL Coordinator: stale handshake callback ignored (gen mismatch)")
                return
            }

            // Video handshake complete — now connect control.
            NSLog("PUL Coordinator: video handshake ready → connecting control (gen %d)", gen)
            self.control.connect(host: host, port: port)
        }
    }

    /// Disconnect both connections.
    func disconnect() {
        // Clear the callback first to prevent it from firing during teardown.
        stream.onVideoHandshakeReady = nil

        // Drop any in-flight gesture so a reconnect starts clean.
        input.reset()

        control.disconnect()
        stream.disconnect()

        NSLog("PUL Coordinator: disconnected")
    }
}
