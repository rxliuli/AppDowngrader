import Foundation

enum AppStoreService {
    struct DownloadInfo: Decodable, Sendable {
        struct Sinf: Decodable, Sendable {
            let id: Int64
            let dataBase64: String
        }

        let url: String
        let artworkUrl: String?
        let md5: String?
        let version: String
        let platform: String
        let accountEmail: String
        let metadataPlistBase64: String
        let sinfs: [Sinf]
    }

    struct ListVersionsResult: Sendable {
        let appId: Int64
        let versionIds: [String]
    }

    private struct AuthInfoResponse: Decodable {
        let authenticated: Bool
    }

    private struct ListVersionsResponse: Decodable {
        let appId: Int64
        let bundleId: String?
        let externalVersionIdentifiers: [String]
    }

    private struct VersionMetadataResponse: Decodable {
        let displayVersion: String?
        let releaseDate: String?
    }

    static func warmup() {
        Task.detached(priority: .utility) {
            await IPAToolRPC.shared.warmupInBackground()
        }
    }

    static func isAuthenticated() async -> Bool {
        do {
            let resp: AuthInfoResponse = try await IPAToolRPC.shared.call(
                method: "auth.info", timeout: 15
            )
            return resp.authenticated
        } catch {
            return false
        }
    }

    enum LoginResult {
        case success
        case requires2FA
        case invalid2FA(String, mayBeWrongCredentials: Bool)
        case failure(String)
    }

    /// Size of the 7 pinned files ipatool extracts out of Apple's macOS restore image on first login.
    private static let sapAssetBytes: Int64 = 174_733_872
    private static let loginTimeout: TimeInterval = 1800

    /// Upper bound for one store call over the persistent RPC daemon (typically < 1s warm).
    static let storeRequestTimeout: TimeInterval = 60

