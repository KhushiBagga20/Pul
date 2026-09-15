//
//  ADB.swift
//  PULLink
//
//  Everything PUL Link does to the phone goes through the user's own adb.
//
//  WHY WIRELESS DEBUGGING, AND NOT `adb tcpip 5555`
//
//  `adb tcpip` is lost on every reboot and can only be re-armed over USB,
//  which is the single biggest reason wireless "doesn't work" in practice.
//  Android 11+ Wireless debugging instead keeps its pairing across reboots,
//  and the phone apps can switch it back on themselves (they hold
//  WRITE_SECURE_SETTINGS, which this file grants over adb the first time a
//  link succeeds). Its port is random, so it is found the way Android
//  Studio finds it: adb's own mDNS browser, matched against the address the
//  PUL Link request arrived from.
//
//  `adb tcpip 5555` is still tried as a fallback, so existing setups keep
//  working unchanged.
//
//  All methods block. Call them off the main actor.
//

import Foundation
import Darwin

nonisolated struct ADB: Sendable {

    let path: String

    /// The same adb the user runs in Terminal, in preference order. Two adb
    /// binaries of different versions kill each other's server on every
    /// call, so matching the Terminal's `adb` matters more than using the
    /// newest one.
    static func locate() -> ADB? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "\(home)/Library/Android/sdk/platform-tools/adb",
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return ADB(path: candidate)
        }
        return nil
    }

    // MARK: - Running

    struct Output: Sendable {
        let status: Int32
        let stdout: String
        let stderr: String
        var ok: Bool { status == 0 }
    }

    /// Run adb to completion, capturing output.
    ///
    /// Output is collected with readability handlers rather than
    /// readDataToEndOfFile(): if this call happens to spawn the adb server,
    /// the daemon can inherit the pipe and hold it open forever, and a
    /// blocking read would never see EOF.
    @discardableResult
    func run(_ arguments: [String], timeout: TimeInterval = 20) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let buffer = OutputBuffer()
        // An empty read is EOF; the handler would otherwise be re-invoked
        // with empty data in a tight loop.
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { buffer.appendOut(data) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { buffer.appendErr(data) }
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            return Output(status: -1, stdout: "", stderr: error.localizedDescription)
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
        }

        // Let the last buffered chunk land before detaching the handlers.
        Thread.sleep(forTimeInterval: 0.05)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        buffer.appendOut(outPipe.fileHandleForReading.availableDataNonBlocking())
        buffer.appendErr(errPipe.fileHandleForReading.availableDataNonBlocking())

        let status = process.isRunning ? -1 : process.terminationStatus
        return Output(status: status, stdout: buffer.stdout, stderr: buffer.stderr)
    }

    /// Start the adb server detached from any pipe, so later calls never
    /// spawn it with our pipes attached.
    func startServer() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["start-server"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    func shell(_ serial: String, _ command: String, timeout: TimeInterval = 20) -> Output {
        run(["-s", serial, "shell", command], timeout: timeout)
    }

    // MARK: - Devices

    struct Device: Sendable, Equatable {
        let serial: String
        let state: String   // "device", "offline", "unauthorized", …
    }

    func devices() -> [Device] {
        run(["devices"], timeout: 10).stdout
            .split(separator: "\n")
            .dropFirst()   // "List of devices attached"
            .compactMap { line in
                let fields = line.split(separator: "\t")
                guard fields.count >= 2 else { return nil }
                return Device(serial: String(fields[0]), state: String(fields[1]))
            }
    }

    struct MDNSService: Sendable, Equatable {
        let instance: String
        let type: String
        let host: String
        let port: Int
    }

    /// `adb mdns services` prints `instance<TAB>type<TAB>host:port`.
    func mdnsServices() -> [MDNSService] {
        run(["mdns", "services"], timeout: 10).stdout
            .split(separator: "\n")
            .compactMap { line in
                let fields = line.split(separator: "\t").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                guard fields.count >= 3,
                      let colon = fields[2].lastIndex(of: ":"),
                      let port = Int(fields[2][fields[2].index(after: colon)...])
                else { return nil }
                let type = fields[1].hasSuffix(".") ? String(fields[1].dropLast()) : fields[1]
                return MDNSService(instance: fields[0], type: type,
                                   host: String(fields[2][..<colon]), port: port)
            }
    }

    /// `adb connect` exits 0 on failure too, so success is read from the text.
    func connect(_ target: String) -> Bool {
        let out = run(["connect", target], timeout: 12)
        let text = (out.stdout + out.stderr).lowercased()
        return text.contains("connected to") && !text.contains("failed")
    }

    func disconnect(_ target: String) {
        run(["disconnect", target], timeout: 5)
    }

    func state(_ serial: String) -> String {
        run(["-s", serial, "get-state"], timeout: 8).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Finding the phone

    enum Resolution: Sendable {
        case online(serial: String)
        case unauthorized
        case unreachable
    }

    /// Find or establish an adb transport for the phone at `ip`.
    ///
    /// Polls until `deadline`, because the phone may have switched Wireless
    /// debugging on a moment ago and its mDNS advertisement takes a second
    /// or two to appear.
    func resolve(ip: String, within deadline: TimeInterval) -> Resolution {
        let end = Date().addingTimeInterval(deadline)
        var sawUnauthorized = false

        repeat {
            let attached = devices()

            // 1. Already attached by address.
            for device in attached where Self.host(ofSerial: device.serial) == ip {
                switch device.state {
                case "device":       return .online(serial: device.serial)
                case "unauthorized": sawUnauthorized = true
                default:
                    // A stale "offline" entry shadows a fresh connect.
                    disconnect(device.serial)
                }
            }

            // 2. Wireless debugging, found by mDNS.
            let services = mdnsServices().filter {
                $0.type == "_adb-tls-connect._tcp" && $0.host == ip
            }
            for service in services {
                // adb auto-connects paired devices under their mDNS name.
                let mdnsSerial = "\(service.instance)._adb-tls-connect._tcp"
                if let device = attached.first(where: { $0.serial == mdnsSerial }) {
                    if device.state == "device" { return .online(serial: mdnsSerial) }
                    if device.state == "unauthorized" { sawUnauthorized = true }
                }

                let target = "\(ip):\(service.port)"
                if connect(target) {
                    switch state(target) {
                    case "device": return .online(serial: target)
                    case "unauthorized": sawUnauthorized = true
                    default: break
                    }
                }
            }

            // 3. Legacy `adb tcpip 5555`.
            if Self.portOpen(host: ip, port: 5555, timeout: 0.8), connect("\(ip):5555") {
                switch state("\(ip):5555") {
                case "device": return .online(serial: "\(ip):5555")
                case "unauthorized": sawUnauthorized = true
                default: break
                }
            }

            Thread.sleep(forTimeInterval: 1)
        } while Date() < end

        return sawUnauthorized ? .unauthorized : .unreachable
    }

    /// The host part of an `ip:port` serial, or nil for USB / mDNS serials.
    static func host(ofSerial serial: String) -> String? {
        guard let colon = serial.lastIndex(of: ":"),
              Int(serial[serial.index(after: colon)...]) != nil
        else { return nil }
        return String(serial[..<colon])
    }

    /// Lets the phone apps keep Wireless debugging switched on by themselves.
    /// Harmless if an app is not installed — `pm grant` just fails.
    func grantSecureSettings(_ serial: String) {
        for package in ["com.khushi.pul", "com.khushi.puldevice"] {
            _ = shell(serial, "pm grant \(package) android.permission.WRITE_SECURE_SETTINGS", timeout: 10)
        }
    }

    // MARK: - Wireless debugging pairing (QR)

    /// Wait for the phone to advertise the pairing service named in the QR
    /// code, then pair with it. This is the flow Android Studio uses:
    /// the QR is `WIFI:T:ADB;S:<name>;P:<password>;;`.
    func pairByQR(name: String, password: String, within deadline: TimeInterval,
                  isCancelled: @Sendable () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(deadline)
        repeat {
            if isCancelled() { return false }
            if let service = mdnsServices().first(where: {
                $0.type == "_adb-tls-pairing._tcp" && $0.instance == name
            }) {
                let out = run(["pair", "\(service.host):\(service.port)", password], timeout: 20)
                return (out.stdout + out.stderr).lowercased().contains("successfully paired")
            }
            Thread.sleep(forTimeInterval: 1)
        } while Date() < end
        return false
    }

    // MARK: - Helpers

    /// A bounded TCP connect. `adb connect` against a host that is not
    /// answering sits on the kernel's ~75 s timeout; this costs < 1 s.
    static func portOpen(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return false }

        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
        return error == 0
    }
}

/// Thread-safe accumulation for the two pipe handlers.
nonisolated private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func appendOut(_ data: Data) { lock.lock(); out.append(data); lock.unlock() }
    func appendErr(_ data: Data) { lock.lock(); err.append(data); lock.unlock() }

    var stdout: String { lock.lock(); defer { lock.unlock() }; return String(decoding: out, as: UTF8.self) }
    var stderr: String { lock.lock(); defer { lock.unlock() }; return String(decoding: err, as: UTF8.self) }
}

nonisolated private extension FileHandle {
    /// Whatever is already buffered, without blocking for more.
    func availableDataNonBlocking() -> Data {
        let fd = fileDescriptor
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            data.append(chunk, count: n)
        }
        return data
    }
}
