import BellhopSupport
import CoreFoundation
import Darwin
import Foundation
import Observation

/// Whose usage the island's strip can draw. Not `TaskHarness`: that is the New task launcher's list,
/// and Antigravity has a usage line without being something a task launches in.
enum UsageSource: String, CaseIterable {
    case claude, codex, agy

    var descriptor: AgentDescriptor {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .agy: .agy
        }
    }

    var name: String { descriptor.shortName }
}

extension TaskHarness {
    var usageSource: UsageSource {
        switch self {
        case .claude: .claude
        case .codex: .codex
        }
    }
}

/// How the app drives one agent's usage status line through `bellhop-hook`: the throttled read, the
/// install or removal, and the revision that discards an answer an install or removal has overtaken.
final class StatusLineControl {
    typealias Status = TaskUsage.ClaudeStatus

    /// The hook subcommand the status line runs; `<argument>-status`, `-install` and `-uninstall` manage it.
    private let argument: String
    let readReading: (URL) -> UsageReading?
    let disabledMarker: (URL) -> URL
    private(set) var changing = false
    private(set) var revision = 0
    private var lastReadAt: Date?

    init(argument: String, readReading: @escaping (URL) -> UsageReading?, disabledMarker: @escaping (URL) -> URL) {
        self.argument = argument
        self.readReading = readReading
        self.disabledMarker = disabledMarker
    }

    /// Asks the installer what the status line holds. Throttled to once a minute unless `force`d;
    /// `deliver` hears the answer, and never one an install or removal has overtaken.
    func read(hook: URL, now: Date, force: Bool, timeout: TimeInterval? = nil, deliver: @escaping (Status) -> Void) {
        guard !changing else { return }
        guard force || (lastReadAt.map { now.timeIntervalSince($0) >= 60 } ?? true) else { return }
        lastReadAt = now
        let started = revision
        // Inherits the app's environment on purpose: the hook finds the agent's settings and Bellhop's
        // support folder through HOME and BELLHOP_HOME, and reads nothing else from it.
        Run.detached(hook.path, ["\(argument)-status"], timeout: timeout) { [weak self] code, _ in
            guard let self, !self.changing, self.revision == started else { return }
            deliver(Status(rawValue: code) ?? .unavailable)
        }
    }

    /// Installs or removes the status line, then reads what the settings file really holds: `deliver`
    /// gets that state and whether the command did what was asked.
    func change(install: Bool, hook: URL, clock: @escaping () -> Date,
                deliver: @escaping (_ status: Status, _ succeeded: Bool) -> Void) {
        guard !changing else { return }
        revision += 1
        changing = true
        // Inherits the app's environment on purpose: the hook finds the agent's settings and Bellhop's
        // support folder through HOME and BELLHOP_HOME, and reads nothing else from it.
        Run.detached(hook.path, ["\(argument)-\(install ? "install" : "uninstall")"]) { [weak self] code, _ in
            guard let self else { return }
            // Same environment as above, for the same reason.
            Run.detached(hook.path, ["\(self.argument)-status"]) { [weak self] statusCode, _ in
                guard let self else { return }
                let status = Status(rawValue: statusCode) ?? .unavailable
                self.changing = false
                self.lastReadAt = clock()
                deliver(status, code == 0 && (status == .installed) == install)
            }
        }
    }
}

private final class UsageConsentMonitor {
    private let consent: UsageConsent
    private let directory: URL
    private let marker: URL
    private let markerFD: Int32
    private let sources: [DispatchSourceFileSystemObject]

    init?(consent: UsageConsent, directory: URL, openWatch: (URL) -> Int32, changed: @escaping () -> Void) {
        let marker = consent.marker(in: directory)
        let markerFD = openWatch(marker)
        guard markerFD >= 0 else { return nil }
        let directoryFD = openWatch(directory)
        guard directoryFD >= 0 else {
            close(markerFD)
            return nil
        }
        self.consent = consent
        self.directory = directory
        self.marker = marker
        self.markerFD = markerFD
        let invalidation: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke, .attrib]
        sources = [DispatchSource.makeFileSystemObjectSource(fileDescriptor: markerFD,
                                                           eventMask: invalidation.union(.write), queue: .main),
                   DispatchSource.makeFileSystemObjectSource(fileDescriptor: directoryFD,
                                                           eventMask: invalidation, queue: .main)]
        for (source, fd) in zip(sources, [markerFD, directoryFD]) {
            source.setCancelHandler { close(fd) }
            source.setEventHandler(handler: changed)
            source.setRegistrationHandler(handler: changed)
            source.activate()
        }
        guard isCurrent else { return nil }
    }

    deinit { sources.forEach { $0.cancel() } }

    var isCurrent: Bool {
        var watched = stat()
        var current = stat()
        // An unlinked marker must revoke this cache even if a new marker is already at the same path.
        return fstat(markerFD, &watched) == 0 && watched.st_nlink > 0 && lstat(marker.path, &current) == 0
            && watched.st_ino == current.st_ino && watched.st_dev == current.st_dev
            && consent.isEnabled(in: directory)
    }
}

