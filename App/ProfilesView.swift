import SwiftUI

struct ProfilesView: View {
    @Environment(Library.self) private var library
    @Environment(TunnelController.self) private var tunnel
    @State private var editor: Editor?
    @State private var search = ""
    @State private var refreshing: UUID?
    @State private var error: String?
    @State private var deletion: Deletion?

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
                let local = matches(grouped[nil] ?? [])
                if !local.isEmpty {
                    Section("Manual") { rows(local) }
                }
                ForEach(library.subscriptions) { source in
                    let all = grouped[source.id] ?? []
                    let visible = matches(all)
                    if search.isEmpty || !visible.isEmpty {
                        Section {
                            rows(visible)
                            HStack {
                                Button { refresh(source, profiles: all) } label: {
                                    if refreshing == source.id { ProgressView() }
                                    else { Label("Refresh", systemImage: "arrow.clockwise") }
                                }
                                Spacer()
                                Button("Delete subscription", systemImage: "trash", role: .destructive) {
                                    deletion = .subscription(source)
                                }.labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .disabled(refreshing != nil)
                        } header: {
                            Text(source.name).textCase(nil)
                        } footer: {
                            Text(source.updatedAt, style: .relative)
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
        .sheet(item: $editor) { ProfileEditor(editor: $0) }
        .alert("Cannot update profiles", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .confirmationDialog("Delete from this iPhone?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), titleVisibility: .visible, presenting: deletion) { item in
            Button("Delete", role: .destructive) { remove(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            switch item {
            case .profile(let profile): Text(profile.name)
            case .subscription: Text("This also removes all profiles from the subscription.")
            }
        }
    }

    @ViewBuilder private var addButtons: some View {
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
                    do { try library.select(profile.id) } catch { self.error = error.localizedDescription }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: library.selectedID == profile.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(library.selectedID == profile.id ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).foregroundStyle(.primary)
                            Text("\(profile.server):\(String(profile.port))")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }.privacySensitive()
                        Spacer()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(library.selectedID == profile.id ? .isSelected : [])
                .disabled(tunnel.locked || refreshing != nil)
                if profile.subscriptionID == nil {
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

    private func canChange(_ profiles: [Profile]) -> Bool {
        if tunnel.busy || profiles.contains(where: { $0.id == tunnel.configuredProfileID }) {
            error = String(localized: "Remove the VPN configuration in Settings before changing this profile.")
            return false
        }
        return true
    }

    private func refresh(_ source: Subscription, profiles: [Profile]) {
        guard canChange(profiles), refreshing == nil else { return }
        refreshing = source.id
        Task {
            defer { refreshing = nil }
            do {
                try await library.refresh(source.id) {
                    !tunnel.busy && !profiles.contains { $0.id == tunnel.configuredProfileID }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func remove(_ item: Deletion) {
        do {
            switch item {
            case .profile(let profile):
                guard canChange([profile]) else { return }
                try library.deleteProfile(profile.id)
            case .subscription(let source):
                guard canChange(library.profiles.filter { $0.subscriptionID == source.id }) else { return }
                try library.deleteSubscription(source.id)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
