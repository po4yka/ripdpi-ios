import NetworkExtension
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
    @State private var answers = [ServerResolution.Route]()
    @State private var selectedAddress = ""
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
                    .onChange(of: server) { clearAnswers() }
                Text("The system resolver may send the name to a DNS server. This check does not add a route or change the VPN.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Resolve") { resolve() }
                    .disabled(server.isEmpty || pending != nil).accessibilityIdentifier("resolveServer")
                if answers.count > 1 {
                    Picker("Candidate address", selection: $selectedAddress) {
                        ForEach(answers, id: \.address) { answer in
                            Text(verbatim: answer.address).monospacedDigit().tag(answer.address)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("resolvedAddresses")
                    .privacySensitive()
                    if let route = answers.first(where: { $0.address == selectedAddress }) {
                        LabeledContent("Candidate route") {
                            Text(verbatim: "\(route.address)/\(route.prefixLength)")
                                .monospacedDigit().textSelection(.enabled).privacySensitive()
                        }
                    }
                    Text("This choice applies only to this check. The VPN selects an address when it starts.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if let answer = answers.first?.address {
                    LabeledContent("Candidate address", value: answer)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("resolvedServer")
                        .accessibilityLabel("Candidate address").accessibilityValue(answer)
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
                #if DEBUG
                ProfileSwitchControls(address: address, expected: expected, checking: pending != nil)
                #endif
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

    private func clearAnswers() {
        answers = []
        selectedAddress = ""
        lookupError = nil
    }

    private func reset() {
        pending?.cancel()
        pending = nil
        confirming = false
        clearAnswers()
        bytes = nil
        checkError = nil
        let previous = resolver
        resolver = ServerResolution()
        Task { await previous.networkChanged() }
    }

    private func resolve() {
        guard pending == nil else { return }
        clearAnswers()
        pending = Task { @MainActor [server, dns, resolver] in
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let routes = try await resolver.routes(server: server, dns: dns)
                guard let first = routes.first else { throw ServerResolution.Failure.unsafeAddress }
                try await resolver.validate(first)
                try Task.checkCancellation()
                selectedAddress = first.address
                answers = routes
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

#if DEBUG
private struct ProfileSwitchControls: View {
    let address: String
    let expected: String
    let checking: Bool
    @Environment(TunnelController.self) private var tunnel
    @Environment(Library.self) private var library
    @AppStorage("disconnectOnSleep") private var disconnectOnSleep = false
    @State private var request: Request?
    @State private var candidateID: UUID?

    private struct Request: Identifiable {
        let id = UUID()
        let plan: ProfileSwitch
        let check: HTTPSCheck
        let restoring: Bool
    }

    var body: some View {
        if tunnel.switching {
            Button("Stop switching", role: .destructive) { tunnel.disconnect() }
        } else if tunnel.supported {
            if tunnel.pendingRecovery || (tunnel.status == .connected && library.profiles.count > 1) {
                if !tunnel.pendingRecovery {
                    Picker("Profile", selection: $candidateID) {
                        Text("Select profile").tag(nil as UUID?)
                        ForEach(library.profiles.filter { $0.id != tunnel.configuredProfileID }) { profile in
                            Text(verbatim: profile.name + " · " + (profile.transport == .trojan ? "Trojan" : "SOCKS5") + " · " + profile.endpoint).tag(Optional(profile.id))
                        }
                    }
                    .privacySensitive()
                }
                let title: LocalizedStringKey = tunnel.pendingRecovery ? "Restore previous profile" : "Switch to selected profile"
                Button(title) {
                    do {
                        let check = try HTTPSCheck(address: address, expectedText: expected)
                        let plan = try tunnel.switchPlan(in: library, candidateID: candidateID,
                                                         disconnectOnSleep: disconnectOnSleep)
                        request = Request(plan: plan, check: check, restoring: tunnel.pendingRecovery)
                    } catch is HTTPSCheck.Failure {
                        tunnel.error = String(localized: "Enter a valid HTTPS URL and 1 to 4096 bytes of expected text.")
                    } catch {
                        tunnel.error = String(localized: "Could not prepare the profile switch. Check the profiles and VPN settings.")
                    }
                }
                .disabled(checking || tunnel.busy || library.busy || address.isEmpty || expected.isEmpty ||
                          (!tunnel.pendingRecovery && candidateID == nil))
                .alert(item: $request) { request in
                    let previous = request.plan.previous.profile.name
                    let target = request.restoring ? previous : previous + " → " + request.plan.candidate.profile.name
                    let host = ProfileImport.displayHost(request.check.url)
                    let notice = String(localized: "The app checks the current, selected and restored connections with this URL. The server sees your address. Traffic can go directly during a switch. A matching response cannot prove which interface carried it.")
                    let profiles = request.restoring ? [request.plan.previous.profile] :
                        [request.plan.previous.profile, request.plan.candidate.profile]
                    var notices = [notice]
                    if profiles.contains(where: { $0.transport == .socks5 }) {
                        notices.append(String(localized: "SOCKS5 does not encrypt traffic. The server can see destinations and unencrypted data. The DNS resolver receives domain queries. Use only services and networks you trust."))
                    }
                    if profiles.contains(where: { $0.transport == .trojan }) {
                        notices.append(String(localized: "Trojan VPN has not been verified on an iPhone. Use it only for testing."))
                    }
                    return Alert(title: Text("Check and switch profiles?"),
                                 message: Text(verbatim: target + "\n" + host + "\n\n" + notices.joined(separator: "\n\n")),
                                 primaryButton: .default(Text("Connect")) {
                                    candidateID = nil
                                    Task {
                                        await tunnel.switchProfile(request.plan, in: library, check: request.check,
                                                                   restoring: request.restoring)
                                    }
                                 }, secondaryButton: .cancel())
                }
            }
            if tunnel.pendingRecovery {
                Button("Forget recovery", role: .destructive) { tunnel.forgetRecovery() }
                    .disabled(tunnel.busy)
            }
            if tunnel.switchResult == .restored {
                Text("The previous profile was restored. The HTTPS response matched.")
            } else if tunnel.switchResult == .switched {
                Text("The profile changed. The HTTPS response matched.")
            }
        }
    }
}
#endif
