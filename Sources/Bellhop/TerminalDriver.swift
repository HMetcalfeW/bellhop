import AppKit

struct TerminalDriver {
    private let isInstalled: (TerminalDestination.App) -> Bool
    private let terminalRunning: () -> Bool
    private let profileWindowsVerified: Bool
    private let run: TaskLauncher.Runner

    init(isInstalled: @escaping (TerminalDestination.App) -> Bool,
         terminalRunning: @escaping () -> Bool,
         profileWindowsVerified: Bool,
         run: @escaping TaskLauncher.Runner) {
        self.isInstalled = isInstalled
        self.terminalRunning = terminalRunning
        self.profileWindowsVerified = profileWindowsVerified
        self.run = run
    }

    static func live(profileWindowsVerified: Bool = false) -> TerminalDriver {
        TerminalDriver(isInstalled: { app in
            if app == .appleTerminal {
                return FileManager.default.fileExists(atPath: "/System/Applications/Utilities/Terminal.app")
            }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier) != nil
        }, terminalRunning: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: Jumper.terminalBundle).isEmpty
        }, profileWindowsVerified: profileWindowsVerified, run: TaskLauncher.liveRunner())
    }

    func capabilities(for app: TerminalDestination.App) -> TerminalCapabilities {
        guard isInstalled(app) else {
            return TerminalCapabilities(installation: .unavailable, window: .unavailable,
                                        tab: .unavailable, profiles: .unavailable)
        }
        let appleTerminal = app == .appleTerminal
        return TerminalCapabilities(installation: .supported, window: appleTerminal ? .supported : .unverified,
                                    tab: .unverified,
                                    profiles: appleTerminal && profileWindowsVerified ? .supported : .unverified)
    }

    func discoverProfiles(for app: TerminalDestination.App,
                          completion: @escaping (Result<[String], TerminalDestinationError>) -> Void) {
        let capabilities = capabilities(for: app)
        guard capabilities.installation == .supported else { return completion(.failure(.appUnavailable(app))) }
        guard capabilities.profiles == .supported else { return completion(.failure(.unverified(app))) }
        guard terminalRunning() else { return completion(.failure(.terminalNotRunning)) }
        run(Jumper.osascript, ["-e", Self.profileNamesScript]) { status, output in
            if let error = Self.processError(status: status, output: output) {
                return completion(.failure(error))
            }
            if output.trimmingCharacters(in: .newlines) == "bellhop-terminal-not-running" {
                return completion(.failure(.terminalNotRunning))
            }
            guard let names = try? JSONDecoder().decode([String].self, from: Data(output.utf8)) else {
                return completion(.failure(.terminalFailed))
            }
            let groups = Dictionary(grouping: names, by: { $0 })
            completion(.success(names.filter { Self.validProfileName($0) && groups[$0]?.count == 1 }))
        }
    }

    func deliver(_ command: String, to destination: TerminalDestination,
                 completion: @escaping (TerminalDestinationError?) -> Void) {
        let capabilities = capabilities(for: destination.app)
        guard capabilities.installation == .supported else { return completion(.appUnavailable(destination.app)) }
        guard destination.location == .window, capabilities.window == .supported else {
            return completion(.unverified(destination.app))
        }
        guard let profile = destination.profile else {
            TaskLauncher.openTerminal(command, running: terminalRunning(), run: run) { status, output in
                completion(Self.processError(status: status, output: output))
            }
            return
        }
        guard capabilities.profiles == .supported else { return completion(.unverified(destination.app)) }
        guard Self.validProfileName(profile) else { return completion(.profileUnavailable) }
        guard Jumper.isTypeable(command) else { return completion(.terminalFailed) }
        // A startup window might be a restored session or a prompt with input already in it.
        guard terminalRunning() else { return completion(.terminalNotRunning) }
        // Both values are data to the fixed script. Only the UUID launcher command goes to the shell.
        run(Jumper.osascript, ["-e", Self.profileWindowScript, "--", profile, command]) { status, output in
            if let error = Self.processError(status: status, output: output) { return completion(error) }
            switch output.trimmingCharacters(in: .newlines) {
            case "bellhop-dispatched": completion(nil)
            case "bellhop-profile-unavailable": completion(.profileUnavailable)
            case "bellhop-terminal-not-running": completion(.terminalNotRunning)
            case "bellhop-window-unavailable": completion(.windowUnavailable)
            default: completion(.terminalFailed)
            }
        }
    }

    static func processError(status: Int32, output: String) -> TerminalDestinationError? {
        guard status != 0 else { return nil }
        if output.contains("(-1743)") { return .automationDenied }
        if status == SIGTERM || status == SIGKILL || output.contains("(-1712)") { return .timedOut }
        return .terminalFailed
    }

    private static func validProfileName(_ name: String) -> Bool {
        !name.isEmpty && !name.utf8.contains(0)
    }

    static let profileNamesScript = """
    use framework "Foundation"
    use scripting additions

    tell application "/System/Applications/Utilities/Terminal.app"
        if not running then return "bellhop-terminal-not-running"
        set profileNames to name of every settings set
    end tell
    set jsonData to current application's NSJSONSerialization's dataWithJSONObject:profileNames options:0 |error|:(missing value)
    return (current application's NSString's alloc()'s initWithData:jsonData encoding:(current application's NSUTF8StringEncoding)) as text
    """

    static let profileWindowScript = """
    on run argv
        set requestedProfile to item 1 of argv
        set launchCommand to item 2 of argv
        set requestedID to my textID(requestedProfile)
        tell application "/System/Applications/Utilities/Terminal.app"
            if not running then return "bellhop-terminal-not-running"
            set chosenSettings to missing value
            repeat with candidate in every settings set
                if my textID(name of candidate) is requestedID then
                    if chosenSettings is not missing value then return "bellhop-profile-unavailable"
                    set chosenSettings to settings set id (id of candidate)
                end if
            end repeat
            if chosenSettings is missing value then return "bellhop-profile-unavailable"
            if my textID(name of chosenSettings) is not requestedID then return "bellhop-profile-unavailable"
            set knownWindowIDs to (get id of every window)
            if not running then return "bellhop-terminal-not-running"
            set createdTab to do script ""
            set createdTTY to tty of createdTab
            if createdTTY is missing value or createdTTY is "" then return "bellhop-window-unavailable"
            set currentWindowIDs to (get id of every window)
            set createdWindowID to my newWindowID(knownWindowIDs, currentWindowIDs)
            if createdWindowID is missing value then return "bellhop-window-unavailable"

            -- An idle tab can contain unsubmitted input. Leave it open on refusal.
            set targetTab to my readyTab(createdWindowID, createdTTY, 30)
            if targetTab is missing value then return "bellhop-window-unavailable"
            set current settings of targetTab to chosenSettings
            if my textID(name of current settings of targetTab) is not requestedID then return "bellhop-profile-unavailable"
            set targetTab to my readyTab(createdWindowID, createdTTY, 0)
            if targetTab is missing value then return "bellhop-window-unavailable"
            do script launchCommand in targetTab
            activate
        end tell
        return "bellhop-dispatched"
    end run

    on readyTab(windowID, originalTTY, retries)
        tell application "/System/Applications/Utilities/Terminal.app"
            repeat with attempt from 0 to retries
                if not running then return missing value
                if not (exists window id windowID) then return missing value
                if (count of tabs of window id windowID) is not 1 then return missing value
                set targetTab to a reference to tab 1 of window id windowID
                if (tty of targetTab) is not originalTTY then return missing value
                if not (busy of targetTab) then return targetTab
                if attempt < retries then delay 0.1
            end repeat
        end tell
        return missing value
    end readyTab

    on textID(profileName)
        -- Compare exact Unicode characters, including case, spaces and diacritics.
        return id of (profileName as text)
    end textID

    on newWindowID(beforeSnapshot, afterSnapshot)
        -- Compare values outside Terminal's terminology, which defines its own contents property.
        set knownWindowIDs to my windowIDList(beforeSnapshot)
        set currentWindowIDs to my windowIDList(afterSnapshot)
        if knownWindowIDs is missing value or currentWindowIDs is missing value then return missing value
        set createdWindowID to missing value
        repeat with idIndex from 1 to (count of currentWindowIDs)
            set candidateID to item idIndex of currentWindowIDs
            if candidateID is not in knownWindowIDs then
                if createdWindowID is not missing value then return missing value
                set createdWindowID to candidateID
            end if
        end repeat
        return createdWindowID
    end newWindowID

    on windowIDList(snapshot)
        if class of snapshot is integer then return {snapshot}
        if class of snapshot is not list then return missing value
        repeat with idIndex from 1 to (count of snapshot)
            if class of item idIndex of snapshot is not integer then return missing value
        end repeat
        return snapshot
    end windowIDList
    """
}
