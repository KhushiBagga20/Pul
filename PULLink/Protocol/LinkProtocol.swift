//
//  LinkProtocol.swift
//  PULLink
//
//  The wire format between the phone apps and PUL Link.
//
//  PUL Link is the piece that lets the phone start things on the Mac. It
//  carries no input and no video — only "please start PUL" and progress
//  back — so it is deliberately tiny and human-readable:
//
//      one JSON object per line, UTF-8, terminated by "\n"
//
//  SESSION
//
//      Mac   → {"t":"hello","v":1,"id":…,"name":…,"nonce":…}
//      phone → {"t":"pair","code":"123456","device":…,"name":…,"app":…}   (first time only)
//      Mac   → {"t":"paired","secret":…}
//      phone → {"t":"cmd","action":"wake","product":"pul","device":…,"proof":…}
//      Mac   → {"t":"status","stage":…,"message":…}   (zero or more)
//      Mac   → {"t":"ready","message":…}  or  {"t":"error","error":…,"message":…}
//
//  TRUST
//
//  The listener is reachable from the LAN, so every command must prove the
//  phone holds the secret handed out at pairing. The proof is an HMAC over
//  a nonce the Mac chose for this connection, so a captured command cannot
//  be replayed, and the secret itself never crosses the wire again after
//  pairing. The pairing code is short-lived and locks after a few misses.
//
//  What a successful command can do is fixed and small: connect adb to the
//  address the request came from, start a server, open a Mac app. adb's own
//  key authorization still guards everything that touches the phone.
//
//  Kotlin counterpart: Android/PULLink/src/main/java/com/khushi/pul/link/LinkProtocol.kt
//

import Foundation
import CryptoKit

nonisolated enum LinkProtocol {
    static let version = 1
    static let serviceType = "_pul-link._tcp"

    /// Fixed so a phone can reconnect straight to its last-known address
    /// without waiting for Bonjour. Falls back to any free port if taken.
    static let preferredPort: UInt16 = 27190

    /// A line longer than this is not a PUL Link message.
    static let maxLineBytes = 16 * 1024

    /// Six digits, valid for a few minutes, locked after this many misses.
    static let pairingCodeLifetime: TimeInterval = 180
    static let maxPairingAttempts = 5

    /// HMAC-SHA256(secret, "action|nonce|product|device").
    static func proof(secret: Data, action: String, nonce: String,
                      product: String, device: String) -> Data {
        let message = Data("\(action)|\(nonce)|\(product)|\(device)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret))
        return Data(mac)
    }

    /// Constant-time verification of a proof.
    static func verify(proof: Data, secret: Data, action: String, nonce: String,
                       product: String, device: String) -> Bool {
        let message = Data("\(action)|\(nonce)|\(product)|\(device)".utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: message, using: SymmetricKey(data: secret))
    }

    static func randomBytes(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }
}

/// What the phone is asking the Mac to start.
nonisolated enum LinkProduct: String, Codable, Sendable {
    case pul
    case device

    var displayName: String {
        switch self {
        case .pul:    return "PUL"
        case .device: return "PUL Device"
        }
    }
}

nonisolated enum LinkAction: String, Codable, Sendable {
    case wake
    case stop
}

/// One line on the wire. A single flat shape with optional fields keeps
/// the Kotlin side a plain JSONObject with no schema library.
nonisolated struct LinkMessage: Codable, Sendable {
    var t: String

    var v: Int?
    var id: String?
    var name: String?
    var nonce: String?

    var code: String?
    var device: String?
    var app: String?
    var secret: String?

    var action: String?
    var product: String?
    var proof: String?
    /// The phone's own IPv4 addresses — a hint for when the connection
    /// arrives over IPv6 and the Mac cannot read an adb address off it.
    var ips: [String]?

    var stage: String?
    var message: String?
    var error: String?

    init(t: String) { self.t = t }

    func encodedLine() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(self)) ?? Data("{\"t\":\"error\"}".utf8)
        data.append(0x0A)
        return data
    }

    static func decode(line: Data) -> LinkMessage? {
        try? JSONDecoder().decode(LinkMessage.self, from: line)
    }

    // MARK: Constructors

    static func status(_ stage: String, _ message: String) -> LinkMessage {
        var m = LinkMessage(t: "status")
        m.stage = stage
        m.message = message
        return m
    }

    static func ready(_ message: String) -> LinkMessage {
        var m = LinkMessage(t: "ready")
        m.message = message
        return m
    }

    static func failure(_ error: LinkError) -> LinkMessage {
        var m = LinkMessage(t: "error")
        m.error = error.code
        m.message = error.message
        return m
    }
}

/// Failures the phone can act on. `code` is stable and machine-readable;
/// `message` is shown to the user as-is.
nonisolated struct LinkError: Error, Sendable {
    let code: String
    let message: String

    static let notPairing = LinkError(
        code: "not_pairing",
        message: "Your Mac isn't pairing right now. Choose “Pair a Phone…” in the PUL Link menu, then try again.")
    static let badCode = LinkError(
        code: "bad_code",
        message: "That code didn't match. Check the code shown on your Mac.")
    static let locked = LinkError(
        code: "locked",
        message: "Too many wrong codes. Choose “Pair a Phone…” on your Mac again for a new code.")
    static let unpaired = LinkError(
        code: "unpaired",
        message: "This Mac doesn't recognise this phone any more. Pair again.")
    static let badProof = LinkError(
        code: "bad_proof",
        message: "The request could not be verified. Pair this phone again.")
    static let badRequest = LinkError(
        code: "bad_request",
        message: "The Mac didn't understand the request. Update both apps.")
    static let busy = LinkError(
        code: "busy",
        message: "Your Mac is already starting something. Try again in a moment.")
    static let adbMissing = LinkError(
        code: "adb_missing",
        message: "adb isn't installed on your Mac. Run: brew install android-platform-tools")
    static let adbUnreachable = LinkError(
        code: "adb_unreachable",
        message: "Your Mac couldn't reach adb on this phone. Turn on Wireless debugging in Developer options.")
    static let adbUnauthorized = LinkError(
        code: "adb_unauthorized",
        message: "This phone hasn't authorised your Mac for debugging. Pair Wireless debugging from the PUL Link menu, or allow it over USB once.")

    static func serverFailed(_ detail: String) -> LinkError {
        LinkError(code: "server_failed", message: "The mirroring server didn't start: \(detail)")
    }

    static func appMissing(_ name: String) -> LinkError {
        LinkError(code: "app_missing",
                  message: "\(name) isn't installed on your Mac. Build and run it once from Xcode.")
    }

    static func adbFailed(_ detail: String) -> LinkError {
        LinkError(code: "adb_failed", message: "adb failed: \(detail)")
    }
}
