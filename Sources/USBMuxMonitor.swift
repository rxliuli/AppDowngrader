import Darwin
import Foundation

/// Event-driven iOS USB device attach/detach monitor talking directly to `/var/run/usbmuxd`.
///
/// Replaces the 15-second `go-ios list` polling loop with 0ms event notifications and zero
/// periodic child-process spawns. Automatically reconnects if usbmuxd restarts.
final class USBMuxMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.rxliuli.AppDowngrader.usbmux", qos: .utility)
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let currentFd = fd
        fd = -1
        lock.unlock()
        if currentFd >= 0 {
            shutdown(currentFd, SHUT_RDWR)
            close(currentFd)
        }
    }

    deinit {
        stop()
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func runLoop() {
        var backoffSeconds: UInt32 = 1
        while !isStopped() {
            if let sock = connectAndListen() {
                backoffSeconds = 1
                readEvents(from: sock)
                lock.lock()
                if fd == sock { fd = -1 }
                lock.unlock()
                close(sock)
            }
            if isStopped() { break }
            sleep(backoffSeconds)
            backoffSeconds = min(backoffSeconds * 2, 10)
        }
    }

    private func connectAndListen() -> Int32? {
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = "/var/run/usbmuxd"
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = path.withCString { cstr in
            strlcpy(&addr.sun_path.0, cstr, maxLen)
        }

        let addrLen = socklen_t(MemoryLayout.size(ofValue: addr))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sock, sockPtr, addrLen)
            }
        }
        guard res == 0 else {
            close(sock)
            return nil
        }

        lock.lock()
        if stopped {
            lock.unlock()
            close(sock)
            return nil
        }
        fd = sock
        lock.unlock()

        // Send usbmuxd v1 plist Listen request
        let dict: [String: Any] = [
            "MessageType": "Listen",
            "ClientVersionString": "AppDowngrader",
            "ProgName": "AppDowngrader",
        ]
        guard let payload = try? PropertyListSerialization.data(
            fromPropertyList: dict, format: .xml, options: 0
        ) else {
            close(sock)
            return nil
        }

        var header = Data(capacity: 16)
        let totalLen = UInt32(16 + payload.count).littleEndian
        let version = UInt32(1).littleEndian
        let msgType = UInt32(8).littleEndian // kMessageTypePlist
        let tag = UInt32(1).littleEndian
        withUnsafeBytes(of: totalLen) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: version) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: msgType) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: tag) { header.append(contentsOf: $0) }

        let frame = header + payload
        guard writeAll(sock, frame) else {
            close(sock)
            return nil
        }

        return sock
    }

    private func readEvents(from sock: Int32) {
        var didReceiveInitialAck = false
        while !isStopped() {
            guard let header = readExact(sock, count: 16) else { return }
            let totalLen = header.withUnsafeBytes { ptr -> UInt32 in
                UInt32(littleEndian: ptr.load(fromByteOffset: 0, as: UInt32.self))
            }
            guard totalLen >= 16, totalLen <= 1_048_576 else { return }
            let payloadLen = Int(totalLen - 16)
            guard let payload = readExact(sock, count: payloadLen) else { return }

            guard let plist = try? PropertyListSerialization.propertyList(
                from: payload, options: [], format: nil
            ) as? [String: Any],
                  let msgType = plist["MessageType"] as? String else {
                continue
            }

            if msgType == "Result" {
                didReceiveInitialAck = true
                continue
            }

            if msgType == "Attached" || msgType == "Detached" {
                // Skip initial burst of already-connected devices right after Listen ack?
                // Even if an extra refresh triggers once at startup, debouncing handles it cleanly.
                if didReceiveInitialAck {
                    onChange()
                }
            }
        }
    }

    /// Fast 1ms query against `/var/run/usbmuxd` (`ListDevices`) returning each connected
    /// UDID's transport (`"USB"` preferred over `"Wi-Fi"` when both exist).
    static func connectionTypes() -> [String: String] {
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return [:] }
        defer { close(sock) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = "/var/run/usbmuxd"
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = path.withCString { cstr in
            strlcpy(&addr.sun_path.0, cstr, maxLen)
        }
        let addrLen = socklen_t(MemoryLayout.size(ofValue: addr))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sock, sockPtr, addrLen)
            }
        }
        guard res == 0 else { return [:] }

        let req: [String: Any] = [
            "MessageType": "ListDevices",
            "ClientVersionString": "AppDowngrader",
            "ProgName": "AppDowngrader",
        ]
        guard let payload = try? PropertyListSerialization.data(
            fromPropertyList: req, format: .xml, options: 0
        ) else { return [:] }

        var header = Data(capacity: 16)
        let totalLen = UInt32(16 + payload.count).littleEndian
        let version = UInt32(1).littleEndian
        let msgType = UInt32(8).littleEndian
        let tag = UInt32(2).littleEndian
        withUnsafeBytes(of: totalLen) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: version) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: msgType) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: tag) { header.append(contentsOf: $0) }

        guard writeAllStatic(sock, header + payload),
              let respHdr = readExactStatic(sock, count: 16) else { return [:] }
        let respTotal = respHdr.withUnsafeBytes {
            UInt32(littleEndian: $0.load(fromByteOffset: 0, as: UInt32.self))
        }
        guard respTotal >= 16, respTotal <= 1_048_576,
              let respPayload = readExactStatic(sock, count: Int(respTotal - 16)),
              let plist = try? PropertyListSerialization.propertyList(
                from: respPayload, options: [], format: nil
              ) as? [String: Any],
              let list = plist["DeviceList"] as? [[String: Any]] else {
            return [:]
        }

        var result: [String: String] = [:]
        for entry in list {
            guard let props = entry["Properties"] as? [String: Any],
                  let udid = props["SerialNumber"] as? String,
                  let connType = props["ConnectionType"] as? String else { continue }
            let label = connType == "USB" ? "USB" : "Wi-Fi"
            if result[udid] != "USB" {
                result[udid] = label
            }
        }
        return result
    }

    private static func writeAllStatic(_ sock: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(sock, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func readExactStatic(_ sock: Int32, count: Int) -> Data? {
        if count == 0 { return Data() }
        var buf = Data(count: count)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            while got < count {
                let n = Darwin.recv(sock, base.advanced(by: got), count - got, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                got += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private func writeAll(_ sock: Int32, _ data: Data) -> Bool {
        Self.writeAllStatic(sock, data)
    }

    private func readExact(_ sock: Int32, count: Int) -> Data? {
        Self.readExactStatic(sock, count: count)
    }
}
