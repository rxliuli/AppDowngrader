import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Group {
            if !state.dependenciesChecked {
                InitLoadingView(phase: state.initPhase)
            } else if !state.dependencies.allSatisfied {
                SetupView()
            } else if state.initPhase != .ready {
                InitLoadingView(phase: state.initPhase)
            } else {
                MainView()
            }
        }
        .task {
            await state.initialize()
        }
    }
}

// MARK: - Init Loading View

struct InitLoadingView: View {
    let phase: InitPhase

    private var steps: [(label: String, done: Bool)] {
        let phases: [InitPhase] = [
            .checkingDependencies, .checkingAuth, .detectingDevices, .loadingApps,
        ]
        let labels = [
            "Checking dependencies",
            "Checking authentication",
            "Detecting devices",
            "Loading apps",
        ]
        let currentIndex = phases.firstIndex(of: phase) ?? phases.count
        return zip(labels, phases.indices).map { label, i in
            (label: label, done: i < currentIndex)
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            Text("AppDowngrader")
                .font(.largeTitle.bold())

            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(spacing: 10) {
                        if step.done {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else if index == steps.firstIndex(where: { !$0.done }) {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "circle")
                                .foregroundStyle(.quaternary)
                        }
                        Text(step.label)
                            .foregroundStyle(step.done ? .primary : .secondary)
                    }
                }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Setup View

struct SetupView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 48))
                .foregroundStyle(.yellow)

            Text("Missing Bundled Tools")
                .font(.title2.bold())

            Text("This build is missing tools it is supposed to ship with.")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(state.dependencies.missingTools, id: \.self) { tool in
                    Label(tool, systemImage: "xmark.circle.fill")
                        .foregroundStyle(.red)
                }
            }
            .padding()
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))

            Text("Reinstall AppDowngrader, or if you built it from source: bash scripts/fetch-bin.sh")
                .font(.system(.body, design: .monospaced))
                .padding(8)
                .background(.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                .textSelection(.enabled)

            HStack {
                Button("Retry") {
                    Task { await state.initialize() }
                }
                .buttonStyle(.borderedProminent)

                Button("Open Log Folder") {
                    Logger.shared.revealInFinder()
                }
                .buttonStyle(.bordered)
            }

            Text("Log: \(Logger.shared.logFilePath)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 4)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Main View

struct MainView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state

        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 300)
        } detail: {
            if let app = state.selectedApp {
                AppDetailView(app: app)
                    .id(app.id)
            } else {
                ContentUnavailableView(
                    "Select an App",
                    systemImage: "app.dashed",
                    description: Text(
                        "Choose an installed app from the sidebar to manage its version")
                )
            }
        }
        .sheet(isPresented: $state.showAuthSheet) {
            AuthSheet()
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state

        List(selection: $state.selectedApp) {
            // Device section
            Section("Device") {
                if state.isRefreshingDevices {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Detecting devices...").foregroundStyle(.secondary)
                    }
                } else if let device = state.selectedDevice {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(device.name, systemImage: "iphone")
                            .font(.headline)
                        Text([
                            "iOS \(device.iosVersion)",
                            device.productType,
                            device.connectionType,
                        ].compactMap { $0 }.joined(separator: " \u{00B7} "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    Label("No device connected", systemImage: "iphone.slash")
                        .foregroundStyle(.secondary)
                }
            }

            // Apps section
            Section("Installed Apps (\(state.filteredApps.count))") {
                if state.isLoadingApps {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading apps...").foregroundStyle(.secondary)
                    }
                } else if state.filteredApps.isEmpty && !state.searchText.isEmpty {
                    Text("No matching apps")
                        .foregroundStyle(.secondary)
                } else if state.filteredApps.isEmpty {
                    Text("No apps found on device")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.filteredApps) { app in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).font(.body)
                            Text("\(app.bundleId) \u{00B7} v\(app.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(app)
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .searchable(text: $state.searchText, prompt: "Filter apps")
        .onChange(of: state.selectedApp?.id) { _, _ in
            if let app = state.selectedApp {
                Task { await state.selectApp(app) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button {
                    state.showAuthSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(
                            systemName: state.isAuthenticated
                                ? "person.fill.checkmark" : "person.badge.key"
                        )
                        Text(state.isAuthenticated ? "Logged in" : "Login")
                            .font(.caption)
                    }
                    .foregroundStyle(state.isAuthenticated ? .green : .orange)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    Task { await state.refreshDevices() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(state.isRefreshingDevices)
                .help("Refresh device & apps")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

// MARK: - Auth Sheet

struct AuthSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    private var isLoggingIn: Bool {
        if case .loading = state.status { return true }
        return false
    }

    /// While the operation runs the primary button becomes Stop in place, which is what macOS
    /// does for long-running tasks (Xcode's Run -> Stop, Disk Utility, the installer). "Cancel"
    /// would read as backing out of something not started yet; this one is already running and
    /// its downloaded part will be thrown away, so "Stop" and an explicit message afterwards.
    @ViewBuilder
    private func primaryButton(
        _ title: String, disabled: Bool, action: @escaping () -> Void
    ) -> some View {
        if isLoggingIn {
            Button("Stop") { state.stopLogin() }
                .buttonStyle(.borderedProminent)
        } else {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
                .disabled(disabled)
        }
    }

    @ViewBuilder
    private var loginStatus: some View {
        if case .loading(let msg) = state.status {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(msg)
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        }
    }

    private var canSubmitCredentials: Bool {
        !state.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !state.password.isEmpty
    }

    private var canSubmitAuthCode: Bool {
        !state.authCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        @Bindable var state = state

        VStack(spacing: 14) {
            Text("Apple ID Login")
                .font(.title2.bold())

            if state.isAuthenticated {
                Text("Login with your Apple ID to download apps")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Label("Already authenticated", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)

                HStack(spacing: 10) {
                    Button("Logout") {
                        Task { await state.logout() }
                    }
                    .buttonStyle(.bordered)

                    Button("Close") { dismiss() }
                        .buttonStyle(.bordered)
                }
            } else if state.authStep == .twoFactor {
                HStack(spacing: 8) {
                    Text(state.email.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button("Edit") {
                        state.returnToCredentials()
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .disabled(isLoggingIn)
                }
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .overlay(Capsule().strokeBorder(.separator.opacity(0.5), lineWidth: 1))

                Text("Enter the 6-digit verification code sent to your trusted Apple devices.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                TextField("000 000", text: $state.authCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .disabled(isLoggingIn)
                    .onSubmit { if canSubmitAuthCode { state.startLogin() } }

                if case .error(let msg) = state.status {
                    if state.authErrorMayBeWrongCredentials {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(msg)
                                .foregroundStyle(.red)
                                .font(.caption.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Apple also returns this when your email or password is wrong and no code was sent.")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                state.returnToCredentials()
                            } label: {
                                Label("Check Email & Password", systemImage: "arrow.left")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                            .disabled(isLoggingIn)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.red.opacity(0.26), lineWidth: 1)
                        )
                    } else {
                        Text(msg)
                            .foregroundStyle(.red)
                            .font(.caption)
                            // Without this the sheet keeps the height it had while the loading
                            // label was a single line and the error gets truncated with "..." -
                            // exactly what "Stopped. ipatool cannot resume, so what it had
                            // already downlo..." looked like.
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("No prompt on your devices? Double-check your email and regular Apple ID password via Edit.")
                        .foregroundStyle(.tertiary)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                loginStatus

                HStack {
                    Button("Close") {
                        state.returnToCredentials()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .disabled(isLoggingIn)

                    Spacer()

                    primaryButton("Verify", disabled: !canSubmitAuthCode) {
                        state.startLogin()
                    }
                }
                .padding(.top, 2)
            } else {
                Text("Login with your Apple ID to download apps")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                TextField("Email", text: $state.email)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isLoggingIn)

                SecureField("Password", text: $state.password)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isLoggingIn)
                    .onSubmit {
                        if canSubmitCredentials { state.startLogin() }
                    }

                if case .error(let msg) = state.status {
                    Text(msg)
                        .foregroundStyle(.red)
                        .font(.caption)
                        // Without this the sheet keeps the height it had while the loading
                        // label was a single line and the error gets truncated with "..." -
                        // exactly what "Stopped. ipatool cannot resume, so what it had
                        // already downlo..." looked like.
                        .fixedSize(horizontal: false, vertical: true)
                }

                loginStatus

                HStack {
                    Button("Close") { dismiss() }
                        .buttonStyle(.bordered)
                        .disabled(isLoggingIn)

                    Spacer()

                    primaryButton("Login", disabled: !canSubmitCredentials) {
                        state.startLogin()
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onDisappear {
            if state.authStep == .twoFactor && !isLoggingIn {
                state.returnToCredentials()
            }
        }
    }
}
