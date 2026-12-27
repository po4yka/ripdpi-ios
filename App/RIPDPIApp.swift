import BackgroundTasks
import Network
import NetworkExtension
import SwiftUI

@main
struct RIPDPIApp: App {
    @UIApplicationDelegateAdaptor(RefreshDelegate.self) private var refresh
    @AppStorage("appearance") private var appearance = "system"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(refresh.library)
                .environment(refresh.tunnel)
                .environmentObject(refresh)
                .preferredColorScheme(appearance == "system" ? nil : appearance == "dark" ? .dark : .light)
                .tint(.accentColor)
        }
    }
}

@MainActor
final class RefreshDelegate: NSObject, UIApplicationDelegate, ObservableObject {
    let library = Library()
    let tunnel = TunnelController()
    @Published private(set) var schedulingFailed = false
    private var registered = false

    static var identifier: String { (Bundle.main.bundleIdentifier ?? "") + ".subscriptions" }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { [weak self] task in
            guard let self else { task.setTaskCompleted(success: false); return }
            let work = Task { @MainActor in
                let success = await self.run()
                task.setTaskCompleted(success: success && !Task.isCancelled)
            }
            task.expirationHandler = { work.cancel() }
        }
        return true
    }

    static func request(for date: Date, now: Date = Date()) -> BGAppRefreshTaskRequest {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = max(date, now.addingTimeInterval(15 * 60))
        return request
    }

    func schedule(_ next: Date?) {
        guard let next else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
            schedulingFailed = false
            return
        }
        guard registered else { schedulingFailed = true; return }
        do {
            try BGTaskScheduler.shared.submit(Self.request(for: next))
            schedulingFailed = false
        } catch {
            schedulingFailed = true
        }
    }

    private func run() async -> Bool {
        // Keep a retry if iOS ends this task before the encrypted library opens.
        schedule(Date().addingTimeInterval(3600))
        do {
            try await library.ensureLoaded()
            defer { schedule(library.nextAutoRefresh) }
            return await library.refreshDueSubscriptions(tunnel: tunnel)
        } catch {
            return false
        }
    }
}

enum Page { case home, profiles, diagnostics, settings }

extension TunnelController {
    var active: Bool { status != .invalid && status != .disconnected }
    var locked: Bool { busy || active }

    var stateTitle: LocalizedStringKey {
        if !configurationKnown { return "Unavailable" }
        if reconnecting { return "Reconnecting" }
        if connecting { return "Connecting" }
        return switch status {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnecting: "Disconnecting"
        case .reasserting: "Reconnecting"
        case .invalid, .disconnected: "Disconnected"
        @unknown default: "Unavailable"
        }
    }
}

private struct RootView: View {
    @EnvironmentObject private var refresh: RefreshDelegate
    @Environment(Library.self) private var library
    @Environment(TunnelController.self) private var tunnel
    @Environment(\.scenePhase) private var phase
    @State private var page = Page.home
    @State private var loaded = false
    @State private var readyToRefresh = false
    @State private var loadError: String?
    @State private var confirmReset = false
    @State private var editor: Editor?
    @State private var fileError: String?
    @State private var inboxBusy = false
    @State private var lastCheck: Date?

    private var currentProfile: Profile? {
        tunnel.active ? tunnel.activeProfile(in: library.profiles) : library.selected
    }

    private var refreshSources: [UUID] {
        guard phase == .active, loaded, readyToRefresh, editor == nil, !inboxBusy else { return [] }
        return library.subscriptions.filter(\.autoRefresh).map(\.id)
    }

    private var safeToReset: Bool {
        library.canReset && !library.busy && tunnel.configurationKnown &&
            !tunnel.locked && tunnel.configurations.isEmpty
    }