@Observable
final class TaskUsage {
    enum ClaudeStatus: Int32 { case installed, absent, custom, unavailable }

    private(set) var readings: [UsageSource: UsageReading] = [:]
    private(set) var claudeStatus: ClaudeStatus?
    private(set) var agyStatus: ClaudeStatus?
    /// Whether the island shows Codex's line. A display preference; The Usage & Costs settings page owns it.
    var showCodex: Bool {
        didSet {
            guard showCodex != oldValue else { return }
            if showCodex {
                checkIdleUsage()
            } else {
                codexAccount = nil
                cancelIdleUsage(for: .codex)
            }
        }
    }
    var refreshUsageWhileIdle: Bool {
        didSet {
            guard refreshUsageWhileIdle != oldValue else { return }
            if !refreshUsageWhileIdle { codexAccount = nil }
            updateIdleUsageMonitoring()
        }
    }
    private(set) var showClaudeCost: Bool {
        didSet {
            if oldValue != showClaudeCost { onClaudeCostConsent?(showClaudeCost) }
        }
    }
    private var claudeCosts: [String: ClaudeCostReading] = [:]
    @ObservationIgnored private var claudeCostEnabledAt: Date
    private var claudeCostConsentMonitor: UsageConsentMonitor?
    private(set) var showProviderDetails = false {
        didSet {
            if oldValue != showProviderDetails { onProviderDetailsConsent?(showProviderDetails) }
        }
    }
    private var providerDetailsConsentMonitor: UsageConsentMonitor?
    private var providerDetailsPaused = false
    @ObservationIgnored private var providerDetailsEnabledAt = Date.distantFuture
    @ObservationIgnored private var agyDetailsStartedAt = Date.distantPast
    @ObservationIgnored private var agyDisabledObservedAt = Date.distantPast
    private var codexAccount: (details: CodexAccountDetails, seenAt: Date)?
    private var agyPlan: AgyPlanReading?
    private var recentAgyPlans: [String: Date] = [:]
    private static let accountDetailLifetime: TimeInterval = 15 * 60
    @ObservationIgnored private let openConsentWatch: (URL) -> Int32
    private static let claudeCostCapacity = 128
    private var claudeFailure: Date?
    @ObservationIgnored private var lastClaudeStop: Date?
    /// Called with every status the hook reports from a read (not from an install or removal, which
    /// answer their own caller), so Settings stays in step with what the island sees.
    @ObservationIgnored var onClaudeStatus: ((ClaudeStatus) -> Void)?
    @ObservationIgnored var onAgyStatus: ((ClaudeStatus) -> Void)?
    @ObservationIgnored var onClaudeCostConsent: ((Bool) -> Void)?
    @ObservationIgnored var onProviderDetailsConsent: ((Bool) -> Void)?
    @ObservationIgnored private var refreshingCodex = false
    @ObservationIgnored private var lastCodexScanAt: Date?
    @ObservationIgnored private let codexRoot: URL
    @ObservationIgnored private let usageDirectory: URL
    @ObservationIgnored private let hook: URL
    @ObservationIgnored private let statusLines: [UsageSource: StatusLineControl] = [
        .claude: StatusLineControl(argument: "statusline", readReading: UsageReading.readClaude(in:),
                                   disabledMarker: UsageReading.claudeDisabled(in:)),
        .agy: StatusLineControl(argument: "agy-statusline", readReading: UsageReading.readAgy(in:),
                                disabledMarker: UsageReading.agyDisabled(in:)),
    ]
    /// Injected so a test decides when the status-read throttle's window has passed.
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let worker = DispatchQueue(label: "bellhop.usage", qos: .utility)

    @ObservationIgnored private let idleIO: IdleUsageIO?
    @ObservationIgnored private var idleTimer: Timer?
    @ObservationIgnored private var monitorsIdleUsage = false
    @ObservationIgnored private var idleUsageSleeping = false
    @ObservationIgnored private var idleAttempts: [UsageSource: IdleUsageAttempt] = [:]
    @ObservationIgnored private var idleRetries: [UsageSource: IdleUsageRetry] = [:]

    init(codexRoot: URL = CodexUsage.sessions, support: URL = Paths.support, hook: URL = Paths.hookBinary,
         claudeStatus: ClaudeStatus? = nil, agyStatus: ClaudeStatus? = nil, showCodex: Bool = true,
         clock: @escaping () -> Date = Date.init, refreshUsageWhileIdle: Bool = false, idleIO: IdleUsageIO? = nil,
         openConsentWatch: @escaping (URL) -> Int32 = { open($0.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW) }) {
        self.showCodex = showCodex
        self.refreshUsageWhileIdle = refreshUsageWhileIdle
        self.idleIO = idleIO
        self.clock = clock
        self.openConsentWatch = openConsentWatch
        self.codexRoot = codexRoot
        let directory = support.appendingPathComponent("usage", isDirectory: true)
        usageDirectory = directory
        showClaudeCost = UsageConsent.claudeCost.isEnabled(in: directory)
        claudeCostEnabledAt = clock()
        self.hook = hook
        self.claudeStatus = claudeStatus
        self.agyStatus = agyStatus
        if showClaudeCost { updateClaudeCostConsent() }
        if UsageConsent.providerDetails.isEnabled(in: directory) { updateProviderDetailsConsent() }
    }

