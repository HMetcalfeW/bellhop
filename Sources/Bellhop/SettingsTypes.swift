import BellhopSupport
import CoreGraphics
import Foundation

/// One cell of the agent-by-moment grid.
struct SoundSlot: Hashable {
    var bucket: String
    var moment: SoundMoment
}

enum PickerTab: Hashable {
    case builtin, files, library(String), search
}

enum SoundPickerPreview: Hashable {
    case choice(SoundChoice), defaultSound, song(String), track(Int)
}

/// The settings menu's pages. `root` is the menu; `main` stays the name of the Sounds page.
enum SettingsRoute: Equatable {
    case root
    case main
    case phone
    case phonePairing
    case phoneSubscription
    case phoneAlerts(AgentID)
    case hooks
    case smart
    case smartModel
    case smartSent
    case general
    case usageAndCosts
    case appearance
    case waitingShortcut
    case about
    case picker(SoundSlot)
    case clip(SoundSlot)
    case agents(AgentsRoute)

    /// How many pages deep: the root is 1. Forward is a deeper page.
    var depth: Int {
        switch self {
        case .root: 1
        case .main, .phone, .hooks, .smart, .general, .usageAndCosts, .appearance, .about: 2
        case .picker, .phonePairing, .phoneSubscription, .phoneAlerts, .waitingShortcut, .smartModel, .smartSent: 3
        case .clip: 4
        case .agents(let route):
            switch route {
            case .home: 2
            case .folder: 3
            case .topic(let topic): topic.parent == nil ? 3 : 4
            case .list: 5
            }
        }
    }

    var showsPrivatePhoneDetails: Bool {
        self == .phonePairing || self == .phoneSubscription
    }
}

extension RootRowKind {
    var route: SettingsRoute {
        switch self {
        case .sounds: .main
        case .phone: .phone
        case .agents: .agents(.home)
        case .hooks: .hooks
        case .smart: .smart
        case .general: .general
        case .usageAndCosts: .usageAndCosts
        case .appearance: .appearance
        case .about: .about
        }
    }
}

/// What the Smart Titles pages can ask for. The text fields are not actions: they edit drafts the model commits.
enum SmartAction: Hashable {
    case select(SmartProvider)
    case pasteKey, removeKey, chooseCommand
    case openModel, openSent
    case sendTest
    case chooseModel(String)
}

enum AppearancePreviewMode: String, CaseIterable {
    case expanded = "Expanded"
    case peek = "Peek"
}

enum AppearanceAction: Hashable {
    case preview(AppearancePreviewMode)
    case palette(AppearancePreferences.Palette)
    case finish(AppearancePreferences.Finish)
    case customColor(CustomGradientStop)
    case resetCustomColors, applyCustom, cancelCustom
    case detail(AppearancePreferences.Detail)
    case dim, brighten, reset

    var scrollAnchor: AppearanceScrollAnchor {
        switch self {
        case .preview: .preview
        case .palette: .palette
        case .customColor(let stop): .customColor(stop)
        case .resetCustomColors, .applyCustom, .cancelCustom: .customActions
        case .finish: .finish
        case .dim, .brighten: .light
        case .detail: .detail
        case .reset: .reset
        }
    }
}

enum AppearanceScrollAnchor: Hashable {
    case preview, palette, finish, light, detail, reset
    case customColor(CustomGradientStop)
    case customActions
}

/// Each opening has its own identity so a stale button cannot confirm a newly opened question.
struct RestoreConfirmation: Hashable {
    let target: RestoreTarget
    let id = UUID()
}

