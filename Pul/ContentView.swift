//
//  ContentView.swift
//  Pul
//
//  M0 — Connection status UI
//  M1 — Protocol info display
//  M3 — Phone screen rendering
//

import SwiftUI

struct ContentView: View {
    @State private var connection = StreamConnection()

    var body: some View {
        VStack(spacing: 0) {
            // Phone screen (M3) — visible when connected and renderer is ready
            if let renderer = connection.renderer,
               connection.state == .connected
            {
                PhoneScreenView(renderer: renderer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            }

            Divider()

            // Status bar — always visible
            HStack(spacing: 16) {
                // Connection status dot + label
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(connection.state.rawValue)
                        .font(.system(.caption, design: .default))
                }

                // Protocol diagnostics (compact)
                if let device = connection.deviceName {
                    Text(device)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let codec = connection.codecName, connection.videoWidth > 0 {
                    Text("\(codec) \(connection.videoWidth)×\(connection.videoHeight)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if connection.decodedFrameCount > 0 {
                    Text("\(connection.decodedFrameCount) frames")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                // Bytes received
                if connection.bytesReceived > 0 {
                    Text(formatBytes(connection.bytesReceived))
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

            // Error message
            if let error = connection.errorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
        .frame(minWidth: 360, idealWidth: 420, minHeight: 400, idealHeight: 910)
    }

    // MARK: - Helpers

    private var isConnected: Bool {
        connection.state == .connected || connection.state == .connecting
    }

    private var statusColor: Color {
        switch connection.state {
        case .disconnected: .gray
        case .connecting:   .orange
        case .connected:    .green
        case .failed:       .red
        }
    }

    private func toggleConnection() {
        if isConnected {
            connection.disconnect()
        } else {
            connection.connect()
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
