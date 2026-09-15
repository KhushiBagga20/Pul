//
//  LinkServer.swift
//  PULLink
//
//  Advertises PUL Link on the local network and speaks the line protocol
//  in LinkProtocol.swift with each phone that connects.
//
//  Everything runs on the main queue. Traffic is a handful of short lines
//  per session, and keeping it on main means the session, the pairing
//  store and the controller never need a lock between them.
//

import Foundation
import Network

@Observable
final class LinkServer {

    enum State: Equatable {
        case stopped
        case listening(port: UInt16)
        case failed(String)
    }

    private(set) var state: State = .stopped

    /// Handles an authenticated command. Report progress through `progress`
    /// and finish exactly once through `completion`.
    var onCommand: ((LinkCommand, _ progress: @escaping (String, String) -> Void,
                     _ completion: @escaping (Result<String, LinkError>) -> Void) -> Void)?

    let macID: String
    let macName: String
    let store: PairingStore

    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: LinkSession] = [:]

    init(store: PairingStore) {
        self.store = store

        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "macID") {
            macID = existing
        } else {
            macID = UUID().uuidString
            defaults.set(macID, forKey: "macID")
        }
        macName = Host.current().localizedName ?? "Mac"
    }

    // MARK: - Listening

    func start() {
        guard listener == nil else { return }
        startListener(on: NWEndpoint.Port(rawValue: LinkProtocol.preferredPort)!)
    }

    private func startListener(on port: NWEndpoint.Port) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: port)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }

        var txt = NWTXTRecord()
        txt["id"] = macID
        txt["v"] = String(LinkProtocol.version)
        listener.service = NWListener.Service(name: macName, type: LinkProtocol.serviceType,
                                              domain: nil, txtRecord: txt)

        listener.stateUpdateHandler = { [weak self, weak listener] newState in
            guard let self, let listener, self.listener === listener else { return }
            switch newState {
            case .ready:
                self.state = .listening(port: listener.port?.rawValue ?? 0)
                NSLog("PUL Link: listening on %d", listener.port?.rawValue ?? 0)
            case .failed(let error):
                NSLog("PUL Link: listener failed — %@", error.localizedDescription)
                listener.cancel()
                self.listener = nil
                // The fixed port is taken: fall back to any port. Phones
                // still find it through Bonjour, just not by fast path.
                if port != .any {
                    self.startListener(on: .any)
                } else {
                    self.state = .failed(error.localizedDescription)
                }
            case .cancelled:
                if self.listener === listener { self.state = .stopped }
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        self.listener = listener
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        let session = LinkSession(connection: connection, server: self)
        let key = ObjectIdentifier(session)
        sessions[key] = session
        session.onClose = { [weak self] in
            self?.sessions[key] = nil
        }
        session.start()
    }
}

/// An authenticated request from a phone.
struct LinkCommand {
    let action: LinkAction
    let product: LinkProduct
    let device: PairedDevice
    /// The IPv4 address adb should reach the phone at.
    let phoneIP: String?
}

// MARK: - Session

/// One phone connection: hello, optional pairing, one command.
final class LinkSession {

    var onClose: (() -> Void)?

    private let connection: NWConnection
    private unowned let server: LinkServer
    private let nonce = LinkProtocol.randomBytes(16).base64EncodedString()
    private var buffer = Data()
    private var commandHandled = false
    private var closed = false

    /// A session that stalls is dropped rather than held forever.
    private var idleTimer: DispatchWorkItem?
    private static let idleTimeout: TimeInterval = 240

    init(connection: NWConnection, server: LinkServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.sendHello()
                self?.receive()
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: .main)
        touch()
    }

    // MARK: Wire

    private func sendHello() {
        var hello = LinkMessage(t: "hello")
        hello.v = LinkProtocol.version
        hello.id = server.macID
        hello.name = server.macName
        hello.nonce = nonce
        send(hello)
    }

    private func send(_ message: LinkMessage) {
        guard !closed else { return }
        connection.send(content: message.encodedLine(), completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainLines()
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.receive()
        }
    }

    private func drainLines() {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            touch()
            guard let message = LinkMessage.decode(line: Data(line)) else {
                fail(.badRequest)
                return
            }
            handle(message)
        }
        if buffer.count > LinkProtocol.maxLineBytes {
            fail(.badRequest)
        }
    }

    // MARK: Messages

    private func handle(_ message: LinkMessage) {
        switch message.t {
        case "pair":
            handlePair(message)
        case "cmd":
            handleCommand(message)
        case "bye":
            close()
        default:
            fail(.badRequest)
        }
    }

    private func handlePair(_ message: LinkMessage) {
        guard let code = message.code, let device = message.device, !device.isEmpty else {
            fail(.badRequest)
            return
        }
        switch server.store.pair(code: code, deviceID: device,
                                 name: message.name ?? "Android phone",
                                 app: message.app ?? "") {
        case .success(let secret):
            var reply = LinkMessage(t: "paired")
            reply.secret = secret.base64EncodedString()
            reply.id = server.macID
            reply.name = server.macName
            send(reply)
        case .failure(let error):
            // A wrong code keeps the connection so the user can retype.
            send(.failure(error))
        }
    }

    private func handleCommand(_ message: LinkMessage) {
        guard !commandHandled else {
            // One command per nonce: a second would be a replay window.
            fail(.badRequest)
            return
        }

        guard let deviceID = message.device,
              let action = message.action.flatMap(LinkAction.init(rawValue:)),
              let product = message.product.flatMap(LinkProduct.init(rawValue:)),
              let proofText = message.proof, let proof = Data(base64Encoded: proofText)
        else {
            fail(.badRequest)
            return
        }

        guard let device = server.store.device(id: deviceID) else {
            fail(.unpaired)
            return
        }

        guard LinkProtocol.verify(proof: proof, secret: device.secret, action: action.rawValue,
                                  nonce: nonce, product: product.rawValue, device: deviceID)
        else {
            fail(.badProof)
            return
        }

        commandHandled = true

        let command = LinkCommand(action: action, product: product, device: device,
                                  phoneIP: phoneIPv4(hints: message.ips ?? []))

        guard let onCommand = server.onCommand else {
            fail(.busy)
            return
        }

        onCommand(command, { [weak self] stage, text in
            self?.touch()
            self?.send(.status(stage, text))
        }, { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let text): self.send(.ready(text))
            case .failure(let error): self.send(.failure(error))
            }
        })
    }

    /// The address adb should use. Prefer what the connection arrived from —
    /// it cannot be spoofed as easily as a field — and fall back to the
    /// phone's own hint only when the connection came in over IPv6.
    private func phoneIPv4(hints: [String]) -> String? {
        if case .hostPort(let host, _) = connection.endpoint {
            var text = "\(host)"
            if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
            if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }
            if text.split(separator: ".").count == 4 { return text }
        }
        return hints.first { $0.split(separator: ".").count == 4 }
    }

    // MARK: Lifecycle

    private func touch() {
        idleTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in self?.close() }
        idleTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleTimeout, execute: timer)
    }

    private func fail(_ error: LinkError) {
        send(.failure(error))
        // Give the error line a moment to flush before closing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.close() }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        idleTimer?.cancel()
        connection.cancel()
        onClose?()
    }
}
