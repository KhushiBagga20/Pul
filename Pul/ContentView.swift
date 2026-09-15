//
//  ContentView.swift
//  Pul
//
//  M0 — Connection status UI
//  M1 — Protocol info display
//  M3 — Phone screen rendering
//  M5.0 — Coordinator + control channel status
//  M5.1 — Cursor/keyboard control + navigation bar
//

import SwiftUI
import AppKit

struct ContentView: View {
    @State private var coordinator = ConnectionCoordinator()

    /// Convenience accessors into the coordinator's stream connection.
    private var stream: StreamConnection { coordinator.stream }
    private var control: ControlConnection { coordinator.control }

    var body: some View {
        VStack(spacing: 0) {
            // Phone screen (M3) — visible when connected and renderer is ready
            if let renderer = stream.renderer,
               stream.state == .connected
            {
                PhoneScreenView(renderer: renderer, input: coordinator.input)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)

                Divider()

                // Navigation bar (M5.1) — the three Android system keys.
                navigationBar
            }

            Divider()

            // Status bar — always visible
            HStack(spacing: 16) {
                // Video connection status dot + label
                HStack(spacing: 6) {
                    Circle()
                        .fill(videoStatusColor)
                        .frame(width: 8, height: 8)
                    Text(coordinator.isReconnecting
                         ? "Reconnecting… (\(coordinator.reconnectAttempt))"
                         : stream.state.rawValue)
                        .font(.system(.caption, design: .default))
                }

                // Control connection status (M5.0)
                HStack(spacing: 4) {
                    Circle()
                        .fill(controlStatusColor)
                        .frame(width: 6, height: 6)
                    Text("Ctrl")
                        .font(.system(.caption2, design: .default))
                        .foregroundStyle(.secondary)
                }

                // Protocol diagnostics (compact)
                if let device = stream.deviceName {
                    Text(device)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let codec = stream.codecName, stream.videoWidth > 0 {
                    Text("\(codec) \(stream.videoWidth)×\(stream.videoHeight)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if stream.decodedFrameCount > 0 {
                    Text("\(stream.decodedFrameCount) frames")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                // Bytes received
                if stream.bytesReceived > 0 {
                    Text(formatBytes(stream.bytesReceived))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                // Connect / Disconnect button
                Button(action: toggleConnection) {
                    Text(isConnected ? "Disconnect" : "Connect")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            // Error messages
            if let error = stream.errorMessage {
                Text("Video: \(error)")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
            if let error = control.errorMessage {
                Text("Control: \(error)")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
        }
        .frame(minWidth: 360, idealWidth: 420, minHeight: 400, idealHeight: 910)
        // PUL Link opens pul://connect when PUL is opened on the phone.
        // Route it to this window rather than letting SwiftUI open another.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL(perform: handleLinkURL)
    }

    // MARK: - PUL Link

    /// pul://connect — the phone asked for mirroring and PUL Link has the
    /// server up. Already connected (or retrying) is left alone, so a
    /// second tap on the phone cannot interrupt a live session.
    private func handleLinkURL(_ url: URL) {
        guard url.scheme == "pul" else { return }
        switch url.host {
        case "connect":
            if !isConnected { coordinator.connect() }
        case "disconnect":
            if isConnected { coordinator.disconnect() }
        default:
            break
        }
    }

    // MARK: - Navigation Bar (M5.1)

    /// Android's three system keys. Disabled until the control channel is up,
    /// so a press cannot be silently dropped.
    private var navigationBar: some View {
        HStack(spacing: 28) {
            Button(action: { coordinator.input.pressBack() }) {
                Image(systemName: "chevron.backward")
            }
            .help("Back (or right-click the screen)")

            Button(action: { coordinator.input.pressHome() }) {
                Image(systemName: "circle")
            }
            .help("Home (or middle-click the screen)")

            Button(action: { coordinator.input.pressRecents() }) {
                Image(systemName: "square")
            }
            .help("Recent apps")

            Divider().frame(height: 12)

            Button(action: pasteMacClipboardToPhone) {
                Image(systemName: "doc.on.clipboard")
            }
            .help("Paste Mac clipboard into the phone (⌘V over the screen)")

            Button(action: { coordinator.input.toggleDisplayPower() }) {
                Image(systemName: coordinator.input.isDisplayOn
                      ? "iphone" : "iphone.slash")
            }
            .help(coordinator.input.isDisplayOn
                  ? "Turn the phone's screen off (mirroring keeps working)"
                  : "Turn the phone's screen back on")
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(isControlReady ? Color.primary : Color.secondary.opacity(0.4))
        .disabled(!isControlReady)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    // MARK: - Clipboard (M6.3)

    /// Send the Mac's clipboard to the phone and paste it into the focused
    /// field. SET_CLIPBOARD is used rather than INJECT_TEXT because the
    /// latter is capped at 300 bytes and arrives as synthetic keystrokes.
    private func pasteMacClipboardToPhone() {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty else { return }
        coordinator.input.sendClipboard(text, paste: true)
    }

    // MARK: - Helpers

    /// True once the control socket is connected and input will land.
    private var isControlReady: Bool {
        control.state == .connected
    }

    private var isConnected: Bool {
        stream.state == .connected
            || stream.state == .connecting
            || coordinator.isReconnecting
    }

    private var videoStatusColor: Color {
        // Amber while retrying, so a dropped link reads as "working on it"
        // rather than "dead".
        if coordinator.isReconnecting { return .orange }

        switch stream.state {
        case .disconnected: return .gray
        case .connecting:   return .orange
        case .connected:    return .green
        case .failed:       return .red
        }
    }

    private var controlStatusColor: Color {
        switch control.state {
        case .disconnected: .gray
        case .connecting:   .orange
        case .connected:    .green
        case .failed:       .red
        }
    }

    private func toggleConnection() {
        if isConnected {
            coordinator.disconnect()
        } else {
            coordinator.connect()
        }
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024)
        } else {
            return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
        }
    }
}

#Preview {
    ContentView()
}