    private static var sapCacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ipatool/sap", isDirectory: true)
    }

    /// True once ipatool will answer from its cache instead of provisioning again.
    static func assetsReady() -> Bool {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: sapCacheRoot, includingPropertiesForKeys: nil
        )) ?? []
        return entries.contains { $0.lastPathComponent.hasPrefix("apple-assets-macos-") }
    }

    static func workspaceNames() -> Set<String> {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil
        )) ?? []
        return Set(
            entries.map(\.lastPathComponent).filter { $0.hasPrefix("ipatool-macos-27-") }
        )
    }

    static func discardWorkspaces(createdSince preexisting: Set<String>) {
        let temp = FileManager.default.temporaryDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: temp, includingPropertiesForKeys: nil
        )) ?? []
        for entry in entries
        where entry.lastPathComponent.hasPrefix("ipatool-macos-27-")
            && !preexisting.contains(entry.lastPathComponent) {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    @discardableResult
    static func discardStaleWorkspaces() -> Int {
        let temp = FileManager.default.temporaryDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: temp, includingPropertiesForKeys: nil
        )) ?? []
        let stale = entries.filter { $0.lastPathComponent.hasPrefix("ipatool-macos-27-") }
        for entry in stale { try? FileManager.default.removeItem(at: entry) }
        return stale.count
    }

    static func preparationProgress(
        excluding preexisting: Set<String> = []
    ) -> (extracted: Int64, total: Int64)? {
        guard !assetsReady() else { return nil }

        let temp = FileManager.default.temporaryDirectory
        let candidates = ((try? FileManager.default.contentsOfDirectory(
            at: temp, includingPropertiesForKeys: nil
        )) ?? []).filter {
            $0.lastPathComponent.hasPrefix("ipatool-macos-27-")
                && !preexisting.contains($0.lastPathComponent)
        }

        var best: (bytes: Int64, touched: Date)?
        for candidate in candidates {
            let frameworks = candidate.appendingPathComponent("frameworks", isDirectory: true)
            var bytes: Int64 = 0
            var touched = Date.distantPast
            guard let walker = FileManager.default.enumerator(
                at: frameworks, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
            ) else { continue }
            for case let file as URL in walker {
                let values = try? file.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey]
                )
                bytes += Int64(values?.fileSize ?? 0)
                if let date = values?.contentModificationDate, date > touched { touched = date }
            }
            if bytes > 0, touched > (best?.touched ?? .distantPast) {
                best = (bytes, touched)
            }
        }

        guard let best else { return nil }
        return (best.bytes, sapAssetBytes)
    }

    private static func megabytes(_ bytes: Int64) -> String {
        String(format: "%.0f", Double(bytes) / 1_048_576)
    }

    static func login(
        email: String, password: String, authCode: String? = nil,
        preexistingWorkspaces: Set<String> = []
    ) async throws -> LoginResult {
        var params: [String: Any] = ["email": email, "password": password]
        if let code = authCode, !code.isEmpty {
            params["authCode"] = code
        }

        do {
            let _: AuthInfoResponse = try await IPAToolRPC.shared.call(
                method: "auth.login",
                params: params,
                timeout: loginTimeout
            )
            warmup()
            return .success
        } catch is CancellationError {
            // Ensure an interrupted provisioning download stops immediately.
            if !assetsReady() {
                await IPAToolRPC.shared.restart()
            }
            let progress = preparationProgress(excluding: preexistingWorkspaces).map {
                " at \(megabytes($0.extracted)) / \(megabytes($0.total)) MB"
            } ?? ""
            return .failure(
                "Stopped\(progress). ipatool cannot resume, so what it had already "
                    + "downloaded is discarded - a retry starts from zero."
            )
        } catch let rpcErr as IPAToolRPC.RPCError {
            if rpcErr.code == "invalid_2fa" {
                // Local format checks (e.g. "2FA code must contain exactly six digits")
                // fail before hitting Apple; server rejections can also mean wrong email/password
                // because Apple's Store auth API returns the same BadLogin response (majd/ipatool#698).
                let mayBeWrongCredentials = !rpcErr.message.localizedCaseInsensitiveContains("six digits")
                return .invalid2FA(rpcErr.message, mayBeWrongCredentials: mayBeWrongCredentials)
            }
            if rpcErr.code == "invalid_credentials" {
                return .failure(rpcErr.message)
            }
            if rpcErr.code == "requires_2fa"
                || rpcErr.message.contains("auth code is required")
                || rpcErr.message.contains("--auth-code") {
                return .requires2FA
            }
            if rpcErr.code == "cancelled" {
                if !assetsReady() {
                    await IPAToolRPC.shared.restart()
                }
                let progress = preparationProgress(excluding: preexistingWorkspaces).map {
                    " at \(megabytes($0.extracted)) / \(megabytes($0.total)) MB"
                } ?? ""
                return .failure(
                    "Stopped\(progress). ipatool cannot resume, so what it had already "
                        + "downloaded is discarded - a retry starts from zero."
                )
            }
            if rpcErr.code == "timeout" {
                let minutes = Int(loginTimeout / 60)
                if assetsReady() {
                    return .failure(
                        "Apple did not answer within \(minutes) minutes. The Apple assets are "
                            + "already prepared, so this was the sign-in request itself - retry, "
                            + "or try another network."
                    )
                }
                let progress = preparationProgress(excluding: preexistingWorkspaces).map {
                    " at \(megabytes($0.extracted)) / \(megabytes($0.total)) MB"
                } ?? ""
                return .failure(
                    "Preparing Apple assets timed out after \(minutes) minutes\(progress). "
                        + "The first login downloads them from Apple (~20 minutes on a slow "
                        + "connection); ipatool cannot resume, so a retry starts over."
                )
            }
            return .failure(rpcErr.message)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    static func lookupApp(bundleId: String) async -> ITunesLookupResult? {
        guard let url = URL(
            string: "https://itunes.apple.com/lookup?bundleId=\(bundleId)&country=us"
        ) else { return nil }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let response = try JSONDecoder().decode(ITunesLookupResponse.self, from: data)
            return response.results.first
        } catch {
            return nil
        }
    }

    static func revoke() async {
        let _: EmptyResult? = try? await IPAToolRPC.shared.call(method: "auth.revoke", timeout: 10)
    }

    static func purchase(bundleId: String, appId: Int64? = nil) async -> (succeeded: Bool, error: String?) {
        var params: [String: Any] = ["bundleId": bundleId]
        if let appId, appId > 0 { params["appId"] = appId }
        do {
            let _: EmptyResult = try await IPAToolRPC.shared.call(
                method: "store.purchase", params: params, timeout: storeRequestTimeout
            )
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    static func listVersions(bundleId: String) async throws -> ListVersionsResult {
        Logger.shared.info("listVersions: \(bundleId)")
        let resp: ListVersionsResponse = try await IPAToolRPC.shared.call(
            method: "store.listVersions",
            params: ["bundleId": bundleId, "autoPurchase": true],
            timeout: storeRequestTimeout
        )
        return ListVersionsResult(appId: resp.appId, versionIds: resp.externalVersionIdentifiers)
    }

    static func getVersionMetadata(
        bundleId: String, appId: Int64? = nil, versionId: String
    ) async throws -> VersionMetadata? {
        var params: [String: Any] = ["bundleId": bundleId, "versionId": versionId]
        if let appId, appId > 0 { params["appId"] = appId }

        let resp: VersionMetadataResponse = try await IPAToolRPC.shared.call(
            method: "store.getVersionMetadata",
            params: params,
            timeout: storeRequestTimeout
        )
        try Task.checkCancellation()

        let displayVersion = resp.displayVersion.flatMap { $0.isEmpty ? nil : $0 }
        let releaseDate = resp.releaseDate.flatMap(parseReleaseDate)
        guard displayVersion != nil || releaseDate != nil else { return nil }
        return VersionMetadata(displayVersion: displayVersion, releaseDate: releaseDate)
    }

    static func getDownloadInfo(
        bundleId: String,
        appId: Int64? = nil,
        versionId: String?,
        autoPurchase: Bool = true
    ) async throws -> DownloadInfo {
        var params: [String: Any] = [
            "bundleId": bundleId,
            "autoPurchase": autoPurchase,
        ]
        if let appId, appId > 0 { params["appId"] = appId }
        if let versionId, !versionId.isEmpty { params["versionId"] = versionId }

        return try await IPAToolRPC.shared.call(
            method: "store.getDownloadInfo",
            params: params,
            timeout: storeRequestTimeout
        )
    }

    static func patchIPA(
        sourcePath: String,
        destinationPath: String,
        info: DownloadInfo
    ) async throws {
        let sinfsPayload: [[String: Any]] = info.sinfs.map {
            ["id": $0.id, "dataBase64": $0.dataBase64]
        }
        var params: [String: Any] = [
            "sourcePath": sourcePath,
            "destinationPath": destinationPath,
            "accountEmail": info.accountEmail,
            "metadataPlistBase64": info.metadataPlistBase64,
            "sinfs": sinfsPayload,
            "platform": info.platform,
        ]
        if let artworkUrl = info.artworkUrl {
            params["artworkUrl"] = artworkUrl
        }

        let _: EmptyResult = try await IPAToolRPC.shared.call(
            method: "store.patchIPA",
            params: params,
            timeout: 300
        )
    }

    static func download(
        bundleId: String,
        appId: Int64? = nil,
        versionId: String? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        try await FastDownloader.downloadAndPatch(
            bundleId: bundleId,
            appId: appId,
            versionId: versionId,
            onProgress: onProgress
        )
    }

    /// ipatool emits RFC3339 timestamps; unknown dates arrive as empty or zero time.
    static func parseReleaseDate(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        guard let date = fractional.date(from: raw) ?? plain.date(from: raw),
              date.timeIntervalSince1970 > 0
        else { return nil }
        return date
    }
}
