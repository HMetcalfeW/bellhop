import Foundation

/// Everything the island says in words or counts, as pure functions of the sessions, so the
/// rules are testable without building a view.
enum RowText {
    static let possiblyStale = "Possibly stale"
    static let pendingReview = "Pending review"

    static func sessionStatus(_ readout: SessionReadout, possiblyStaleApproval: Bool,
                              pendingWorkerReview: Bool = false) -> String {
        if possiblyStaleApproval { return possiblyStale }
        if pendingWorkerReview { return pendingReview }
        switch readout.state {
        case .request(let request):
            return switch request.kind {
            case .question: "Question"
            case .permission: "Permission"
            case .plan: "Plan review"
            case .input: "Input needed"
            }
        case .needsYou: return "Needs you"
        case .failed: return "Failed"
        case .working: return "Working"
        case .ready: return "Ready"
        case .yourTurn: return "Your turn"
        case .unknown: return readout.freshness.isStale ? "Stale" : "Unknown"
        }
    }

    static func sessionMark(_ state: SessionReadout.State) -> Phase {
        switch state {
        case .request, .needsYou: .attention
        case .failed: .error
        case .working: .working
        case .yourTurn: .yourTurn
        case .ready, .unknown: .idle
        }
    }

    static func showsGlanceStatus(_ caption: String, section: String?) -> Bool {
        guard caption == section else { return true }
        return caption != "Working" && caption != "Your turn" && caption != pendingReview
    }

    /// The heading a row's caption can repeat: a group of nothing but pending reviews is headed as one.
    static func captionSection(_ group: SessionGroup, localWaiting: Set<String>) -> String {
        group.sessions.allSatisfy { isPendingWorkerReview($0, localWaiting: localWaiting) } ? pendingReview : group.title
    }

    static func sessionActivity(
        _ session: AgentSession, readout: SessionReadout, detail: AppearancePreferences.Detail,
        showsAgentSummary: Bool = false, unconfirmedWorkerPermission: Bool = false
    ) -> Activity? {
        if unconfirmedWorkerPermission { return glanceActivity(workerReviewActivity(session)) }
        switch readout.state {
        case .request, .needsYou, .failed:
            return glanceActivity(activity(session))
        default: break
        }
        guard detail != .brief else { return nil }
        switch readout.state {
        case .working:
            let workers = session.runningSubagentCount
            let workerActivity = "\(agentCount(workers)) working"
            guard let action = readout.lastAction else {
                let runningShells = session.shells.filter { $0.endedAt == nil }.count
                if runningShells == 1 { return Activity(text: "Running a background command") }
                if runningShells > 1 { return Activity(text: "Running \(runningShells) background commands") }
                if workers > 0 {
                    return showsAgentSummary ? nil : Activity(text: workerActivity)
                }
                return Activity(text: "No tool activity reported", style: .dim)
            }
            // The readout can also count workers resuming after a shell, which the disclosure omits.
            if showsAgentSummary, workers > 0,
               action == .init(verb: workerActivity, object: nil, source: .session) {
                return nil
            }
            let actor: String? = switch action.source {
            case .subagent(let name): name ?? "Subagent"
            case .main, .session: nil
            }
            return Activity(text: [actor, [action.verb, action.object].compactMap { $0 }.joined(separator: " ")]
                .compactMap { $0 }.joined(separator: metaSeparator))
        case .unknown:
            return Activity(text: readout.freshness.isStale ? "No recent activity" : "No activity reported", style: .dim)
        default:
            return glanceActivity(activity(session))
        }
    }

    private static func glanceActivity(_ source: Activity) -> Activity {
        var activity = source
        activity.style = source.style == .dim ? .dim : .normal
        activity.text = SessionReadout.plainActivity(source.text)
        return activity
    }

    /// Worker permissions nobody may ever need to answer, drawn neutrally whether pending or possibly stale.
    static func isUnconfirmedWorkerPermission(_ session: AgentSession, localWaiting: Set<String>) -> Bool {
        session.hasOnlyCodexWorkerPermissions && !localWaiting.contains(session.id)
    }

