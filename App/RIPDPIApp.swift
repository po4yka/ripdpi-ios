import Network
import NetworkExtension
import SwiftUI

@main
struct RIPDPIApp: App {
    @State private var library = Library()
    @State private var tunnel = TunnelController()
    @AppStorage("appearance") private var appearance = "system"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .environment(tunnel)
                .preferredColorScheme(appearance == "system" ? nil : appearance == "dark" ? .dark : .light)
                .tint(.accentColor)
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
    @Environment(Library.self) private var library
    @Environment(TunnelController.self) private var tunnel
    @Environment(\.scenePhase) private var phase
    @State private var page = Page.home
    @State private var loaded = false
    @State private var loadError: String?
    @State private var confirmReset = false
    @State private var editor: Editor?
    @State private var lastCheck: Date?

    private var currentProfile: Profile? {
        tunnel.active ? tunnel.activeProfile(in: library.profiles) : library.selected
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
                tabs
            } else {
                ProgressView()
            }
        }
        .sheet(item: $editor) { ProfileEditor(editor: $0) }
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
            if (!loaded || library.recoveryReason != nil) && !library.busy { await load() }
            await tunnel.load()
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

    private func load(reset: Bool = false) async {
        loaded = false
        do {
            if reset { try await library.resetAfterConfirmation() }
            else { try await library.load() }
            loadError = nil
            loaded = true
        } catch {
            loadError = error.localizedDescription
        }
    }
}
