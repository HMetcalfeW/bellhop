import BellhopSupport
import SwiftUI

@MainActor @Observable
final class MacResourceMonitor {
    typealias Sample = @Sendable () async -> MacResourceReading
    typealias Factory = @MainActor () -> Sample

    private(set) var reading: MacResourceReading?
    @ObservationIgnored private var activeRun: UUID?

    func run(makeSample: Factory, pause: () async throws -> Void = { try await Task.sleep(for: .seconds(2)) }) async {
        guard !Task.isCancelled else { return }
        let run = UUID()
        activeRun = run
        reading = nil

        await withTaskCancellationHandler {
            defer { finish(run) }
            guard !Task.isCancelled else { return }
            let sample = makeSample()
            while activeRun == run && !Task.isCancelled {
                let next = await sample()
                // A read can finish after the page closes and another run starts.
                guard activeRun == run, !Task.isCancelled else { return }
                reading = next
                do { try await pause() } catch { return }
            }
        } onCancel: {
            Task { @MainActor in self.finish(run) }
        }
    }

    private func finish(_ run: UUID) {
        guard activeRun == run else { return }
        activeRun = nil
        reading = nil
    }
}

struct MacResourceDisplay {
    static let diskIOShare = "share of bytes read and written across measured agents"

    struct Metric {
        enum Missing: String {
            case unavailable = "no current reading"
            case measuring = "measuring"
            case idle = "idle"
        }

        let label: String
        let value: Double?
        var accessibilityLabel: String? = nil
        var missing: Missing = .unavailable

        var known: Double? {
            value.flatMap { (0...100).contains($0) ? $0 : nil }
        }

        func display(locale: Locale) -> String {
            guard let known else { return missing == .idle ? "Idle" : "—" }
            if known > 0 && known < 0.1 { return "<\(percent(0.1, locale: locale))" }
            return percent(known, locale: locale)
        }

        func spoken(locale: Locale) -> String {
            let name = accessibilityLabel ?? label
            guard let known else { return "\(name), \(missing.rawValue)." }
            let value = known > 0 && known < 0.1
                ? "less than \(percent(0.1, locale: locale))"
                : percent(known, locale: locale)
            return "\(name), \(value)."
        }

        private func percent(_ value: Double, locale: Locale) -> String {
            ((value == 0 ? 0 : value) / 100).formatted(.percent.precision(.fractionLength(0...1)).locale(locale))
        }
    }

    struct Row: Identifiable {
        enum Status: String {
            case measuring = "Measuring"
            case unavailable = "Unavailable"
            case notDetected = "Not detected"
        }

        let agent: AgentDescriptor
        let reading: AgentResourceReading?
        let status: Status?
        let isMeasuring: Bool
        var id: AgentID { agent.id }

        var metrics: [Metric] {
            let awaitingInterval: Metric.Missing = isMeasuring ? .measuring : .unavailable
            let diskLabel = reading?.diskIO == nil
                ? "Disk input and output" : "Disk input and output, \(MacResourceDisplay.diskIOShare)"
            return [Metric(label: "CPU", value: reading?.cpu, missing: awaitingInterval),
                    Metric(label: "Memory", value: reading?.memory, accessibilityLabel: "Estimated memory footprint"),
                    Metric(label: "Disk I/O", value: reading?.diskIO, accessibilityLabel: diskLabel,
                           missing: reading?.diskIOIdle == true ? .idle : awaitingInterval)]
        }

        func spoken(locale: Locale) -> String {
            if let status { return "\(status.rawValue)." }
            return metrics.map { $0.spoken(locale: locale) }.joined(separator: " ")
        }
    }

    let reading: MacResourceReading?

    private var isMeasuring: Bool { reading?.isMeasuring ?? true }

    var mac: [Metric] {
        [Metric(label: "CPU", value: reading?.cpu, missing: isMeasuring ? .measuring : .unavailable),
         Metric(label: "Memory", value: reading?.memory),
         Metric(label: "Disk used", value: reading?.diskUsed)]
    }

    var status: String? {
        if isMeasuring { return "Measuring…" }
        guard let agents = reading?.agents else { return "Readings unavailable" }
        return agents.isEmpty ? "No agents detected" : nil
    }

    var rows: [Row] {
        AgentDescriptor.all.map { agent in
            let detected = reading?.agents?.first { $0.agent == agent.id }
            let status: Row.Status? = if detected != nil { nil }
            else if reading == nil { .measuring }
            else if reading?.agents == nil { .unavailable }
            else { .notDetected }
            return Row(agent: agent, reading: detected, status: status, isMeasuring: isMeasuring)
        }
    }
}

