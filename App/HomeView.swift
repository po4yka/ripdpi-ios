import SwiftUI
import NetworkExtension

struct HomeView: View {
    @Binding var page: Page
    var lastCheck: Date?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(Library.self) private var library
    @Environment(TunnelController.self) private var tunnel
    @AppStorage("disconnectOnSleep") private var disconnectOnSleep = false
    @Binding var editor: Editor?
    @State private var confirm = false

    private var profile: Profile? {
        tunnel.active ? tunnel.activeProfile(in: library.profiles) : library.selected
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                ZStack {
                    ForEach(0..<3) { index in
                        Circle()
                            .fill(Color.accentColor.opacity(tunnel.active ? 0.10 : 0.04))
                            .overlay(Circle().stroke(Color.accentColor.opacity(0.13)))
                            .padding(CGFloat(index) * 19)
                    }
                    Image("Mark")
                        .resizable().scaledToFit()
                        .foregroundStyle(tunnel.active ? Color.accentColor : Color.primary)
                        .padding(60)
                }
                .frame(width: 222, height: 222)
                .accessibilityHidden(true)
                .padding(.top, 14)

                VStack(spacing: 7) {
                    Text(tunnel.stateTitle).font(.title.bold())
                    if let profile {
                        Button { page = .profiles } label: {
                            HStack {
                                Text(profile.name).lineLimit(2)
                                Image(systemName: "chevron.right").font(.caption.bold())
                            }
                        }
                        .accessibilityIdentifier("currentProfile")
                    } else if tunnel.active {
                        Text("The active profile is unavailable.").foregroundStyle(.secondary)
                    } else {
                        Text("No profile selected").foregroundStyle(.secondary)
                    }
                }

                if let selected = library.selected, !tunnel.configurations.isEmpty,
                   ProfileUse.state(of: selected, selectedID: library.selectedID,
                                    known: tunnel.configurationKnown, configurations: tunnel.configurations) == .next {
                    if tunnel.active {
                        LabeledContent("Next connection in RIPDPI", value: selected.name)
                            .privacySensitive().font(.subheadline)
                    } else {
                        Text("Connecting in RIPDPI will replace the profile installed in iOS.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                if let lastCheck {
                    LabeledContent("Last server check") { Text(lastCheck, style: .time) }
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                actions
                    .controlSize(.large)
                    .font(.headline)
                    .padding(.horizontal, 12)

                if (!tunnel.configurationKnown && !tunnel.busy) || tunnel.needsRepair {
                    Button("Review VPN settings") { page = .settings }
                }
                if tunnel.status == .connected {
                    Button("Check the proxy") { page = .diagnostics }
                    Text("The VPN status does not verify internet access.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let profile {
                    VStack(spacing: 14) {
                        LabeledContent("SOCKS5", value: "\(profile.server):\(String(profile.port))")
                        Divider()
                        LabeledContent("DNS", value: profile.dns)
                    }
                    .monospacedDigit()
                    .privacySensitive()
                    .padding(18)
                    .background(.background, in: RoundedRectangle(cornerRadius: 20))
                }

                if !tunnel.supported {
                    Label("VPN connections require a physical iPhone.", systemImage: "iphone")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 510)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("RIPDPI")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Connect to this SOCKS5 server?", isPresented: $confirm, titleVisibility: .visible) {
            if let profile {
                Button("Connect") {
                    Task {
                        guard library.selected == profile, !library.busy, !library.isRefreshing(profile),
                              tunnel.configurationKnown, !tunnel.needsRepair else { return }
                        await tunnel.connect(profile, disconnectOnSleep: disconnectOnSleep)
                    }
                }
            }
        } message: {
            Text("SOCKS5 does not encrypt traffic. The server can see destinations and unencrypted data. The DNS resolver receives domain queries. Use only services and networks you trust.")
        }
    }

    @ViewBuilder private var actions: some View {
        if tunnel.reconnecting || tunnel.connecting {
            primary("Cancel") { tunnel.disconnect() }
        } else if tunnel.active {
            primary("Disconnect") { tunnel.disconnect() }
                .disabled(tunnel.status == .disconnecting)
            if tunnel.status == .connected, let profile {
                Button("Reconnect") {
                    Task {
                        guard !library.busy, tunnel.activeProfile(in: library.profiles) == profile else { return }
                        await tunnel.reconnect(profile, disconnectOnSleep: disconnectOnSleep)
                    }
                }
                .disabled(tunnel.busy || library.busy || tunnel.needsRepair)
            }
        } else if let profile {
            primary("Connect") { confirm = true }
                .disabled(!tunnel.supported || !tunnel.configurationKnown || tunnel.needsRepair ||
                          tunnel.busy || library.busy || library.isRefreshing(profile))
        } else if library.profiles.isEmpty {
            VStack(spacing: 10) {
                Text("Profiles stay on this iPhone. The proxy sees traffic destinations. The DNS server sees domain names. Subscriptions are downloaded only after confirmation.")
                    .font(.footnote).foregroundStyle(.secondary)
                primary("Import profiles") { editor = .intake(nil) }
                    .accessibilityIdentifier("importProfiles")
                Button("Add profile") { editor = .manual(nil) }
                    .accessibilityIdentifier("addProfile")
                Button("Add subscription") { editor = .subscription }
                    .accessibilityIdentifier("addSubscription")
            }
        } else {
            primary("Select profile") { page = .profiles }
        }
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                if tunnel.busy { ProgressView().tint(colorScheme == .dark ? .black : .white) }
                Text(title).foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
    }
}
