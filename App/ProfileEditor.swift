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
    @State private var dns = ""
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

    private var blocked: Bool {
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
                            ImportReviewSections(review: review, conflicts: review.conflicts(in: library.profiles))
                                .privacySensitive()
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
                                Button("Edit input") { review = nil; request = nil; error = nil }
                            }
                            if case .intake = editor {
                                Button("Choose another input") {
                                    input = nil; url = ""; name = ""; request = nil; review = nil; error = nil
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
                dns = defaultDNS
                switch editor {
                case .manual(let profile?):
                    name = profile.name
                    server = profile.server
                    port = String(profile.port)
                    dns = profile.dns
                case .refresh(let source): request = .refresh(source)
                case .intake(let data?): receive(data)
                default: break
                }
            }
            .interactiveDismissDisabled(pending != nil)
            .onDisappear { pending?.cancel() }
        }
    }

    @ViewBuilder private var fields: some View {
        Section {
            if input == nil || !url.isEmpty {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("profileName")
                    .textInputAutocapitalization(.words)
            }
            if case .manual = editor {
                TextField("Server IPv4 address", text: $server)
                    .keyboardType(.numbersAndPunctuation).accessibilityIdentifier("server")
                LabeledContent("Port") {
                    TextField("Port", text: $port)
                        .accessibilityIdentifier("port")
                        .multilineTextAlignment(.trailing).keyboardType(.numberPad)
                }
            } else if input == nil {
                SecureField("HTTPS subscription URL", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never)
                    .accessibilityIdentifier("subscriptionURL")
            } else if let address = try? SubscriptionFeed.address(url) {
                LabeledContent("Source", value: ProfileImport.displayHost(address)).privacySensitive()
            }
            TextField("DNS IPv4 address", text: $dns)
                .keyboardType(.numbersAndPunctuation).accessibilityIdentifier("dns")
        } footer: {
            if case .manual = editor {
                Text("Use SOCKS5 without authentication. The UDP relay must use the server’s IP address. DNS needs a different address.")
            } else {
                Text("Review the profiles before saving. Downloading a subscription requires a separate confirmation.")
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
        guard pending == nil else { return }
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
        let resolver = dns.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .manual(let old) = editor {
            var profile = old ?? Profile(name: name, server: server, port: 0, dns: resolver)
            profile.name = name
            profile.server = server.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.port = Int(port) ?? 0
            profile.dns = resolver
            review = .save(try ProfileImport.validate(profile), replacing: old)
        } else if let input, url.isEmpty {
            let parsed = try await Self.parse(input, dns: resolver)
            try Task.checkCancellation()
            switch parsed {
            case .profiles(let profiles): review = .batch(profiles)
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
        guard Profile.validDNS(dns) else { throw LibraryError.profile }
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
            try await library.save(profile)
        case .batch(let profiles): try await library.importProfiles(profiles)
        case .subscription(let preview):
            try await library.apply(preview, changeError: tunnel.changeError(for:replacingWith:))
        }
    }
}
