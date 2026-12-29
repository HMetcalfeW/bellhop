import AppKit
import Carbon.HIToolbox

/// What a key press does while the island is the key window.
enum KeyAction: Equatable {
    case none
    case close
    case find
    /// Move the highlight by one row: -1 up, +1 down.
    case move(Int)
    /// Perform the highlighted row.
    case activate
    /// Perform the nth live (jump) row, counting from zero: "1" is `jumpIndex(0)`.
    case jumpIndex(Int)
    /// Remove the highlighted live session.
    case remove
    /// Settings only: Back, Right (open the highlighted row if it has a chevron) and Space.
    case left, right, space
    /// Command-Return and Command-D: the chords that answer the open approval card. Plain Return never does.
    case allow, deny
    /// Tab and Shift-Tab: the same as Down and Up in the list view, nothing anywhere else.
    case tab(Int)
}

/// Pure keyboard decisions. The controller reads keys and rows; this decides.
enum KeyPolicy {
    static let escape = 53
    static let up = 126
    static let left = 123
    static let right = 124
    static let space = 49
    static let down = 125
    static let returnKey = 36
    static let enterKey = 76  // the keypad's
    static let delete = 51  // the key labelled delete or backspace
    static let forwardDelete = 117
    static let tab = 48

    static func pageDirection(keyCode: Int) -> Int? {
        switch keyCode {
        case Int(kVK_PageUp): -1
        case Int(kVK_PageDown): 1
        default: nil
        }
    }

    static func action(keyCode: Int, characters: String?, modifiers: NSEvent.ModifierFlags = []) -> KeyAction {
        let held = modifiers.intersection([.command, .shift, .option, .control])
        if held == .command, characters?.lowercased() == "f" { return .find }
        // The main Return key only: the keypad's Enter and Command-Delete (beside Return) never answer.
        if held == .command, keyCode == returnKey { return .allow }
        if held == .command, characters?.lowercased() == "d" { return .deny }
        if keyCode == escape { return .close }
        if keyCode == tab, held.isEmpty || held == .shift { return .tab(held.isEmpty ? 1 : -1) }
        guard held.isEmpty else { return .none }
        switch keyCode {
        case up: return .move(-1)
        case down: return .move(1)
        case returnKey, enterKey: return .activate
        case delete, forwardDelete: return .remove
        case left: return .left
        case right: return .right
        case space: return .space
        default: break
        }
        guard let characters, characters.count == 1, let digit = characters.first?.wholeNumberValue,
              (1...9).contains(digit), characters.first?.isASCII == true else { return .none }
        return .jumpIndex(digit - 1)
    }

    /// The highlight after moving by `delta` through `order`. No wrap. With nothing highlighted
    /// (or a highlight that is no longer listed) the first row is chosen, whichever way it moves.
    static func next(current: IslandTarget?, order: [IslandTarget], delta: Int) -> IslandTarget? {
        step(current: current, order: order, delta: delta)
    }

    /// The same move through any list of rows: settings' rows come from the model.
    static func step<Row: Equatable>(current: Row?, order: [Row], delta: Int) -> Row? {
        guard !order.isEmpty else { return nil }
        guard let current, let at = order.firstIndex(of: current) else { return order[0] }
        return order[min(max(at + delta, 0), order.count - 1)]
    }

    /// Only a click or the hot key opens the island for typing; a hover or a peek never takes focus.
    static func canBeKey(opener: Opener, mode: IslandMode) -> Bool {
        mode == .expanded && (opener == .click || opener == .hotKey)
    }

    /// The hot key toggles: an expanded island closes, anything else opens fully.
    static func hotKeyTarget(from mode: IslandMode) -> IslandMode {
        mode == .expanded ? .collapsed : .expanded
    }

    /// The nth live row's target, or nil when there are fewer rows than that.
    static func jumpTarget(index: Int, order: [IslandTarget]) -> IslandTarget? {
        let live = order.filter { if case .jump = $0 { true } else { false } }
        return live.indices.contains(index) ? live[index] : nil
    }
}

/// Takes turns among the waiting sessions. A new request limits the choice to requests. Failing that, a new
/// unconfirmed worker permission limits it to those, but not the one visited last, or asking again would bring it
/// straight back. A session is new until visited for its current wait, and again if its review becomes a request.
/// New ones go first, then the one visited longest ago; the one visited last gives way to any other in the choice.
struct WaitingSessionCycle {
    // Not a place in the list, which would skip sessions when one moves. A wait is told apart by its
    // alert time, so a session that asks again or escalates is new. A known failure's time falls back once
    // a question over it is answered, which is no new wait. A live card moves no time, hence `review`.
    private var visits: [String: (wait: Date, review: Bool, press: Int)] = [:]
    private var presses = 0

