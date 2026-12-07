import Foundation

/// Shared read-through + anonymous write-back cache for immutable App Store version metadata,
/// backed by Cloudflare Workers + D1.
///
/// Only stores public `(bundleId, externalVersionId) -> (displayVersion, releaseDate)` pairs
/// with zero user identifiers or credentials. Any network error degrades silently to local fetches.
actor SharedMetadataService {
    static let shared = SharedMetadataService()

    private static let defaultBaseURL = "https://app-downgrader-metadata.rxliuli.workers.dev"

    private let baseURL: URL?
    private let session: URLSession

    // Pending entries queued for batched background upload, keyed by bundleId -> [versionId: metadata].
    private var pendingUploads: [String: [String: VersionMetadata]] = [:]
    private var flushTask: Task<Void, Never>?

    private init() {
        let envValue = ProcessInfo.processInfo.environment["APPDOWNGRADER_METADATA_API"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let envValue {
            if envValue.isEmpty || envValue.lowercased() == "off" || envValue == "0" {
                self.baseURL = nil
            } else {
                self.baseURL = URL(string: envValue)
            }
        } else {
            self.baseURL = URL(string: Self.defaultBaseURL)
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 10
        config.httpAdditionalHeaders = ["User-Agent": "AppDowngrader/1.0"]
        self.session = URLSession(configuration: config)
    }

    private struct FetchResponse: Decodable {
        let bundleId: String
        let versions: [String: Entry]

        struct Entry: Decodable {
            let v: String?
            let d: String?
        }
    }

    /// Fetch all known historical versions for a bundle in a single HTTP request (~100ms).
    func fetchAll(bundleId: String) async -> [String: VersionMetadata] {
        guard let baseURL else { return [:] }
        var components = URLComponents(
            url: baseURL.appendingPathComponent("v1/metadata"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "bundleId", value: bundleId)]
        guard let url = components?.url else { return [:] }

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return [:]
            }
            let decoded = try JSONDecoder().decode(FetchResponse.self, from: data)
            var result: [String: VersionMetadata] = [:]
            result.reserveCapacity(decoded.versions.count)

            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let plain = ISO8601DateFormatter()

            for (vid, entry) in decoded.versions {
                let date = entry.d.flatMap { raw -> Date? in
                    guard let d = fractional.date(from: raw) ?? plain.date(from: raw),
                          d.timeIntervalSince1970 > 0 else { return nil }
                    return d
                }
                if entry.v != nil || date != nil {
                    result[vid] = VersionMetadata(displayVersion: entry.v, releaseDate: date)
                }
            }
            Logger.shared.info("Shared metadata cache hit for \(bundleId): \(result.count) version(s)")
            return result
        } catch {
            return [:]
        }
    }

    /// Queue a freshly discovered immutable version metadata record for anonymous batched upload.
    func enqueueUpload(bundleId: String, versionId: String, metadata: VersionMetadata) {
        guard baseURL != nil else { return }
        guard metadata.displayVersion != nil || metadata.releaseDate != nil else { return }

        var bucket = pendingUploads[bundleId, default: [:]]
        bucket[versionId] = metadata
        pendingUploads[bundleId] = bucket

        if bucket.count >= 25 {
            flushTask?.cancel()
            flushTask = nil
            Task { await self.performFlush() }
            return
        }

        if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                await self?.performFlush()
            }
        }
    }

    func flush() async {
        flushTask?.cancel()
        flushTask = nil
        await performFlush()
    }

    private func performFlush() async {
        // Clear handle without cancelling the currently executing timer Task itself.
        flushTask = nil
        guard let baseURL, !pendingUploads.isEmpty else { return }

        let batch = pendingUploads
        pendingUploads.removeAll()

        let endpoint = baseURL.appendingPathComponent("v1/metadata")
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        for (bundleId, entries) in batch {
            var versions: [[String: Any]] = []
            versions.reserveCapacity(entries.count)
            for (vid, meta) in entries {
                var item: [String: Any] = ["id": vid]
                if let v = meta.displayVersion, !v.isEmpty { item["v"] = v }
                if let d = meta.releaseDate { item["d"] = iso.string(from: d) }
                versions.append(item)
            }

            let body: [String: Any] = ["bundleId": bundleId, "versions": versions]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { continue }

            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData

            do {
                let (_, response) = try await session.data(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    Logger.shared.info("Shared metadata uploaded \(versions.count) version(s) for \(bundleId)")
                } else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    Logger.shared.warn("Shared metadata upload returned HTTP \(code) for \(bundleId)")
                }
            } catch {
                Logger.shared.warn("Shared metadata upload failed for \(bundleId): \(error.localizedDescription)")
            }
        }
    }
}
