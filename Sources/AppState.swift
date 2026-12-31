import AppKit
import SwiftUI

enum InitPhase: Equatable {
    case checkingDependencies
    case checkingAuth
    case detectingDevices
    case loadingApps
    case ready
}

@MainActor @Observable
class AppState {
    // Init
    var initPhase: InitPhase = .checkingDependencies

    // Dependencies
    var dependencies = DependencyStatus()
    var dependenciesChecked = false

    // Device
    var devices: [Device] = []
    var selectedDevice: Device?
    var isRefreshingDevices = false

    // Apps
    var installedApps: [InstalledApp] = []
    var selectedApp: InstalledApp?
    var searchText = ""
    var isLoadingApps = false

    // Auth
    var isAuthenticated = false
    enum AuthStep { case credentials, twoFactor }
    var authStep: AuthStep = .credentials
    var email = ""
    var password = ""
    var authCode = ""
    var authErrorMayBeWrongCredentials = false
    var showAuthSheet = false
    private var retryAfterLogin: (@MainActor () async -> Void)?

    // Task status (for download/install operations)
    var status: TaskStatus = .idle

    /// The login in flight, so the sheet's Stop button has something to cancel.
    private var loginTask: Task<Void, Never>?

    /// Event-driven USB monitor (`/var/run/usbmuxd`) + debounced refresh task.
    @ObservationIgnored private var usbMuxMonitor: USBMuxMonitor?
    @ObservationIgnored private var usbDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var deviceFallbackTask: Task<Void, Never>?

    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.usbMuxMonitor?.stop()
            }
            Task {
                await MetadataCache.shared.flush()
                await SharedMetadataService.shared.flush()
            }
            IPAToolRPC.terminateSync()
            Shell.stopAll()
        }
    }

    // Versions
    var versions: [AppVersion] = []
    var isLoadingVersions = false
    var versionsError: String?
    var selectedVersion: AppVersion?
    var manualVersionId = ""
    @ObservationIgnored private var currentAppId: Int64?

    // Download progress (0.0 - 1.0, nil when not downloading)
    var downloadProgress: Double?

    // Store info
    var storeInfo: ITunesLookupResult?

    var filteredApps: [InstalledApp] {
        if searchText.isEmpty { return installedApps }
        return installedApps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.bundleId.localizedCaseInsensitiveContains(searchText)
        }
    }

    /// The version ID to use for download: selected version > manual input > nil (latest)
    var effectiveVersionId: String? {
        if let v = selectedVersion { return v.id }
        if !manualVersionId.isEmpty { return manualVersionId }
        return nil
    }

    // MARK: - Startup

    func initialize() async {
        Logger.shared.info("App initializing (dependencies / auth + devices in parallel)...")
        initPhase = .checkingDependencies
        let stale = AppStoreService.discardStaleWorkspaces()
        if stale > 0 {
            Logger.shared.info("Removed \(stale) leftover ipatool workspace(s)")
        }
        await checkDependencies()

        guard dependencies.allSatisfied else {
            Logger.shared.error("Missing dependencies: \(dependencies.missingTools.joined(separator: ", "))")
            return
        }

        // Run auth check and USB device detection in parallel to cut startup latency.
        initPhase = .detectingDevices
        async let authCheck: Void = checkAuth()
        async let deviceCheck: Void = refreshDevices()
        _ = await (authCheck, deviceCheck)

        if isAuthenticated {
            // Warm up ModernADI + assets + URL bag in the background right away.
            AppStoreService.warmup()
        }

        initPhase = .ready
        Logger.shared.info("App initialization complete")
        startDeviceMonitoring()
    }

    private func startDeviceMonitoring() {
        usbMuxMonitor?.stop()
        let monitor = USBMuxMonitor { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleUSBRefresh()
            }
        }
        monitor.start()
        usbMuxMonitor = monitor

        // Low-frequency fallback (60s) in case usbmuxd was unavailable or restarted.
        deviceFallbackTask?.cancel()
        deviceFallbackTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                await self?.refreshDevicesIfChanged()
            }
        }
    }

    private func scheduleUSBRefresh() {
        usbDebounceTask?.cancel()
        usbDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.refreshDevicesIfChanged()
        }
    }

    private func refreshDevicesIfChanged() async {
        let udids = await DeviceService.listDeviceUDIDs(quiet: true)
        let currentIds = devices.map(\.id)
        if Set(udids) != Set(currentIds) {
            await refreshDevices()
        }
    }

    // MARK: - Auth Error Handling

    nonisolated private static let authErrorPatterns = [
        "password token is expired", "token is expired",
        "authentication required", "not authenticated",
        "unsupported protocol scheme",
        "could not be found in the keyring", "failed to get account",
        "store amd state is not provisioned",
    ]

    nonisolated static func looksLikeAuthError(_ message: String) -> Bool {
        authErrorPatterns.contains { message.localizedCaseInsensitiveContains($0) }
    }

    private func handleAuthErrorIfNeeded(_ error: Error, retry: @escaping @MainActor () async -> Void) -> Bool {
        let isAuthCode = (error as? IPAToolRPC.RPCError)?.code == "auth_expired"
        let msg = error.localizedDescription
        if isAuthCode || Self.looksLikeAuthError(msg) {
            Logger.shared.warn("Auth error detected, prompting re-login: \(msg)")
            isAuthenticated = false
            authStep = .credentials
            retryAfterLogin = retry
            showAuthSheet = true
            status = .idle
            return true
        }
        return false
    }

    private static func preparationLabel(
        _ progress: (extracted: Int64, total: Int64), since started: Date
    ) -> String {
        let done = Int(Double(progress.extracted) / 1_048_576)
        let total = Int(Double(progress.total) / 1_048_576)
        let elapsed = Int(Date().timeIntervalSince(started))
        let clock = String(format: "%d:%02d", elapsed / 60, elapsed % 60)
        return "First login: preparing Apple assets \(done) / \(total) MB · \(clock)"
    }

    // MARK: - Actions

    func checkDependencies() async {
        async let ipatool = Shell.which("ipatool")
        async let goIos = Shell.which("ios")

        dependencies.ipatool = await ipatool
        dependencies.goIos = await goIos
        dependenciesChecked = true
    }

    func checkAuth() async {
        isAuthenticated = await AppStoreService.isAuthenticated()
    }

    func startLogin() {
        guard loginTask == nil else { return }
        loginTask = Task { [weak self] in
            await self?.login()
            self?.loginTask = nil
        }
    }

    func stopLogin() {
        Logger.shared.info("Login stopped by user")
        loginTask?.cancel()
    }

    func returnToCredentials() {
        authStep = .credentials
        authCode = ""
        authErrorMayBeWrongCredentials = false
        if case .error = status {
            status = .idle
        }
    }

    func login() async {
        let is2FA = authStep == .twoFactor
        authErrorMayBeWrongCredentials = false
        Logger.shared.info("Login started (\(is2FA ? "2FA verification" : "credentials"))")
        status = .loading(
            is2FA || AppStoreService.assetsReady()
                ? "Signing in..."
                : "First login: preparing Apple assets..."
        )

        let preexisting = AppStoreService.workspaceNames()
        let monitor = Task { @MainActor in
            let started = Date()
            while !Task.isCancelled {
                if let progress = AppStoreService.preparationProgress(excluding: preexisting) {
                    status = .loading(Self.preparationLabel(progress, since: started))
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        defer { monitor.cancel() }
        do {
            let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedCode = authCode.trimmingCharacters(in: .whitespacesAndNewlines)
            let result = try await AppStoreService.login(
                email: trimmedEmail, password: password,
                authCode: is2FA ? trimmedCode : nil,
                preexistingWorkspaces: preexisting
            )
            switch result {
            case .success:
                Logger.shared.info("Login succeeded")
                isAuthenticated = true
                showAuthSheet = false
                status = .idle
                password = ""
                authCode = ""
                authStep = .credentials
                authErrorMayBeWrongCredentials = false

                if let retry = retryAfterLogin {
                    retryAfterLogin = nil
                    await retry()
                }
            case .requires2FA:
                Logger.shared.info("2FA code required")
                authStep = .twoFactor
                authErrorMayBeWrongCredentials = false
                status = .idle
            case .invalid2FA(let msg, let mayBeWrongCredentials):
                Logger.shared.error("2FA verification failed: \(msg)")
                authErrorMayBeWrongCredentials = mayBeWrongCredentials
                status = .error(msg)
            case .failure(let msg):
                Logger.shared.error("Login failed: \(msg)")
                authErrorMayBeWrongCredentials = false
                AppStoreService.discardWorkspaces(createdSince: preexisting)
                status = .error(msg)
            }
        } catch {
            Logger.shared.error("Login threw: \(error.localizedDescription)")
            authErrorMayBeWrongCredentials = false
            AppStoreService.discardWorkspaces(createdSince: preexisting)
            status = .error(error.localizedDescription)
        }
    }

    func logout() async {
        Logger.shared.info("Logging out")
        await AppStoreService.revoke()
        isAuthenticated = false
        authStep = .credentials
        authCode = ""
        authErrorMayBeWrongCredentials = false
        status = .idle
    }

    func refreshDevices() async {
        isRefreshingDevices = true
        defer { isRefreshingDevices = false }

        let udids = await DeviceService.listDeviceUDIDs()
        var newDevices: [Device] = []
        for udid in udids {
            if let device = try? await DeviceService.getDeviceInfo(udid: udid) {
                newDevices.append(device)
            }
        }
        devices = newDevices

        if selectedDevice == nil || !devices.contains(where: { $0.id == selectedDevice?.id }) {
            selectedDevice = devices.first
        }

        if let device = selectedDevice {
            await loadApps(for: device)
        } else {
            installedApps = []
        }
    }

    func loadApps(for device: Device) async {
        isLoadingApps = true
        defer { isLoadingApps = false }
        do {
            installedApps = try await DeviceService.listInstalledApps(udid: device.id)
        } catch {
            status = .error(error.localizedDescription)
            installedApps = []
        }
    }

    func selectApp(_ app: InstalledApp) async {
        status = .idle
        storeInfo = nil
        resetMetadataLoads()
        versions = []
        currentAppId = nil
        selectedVersion = nil
        versionsError = nil
        manualVersionId = ""

        // Fetch iTunes store info, shared global metadata cache, and App Store version list in parallel.
        let sharedTask = Task { await SharedMetadataService.shared.fetchAll(bundleId: app.bundleId) }
        async let info: Void = loadStoreInfo(for: app.bundleId)
        async let vers: Void = loadVersions(for: app.bundleId, sharedMetadataTask: sharedTask)
        _ = await (info, vers)
    }

    private func loadStoreInfo(for bundleId: String) async {
        storeInfo = await AppStoreService.lookupApp(bundleId: bundleId)
    }

    func loadVersions(
        for bundleId: String,
        sharedMetadataTask: Task<[String: VersionMetadata], Never>? = nil
    ) async {
        isLoadingVersions = true
        versionsError = nil
        defer { isLoadingVersions = false }

        let remoteTask = sharedMetadataTask ?? Task {
            await SharedMetadataService.shared.fetchAll(bundleId: bundleId)
        }

        do {
            async let listTask = AppStoreService.listVersions(bundleId: bundleId)
            async let localCacheTask = MetadataCache.shared.getAll(bundleId: bundleId)

            let listResult = try await listTask
            let localCached = await localCacheTask
            let sharedCached = await remoteTask.value

            guard selectedApp?.bundleId == bundleId else { return }

            resetMetadataLoads()
            currentAppId = listResult.appId

            // Merge local disk cache + shared Cloudflare cache immediately so known versions
            // render with zero per-row network calls.
            var merged = sharedCached
            for (vid, meta) in localCached {
                merged[vid] = meta
            }

            if !sharedCached.isEmpty {
                await MetadataCache.shared.setBatch(bundleId: bundleId, entries: sharedCached)
            }

            versions = listResult.versionIds.reversed().map { vid in
                var item = AppVersion(id: vid)
                if let meta = merged[vid] {
                    item.version = meta.displayVersion
                    item.releaseDate = meta.releaseDate
                    item.metadataLoaded = true
                }
                return item
            }

            // Backfill any locally cached entries that were missing from the shared cache.
            for (vid, meta) in localCached where sharedCached[vid] == nil {
                await SharedMetadataService.shared.enqueueUpload(
                    bundleId: bundleId, versionId: vid, metadata: meta
                )
            }
        } catch {
            remoteTask.cancel()
            if handleAuthErrorIfNeeded(error, retry: { [weak self] in
                guard let self, let app = self.selectedApp else { return }
                await self.loadVersions(for: app.bundleId)
            }) {
                return
            }
            versionsError = error.localizedDescription
        }
    }

    /// Persistent RPC shares one warm runtime and direct HTTP Range reads, so 8 concurrent
    /// metadata fetches use negligible memory and finish a full screen in ~1 second.
    private static let maxConcurrentMetadataLoads = 8

    @ObservationIgnored private var metadataQueue: [String] = []
    @ObservationIgnored private var metadataInFlight: Set<String> = []
    @ObservationIgnored private var metadataWorkers: [UUID: Task<Void, Never>] = [:]

    func loadMetadataIfNeeded(for versionId: String, jumpQueue: Bool = false) async {
        guard let app = selectedApp,
              let idx = versions.firstIndex(where: { $0.id == versionId }),
              !versions[idx].metadataLoaded,
              !metadataInFlight.contains(versionId),
              !metadataQueue.contains(versionId)
        else { return }
        let bundleId = app.bundleId

        if let cached = await MetadataCache.shared.get(
            bundleId: bundleId, versionId: versionId
        ) {
            apply(metadata: cached, for: versionId, bundleId: bundleId)
            return
        }

        guard selectedApp?.bundleId == bundleId,
              let idx = versions.firstIndex(where: { $0.id == versionId }),
              !versions[idx].metadataLoaded,
              !metadataInFlight.contains(versionId),
              !metadataQueue.contains(versionId)
        else { return }

        versions[idx].metadataFailed = false
        if jumpQueue {
            metadataQueue.insert(versionId, at: 0)
        } else {
            metadataQueue.append(versionId)
        }
        startMetadataWorkers()
    }

    func cancelMetadataLoad(for versionId: String) {
        metadataQueue.removeAll { $0 == versionId }
    }

    private func startMetadataWorkers() {
        while metadataWorkers.count < Self.maxConcurrentMetadataLoads, !metadataQueue.isEmpty {
            let workerId = UUID()
            metadataWorkers[workerId] = Task { [weak self] in
                await self?.runMetadataWorker()
                self?.metadataWorkers[workerId] = nil
            }
        }
    }

    private func runMetadataWorker() async {
        while !Task.isCancelled, !metadataQueue.isEmpty {
            guard let bundleId = selectedApp?.bundleId else { return }
            let appId = currentAppId
            let versionId = metadataQueue.removeFirst()
            metadataInFlight.insert(versionId)
            defer { metadataInFlight.remove(versionId) }

            do {
                let metadata = try await AppStoreService.getVersionMetadata(
                    bundleId: bundleId, appId: appId, versionId: versionId
                )
                apply(metadata: metadata, for: versionId, bundleId: bundleId)
                if let metadata {
                    await MetadataCache.shared.set(
                        bundleId: bundleId, versionId: versionId, metadata: metadata
                    )
                    await SharedMetadataService.shared.enqueueUpload(
                        bundleId: bundleId, versionId: versionId, metadata: metadata
                    )
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                Logger.shared.warn("Version metadata \(bundleId) \(versionId) failed: \(error.localizedDescription)")
                markMetadataFailed(versionId, bundleId: bundleId)
            }
        }
    }

    private func resetMetadataLoads() {
        metadataQueue.removeAll()
        metadataInFlight.removeAll()
        for worker in metadataWorkers.values { worker.cancel() }
        metadataWorkers.removeAll()
    }

    private func apply(metadata: VersionMetadata?, for versionId: String, bundleId: String) {
        guard selectedApp?.bundleId == bundleId,
              let idx = versions.firstIndex(where: { $0.id == versionId })
        else { return }

        versions[idx].version = metadata?.displayVersion
        versions[idx].releaseDate = metadata?.releaseDate
        versions[idx].metadataLoaded = true
        versions[idx].metadataFailed = false
    }

    private func markMetadataFailed(_ versionId: String, bundleId: String) {
        guard selectedApp?.bundleId == bundleId,
              let idx = versions.firstIndex(where: { $0.id == versionId })
        else { return }
        versions[idx].metadataFailed = true
    }

    func downloadAndInstall() async {
        guard let app = selectedApp, let device = selectedDevice else { return }

        Logger.shared.info("Download & install \(app.name) (\(app.bundleId)) version=\(effectiveVersionId ?? "latest") to device \(device.id)")
        downloadProgress = 0
        status = .loading("Downloading \(app.name)...")
        do {
            let ipaPath = try await AppStoreService.download(
                bundleId: app.bundleId,
                appId: currentAppId,
                versionId: effectiveVersionId
            ) { [weak self] progress in
                Task { @MainActor in
                    self?.downloadProgress = progress
                }
            }

            downloadProgress = 0
            let via = device.connectionType.map { " via \($0)" } ?? ""
            status = .loading("Uploading \(app.name) to \(device.name)\(via)...")
            try await DeviceService.installIPA(udid: device.id, path: ipaPath) { [weak self] prog in
                Task { @MainActor in
                    guard let self else { return }
                    let fraction = min(max(Double(prog.percent) / 100.0, 0), 1)
                    self.downloadProgress = fraction
                    switch prog.phase {
                    case "uploading":
                        self.status = .loading("Uploading \(app.name) to \(device.name)\(via)...")
                    case "installing":
                        if let st = prog.status, !st.isEmpty {
                            self.status = .loading("Installing \(app.name) (\(st))...")
                        } else {
                            self.status = .loading("Installing \(app.name)...")
                        }
                    default:
                        break
                    }
                }
            }

            downloadProgress = nil
            Logger.shared.info("Successfully installed \(app.name)")
            status = .success("Successfully installed \(app.name)")
            await loadApps(for: device)
            if let updated = installedApps.first(where: { $0.bundleId == app.bundleId }) {
                selectedApp = updated
            }
        } catch {
            downloadProgress = nil
            Logger.shared.error("Download/install failed: \(error.localizedDescription)")
            if !handleAuthErrorIfNeeded(error, retry: { [weak self] in
                await self?.downloadAndInstall()
            }) {
                status = .error(error.localizedDescription)
            }
        }
    }
}
