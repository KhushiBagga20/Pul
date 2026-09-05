//
//  PULSession.swift
//  PULDevice
//
//  M-D2/M-D3 — Session semantics on top of a dumb byte pipe.
//
//  The transport moves bytes and reports whether the socket is up. This
//  layer decides what a connection *means*: it waits for HELLO, checks the
//  protocol version, records the device's capabilities, and only then
//  declares the device ready and starts routing channel traffic.
//
//  It also owns reconnection policy. The backoff shape is carried over
//  from PUL's ConnectionCoordinator for the same reason it was chosen
//  there: fast enough that a quick replug feels instant, capped so a long
//  outage does not spin.
//

import Foundation
import Observation

/// What the user is told about the device.
enum PULSessionState: String {
    case disconnected = "Disconnected"
    case connecting   = "Connecting…"
    case handshaking  = "Handshaking…"
    case ready        = "Connected"
    case failed       = "Failed"
}

/// Owns one device connection end to end.
@Observable
final class PULSession {

    // MARK: - Observable State

    private(set) var state: PULSessionState = .disconnected
    private(set) var deviceName: String?
    private(set) var capabilities: PULCapabilities = []
    private(set) var errorMessage: String?

    /// Diagnostics — cheap, and the first thing worth seeing when input
    /// feels wrong.
    private(set) var inputEventCount = 0
    private(set) var latestSensor: [PULSensorKind: PULSensorEvent] = [:]

    /// False when the phone app has lost foreground and can no longer see
    /// touches or key presses. Sensors are unaffected.
    private(set) var inputActive = true

    private(set) var isReconnecting = false
    private(set) var reconnectAttempt = 0

    // MARK: - Collaborators

    let pointer: PointerInjector

    /// Volume and other physical controls. Separate from PointerInjector
    /// because macOS delivers these as system-defined events, not as
    /// cursor events — see MediaKeyInjector.
    private let mediaKeys = MediaKeyInjector()

    /// Phone camera preview. Idle until `startCamera()` is called.
    let cameraReceiver = CameraReceiver()

    private let transport: PULTransport
    private var parser: PULFrameParser?

    /// Frames are parsed on the transport's queue and dispatched to main
    /// before touching observable state or posting events.
    private let parseQueue = DispatchQueue(label: "com.pul.device.session", qos: .userInteractive)

    // MARK: - Reconnect

    private var autoReconnectEnabled = false
    private var pendingReconnect: DispatchWorkItem?
    private static let maxReconnectDelay: TimeInterval = 5.0

    // MARK: - Init

    init(transport: PULTransport = ADBLoopbackTransport(),
         pointer: PointerInjector = PointerInjector()) {
        self.transport = transport
        self.pointer = pointer

        self.transport.onStateChange = { [weak self] state in
            self?.handleTransportState(state)
        }

        self.transport.onData = { [weak self] data in
            // Already on the transport's queue; keep parsing off main.
            self?.parser?.receive(data)
        }
    }

    // MARK: - Public API

    /// User-initiated connect. This is what arms auto-reconnect — an
    /// explicit Disconnect must stay disconnected.
    func connect() {
        autoReconnectEnabled = true
        reconnectAttempt = 0
        isReconnecting = false
        performConnect()
    }

    func disconnect() {
        autoReconnectEnabled = false
        cancelPendingReconnect()
        isReconnecting = false
        reconnectAttempt = 0

        pointer.endSession()
        cameraReceiver.reset()
        transport.disconnect()

        state = .disconnected
        deviceName = nil
        capabilities = []
    }

    /// Ask the phone to start sending camera frames. The phone may prompt
    /// for camera permission, so nothing arrives until the user allows it.
    func startCamera() {
        guard state == .ready, capabilities.contains(.camera) else { return }
        cameraReceiver.reset()
        transport.send(PULFrame(channel: .camera,
                                type: PULCameraType.start.rawValue,
                                payload: Data()).encode())
    }

    func stopCamera() {
        cameraReceiver.reset()
        guard state == .ready else { return }
        transport.send(PULFrame(channel: .camera,
                                type: PULCameraType.stop.rawValue,
                                payload: Data()).encode())
    }

    /// Ask the device to vibrate. No-op unless it said it could.
    func sendHaptic(durationMs: UInt16 = 40, amplitude: UInt8 = 180) {
        guard state == .ready, capabilities.contains(.haptics) else { return }
        let command = PULHapticCommand(durationMs: durationMs, amplitude: amplitude)
        transport.send(command.frame().encode())
    }

    // MARK: - Connect Sequence

    private func performConnect() {
        cancelPendingReconnect()

        state = .connecting
        errorMessage = nil
        deviceName = nil
        capabilities = []

        // A fresh parser per attempt: a half-received frame from a dead
        // connection must never be completed by bytes from the next one.
        parser = PULFrameParser { [weak self] frame in
            self?.handleFrame(frame)
        }

        transport.connect()
    }

