/// What `bellhop-hook await` and the app's decision server share, so the two cannot drift apart.
public enum DecisionWire {
    /// The decision socket's file name, inside Bellhop's support folder.
    public static let socketName = "decide.sock"

    /// The most bytes in one request line the app takes, newline excluded.
    public static let requestLineCap = 128 * 1024
    /// The most bytes the hook sends in one request line; kept clear of `requestLineCap`.
    public static let hookLineLimit = 120 * 1024

    /// The two reply bodies, exactly as the hook accepts them; anything else is no answer.
    public static let allowReply = #"{"d":"allow"}"#
    public static let denyReply = #"{"d":"deny"}"#
    public static let allowLine = allowReply + "\n"
    public static let denyLine = denyReply + "\n"

    /// Seconds, ordered `expiry < selfAlarm < hookTimeout`: the app gives up first, then the hook's
    /// own alarm ends it, and the agent's timeout for the hook entry comes last.
    public struct Timing: Equatable, Sendable {
        public let expiry: Int
        public let selfAlarm: Int
        public let hookTimeout: Int
    }

    public static let claude = Timing(expiry: 300, selfAlarm: 310, hookTimeout: 320)
    public static let codex = Timing(expiry: 120, selfAlarm: 130, hookTimeout: 140)

    /// The timing for `agent`, or nil for an agent that has none: such a request is never waited on.
    public static func timing(for agent: AgentID) -> Timing? { agent.descriptor?.approvalTiming }
}
