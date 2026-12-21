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
        switch status {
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

    var body: some View {
        Group {
            if let loadError {
                ContentUnavailableView {
                    Label("Library unavailable", systemImage: "lock")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Try again") { load() }
                }
            } else if loaded {
                tabs
            } else {
                ProgressView()
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            if !loaded { load() }
            await tunnel.load()
        }
        .task(id: phase == .active && tunnel.status == .connected) {
            while phase == .active && tunnel.status == .connected && !Task.isCancelled {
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
            NavigationStack { HomeView(page: $page) }
                .tabItem { Label("Connection", systemImage: "power.circle") }.tag(Page.home)
            NavigationStack { ProfilesView() }
                .tabItem { Label("Profiles", systemImage: "square.stack.3d.up") }.tag(Page.profiles)
            NavigationStack {
                DiagnosticsView(profile: tunnel.active
                    ? library.profiles.first { $0.id == tunnel.configuredProfileID } : library.selected,
                    stats: tunnel.stats, connected: tunnel.status == .connected)
            }
            .tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }.tag(Page.diagnostics)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(Page.settings)
        }
    }

    private func load() {
        do {
            try library.load()
            loadError = nil
            loaded = true
        } catch {
            loadError = error.localizedDescription
        }
    }
}
