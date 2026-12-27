import SwiftUI

enum ImportReview {
    case save(Profile, replacing: Profile?)
    case batch([Profile])
    case subscription(SubscriptionPreview)

    var profiles: [Profile] {
        switch self {
        case .save(let profile, _): [profile]
        case .batch(let profiles): profiles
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

    func conflicts(in library: [Profile]) -> Set<String> {
        let replaced = Set(previous.map(\.id))
        let existing = Set(library.lazy.filter { !replaced.contains($0.id) }.map(\.endpoint))
        return existing.intersection(profiles.map(\.endpoint))
    }
}

struct ImportReviewSections: View {
    let review: ImportReview
    let conflicts: Set<String>

    var body: some View {
        let old = Dictionary(uniqueKeysWithValues: review.previous.map { ($0.id, $0) })
        let ids = Set(review.profiles.map(\.id))
        let removed = review.previous.filter { !ids.contains($0.id) }
        Section {
            if case .subscription(let source) = review {
                LabeledContent("Subscription", value: source.name)
                LabeledContent("Source", value: source.host)
            }
            LabeledContent("Transport", value: "SOCKS5")
            LabeledContent("Profiles", value: review.profiles.count.formatted())
            if !conflicts.isEmpty {
                Label("Another profile uses this server and port.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        } footer: {
            Text("SOCKS5 does not encrypt traffic. Saving these changes does not start or switch the VPN.")
        }
        Section("After saving") {
            ForEach(review.profiles) { profile in
                VStack(alignment: .leading, spacing: 4) {
                    Text(profile.name).font(.headline)
                    endpoint(profile)
                    if let prior = old[profile.id] {
                        if prior.name == profile.name && prior.endpoint == profile.endpoint && prior.dns == profile.dns {
                            Text("Unchanged").foregroundStyle(.secondary)
                        } else {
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
        Text(verbatim: "\(profile.endpoint) · DNS \(profile.dns)")
            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
    }
}