enum SettingsAction: Hashable {
    case open, openHooks, back, toggleEnabled
    case editSlot(SoundSlot), playSlot(SoundSlot), resetSlot(SoundSlot)
    case tab(PickerTab)
    case choose(SoundChoice), previewPicker(SoundPickerPreview), clipTone(String), chooseFile, deleteClip(String)
    case cancelClipDeletion, confirmClipDeletion(String)
    case librarySongs, libraryPlaylists, libraryPlaylist(String)
    case librarySong(String), libraryAction(String)
    case submitSearch, searchResult(Int), openStore(String)
    case clipControl(ClipAdjustment), playDraft, saveDraft
    case openPage(RootRowKind)
    case phone(PhoneSettingsAction)
    case agents(AgentsAction)
    case smart(SmartAction)
    case appearance(AppearanceAction)
    case toggleHook(AgentID), confirmHookOff(AgentID), cancelHookOff, repairHook(AgentID)
    case toggleApproval(AgentID), confirmApprovalOn(AgentID), cancelApprovalOn, repairApproval(AgentID)
    case toggleLogin, toggleHoverOpen, toggleKeepHistory, togglePullRequests, toggleExternalSignals
    case toggleClaudeUsage, toggleClaudeCost, toggleCodexUsage, toggleAgyUsage, toggleRefreshUsageWhileIdle
    case toggleProviderDetails
    case openWaitingShortcut, setWaitingShortcut(WaitingShortcut)
    case openRepository, openFeedback, quit
    // About's Updates group.
    case update(UpdateIntent)
    case toggleUpdateChecks, openReleases
    case requestRestore(RestoreTarget)
    case cancelRestore(RestoreConfirmation), confirmRestore(RestoreConfirmation)

    var isRestoreAction: Bool {
        switch self {
        case .requestRestore, .cancelRestore, .confirmRestore: true
        default: false
        }
    }

    var requiresOpenAbout: Bool {
        switch self {
        case .openRepository, .openFeedback, .quit, .update, .toggleUpdateChecks, .openReleases: true
        default: isRestoreAction
        }
    }

    /// True for rows of a scrolling list, so one scrolled out of view cannot be clicked. That includes buttons
    /// and questions inside a page that scrolls (such as Hooks or Phone) or a list (`PickerList`). The gear,
    /// Back and tabs are not.
    var inList: Bool {
        switch self {
        case .previewPicker(.defaultSound): false
        case .openPage, .appearance, .openHooks, .choose, .clipTone, .chooseFile, .deleteClip,
             .libraryPlaylists, .libraryPlaylist, .librarySong, .libraryAction, .searchResult, .previewPicker,
             .smart(.chooseModel),
             .toggleHook, .repairHook, .confirmHookOff, .cancelHookOff,
             .toggleApproval, .confirmApprovalOn, .cancelApprovalOn, .repairApproval,
             .editSlot, .playSlot,
             .toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .togglePullRequests, .toggleExternalSignals,
             .toggleClaudeUsage, .toggleClaudeCost, .toggleCodexUsage, .toggleAgyUsage,
             .toggleRefreshUsageWhileIdle, .toggleProviderDetails, .openWaitingShortcut,
             .openRepository, .openFeedback, .quit, .update, .toggleUpdateChecks, .openReleases,
             .requestRestore, .cancelRestore, .confirmRestore:
            true
        // Try Again sits inside the scrolling list, so a tab click above it cannot be swallowed by it.
        case .agents(let action): action.inList || action == .retry
        case .phone(let action): action.inList
        case .open, .back, .toggleEnabled, .resetSlot, .tab,
             .librarySongs, .clipControl,
             .submitSearch, .openStore, .playDraft, .saveDraft, .cancelClipDeletion, .confirmClipDeletion,
             .smart, .setWaitingShortcut:
            false
        }
    }

    /// Doing it twice in a row changes nothing more (a preview, the gear), so a fast repeat is honoured.
    var survivesRepeatedClicks: Bool {
        switch self {
        case .playSlot, .playDraft, .previewPicker, .open: true
        default: false
        }
    }

