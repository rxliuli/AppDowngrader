import Foundation

/// Disk-backed cache for immutable version metadata.
/// Stored at ~/Library/Caches/AppDowngrader/version-metadata.json
///
/// Uses debounced batched writes (500ms) instead of re-encoding and atomically writing
/// the entire JSON dictionary on every single entry, avoiding O(N^2) disk churn when
/// hundreds of versions resolve concurrently.
actor MetadataCache {
    static let shared = MetadataCache()

    // "bundleId|externalVersionId" -> metadata. External version IDs are only
    // unique within one app, so the bundle ID has to be part of the key.
    private var cache: [String: VersionMetadata] = [:]
    private var dirty = false
    private var saveTask: Task<Void, Never>?

    private let fileURL: URL

    private init() {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppDowngrader", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let url = cacheDir.appendingPathComponent("version-metadata.json")
        fileURL = url

        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: VersionMetadata].self, from: data) {
            cache = decoded
        }
    }

    func get(bundleId: String, versionId: String) -> VersionMetadata? {
        cache[Self.key(bundleId: bundleId, versionId: versionId)]
    }

    func getAll(bundleId: String) -> [String: VersionMetadata] {
        let prefix = "\(bundleId)|"
        var result: [String: VersionMetadata] = [:]
        for (k, v) in cache where k.hasPrefix(prefix) {
            let vid = String(k.dropFirst(prefix.count))
            result[vid] = v
        }
        return result
    }

    func set(bundleId: String, versionId: String, metadata: VersionMetadata) {
        let k = Self.key(bundleId: bundleId, versionId: versionId)
        if cache[k] == metadata { return }
        cache[k] = metadata
        scheduleSave()
    }

    func setBatch(bundleId: String, entries: [String: VersionMetadata]) {
        var changed = false
        for (versionId, metadata) in entries {
            let k = Self.key(bundleId: bundleId, versionId: versionId)
            if cache[k] != metadata {
                cache[k] = metadata
                changed = true
            }
        }
        if changed {
            scheduleSave()
        }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        performFlush()
    }

    private func performFlush() {
        saveTask = nil
        guard dirty else { return }
        dirty = false
        saveNow()
    }

    private static func key(bundleId: String, versionId: String) -> String {
        "\(bundleId)|\(versionId)"
    }

    private func scheduleSave() {
        dirty = true
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.performFlush()
        }
    }

    private func saveNow() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