    var changingClaude: Bool { statusLines[.claude]?.changing ?? false }

    @discardableResult
    func setShowClaudeCost(_ on: Bool) -> Bool {
        if on, showClaudeCost, claudeCostConsentMonitor?.isCurrent == true { return true }
        guard UsageConsent.claudeCost.setEnabled(on, in: usageDirectory) else {
            recheckClaudeCostConsent()
            return false
        }
        updateClaudeCostConsent()
        return showClaudeCost == on
    }

    @discardableResult
    func setShowProviderDetails(_ on: Bool) -> Bool {
        if on, activeProviderDetailsConsent != nil { return true }
        let saved = UsageConsent.providerDetails.setEnabled(on, in: usageDirectory)
        // A failed revoke keeps the saved switch on so it can be retried, with details paused.
        if saved || !on { providerDetailsPaused = !saved }
        updateProviderDetailsConsent()
        return saved && showProviderDetails == on
    }

    private var activeProviderDetailsConsent: UsageConsentMonitor? {
        guard !providerDetailsPaused, showProviderDetails, providerDetailsConsentMonitor?.isCurrent == true else { return nil }
        return providerDetailsConsentMonitor
    }

    private func recheckProviderDetailsConsent() {
        if showProviderDetails, providerDetailsConsentMonitor?.isCurrent != true { updateProviderDetailsConsent() }
    }

    private func updateProviderDetailsConsent() {
        clearProviderDetails()
        providerDetailsEnabledAt = clock()
        guard UsageConsent.providerDetails.isEnabled(in: usageDirectory) else {
            providerDetailsConsentMonitor = nil
            showProviderDetails = false
            return
        }
        providerDetailsConsentMonitor = UsageConsentMonitor(consent: .providerDetails, directory: usageDirectory,
                                                           openWatch: openConsentWatch) { [weak self] in
            self?.recheckProviderDetailsConsent()
        }
        showProviderDetails = UsageConsent.providerDetails.isEnabled(in: usageDirectory)
    }

    private func clearProviderDetails() {
        codexAccount = nil
        clearAgyDetails()
    }

    private func clearAgyDetails() {
        if agyPlan != nil { agyPlan = nil }
        if !recentAgyPlans.isEmpty { recentAgyPlans.removeAll() }
        agyDetailsStartedAt = clock()
    }

    private func observedUsageDisabled(_ source: UsageSource) {
        guard source == .agy else { return }
        // The marker may already be gone by the next read. Drop the snapshot and reject older pings.
        agyDisabledObservedAt = max(agyDisabledObservedAt, clock())
        clearAgyDetails()
    }

    func estimatedCost(for session: AgentSession) -> SessionCostEstimate? {
        guard session.agent == UsageSource.claude.rawValue, canShowClaudeCost else { return nil }
        return SessionCostEstimate(session: session, reading: claudeCosts[session.id])
    }

    func estimatedCostLabel(for session: AgentSession) -> String? { estimatedCost(for: session)?.amount.rowLabel }

    func sessionCostSummary(for liveSessions: [AgentSession]) -> SessionCostSummary? {
        guard canShowClaudeCost else { return nil }
        return SessionCostSummary(sessions: liveSessions, claudeReadings: claudeCosts)
    }

    private var canShowClaudeCost: Bool { showClaudeCost && claudeCostConsentMonitor != nil }

    func refresh() {
        recheckProviderDetailsConsent()
        refreshClaudeStatus()
        refreshAgyStatus()
        checkIdleUsage()
        if !idleAttemptReadsLocal(for: .claude) { refreshClaudeReading() }
        if !idleAttemptReadsLocal(for: .agy) { refreshAgyReading() }
        if !idleAttemptReadsLocal(for: .codex) { refreshCodexReading() }
    }

    private func refreshCodexReading() {
        guard !refreshingCodex else { return }
        let now = clock()
        let wait: TimeInterval = readings[.codex].map { now.timeIntervalSince($0.seenAt) < 15 * 60 } == true ? 180 : 60
        guard lastCodexScanAt.map({ now.timeIntervalSince($0) >= wait }) ?? true else { return }
        lastCodexScanAt = now
        refreshingCodex = true
        let root = codexRoot
        worker.async {
            let reading = CodexUsage.latest(in: root)
            DispatchQueue.main.async { [weak self] in
                self?.refreshingCodex = false
                self?.record(reading, for: .codex)
            }
        }
    }