    mutating func next(in ordered: [AgentSession], localWaiting: Set<String>) -> AgentSession? {
        let waiting = ordered.filter { $0.phase == .attention }
        let ids = Set(waiting.map(\.id))
        visits = visits.filter { ids.contains($0.key) }
        func isReview(_ session: AgentSession) -> Bool {
            RowText.isUnconfirmedWorkerPermission(session, localWaiting: localWaiting)
        }
        // A request left as a review stays visited, even where its alert time falls back.
        for session in waiting where isReview(session) {
            guard let visit = visits[session.id], !visit.review, session.peekAlertSince <= visit.wait else { continue }
            visits[session.id] = (session.peekAlertSince, true, visit.press)
        }
        func isNew(_ session: AgentSession) -> Bool {
            guard let visit = visits[session.id] else { return true }
            let since = session.peekAlertSince
            let fellBack = since < visit.wait && session.phaseForDisplay == .error && session.hasKnownFailure
            return since != visit.wait && !fellBack || visit.review && !isReview(session)
        }
        func age(_ session: AgentSession) -> (Int, Int) { (isNew(session) ? 0 : 1, visits[session.id]?.press ?? 0) }
        let tiers = [waiting.filter { !isReview($0) },
                     waiting.filter { isReview($0) && visits[$0.id]?.press != presses }]
        let group = tiers.first { $0.contains(where: isNew) } ?? waiting
        let others = group.filter { visits[$0.id]?.press != presses }
        // `min` keeps the first of equals, which is list order.
        guard let next = (others.isEmpty ? group : others).min(by: { age($0) < age($1) }) else { return nil }
        presses += 1
        visits[next.id] = (next.peekAlertSince, isReview(next), presses)
        return next
    }
}

struct HotKeyCombination: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
}

enum WaitingShortcut: String, CaseIterable {
    case controlOptionJ
    case controlOptionShiftJ
    case off

    static let standard: Self = .controlOptionJ
    static let preferenceKey = "waitingShortcut"

    var combination: HotKeyCombination? {
        switch self {
        case .controlOptionJ: HotKeyCombination(keyCode: UInt32(kVK_ANSI_J), modifiers: HotKey.modifiers)
        case .controlOptionShiftJ:
            HotKeyCombination(keyCode: UInt32(kVK_ANSI_J), modifiers: HotKey.modifiers | UInt32(shiftKey))
        case .off: nil
        }
    }

    static func preference(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .standard
    }

    func save(in defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }
}

struct ShortcutSettings: Equatable {
    var openIslandAvailable = true
    var waiting: WaitingShortcut = .standard
    var unavailable: WaitingShortcut?
}

/// Global hot keys through Carbon's `RegisterEventHotKey`, which needs no permission.
final class HotKey {
    /// Control-Option-B (Chrome and Safari use Option-Command-B for bookmarks).
    static let keyCode = UInt32(kVK_ANSI_B)
    static let modifiers = UInt32(controlKey | optionKey)
    static let signature: OSType = 0x42_48_4F_50  // "BHOP"
    private static let openIsland = HotKeyCombination(keyCode: keyCode, modifiers: modifiers)

    typealias Register = (HotKeyCombination, EventHotKeyID) -> (() -> Void)?

    private struct Registration {
        let id: UInt32
        let unregister: () -> Void
    }

    private let defaults: UserDefaults
    private let register: Register
    private let open: () -> Void
    private let jump: () -> Void
    private var islandKey: Registration?
    private var waitingKey: Registration?
    private var handlerRef: EventHandlerRef?
    private var canRegister = false
    private var nextID: UInt32 = 0
    private(set) var settings = ShortcutSettings(openIslandAvailable: false, waiting: .off)

    init(defaults: UserDefaults = .standard, register: @escaping Register = HotKey.registerWithCarbon,
         open: @escaping () -> Void, jump: @escaping () -> Void) {
        self.defaults = defaults
        self.register = register
        self.open = open
        self.jump = jump
    }

    deinit {
        waitingKey?.unregister()
        islandKey?.unregister()
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    func start() {
        let status = installHandler()
        guard status == noErr else {
            NSLog("Bellhop: hot key handler failed (\(status))")
            let saved = WaitingShortcut.preference(in: defaults)
            settings.unavailable = saved == .off ? nil : saved
            return
        }
        registerSavedShortcuts()
    }

    func registerSavedShortcuts() {
        canRegister = true
        if islandKey == nil { islandKey = add(Self.openIsland) }
        settings.openIslandAvailable = islandKey != nil
        _ = setWaiting(WaitingShortcut.preference(in: defaults))
    }

    @discardableResult
    func setWaiting(_ shortcut: WaitingShortcut) -> ShortcutSettings {
        if shortcut != settings.waiting {
            var newKey: Registration?
            if let combination = shortcut.combination {
                guard canRegister, let registered = add(combination) else {
                    settings.unavailable = shortcut
                    return settings
                }
                newKey = registered
            }
            waitingKey?.unregister()
            waitingKey = newKey
            settings.waiting = shortcut
        }
        settings.unavailable = nil
        shortcut.save(in: defaults)
        return settings
    }

    @discardableResult
    func dispatch(_ id: EventHotKeyID) -> Bool {
        guard id.signature == Self.signature else { return false }
        if id.id == islandKey?.id {
            open()
        } else if id.id == waitingKey?.id {
            jump()
        } else {
            return false
        }
        return true
    }

    private func add(_ combination: HotKeyCombination) -> Registration? {
        nextID &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: nextID)
        guard let unregister = register(combination, id) else { return nil }
        return Registration(id: id.id, unregister: unregister)
    }

    private func installHandler() -> OSStatus {
        if handlerRef != nil { return noErr }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr,
                      Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue().dispatch(id)
                else { return OSStatus(eventNotHandledErr) }
                return noErr
            },
            1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
    }

    private static func registerWithCarbon(_ combination: HotKeyCombination, _ id: EventHotKeyID) -> (() -> Void)? {
        var key: EventHotKeyRef?
        let status = RegisterEventHotKey(combination.keyCode, combination.modifiers, id, GetApplicationEventTarget(), 0, &key)
        guard status == noErr, let key else {
            NSLog("Bellhop: hot key unavailable (\(status))")
            return nil
        }
        return { UnregisterEventHotKey(key) }
    }
}
