//
//  PointerInjector.swift
//  PULDevice
//
//  M-D0 / M-D4 — Turning phone touches into Mac cursor events.
//
//  MEASURED, NOT ASSUMED (spike M-D0, two ad-hoc signed .app bundles
//  launched via `open` so each was its own TCC-responsible process):
//
//    build            sandbox engaged   AXIsProcessTrusted   cursor moved
//    unsandboxed      no                false                NO
//    sandboxed        yes (container)   false                NO
//
//  The finding: Accessibility — not the sandbox — is the first gate.
//  CGEvent.post() fails SILENTLY without it. No error, no return code,
//  nothing in the log; the cursor simply does not move. That is the single
//  most confusing failure mode this file can have, so `isTrusted` is
//  checked before every injection attempt and surfaced in the UI rather
//  than discovered by a user wondering why their phone does nothing.
//
//  PUL Device therefore ships UNSANDBOXED. Whether a sandboxed build can
//  work once granted remains untested (it decides Mac App Store viability,
//  not whether the product functions) and is deliberately left open.
//

import Foundation
import CoreGraphics
import AppKit
import QuartzCore
import Observation

/// Posts synthetic cursor events built from the phone's trackpad deltas.
///
/// Holds the authoritative pointer position itself rather than reading the
/// cursor each time: a read-modify-write against the live cursor would race
/// with the user's real mouse and lose deltas under fast input.
@Observable
final class PointerInjector {

    // MARK: - Accessibility

    /// Whether this process may post events. False means every injection
    /// silently no-ops — see the file header.
    private(set) var isTrusted: Bool = AXIsProcessTrusted()

    /// Re-read the current grant. Cheap; called on a timer by the UI
    /// because macOS gives no notification when the user flips the switch.
    @discardableResult
    func refreshTrust() -> Bool {
        isTrusted = AXIsProcessTrusted()
        return isTrusted
    }

    /// Ask macOS to show the "open System Settings" prompt. Only ever in
    /// response to the user pressing a button — an unprompted dialog on
    /// launch is how apps get quit and never reopened.
    func requestTrust() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        isTrusted = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// Open the Accessibility pane directly, for the case where the user
    /// dismissed the prompt and there is no way to summon it again.
    func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Pointer State

    /// Where we believe the cursor is, in global display coordinates
    /// (top-left origin, matching CGEvent — *not* NSEvent's bottom-left).
    ///
    /// This is an accumulator, resynced from the real cursor whenever input
    /// resumes after a pause — see `resyncIfStale()`.
    private var position: CGPoint = .zero

    /// When the last phone-driven event was applied, for staleness checks.
    private var lastInputTime: CFTimeInterval = 0

    /// How long a gap must be before the accumulator is considered stale.
    ///
    /// Long enough that it never fires inside a continuous swipe (where
    /// events arrive every few ms), short enough that any real pause —
    /// which is the only moment the user could have touched their own
    /// trackpad — resyncs before the next gesture.
    private static let staleAfter: CFTimeInterval = 0.15

    /// Buttons currently held, so a move can be posted as the correct
    /// event type: macOS treats a move with a held button as a *drag*, and
    /// posting .mouseMoved instead breaks text selection and window drags.
    private var heldButtons: Set<PULPointerButton> = []

    private let source = CGEventSource(stateID: .hidSystemState)

    /// Pointer speed, set by the phone via CONFIG.
    ///
    /// Applied here rather than on the phone because the wire carries
    /// int16 pixel deltas: scaling down before quantising would discard
    /// precision permanently, and slow deliberate movement is exactly
    /// where a trackpad must not lose resolution.
    var sensitivity: Double = 1.6

    /// Content follows the fingers, as on macOS by default.
    var naturalScroll: Bool = true

    // MARK: - Session

    /// Adopt the real cursor position as our starting point. Called when a
    /// device connects, so the first delta continues from wherever the
    /// user's mouse actually is rather than jumping to a stale coordinate.
    func beginSession() {
        position = CGEvent(source: nil)?.location ?? .zero
        heldButtons.removeAll()
        lastInputTime = 0
    }

    /// Release anything still held. A phone that disconnects mid-drag must
    /// not leave the Mac with a stuck mouse button.
    func endSession() {
        for button in heldButtons {
            post(type: upEvent(for: button), button: cgButton(for: button))
        }
        heldButtons.removeAll()
    }

    // MARK: - Injection

    func apply(_ event: PULInputEvent) {
        guard isTrusted else { return }

        resyncIfStale()

        switch event {
        case let .move(dx, dy):
            move(dx: Double(dx), dy: Double(dy))

        case let .button(button, down):
            if down {
                heldButtons.insert(button)
                post(type: downEvent(for: button), button: cgButton(for: button))
            } else {
                heldButtons.remove(button)
                post(type: upEvent(for: button), button: cgButton(for: button))
            }

        case let .scroll(dx, dy):
            scroll(dx: dx, dy: dy)

        case .key:
            // Routed to MediaKeyInjector by PULSession before it gets here.
            break
        }
    }

