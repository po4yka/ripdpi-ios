import SwiftUI

struct SettingsView: View {
    @Environment(TunnelController.self) private var tunnel
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("defaultDNS") private var defaultDNS = ""
    @AppStorage("disconnectOnSleep") private var disconnectOnSleep = false
    @State private var dns = ""
    @State private var confirm = false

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
                LabeledContent("Default DNS") {
                    TextField("IPv4 address", text: $dns)
                        .autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("defaultDNS")
                }
                if dns != defaultDNS {
                    Button("Save DNS") { defaultDNS = dns }
                        .disabled(!dns.isEmpty && !Profile.validDNS(dns))
                }
            } footer: {
                Text("Applies to new profiles and subscriptions. Leave empty to enter DNS for each profile.")
            }
            Section {
                Toggle("Disconnect on sleep", isOn: $disconnectOnSleep)
                if tunnel.configuredProfileID != nil {
                    Button("Remove VPN configuration", role: .destructive) { confirm = true }
                        .disabled(tunnel.locked)
                }
            } footer: {
                Text("Sleep settings take effect on the next connection.")
            }
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                Link("Source code", destination: URL(string: "https://github.com/po4yka/ripdpi-ios")!)
            } footer: {
                Text("Profiles and subscription URLs are encrypted on this device. iOS stores the installed VPN configuration separately.")
            }
        }
        .navigationTitle("Settings")
        .scrollDismissesKeyboard(.immediately)
        .onAppear { dns = defaultDNS }
        .confirmationDialog("Remove VPN configuration?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await tunnel.removeConfiguration() } }
        } message: {
            Text("Your saved profiles and subscriptions will remain on this device.")
        }
    }
}