struct MacResourcesView: View {
    static let activityHelp = "Agent CPU is a share of total Mac CPU capacity. "
        + "Agent memory is an estimated share of total RAM. Disk I/O is a \(MacResourceDisplay.diskIOShare)."
    let fixture: MacResourceReading?
    let makeSample: MacResourceMonitor.Factory?
    var storage: StorageWatchView?
    var storageFirst = false
    var concern: MacUsageConcern?
    var detailsExpanded = false
    var hasDetailsControl = false
    var highlighted: IslandTarget?
    var compact = false
    @State private var monitor = MacResourceMonitor()
    @Environment(\.locale) private var locale
    @Environment(\.bellhopSnapshot) private var snapshot
    private let metricWidth: CGFloat = 62

    var body: some View {
        let unavailable = MacResourceReading(cpu: nil, memory: nil, diskUsed: nil, agents: nil)
        let display = MacResourceDisplay(reading: fixture ?? (makeSample == nil || snapshot ? unavailable : monitor.reading))
        VStack(alignment: .leading, spacing: 0) {
            if storageFirst, let storage {
                storage
                Hairline(leading: 0, trailing: 0).accessibilityHidden(true)
            }
            summary(display)
                .padding(.top, compact ? 10 : 13)
                .padding(.bottom, compact ? 11 : 16)
            if !storageFirst, let storage {
                Hairline(leading: 0, trailing: 0).accessibilityHidden(true)
                storage
                Hairline(leading: 0, trailing: 0).accessibilityHidden(true)
            }
            activity(display)
                .padding(.top, compact ? 9 : 13)
                .padding(.bottom, compact ? 8 : 11)
        }
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            if !snapshot, fixture == nil, let makeSample {
                await monitor.run(makeSample: makeSample)
            }
        }
    }

    private func summary(_ display: MacResourceDisplay) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 20) {
                ForEach(display.mac, id: \.label) { metric in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(metric.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.text2)
                        value(metric)
                            .font(.system(size: 23, weight: .semibold))
                        track(metric.known.map { $0 / 100 })
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(metric.spoken(locale: locale))
                }
            }
            if let concern, !concern.opensStorage {
                Text(concern.detail(locale: locale))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func track(_ fraction: Double?) -> some View {
        GeometryReader { proxy in
            if let fraction {
                Capsule().fill(Theme.hairline)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Theme.text2).frame(width: proxy.size.width * fraction)
                    }
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }

    private func activity(_ display: MacResourceDisplay) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if compact {
                agentTable(display)
                if detailsExpanded { activityHelpText }
            } else {
                HStack(spacing: 6) {
                    activityHeading(display)
                    Spacer(minLength: 0)
                    if hasDetailsControl { infoControl }
                }
                if detailsExpanded { activityHelpText }
                agentTable(display)
            }
        }
        .help(Self.activityHelp)
    }

    private func activityHeading(_ display: MacResourceDisplay) -> some View {
        HStack(spacing: 6) {
            Text("Agent activity")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHint(Self.activityHelp)
            if let status = display.status {
                Text(status).foregroundStyle(Theme.text2)
            }
        }
    }

    private var activityHelpText: some View {
        Text(Self.activityHelp)
            .foregroundStyle(Theme.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var infoControl: some View {
        let target = IslandTarget.usage(.resourceDetails)
        return Image(systemName: "info.circle")
            .font(.system(size: 13))
            .foregroundStyle(Theme.text2)
            .frame(width: 24, height: 24)
            .background(HoverFill(hot: highlighted == target || detailsExpanded, radius: 6))
            .islandTarget(target)
            .accessibilityLabel("About agent activity")
            .accessibilityValue(detailsExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(Self.activityHelp)
            .id(target)
    }

    private func agentTable(_ display: MacResourceDisplay) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                if compact {
                    HStack(spacing: 6) {
                        activityHeading(display)
                        if hasDetailsControl { infoControl }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Agent").fontWeight(.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(true)
                }
                ForEach(["CPU", "Memory", "Disk I/O"], id: \.self) { label in
                    Text(label).fontWeight(.medium)
                        .frame(width: metricWidth, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .lineLimit(1)
            .frame(height: compact ? 24 : 21)
            .foregroundStyle(Theme.text2)
            Hairline(leading: 0, trailing: 0)
                .accessibilityHidden(true)
            ForEach(display.rows) { row in
                HStack(spacing: 14) {
                    HStack(spacing: 8) {
                        Text(row.agent.name).foregroundStyle(Theme.text1)
                        if row.status == .notDetected, display.status == nil {
                            Text(MacResourceDisplay.Row.Status.notDetected.rawValue).foregroundStyle(Theme.text2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !compact || row.status != .notDetected {
                        ForEach(row.metrics, id: \.label) { metric in
                            value(metric).frame(width: metricWidth, alignment: .trailing)
                        }
                    }
                }
                .lineLimit(1)
                .frame(height: 21)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.agent.name)
                .accessibilityValue(row.spoken(locale: locale))
            }
        }
    }

    private func value(_ metric: MacResourceDisplay.Metric) -> some View {
        Text(metric.display(locale: locale))
            .monospacedDigit()
            .foregroundStyle(metric.known == nil ? Theme.text2 : Theme.text1)
    }
}
