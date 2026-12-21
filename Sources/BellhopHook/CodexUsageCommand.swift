import BellhopSupport
import CoreFoundation
import Darwin
import Foundation
import os

/// The app calls this only when idle usage checks are enabled. Account details require a separate
/// opt-in before and after the same quota request.
enum CodexUsageCommand {
    private static let failure: Int32 = 4

    static func run(_ arguments: ArraySlice<String>) -> Int32 {
        // Leave time for child shutdown and encoding before the app's reader timeout.
        let deadline = ContinuousClock.now + .seconds(IdleUsageTiming.codexSeconds)
        let env = ProcessInfo.processInfo.environment
        let requestsDetails = arguments.elementsEqual(["--provider-details"])
        guard arguments.isEmpty || requestsDetails,
              let codex = CodexLocator.resolve(environment: env, home: Installer.home,
                                              systemBinDirs: CodexLocator.systemBinDirs(forHook: env))
        else { return failure }
        let usageDirectory = supportDir.appendingPathComponent("usage", isDirectory: true)
        let readsDetails = requestsDetails && UsageConsent.providerDetails.isEnabled(in: usageDirectory)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM)
        let registered = DispatchSemaphore(value: 0)
        term.setRegistrationHandler { registered.signal() }
        term.setEventHandler { cancelled.withLock { $0 = true } }
        term.activate()
        // Until the source is registered, the default action safely exits before any child starts.
        registered.wait()
        signal(SIGTERM) { _ in }
        defer { term.cancel() }
        let isCancelled = { cancelled.withLock { $0 } }
        let remaining = deadline - .now
        guard !isCancelled(), remaining > .zero,
              let rpc = try? CodexRPC(codex: codex.url, home: CodexInstaller.codexHome,
                                      overall: remaining / .seconds(1), isCancelled: isCancelled)
        else { return failure }
        defer { rpc.close(grace: IdleUsageTiming.shutdownGrace) }
        rpc.rejectsUnparseableLines = true
        guard (try? rpc.handshake()) != nil,
              let result = try? rpc.call("account/rateLimits/read", anyParams: NSNull()),
              let snapshot = genericSnapshot(in: result),
              let windows = quotaWindows(in: snapshot) else { return failure }
        let quota = UsageReading(windows: windows, seenAt: Date())
        let details = readsDetails && UsageConsent.providerDetails.isEnabled(in: usageDirectory)
            ? CodexAccountDetails(snapshot: snapshot, duplicate: legacySnapshot(in: result)) : nil
        guard let data = try? JSONEncoder().encode(IdleUsageReply(quota: quota, codexDetails: details)),
              data.count <= 4096, !isCancelled()
        else { return failure }
        do { try FileHandle.standardOutput.write(contentsOf: data) } catch { return failure }
        return 0
    }

    private static func genericSnapshot(in result: [String: Any]) -> [String: Any]? {
        if let buckets = result["rateLimitsByLimitId"], !(buckets is NSNull) {
            guard let byID = buckets as? [String: Any], let codex = byID["codex"] as? [String: Any]
            else { return nil }
            return isGeneric(codex) ? codex : nil
        }
        return legacySnapshot(in: result)
    }

    private static func legacySnapshot(in result: [String: Any]) -> [String: Any]? {
        guard let legacy = result["rateLimits"] as? [String: Any], isGeneric(legacy),
              // Older servers omit the ID. A name for a different bucket makes that form ambiguous.
              !absent(legacy["limitId"]) || absent(legacy["limitName"])
                || (legacy["limitName"] as? String)?.lowercased() == "codex"
        else { return nil }
        return legacy
    }

    private static func isGeneric(_ snapshot: [String: Any]) -> Bool {
        (absent(snapshot["limitId"]) || snapshot["limitId"] as? String == "codex")
            && absent(snapshot["normalModelSlug"])
    }

    private static func quotaWindows(in snapshot: [String: Any]) -> [LimitWindow]? {
        var windows: [LimitWindow] = []
        for field in ["primary", "secondary"] {
            guard let raw = snapshot[field], !(raw is NSNull) else { continue }
            guard let window = raw as? [String: Any], let parsed = parse(window) else { return nil }
            windows.append(parsed)
        }
        return windows.isEmpty ? nil : windows
    }

    private static func parse(_ window: [String: Any]) -> LimitWindow? {
        let minutes = integer(window["windowDurationMins"])
        let reset = integer(window["resetsAt"])
        guard let used = integer(window["usedPercent"]), (0...Int(Int32.max)).contains(used),
              absent(window["windowDurationMins"]) || minutes.map({ $0 > 0 }) == true,
              absent(window["resetsAt"]) || reset.map({ (1...253_402_300_799).contains($0) }) == true
        else { return nil }
        return LimitWindow(minutes: minutes, used: Double(used), reset: reset.map(Double.init))
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    private static func absent(_ value: Any?) -> Bool { value == nil || value is NSNull }
}
