import NetworkExtension
import SwiftUI

struct DNSFields: View {
    @Binding var dns: DNSInput
    var trojan: Bool?
    var addressID = "dns"

    var body: some View {
        Picker("DNS transport", selection: $dns.mode) {
            Text("Plain DNS").tag(DNSInput.Mode.plain)
            Text(verbatim: "DoH").tag(DNSInput.Mode.doh)
            Text(verbatim: "DoT").tag(DNSInput.Mode.dot)
            Text(verbatim: "DoQ").tag(DNSInput.Mode.doq)
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("dnsTransport")
        if dns.mode != .plain {
            TextField("DNS server name", text: $dns.host)
                .textInputAutocapitalization(.never).keyboardType(.URL)
                .autocorrectionDisabled().accessibilityIdentifier("dnsHost")
            if trojan == nil, dns.mode != .doq {
                Toggle("Direct DNS for Trojan only", isOn: $dns.trojanOnly)
                    .accessibilityIdentifier("dnsTrojan")
            }
        }
        TextField("DNS server addresses", text: $dns.addresses)
            .keyboardType(.asciiCapable).textInputAutocapitalization(.never)
            .autocorrectionDisabled().accessibilityIdentifier(addressID)
    }
}

struct DNSHelp: View {
    let dns: DNSInput
    var trojan: Bool?

    var body: some View {
        if dns.mode != .plain {
            if dns.direct(trojan: trojan) {
                Text("Encrypted DNS connects outside the VPN. The resolver sees your network IP address.")
            } else {
                Text("Encrypted DNS uses the SOCKS5 proxy.")
            }
            if dns.mode == .doh {
                Text("Use the TLS name and IP addresses of one resolver. DoH uses /dns-query on port 443.")
            } else {
                Text("Use the TLS name and IP addresses of one resolver. DoT and DoQ use port 853.")
            }
            Text("Enter up to three IP addresses of the same resolver, separated by commas.")
        } else {
            Text("Enter up to three IPv4 or IPv6 addresses, separated by commas. The VPN switches to the next DNS server if the current one fails.")
        }
    }
}

struct SettingsView: View {
    @Environment(TunnelController.self) private var tunnel
    private static let engineRevision: String = {
        guard let url = Bundle.main.url(forResource: "RipdpiKit", withExtension: "revision"),
              let value = try? String(contentsOf: url, encoding: .utf8) else { return "—" }
        return String(value.prefix(12))
    }()
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("defaultDNS") private var defaultDNS = ""
    @AppStorage("disconnectOnSleep") private var disconnectOnSleep = false
    @State private var dns = DNSInput()

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
            }
            Section {
                DNSFields(dns: $dns, addressID: "defaultDNS")
                if dns != DNSInput(defaultDNS) {
                    let input = try? dns.value()
                    let value = input == "" ? "" : input.flatMap(ServerResolution.canonicalDNS)
                    Button("Save DNS") {
                        guard let value else { return }
                        defaultDNS = value
                        dns = DNSInput(value)
                    }
                    .disabled(value == nil)
                }
            } header: {
                Text("Default DNS")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    DNSHelp(dns: dns)
                    Text("Applies to new profiles and subscriptions. Leave empty to enter DNS for each profile.")
                }
            }
            Section {
                Toggle("Disconnect on sleep", isOn: $disconnectOnSleep)
                if tunnel.configurationKnown, !tunnel.needsRepair,
                   let installed = tunnel.configurations.first?.installed,
                   installed.disconnectOnSleep != disconnectOnSleep {
                    Label("Pending until the next connection", systemImage: "clock")
                    LabeledContent("Installed setting") {
                        Text(installed.disconnectOnSleep ? LocalizedStringKey("On") : "Off")
                    }
                }
            } footer: {
                Text("Sleep settings apply when you connect or reconnect in this app.")
            }
            VPNSettingsSection()
            Section {
                NavigationLink("Privacy policy") { PrivacyPolicyView() }
                    .accessibilityIdentifier("privacyLink")
                NavigationLink("Licenses") { LicenseView() }
                    .accessibilityIdentifier("licenseLink")
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("Build", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—")
                LabeledContent("Engine revision", value: Self.engineRevision)
                    .monospacedDigit().textSelection(.enabled)
                Link("Source code", destination: URL(string: "https://github.com/po4yka/ripdpi-ios")!)
            } footer: {
                Text("Profiles and subscription URLs are encrypted on this device. iOS stores the installed VPN configuration separately.")
            }
        }
        .navigationTitle("Settings")
        .scrollDismissesKeyboard(.immediately)
        .onAppear { dns = DNSInput(defaultDNS) }
    }
}

struct VPNSettingsSection: View {
    @Environment(TunnelController.self) private var tunnel
    @State private var removal: VPNConfiguration?

    var body: some View {
        if tunnel.supported && (tunnel.reconnecting || tunnel.active || !tunnel.configurationKnown || !tunnel.configurations.isEmpty) {
            Section {
                if tunnel.reconnecting {
                    Button("Cancel") { tunnel.disconnect() }
                } else if tunnel.active {
                    Button("Disconnect") { tunnel.disconnect() }
                        .disabled(tunnel.status == .disconnecting)
                }
                if !tunnel.configurationKnown {
                    Button("Reload VPN settings") { Task { await tunnel.load() } }
                        .disabled(tunnel.busy)
                } else {
                    ForEach(tunnel.configurations) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.name).font(.headline)
                            if let profile = item.installed {
                                Text(verbatim: "\(Profile.endpoint(profile.server, Int(profile.port))) · DNS \(Profile.displayDNS(profile.dns))")
                                    .monospacedDigit().font(.subheadline)
                            } else {
                                Text("Invalid VPN configuration").foregroundStyle(.secondary)
                            }
                            Button("Remove VPN configuration", role: .destructive) { removal = item }
                                .disabled(tunnel.busy || !item.status.permitsConfigurationChange)
                        }
                        .privacySensitive()
                    }
                }
            } footer: {
                if tunnel.needsRepair {
                    Text("Remove invalid or duplicate VPN configurations before you connect.")
                } else if !tunnel.configurationKnown && !tunnel.busy {
                    Text("Could not read the VPN configuration.")
                }
            }
            .confirmationDialog("Remove VPN configuration?", isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }
            ), titleVisibility: .visible, presenting: removal) { item in
                Button("Remove", role: .destructive) { Task { await tunnel.removeConfiguration(id: item.id) } }
            } message: { item in
                Text(item.name)
                Text("Your saved profiles and subscriptions will remain on this device.")
            }
        }
    }
}