    func refreshClaudeStatus(force: Bool = false, completion: ((ClaudeStatus) -> Void)? = nil) {
        recheckClaudeCostConsent()
        refreshStatus(of: .claude, force: force, completion: completion)
    }

    func refreshAgyStatus(force: Bool = false, completion: ((ClaudeStatus) -> Void)? = nil) {
        refreshStatus(of: .agy, force: force, completion: completion)
    }

    private func refreshStatus(of source: UsageSource, force: Bool, completion: ((ClaudeStatus) -> Void)?) {
        guard let control = statusLines[source] else { return }
        control.read(hook: hook, now: clock(), force: force) { [weak self] status in
            guard let self else { return }
            self.publishStatus(status, of: source)
            completion?(status)
        }
    }

    private func publishStatus(_ status: ClaudeStatus, of source: UsageSource) {
        setStatus(status, of: source)
        (source == .claude ? onClaudeStatus : onAgyStatus)?(status)
    }

    private func setStatus(_ status: ClaudeStatus, of source: UsageSource) {
        let wasInstalled = shows(source)
        if source == .claude { claudeStatus = status } else if source == .agy { agyStatus = status }
        if source == .agy, wasInstalled != shows(source) { clearAgyDetails() }
        if status != .installed { cancelIdleUsage(for: source) }
        else if !wasInstalled { checkIdleUsage() }
    }

    private func refreshClaudeReading() { refreshReading(of: .claude) }

    func refreshAgyReading() { refreshReading(of: .agy) }

    /// Reads the file the agent's status line wrote, and drops the reading while the agent's usage is
    /// switched off.
    private func refreshReading(of source: UsageSource) {
        guard let control = statusLines[source], !control.changing else { return }
        let revision = control.revision
        let directory = usageDirectory
        worker.async {
            let reading = control.readReading(directory)
            let disabled = FileManager.default.fileExists(atPath: control.disabledMarker(directory).path)
            DispatchQueue.main.async { [weak self] in
                guard let self, control.revision == revision else { return }
                if disabled {
                    self.observedUsageDisabled(source)
                    self.readings[source] = nil
                } else {
                    self.record(reading, for: source)
                }
            }
        }
    }

    /// Installs or removes Bellhop's Claude status line, then reads what the settings file really
    /// holds: `completion` gets that state and whether the command did what was asked. A user's own
    /// status line is never replaced (the installer reports `.custom`), so there is nothing to restore.
    func setClaudeStatusLine(install: Bool, onCostRevoked: () -> Void = {},
                             completion: @escaping (_ status: ClaudeStatus, _ succeeded: Bool) -> Void) {
        if !install {
            guard setShowClaudeCost(false) else {
                completion(claudeStatus ?? .unavailable, false)
                return
            }
            onCostRevoked()
        }
        setStatusLine(of: .claude, install: install, completion: completion)
    }

    /// The same for Antigravity's status line.
    func setAgyStatusLine(install: Bool, completion: @escaping (_ status: ClaudeStatus, _ succeeded: Bool) -> Void) {
        setStatusLine(of: .agy, install: install, completion: completion)
    }

    private func setStatusLine(of source: UsageSource, install: Bool,
                               completion: @escaping (_ status: ClaudeStatus, _ succeeded: Bool) -> Void) {
        guard let control = statusLines[source] else { return }
        if source == .agy { clearAgyDetails() }
        cancelIdleUsage(for: source)
        control.change(install: install, hook: hook, clock: clock) { [weak self] status, succeeded in
            guard let self else { return }
            self.setStatus(status, of: source)
            if succeeded, !install { self.readings[source] = nil }
            completion(status, succeeded)
        }
    }

