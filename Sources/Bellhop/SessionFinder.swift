import Foundation

struct SessionMatch: Identifiable {
    let target: IslandTarget
    let title: String
    let harness: String
    let cwd: String
    let checkout: Git.Checkout?
    let branch: String?
    /// The open pull request of a live session's branch. History results carry none.
    let pullRequest: PullRequest?
    let openQuestions: OpenQuestions?
    let markedForFollowUp: Bool
    private let sessionID: String
    private let searchable: [String]

    var id: IslandTarget { target }
    private(set) var location: String?
    private var sessionHint: String?

    private init(target: IslandTarget, sessionID: String, title: String, fullTitle: String?, harness: String, cwd: String,
                 checkout: Git.Checkout?, branch: String?, pullRequest: PullRequest? = nil,
                 openQuestions: OpenQuestions? = nil, markedForFollowUp: Bool = false) {
        self.target = target
        self.sessionID = sessionID
        self.title = title
        self.harness = harness
        self.cwd = cwd.isEmpty ? "" : (cwd as NSString).standardizingPath
        self.checkout = checkout
        self.branch = branch ?? checkout?.branch
        self.pullRequest = pullRequest
        self.openQuestions = openQuestions
        self.markedForFollowUp = markedForFollowUp
        searchable = [title, fullTitle, harness, cwd, self.cwd, checkout?.path, checkout?.repository, self.branch,
                      pullRequest.map { "#\($0.number)" }, Self.shortCommit(checkout), openQuestions?.preview]
            .compactMap { $0.map(Self.fold) }
    }

    /// The commit a detached checkout is at, so `1a2b3c4` finds the row.
    private static func shortCommit(_ checkout: Git.Checkout?) -> String? {
        guard case .detached(let short)? = checkout?.head else { return nil }
        return short
    }

    /// The branch, or "detached 1a2b3c4", then the pull request: `feat/x #27 draft`.
    private var branchPiece: String? {
        let place = branch ?? checkout.flatMap { Self.shortCommit($0) == nil ? nil : $0.head.label }
        let piece = [place, pullRequest?.label].compactMap { $0 }.joined(separator: " ")
        return piece.isEmpty ? nil : piece
    }

    var context: String {
        let repository = checkout.map { ($0.repository as NSString).lastPathComponent }
        let place = location ?? "No working directory"
        let repo = repository == (cwd as NSString).lastPathComponent ? nil : repository
        return [place, repo, branchPiece, harness, sessionHint].compactMap { $0 }.joined(separator: " · ")
    }

    private static let questionFilter: Substring = "is:question"
    static let followUpFilter = "is:follow-up"

    static func liveFilterActive(_ query: String) -> Bool {
        queryTerms(query).contains { $0 == questionFilter || $0 == followUpFilter }
    }

    static func find(_ query: String, live: [AgentSession], history: [HistoryEntry]) -> [SessionMatch] {
        let terms = queryTerms(query)
        let questionsOnly = terms.contains(questionFilter)
        let followUpsOnly = terms.contains(Substring(followUpFilter))
        let words = terms.filter { $0 != questionFilter && $0 != followUpFilter }
        var candidates: [SessionMatch] = live.compactMap { session in
            guard !followUpsOnly || session.markedForFollowUp else { return nil }
            let questions = questionsOnly ? session.openQuestions : nil
            guard !questionsOnly || questions != nil else { return nil }
            return SessionMatch(target: .jump(session.id), sessionID: session.id, title: session.displayTitle ?? "New session",
                                fullTitle: session.title ?? session.foundTitle, harness: session.harnessLabel, cwd: session.cwd,
                                checkout: session.checkout, branch: session.branch, pullRequest: session.pullRequest,
                                openQuestions: questions, markedForFollowUp: session.markedForFollowUp)
        }
        if !questionsOnly && !followUpsOnly {
            var seen = Set(live.map(\.id))
            candidates += history.compactMap { entry in
                guard seen.insert(entry.id).inserted else { return nil }
                return SessionMatch(target: .resume(entry.id), sessionID: entry.id, title: entry.title, fullTitle: nil,
                                    harness: entry.harnessLabel, cwd: entry.cwd, checkout: entry.checkout, branch: entry.branch)
            }
        }
        let matches = candidates.filter { match in words.allSatisfy { word in match.searchable.contains { $0.contains(word) } } }
        let peers = Dictionary(grouping: matches) { fold($0.title) }
        let located = matches.map { match in
            var match = match
            let paths = peers[fold(match.title), default: []].map(\.cwd).filter { $0 != match.cwd }
            match.location = location(for: match.cwd, among: paths)
            return match
        }
        let duplicates = Dictionary(grouping: located, by: \.appearance)
        return located.map { match in
            var match = match
            let others = duplicates[match.appearance, default: []].filter { $0.target != match.target }.map(\.sessionID)
            if !others.isEmpty { match.sessionHint = Self.uniqueSuffix(match.sessionID, against: others) }
            return match
        }
    }

    private struct Appearance: Hashable {
        let title: String
        let context: String
        let live: Bool
    }

    private var appearance: Appearance {
        Appearance(title: title, context: context, live: target.sessionID != nil)
    }

    private static func uniqueSuffix(_ id: String, against others: [String]) -> String {
        for count in min(6, id.count)...id.count {
            let suffix = String(id.suffix(count))
            if !others.contains(where: { $0.hasSuffix(suffix) }) { return suffix }
        }
        return id
    }

    private static func location(for path: String, among peers: [String]) -> String? {
        guard !path.isEmpty else { return nil }
        let own = (path as NSString).pathComponents.filter { $0 != "/" }
        let others = peers.map { ($0 as NSString).pathComponents.filter { $0 != "/" } }
        for length in 1...max(1, own.count) {
            let suffix = own.suffix(length)
            if !others.contains(where: { $0.suffix(length).elementsEqual(suffix) }) {
                return suffix.isEmpty ? path : suffix.joined(separator: "/")
            }
        }
        return path
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func queryTerms(_ query: String) -> [Substring] {
        fold(query).split(whereSeparator: \.isWhitespace)
    }
}