    private func handleTransportState(_ transportState: PULTransportState) {
        switch transportState {
        case .connected:
            // The socket is up, but the device has not identified itself
            // yet. Not ready until HELLO lands.
            state = .handshaking

        case .failed:
            state = .failed
            scheduleReconnectIfEnabled()

        case .disconnected:
            if state != .disconnected {
                state = .disconnected
                pointer.endSession()
                scheduleReconnectIfEnabled()
            }

        case .connecting:
            state = .connecting
        }
    }

    // MARK: - Reconnect

    private func scheduleReconnectIfEnabled() {
        guard autoReconnectEnabled else { return }

        pendingReconnect?.cancel()
        reconnectAttempt += 1
        isReconnecting = true

        let backoff = min(0.5 * pow(2.0, Double(reconnectAttempt - 1)),
                          Self.maxReconnectDelay)

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.autoReconnectEnabled else { return }
            NSLog("PULDevice Session: reconnect attempt %d", self.reconnectAttempt)
            self.performConnect()
        }
        pendingReconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: work)
    }

    private func cancelPendingReconnect() {
        pendingReconnect?.cancel()
        pendingReconnect = nil
    }

    // MARK: - Frame Dispatch

    /// Called on the transport queue.
    private func handleFrame(_ frame: PULFrame) {
        switch frame.channel {
        case .control:
            DispatchQueue.main.async { [weak self] in
                self?.handleControl(frame)
            }

        case .input:
            // Pointer events are the latency-critical path. Decode on this
            // queue and hop to main only to post — CGEvent injection is
            // main-thread work, but decoding need not be.
            guard let event = PULInputEvent.decode(type: frame.type, payload: frame.payload) else {
                NSLog("PULDevice Session: malformed input frame (type %d)", frame.type)
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state == .ready else { return }

                // Keys are system-defined events, not cursor events.
                if case let .key(key, down) = event {
                    guard self.pointer.isTrusted else { return }
                    self.mediaKeys.apply(key, down: down)
                } else {
                    self.pointer.apply(event)
                }

                self.inputEventCount += 1
            }

        case .sensor:
            guard frame.type == PULSensorType.event.rawValue,
                  let event = PULSensorEvent.decode(frame.payload) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.latestSensor[event.kind] = event
            }

        case .camera:
            // Decode on main: AVSampleBufferDisplayLayer is not thread-safe,
            // and the work is a memcpy plus an enqueue — the decode itself
            // happens on the renderer's own threads.
            let payload = frame.payload
            let type = frame.type
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch PULCameraType(rawValue: type) {
                case .config: self.cameraReceiver.receiveConfig(payload)
                case .frame:  self.cameraReceiver.receiveFrame(payload)
                default: break
                }
            }

        case .haptic:
            // Mac → phone only; nothing to receive.
            break
        }
    }

    /// Main thread.
    private func handleControl(_ frame: PULFrame) {
        guard let type = PULControlType(rawValue: frame.type) else { return }

        switch type {
        case .hello:
            guard let hello = PULHello.decode(frame.payload) else {
                fail("Device sent a malformed HELLO.")
                return
            }

            guard hello.version == PULHello.currentVersion else {
                // A version mismatch is fatal by design. Guessing at an
                // unknown layout would mean injecting input decoded from
                // bytes we do not understand.
                fail("Protocol mismatch — phone speaks v\(hello.version), Mac speaks v\(PULHello.currentVersion). Update the PUL Device app on your phone.")
                return
            }

            deviceName = hello.deviceName
            capabilities = hello.capabilities
            inputActive = true
            state = .ready

            reconnectAttempt = 0
            isReconnecting = false

            // Start the pointer from wherever the real cursor is now.
            pointer.beginSession()

            NSLog("PULDevice Session: %@ ready (capabilities 0x%X)",
                  hello.deviceName, hello.capabilities.rawValue)

        case .ping:
            transport.send(PULFrame(channel: .control,
                                    type: PULControlType.pong.rawValue,
                                    payload: Data()).encode())

        case .error:
            let text = String(data: frame.payload, encoding: .utf8) ?? "unknown"
            fail("Device reported: \(text)")

        case .inputState:
            let active = frame.payload.first.map { $0 != 0 } ?? true
            inputActive = active
            if !active {
                // The phone cannot send a button-up it never saw; drop any
                // held button here so the Mac is not left stuck.
                pointer.endSession()
            }
            NSLog("PULDevice Session: phone input %@", active ? "active" : "suspended")

        case .config:
            guard let config = PULConfig.decode(frame.payload) else { return }
            pointer.sensitivity = config.sensitivity
            pointer.naturalScroll = config.naturalScroll
            NSLog("PULDevice Session: config — sensitivity %.2f, natural scroll %@",
                  config.sensitivity, config.naturalScroll ? "on" : "off")

        case .capabilities, .pong:
            break
        }
    }

    private func fail(_ message: String) {
        NSLog("PULDevice Session: %@", message)
        errorMessage = message
        state = .failed
        transport.disconnect()
    }
}
