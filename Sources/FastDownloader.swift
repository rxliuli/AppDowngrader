import CryptoKit
import Foundation

/// High-speed Swift-native IPA downloader with:
/// 1. Account-scoped local LRU cache of patched IPAs (0s reinstall of the same version)
/// 2. Multi-connection HTTP Range parallel download (6 concurrent segments for >= 8MB files)
/// 3. Single-pass `ipatool rpc store.patchIPA` (half the disk I/O of upstream two-pass zip copy)
enum FastDownloader {
    private static let parallelThreshold: Int64 = 8 * 1024 * 1024
    private static let segmentCount = 6
    private static let maxCachedFiles = 5
    private static let maxCacheBytes: Int64 = 2_500_000_000 // ~2.5 GB

    private static var cacheDirectory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppDowngrader/ipas", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 1800
        return URLSession(configuration: config)
    }()

    static func downloadAndPatch(
        bundleId: String,
        appId: Int64? = nil,
        versionId: String?,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        let info = try await AppStoreService.getDownloadInfo(
            bundleId: bundleId,
            appId: appId,
            versionId: versionId,
            autoPurchase: true
        )
        try Task.checkCancellation()

        // Cache key includes account email hash because SINF & iTunesMetadata.plist are account-bound.
        let accountTag = shortHash(info.accountEmail.lowercased())
        let versionTag = (versionId?.isEmpty == false ? versionId! : info.version)
            .replacingOccurrences(of: "/", with: "_")
        let safeBundle = bundleId.replacingOccurrences(of: "/", with: "_")
        let cachedURL = cacheDirectory.appendingPathComponent("\(safeBundle)_\(versionTag)_\(accountTag).ipa")

        // Reuse cached patched IPA when an explicit version was requested and file is non-empty.
        if let versionId, !versionId.isEmpty,
           let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
           let size = attrs[.size] as? Int64, size > 0 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cachedURL.path)
            Logger.shared.info("IPA cache hit: \(cachedURL.lastPathComponent) (\(size) bytes)")
            onProgress?(1.0)
            return cachedURL.path
        }

        guard let remoteURL = URL(string: info.url) else {
            throw NSError(domain: "AppStore", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Invalid download URL returned by App Store"
            ])
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppDowngrader", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let rawURL = workDir.appendingPathComponent("\(UUID().uuidString).raw.ipa")
        let stagingPatchedURL = workDir.appendingPathComponent("\(UUID().uuidString).patched.ipa")
        defer {
            try? FileManager.default.removeItem(at: rawURL)
            try? FileManager.default.removeItem(at: stagingPatchedURL)
        }

        // Download occupies 0.0 -> 0.90; single-pass patchIPA occupies 0.90 -> 1.0.
        try await downloadFile(from: remoteURL, to: rawURL) { fraction in
            onProgress?(min(max(fraction, 0), 1) * 0.90)
        }
        try Task.checkCancellation()

        onProgress?(0.92)
        try await AppStoreService.patchIPA(
            sourcePath: rawURL.path,
            destinationPath: stagingPatchedURL.path,
            info: info
        )
        try Task.checkCancellation()

        // Move atomically into cache (only retain cached copy for explicit version IDs).
        try? FileManager.default.removeItem(at: cachedURL)
        try FileManager.default.moveItem(at: stagingPatchedURL, to: cachedURL)
        evictCacheIfNeeded(keeping: cachedURL)
        onProgress?(1.0)
        return cachedURL.path
    }

    // MARK: - Multi-connection HTTP Range Download

    private struct ProbeResult {
        let totalBytes: Int64
        let supportsRange: Bool
        let etag: String?
    }

    private static func probe(url: URL) async throws -> ProbeResult {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")

        let (_, response) = try await downloadSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "AppStore", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "Invalid HTTP response while probing IPA"
            ])
        }

        let etag = http.value(forHTTPHeaderField: "ETag")
        if http.statusCode == 206,
           let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/"),
           let total = Int64(cr[cr.index(after: slash)...]),
           total > 0 {
            return ProbeResult(totalBytes: total, supportsRange: true, etag: etag)
        }

        if http.statusCode == 200 {
            return ProbeResult(
                totalBytes: http.expectedContentLength,
                supportsRange: false,
                etag: etag
            )
        }

        throw NSError(domain: "AppStore", code: 12, userInfo: [
            NSLocalizedDescriptionKey: "CDN returned HTTP \(http.statusCode)"
        ])
    }

    private static func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        let info = try await probe(url: url)

        if info.supportsRange && info.totalBytes >= parallelThreshold {
            do {
                try await downloadParallel(
                    from: url,
                    to: destination,
                    totalBytes: info.totalBytes,
                    etag: info.etag,
                    onProgress: onProgress
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Logger.shared.warn("Parallel range download failed, falling back to single stream: \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: destination)
            }
        }

        try await downloadSingleStream(
            from: url,
            to: destination,
            expectedBytes: info.totalBytes,
            onProgress: onProgress
        )
    }

    private static func downloadParallel(
        from url: URL,
        to destination: URL,
        totalBytes: Int64,
        etag: String?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let fd = open(destination.path, O_RDWR)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }

        if ftruncate(fd, totalBytes) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let tracker = ProgressTracker(total: totalBytes, onProgress: onProgress)
        let chunkSize = totalBytes / Int64(segmentCount)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<segmentCount {
                let start = Int64(i) * chunkSize
                let end = (i == segmentCount - 1) ? (totalBytes - 1) : (start + chunkSize - 1)
                group.addTask {
                    try await downloadSegment(
                        from: url,
                        fd: fd,
                        start: start,
                        end: end,
                        etag: etag,
                        tracker: tracker
                    )
                }
            }
            try await group.waitForAll()
        }
    }

    private static func downloadSegment(
        from url: URL,
        fd: Int32,
        start: Int64,
        end: Int64,
        etag: String?,
        tracker: ProgressTracker
    ) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        if let etag, !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-Range")
        }

        let (bytes, response) = try await downloadSession.bytes(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206 else {
            throw NSError(domain: "AppStore", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "Segment range request did not return 206"
            ])
        }

        let expectedLen = end - start + 1
        var offset = start
        var writtenTotal: Int64 = 0
        var buffer = [UInt8]()
        buffer.reserveCapacity(65536)

        func flushBuffer() throws {
            guard !buffer.isEmpty else { return }
            let count = buffer.count
            try buffer.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < count {
                    let n = pwrite(fd, base.advanced(by: written), count - written, offset + Int64(written))
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    written += n
                }
            }
            offset += Int64(count)
            writtenTotal += Int64(count)
            tracker.add(Int64(count))
            buffer.removeAll(keepingCapacity: true)
        }

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 65536 {
                try Task.checkCancellation()
                try flushBuffer()
            }
        }
        try flushBuffer()

        if writtenTotal != expectedLen {
            throw NSError(domain: "AppStore", code: 14, userInfo: [
                NSLocalizedDescriptionKey: "Incomplete segment: got \(writtenTotal), expected \(expectedLen)"
            ])
        }
    }

    private static func downloadSingleStream(
        from url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        var req = URLRequest(url: url)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let (bytes, response) = try await downloadSession.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "AppStore", code: 15, userInfo: [
                NSLocalizedDescriptionKey: "Download failed with HTTP error"
            ])
        }

        let total = expectedBytes > 0 ? expectedBytes : http.expectedContentLength
        let tracker = ProgressTracker(total: total, onProgress: onProgress)

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var buffer = [UInt8]()
        buffer.reserveCapacity(65536)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 65536 {
                try Task.checkCancellation()
                try handle.write(contentsOf: Data(buffer))
                tracker.add(Int64(buffer.count))
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: Data(buffer))
            tracker.add(Int64(buffer.count))
        }
    }

    // MARK: - Helpers

    private final class ProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let total: Int64
        private var downloaded: Int64 = 0
        private var lastReportedPct: Int = -1
        private let onProgress: (@Sendable (Double) -> Void)?

        init(total: Int64, onProgress: (@Sendable (Double) -> Void)?) {
            self.total = total
            self.onProgress = onProgress
        }

        func add(_ bytes: Int64) {
            guard total > 0, let onProgress else { return }
            lock.lock()
            downloaded += bytes
            let fraction = min(Double(downloaded) / Double(total), 1.0)
            let pct = Int(fraction * 200) // report every 0.5%
            let shouldReport = pct != lastReportedPct
            if shouldReport { lastReportedPct = pct }
            lock.unlock()
            if shouldReport {
                onProgress(fraction)
            }
        }
    }

    private static func shortHash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func evictCacheIfNeeded(keeping newest: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return }

        struct Entry {
            let url: URL
            let date: Date
            let size: Int64
        }

        var entries: [Entry] = files.compactMap { url in
            guard url.pathExtension == "ipa" else { return nil }
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return Entry(
                url: url,
                date: vals?.contentModificationDate ?? .distantPast,
                size: Int64(vals?.fileSize ?? 0)
            )
        }
        entries.sort { $0.date > $1.date }

        var totalBytes: Int64 = 0
        for (idx, entry) in entries.enumerated() {
            totalBytes += entry.size
            if entry.url != newest && (idx >= maxCachedFiles || totalBytes > maxCacheBytes) {
                try? FileManager.default.removeItem(at: entry.url)
            }
        }
    }
}
