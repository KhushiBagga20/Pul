//
//  PULDeviceView.swift
//  PULDevice
//
//  A native macOS utility, not a developer dashboard.
//
//  The screen answers three questions in order, and stops as soon as one
//  of them is a problem: does this app have permission, is a device
//  connected, and what can that device do. Diagnostics live behind a
//  disclosure rather than on the front page.
//

import SwiftUI
import Combine

struct PULDeviceView: View {
    @State private var session = PULSession()
    @State private var showDiagnostics = false

    /// macOS posts no notification when Accessibility is granted, so the
    /// only way to notice the user flipping the switch is to look.
    private let trustTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !session.pointer.isTrusted {
                        accessibilityGate
                    }
                    if session.state == .ready && !session.inputActive {
                        inputSuspendedNotice
                    }
                    connectionSection
                    if session.state == .ready {
                        cameraSection
                        capabilitiesSection
                    }
                    diagnosticsSection
                }
                .padding(20)
            }

            Divider()
            footer
        }
        .onReceive(trustTimer) { _ in
            session.pointer.refreshTrust()
        }
        // PUL Link opens puldevice://connect when PUL Device is opened on
        // the phone. Route it to this window rather than opening another.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL(perform: handleLinkURL)
    }

    // MARK: - PUL Link

    /// puldevice://connect — the phone app is open and PUL Link has armed
    /// the forward. A live or retrying session is left alone.
    private func handleLinkURL(_ url: URL) {
        guard url.scheme == "puldevice" else { return }
        let idle = (session.state == .disconnected || session.state == .failed)
            && !session.isReconnecting
        switch url.host {
        case "connect":
            if idle { session.connect() }
        case "disconnect":
            if !idle { session.disconnect() }
        default:
            break
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 1) {
                Text(session.deviceName ?? "No device")
                    .font(.system(size: 13, weight: .semibold))
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var statusColor: Color {
        switch session.state {
        case .ready:        return .green
        case .connecting,
             .handshaking:  return .orange
        case .failed:       return .red
        case .disconnected: return .secondary
        }
    }

    private var statusText: String {
        if session.isReconnecting {
            return "Reconnecting… (attempt \(session.reconnectAttempt))"
        }
        return session.state.rawValue
    }

    // MARK: - Accessibility Gate

    /// Shown until the grant exists. This is the single most important
    /// thing on the screen when it is missing: without it every phone
    /// gesture is silently discarded, with no other visible symptom.
    private var accessibilityGate: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Accessibility permission needed", systemImage: "lock.shield")
                .font(.system(size: 12, weight: .semibold))

            Text("PUL Device moves your cursor by posting system input events. macOS blocks that until you allow it — without permission your phone will appear to do nothing at all.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Allow…") { session.pointer.requestTrust() }
                    .controlSize(.small)
                Button("Open Settings") { session.pointer.openAccessibilitySettings() }
                    .controlSize(.small)
                    .buttonStyle(.link)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Shown when the phone app is no longer foreground. Without this the
    /// trackpad simply stops working with no explanation.
    private var inputSuspendedNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Phone app is in the background", systemImage: "hand.tap")
                .font(.system(size: 12, weight: .semibold))
            Text("Android only sends touches and buttons to the app on screen. Bring PUL Device back to the foreground on your phone — sensors keep working either way.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Connection

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Connection")

            if let error = session.errorMessage, session.state == .failed {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if session.state == .disconnected || session.state == .failed {
                Text("Open PUL Device on your phone — with PUL Link running, this Mac connects by itself. Without PUL Link, run `scripts/pul-device-forward.sh` and press Connect.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if session.state == .disconnected || session.state == .failed {
                    Button("Connect") { session.connect() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Disconnect") { session.disconnect() }
                }
            }
        }
    }

    // MARK: - Camera

    @ViewBuilder
    private var cameraSection: some View {
        if session.capabilities.contains(.camera) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Camera")

                if let layer = session.cameraReceiver.displayLayer {
                    CameraPreviewView(layer: layer)
                        .frame(height: 190)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if session.cameraReceiver.isStreaming {
                    placeholder("Waiting for the first keyframe…")
                }

                if let error = session.cameraReceiver.errorMessage {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    if session.cameraReceiver.isStreaming {
                        Button("Stop camera") { session.stopCamera() }
                            .controlSize(.small)
                        Text("\(session.cameraReceiver.frameCount) frames")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    } else {
                        Button("Start camera") { session.startCamera() }
                            .controlSize(.small)
                        Text("Your phone will ask for camera permission")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.black.opacity(0.5))
            .frame(height: 190)
            .overlay(
                Text(text)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            )
    }

    // MARK: - Capabilities

    private var capabilitiesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Device")

            ForEach(session.capabilities.descriptions, id: \.name) { item in
                HStack {
                    Text(item.name)
                        .font(.system(size: 12))
                        .foregroundStyle(item.available ? .primary : .secondary)
                    Spacer()
                    Image(systemName: item.available ? "checkmark" : "minus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(item.available ? Color.green : Color.secondary)
                }
            }

            if session.capabilities.contains(.haptics) {
                Button("Test haptic") { session.sendHaptic() }
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        DisclosureGroup(isExpanded: $showDiagnostics) {
            VStack(alignment: .leading, spacing: 6) {
                row("Input events", "\(session.inputEventCount)")
                row("Accessibility", session.pointer.isTrusted ? "granted" : "denied")

                ForEach(sensorRows, id: \.0) { name, value in
                    row(name, value)
                }
            }
            .padding(.top, 8)
        } label: {
            Text("Diagnostics")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private var sensorRows: [(String, String)] {
        session.latestSensor
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { kind, event in
                let name = kind == .accelerometer ? "Accelerometer" : "Gyroscope"
                let values = event.values
                    .map { String(format: "%+.2f", $0) }
                    .joined(separator: "  ")
                return (name, values)
            }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    // MARK: - Chrome

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .tracking(0.5)
    }

    private var footer: some View {
        HStack {
            Text("PUL Device")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Text("adb · 127.0.0.1:\(String(ADBLoopbackTransport.defaultPort))")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}
