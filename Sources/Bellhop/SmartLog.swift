import Foundation

/// Where a finished item came from. A model line is written by the Smart Titles provider and goes away
/// when the provider is turned off; a to-do line is the agent's own text and stays.
enum SmartLogSource: String, Codable, Equatable {
    case model
    case todo
}

struct SmartLogDone: Codable, Equatable {
    var text: String
    var at: Date
    var source: SmartLogSource
}

struct SmartLogQuestion: Codable, Equatable {
    var text: String
    var at: Date
    var acknowledged: Bool
}

struct SmartLogPullRequest: Codable, Equatable {
    var number: Int
    var isDraft: Bool
    var url: String
}

/// One session in the log, `key` = `agent:nativeID`. There is no field that could hold a user's prompt,
/// and no `SmartLog` method takes one: a prompt reaches the log only as the fact that one arrived.
struct SmartLogEntry: Codable, Equatable {
    var key: String
    var agent: String
    var nativeID: String
    var subject: String
    var project: String
    var done: [SmartLogDone]
    var openQuestion: SmartLogQuestion?
    var next: [String]
    var files: [String]
    var pullRequest: SmartLogPullRequest?
    var started: Date
    var updated: Date
    var archived: Bool

    /// A session that only read files, with no pull request and no question, is not worth a line.
    var isLoggable: Bool { !files.isEmpty || pullRequest != nil || openQuestion != nil }
}

/// Who a log call is about. `subject` and `project` are the caller's best current wording; an empty one
/// leaves what the entry already has.
struct SmartLogSession: Equatable {
    var agent: String
    var nativeID: String
    var subject: String
    var project: String

    var key: String { "\(agent):\(nativeID)" }
}

/// `smart-log.json`: `{"version": 1, "entries": [...]}`.
struct SmartLogFile: Codable, Equatable {
    static let version = 1

    var version = SmartLogFile.version
    var entries: [SmartLogEntry] = []
}

/// Read before the entries are, so a file written by a newer version is never half-decoded.
private struct SmartLogVersionProbe: Decodable {
    var version: Int
}

/// The optional running log: per session, what got done, the open question, what is next, the files
/// touched and the pull request. Pure storage; nothing here reads a session, a clock of its own or a
/// fixed location, so the file URL and the clock come from the caller.
///
/// Every stored string passes through `SmartText.sanitize` on the way in and again on the way out of the
/// file. A string with a secret in it is dropped whole, never masked and kept, because the file is the
/// one place Bellhop keeps text for days.
@MainActor
final class SmartLog {
    static let retention: TimeInterval = 14 * 86_400
    static let maxEntries = 300
    static let maxNext = 5
    static let maxFiles = 20
    static let maxDone = 50

    private static let subjectLimit = 120
    private static let projectLimit = 80
    private static let doneLimit = 160
    private static let questionLimit = 400
    private static let nextLimit = 120
    private static let fileLimit = 300
    private static let urlLimit = 200
    private static let nativeIDLimit = 200

    private let url: URL
    private let clock: () -> Date
    private var byKey: [String: SmartLogEntry] = [:]
    /// The bytes of the file as Bellhop last wrote or read it; nil when it holds no file.
    private var written: Data?

    init(url: URL, clock: @escaping () -> Date) {
        self.url = url
        self.clock = clock
        load()
    }

    // MARK: Writing

    /// A turn ended. Makes sure the session has an entry, refreshes its subject and project, and adds the
    /// turn's line as a model-written done item when there is one.
    func recordTurn(_ session: SmartLogSession, line: String?) {
        record(session) { entry, now in
            if let line { Self.addDone(line, source: .model, to: &entry, at: now) }
        }
    }

    func recordDone(_ session: SmartLogSession, text: String, source: SmartLogSource) {
        record(session) { entry, now in Self.addDone(text, source: source, to: &entry, at: now) }
    }

    /// The agent ended a turn with a question. A question that is empty or holds a secret clears the
    /// old one, since the old one is no longer what the agent is waiting on.
    func recordQuestion(_ session: SmartLogSession, text: String) {
        record(session) { entry, now in
            let clean = Self.clean(text, limit: Self.questionLimit)
            if clean.isEmpty {
                entry.openQuestion = nil
            } else if entry.openQuestion?.text != clean || entry.openQuestion?.acknowledged == true {
                entry.openQuestion = SmartLogQuestion(text: clean, at: now, acknowledged: false)
            }
        }
    }

    /// The user sent a prompt, which answers an open question. Only the fact is recorded: the log never
    /// stores what was typed. A session with no entry gets none.
    func userPrompted(_ session: SmartLogSession) {
        record(session, creates: false) { entry, _ in
            entry.openQuestion?.acknowledged = true
        }
    }

    func noteEdit(_ session: SmartLogSession, path: String) {
        record(session) { entry, _ in
            let clean = Self.cleanPath(path)
            guard !clean.isEmpty else { return }
            entry.files.removeAll { $0 == clean }
            entry.files.append(clean)
        }
    }

