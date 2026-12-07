import Foundation

/// Persistent NDJSON RPC client backed by a single long-lived `ipatool rpc` process.
///
/// Keeping one process warm avoids repeating Unicorn VM / ModernADI / 175MB Apple asset /
/// Keychain / URL bag cold starts on every request (typically 50x-200x faster).
actor IPAToolRPC {
    static let shared = IPAToolRPC()

    struct RPCError: LocalizedError {
        let code: String
        let message: String

        var errorDescription: String? { message }
    }

    private struct Envelope: Decodable {
        let id: Int64
        let result: AnyCodableValue?
        let error: ErrorPayload?

        struct ErrorPayload: Decodable {
            let code: String
            let message: String
        }
    }

    private struct RawEnvelope {
        let id: Int64
        let resultData: Data?
        let error: RPCError?
    }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var nextId: Int64 = 0
    private var pending: [Int64: CheckedContinuation<Data, Error>] = [:]
    private var readBuffer = Data()
    private var isStopping = false
    private var warmupTask: Task<Void, Never>?

    // Track active PID for synchronous cleanup on app termination.
    private static let pidLock = NSLock()
    private static var activeProcess: Process?

    static func terminateSync() {
        pidLock.lock()
        let proc = activeProcess
        activeProcess = nil
        pidLock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    /// Background warmup right after launch so ModernADI, assets and URL bag are already
    /// hot by the time the user clicks an app.
    func warmupInBackground() {
        guard warmupTask == nil else { return }
        warmupTask = Task { [weak self] in
            guard let self else { return }
            do {
                let _: EmptyResult = try await self.call(method: "warmup", timeout: 120)
                Logger.shared.info("ipatool daemon warmed up")
            } catch {
                Logger.shared.warn("ipatool warmup skipped/failed: \(error.localizedDescription)")
            }
            await self.clearWarmupTask()
        }
    }

    private func clearWarmupTask() {
        warmupTask = nil
    }

    func restart() {
        tearDown(with: RPCError(code: "restarted", message: "ipatool daemon restarted"))
    }

    func call<Result: Decodable>(
        method: String,
        params: [String: Any]? = nil,
        timeout: TimeInterval = 60
    ) async throws -> Result {
        let data = try await callRaw(method: method, params: params, timeout: timeout)
        return try JSONDecoder().decode(Result.self, from: data)
    }

    func callRaw(
        method: String,
        params: [String: Any]? = nil,
        timeout: TimeInterval = 60
    ) async throws -> Data {
        try ensureStarted()
        nextId += 1
        let reqId = nextId

        var payload: [String: Any] = ["id": reqId, "method": method]
        if let params {
            payload["params"] = params
        }
        let lineData = try JSONSerialization.data(withJSONObject: payload) + Data([0x0A])

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[reqId] = continuation

                do {
                    try writeLine(lineData)
                } catch {
                    pending.removeValue(forKey: reqId)
                    continuation.resume(throwing: error)
                    return
                }

                if timeout > 0 {
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(timeout))
                        await self?.timeoutRequest(id: reqId, timeout: timeout)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelRequest(id: reqId)
            }
        }
    }

    // MARK: - Process Lifecycle

    private func ensureStarted() throws {
        if let process, process.isRunning {
            return
        }
        guard let executable = Shell.bundledToolURL("ipatool") else {
            throw Shell.ShellError.notBundled("ipatool")
        }

        let proc = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        proc.executableURL = executable
        proc.arguments = ["rpc"]
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        proc.environment = Shell.childEnvironment()

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stderrHandle = stderrPipe.fileHandleForReading
        self.readBuffer.removeAll(keepingCapacity: true)
        self.isStopping = false

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { [weak self] in
                await self?.handleStdoutChunk(chunk)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                Logger.shared.info("[ipatool-rpc] \(text)")
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            Task { [weak self] in
                await self?.handleTermination(status: terminated.terminationStatus, pid: terminated.processIdentifier)
            }
        }

        try proc.run()
        Self.pidLock.lock()
        Self.activeProcess = proc
        Self.pidLock.unlock()
        Logger.shared.info("Started persistent ipatool rpc daemon (pid=\(proc.processIdentifier))")
    }

    private func writeLine(_ data: Data) throws {
        guard let stdinHandle else {
            throw RPCError(code: "not_running", message: "ipatool daemon is not running")
        }
        try stdinHandle.write(contentsOf: data)
    }

    private func handleStdoutChunk(_ chunk: Data) {
        readBuffer.append(chunk)
        while let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.subdata(in: readBuffer.startIndex..<newlineIndex)
            readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
            guard !lineData.isEmpty else { continue }
            dispatchLine(lineData)
        }
    }

    private func dispatchLine(_ lineData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let rawId = obj["id"] as? NSNumber else {
            return
        }
        let id = rawId.int64Value
        guard id != 0, let continuation = pending.removeValue(forKey: id) else {
            return
        }

        if let errDict = obj["error"] as? [String: Any] {
            let code = errDict["code"] as? String ?? "error"
            let message = errDict["message"] as? String ?? "ipatool rpc error"
            continuation.resume(throwing: RPCError(code: code, message: message))
            return
        }

        if let resultObj = obj["result"],
           let resultData = try? JSONSerialization.data(withJSONObject: resultObj) {
            continuation.resume(returning: resultData)
        } else {
            continuation.resume(returning: Data("{}".utf8))
        }
    }

    private func cancelRequest(id: Int64) {
        if let continuation = pending.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
        if let process, process.isRunning {
            let msg: [String: Any] = ["id": 0, "method": "cancel", "params": ["targetId": id]]
            if let data = try? JSONSerialization.data(withJSONObject: msg) {
                try? writeLine(data + Data([0x0A]))
            }
        }
    }

    private func timeoutRequest(id: Int64, timeout: TimeInterval) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        if let process, process.isRunning {
            let msg: [String: Any] = ["id": 0, "method": "cancel", "params": ["targetId": id]]
            if let data = try? JSONSerialization.data(withJSONObject: msg) {
                try? writeLine(data + Data([0x0A]))
            }
        }
        continuation.resume(throwing: RPCError(
            code: "timeout",
            message: "Request timed out after \(Int(timeout)) seconds"
        ))
    }

    private func handleTermination(status: Int32, pid: Int32) {
        if process?.processIdentifier == pid {
            Logger.shared.warn("ipatool rpc daemon exited (status=\(status))")
            tearDown(with: RPCError(
                code: "exited",
                message: "ipatool exited with code \(status)"
            ))
        }
    }

    private func tearDown(with error: Error) {
        isStopping = true
        if let proc = process {
            Self.pidLock.lock()
            if Self.activeProcess === proc { Self.activeProcess = nil }
            Self.pidLock.unlock()
            if proc.isRunning {
                proc.terminate()
            }
        }
        try? stdinHandle?.close()
        stdinHandle = nil
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdoutHandle = nil
        stderrHandle = nil
        process = nil
        readBuffer.removeAll(keepingCapacity: false)

        let waiters = pending
        pending.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: error)
        }
    }
}

struct EmptyResult: Decodable {}

private struct AnyCodableValue: Decodable {
    init(from decoder: Decoder) throws {}
}