    /// Unconfirmed and still fresh: what the counts call a pending review.
    static func isPendingWorkerReview(_ session: AgentSession, localWaiting: Set<String>) -> Bool {
        isUnconfirmedWorkerPermission(session, localWaiting: localWaiting) && !session.possiblyStaleApproval
    }

    static func pendingWorkerReviewIDs(in sessions: [AgentSession], localWaiting: Set<String>) -> Set<String> {
        Set(sessions.lazy.filter { isPendingWorkerReview($0, localWaiting: localWaiting) }.map(\.id))
    }

    /// The request a failure's peek names, if it came after the failure. The list row keeps the error.
    static func requestBehindFailure(_ session: AgentSession) -> Activity? {
        session.hasRequestSinceFailure ? glanceActivity(workerReviewActivity(session)) : nil
    }

    private static func workerReviewActivity(_ session: AgentSession) -> Activity {
        let worker = session.subagents.first { $0.id == session.attentionFrom }?.displayLabel ?? "Subagent"
        return Activity(text: "\(worker) · \(workerReviewRequest(session))")
    }

    static func workerReviewRequest(_ session: AgentSession) -> String {
        // The permission title names the requested tool even if the worker has since reported a different tool.
        guard let title = session.attention?.title, title.hasPrefix("Allow "), title.hasSuffix("?"),
              title.count > "Allow ?".count else {
            return "Permission request in Codex"
        }
        let tool = title.dropFirst("Allow ".count).dropLast()
        return "\(tool) request in Codex"
    }

    static func sessionAge(_ freshness: SessionReadout.Freshness) -> String? {
        switch freshness {
        case .fresh(let age), .stale(let age): Elapsed.format(age)
        case .unknown: nil
        }
    }

    static func sessionProject(_ readout: SessionReadout, tag: String?) -> String? {
        guard !readout.taskIsDisambiguated, let tag,
              !tag.hasPrefix("id ") || SmartText.sanitize(readout.id, limit: readout.id.count) == readout.id,
              let safeTag = SmartText.sanitize(tag, limit: 24), !safeTag.isEmpty
        else { return readout.project }
        return [readout.project ?? readout.agent, safeTag].compactMap { $0 }.joined(separator: metaSeparator)
    }

    /// The width a session's details give their context line, which shares its row with a spacer.
    static let detailColumn = SessionRowLayout.width - 2 * SessionRowLayout.listInset - (Metrics.textInset - 10) - 16
        - SessionDetailLayout.lineGap