    /// True for most actions in `keyRows`, which decides what the arrow keys reach. The clip editor's controls
    /// and the Smart Titles key and command buttons are in `keyRows` too, yet false here.
    var isRow: Bool {
        switch self {
        case .openPage, .appearance, .toggleEnabled, .editSlot, .resetSlot, .choose, .chooseFile,
             .cancelClipDeletion, .confirmClipDeletion,
             .libraryPlaylists, .libraryPlaylist, .librarySong, .searchResult,
             .phone, .smart(.select), .smart(.openModel), .smart(.openSent), .smart(.sendTest), .smart(.chooseModel),
             .toggleHook, .toggleApproval, .toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .togglePullRequests, .toggleExternalSignals,
             .toggleClaudeUsage, .toggleClaudeCost, .toggleCodexUsage, .toggleAgyUsage, .toggleRefreshUsageWhileIdle,
             .toggleProviderDetails, .openWaitingShortcut, .setWaitingShortcut, .openRepository, .openFeedback, .quit,
             .update, .toggleUpdateChecks, .openReleases, .requestRestore, .cancelRestore, .confirmRestore:
            true
        case .agents(let action): action.isRow
        case .smart(.pasteKey), .smart(.removeKey), .smart(.chooseCommand):
            false
        case .open, .openHooks, .back, .playSlot, .tab, .clipTone, .deleteClip, .librarySongs, .libraryAction, .previewPicker,
             .submitSearch, .openStore, .clipControl, .playDraft, .saveDraft,
             .confirmHookOff, .cancelHookOff, .repairHook,
             .confirmApprovalOn, .cancelApprovalOn, .repairApproval:
            false
        }
    }

    /// The row opens a page or a list: Right performs it.
    var hasChevron: Bool {
        switch self {
        case .openPage, .editSlot, .libraryPlaylists, .libraryPlaylist, .openWaitingShortcut: true
        case .smart(.openModel), .smart(.openSent): true
        case .phone(.setup), .phone(.subscription), .phone(.moments): true
        case .agents(let action): action.hasChevron
        default: false
        }
    }
}

enum SettingsLayout {
    /// The settings body under the notch for the short pages.
    static let compact: CGFloat = 216
    static let root = SettingsMetrics.pageInset + CGFloat(RootRowKind.allCases.count) * SettingsMetrics.playRowHeight
        + CGFloat(RootRowKind.groups.count - 1) * rootGroupGap + SettingsMetrics.pageFoot
    static let rootGroupGap: CGFloat = 16
    /// Reserve room for the Detailed preview, contrast note and Reset above the bottom inset.
    static let appearance: CGFloat = 568
    static let customGradientFields: CGFloat = 58
    static let customGradientActions: CGFloat = 40
    static let customGradientEditor = customGradientFields + customGradientActions + SettingsMetrics.sectionHeaderHeight + 8

    static func visibleHeight(for route: SettingsRoute?, preferred: CGFloat, available: CGFloat) -> CGFloat {
        switch route {
        case .root, .appearance, .general, .usageAndCosts, .about, nil: min(preferred, available)
        default: preferred
        }
    }
    /// How many lines the standing footer under the Allow and Deny group takes at the page's width.
    static let approvalFooterLines = 2
    /// `footerLines` is each footer paragraph's line count (11 pt text, 2 pt spacing). The page shows at most `full`.
    static func hooks(question: CGFloat, footerLines: [Int], hookRows: Int, approvalRows: Int) -> CGFloat {
        let hooks = CGFloat(hookRows) * hookRowHeight
        let group = SettingsMetrics.sectionGap + SettingsMetrics.sectionHeaderHeight
            + CGFloat(approvalRows) * hookRowHeight
        let footers = footerLines.reduce(CGFloat(0)) { $0 + footerGap + CGFloat($1) * footerLineHeight }
        return SettingsMetrics.pageInset + hooks + group + question + footers + SettingsMetrics.pageFoot
    }
    static let hookRowHeight: CGFloat = 48
    /// A question under a row plus the 8 pt that closes it. The Allow and Deny consequence takes two lines.
    static let hookQuestion: CGFloat = hookRowHeight + 8
    static let approvalQuestionRow: CGFloat = 60
    static let approvalQuestion: CGFloat = approvalQuestionRow + 8
    static let footerGap: CGFloat = 6
    static let footerLineHeight: CGFloat = 15

