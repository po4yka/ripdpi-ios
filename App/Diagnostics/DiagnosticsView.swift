import Network
import SwiftUI

enum NetworkLink: String {
    case checking, offline, wifi, cellular, ethernet, other

    init(_ path: NWPath) {
        if path.status != .satisfied { self = .offline }
        else if path.usesInterfaceType(.wifi) { self = .wifi }
        else if path.usesInterfaceType(.cellular) { self = .cellular }
        else if path.usesInterfaceType(.wiredEthernet) { self = .ethernet }
        else { self = .other }
    }

    var title: LocalizedStringKey {
        switch self {
        case .checking: "Checking…"
        case .offline: "Offline"
        case .wifi: "Wi-Fi"
        case .cellular: "Cellular"
        case .ethernet: "Ethernet"
        case .other: "Other"
        }
    }
}

extension ServerCheck.Outcome {
    var title: LocalizedStringKey {
        switch self {
        case .accepted: "Accepted"
        case .rejected: "Authentication rejected"
        case .invalidReply: "Invalid reply"
        case .unavailable: "Server unavailable"
        case .timeout: "Timed out"
        case .denied: "Request denied"
        case .relayMismatch: "Unexpected relay address"
        case .dnsFailure: "No usable DNS answer"
        }
    }
}

extension WorkerFailure.Reason {
    var title: LocalizedStringKey {
        switch self {
        case .denied: "UDP association denied"
        case .relayMismatch: "Unexpected relay address"
        case .setupTimeout: "UDP setup timed out"
        case .setupFailed: "UDP setup failed"
        case .controlClosed: "UDP control connection lost"
        case .noDNSReply: "No matching DNS reply within 5 seconds"
        case .serverFailure: "DNS server failure (SERVFAIL)"
        case .refused: "DNS query refused (REFUSED)"
        }
    }
}

private extension TunnelStats {
    var activeDNS: (number: Int, switches: UInt64)? {
        guard (workerID ?? 0) > 0, let dnsResolverIndex, (0..<3).contains(dnsResolverIndex),
              let dnsSwitches else { return nil }
        return (dnsResolverIndex + 1, dnsSwitches)
    }
}

struct DiagnosticCheckState {
    struct Request: Equatable {
        let id = UUID()
        let includeDNS: Bool
    }

    private(set) var request: Request?
    private(set) var result: ServerCheck?
    private(set) var checkedAt: Date?

    mutating func start(includeDNS: Bool) {
        reset()
        request = Request(includeDNS: includeDNS)
    }

    mutating func finish(_ check: ServerCheck?, for expected: Request) {
        guard request == expected else { return }
        request = nil
        result = check
        checkedAt = check == nil ? nil : Date()
    }

    mutating func reset() {
        self = Self()
    }
}

struct DiagnosticsView: View {
    let profile: Profile?
    let stats: TunnelStats?
    let connected: Bool
    let sessionID: UUID
    let statsUnavailable: Bool
    let configurationKnown: Bool
    var didCheck: (Profile, Date) -> Void = { _, _ in }

    @Environment(\.scenePhase) private var phase
    @State private var link = NetworkLink.checking
    @State private var pathID = UUID()
    @State private var check = DiagnosticCheckState()