    /// A check verdict the line cannot hold whole is left out; the pull request number stays.
    static func sessionContext(_ readout: SessionReadout, includesPullRequest: Bool = true,
                               width: CGFloat = detailColumn,
                               measure: (String) -> CGFloat = RowMeasure.meta) -> String? {
        func line(_ pullRequest: String?) -> String? {
            let parts = [readout.agent, readout.branch, readout.model, pullRequest].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: metaSeparator)
        }
        guard includesPullRequest, let pullRequest = readout.pullRequest else { return line(nil) }
        if let whole = line(pullRequest), measure(whole) <= width { return whole }
        return line(pullRequest.components(separatedBy: metaSeparator).first)
    }

    static func sessionEvent(_ event: SessionReadout.Event) -> String {
        switch event.kind {
        case .promptSubmitted: "Prompt submitted"
        case .subagentObserved(let name): "Subagent observed" + (name.map { " · \($0)" } ?? "")
        }
    }
    // MARK: Activity (line two of a live row)

    struct Activity: Equatable {
        enum Style: Equatable { case normal, strong, dim, error }
        /// Drawn in the state's tint ("Editing", "Waiting on 2 agents").
        var verb: String?
        var text = ""
        /// `text` is a machine string (a file, a command): mono 11.
        var mono = false
        var style: Style = .normal
        /// `text` is a model's summary of what the agent asked; the agent's own words stay in the tooltip.
        var summarized = false
        /// The agent's own words for a summarized line: the tooltip and VoiceOver keep them.
        var original: String?
    }

    static func activity(_ s: AgentSession) -> Activity {
        switch s.phaseForDisplay {
        case .attention:
            let shown = s.attentionForDisplay
            let a = shown.attention ?? Attention(kind: .input, title: "Waiting for you")
            let agentText = a.kind == .question ? (a.detail ?? a.title) : a.title
            // Only a question or an input request is ever paraphrased: never a permission or a plan.
            let summary = (a.kind == .question || a.kind == .input) && shown.attention == s.attention
                ? s.attentionSummary : nil
            var prefix = ""
            if let id = shown.from, let sub = s.subagents.first(where: { $0.id == id }) {
                let label = s.agent == CodexHistory.agent ? sub.displayLabel : sub.type
                if !label.isEmpty { prefix = "\(label) asks: " }
            }
            return Activity(text: prefix + (summary ?? agentText), style: .strong, summarized: summary != nil,
                            original: summary == nil ? nil : prefix + agentText)
        case .working:
            return working(s)
        case .yourTurn:
            let agentText = s.lastMessage.map(firstSentence) ?? "Finished. Your turn."
            if let summary = s.turnSummary { return Activity(text: summary, summarized: true, original: agentText) }
            return Activity(text: agentText)
        case .idle:
            return Activity(text: "Waiting for your first prompt", style: .dim)
        case .error:
            return Activity(text: s.lastMessage ?? "The turn failed", style: .error)
        }
    }

    private static func working(_ s: AgentSession) -> Activity {
        if let line = s.subagentActivity { return Activity(verb: line) }
        guard let t = s.tool else { return Activity(text: "Thinking") }
        switch t.name {
        case "Agent", "Task":
            let n = s.runningSubagentCount
            if n > 0 { return Activity(verb: "Waiting on \(agentCount(n))") }
            return Activity(verb: "Delegating", text: t.summary, mono: true)
        case "TodoWrite":
            return Activity(verb: "Planning")
        default:
            return Activity(verb: verb(forTool: t.name), text: t.summary, mono: true)
        }
    }

    static func verb(forTool tool: String) -> String {
        switch tool {
        case "Edit", "Write", "MultiEdit", "NotebookEdit": "Editing"
        case "Read": "Reading"
        case "Bash": "Running"
        case "Grep", "Glob": "Searching"
        case "WebFetch": "Fetching"
        case "WebSearch": "Searching the web"
        default: AgentSession.toolLabel(tool)
        }
    }

    /// Up to and including the first sentence end (. ! ? followed by a space or the end).
    static func firstSentence(_ text: String) -> String {
        let chars = Array(text)
        for i in chars.indices where ".!?".contains(chars[i]) {
            if i + 1 == chars.count || chars[i + 1] == " " { return String(chars[...i]) }
        }
        return text
    }

    /// "1 agent", "3 agents".
    static func agentCount(_ n: Int) -> String { n == 1 ? "1 agent" : "\(n) agents" }

    // MARK: Action details (line three of a needs-you row)

    static func approvalMatchesPreview(_ s: AgentSession, request: LocalRequest) -> Bool {
        s.phase == .attention && s.attention?.kind == .permission
            && request.sessionID == s.id && request.agent == s.agent
            && request.cwd.utf8.elementsEqual(s.cwd.utf8)
            && s.matchesPermissionRequest(tool: request.tool, digest: request.inputDigest,
                                          cwd: request.cwd, agentID: request.agentID)
    }

    static func approvalReference(_ s: AgentSession, visibleApproval: ApprovalDisplay?) -> String? {
        guard let attention = s.attention,
              let detail = attention.detail, !detail.isEmpty,
              visibleApproval?.position?.count == 1, let request = visibleApproval?.open,
              approvalMatchesPreview(s, request: request)
        else { return nil }

        // The card and row update independently. Only replace text the card shows whole.
        let card = request.detail
        guard card.complete, let question = plainText(card.question),
              card.directory.count == 1, let directory = card.directory.first, plainText(directory) != nil,
              card.rows.count == 1, let row = card.rows.first, let text = plainText(row),
              question.utf8.elementsEqual(attention.title.utf8), text.utf8.elementsEqual(detail.utf8)
        else { return nil }
        return "Review above or jump to session ↗"
    }

    private static func plainText(_ runs: [ApprovalDetail.Run]) -> String? {
        guard runs.count == 1, case .text(let text)? = runs.first else { return nil }
        return text
    }

    /// Plain labels: number keys select live rows, never answers to a question.
    static func optionHintsText(_ options: [String]) -> String {
        options.joined(separator: " · ")
    }

    // MARK: Child line

    struct ChildItem: Identifiable, Equatable {
        enum Kind: Equatable { case agent, shell }
        var id: String
        var kind: Kind
        var label: String
        var since: Date
    }

    static let childCap = 3
    static let shellLimit = 28

    /// Agents first, newest first, then shells, newest first; at most `childCap` items.
    static func children(_ s: AgentSession, includeRunningAgents: Bool = true) -> (items: [ChildItem], overflow: Int) {
        let listed = includeRunningAgents ? s.subagents : s.subagents.filter { s.agent == "claude" && !$0.holds }
        let agents = newestFirst(listed, since: \.startedAt).map {
            ChildItem(id: "a:" + $0.id, kind: .agent, label: agentLabel($0), since: $0.startedAt)
        }
        // An ended shell only waits for its subagent to resume (`BackgroundShell.endedAt`); it is not running.
        let shells = newestFirst(s.shells.filter { $0.endedAt == nil }, since: \.startedAt).map {
            ChildItem(id: "s:" + $0.id, kind: .shell, label: truncateMiddle($0.command, limit: shellLimit), since: $0.startedAt)
        }
        let all = agents + shells
        return (Array(all.prefix(childCap)), max(0, all.count - childCap))
    }

    private static func newestFirst<T>(_ items: [T], since: (T) -> Date) -> [T] {
        items.enumerated()
            .sorted { a, b in
                let (x, y) = (since(a.element), since(b.element))
                return x != y ? x > y : a.offset < b.offset
            }
            .map(\.element)
    }

    static func agentLabel(_ a: Subagent) -> String {
        if let d = a.description, !d.isEmpty { return d }
        return a.type.isEmpty ? "subagent" : a.type
    }

    /// At most `limit` characters including the ellipsis, keeping both ends.
    static func truncateMiddle(_ text: String, limit: Int) -> String {
        let line = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard line.count > limit, limit > 1 else { return line }
        let keep = limit - 1
        let head = (keep + 1) / 2, tail = keep / 2
        return String(line.prefix(head)) + "…" + String(line.suffix(tail))
    }

    // MARK: Header

    /// "5 sessions", "5 sessions · 3 agents", "No sessions".
    static func headerLeft(sessionCount: Int, agents: Int) -> String {
        var text = sessionCount == 0 ? "No sessions" : "\(sessionCount) session\(sessionCount == 1 ? "" : "s")"
        if agents > 0 { text += " · \(agentCount(agents))" }
        return text
    }

    struct HeaderCount: Equatable {
        var text: String
        var phase: Phase
        var symbol: String? = nil
    }

    /// "2 need you" in the needs-you palette, else "1 working", else nothing.
    static func headerRight(_ sessions: [AgentSession], localWaiting: Set<String>? = nil, now: Date? = nil,
                            compact: Bool = false) -> HeaderCount? {
        let pending: Set<String>
        let attention: Int
        let need: Int
        if let localWaiting {
            pending = pendingWorkerReviewIDs(in: sessions, localWaiting: localWaiting)
            let waiting = WaitingSessions.ids(in: sessions, localWaiting: localWaiting).subtracting(pending)
            attention = waiting.count
            need = waiting.union(sessions.lazy.filter { $0.phaseForDisplay == .error }.map(\.id)).count
        } else {
            pending = []
            attention = sessions.filter { $0.phaseForDisplay == .attention }.count
            need = attention + sessions.filter { $0.phaseForDisplay == .error }.count
        }
        if need > 0 {
            let text = compact ? String(need) : "\(need) need\(need == 1 ? "s" : "") you"
            let phase: Phase = attention > 0 ? .attention : .error
            let symbol = phase == .attention ? "bell" : "exclamationmark.circle"
            return HeaderCount(text: text, phase: phase, symbol: compact ? symbol : nil)
        }
        if !pending.isEmpty {
            let text = compact ? String(pending.count) : "\(pending.count) pending"
            return HeaderCount(text: text, phase: .idle, symbol: compact ? "hourglass" : nil)
        }
        let working = sessions.filter { session in
            guard session.phase == .working else { return false }
            guard let now else { return true }
            let age = now.timeIntervalSince(session.updatedAt)
            return session.updatedAt > .distantPast && age >= 0 && age < SessionReadout.staleAfter
        }.count
        guard working > 0 else { return nil }
        return HeaderCount(text: compact ? String(working) : "\(working) working",
                           phase: .working, symbol: compact ? "hourglass" : nil)
    }

    /// The peek's band beside the camera: "Question", or "2 need you" when several folded in.
    static func peekBand(_ s: AgentSession, count: Int) -> HeaderCount {
        if s.phaseForDisplay == .error { return HeaderCount(text: "Failed", phase: .error) }
        if count > 1 { return HeaderCount(text: "\(count) need you", phase: s.phase) }
        let label = s.pillLabel
        return HeaderCount(text: label.prefix(1).uppercased() + label.dropFirst(), phase: s.phase)
    }

    static func sectionTitle(_ phase: Phase) -> String {
        switch phase {
        case .attention, .error: "Needs you"
        case .yourTurn, .idle: "Your turn"
        case .working: "Working"
        }
    }

    struct SectionCount: Equatable {
        let title: String
        let count: Int?
    }

    static func sectionCounts(_ group: SessionGroup, readouts: [String: SessionReadout] = [:],
                              localWaiting: Set<String> = []) -> [SectionCount] {
        var totals: [String: Int] = [:]
        for session in group.sessions {
            let title: String
            if isPendingWorkerReview(session, localWaiting: localWaiting) {
                title = "Pending review"
            } else if session.phaseForDisplay == .attention, session.attentionForDisplay.attention?.isPermission == true,
                      session.possiblyStaleApprovalForDisplay, !localWaiting.contains(session.id),
                      session.openQuestions == nil, session.briefRequests.isEmpty {
                title = "Stale"
            } else if let readout = readouts[session.id], readout.state == .unknown {
                title = readout.freshness.isStale ? "Stale" : "Unknown"
            } else {
                title = session.phaseForDisplay == .idle ? "Ready" : sectionTitle(session.phaseForDisplay)
            }
            totals[title, default: 0] += 1
        }
        let labels = ["Needs you", "Pending review", "Your turn", "Ready", "Working", "Stale", "Unknown"]
        let order = [group.title] + labels.filter { $0 != group.title }
        return order.compactMap { title in totals[title].map { SectionCount(title: title, count: $0) } }
    }

    // MARK: Meta

    /// What a live row shows after its title and harness: folder and branch, each only when it
    /// varies. The harness icon on the mark is not repeated here.
    static func liveMeta(_ m: SessionLabels.Meta?) -> String {
        [m?.folder, m?.branch].compactMap { $0 }.joined(separator: " · ")
    }

    static let modelLimit = 18

    /// `Claude Code · Opus 5.5`, or just the harness when the model is unknown. The harness never
    /// truncates; a model id longer than 18 characters is cut in the middle.
    static func harnessText(harness: String, model: String?) -> String {
        guard let model, !model.isEmpty else { return harness }
        return "\(harness) · \(truncateMiddle(model, limit: modelLimit))"
    }

    static func harnessText(_ s: AgentSession) -> String { harnessText(harness: s.harnessLabel, model: s.modelLabel) }

    // MARK: Title and meta layout

    static let metaSeparator = " · "
    /// The space between a title and the meta that follows it on the same line.
    static let metaGap: CGFloat = 8

    enum MetaPlacement: Equatable { case inline, below }

    /// What follows a live row's title: its parts in order, and whether they share the title's line.
    struct MetaPlan: Equatable {
        var parts: [String]
        var placement: MetaPlacement
        var fullFolder: String? = nil
        /// The whole `branch #n` text, set only when the drawn branch was cut.
        var fullBranch: String? = nil
        /// A separator between every pair of parts, never a bare space.
        var text: String { parts.joined(separator: RowText.metaSeparator) }
        /// `text` with the cut branch put back, for VoiceOver.
        var spokenText: String {
            guard let fullBranch else { return text }
            return (parts.dropLast() + [fullBranch]).joined(separator: RowText.metaSeparator)
        }
    }

    /// harness · model · folder · branch. The harness is always there; the model when known.
    static func metaParts(harness: String, model: String?, folder: String?, branch: String?) -> [String] {
        var parts = [harness]
        if let model, !model.isEmpty { parts.append(truncateMiddle(model, limit: modelLimit)) }
        if let folder, !folder.isEmpty { parts.append(folder) }
        if let branch, !branch.isEmpty { parts.append(branch) }
        return parts
    }

    /// A cut branch keeps at least this many characters, so `detached 1a2b3c4` is never cut.
    static let branchFloor = 16

    /// `feat/x #27 draft`: the branch and the pull request label are one part.
    static func branchPart(branch: String?, pullRequest: String?) -> String? {
        let pieces = [branch, pullRequest].compactMap { $0 }.filter { !$0.isEmpty }
        return pieces.isEmpty ? nil : pieces.joined(separator: " ")
    }

    /// The line is chosen for `pullRequest`. `checkedPullRequest`, the same label with its check
    /// verdict, takes its place only where that line has room, so a verdict never costs the title,
    /// branch, folder or model a character and never moves the meta to another line.
    static func metaPlan(title: String, harness: String, model: String?, folder: String?, branch: String?,
                         pullRequest: String? = nil, checkedPullRequest: String? = nil, keepsFolder: Bool = false,
                         compactFolder: String? = nil, width: CGFloat, measureTitle: (String) -> CGFloat,
                         measureMeta: (String) -> CGFloat) -> MetaPlan {
        let plan = uncheckedPlan(title: title, harness: harness, model: model, folder: folder, branch: branch,
                                 pullRequest: pullRequest, keepsFolder: keepsFolder, compactFolder: compactFolder,
                                 width: width, measureTitle: measureTitle, measureMeta: measureMeta)
        guard let pullRequest, let checkedPullRequest, plan.fullBranch == nil,
              let last = plan.parts.last, last.hasSuffix(pullRequest) else { return plan }
        var longer = plan
        longer.parts[longer.parts.count - 1] = String(last.dropLast(pullRequest.count)) + checkedPullRequest
        let taken = plan.placement == .inline ? measureTitle(title) + metaGap : 0
        return taken + measureMeta(longer.text) <= width ? longer : plan
    }

    /// The title always wins its line. With no branch and no pull request: the full meta goes beside
    /// it when both fit; else the branch goes, then the folder; if `harness · model` still does not
    /// fit beside the title, the meta moves to its own line under it (again dropping branch, then
    /// folder, only to fit that line). A folder needed to distinguish paths is never dropped; when
    /// the meta's own line cannot hold it whole, `compactFolder` (`first/…/last`) stands in for it.
    ///
    /// A row with a branch or pull request protects them instead: the model goes first, then the
    /// branch is cut in its middle (never under `branchFloor`), then the folder compacts. The
    /// harness, the folder, the pull request label and a detached label are never dropped or cut.
    /// `width` is the text column; the measures give the drawn width of a string in the title's and
    /// the meta's fonts.
    private static func uncheckedPlan(title: String, harness: String, model: String?, folder: String?,
                                      branch: String?, pullRequest: String?, keepsFolder: Bool,
                                      compactFolder: String?, width: CGFloat,
                                      measureTitle: (String) -> CGFloat,
                                      measureMeta: (String) -> CGFloat) -> MetaPlan {
        guard branchPart(branch: branch, pullRequest: pullRequest) != nil else {
            return plainPlan(title: title, harness: harness, model: model, folder: folder,
                             keepsFolder: keepsFolder, compactFolder: compactFolder, width: width,
                             measureTitle: measureTitle, measureMeta: measureMeta)
        }
        let fullFolder = keepsFolder ? folder : nil
        let branch = branch.flatMap { $0.isEmpty ? nil : $0 }
        func parts(model: String?, folder: String?, branch: String?) -> [String] {
            metaParts(harness: harness, model: model, folder: folder,
                      branch: branchPart(branch: branch, pullRequest: pullRequest))
        }
        func fits(_ parts: [String]) -> Bool { measureMeta(parts.joined(separator: metaSeparator)) <= width }

        var whole = [parts(model: model, folder: folder, branch: branch)]
        let noModel = parts(model: nil, folder: folder, branch: branch)
        if noModel != whole[0] { whole.append(noModel) }

        let titleWidth = measureTitle(title)
        for p in whole where titleWidth + metaGap + measureMeta(p.joined(separator: metaSeparator)) <= width {
            return MetaPlan(parts: p, placement: .inline, fullFolder: fullFolder)
        }
        for p in whole where fits(p) { return MetaPlan(parts: p, placement: .below, fullFolder: fullFolder) }

        /// The longest cut of the branch that fits the line, or nil when not even the floor does.
        func cut(folder: String?) -> MetaPlan? {
            guard let branch, branch.count > branchFloor else { return nil }
            func attempt(_ limit: Int) -> [String] {
                parts(model: nil, folder: folder, branch: truncateMiddle(branch, limit: limit))
            }
            guard fits(attempt(branchFloor)) else { return nil }
            var low = branchFloor, high = branch.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if fits(attempt(mid)) { low = mid } else { high = mid - 1 }
            }
            return MetaPlan(parts: attempt(low), placement: .below, fullFolder: fullFolder,
                            fullBranch: branchPart(branch: branch, pullRequest: pullRequest))
        }
        if let plan = cut(folder: folder) { return plan }

        var last = folder
        if keepsFolder, let compactFolder {
            let compact = parts(model: nil, folder: compactFolder, branch: branch)
            if fits(compact) { return MetaPlan(parts: compact, placement: .below, fullFolder: fullFolder) }
            if let plan = cut(folder: compactFolder) { return plan }
            last = compactFolder
        }
        // Nothing fits: the branch at its floor, and the view's middle truncation takes the rest.
        guard let branch, branch.count > branchFloor else {
            return MetaPlan(parts: parts(model: nil, folder: last, branch: branch), placement: .below, fullFolder: fullFolder)
        }
        return MetaPlan(parts: parts(model: nil, folder: last, branch: truncateMiddle(branch, limit: branchFloor)),
                        placement: .below, fullFolder: fullFolder,
                        fullBranch: branchPart(branch: branch, pullRequest: pullRequest))
    }

    private static func plainPlan(title: String, harness: String, model: String?, folder: String?,
                                  keepsFolder: Bool, compactFolder: String?, width: CGFloat,
                                  measureTitle: (String) -> CGFloat,
                                  measureMeta: (String) -> CGFloat) -> MetaPlan {
        let full = metaParts(harness: harness, model: model, folder: folder, branch: nil)
        let fullFolder = keepsFolder ? folder : nil
        let essential = metaParts(harness: harness, model: model, folder: fullFolder, branch: nil)
        var choices = [full]
        if essential != full { choices.append(essential) }

        let titleWidth = measureTitle(title)
        for parts in choices {
            let text = parts.joined(separator: metaSeparator)
            if titleWidth + metaGap + measureMeta(text) <= width {
                return MetaPlan(parts: parts, placement: .inline, fullFolder: fullFolder)
            }
        }
        for parts in choices where measureMeta(parts.joined(separator: metaSeparator)) <= width {
            return MetaPlan(parts: parts, placement: .below, fullFolder: fullFolder)
        }
        if let compactFolder, keepsFolder {
            let parts = metaParts(harness: harness, model: model, folder: compactFolder, branch: nil)
            return MetaPlan(parts: parts, placement: .below, fullFolder: fullFolder)
        }
        return MetaPlan(parts: essential, placement: .below, fullFolder: fullFolder)
    }

    /// A Recent row's meta: the full text when it fits beside the title, else without the folder.
    /// The harness, the model and the age stay.
    static func historyMetaText(title: String, full: String, short: String, width: CGFloat,
                                measureTitle: (String) -> CGFloat, measureMeta: (String) -> CGFloat) -> String {
        measureTitle(title) + metaGap + measureMeta(full) <= width ? full : short
    }

    /// `historyMeta` without the folder.
    static func historyMetaShort(_ e: HistoryEntry, relative: String) -> String {
        [harnessText(harness: e.harnessLabel, model: e.modelLabel), relative].joined(separator: metaSeparator)
    }

    /// `[harness · model · ][folder · ]3h ago` for a Recent row; the folder only when it varies
    /// across the rows listed.
    static func historyMeta(_ e: HistoryEntry, in entries: [HistoryEntry], relative: String,
                            home: String = NSHomeDirectory()) -> String {
        var parts = [harnessText(harness: e.harnessLabel, model: e.modelLabel)]
        let folders = entries.map { folder($0, home: home) }
        let common = SessionLabels.commonFolder(folders.compactMap { $0 })
        if let f = folder(e, home: home), f != common { parts.append(f) }
        parts.append(relative)
        return parts.joined(separator: " · ")
    }

    private static func folder(_ e: HistoryEntry, home: String) -> String? {
        guard !e.cwd.isEmpty else { return nil }
        var s = AgentSession(id: e.id, at: e.lastActive)
        s.cwd = e.cwd
        return s.location(home: home)
    }

    // MARK: Collapsed wings

    static let wingDotLimit = 4

    /// One dot per live session, in rank order, at most four.
    static func wingDots(_ sessions: [AgentSession]) -> [Phase] {
        Array(sessions.map(\.phaseForDisplay)
            .sorted { $0.rank < $1.rank }
            .prefix(wingDotLimit))
    }

    struct WingCount: Equatable {
        var count: Int
        var phase: Phase
        /// Needs-you and error pulse.
        var pulses: Bool
    }

    /// The most urgent class: needs you or error, else your turn, else working.
    static func wingCount(_ sessions: [AgentSession]) -> WingCount? {
        let attention = sessions.filter { $0.phaseForDisplay == .attention }.count
        let errors = sessions.filter { $0.phaseForDisplay == .error }.count
        if attention + errors > 0 {
            return WingCount(count: attention + errors, phase: attention > 0 ? .attention : .error, pulses: true)
        }
        let turn = sessions.filter { $0.phase == .yourTurn }.count
        if turn > 0 { return WingCount(count: turn, phase: .yourTurn, pulses: false) }
        let working = sessions.filter { $0.phase == .working }.count
        return working > 0 ? WingCount(count: working, phase: .working, pulses: false) : nil
    }

    /// The wings hide when nothing is working or needs you and every your-turn row is older than
    /// 15 minutes. A pure function of the sessions and `now`.
    static func isQuiet(_ sessions: [AgentSession], now: Date) -> Bool {
        for s in sessions {
            switch s.phase {
            case .attention, .error, .working: return false
            case .yourTurn where now.timeIntervalSince(s.phaseSince) <= Motion.quietAge: return false
            case .yourTurn, .idle: break
            }
        }
        return true
    }
}
