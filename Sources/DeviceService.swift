import Foundation

enum DeviceService {
    /// Parse JSON from go-ios output, skipping warning/log lines.
    private static func parseJSON(_ output: String) -> Any? {
        // go-ios outputs warning/log lines before JSON; collect non-log content
        var jsonLines: [String] = []
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("{\"level\"") { continue }
            jsonLines.append(line)
        }

        let joined = jsonLines.joined(separator: "\n")
        guard let data = joined.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func listDeviceUDIDs(quiet: Bool = false) async -> [String] {
        guard let result = try? await Shell.run("ios", arguments: ["list"], quiet: quiet),
              result.succeeded,
              let json = parseJSON(result.stdout) as? [String: Any],
              let list = json["deviceList"] as? [String]
        else { return [] }
        // `go-ios list` returns one entry per transport when a device is attached
        // over both USB and Wi-Fi; deduplicate while preserving order.
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    static func getDeviceInfo(udid: String) async throws -> Device {
        let details = try await Shell.run(
            "ios", arguments: ["list", "--details", "--udid=\(udid)"]
        )

        var productType = "Unknown"
        var iosVersion = "Unknown"
        var name: String?

        if details.succeeded,
           let json = parseJSON(details.stdout) as? [String: Any],
           let list = json["deviceList"] as? [[String: Any]],
           let device = list.first {
            productType = device["ProductType"] as? String ?? "Unknown"
            iosVersion = device["ProductVersion"] as? String ?? "Unknown"
            if let dn = device["DeviceName"] as? String, !dn.isEmpty {
                name = dn
            }
        }

        // Only spawn a second `ios devicename` process if `list --details` omitted DeviceName.
        if name == nil {
            if let nameRes = try? await Shell.run("ios", arguments: ["devicename", "--udid=\(udid)"]),
               nameRes.succeeded,
               let json = parseJSON(nameRes.stdout) as? [String: Any],
               let deviceName = json["devicename"] as? String, !deviceName.isEmpty {
                name = deviceName
            }
        }

        let connTypes = USBMuxMonitor.connectionTypes()
        return Device(
            id: udid,
            name: name ?? udid,
            productType: productType,
            iosVersion: iosVersion,
            connectionType: connTypes[udid]
        )
    }

    static func listInstalledApps(udid: String) async throws -> [InstalledApp] {
        let result = try await Shell.run(
            "ios", arguments: ["apps", "--udid=\(udid)"],
            timeout: 30
        )
        guard result.succeeded else {
            throw NSError(domain: "DeviceService", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: result.stderr.strippingANSI])
        }

        // go-ios apps outputs a JSON array (possibly after warning lines)
        guard let apps = parseJSON(result.stdout) as? [[String: Any]]
        else { return [] }

        return apps
            .filter { ($0["ApplicationType"] as? String) == "User" }
            .compactMap { app -> InstalledApp? in
                guard let bundleId = app["CFBundleIdentifier"] as? String else { return nil }
                let name = app["CFBundleDisplayName"] as? String
                    ?? app["CFBundleName"] as? String
                    ?? bundleId
                let version = app["CFBundleShortVersionString"] as? String ?? "?"
                return InstalledApp(bundleId: bundleId, name: name, version: version)
            }
            .sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
    }

    static func uninstallApp(udid: String, bundleId: String) async throws {
        let result = try await Shell.run(
            "ios", arguments: ["uninstall", bundleId, "--udid=\(udid)"],
            timeout: 30
        )
        guard result.succeeded else {
            throw NSError(domain: "DeviceService", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: result.stderr.strippingANSI])
        }
    }

    struct InstallProgress: Sendable {
        let phase: String // "uploading" | "installing" | "done"
        let status: String?
        let percent: Int
    }

    static func installIPA(
        udid: String,
        path: String,
        onProgress: (@Sendable (InstallProgress) -> Void)? = nil
    ) async throws {
        let result = try await Shell.runWithProgress(
            "ios",
            arguments: ["install", "--path=\(path)", "--udid=\(udid)"],
            timeout: 600
        ) { chunk in
            guard let onProgress else { return }
            for line in chunk.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let phase = obj["phase"] as? String else { continue }
                let percent = (obj["percent"] as? NSNumber)?.intValue ?? 0
                let status = obj["status"] as? String
                onProgress(InstallProgress(phase: phase, status: status, percent: percent))
            }
        }
        guard result.succeeded else {
            throw NSError(domain: "DeviceService", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: result.stderr.strippingANSI])
        }
    }
}
