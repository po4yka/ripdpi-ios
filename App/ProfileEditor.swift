import SwiftUI

enum Editor: Identifiable {
    case manual(Profile?)
    case subscription

    var id: String {
        switch self {
        case .manual(let profile): profile?.id.uuidString ?? "manual"
        case .subscription: "subscription"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .manual(.none): "Add profile"
        case .manual(.some): "Edit profile"
        case .subscription: "Add subscription"
        }
    }
}

struct ProfileEditor: View {
    let editor: Editor
    @Environment(\.dismiss) private var dismiss
    @Environment(Library.self) private var library
    @Environment(TunnelController.self) private var tunnel
    @AppStorage("defaultDNS") private var defaultDNS = ""
    @State private var name = ""
    @State private var server = ""
    @State private var port = "1080"
    @State private var dns = ""
    @State private var url = ""
    @State private var pending: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier("profileName")
                        .textInputAutocapitalization(.words)
                    switch editor {
                    case .manual:
                        TextField("Server IPv4 address", text: $server)
                            .keyboardType(.numbersAndPunctuation)
                            .accessibilityIdentifier("server")
                        LabeledContent("Port") {
                            TextField("Port", text: $port)
                                .accessibilityIdentifier("port")
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.numberPad)
                        }
                    case .subscription:
                        SecureField("HTTPS subscription URL", text: $url)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("subscriptionURL")
                    }
                    TextField("DNS IPv4 address", text: $dns)
                        .keyboardType(.numbersAndPunctuation)
                        .accessibilityIdentifier("dns")
                } footer: {
                    switch editor {
                    case .manual:
                        Text("Use SOCKS5 without authentication. The UDP relay must use the server’s IP address. DNS needs a different address.")
                    case .subscription:
                        Text("Import SOCKS5 links, a Base64 list or sing-box SOCKS outbounds. The app contacts this URL only when you import or refresh.")
                        Text("On import or refresh, the subscription server receives your IP address and the full URL, including any token in the query.")
                    }
                }
                .disabled(pending != nil)
                .autocorrectionDisabled()
                if let error {
                    Text(error).foregroundStyle(.red).accessibilityIdentifier("editorError")
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(editor.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pending?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if pending != nil {
                        ProgressView()
                    } else {
                        Button("Save") { save() }.accessibilityIdentifier("saveProfile")
                    }
                }
            }
            .onAppear {
                if case let .manual(.some(profile)) = editor {
                    name = profile.name
                    server = profile.server
                    port = String(profile.port)
                    dns = profile.dns
                } else {
                    dns = defaultDNS
                }
            }
            .interactiveDismissDisabled(pending != nil)
        }
    }

    private func save() {
        error = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                let dns = dns.trimmingCharacters(in: .whitespacesAndNewlines)
                switch editor {
                case .manual(let old):
                    if let old, let reason = tunnel.changeError(for: [old]) {
                        error = reason
                        return
                    }
                    try await library.save(Profile(id: old?.id ?? UUID(), name: name,
                                                   server: server.trimmingCharacters(in: .whitespacesAndNewlines),
                                                   port: Int(port) ?? 0, dns: dns))
                case .subscription:
                    try await library.addSubscription(name: name, url: url, dns: dns)
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
