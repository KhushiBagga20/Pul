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
import AppKit

/// Coordinates the video (StreamConnection) and control (ControlConnection)
/// connections to the scrcpy server. Ensures correct socket ordering.
@Observable
final class ConnectionCoordinator {

    // MARK: - Connections

    let stream = StreamConnection()
    let audio = AudioConnection()
    let control = ControlConnection()

    /// Whether to open the audio socket. This MUST match the server's
    /// `audio=` setting: the server accepts video → audio → control in a
    /// fixed order, so if it was launched without audio, opening a third
    /// socket would make our "audio" socket the control socket and leave
    /// the real control socket stranded in the backlog.
    var audioEnabled = true

    // MARK: - Input (M5.1)

    /// Translates Mac cursor/keyboard events into scrcpy control messages.
    /// Created once and reused across connect cycles — it holds no
    /// per-connection state beyond the in-flight gesture, which it drops
    /// on disconnect.
    let input: InputController

    // MARK: - Init

    init() {
        input = InputController(control: control, stream: stream)

        // Assigned ONCE, here, and never cleared. StreamConnection
        // deliberately does not wipe this in teardownPipeline() — a
        // teardown is precisely when it must fire.
        stream.onUnexpectedDisconnect = { [weak self] in
            self?.handleUnexpectedDisconnect()
        }

        // Copy-on-phone → paste-on-Mac. Also assigned once and never
        // cleared, for the same reason as the disconnect hook.
        control.onDeviceClipboard = { [weak self] text in
            self?.receiveDeviceClipboard(text)
        }
    }

    // MARK: - Clipboard (M6.4)

    /// Number of clipboard pushes accepted from the device. Diagnostics only.
    private(set) var deviceClipboardCount = 0

    /// Mirror a device clipboard change onto the Mac pasteboard.
    private func receiveDeviceClipboard(_ text: String) {
        guard !text.isEmpty else { return }

        // Ignore the echo of our own SET_CLIPBOARD (see lastSentClipboard).
        if let sent = input.lastSentClipboard, sent == text {
            NSLog("PUL Clipboard: ignoring echo of our own push")
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        deviceClipboardCount += 1
        NSLog("PUL Clipboard: device → Mac (%d chars)", text.count)
    }

    // MARK: - Auto-Reconnect (M6.2)

    /// True while waiting to retry after a drop. Drives the UI.
    private(set) var isReconnecting = false

    /// Consecutive failed attempts since the last good connection.
    private(set) var reconnectAttempt = 0

    /// Whether drops should be retried. Set by connect(), cleared by
    /// disconnect() — so a deliberate Disconnect never triggers a retry.
    private var autoReconnectEnabled = false

    private var pendingReconnect: DispatchWorkItem?
    private var lastHost = StreamConnection.defaultHost
    private var lastPort = StreamConnection.defaultPort

    /// Cap on the backoff interval. The server may be down for a while
    /// (unplugged cable, `--watch` waiting for the device), so retries
    /// continue indefinitely rather than giving up — just not faster
    /// than this once the link has clearly gone.
    private static let maxReconnectDelay: TimeInterval = 5.0

    private func handleUnexpectedDisconnect() {
        guard autoReconnectEnabled else { return }

        NSLog("PUL Coordinator: link dropped — scheduling reconnect")
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        pendingReconnect?.cancel()

        reconnectAttempt += 1
        isReconnecting = true

        // 0.5s, 1s, 2s, 4s, then capped. Fast enough that a quick
        // replug feels instant, slow enough not to spin on a long outage.
        let backoff = min(
            0.5 * pow(2.0, Double(reconnectAttempt - 1)),
            Self.maxReconnectDelay
        )

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoReconnectEnabled else { return }
            NSLog("PUL Coordinator: reconnect attempt %d", self.reconnectAttempt)
            self.performConnect(host: self.lastHost, port: self.lastPort)
        }
        pendingReconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: work)
    }

    private func cancelPendingReconnect() {
        pendingReconnect?.cancel()
        pendingReconnect = nil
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
    /// User-initiated — this is what arms auto-reconnect.
    func connect(
        host: String = StreamConnection.defaultHost,
        port: UInt16 = StreamConnection.defaultPort
    ) {
        lastHost = host
        lastPort = port
        autoReconnectEnabled = true
        reconnectAttempt = 0
        isReconnecting = false

        performConnect(host: host, port: port)
    }

    /// The actual connect sequence, shared by the user's Connect button and
    /// by automatic retries. Kept separate so a retry does not reset the
    /// attempt counter or re-arm anything the user did not ask for.
    private func performConnect(host: String, port: UInt16) {
        cancelPendingReconnect()
        teardownTransports()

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

            // The dummy byte is the first proof the link genuinely works,
            // so this is the right place to call the retry sequence done.
            self.reconnectAttempt = 0
            self.isReconnecting = false

            // The server accepts video → audio → control, in that order, on
            // one listening socket. Each step waits for the previous socket
            // to be accepted so the assignment can never be transposed.
            guard self.audioEnabled else {
                NSLog("PUL Coordinator: video ready → connecting control (audio off, gen %d)", gen)
                self.control.connect(host: host, port: port)
                return
            }

            NSLog("PUL Coordinator: video ready → connecting audio (gen %d)", gen)

            // Fires on success AND on failure, so a refused or unavailable
            // audio socket can never strand the control socket — losing
            // audio must not cost us the ability to touch the phone.
            self.audio.onReady = { [weak self] in
                guard let self = self, self.generation == gen else {
                    NSLog("PUL Coordinator: stale audio callback ignored")
                    return
                }
                NSLog("PUL Coordinator: audio socket settled → connecting control (gen %d)", gen)
                self.control.connect(host: host, port: port)
            }
            self.audio.connect(host: host, port: port)
        }
    }

    /// Disconnect both connections. User-initiated — disarms auto-reconnect,
    /// so a deliberate Disconnect stays disconnected.
    func disconnect() {
        // The server restores display power when it exits, but a user-driven
        // disconnect can leave the phone dark if the server keeps running
        // (--watch). Ask for it back while the socket is still open.
        if control.state == .connected, !input.isDisplayOn {
            input.setDisplayPower(on: true)
        }

        autoReconnectEnabled = false
        cancelPendingReconnect()
        isReconnecting = false
        reconnectAttempt = 0

        teardownTransports()

        NSLog("PUL Coordinator: disconnected")
    }

    /// Tear down both sockets without touching auto-reconnect state.
    /// Used by disconnect() and before each (re)connect attempt.
    private func teardownTransports() {
        // Clear the callback first to prevent it from firing during teardown.
        stream.onVideoHandshakeReady = nil

        // Drop any in-flight gesture so a reconnect starts clean.
        input.reset()

        audio.onReady = nil
        audio.disconnect()
        control.disconnect()
        stream.disconnect()

        NSLog("PUL Coordinator: disconnected")
    }
}
