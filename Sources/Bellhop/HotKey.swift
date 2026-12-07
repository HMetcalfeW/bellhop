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
}

/// Pure keyboard decisions (plan 3.2). The controller reads keys and rows; this decides.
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

    static func action(keyCode: Int, characters: String?, modifiers: NSEvent.ModifierFlags = []) -> KeyAction {
        let held = modifiers.intersection([.command, .shift, .option, .control])
        if held == .command, characters?.lowercased() == "f" { return .find }
        if keyCode == escape { return .close }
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

/// How registering the hot key went.
enum HotKeyStatus: Equatable {
    case registered
    /// Another app holds the combination (`eventHotKeyExistsErr`).
    case taken
    /// Anything else: the handler or the registration failed for another reason.
    case failed
}

/// A global hot key through Carbon's `RegisterEventHotKey`, which needs no permission.
final class HotKey {
    /// The one place the combination is defined: control-option-B (Chrome and Safari use
    /// option-command-B for bookmarks).
    static let keyCode = UInt32(kVK_ANSI_B)
    static let modifiers = UInt32(controlKey | optionKey)

    private let action: () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init(action: @escaping () -> Void) {
        self.action = action
    }

    deinit { unregister() }

    /// Whether the combination is now ours. Safe to call again: a key we hold stays held.
    @discardableResult
    func register() -> HotKeyStatus {
        guard hotKeyRef == nil else { return .registered }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue().action()
                return noErr
            },
            1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
        guard installed == noErr else {
            NSLog("Bellhop: hot key handler failed (\(installed))")
            return .failed
        }
        let id = EventHotKeyID(signature: OSType(0x42_48_4F_50), id: 1)  // "BHOP"
        let status = RegisterEventHotKey(Self.keyCode, Self.modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        guard status == noErr else {
            NSLog("Bellhop: hot key unavailable (\(status))")
            unregister()
            return status == OSStatus(eventHotKeyExistsErr) ? .taken : .failed
        }
        return .registered
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
    }
}
