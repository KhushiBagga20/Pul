//
//  ScrcpyLauncher.swift
//  PULLink
//
//  Runs scrcpy-server on the phone for PUL — the same launch that
//  scripts/start-server.sh performs, without needing a terminal.
//
//  SUPERVISION
//
//  scrcpy's server is one-shot by design: it exits when its client
//  disconnects. PUL auto-reconnects, so the server is relaunched whenever it
//  exits — but only while PUL is still open on the Mac and the phone is
//  still attached. Quitting PUL is what ends the session; there is no
//  orphaned server waiting on the phone afterwards.
//
//  Arguments are pinned to scrcpy v4.1 and must stay in step with
//  scripts/start-server.sh and with PUL's audioEnabled (the server accepts
//  video → audio → control in a fixed order).
//

import Foundation
import CryptoKit

@Observable
final class ScrcpyLauncher {

    nonisolated static let version = "4.1"
    nonisolated static let expectedSHA256 = "deacb991ed2509715160ffdc7907e47b4160eb30d1566217e9047fd5b8850cae"
    nonisolated static let devicePath = "/data/local/tmp/scrcpy-server.jar"
    nonisolated static let localPort = 27183

    /// Serial the server is running against, if any.
    private(set) var serial: String?
    var isRunning: Bool { process != nil }

    /// Polled when the server exits; relaunch only while this is true.
    var shouldKeepAlive: () -> Bool = { false }
    /// Reported when supervision gives up.
    var onStopped: ((String) -> Void)?

    private var process: Process?
    private var adb: ADB?
    private var lowLatency = false
    private var stopRequested = false
    private var rapidExits = 0
    private var launchedAt = Date.distantPast

    // MARK: - Public

    /// Push, forward and launch. Calls `completion` once the server reports
    /// it is up (or fails). A server already running for this serial is
    /// left alone, so a second wake cannot interrupt live mirroring.
    func start(adb: ADB, serial: String, lowLatency: Bool,
               completion: @escaping (Result<Void, LinkError>) -> Void) {
        if process != nil, self.serial == serial {
            completion(.success(()))
            return
        }
        stop()

        self.adb = adb
        self.serial = serial
        self.lowLatency = lowLatency
        stopRequested = false
        rapidExits = 0

        launch(completion: completion)
    }

    func stop() {
        stopRequested = true
        process?.terminate()
        process = nil
        serial = nil
    }

    // MARK: - Launch

    private func launch(completion: ((Result<Void, LinkError>) -> Void)?) {
        guard let adb, let serial else { return }
        let lowLatency = self.lowLatency

        Task.detached {
            let prepared = Self.prepare(adb: adb, serial: serial)
            await MainActor.run {
                switch prepared {
                case .failure(let error):
                    self.process = nil
                    completion?(.failure(error))
                case .success:
                    guard !self.stopRequested, self.serial == serial else { return }
                    self.spawn(adb: adb, serial: serial, lowLatency: lowLatency, completion: completion)
                }
            }
        }
    }

    /// Verify the bundled jar, push it, and arm the forward. Blocking.
    nonisolated private static func prepare(adb: ADB, serial: String) -> Result<Void, LinkError> {
        guard let jar = Bundle.main.url(forResource: "scrcpy-server-v\(version)", withExtension: nil),
              let bytes = try? Data(contentsOf: jar)
        else {
            return .failure(.serverFailed("scrcpy-server is missing from the PUL Link app bundle"))
        }

        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA256 else {
            return .failure(.serverFailed("scrcpy-server checksum mismatch"))
        }

        let push = adb.run(["-s", serial, "push", jar.path, devicePath], timeout: 30)
        guard push.ok else {
            return .failure(.adbFailed(push.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        // The forward is bound to one transport and dies with it, so it is
        // re-armed on every launch.
        let forward = adb.run(["-s", serial, "forward", "tcp:\(localPort)", "localabstract:scrcpy"], timeout: 10)
        guard forward.ok else {
            return .failure(.adbFailed(forward.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return .success(())
    }

    private func spawn(adb: ADB, serial: String, lowLatency: Bool,
                       completion: ((Result<Void, LinkError>) -> Void)?) {
        // Low latency mirrors start-server.sh --low-latency: fewer pixels
        // helps far more on Wi-Fi than a lower bitrate.
        let maxSize = lowLatency ? 1024 : 1920
        let bitRate = lowLatency ? 4_000_000 : 2_000_000

        let command = [
            "CLASSPATH=\(Self.devicePath)",
            "app_process / com.genymobile.scrcpy.Server \(Self.version)",
            "log_level=info",
            "audio=true",
            "audio_codec=raw",
            "control=true",
            "tunnel_forward=true",
            "video_bit_rate=\(bitRate)",
            "max_size=\(maxSize)",
            "max_fps=60",
            "stay_awake=true",
        ].joined(separator: " ")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb.path)
        process.arguments = ["-s", serial, "shell", command]
        process.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        var pending = completion
        func finish(_ result: Result<Void, LinkError>) {
            pending?(result)
            pending = nil
        }

        // The server logs "Device: …" once its socket is listening.
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            NSLog("PUL Link scrcpy: %@", text.trimmingCharacters(in: .whitespacesAndNewlines))
            if text.contains("Device:") {
                Task { @MainActor in
                    guard self?.process === process else { return }
                    finish(.success(()))
                }
            }
        }

        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in
                guard let self, self.process === finished else { return }
                self.process = nil
                finish(.failure(.serverFailed("it exited with status \(status)")))
                self.handleExit()
            }
        }

        do {
            try process.run()
        } catch {
            finish(.failure(.serverFailed(error.localizedDescription)))
            return
        }

        self.process = process
        launchedAt = Date()

        // Some builds log nothing at info level before the first client.
        // A server still alive after a few seconds is listening.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard self?.process === process else { return }
            finish(.success(()))
        }
    }

    private func handleExit() {
        guard !stopRequested, let adb, let serial else { return }

        // Three exits within two seconds of launching is a server that
        // cannot start, not a client that went away. Stop hammering it.
        rapidExits = Date().timeIntervalSince(launchedAt) < 2 ? rapidExits + 1 : 0
        guard rapidExits < 3 else {
            self.serial = nil
            onStopped?("The mirroring server kept exiting on start.")
            return
        }

        guard shouldKeepAlive() else {
            self.serial = nil
            onStopped?("PUL closed — mirroring server stopped.")
            return
        }

        Task.detached {
            let attached = adb.state(serial) == "device"
            try? await Task.sleep(for: .seconds(1))
            await MainActor.run {
                guard !self.stopRequested, self.serial == serial else { return }
                if attached {
                    self.launch(completion: nil)
                } else {
                    self.serial = nil
                    self.onStopped?("Phone disconnected — mirroring server stopped.")
                }
            }
        }
    }
}
