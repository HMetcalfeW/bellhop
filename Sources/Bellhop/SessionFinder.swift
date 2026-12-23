import AppKit

struct SessionMatch: Identifiable {
    struct Excerpt: Equatable {
        let prefix: String
        let match: String
        let suffix: String

        var text: String { prefix + match + suffix }

        init(_ source: String, range: Range<String.Index>, context: String? = nil) {
            let before = source[..<range.lowerBound]
            let after = source[range.upperBound...]
            guard let context else {
                prefix = String(before)
                match = String(source[range])
                suffix = String(after)
                return
            }
            prefix = (before.count > 9 ? "…" : "") + String(before.suffix(9))
            match = String(source[range].prefix(40))
            let tail = match.count < source[range].count ? "…" : String(after.prefix(18)) + (after.count > 18 ? "…" : "")
            suffix = tail + " · " + context
        }
    }

    let target: IslandTarget
    let title: String
    let harness: String
    let cwd: String
    let checkout: Git.Checkout?
    let branch: String?
    /// A live session's pull requests, its branch's own first. History results carry none.
    let pullRequests: [PullRequest]
    let openQuestions: OpenQuestions?
    let markedForFollowUp: Bool
    private let sessionID: String
    private let searchable: [String]
    private let fullTitle: String?

    var id: IslandTarget { target }
    private(set) var location: String?
    private(set) var matchedContext: Excerpt?
    private var sessionHint: String?

    private init(target: IslandTarget, sessionID: String, title: String, fullTitle: String?, harness: String, cwd: String,
                 checkout: Git.Checkout?, branch: String?, pullRequests: [PullRequest] = [],
                 openQuestions: OpenQuestions? = nil, markedForFollowUp: Bool = false) {
        self.target = target
        self.sessionID = sessionID
        self.title = title
        self.fullTitle = fullTitle
        self.harness = harness
        self.cwd = cwd.isEmpty ? "" : (cwd as NSString).standardizingPath
        self.checkout = checkout
        self.branch = branch ?? checkout?.branch
        self.pullRequests = pullRequests
        self.openQuestions = openQuestions
        self.markedForFollowUp = markedForFollowUp
        let numbers: [String?] = pullRequests.map { "#\($0.number)" }
        let others: [String?] = [PullRequestSummary(pullRequests)?.checkStatus?.label, Self.shortCommit(checkout),
                                 openQuestions?.preview]
        searchable = ([title, fullTitle, harness, cwd, self.cwd, checkout?.path, checkout?.repository, self.branch]
            + numbers + others)
            .compactMap { $0.map(Self.fold) }
    }

    /// The commit a detached checkout is at, so `1a2b3c4` finds the row.
    private static func shortCommit(_ checkout: Git.Checkout?) -> String? {
        guard case .detached(let short)? = checkout?.head else { return nil }
        return short
    }

    /// The branch, or "detached 1a2b3c4", then the pull request: `feat/x #27 draft`.
    private func branchPiece(_ pullLabel: String?) -> String? {
        let place = branch ?? checkout.flatMap { Self.shortCommit($0) == nil ? nil : $0.head.label }
        let piece = [place, pullLabel].compactMap { $0 }.joined(separator: " ")
        return piece.isEmpty ? nil : piece
    }

    /// The width a result's context line has beside its "Jump" and, when marked, its bookmark.
    private var contextWidth: CGFloat {
        Metrics.expandedWidth - 4 * 10 - 3 * 8 - RowMeasure.meta("Jump") - (markedForFollowUp ? 18 : 0)
    }

    private static let matchFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    /// The drawn width of a highlighted line, whose match is set semibold.
    private static func drawnWidth(_ excerpt: Excerpt) -> CGFloat {
        RowMeasure.meta(excerpt.text) + RowMeasure.width(excerpt.match, matchFont) - RowMeasure.meta(excerpt.match)
    }

    /// A check verdict the line cannot hold whole is left out; search still matches it.
    var context: String {
        let summary = PullRequestSummary(pullRequests)
        let whole = context(pullLabel: summary?.labelWithChecks)
        guard summary?.checkStatus != nil, RowMeasure.meta(whole) > contextWidth else { return whole }
        return context(pullLabel: summary?.label)
    }

    private func context(pullLabel: String?) -> String {
        let repository = checkout.map { ($0.repository as NSString).lastPathComponent }
        let place = location ?? "No working directory"
        let repo = repository == (cwd as NSString).lastPathComponent ? nil : repository
        return [place, repo, branchPiece(pullLabel), harness, sessionHint].compactMap { $0 }.joined(separator: " · ")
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
            let title = [session.title, session.foundTitle, session.smartTitle, session.generatedTitle]
                .compactMap { $0.map(AgentSession.clean) }.first { !$0.isEmpty }
            return SessionMatch(target: .jump(session.id), sessionID: session.id, title: session.displayTitle ?? "New session",
                                fullTitle: title, harness: session.harnessLabel, cwd: session.cwd,
                                checkout: session.checkout, branch: session.branch,
                                pullRequests: session.listedPullRequests,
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
            match.matchedContext = match.contextExcerpt(words)
            return match
        }
    }

    private func contextExcerpt(_ words: [Substring]) -> Excerpt? {
        func range(in text: String, matching word: Substring) -> Range<String.Index>? {
            text.range(of: String(word), options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        let shown = context
        let summary = PullRequestSummary(pullRequests)
        let verdict = summary?.checkStatus?.label
        // Nothing measures an excerpt and the line behind it together, so that line has no verdict.
        let unchecked = context(pullLabel: summary?.label)
        // The numbers the line only counts.
        let counted = pullRequests.dropFirst(PullRequestSummary.numberLimit).map { "#\($0.number)" }
        let uncounted = counted.isEmpty ? nil : counted.joined(separator: ", ")
        for word in words where !Self.fold(title).contains(word) && !Self.fold(shown).contains(word) {
            for source in [cwd, checkout?.path, checkout?.repository, fullTitle, verdict, uncounted].compactMap({ $0 }) {
                if let found = range(in: source, matching: word) {
                    return Excerpt(source, range: found, context: unchecked)
                }
            }
        }
        // A long distinguishing directory can still hide a match under middle truncation.
        for word in words where !Self.fold(title).contains(word) {
            if let location, let pathRange = range(in: location, matching: word) {
                let before = location.distance(from: location.startIndex, to: pathRange.lowerBound)
                if before > 24 { return Excerpt(location, range: pathRange, context: unchecked) }
            }
            if let found = range(in: shown, matching: word) {
                let highlighted = Excerpt(shown, range: found)
                if shown == unchecked || Self.drawnWidth(highlighted) <= contextWidth { return highlighted }
                // The semibold match leaves no room for the verdict; a match inside it moves to the front.
                if let found = range(in: unchecked, matching: word) { return Excerpt(unchecked, range: found) }
                if let verdict, let found = range(in: verdict, matching: word) {
                    return Excerpt(verdict, range: found, context: unchecked)
                }
            }
        }
        return nil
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
