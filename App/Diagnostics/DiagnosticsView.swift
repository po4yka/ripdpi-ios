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
        }
    }
}

struct DiagnosticsView: View {
    let profile: Profile?
    let stats: TunnelStats?
    let connected: Bool

    @State private var link = NetworkLink.checking
    @State private var request: UUID?
    @State private var result: ServerCheck?

    var body: some View {
        List {
            Section {
                LabeledContent("Network") { Text(link.title) }
                LabeledContent("Tunnel") {
                    if connected { Text("Connected") } else { Text("Not connected") }
                }
            }
            Section {
                if let profile {
                    LabeledContent("Profile", value: profile.name)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("diagnosticProfile")
                        .accessibilityLabel("Profile")
                        .accessibilityValue(profile.name)
                        .privacySensitive()
                    if let result {
                        LabeledContent("SOCKS5") { Text(result.outcome.title) }
                        if let ms = result.milliseconds {
                            LabeledContent("Handshake time") { Text("\(ms) ms").monospacedDigit() }
                        }
                    }
                    if request != nil {
                        Button { request = nil } label: {
                            HStack {
                                ProgressView()
                                Text("Cancel check")
                            }
                        }
                    } else {
                        Button {
                            result = nil
                            request = UUID()
                        } label: {
                            Label("Check server", systemImage: "waveform.path.ecg")
                        }
                    }
                } else {
                    Text("Select a profile to check its server.").foregroundStyle(.secondary)
                }
            } footer: {
                if profile != nil {
                    Text("The check contacts the selected SOCKS5 server. It does not send credentials.")
                }
            }

            if connected, let stats {
                Section("Tunnel statistics") {
                    LabeledContent("Received", value: Int64(clamping: stats.receivedBytes).formatted(.byteCount(style: .file)))
                    LabeledContent("Sent", value: Int64(clamping: stats.sentBytes).formatted(.byteCount(style: .file)))
                    LabeledContent("Packets received", value: stats.receivedPackets.formatted())
                    LabeledContent("Packets sent", value: stats.sentPackets.formatted())
                    LabeledContent("Path reconnects", value: stats.reconnects.formatted())
                    if let bytes = stats.physicalFootprint {
                        LabeledContent("Extension memory", value: Int64(clamping: bytes).formatted(.byteCount(style: .memory)))
                    }
                }
            }

            Section {
                ShareLink(item: Self.report(link: link, connected: connected, check: result, stats: stats)) {
                    Label("Share report", systemImage: "square.and.arrow.up")
                }
            } footer: {
                Text("The report excludes addresses, profile names and subscription details.")
            }
        }
        .navigationTitle("Diagnostics")
        .task {
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor {
                link = NetworkLink(path)
            }
        }
        .task(id: request) {
            guard let id = request, let profile else { return }
            let check = await ServerCheck.run(server: profile.server, port: profile.port)
            guard request == id, !Task.isCancelled else { return }
            result = check
            request = nil
        }
        .onChange(of: profile) { reset() }
        .onChange(of: link) { previous, _ in
            if previous != .checking { reset() }
        }
        .onChange(of: connected) { reset() }
        .onDisappear { request = nil }
    }

    private func reset() {
        request = nil
        result = nil
    }

    static func report(link: NetworkLink, connected: Bool, check: ServerCheck?, stats: TunnelStats?) -> String {
        var lines = ["RIPDPI", "network=\(link.rawValue)", "connected=\(connected)"]
        if let check {
            lines.append("socks5=\(check.outcome.rawValue)")
            if let ms = check.milliseconds { lines.append("handshake_ms=\(ms)") }
        }
        if connected, let stats {
            lines += [
                "received_bytes=\(stats.receivedBytes)", "sent_bytes=\(stats.sentBytes)",
                "received_packets=\(stats.receivedPackets)", "sent_packets=\(stats.sentPackets)",
                "reconnects=\(stats.reconnects)"
            ]
            if let bytes = stats.physicalFootprint { lines.append("extension_bytes=\(bytes)") }
        }
        return lines.joined(separator: "\n")
    }
}