    func receive(_ envelope: [String: Any]) {
        let agent = envelope["agent"] as? String
        if envelope["kind"] as? String == AgyPlanReading.kind {
            guard agent == "agy" else { return }
            receiveAgyPlan(envelope)
            if let update = envelope["refresh_quota"] as? NSNumber,
               CFGetTypeID(update) == CFBooleanGetTypeID(), update.boolValue { refreshAgyReading() }
            return
        }
        if envelope["kind"] as? String == "usage", let source = agent.flatMap(UsageSource.init(rawValue:)),
           statusLines[source] != nil {
            if source == .claude, envelope["total_cost_usd"] != nil || envelope["session_id"] != nil {
                receiveClaudeCost(envelope)
                guard let update = envelope["refresh_quota"] as? NSNumber,
                      CFGetTypeID(update) == CFBooleanGetTypeID(), update.boolValue else { return }
            }
            refreshReading(of: source)
            return
        }
        guard let event = envelope["event"] as? [String: Any], let name = event["hook_event_name"] as? String else { return }
        let date = (envelope["ts"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? Date()
        if agent == "claude" {
            if name == "SessionEnd", let id = event["session_id"] as? String,
               let cost = claudeCosts[id], cost.seenAt <= date {
                claudeCosts[id] = nil
            }
            receiveClaude(name: name, error: event["error"] as? String, at: date)
        } else if agent == "codex", name == "Stop", let path = event["transcript_path"] as? String {
            let root = codexRoot
            worker.asyncAfter(deadline: .now() + .milliseconds(600)) {
                let reading = CodexUsage.read(path: path, in: root)
                DispatchQueue.main.async { [weak self] in self?.record(reading, for: .codex) }
            }
        }
    }

    private func receiveAgyPlan(_ envelope: [String: Any]) {
        recheckProviderDetailsConsent()
        let now = clock()
        guard activeProviderDetailsConsent != nil, idleSourceEnabled(.agy),
              let reading = AgyPlanReading(usage: envelope),
              reading.seenAt >= max(providerDetailsEnabledAt, agyDetailsStartedAt),
              reading.seenAt > agyDisabledObservedAt,
              (0...Self.accountDetailLifetime).contains(now.timeIntervalSince(reading.seenAt)) else { return }
        if reading.seenAt >= (agyPlan?.seenAt ?? .distantPast) { agyPlan = reading }
        // Concurrent status lines may disagree. Do not select an account by arrival order.
        recentAgyPlans = recentAgyPlans.filter { now.timeIntervalSince($0.value) <= Self.accountDetailLifetime }
        if let plan = reading.plan, reading.seenAt > (recentAgyPlans[plan] ?? .distantPast) {
            recentAgyPlans[plan] = reading.seenAt
        }
    }

    private func receiveClaudeCost(_ envelope: [String: Any]) {
        recheckClaudeCostConsent()
        guard canShowClaudeCost, let reading = ClaudeCostReading(usage: envelope),
              reading.seenAt >= claudeCostEnabledAt, reading.seenAt <= clock(),
              reading.seenAt >= (claudeCosts[reading.sessionID]?.seenAt ?? .distantPast) else { return }
        if let previous = claudeCosts[reading.sessionID], previous.seenAt == reading.seenAt, previous.usd == reading.usd { return }
        claudeCosts[reading.sessionID] = reading
        if claudeCosts.count > Self.claudeCostCapacity,
           let oldest = claudeCosts.min(by: { ($0.value.seenAt, $0.key) < ($1.value.seenAt, $1.key) })?.key {
            claudeCosts[oldest] = nil
        }
    }

    private func recheckClaudeCostConsent() {
        guard showClaudeCost, claudeCostConsentMonitor?.isCurrent != true else { return }
        updateClaudeCostConsent()
    }

    private func updateClaudeCostConsent() {
        claudeCosts.removeAll()
        claudeCostEnabledAt = clock()
        guard UsageConsent.claudeCost.isEnabled(in: usageDirectory) else {
            claudeCostConsentMonitor = nil
            showClaudeCost = false
            return
        }
        claudeCostConsentMonitor = UsageConsentMonitor(consent: .claudeCost, directory: usageDirectory,
                                                      openWatch: openConsentWatch) { [weak self] in
            self?.recheckClaudeCostConsent()
        }
        // The switch reports what was saved even if the watch failed. Cost data needs both.
        showClaudeCost = claudeCostConsentMonitor != nil || UsageConsent.claudeCost.isEnabled(in: usageDirectory)
    }

    func receiveClaude(name: String, error: String?, at date: Date) {
        guard date >= (lastClaudeStop ?? .distantPast) else { return }
        if name == "Stop" {
            lastClaudeStop = date
            claudeFailure = nil
        } else if name == "StopFailure", error == "rate_limit" {
            lastClaudeStop = date
            claudeFailure = date
        }
    }

    func record(_ reading: UsageReading?, for source: UsageSource) {
        guard let reading, !reading.windows.isEmpty, reading.seenAt >= (readings[source]?.seenAt ?? .distantPast) else { return }
        if source == .codex, let account = codexAccount,
           reading != readings[source], reading.seenAt >= account.seenAt { codexAccount = nil }
        readings[source] = reading
    }

    /// Whether the island shows this agent's usage at all. Claude's and Antigravity's are on while their
    /// status line is installed; Codex's is the preference.
    func shows(_ source: UsageSource) -> Bool {
        switch source {
        case .claude: claudeStatus == .installed
        case .codex: showCodex
        case .agy: agyStatus == .installed
        }
    }

    /// The sources whose lines the island's strip draws: switched on, and with something to say.
    func stripLines(now: Date) -> [UsageSource] {
        UsageSource.allCases.filter { shows($0) && (summary(for: $0, now: now).status != .missing || isWaiting($0, now: now)) }
    }

    /// Antigravity's line is switched on but no number exists yet, so the switch would otherwise look
    /// broken. Its status line is known to run in a session that starts after the switch; whether a running
    /// session picks it up is untested, and a payload without quota never produces a reading. Claude's and
    /// Codex's lines stay hidden until they have something to say.
    func isWaiting(_ source: UsageSource, now: Date) -> Bool {
        source == .agy && shows(.agy) && summary(for: .agy, now: now).status == .missing
    }

    func summary(for source: UsageSource, now: Date) -> UsageSummary {
        UsageSummary(reading: readings[source], failure: source == .claude ? claudeFailure : nil, now: now)
    }

    func providerDetail(for source: UsageSource, now: Date) -> UsageProviderDetail {
        let enablement: UsageProviderDetail.Enablement = switch source {
        case .codex: showCodex ? .on : .off
        case .claude: .init(status: claudeStatus)
        case .agy: .init(status: agyStatus)
        }
        return UsageProviderDetail(source: source, enablement: enablement,
                                   reading: enablement == .on ? readings[source] : nil,
                                   summary: enablement == .on ? summary(for: source, now: now) : nil)
    }

    func accountDetails(for source: UsageSource, now: Date) -> UsageAccountDetails? {
        guard activeProviderDetailsConsent != nil, idleSourceEnabled(source) else { return nil }
        switch source {
        case .codex:
            guard refreshUsageWhileIdle, let account = codexAccount,
                  accountDetailsAreFresh(account.seenAt, at: now) else { return nil }
            return UsageAccountDetails(plan: account.details.plan, creditBalance: account.details.creditBalance, seenAt: account.seenAt)
        case .agy:
            guard let reading = agyPlan, let plan = reading.plan, accountDetailsAreFresh(reading.seenAt, at: now),
                  !recentAgyPlans.contains(where: { $0.key != plan && accountDetailsAreFresh($0.value, at: now) })
            else { return nil }
            return UsageAccountDetails(plan: plan, creditBalance: nil, seenAt: reading.seenAt)
        case .claude:
            return nil
        }
    }

    private func accountDetailsAreFresh(_ seenAt: Date, at now: Date) -> Bool {
        (-60...Self.accountDetailLifetime).contains(now.timeIntervalSince(seenAt))
    }

    // The launcher's tiles ask by harness. Disfavoured so that a bare `.claude` still means a source.
    @_disfavoredOverload func shows(_ harness: TaskHarness) -> Bool { shows(harness.usageSource) }

    @_disfavoredOverload func summary(for harness: TaskHarness, now: Date) -> UsageSummary {
        summary(for: harness.usageSource, now: now)
    }

    @_disfavoredOverload func record(_ reading: UsageReading?, for harness: TaskHarness) {
        record(reading, for: harness.usageSource)
    }
}

struct IdleUsageIO {
    typealias Query = (UsageSource, URL, Bool, @escaping (IdleUsageReply?) -> Void) -> (() -> Void)?

    let query: Query
    var local: ((UsageSource, @escaping (UsageReading?) -> Void) -> Void)? = nil
    var status: ((UsageSource, @escaping (TaskUsage.ClaudeStatus) -> Void) -> Void)? = nil
}

private struct IdleUsageAttempt {
    let id = UUID()
    var cancel: (() -> Void)?
    var cancelled = false
}

private struct IdleUsageRetry {
    let failures: Int
    let at: Date
}

extension TaskUsage {
    private static let idleRefreshAge: TimeInterval = 11 * 60
    private static let idleRetryIntervals: [TimeInterval] = [2 * 60, 5 * 60, 10 * 60, 20 * 60, 30 * 60]

    func startIdleUsageMonitoring() {
        monitorsIdleUsage = true
        updateIdleUsageMonitoring()
    }

    func stopIdleUsageMonitoring() {
        monitorsIdleUsage = false
        setIdleUsageSleeping(true)
    }

    func setIdleUsageSleeping(_ sleeping: Bool) {
        idleUsageSleeping = sleeping
        updateIdleUsageMonitoring()
    }

    private func updateIdleUsageMonitoring() {
        guard idleIO != nil, refreshUsageWhileIdle, !idleUsageSleeping else {
            idleTimer?.invalidate()
            idleTimer = nil
            for source in UsageSource.allCases { cancelIdleUsage(for: source) }
            return
        }
        if monitorsIdleUsage, idleTimer == nil {
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                self.checkIdleUsage()
            }
            timer.tolerance = 15
            RunLoop.main.add(timer, forMode: .common)
            idleTimer = timer
        }
        checkIdleUsage()
    }

    func checkIdleUsage() {
        guard idleIO != nil, refreshUsageWhileIdle, !idleUsageSleeping else { return }
        let now = clock()
        for source in UsageSource.allCases {
            guard idleSourceEnabled(source) else { cancelIdleUsage(for: source); continue }
            guard idleAttempts[source] == nil else { continue }
            guard idleRetries[source].map({ now >= $0.at }) ?? true, needsIdleRefresh(source, at: now) else { continue }
            let attempt = IdleUsageAttempt()
            idleAttempts[source] = attempt
            readIdleLocal(for: source) { [weak self] reading in
                guard let self, self.idleAttemptIsCurrent(attempt.id, for: source) else { return }
                self.record(reading, for: source)
                guard self.needsIdleRefresh(source, at: self.clock()) else {
                    self.finishIdleAttempt(for: source, succeeded: true)
                    return
                }
                self.verifyIdleConsent(for: source, id: attempt.id) {
                    self.queryIdleUsage(source, id: attempt.id)
                }
            }
        }
    }

    private func needsIdleRefresh(_ source: UsageSource, at now: Date) -> Bool {
        guard let reading = readings[source] else { return true }
        return !(-60..<Self.idleRefreshAge).contains(now.timeIntervalSince(reading.seenAt))
            || reading.windows.contains { $0.resetsAt.map { $0 <= now } ?? false }
    }

    private func idleSourceEnabled(_ source: UsageSource) -> Bool {
        guard shows(source) else { return false }
        guard let control = statusLines[source] else { return true }
        guard !control.changing else { return false }
        guard !FileManager.default.fileExists(atPath: control.disabledMarker(usageDirectory).path) else {
            observedUsageDisabled(source)
            return false
        }
        return true
    }

    private func idleAttemptReadsLocal(for source: UsageSource) -> Bool {
        guard let attempt = idleAttempts[source] else { return false }
        return !attempt.cancelled && attempt.cancel == nil
    }

    private func idleAttemptIsCurrent(_ id: UUID, for source: UsageSource) -> Bool {
        guard let attempt = idleAttempts[source], attempt.id == id, !attempt.cancelled else { return false }
        guard idleSourceEnabled(source) else {
            cancelIdleUsage(for: source)
            return false
        }
        return true
    }

    private func cancelIdleUsage(for source: UsageSource) {
        guard let attempt = idleAttempts[source], !attempt.cancelled else { return }
        if let cancel = attempt.cancel {
            // Keep the slot until the reader confirms cancellation, even if the switch is turned back on.
            idleAttempts[source]?.cancelled = true
            idleAttempts[source]?.cancel = nil
            cancel()
        } else {
            idleAttempts[source] = nil
        }
    }

    private func readIdleLocal(for source: UsageSource, completion: @escaping (UsageReading?) -> Void) {
        if let read = idleIO?.local {
            read(source, completion)
            return
        }
        let root = codexRoot
        let directory = usageDirectory
        let control = statusLines[source]
        if source == .codex { lastCodexScanAt = clock() }
        worker.async {
            let reading = source == .codex ? CodexUsage.latest(in: root) : control?.readReading(directory)
            DispatchQueue.main.async { completion(reading) }
        }
    }

    private func verifyIdleConsent(for source: UsageSource, id: UUID, completion: @escaping () -> Void) {
        guard idleAttemptIsCurrent(id, for: source) else { return }
        guard let control = statusLines[source] else { completion(); return }
        let deliver: (ClaudeStatus) -> Void = { [weak self] state in
            guard let self, self.idleAttemptIsCurrent(id, for: source) else { return }
            if state == .unavailable {
                self.finishIdleAttempt(for: source, succeeded: false)
                return
            }
            self.publishStatus(state, of: source)
            if state == .installed, self.idleAttemptIsCurrent(id, for: source) { completion() }
        }
        if let status = idleIO?.status {
            status(source, deliver)
        } else {
            control.read(hook: hook, now: clock(), force: true, timeout: 8, deliver: deliver)
        }
    }

    private func queryIdleUsage(_ source: UsageSource, id: UUID) {
        guard let idleIO else { return }
        guard needsIdleRefresh(source, at: clock()) else {
            finishIdleAttempt(for: source, succeeded: true)
            return
        }
        let original = readings[source]
        let failure = source == .claude ? claudeFailure : nil
        recheckProviderDetailsConsent()
        let consent = source == .codex ? activeProviderDetailsConsent : nil
        let cancel = idleIO.query(source, hook, consent != nil) { [weak self, weak consent] reply in
            self?.receiveIdleUsage(reply, for: source, id: id, original: original, failure: failure, consent: consent)
        }
        guard idleAttempts[source]?.id == id else { return }
        if let cancel { idleAttempts[source]?.cancel = cancel }
        else { finishIdleAttempt(for: source, succeeded: false) }
    }

    private func receiveIdleUsage(_ reply: IdleUsageReply?, for source: UsageSource, id: UUID,
                                  original: UsageReading?, failure: Date?, consent: UsageConsentMonitor?) {
        guard idleAttempts[source]?.id == id else { return }
        if idleAttempts[source]?.cancelled == true {
            idleAttempts[source] = nil
            return
        }
        idleAttempts[source]?.cancel = nil
        guard idleAttemptIsCurrent(id, for: source) else { return }
        readIdleLocal(for: source) { [weak self] local in
            guard let self, self.idleAttemptIsCurrent(id, for: source) else { return }
            self.record(local, for: source)
            let now = self.clock()
            guard let reply, self.readingIsFresh(reply.quota, since: original?.seenAt, at: now) else {
                self.finishIdleAttempt(for: source, succeeded: !self.needsIdleRefresh(source, at: now))
                return
            }
            self.verifyIdleConsent(for: source, id: id) { [weak consent] in
                self.acceptIdleReply(reply, for: source, original: original, failure: failure, consent: consent)
            }
        }
    }

    private func readingIsFresh(_ reading: UsageReading, since prior: Date?, at now: Date) -> Bool {
        reading.seenAt >= (prior ?? .distantPast)
            && UsageSummary(reading: reading, failure: nil, now: now).status == .fresh
    }

    private func acceptIdleReply(_ reply: IdleUsageReply, for source: UsageSource, original: UsageReading?,
                                 failure: Date?, consent: UsageConsentMonitor?) {
        if readings[source] == original && (source != .claude || claudeFailure == failure) {
            let reading = reply.quota
            record(reading, for: source)
            if source == .codex, let consent, activeProviderDetailsConsent === consent,
               reading.seenAt >= providerDetailsEnabledAt, reading.seenAt <= clock() {
                codexAccount = reply.codexDetails.map { (details: $0, seenAt: reading.seenAt) }
            }
        }
        finishIdleAttempt(for: source, succeeded: true)
    }

    private func finishIdleAttempt(for source: UsageSource, succeeded: Bool) {
        idleAttempts[source] = nil
        let failures = succeeded ? 0 : min((idleRetries[source]?.failures ?? 0) + 1, Self.idleRetryIntervals.count)
        // A reply can retain a previous window, or a new reset can fall just after a successful query.
        let now = clock()
        let delay: TimeInterval
        if failures > 0 {
            delay = Self.idleRetryIntervals[failures - 1]
        } else {
            delay = needsIdleRefresh(source, at: now) ? 5 * 60 : 60
        }
        idleRetries[source] = IdleUsageRetry(failures: failures, at: now.addingTimeInterval(delay))
    }
}

struct UsageSummary {
    enum Status: Equatable { case missing, reset, fresh, stale }

