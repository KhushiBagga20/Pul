//
//  PairingView.swift
//  PULLink
//
//  First-time setup, in the order it has to happen:
//
//    1. Wireless debugging — lets this Mac's adb reach the phone at all.
//       Once per phone; survives reboots.
//    2. PUL Link code — lets the phone apps ask this Mac to start things.
//       Once per phone app.
//

import SwiftUI
import CoreImage.CIFilterBuiltins
import Combine

struct PairingView: View {
    let controller: LinkController

    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            wirelessDebuggingStep
            Divider()
            codeStep
        }
        .padding(22)
        .frame(width: 400)
        .onAppear { controller.store.beginPairing() }
        .onDisappear {
            controller.store.endPairing()
            controller.cancelWirelessPairing()
        }
        .onReceive(tick) { now = $0 }
    }

    // MARK: - Step 1

    private var wirelessDebuggingStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("1  Wireless debugging", systemImage: "wifi")
                .font(.system(size: 13, weight: .semibold))

            Text("Once per phone. On the phone: Settings → Developer options → Wireless debugging → Pair device with QR code. Skip this if the phone already works with adb over Wi-Fi.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            switch controller.wirelessPairing {
            case .idle:
                Button("Show QR Code") { controller.beginWirelessPairing() }
                    .controlSize(.small)

            case .waiting(let qr):
                HStack(alignment: .center, spacing: 14) {
                    if let image = Self.qrImage(qr) {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 150, height: 150)
                            .background(Color.white)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for the phone to scan…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Button("Cancel") { controller.cancelWirelessPairing() }
                            .controlSize(.small)
                    }
                }

            case .paired:
                Label("Paired. This phone can now be reached over Wi-Fi.", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)

            case .failed(let message):
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Button("Try Again") { controller.beginWirelessPairing() }
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Step 2

    private var codeStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("2  Pair the phone apps", systemImage: "lock.iphone")
                .font(.system(size: 13, weight: .semibold))

            Text("Open PUL or PUL Device on the phone and enter this code. Both apps can use the same code while this window is open.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if controller.store.isPairing, let code = controller.store.activeCode,
               let expiry = controller.store.codeExpiry {
                HStack(alignment: .firstTextBaseline) {
                    Text(Self.spaced(code))
                        .font(.system(size: 34, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Text("\(max(0, Int(expiry.timeIntervalSince(now))))s")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Text("Code expired.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("New Code") { controller.store.beginPairing() }
                        .controlSize(.small)
                }
            }

            ForEach(controller.store.pairedThisWindow) { device in
                Label("Paired \(device.displayName)", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }
        }
    }

    // MARK: - Helpers

    private static func spaced(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    private static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            return nil
        }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