    var body: some View {
        List {
            Section {
                LabeledContent("Network") { Text(link.title) }
                LabeledContent("System VPN") {
                    if !configurationKnown { Text("Unavailable") }
                    else if connected { Text("Connected") }
                    else { Text("Not connected") }
                }
            } footer: {
                Text("VPN status does not confirm that the server can forward traffic.")
            }

            if let profile {
                if profile.transport == .socks5 {
                    serverSection(profile)
                } else {
                    Section {
                        LabeledContent("Profile", value: profile.name).privacySensitive()
                        LabeledContent("Transport") { Text("Trojan") }
                    } footer: {
                        Text("SOCKS5 checks are unavailable for Trojan profiles.")
                    }
                }
            } else {
                Text("Select a profile to check its server.").foregroundStyle(.secondary)
            }

            NetworkChecksView(dns: profile?.dns, connected: connected, configurationKnown: configurationKnown,
                              sessionID: sessionID, pathID: pathID)

            if configurationKnown && connected {
                Section {
                    if statsUnavailable {
                        Text("Tunnel statistics unavailable. Retrying…").foregroundStyle(.secondary)
                    } else if let stats {
                        counters(stats)
                    } else {
                        ProgressView("Reading tunnel statistics…")
                    }
                } header: {
                    Text("Tunnel statistics")
                } footer: {
                    Text("Counters measure transfers between iOS and the local engine.")
                }
            }

            if configurationKnown, connected, !statsUnavailable, let stats,
               stats.lastUDPFailure != nil || stats.lastDNSFailure != nil {
                Section {
                    if let udp = stats.lastUDPFailure { failure(udp, label: "UDP failures") }
                    if let dns = stats.lastDNSFailure { failure(dns, label: "DNS failures") }
                } header: {
                    Text("Current tunnel failures")
                } footer: {
                    Text("Each count includes all failures of that type since the last tunnel restart. Only the latest reason is shown. A missing DNS reply does not identify the cause.")
                }
            }

            Section {
                ShareLink(item: Self.report(link: link, connected: configurationKnown ? connected : nil,
                                            check: profile?.transport == .socks5 ? check.result : nil,
                                            stats: statsUnavailable ? nil : stats)) {
                    Label("Share report", systemImage: "square.and.arrow.up")
                }
            } footer: {
                Text("The report excludes addresses, profile names and subscription details.")
            }
        }
        .navigationTitle("Diagnostics")
        .scrollDismissesKeyboard(.immediately)
        .task(id: phase) {
            guard phase == .active else { return }
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor {
                guard !Task.isCancelled else { break }
                // A new Wi-Fi network can have the same interface type as the last one.
                if link != .checking { check.reset(); pathID = UUID() }
                link = NetworkLink(path)
            }
        }
        .task(id: check.request) {
            guard let request = check.request, let profile, profile.transport == .socks5 else { return }
            let result = await ServerCheck.run(server: profile.server, port: profile.port,
                                               dns: profile.dns, includeDNS: request.includeDNS)
            guard !Task.isCancelled else { return }
            guard check.request == request else { return }
            check.finish(result, for: request)
            if let time = check.checkedAt { didCheck(profile, time) }
        }
        .onChange(of: profile) { check.reset(); pathID = UUID() }
        .onChange(of: configurationKnown) { check.reset() }
        .onChange(of: sessionID) { check.reset() }
        .onChange(of: connected) { check.reset() }
        .onChange(of: stats?.reconnects) { old, new in
            if old != nil && new != nil { check.reset() }
        }
        .onChange(of: phase) { clearPath() }
        .onDisappear { clearPath() }
    }

