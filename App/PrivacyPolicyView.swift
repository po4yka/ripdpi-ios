import SwiftUI

struct PrivacyPolicyView: View {
    var body: some View {
        List {
            Section("On this iPhone") {
                Text("RIPDPI encrypts profiles and subscription URLs with a key that stays on this iPhone. The library is excluded from backups. iOS stores the installed VPN configuration separately.")
                Text("Trojan profiles store the TLS name and password in the Keychain. Only RIPDPI and its VPN extension can read them while the iPhone is unlocked. Deleting a profile or subscription removes its credentials.")
                Text("QR codes are read on this iPhone. Shared items wait in a protected file for up to five minutes. RIPDPI removes the file when it reads the item or finds that it has expired. The VPN extension cannot read it.")
                Text("Remove the VPN configuration in Settings. Delete profiles and subscriptions in Profiles.")
            }
            Section("Network requests") {
                Text("SOCKS5 does not encrypt traffic. The server can see destinations and unencrypted data. The DNS resolver receives domain queries. Use only services and networks you trust.")
                Text("DoH and DoT use the SOCKS5 proxy. DoQ and encrypted DNS for Trojan connect outside the VPN. With direct DNS, the resolver sees your network IP address and the names you request.")
                Text("Before a VPN connection or a server check, iOS may send the server name to a DNS resolver. A manual HTTPS check sends the URL and your network address to the test server. The expected text stays on this iPhone.")
                Text("When DNS returns several usable addresses, RIPDPI may test TCP connections to them before it starts the VPN or checks the server. These tests send no passwords or app data. The VPN excludes only the selected server address from its routes.")
                Text("When you import or refresh a subscription, the provider receives the URL and your network address. This includes daily requests if you enable automatic refresh. The server check contacts the selected proxy. The optional DNS check tries the configured resolvers through the proxy. If the VPN switches resolvers, the next resolver receives subsequent queries.")
            }
            Section("Diagnostics") {
                Text("RIPDPI does not track you or send analytics to the developer. A report leaves the app only when you share it. It excludes addresses, profile names and subscription links.")
            }
        }
        .navigationTitle("Privacy policy")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("privacyPolicy")
    }
}

struct LicenseView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: "RIPDPI · © 2026 Nikita Pochaev")
                if let url = Bundle.main.url(forResource: "RIPDPI", withExtension: "txt"),
                   let license = try? String(contentsOf: url, encoding: .utf8) {
                    Text(verbatim: license).font(.footnote).textSelection(.enabled)
                } else {
                    Link("RIPDPI", destination: URL(string: "https://github.com/po4yka/ripdpi-ios/blob/main/Licenses/RIPDPI.txt")!)
                }
            }
            .padding()
        }
        .navigationTitle("Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }
}
