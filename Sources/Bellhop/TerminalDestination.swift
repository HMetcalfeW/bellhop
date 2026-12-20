struct TerminalDestination: Codable, Hashable {
    enum App: String, CaseIterable, Codable {
        case appleTerminal, iTerm2, ghostty

        var name: String {
            switch self {
            case .appleTerminal: "Terminal"
            case .iTerm2: "iTerm2"
            case .ghostty: "Ghostty"
            }
        }

        var bundleIdentifier: String {
            switch self {
            case .appleTerminal: Jumper.terminalBundle
            case .iTerm2: "com.googlecode.iterm2"
            case .ghostty: "com.mitchellh.ghostty"
            }
        }
    }

    enum Location: String, Codable {
        case window, tab
    }

    let app: App
    let location: Location
    let profile: String?

    static let `default` = TerminalDestination(app: .appleTerminal, location: .window, profile: nil)
}

enum TerminalCapability: Equatable {
    case supported, unavailable, unverified
}

struct TerminalCapabilities: Equatable {
    let installation: TerminalCapability
    let window: TerminalCapability
    let tab: TerminalCapability
    let profiles: TerminalCapability
}

enum TerminalDestinationError: Error, Equatable {
    case appUnavailable(TerminalDestination.App)
    case unverified(TerminalDestination.App)
    case profileUnavailable
    case terminalNotRunning
    case windowUnavailable
    case automationDenied
    case timedOut
    case terminalFailed

    var message: String {
        switch self {
        case .appUnavailable(let app): "\(app.name) is unavailable. Choose another terminal and try again."
        case .unverified(let app): "This launch option is unavailable in \(app.name). Choose another destination."
        case .profileUnavailable: "The selected Terminal profile is unavailable. Choose another profile."
        case .terminalNotRunning: "Open Terminal and try again."
        case .windowUnavailable: "The new Terminal window isn’t ready. Check Terminal and try again."
        case .automationDenied: "Allow Bellhop to control Terminal in Automation settings."
        case .timedOut: "Terminal didn’t start the launcher in time. Try again."
        case .terminalFailed: "Could not open Terminal. Check that Terminal is available and try again."
        }
    }
}
