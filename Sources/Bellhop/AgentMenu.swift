import BellhopSupport

/// One agent's place in a list that is about one feature.
struct AgentListing: Equatable, Identifiable {
    let descriptor: AgentDescriptor
    /// Nil when the agent can be used here; otherwise the one line drawn beside its dimmed name.
    let unavailable: String?
    var id: AgentID { descriptor.id }
    var isAvailable: Bool { unavailable == nil }
}

/// One moment's place on an agent's alert page.
struct MomentListing: Equatable, Identifiable {
    let moment: SoundMoment
    /// Nil when the agent can report the moment; otherwise the one line drawn beside its dimmed name.
    let unavailable: String?
    var id: SoundMoment { moment }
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

    /// Every moment, in its order. A session needs you only when its agent says it is waiting, by an
    /// approval or a question; every agent reports how a turn ends.
    static func moments(for descriptor: AgentDescriptor) -> [MomentListing] {
        let reportsWaiting = [AgentDescriptor.Feature.permissionRequest, .question]
            .contains { descriptor.support[$0]?.isAvailable == true }
        return SoundMoment.allCases.map { moment in
            MomentListing(moment: moment, unavailable: moment == .attention && !reportsWaiting
                ? "\(descriptor.shortName) doesn’t report this" : nil)
        }
    }

    /// A registry reason as a row's status line: first letter upper-cased, nothing else changed.
    static func display(_ reason: String) -> String {
        guard let first = reason.first else { return reason }
        return first.uppercased() + reason.dropFirst()
    }
}