    /// The Smart Titles page and the two pages under it share one height, so drilling in does not resize the island.
    static let smart: CGFloat = 432
    static let phonePairing: CGFloat = 256
    static let generalGroupGap: CGFloat = 16
    static let general = SettingsMetrics.pageInset + 7 * SettingsMetrics.rowHeight + 2 * generalGroupGap
        + SettingsMetrics.pageFoot
    static let usageDetailRow: CGFloat = 54
    private static let usageGroupHeight = generalGroupGap + SettingsMetrics.rowHeight + footerGap + footerLineHeight

    static func usage(providerRows: [UsageRow], showsClaudeCost: Bool = true,
                      costError: Bool = false, providerDetailsError: Bool = false) -> CGFloat {
        let providerHeight = providerRows.reduce(CGFloat(0)) { height, row in
            height + (row.hasDetail ? usageDetailRow : SettingsMetrics.rowHeight)
        }
        let estimate = showsClaudeCost ? usageGroupHeight : 0
        let error = showsClaudeCost && costError ? footerGap + 2 * footerLineHeight : 0
        let details = usageGroupHeight + footerLineHeight
        let detailsError = providerDetailsError ? footerGap + 2 * footerLineHeight : 0
        let content = SettingsMetrics.pageInset + providerHeight + usageGroupHeight + details + detailsError + estimate + error
        return min(content + SettingsMetrics.pageFoot, full)
    }
    /// The Open at Login error line under the first group on General.
    static let loginError: CGFloat = 22
    /// About's Updates group when there is an updater: three rows, a 16 pt gap and a footnote that may run to two lines.
    static let aboutUpdates: CGFloat = 3 * SettingsMetrics.rowHeight + 16 + 40
    static let aboutLinks: CGFloat = compact + SettingsMetrics.rowHeight
    static func restoreQuestion(includesBuild: Bool) -> CGFloat {
        includesBuild ? 74 : 58
    }
    /// The configured Phone page's content height with two agent rows in its "Alert me when" group.
    private static let phoneConfiguredTwoAgents: CGFloat = 488
    /// Content height: the page shows at most `full` of it and scrolls the rest.
    static func phoneConfigured(agentRows: Int) -> CGFloat {
        phoneConfiguredTwoAgents + CGFloat(agentRows - 2) * SettingsMetrics.playRowHeight
    }
    /// The settings body under the notch for Sounds, the picker and Agents.
    static let full: CGFloat = 488
    /// The tallest settings page, including the custom editor when open.
    static var height: CGFloat { appearance + customGradientEditor }

    /// The body's height under the notch, before the panel shadow.
    static func height(for route: SettingsRoute?, phoneConfigured: Bool = false,
                       phoneAgentRows: Int = AgentDescriptor.all.count,
                       roster: [AgentDescriptor] = AgentDescriptor.all) -> CGFloat {
        switch route {
        case .root, nil: root
        case .hooks:
            min(hooks(question: 0, footerLines: [approvalFooterLines], hookRows: roster.count, approvalRows: roster.count), full)
        case .waitingShortcut, .phoneAlerts: compact
        case .about: aboutLinks
        case .general: general
        case .usageAndCosts: usage(providerRows: SystemRows.usageRows(.healthy))
        case .appearance: appearance
        case .smart, .smartModel, .smartSent: smart
        case .phone: phoneConfigured ? min(Self.phoneConfigured(agentRows: phoneAgentRows), full) : compact
        case .phonePairing, .phoneSubscription: phonePairing
        case .main, .picker, .agents: full
        case .clip: SettingsMetrics.clipHeight(showsOverview: true)
        }
    }
}