    let status: Status
    let seenAt: Date?
    let windows: [LimitWindow]
    let reportedLimit: Bool

    init(reading: UsageReading?, failure: Date?, now: Date) {
        // A hook can land between the island clock's 30-second ticks.
        let liveFailure = failure.flatMap { (-60...5 * 60 * 60).contains(now.timeIntervalSince($0)) ? $0 : nil }
        let newerFailure = liveFailure.flatMap { $0 >= (reading?.seenAt ?? .distantPast) ? $0 : nil }
        seenAt = newerFailure ?? reading?.seenAt
        windows = (reading?.windows ?? []).filter { $0.resetsAt.map { $0 > now } ?? true }
        reportedLimit = newerFailure != nil
        if let seenAt {
            if windows.isEmpty && !reportedLimit { status = .reset }
            else { status = (-60...15 * 60).contains(now.timeIntervalSince(seenAt)) ? .fresh : .stale }
        } else {
            status = .missing
        }
    }

    var headroom: Double? {
        guard status == .fresh else { return nil }
        if reportedLimit { return 0 }
        return windows.map(\.used).max().map { max(0, 100 - $0) }
    }

    var tightestWindow: LimitWindow? {
        guard status == .fresh, !reportedLimit else { return nil }
        return windows.min { lhs, rhs in
            if lhs.remainingPercent != rhs.remainingPercent { return lhs.remainingPercent < rhs.remainingPercent }
            if lhs.minutes != rhs.minutes {
                if let left = lhs.minutes, let right = rhs.minutes { return left < right }
                return lhs.minutes != nil
            }
            if let left = lhs.resetsAt, let right = rhs.resetsAt { return left < right }
            return lhs.resetsAt != nil && rhs.resetsAt == nil
        }
    }
}

extension LimitWindow {
    var remainingPercent: Double { 100 - min(max(used, 0), 100) }
}

struct UsageProviderDetail {
    enum Enablement: Equatable {
        case on, off, checking, customStatusLine, unavailable

        init(status: TaskUsage.ClaudeStatus?) {
            self = switch status {
            case .installed: .on
            case .absent: .off
            case .custom: .customStatusLine
            case .unavailable: .unavailable
            case nil: .checking
            }
        }
    }

    enum WindowState: Equatable { case current, previous, reset }

    let source: UsageSource
    let enablement: Enablement
    let reading: UsageReading?
    let summary: UsageSummary?

    func state(of window: LimitWindow, now: Date) -> WindowState {
        if let reset = window.resetsAt, reset <= now { return .reset }
        return summary?.status == .fresh && summary?.reportedLimit == false ? .current : .previous
    }
}

struct UsageAccountDetails {
    let plan: String?
    let creditBalance: String?
    let seenAt: Date
}