    private func failure(_ event: WorkerFailure.Event, label: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(label, value: event.count.formatted())
            Text(event.reason.title)
            Text(event.time, format: .dateTime.day().month().hour().minute().second())
                .font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func clearPath() {
        check.reset()
        pathID = UUID()
        link = .checking
    }

    private func serverSection(_ profile: Profile) -> some View {
        let resolvers = ServerCheck.plainResolvers(profile.dns)
        return Section {
            LabeledContent("Profile", value: profile.name)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("diagnosticProfile")
                .accessibilityLabel("Profile")
                .accessibilityValue(profile.name)
                .privacySensitive()
            if let result = check.result, let checkedAt = check.checkedAt {
                LabeledContent("Last check") { Text(checkedAt, style: .time) }
                LabeledContent("SOCKS5 greeting") { Text(result.outcome.title) }
                if let ms = result.milliseconds {
                    LabeledContent("Handshake time") { Text("\(ms) ms").monospacedDigit() }
                }
                if let attempt = result.dnsAttempt {
                    LabeledContent("Last DNS tested", value: attempt.formatted())
                }
                if let connect = result.connect {
                    LabeledContent("TCP to DNS") { Text(connect.title) }
                }
                if let associate = result.associate {
                    LabeledContent("UDP association") { Text(associate.title) }
                    LabeledContent("DNS over UDP") {
                        if let outcome = result.dns { Text(outcome.title) } else { Text("Not checked") }
                    }
                }
            }
            if check.request != nil {
                Button { check.reset() } label: {
                    HStack {
                        ProgressView()
                        Text("Cancel check")
                    }
                }
            } else {
                Button { check.start(includeDNS: false) } label: {
                    Label("Check server", systemImage: "waveform.path.ecg")
                }
                LabeledContent("DNS", value: Profile.displayDNS(profile.dns)).privacySensitive()
                if !resolvers.isEmpty {
                    Button { check.start(includeDNS: true) } label: {
                        Label("Check DNS through SOCKS5", systemImage: "network")
                    }
                }
            }
        } footer: {
            if resolvers.isEmpty {
                Text("Encrypted DNS is available in the tunnel. This check tests only the proxy connection.")
            } else {
                Text("The server check sends only a SOCKS5 greeting. The DNS check also asks the proxy to connect to your resolver on TCP port 53 and sends a root SOA query through its UDP relay. Neither check tests the system VPN route.")
                if resolvers.count > 1 {
                    Text("The DNS check tries resolvers in order until one returns a usable UDP answer. The results show the last attempt.")
                }
            }
        }
    }

    @ViewBuilder private func counters(_ stats: TunnelStats) -> some View {
        LabeledContent("Received", value: Int64(clamping: stats.receivedBytes).formatted(.byteCount(style: .file)))
        LabeledContent("Sent", value: Int64(clamping: stats.sentBytes).formatted(.byteCount(style: .file)))
        LabeledContent("Packets received", value: stats.receivedPackets.formatted())
        LabeledContent("Packets sent", value: stats.sentPackets.formatted())
        LabeledContent("Path reconnects", value: stats.reconnects.formatted())
        if let active = stats.activeDNS {
            LabeledContent("Active DNS", value: active.number.formatted())
            LabeledContent("DNS switches", value: active.switches.formatted())
        }
        if let drops = stats.queueDrops {
            LabeledContent("Queue drops since restart", value: drops.formatted())
        }
        if let stale = stats.stalePackets {
            LabeledContent("Packets from old sessions", value: stale.formatted())
        }
        if let failures = stats.stopFailures {
            LabeledContent("Engine stop failures", value: failures.formatted())
        }
        if let bytes = stats.physicalFootprint {
            LabeledContent("Extension memory", value: Int64(clamping: bytes).formatted(.byteCount(style: .memory)))
        }
    }

    static func report(link: NetworkLink, connected: Bool?, check: ServerCheck?, stats: TunnelStats?) -> String {
        let systemStatus = connected.map(String.init) ?? "unknown"
        var lines = ["RIPDPI", "network=\(link.rawValue)", "connected=\(systemStatus)"]
        if let check {
            lines.append("socks5=\(check.outcome.rawValue)")
            if let ms = check.milliseconds { lines.append("handshake_ms=\(ms)") }
            if let tcp = check.connect { lines.append("socks5_tcp_dns=\(tcp.rawValue)") }
            if let udp = check.associate { lines.append("socks5_udp=\(udp.rawValue)") }
            if let dns = check.dns { lines.append("socks5_dns=\(dns.rawValue)") }
            if let attempt = check.dnsAttempt { lines.append("socks5_dns_attempt=\(attempt)") }
        }
        if connected == true, let stats {
            lines += [
                "received_bytes=\(stats.receivedBytes)", "sent_bytes=\(stats.sentBytes)",
                "received_packets=\(stats.receivedPackets)", "sent_packets=\(stats.sentPackets)",
                "reconnects=\(stats.reconnects)"
            ]
            if let drops = stats.queueDrops { lines.append("queue_drops=\(drops)") }
            if let stale = stats.stalePackets { lines.append("stale_packets=\(stale)") }
            if let failures = stats.stopFailures { lines.append("stop_failures=\(failures)") }
            if let active = stats.activeDNS {
                lines += ["tunnel_dns_resolver=\(active.number)", "tunnel_dns_switches=\(active.switches)"]
            }
            if let udp = stats.lastUDPFailure {
                lines += ["tunnel_udp=\(udp.reason)", "tunnel_udp_failures=\(udp.count)"]
            }
            if let dns = stats.lastDNSFailure {
                lines += ["tunnel_dns=\(dns.reason)", "tunnel_dns_failures=\(dns.count)"]
            }
            if let bytes = stats.physicalFootprint { lines.append("extension_bytes=\(bytes)") }
        }
        return lines.joined(separator: "\n")
    }
}