    func notePullRequest(_ session: SmartLogSession, _ pullRequest: SmartLogPullRequest) {
        record(session) { entry, _ in entry.pullRequest = pullRequest }
    }

    /// Replaces the next steps.
    func setNext(_ session: SmartLogSession, _ items: [String]) {
        record(session) { entry, _ in entry.next = items }
    }

    /// Acknowledging and archiving do not move an entry to a newer day: the user is tidying, not working.
    func acknowledge(key: String) {
        edit(key: key) { $0.openQuestion?.acknowledged = true }
    }

    func archive(key: String) {
        edit(key: key) { $0.archived = true }
    }

    /// Removes every model-written done item and keeps the to-do ones.
    func dropModelLines() {
        for key in Array(byKey.keys) {
            byKey[key]?.done.removeAll { $0.source == .model }
        }
        commit()
    }

    /// Forgets everything and deletes the file, and the aside copy of an unreadable one, which holds the
    /// same kind of text.
    func clear() {
        byKey = [:]
        written = nil
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: asideURL)
    }

    // MARK: Reading

    /// Questions still waiting, newest first. Archived entries are done with.
    var openQuestions: [SmartLogEntry] {
        stored.filter { !$0.archived && $0.openQuestion?.acknowledged == false }
            .sorted { ($0.openQuestion?.at ?? .distantPast) > ($1.openQuestion?.at ?? .distantPast) }
    }

    var archived: [SmartLogEntry] {
        stored.filter(\.archived).sorted(by: Self.newestFirst)
    }

    /// The days that have unarchived entries, newest first, each as the calendar's start of that day.
    func days(calendar: Calendar) -> [Date] {
        let starts = Set(stored.filter { !$0.archived }.map { calendar.startOfDay(for: $0.updated) })
        return starts.sorted(by: >)
    }

    /// The unarchived entries last updated on the calendar day containing `day`, newest first. The
    /// caller's calendar decides where midnight falls.
    func entries(byDay day: Date, calendar: Calendar) -> [SmartLogEntry] {
        stored.filter { !$0.archived && calendar.isDate($0.updated, inSameDayAs: day) }
            .sorted(by: Self.newestFirst)
    }

    func entry(for key: String) -> SmartLogEntry? {
        byKey[key].flatMap { $0.isLoggable ? $0 : nil }
    }

    /// What the log shows and keeps: sessions with something to say.
    private var stored: [SmartLogEntry] { byKey.values.filter(\.isLoggable) }

    private static func newestFirst(_ a: SmartLogEntry, _ b: SmartLogEntry) -> Bool {
        a.updated != b.updated ? a.updated > b.updated : a.key < b.key
    }

    // MARK: Changing entries

    private func record(_ session: SmartLogSession, creates: Bool = true,
                        _ change: (inout SmartLogEntry, Date) -> Void) {
        guard Self.isIdentity(session) else { return }
        let key = session.key
        let existing = byKey[key]
        guard existing != nil || creates else { return }
        let now = clock()
        var entry = existing ?? SmartLogEntry(
            key: key, agent: session.agent, nativeID: session.nativeID, subject: "", project: "",
            done: [], openQuestion: nil, next: [], files: [], pullRequest: nil,
            started: now, updated: now, archived: false)
        let subject = Self.clean(session.subject, limit: Self.subjectLimit)
        if !subject.isEmpty { entry.subject = subject }
        let project = Self.clean(session.project, limit: Self.projectLimit)
        if !project.isEmpty { entry.project = project }
        change(&entry, now)
        guard var next = Self.normalized(entry) else { return }
        if let existing {
            guard next != existing else { return }
            next.updated = now
        }
        byKey[key] = next
        commit()
    }

    private func edit(key: String, _ change: (inout SmartLogEntry) -> Void) {
        guard var entry = byKey[key] else { return }
        let before = entry
        change(&entry)
        guard entry != before else { return }
        byKey[key] = entry
        commit()
    }

    private static func addDone(_ text: String, source: SmartLogSource, to entry: inout SmartLogEntry, at now: Date) {
        let clean = clean(text, limit: doneLimit)
        guard !clean.isEmpty, !entry.done.contains(where: { $0.text == clean }) else { return }
        entry.done.append(SmartLogDone(text: clean, at: now, source: source))
    }

    // MARK: Scrubbing

    /// The text cleaned for storage, or "" when it is empty or holds a secret.
    private static func clean(_ raw: String, limit: Int) -> String {
        SmartText.sanitize(raw, limit: limit) ?? ""
    }

    /// A protected location (`~/.ssh`, the harnesses' folders) comes back as `[path]`, which names no
    /// file, so it is dropped.
    private static func cleanPath(_ raw: String) -> String {
        let clean = clean(raw, limit: fileLimit)
        return clean.contains("[path]") ? "" : clean
    }

    private static func cleanPullRequest(_ pull: SmartLogPullRequest) -> SmartLogPullRequest? {
        let url = clean(pull.url, limit: urlLimit)
        guard pull.number > 0, url == pull.url, url.hasPrefix("https://") else { return nil }
        return SmartLogPullRequest(number: pull.number, isDraft: pull.isDraft, url: url)
    }

    private static func isAgent(_ agent: String) -> Bool {
        guard (1...16).contains(agent.count), let first = agent.unicodeScalars.first,
              ("a"..."z").contains(first) else { return false }
        return agent.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
    }

    /// A native id is an identifier, not prose: no spaces or control characters, and nothing the
    /// secret rules flag.
    private static func isNativeID(_ id: String) -> Bool {
        (1...nativeIDLimit).contains(id.count)
            && id.unicodeScalars.allSatisfy { !$0.properties.isWhitespace && $0.properties.generalCategory != .control }
            && !SmartText.hasSecret(id)
    }

    private static func isIdentity(_ session: SmartLogSession) -> Bool {
        isAgent(session.agent) && isNativeID(session.nativeID)
    }

    /// Every stored string cleaned, every list cut to its limit. nil when the entry's identity is not one
    /// this log could have written. Used for new data and for what a file hands back.
    private static func normalized(_ entry: SmartLogEntry) -> SmartLogEntry? {
        guard isAgent(entry.agent), isNativeID(entry.nativeID), entry.key == "\(entry.agent):\(entry.nativeID)" else { return nil }
        var out = entry
        out.subject = clean(entry.subject, limit: subjectLimit)
        out.project = clean(entry.project, limit: projectLimit)
        var seen = Set<String>()
        out.done = Array(entry.done.compactMap { item -> SmartLogDone? in
            let text = clean(item.text, limit: doneLimit)
            guard !text.isEmpty, seen.insert(text).inserted else { return nil }
            return SmartLogDone(text: text, at: item.at, source: item.source)
        }.suffix(maxDone))
        out.openQuestion = entry.openQuestion.flatMap { question in
            let text = clean(question.text, limit: questionLimit)
            return text.isEmpty ? nil : SmartLogQuestion(text: text, at: question.at, acknowledged: question.acknowledged)
        }
        seen = []
        out.next = Array(entry.next.map { clean($0, limit: nextLimit) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(maxNext))
        // The newest edits are last, and the newest are the ones kept.
        var seenFiles = Set<String>()
        out.files = Array(entry.files.map(cleanPath).reversed()
            .filter { !$0.isEmpty && seenFiles.insert($0).inserted }.prefix(maxFiles).reversed())
        out.pullRequest = entry.pullRequest.flatMap(cleanPullRequest)
        return out
    }

    // MARK: The file

    private var asideURL: URL { url.appendingPathExtension("bad") }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// A file that is missing is an empty log. One that cannot be read as this version's format, because
    /// it is damaged or a newer Bellhop wrote it, is kept aside untouched and an empty log starts, so
    /// nothing is lost and nothing is misread.
    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let probe = try? JSONDecoder().decode(SmartLogVersionProbe.self, from: data),
              probe.version == SmartLogFile.version,
              let file = try? Self.decoder.decode(SmartLogFile.self, from: data) else {
            keepAside()
            return
        }
        for entry in file.entries {
            guard let clean = Self.normalized(entry) else { continue }
            if let other = byKey[clean.key], other.updated >= clean.updated { continue }
            byKey[clean.key] = clean
        }
        written = data
        // Re-saves a file that held something the rules now drop, or that has aged out.
        commit()
    }

    /// `rename` replaces an earlier aside copy in one step.
    private func keepAside() {
        _ = rename(url.path, asideURL.path)
    }

    /// Applies retention, then makes the file match: written when there is anything to keep, deleted when
    /// there is not, and left alone when it already says the same.
    private func commit() {
        prune()
        let kept = stored.sorted(by: Self.newestFirst)
        guard !kept.isEmpty else {
            if written != nil { try? FileManager.default.removeItem(at: url) }
            written = nil
            return
        }
        guard let data = try? Self.encoder.encode(SmartLogFile(entries: kept)), data != written else { return }
        if write(data) { written = data }
    }

    /// Entries older than the retention go, and so do the oldest past the cap. Sessions with nothing to
    /// show are not on disk, so they do not count toward the cap.
    private func prune() {
        let cutoff = clock().addingTimeInterval(-Self.retention)
        byKey = byKey.filter { $0.value.updated >= cutoff }
        let kept = stored.sorted(by: Self.newestFirst)
        for entry in kept.dropFirst(Self.maxEntries) { byKey[entry.key] = nil }
    }

    /// Created private from the first byte, then renamed over the old file in one step.
    private func write(_ data: Data) -> Bool {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".smart-log-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }
}