    /// Adopt the real cursor position if enough time has passed that the
    /// user could have moved it themselves.
    ///
    /// WHY THIS EXISTS. `position` used to be synced only once, at connect.
    /// Accumulating from there means PUL Device and the Mac's own trackpad
    /// keep separate ideas of where the cursor is: move it with the
    /// built-in trackpad, then swipe the phone, and the cursor teleports
    /// back to wherever the accumulator had got to. The symptom is a
    /// pointer that "works sometimes" — it works within one burst, and
    /// jumps the moment the two input paths are interleaved.
    ///
    /// Resyncing on every event instead would race the real mouse and lose
    /// deltas during fast input, so it is done only across pauses: inside a
    /// swipe the accumulator stays authoritative, between gestures the real
    /// cursor does.
    private func resyncIfStale() {
        let now = CACurrentMediaTime()
        defer { lastInputTime = now }

        // A held button means a drag is in progress; resyncing mid-drag
        // would tear the gesture.
        guard heldButtons.isEmpty else { return }
        guard now - lastInputTime > Self.staleAfter else { return }

        if let actual = CGEvent(source: nil)?.location {
            position = actual
        }
    }

    private func move(dx: Double, dy: Double) {
        position.x += dx * sensitivity
        position.y += dy * sensitivity
        clampToDisplays()

        // A held button makes this a drag, not a move.
        let type: CGEventType
        let button: CGMouseButton
        if let held = heldButtons.first {
            type = dragEvent(for: held)
            button = cgButton(for: held)
        } else {
            type = .mouseMoved
            button = .left
        }

        post(type: type, button: button)
    }

    private func scroll(dx: Int, dy: Int) {
        let sign: Int32 = naturalScroll ? 1 : -1
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: Int32(dy) * sign,
                                  wheel2: Int32(dx) * sign,
                                  wheel3: 0)
        else { return }
        event.post(tap: .cghidEventTap)
    }

    private func post(type: CGEventType, button: CGMouseButton) {
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: type,
                                  mouseCursorPosition: position,
                                  mouseButton: button)
        else { return }
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Geometry

    /// Keep the pointer on some display.
    ///
    /// Clamping to the *union* of all screens would let the cursor sit in
    /// the dead rectangle between two differently-sized displays, where it
    /// vanishes. Clamping to the nearest actual screen cannot.
    private func clampToDisplays() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        // Already on a screen? Nothing to do.
        if screens.contains(where: { $0.frameInDisplayCoordinates.contains(position) } ) {
            return
        }

        // Otherwise pull it back to the closest point on the closest screen.
        var best: CGPoint = position
        var bestDistance = Double.infinity

        for screen in screens {
            let frame = screen.frameInDisplayCoordinates
            let clamped = CGPoint(
                x: min(max(position.x, frame.minX), frame.maxX - 1),
                y: min(max(position.y, frame.minY), frame.maxY - 1)
            )
            let distance = hypot(clamped.x - position.x, clamped.y - position.y)
            if distance < bestDistance {
                bestDistance = distance
                best = clamped
            }
        }

        position = best
    }

    // MARK: - Button Mapping

    private func cgButton(for button: PULPointerButton) -> CGMouseButton {
        switch button {
        case .left:   return .left
        case .right:  return .right
        case .middle: return .center
        }
    }

    private func downEvent(for button: PULPointerButton) -> CGEventType {
        switch button {
        case .left:   return .leftMouseDown
        case .right:  return .rightMouseDown
        case .middle: return .otherMouseDown
        }
    }

    private func upEvent(for button: PULPointerButton) -> CGEventType {
        switch button {
        case .left:   return .leftMouseUp
        case .right:  return .rightMouseUp
        case .middle: return .otherMouseUp
        }
    }

    private func dragEvent(for button: PULPointerButton) -> CGEventType {
        switch button {
        case .left:   return .leftMouseDragged
        case .right:  return .rightMouseDragged
        case .middle: return .otherMouseDragged
        }
    }
}

// MARK: - Screen Coordinates

private extension NSScreen {
    /// NSScreen.frame is bottom-left origin; CGEvent is top-left. Mixing
    /// them silently inverts vertical clamping on multi-display setups.
    var frameInDisplayCoordinates: CGRect {
        guard let primary = NSScreen.screens.first else { return frame }
        let flippedY = primary.frame.maxY - frame.maxY
        return CGRect(x: frame.minX, y: flippedY,
                      width: frame.width, height: frame.height)
    }
}
