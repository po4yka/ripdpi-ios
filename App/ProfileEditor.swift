import SwiftUI

enum Editor: Identifiable {
    case manual(Profile?)
    case subscription
    case intake(Data?)
    case refresh(Subscription)

    var id: String {
        switch self {
        case .manual(let profile): profile?.id.uuidString ?? "manual"
        case .subscription: "subscription"
        case .intake: "import"
        case .refresh(let source): source.id.uuidString
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .manual(.none): "Add profile"
        case .manual(.some): "Edit profile"
        case .subscription: "Add subscription"
        case .intake: "Import profiles"
        case .refresh: "Refresh subscription"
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
    #if DEBUG
    @State private var trojan = false
    @State private var serverName = ""
    @State private var password = ""
    #endif
    @State private var dns = DNSInput()
    @State private var allowDirectDNS = false
    @State private var url = ""
    @State private var input: Data?
    @State private var request: Request?
    @State private var review: ImportReview?
    @State private var pending: Task<Void, Never>?
    @State private var error: String?
    @State private var initialized = false

    private enum Request {
        case add(String, URL, String)
        case refresh(Subscription)

        var host: String {
            switch self {
            case .add(_, let address, _): ProfileImport.displayHost(address)
            case .refresh(let source): source.host
            }
        }
    }

    private var choosing: Bool {
        if case .intake = editor { return input == nil && request == nil && review == nil }
        return false
    }

    private var canEdit: Bool {
        if case .refresh = editor { return false }
        return review != nil || request != nil
    }

    #if DEBUG
    private var tlsName: String {
        let explicit = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        return ServerResolution.canonicalHostname(server.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    }
    #endif

    private var manualTrojan: Bool? {
        guard case .manual = editor else { return nil }
        #if DEBUG
        return trojan
        #else
        return false
        #endif
    }

    private var blocked: Bool {
        if review?.requiresDirectDNSConsent == true && !allowDirectDNS { return true }
        #if DEBUG
        if trojan {
            return tlsName.isEmpty || password.isEmpty
        }
        #endif
        guard case .batch = review else { return false }
        return review?.conflicts(in: library.profiles).isEmpty == false
    }

    var body: some View {
        NavigationStack {
            Group {
                if choosing {
                    ProfileInputView(onInput: receive)
                } else {
                    Form {
                        if let review {
                            if review.requiresDirectDNSConsent {
                                Section {
                                    Toggle("Allow DNS outside the VPN", isOn: $allowDirectDNS)
                                        .accessibilityIdentifier("allowDirectDNS")
                                        .disabled(pending != nil)
                                } footer: {
                                    Text("The DNS resolver will see your network IP address and the names you request.")
                                }
                            }
                            preview(review).privacySensitive()
                        } else if let request {
                            Section {
                                LabeledContent("Source", value: request.host)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier("subscriptionHost")
                                    .accessibilityLabel("Source")
                                    .accessibilityValue(request.host)
                                    .privacySensitive()
                            } footer: {
                                Text("The subscription server will receive your IP address and the full URL, including any token. Review the download before saving.")
                            }
                        } else {
                            fields.disabled(pending != nil)
                        }
                        if let error {
                            Text(error).foregroundStyle(.red).accessibilityIdentifier("editorError")
                        }
                        if pending == nil {
                            if canEdit {
                                Button("Edit input") { review = nil; request = nil; error = nil; allowDirectDNS = false }
                            }
                            if case .intake = editor {
                                Button("Choose another input") {
                                    input = nil; url = ""; name = ""; request = nil; review = nil; error = nil
                                    allowDirectDNS = false
                                }
                            }
                        }
                    }
                    .scrollDismissesKeyboard(.immediately)
                    .autocorrectionDisabled()
                }
            }
            .navigationTitle(review != nil ? "Review changes" : editor.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pending?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if pending != nil { ProgressView() }
                    else if !choosing {
                        Button(review != nil ? LocalizedStringKey("Save") : request == nil ? "Review" : "Download") { proceed() }
                            .accessibilityIdentifier(review != nil ? "confirmProfile" : "saveProfile")
                            .disabled(blocked || library.busy)
                    }
                }
            }
            .onAppear {
                guard !initialized else { return }
                initialized = true
                dns = DNSInput(defaultDNS)
                switch editor {
                case .manual(let profile?):
                    name = profile.name
                    server = profile.server
                    port = String(profile.port)
                    dns = DNSInput(profile.dns)
                case .refresh(let source): request = .refresh(source)
                case .intake(let data?): receive(data)
                default: break
                }
            }
            .interactiveDismissDisabled(pending != nil)
            .onDisappear {
                pending?.cancel()
                input = nil
                url = ""
                request = nil
                review = nil
                #if DEBUG
                password = ""
                #endif
            }
        }
    }

    @ViewBuilder private func preview(_ review: ImportReview) -> some View {
        let imported = ImportReviewSections(review: review, conflicts: review.conflicts(in: library.profiles))
        #if DEBUG
        if trojan, case .save(let profile, nil) = review {
            Section {
                LabeledContent("Transport") { Text("Trojan") }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("reviewTransport")
                    .accessibilityLabel("Transport")
                    .accessibilityValue("Trojan")
                LabeledContent("Name", value: profile.name)
                LabeledContent("Server name or IP address", value: profile.endpoint)
                LabeledContent("TLS server name", value: tlsName)
                LabeledContent("DNS", value: Profile.displayDNS(profile.dns))
                if !review.conflicts(in: library.profiles).isEmpty {
                    Label("Another profile uses this server and port.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            } footer: {
                Text("Trojan VPN has not been verified on an iPhone. Use it only for testing.")
            }
        } else {
            imported
        }
        #else
        imported
        #endif
    }

    private var manualHint: LocalizedStringKey {
        #if DEBUG
        if trojan { return "Trojan VPN has not been verified on an iPhone. Use it only for testing." }
        #endif
        return "Use SOCKS5 without authentication. The UDP relay must use the server’s IP address. DNS needs a different address."
    }

    @ViewBuilder private var fields: some View {
        Section {
            #if DEBUG
            if case .manual(nil) = editor {
                Picker("Transport", selection: $trojan) {
                    Text("SOCKS5").tag(false)
                    Text("Trojan").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("transport")
                .onChange(of: trojan) { _, enabled in
                    if port == (enabled ? "1080" : "443") { port = enabled ? "443" : "1080" }
                    password = ""
                    serverName = ""
                    error = nil
                }
            }
            #endif
            if input == nil || !url.isEmpty {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("profileName")
                    .textInputAutocapitalization(.words)
            }
            if case .manual = editor {
                TextField("Server name or IP address", text: $server)
                    .textInputAutocapitalization(.never).keyboardType(.URL).accessibilityIdentifier("server")
                LabeledContent("Port") {
                    TextField("Port", text: $port)
                        .accessibilityIdentifier("port")
                        .multilineTextAlignment(.trailing).keyboardType(.numberPad)
                }
                #if DEBUG
                if trojan {
                    TextField("TLS server name", text: $serverName)
                        .textInputAutocapitalization(.never).keyboardType(.URL)
                        .accessibilityIdentifier("trojanServerName")
                        .privacySensitive()
                    SecureField("Password", text: $password)
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("trojanPassword")
                }
                #endif
            } else if input == nil {
                SecureField("HTTPS subscription URL", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never)
                    .accessibilityIdentifier("subscriptionURL")
            } else if let address = try? SubscriptionFeed.address(url) {
                LabeledContent("Source", value: ProfileImport.displayHost(address)).privacySensitive()
            }
            DNSFields(dns: $dns, trojan: manualTrojan)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                DNSHelp(dns: dns, trojan: manualTrojan)
                if case .manual = editor {
                    Text(manualHint)
                    #if DEBUG
                    if trojan {
                        Text("Leave the TLS server name blank to use the server’s domain name.")
                    }
                    #endif
                } else {
                    Text("Review the profiles before saving. Downloading a subscription requires a separate confirmation.")
                }
            }
        }
    }

    private func receive(_ data: Data) {
        input = data
        error = nil
        do {
            if let address = try ProfileImport.subscriptionURL(data) {
                url = address.absoluteString
                name = ProfileImport.displayHost(address)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func proceed() {
        guard pending == nil, !blocked else { return }
        error = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                try Task.checkCancellation()
                if let review {
                    try await apply(review)
                    dismiss()
                } else if let request {
                    let preview: SubscriptionPreview
                    switch request {
                    case let .add(name, url, dns):
                        preview = try await library.previewSubscription(name: name, url: url.absoluteString, dns: dns)
                    case .refresh(let source):
                        preview = try await library.previewRefresh(source.id, changeError: tunnel.changeError(for:replacingWith:))
                    }
                    try Task.checkCancellation()
                    review = .subscription(preview)
                } else {
                    try await prepare()
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func prepare() async throws {
        let resolver = try dns.value(trojan: manualTrojan)
        if case .manual(let old) = editor {
            guard old?.transport != .trojan else { throw LibraryError.managed }
            #if DEBUG
            if trojan {
                do { _ = try TrojanSecret(serverName: tlsName, password: password).encoded() }
                catch { throw LibraryError.blocked(String(localized: "Check the TLS server name and password.")) }
            }
            #endif
            var profile = old ?? Profile(name: name, server: server, port: 0, dns: resolver)
            profile.name = name
            profile.server = server.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.port = Int(port) ?? 0
            profile.dns = resolver
            #if DEBUG
            if trojan {
                profile.transport = .trojan
                profile.secretReference = UUID()
            }
            #endif
            review = .save(try ProfileImport.validate(profile), replacing: old)
        } else if let input, url.isEmpty {
            let parsed = try await Self.parse(input, dns: resolver)
            try Task.checkCancellation()
            switch parsed {
            case .profiles(let batch): review = .batch(batch)
            case .subscription(let address): try prepareRequest(address, dns: resolver)
            }
        } else {
            guard let address = try ProfileImport.subscriptionURL(Data(url.utf8)) else { throw LibraryError.url }
            try prepareRequest(address, dns: resolver)
        }
    }

    private nonisolated static func parse(_ data: Data, dns: String) async throws -> ProfileImport {
        try ProfileImport.parse(data, dns: dns)
    }

    private func prepareRequest(_ address: URL, dns: String) throws {
        guard let dns = ServerResolution.canonicalDNS(dns) else { throw ProfileImportError.invalidDNS }
        request = .add(try libraryName(name), address, dns)
    }

    private func apply(_ review: ImportReview) async throws {
        switch review {
        case .save(let profile, let old):
            if let old {
                guard library.profiles.contains(old) else { throw LibraryError.changed }
                if let reason = tunnel.changeError(for: [old], replacingWith: [profile]) {
                    throw LibraryError.blocked(reason)
                }
            }
            #if DEBUG
            if trojan {
                guard case .manual(nil) = editor, old == nil else { throw LibraryError.changed }
                try await library.saveTrojan(profile, serverName: tlsName, password: password)
                password = ""
                return
            }
            #endif
            try await library.save(profile)
        case .batch(let batch): try await library.importProfiles(batch)
        case .subscription(let preview):
            try await library.apply(preview, changeError: tunnel.changeError(for:replacingWith:))
        }
    }
}
