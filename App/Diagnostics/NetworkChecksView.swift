import SwiftUI

struct NetworkChecksView: View {
    let dns: String?
    let connected: Bool
    let configurationKnown: Bool
    let sessionID: UUID
    let pathID: UUID

    @State private var server = ""
    @State private var address = ""
    @State private var expected = ""
    @State private var resolver = ServerResolution()
    @State private var pending: Task<Void, Never>?
    @State private var resolved: String?
    @State private var bytes: Int?
    @State private var lookupError: LocalizedStringKey?
    @State private var checkError: LocalizedStringKey?
    @State private var confirming = false

    var body: some View {
        Section {
            DisclosureGroup("Resolve server address") {
                TextField("Server name or IP address", text: $server)
                    .keyboardType(.URL).accessibilityIdentifier("lookupServer")
                    .disabled(pending != nil)
                    .onChange(of: server) { resolved = nil; lookupError = nil }
                Text("The system resolver may send the name to a DNS server. This check does not add a route or change the VPN.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Resolve") { resolve() }
                    .disabled(server.isEmpty || pending != nil).accessibilityIdentifier("resolveServer")
                if let resolved {
                    LabeledContent("Candidate address", value: resolved)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("resolvedServer")
                        .accessibilityLabel("Candidate address").accessibilityValue(resolved)
                        .privacySensitive()
                }
                if let lookupError { Text(lookupError).foregroundStyle(.red) }
            }
            DisclosureGroup("Check HTTPS response") {
                Group {
                    TextField("HTTPS URL without query parameters", text: $address)
                        .keyboardType(.URL).accessibilityIdentifier("checkURL")
                        .onChange(of: address) { bytes = nil; checkError = nil }
                    TextField("Expected text", text: $expected, axis: .vertical)
                        .lineLimit(1...4).accessibilityIdentifier("expectedBody")
                        .onChange(of: expected) { bytes = nil; checkError = nil }
                }
                .disabled(pending != nil)
                Text("Use a test file with up to 4096 UTF-8 bytes. The text must match exactly, including line breaks. The app compares it locally.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Check download") {
                    do {
                        _ = try HTTPSCheck(address: address, expectedText: expected)
                        confirming = true
                    } catch { checkError = "Enter a valid HTTPS URL and 1 to 4096 bytes of expected text." }
                }
                .accessibilityIdentifier("checkDownload")
                .disabled(pending != nil || address.isEmpty || expected.isEmpty || !configurationKnown)
                if let bytes {
                    LabeledContent("Matching bytes", value: bytes.formatted())
                    Text("The response matched. This does not prove which interface carried the request.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let checkError { Text(checkError).foregroundStyle(.red) }
            }
            if pending != nil {
                Button { reset() } label: {
                    HStack { ProgressView(); Text("Cancel check") }
                }
            }
        } header: {
            Text("Manual network checks")
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .alert("Download the test file?", isPresented: $confirming) {
            Button("Download") { download() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let url = try? SubscriptionFeed.address(address) {
                let host = ProfileImport.displayHost(url)
                let notice = connected
                    ? String(localized: "The VPN is connected. The test server receives the URL and your network address. The request may go directly if the connection changes.")
                    : String(localized: "The VPN is not connected. The test server receives the URL and your network address.")
                Text(verbatim: host + "\n\n" + notice)
            }
        }
        .onChange(of: pathID) { reset() }
        .onChange(of: sessionID) { reset() }
        .onChange(of: connected) { reset() }
        .onChange(of: configurationKnown) { reset() }
        .onChange(of: dns) { reset() }
        .onDisappear { reset() }
    }

    private func reset() {
        pending?.cancel()
        pending = nil
        confirming = false
        resolved = nil
        lookupError = nil
        bytes = nil
        checkError = nil
        let previous = resolver
        resolver = ServerResolution()
        Task { await previous.networkChanged() }
    }

    private func resolve() {
        guard pending == nil else { return }
        resolved = nil
        lookupError = nil
        pending = Task { @MainActor [server, dns, resolver] in
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let route = try await resolver.resolve(server: server, dns: dns)
                try await resolver.validate(route)
                try Task.checkCancellation()
                resolved = route.address
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? ServerResolution.Failure {
                case .invalidServer: lookupError = "Enter one DNS name in ASCII or an IP address without a port."
                case .unsafeAddress, .invalidDNS: lookupError = "No address is suitable for a separate server route."
                default: lookupError = "Could not resolve the server. Try again."
                }
            }
        }
    }

    private func download() {
        guard pending == nil, configurationKnown else { return }
        bytes = nil
        checkError = nil
        pending = Task { @MainActor [address, expected] in
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let count = try await HTTPSCheck(address: address, expectedText: expected).run()
                try Task.checkCancellation()
                bytes = count
            } catch {
                guard !Task.isCancelled else { return }
                checkError = error as? HTTPSCheck.Failure == .mismatch
                    ? "The response differs from the expected text."
                    : "Could not download the complete test file."
            }
        }
    }
}
