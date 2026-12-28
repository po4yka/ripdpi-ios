import SwiftUI

enum ImportReview {
    case save(Profile, replacing: Profile?)
    case batch(ProfileBatch)
    case subscription(SubscriptionPreview)

    var profiles: [Profile] {
        switch self {
        case .save(let profile, _): [profile]
        case .batch(let batch): batch.profiles
        case .subscription(let source): source.profiles
        }
    }

    var previous: [Profile] {
        switch self {
        case .save(_, let old): old.map { [$0] } ?? []
        case .batch: []
        case .subscription(let source): source.previous
        }
    }

    var requiresDirectDNSConsent: Bool {
        profiles.contains(where: \.usesDirectDNS)
    }

    func conflicts(in library: [Profile]) -> Set<String> {
        let replaced = Set(previous.map(\.id))
        let existing = Set(library.lazy.filter { !replaced.contains($0.id) }.map(\.endpoint))
        return existing.intersection(profiles.map(\.endpoint))
    }
}

struct ImportReviewSections: View {
    private let profiles: [Profile]
    private let previous: [Profile]
    private let subscription: (name: String, host: String)?
    private let conflicts: Set<String>

    init(review: ImportReview, conflicts: Set<String>) {
        profiles = review.profiles
        previous = review.previous
        self.conflicts = conflicts
        if case .subscription(let source) = review {
            subscription = (source.name, source.host)
        } else {
            subscription = nil
        }
    }

    var body: some View {
        let old = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let ids = Set(profiles.map(\.id))
        let removed = previous.filter { !ids.contains($0.id) }
        let socks = profiles.contains { $0.transport == .socks5 }
        let trojan = profiles.contains { $0.transport == .trojan }
        let transports = socks && trojan ? "SOCKS5, Trojan" : trojan ? "Trojan" : "SOCKS5"
        Section {
            if let subscription {
                LabeledContent("Subscription", value: subscription.name)
                LabeledContent("Source", value: subscription.host)
            }
            LabeledContent("Transport", value: transports)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("reviewTransport")
                .accessibilityLabel("Transport")
                .accessibilityValue(transports)
            LabeledContent("Profiles", value: profiles.count.formatted())
            if !conflicts.isEmpty {
                Label("Another profile uses this server and port.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if socks {
                    Text("SOCKS5 does not encrypt traffic. Saving these changes does not start or switch the VPN.")
                }
                if trojan {
                    Text("Saving stores the Trojan password and TLS server name in the Keychain. It does not start or switch the VPN.")
                    #if DEBUG
                    Text("Trojan VPN has not been verified on an iPhone. Use it only for testing.")
                    #else
                    Text("Trojan connections are unavailable in this build.")
                    #endif
                }
            }
        }
        Section("After saving") {
            ForEach(profiles) { profile in
                VStack(alignment: .leading, spacing: 4) {
                    Text(profile.name).font(.headline)
                    endpoint(profile)
                    if let prior = old[profile.id] {
                        if prior == profile {
                            Text("Unchanged").foregroundStyle(.secondary)
                        } else {
                            if prior.transport == .trojan, profile.transport == .trojan,
                               prior.secretReference != profile.secretReference {
                                Text("TLS server name or password changed.").foregroundStyle(.orange)
                            }
                            Text("Previously").font(.caption).foregroundStyle(.secondary)
                            Text(prior.name)
                            endpoint(prior)
                        }
                    } else { Text("New profile").foregroundStyle(.secondary) }
                    if conflicts.contains(profile.endpoint) {
                        Text("Duplicate endpoint").foregroundStyle(.orange)
                    }
                }
            }
        }
        if !removed.isEmpty {
            Section("To be removed") {
                ForEach(removed) { profile in
                    VStack(alignment: .leading) {
                        Text(profile.name)
                        endpoint(profile)
                    }
                }
            }
        }
    }

    private func endpoint(_ profile: Profile) -> some View {
        let transport = profile.transport == .trojan ? "Trojan" : "SOCKS5"
        return Text(verbatim: "\(transport) · \(profile.endpoint) · DNS \(Profile.displayDNS(profile.dns))")
            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
    }
}
