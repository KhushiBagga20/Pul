//
//  MediaKeyInjector.swift
//  PULDevice
//
//  M-D7 (first slice) — phone controls driving Mac system functions.
//
//  Volume is not an ordinary keystroke on macOS. There is no virtual
//  keycode for it: the volume, brightness and playback keys are delivered
//  as NSSystemDefined events with subtype 8 (NX_SUBTYPE_AUX_CONTROL_BUTTONS),
//  where the key identity and its up/down state are packed together into
//  `data1`:
//
//      data1 = (keyType << 16) | (state << 8)
//
//  Posting a plain CGEvent keycode does nothing at all — which is the same
//  silent-failure shape as the Accessibility gate, so it is worth stating
//  plainly rather than rediscovering.
//
//  Like all injection here, this needs Accessibility. PointerInjector owns
//  that check; this type is only reached once a session is live.
//

import Foundation
import AppKit

/// Posts macOS system-defined media key events.
final class MediaKeyInjector {

    /// NX_KEYTYPE_* from IOKit's ev_keymap.h. Only the ones PUL Device
    /// currently maps are declared.
    private enum SystemKey: Int32 {
        case soundUp   = 0
        case soundDown = 1
        case mute      = 7
    }

    func apply(_ key: PULKey, down: Bool) {
        switch key {
        case .volumeUp:   post(.soundUp, down: down)
        case .volumeDown: post(.soundDown, down: down)
        }
    }

    private func post(_ key: SystemKey, down: Bool) {
        // 0xA = key down, 0xB = key up, in the high nibble of the flags
        // and mirrored into data1's state byte.
        let state = down ? 0x0A : 0x0B
        let data1 = Int((key.rawValue << 16)) | (state << 8)

        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,                 // NX_SUBTYPE_AUX_CONTROL_BUTTONS
            data1: data1,
            data2: -1
        ) else { return }

        event.cgEvent?.post(tap: .cghidEventTap)
    }
}
