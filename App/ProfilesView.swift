import NetworkExtension
import SwiftUI

struct ProfilesView: View {
    @EnvironmentObject private var refresh: RefreshDelegate
    @Environment(Library.self) private var library
    @Environment(TunnelController.self) private var tunnel
    @Binding var editor: Editor?
    @State private var search = ""
    @State private var error: String?
    @State private var deletion: Deletion?
    @State private var enableRefresh: Subscription?

    private enum Deletion {
        case profile(Profile)
        case subscription(Subscription)
    }

    var body: some View {
        List {
            if library.profiles.isEmpty {
                ContentUnavailableView("No profiles", systemImage: "square.stack.3d.up")
                    .listRowBackground(Color.clear)
                Section {
                    addButtons
                }
            } else {
                let grouped = Dictionary(grouping: library.profiles, by: \.subscriptionID)
                let saved = grouped[nil] ?? []
                let local = matches(saved)
                if !local.isEmpty {
                    let title: LocalizedStringKey = saved.contains(where: { $0.origin == .imported }) ? "Local profiles" : "Manual"
                    Section(title) { rows(local) }
                }
                ForEach(library.subscriptions) { source in
                    let all = grouped[source.id] ?? []
                    let visible = matches(all)
                    if search.isEmpty || !visible.isEmpty {
                        Section {
                            rows(visible)
                            Toggle("Refresh daily", isOn: Binding(
                                get: { source.autoRefresh },
                                set: { enabled in
                                    if enabled { enableRefresh = source }
                                    else { setRefresh(false, source) }
                                }))
                                .disabled(library.busy)
                                .accessibilityIdentifier("dailyRefresh")
                            HStack {
                                Button("Refresh", systemImage: "arrow.clockwise") { editor = .refresh(source) }
                                Spacer()
                                Button("Delete subscription", systemImage: "trash", role: .destructive) {
                                    deletion = .subscription(source)
                                }.labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .disabled(library.busy || library.isRefreshing(source))
                        } header: {
                            Text(source.name).textCase(nil)
                        } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                if library.isRefreshing(source) {
                                    Text("Refreshing…")
                                } else if library.autoRefreshFailures.contains(source.id) {
                                    Text("Automatic refresh failed. Refresh manually to review changes.")
                                        .foregroundStyle(.orange)
                                }
                                if source.autoRefresh && refresh.schedulingFailed {
                                    Text("Background refresh is unavailable. Open RIPDPI to refresh.")
                                }
                                Text("Last update: \(source.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                            }
                        }
                    }
                }
                if matches(library.profiles).isEmpty { ContentUnavailableView.search(text: search) }
            }
        }
        .searchable(text: $search, prompt: "Name or server")
        .navigationTitle("Profiles")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu { addButtons } label: { Label("Add", systemImage: "plus") }
                    .accessibilityIdentifier("addMenu")
            }
        }
        .alert("Cannot update profiles", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .confirmationDialog("Refresh this subscription daily?", isPresented: Binding(
            get: { enableRefresh != nil }, set: { if !$0 { enableRefresh = nil } }
        ), titleVisibility: .visible, presenting: enableRefresh) { source in
            Button("Enable daily refresh") { setRefresh(true, source) }
            Button("Cancel", role: .cancel) {}
        } message: { source in
            Text("RIPDPI will contact \(source.host) and apply profile and password changes without asking each time. This can remove profiles. It will not start the VPN.")
        }
        .confirmationDialog("Delete from this iPhone?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), titleVisibility: .visible, presenting: deletion) { item in
            Button("Delete", role: .destructive) { Task { await remove(item) } }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            switch item {
            case .profile(let profile): Text(profile.name)
            case .subscription: Text("This also removes all profiles from the subscription.")
            }
        }
    }

    @ViewBuilder private var addButtons: some View {
        Button("Import profiles", systemImage: "qrcode.viewfinder") { editor = .intake(nil) }
            .accessibilityIdentifier("importProfiles")
        Button("Add profile", systemImage: "plus") { editor = .manual(nil) }
        Button("Add subscription", systemImage: "link") { editor = .subscription }
    }

    private func matches(_ profiles: [Profile]) -> [Profile] {
        profiles.filter { search.isEmpty || $0.name.localizedStandardContains(search) || $0.server.contains(search) }
    }

    private func rows(_ profiles: [Profile]) -> some View {
        ForEach(profiles) { profile in
            HStack(spacing: 12) {
                Button {
                    Task { @MainActor in
                        guard !tunnel.locked, !library.busy else { return }
                        do { try await library.select(profile.id) } catch { self.error = error.localizedDescription }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: library.selectedID == profile.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(library.selectedID == profile.id ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).foregroundStyle(.primary)
                            if profile.transport == .trojan {
                                Label("Trojan", systemImage: "exclamationmark.triangle")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            Group {
                                switch ProfileUse.state(of: profile, selectedID: library.selectedID,
                                                        known: tunnel.configurationKnown,
                                                        configurations: tunnel.configurations) {
                                case .active: Label("In use", systemImage: "checkmark.shield")
                                case .installed: Text("Installed in iOS").foregroundStyle(.secondary)
                                case .next: Text("Next connection in RIPDPI").foregroundStyle(.secondary)
                                case .differentRevision:
                                    Label("iOS has a different version", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(.orange)
                                case nil: EmptyView()
                                }
                            }
                            .font(.caption)
                            Text("\(profile.server):\(String(profile.port))")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }.privacySensitive()
                        Spacer()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(library.selectedID == profile.id ? .isSelected : [])
                .disabled(tunnel.locked || library.busy)
                if profile.subscriptionID == nil, profile.transport != .trojan {
                    Button("Edit profile", systemImage: "pencil") {
                        if canChange([profile]) { editor = .manual(profile) }
                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .swipeActions {
                if profile.subscriptionID == nil {
                    Button("Delete", role: .destructive) { deletion = .profile(profile) }
                }
            }
        }
    }

    private func setRefresh(_ enabled: Bool, _ source: Subscription) {
        Task { @MainActor in
            do { try await library.setAutoRefresh(enabled, for: source.id) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func canChange(_ profiles: [Profile]) -> Bool {
        error = tunnel.changeError(for: profiles)
        return error == nil
    }

    private func remove(_ item: Deletion) async {
        do {
            switch item {
            case .profile(let profile):
                guard canChange([profile]) else { return }
                try await library.deleteProfile(profile.id)
            case .subscription(let source):
                guard canChange(library.profiles.filter { $0.subscriptionID == source.id }) else { return }
                try await library.deleteSubscription(source.id)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
