import BellhopSupport

/// One agent's place in a list that is about one feature.
struct AgentListing: Equatable, Identifiable {
    let descriptor: AgentDescriptor
    /// Nil when the agent can be used here; otherwise the one line drawn beside its dimmed name.
    let unavailable: String?
    var id: AgentID { descriptor.id }
    var isAvailable: Bool { unavailable == nil }
}

enum AgentMenu {
    /// Shown for an agent that declares the feature while this build has nothing to drive it.
    static let notBuilt = "Not available in this version of Bellhop"

    /// Shown when a descriptor does not mention the feature at all.
    static let notOffered = "Not offered"

    /// Every agent of `roster`, in its order. `built` says whether this build can drive the feature
    /// for that agent (a hook driver, a wire case); a page with no such thing passes nothing.
    static func listings(_ feature: AgentDescriptor.Feature,
                         in roster: [AgentDescriptor] = AgentDescriptor.all,
                         built: (AgentID) -> Bool = { _ in true }) -> [AgentListing] {
        roster.map { descriptor in
            switch descriptor.support[feature] {
            case .none:
                AgentListing(descriptor: descriptor, unavailable: notOffered)
            case .unsupported(let reason):
                AgentListing(descriptor: descriptor, unavailable: display(reason))
            case .native, .emulated:
                AgentListing(descriptor: descriptor, unavailable: built(descriptor.id) ? nil : notBuilt)
            }
        }
    }

    /// A registry reason as a row's status line: first letter upper-cased, nothing else changed.
    static func display(_ reason: String) -> String {
        guard let first = reason.first else { return reason }
        return first.uppercased() + reason.dropFirst()
    }
}