    var body: some View {
        Group {
            if let loadError = loadError ?? library.recoveryReason?.localizedDescription {
                NavigationStack {
                    List {
                        Section {
                            Text(loadError)
                            Button("Try again") { Task { await load() } }
                                .disabled(library.busy)
                            if library.canReset {
                                Button("Reset library", role: .destructive) { confirmReset = true }
                                    .disabled(!safeToReset)
                            }
                        } footer: {
                            if library.canReset && !tunnel.configurations.isEmpty {
                                Text("Disconnect and remove the VPN configuration before you reset the library.")
                            }
                        }
                        VPNSettingsSection()
                    }
                    .navigationTitle("Library unavailable")
                    .confirmationDialog("Reset library?", isPresented: $confirmReset, titleVisibility: .visible) {
                        Button("Reset library", role: .destructive) {
                            Task {
                                await tunnel.load()
                                guard safeToReset else { return }
                                await load(reset: true)
                            }
                        }
                    } message: {
                        Text("This permanently deletes all saved profiles and subscriptions from this iPhone.")
                    }
                }
            } else if loaded {
                tabs.disabled(inboxBusy)
            } else {
                ProgressView()
            }
        }
        .sheet(item: $editor, onDismiss: { Task { await checkInbox() } }) { ProfileEditor(editor: $0) }
        .alert("Cannot update profiles", isPresented: Binding(
            get: { fileError != nil }, set: { if !$0 { fileError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(fileError ?? "") }
        .onChange(of: library.nextAutoRefresh) {
            if loaded { refresh.schedule(library.nextAutoRefresh) }
        }
        .onChange(of: phase) {
            if phase != .active { readyToRefresh = false }
            if phase == .background && loaded { refresh.schedule(library.nextAutoRefresh) }
        }
        .onChange(of: currentProfile) { lastCheck = nil }
        .onChange(of: tunnel.sessionID) { lastCheck = nil }
        .task(id: phase) {
            lastCheck = nil
            guard phase == .active else { return }
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await _ in monitor {
                if Task.isCancelled { return }
                lastCheck = nil
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            if !loaded || library.recoveryReason != nil { await load() }
            await tunnel.load()
            await checkInbox()
            if !Task.isCancelled { readyToRefresh = true }
        }
        .task(id: refreshSources) {
            guard !refreshSources.isEmpty else { return }
            while !Task.isCancelled, let next = library.nextAutoRefresh {
                let wait = min(next.timeIntervalSinceNow, 86400)
                if wait > 0 {
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                    continue
                }
                guard !Task.isCancelled, !refreshSources.isEmpty else { return }
                await library.refreshDueSubscriptions(tunnel: tunnel)
                if let retry = library.nextAutoRefresh, retry <= Date() {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                }
            }
        }
        .task(id: phase == .active ? tunnel.samplingSession : nil) {
            guard let session = tunnel.samplingSession else { return }
            while phase == .active && tunnel.samplingSession == session && !Task.isCancelled {
                await tunnel.refreshStats()
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            }
        }
        .alert("Connection error", isPresented: Binding(
            get: { tunnel.error != nil }, set: { if !$0 { tunnel.error = nil } }
        )) {
            Button("OK") { tunnel.error = nil }
        } message: {
            Text(tunnel.error ?? "")
        }
    }

    private var tabs: some View {
        TabView(selection: $page) {
            NavigationStack { HomeView(page: $page, lastCheck: lastCheck, editor: $editor) }
                .tabItem { Label("Connection", systemImage: "power.circle") }.tag(Page.home)
            NavigationStack { ProfilesView(editor: $editor) }
                .tabItem { Label("Profiles", systemImage: "square.stack.3d.up") }.tag(Page.profiles)
            NavigationStack {
                DiagnosticsView(profile: currentProfile,
                    stats: tunnel.stats, connected: tunnel.status == .connected,
                    sessionID: tunnel.sessionID, statsUnavailable: tunnel.statsUnavailable,
                    configurationKnown: tunnel.configurationKnown) { profile, date in
                        if profile == currentProfile { lastCheck = date }
                    }
            }
            .tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }.tag(Page.diagnostics)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(Page.settings)
        }
    }

    private func checkInbox() async {
        guard phase == .active, loaded, editor == nil, !inboxBusy else { return }
        inboxBusy = true
        defer { inboxBusy = false }
        do {
            if let data = try await Task.detached(priority: .userInitiated, operation: { try ImportInbox.take() }).value {
                editor = .intake(data)
            }
        } catch {
            fileError = String(localized: "Cannot read the shared item. Share it again or choose a file.")
        }
    }

    private func load(reset: Bool = false) async {
        loaded = false
        do {
            if reset {
                try await library.resetAfterConfirmation(sessions: ProfileSecretReader())
                #if DEBUG
                tunnel.forgetRecovery()
                #endif
            } else { try await library.ensureLoaded() }
            loadError = nil
            loaded = true
            refresh.schedule(library.nextAutoRefresh)
        } catch {
            loadError = error.localizedDescription
        }
    }
}
