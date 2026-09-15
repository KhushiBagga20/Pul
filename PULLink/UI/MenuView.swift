//
//  MenuView.swift
//  PULLink
//
//  The menu-bar panel: is PUL Link ready, what just happened, which phones
//  are trusted.
//

import SwiftUI

struct MenuView: View {
    let controller: LinkController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !controller.events.isEmpty {
                Divider()
                activity
            }

            Divider()
            phones

            Divider()
            options

            Divider()
            HStack {
                Button("Pair a Phone…") {
                    openWindow(id: "pair")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 320)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(controller.isHealthy ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text("PUL Link")
                    .font(.system(size: 13, weight: .semibold))
                Text(controller.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(controller.events.prefix(4)) { event in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(event.date, style: .time)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Text(event.text)
                        .font(.system(size: 11))
                        .foregroundStyle(event.isError ? Color.red : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var phones: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paired phone apps")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            if controller.store.devices.isEmpty {
                Text("None yet. Choose Pair a Phone… to start.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            ForEach(controller.store.devices) { device in
                HStack {
                    Text(device.displayName)
                        .font(.system(size: 12))
                    Spacer()
                    Button {
                        controller.store.forget(device)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Forget this phone app")
                }
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Low-latency mirroring", isOn: Binding(
                get: { controller.lowLatency },
                set: { controller.lowLatency = $0 }))
                .help("1024 px at 4 Mbps. Fewer pixels matter more than bitrate on Wi-Fi.")
            Toggle("Open at login", isOn: Binding(
                get: { controller.openAtLogin },
                set: { controller.openAtLogin = $0 }))
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .font(.system(size: 12))
    }
}
