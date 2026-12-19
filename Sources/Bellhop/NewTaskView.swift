import BellhopSupport
import SwiftUI

enum UsageLabel {
    struct Window {
        let remaining: String
        let reset: String
        let isLow: Bool

        var full: String { "\(remaining) · \(reset)" }
    }

    static func window(_ limit: LimitWindow, now: Date) -> Window {
        let remaining = max(0, 100 - min(max(limit.used, 0), 100))
        let percent = remaining > 0 && remaining < 1 ? "<1%" : "\(Int(remaining))%"
        let reset = limit.resetsAt.map { "resets in \(duration($0.timeIntervalSince(now)))" } ?? "reset unknown"
        return Window(remaining: "\(durationLabel(limit.minutes)) \(percent) left", reset: reset,
                      isLow: limit.used >= 80)
    }

    /// Whether a tile says "More headroom": this agent has at least 15 points more left than the other.
    /// An agent that is switched off, or has no fresh reading, takes no part in the comparison.
    static func hasMoreHeadroom(own: Double?, other: Double?, ownShown: Bool, otherShown: Bool) -> Bool {
        guard ownShown, otherShown, let own, let other else { return false }
        return own - other >= 15
    }

    static func detail(_ summary: UsageSummary, now: Date, compact: Bool = false) -> String {
        let age = summary.seenAt.map { duration(now.timeIntervalSince($0)) + " ago" } ?? ""
        switch summary.status {
        case .missing: return "No usage reading"
        case .reset: return compact ? "Reset · \(age)" : "Reset · reading \(age)"
        case .fresh: return "Read \(age)"
        case .stale: return "Stale · \(age)"
        }
    }

    struct WaitingLine: Equatable {
        let text: String
        let detail: String

        func accessibility(source: UsageSource) -> String { "\(source.name). \(text). \(detail)." }
    }

    static let waitingLine = WaitingLine(text: "No reading yet", detail: "Start a new Antigravity session to read it")

    private static func durationLabel(_ minutes: Int?) -> String {
        guard let minutes else { return "Limit" }
        return minutes == 10_080 ? "Week" : duration(Double(minutes) * 60)
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 60 else { return "<1m" }
        let minutes = Int(min(seconds / 60, 52_560_000))
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1440 { return "\(minutes / 60)h" + (minutes % 60 == 0 ? "" : " \(minutes % 60)m") }
        let hours = minutes / 60 % 24
        return "\(minutes / 1440)d" + (hours == 0 ? "" : " \(hours)h")
    }
}

struct UsageStrip: View {
    static let lineHeight: CGFloat = 28
    /// The tallest strip: a hairline and one line for each source.
    static let height = height(lines: UsageSource.allCases.count)
    static let horizontalInset: CGFloat = 20
    static let columnSpacing: CGFloat = 8
    static let nameWidth: CGFloat = 140
    static let windowWidth: CGFloat = 128
    let usage: TaskUsage
    let now: Date
    @Environment(\.islandGradientActive) private var gradientActive

    /// The strip's height for that many lines; no lines, no strip.
    static func height(lines: Int) -> CGFloat { lines == 0 ? 0 : 1 + CGFloat(lines) * lineHeight }

    static func windows(_ summary: UsageSummary, now: Date) -> [UsageLabel.Window] {
        summary.windows.prefix(2).map { UsageLabel.window($0, now: now) }
    }

    var body: some View {
        let lines = usage.stripLines(now: now)
        if !lines.isEmpty {
            VStack(spacing: 0) {
                Hairline(leading: 0, trailing: 0)
                ForEach(lines, id: \.self) { line($0) }
            }
            .padding(.horizontal, Self.horizontalInset)
            .background {
                if gradientActive {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Theme.islandGradientUsageBacking)
                        .padding(.horizontal, Self.horizontalInset / 2)
                }
            }
            .frame(height: Self.height(lines: lines.count))
        }
    }

    private func line(_ source: UsageSource) -> some View {
        let summary = usage.summary(for: source, now: now)
        let waiting = usage.isWaiting(source, now: now)
        return HStack(alignment: .firstTextBaseline, spacing: Self.columnSpacing) {
            provider(source, summary: summary, waiting: waiting)
            if waiting {
                Text(UsageLabel.waitingLine.detail).foregroundStyle(Theme.text2)
            } else if summary.reportedLimit {
                Text("Rate limit reported").fontWeight(.semibold).foregroundStyle(Theme.text1)
            } else {
                ForEach(Array(Self.windows(summary, now: now).enumerated()), id: \.offset) { _, label in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(label.remaining)
                            .fontWeight(label.isLow ? .semibold : .regular)
                            .foregroundStyle(label.isLow ? Theme.text1 : Theme.text2)
                        Text(label.reset).foregroundStyle(Theme.text3)
                    }
                    .frame(width: Self.windowWidth, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(label.full)
                }
            }
        }
        .font(Theme.mono(10))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.lineHeight)
        .modifier(WaitingLabel(source: waiting ? source : nil))
    }

    private func provider(_ source: UsageSource, summary: UsageSummary, waiting: Bool) -> some View {
        let outdated = summary.status == .stale || summary.status == .reset
        return VStack(alignment: .leading, spacing: 0) {
            Text(source.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text1)
            Text(waiting ? UsageLabel.waitingLine.text : UsageLabel.detail(summary, now: now, compact: true))
                .fontWeight(outdated ? .semibold : .regular)
                .foregroundStyle(outdated ? Theme.text1 : Theme.text2)
        }
        .frame(width: Self.nameWidth, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(source.name). \(UsageLabel.detail(summary, now: now)).")
    }
}

private struct WaitingLabel: ViewModifier {
    let source: UsageSource?

    func body(content: Content) -> some View {
        if let source {
            content.accessibilityElement(children: .ignore).accessibilityLabel(UsageLabel.waitingLine.accessibility(source: source))
        } else {
            content
        }
    }
}

struct NewTaskButton: View {
    let hot: Bool

    var body: some View {
        HeaderDisc(symbol: "plus", hot: hot, target: .newTask(.open), label: "New task", weight: .semibold)
    }
}

struct NewTaskView: View {
    static let height: CGFloat = 363
    static let lineHeight: CGFloat = 24
    /// Six lines: the folder section, or the list that opens in its place.
    static let regionHeight: CGFloat = 6 * lineHeight
    static let modelButtonWidth: CGFloat = 232
    let ui: IslandUI
    @Bindable var model: NewTaskModel
    let usage: TaskUsage
    let now: Date
    @Environment(\.islandPerform) private var perform
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.islandGradientActive) private var gradientActive

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold))
                Text("New task").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Theme.text1)
            .frame(height: ui.notch.height)
            .accessibilityLabel("Back to sessions")
            .islandTarget(.newTask(.back))

            HStack(spacing: 8) {
                ForEach(TaskHarness.allCases, id: \.self) { tile($0) }
            }
            .padding(.top, 6)
            choiceRow.padding(.top, 10)
            Group {
                if let layout = model.listLayout { choiceList(layout) } else { folderPicker }
            }
            .frame(height: Self.regionHeight, alignment: .top)
            .padding(.top, 10)
            Spacer(minLength: 4)
            promptField
            HStack(spacing: 10) {
                control(model.launching ? "Opening Terminal…" : "Launch in \(model.harness.name)",
                        .launch, enabled: !model.launching)
                if let message = model.message {
                    Text(message).font(.system(size: 11)).foregroundStyle(Phase.error.tint)
                        .lineLimit(2).accessibilityAddTraits(.updatesFrequently)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 32)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .frame(height: Self.height + ui.notch.height, alignment: .top)
    }

    private func tile(_ harness: TaskHarness) -> some View {
        let shown = usage.shows(harness)
        let summary = usage.summary(for: harness, now: now)
        let alternate: TaskHarness = switch harness {
        case .claude: .codex
        case .codex: .claude
        }
        let more = UsageLabel.hasMoreHeadroom(own: summary.headroom, other: usage.summary(for: alternate, now: now).headroom,
                                              ownShown: shown, otherShown: usage.shows(alternate))
        let selected = model.harness == harness
        let backing = selected ? Theme.fillRaised : (gradientActive ? Theme.islandGradientUsageBacking : Theme.fillHover)
        let target = IslandTarget.newTask(.selectHarness(harness))
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(harness.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                if selected {
                    Image(systemName: "checkmark").accessibilityLabel("Selected").foregroundStyle(Theme.text1)
                }
                Spacer(minLength: 0)
                if more { Text("More headroom").foregroundStyle(Phase.yourTurn.tint) }
            }
            if shown {
                if summary.reportedLimit {
                    Text("Rate limit reported").foregroundStyle(Phase.error.tint)
                } else {
                    ForEach(Array(UsageStrip.windows(summary, now: now).enumerated()), id: \.offset) { _, label in
                        Text(label.full).foregroundStyle(Theme.text2)
                    }
                }
                Text(UsageLabel.detail(summary, now: now)).foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 0)
        }
        .font(Theme.mono(10))
        .lineLimit(1)
        .padding(8)
        .frame(height: 81, alignment: .top)
        .background(backing, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(ui.hovered == target ? AnyShapeStyle(Theme.text3) : AnyShapeStyle(Theme.hairline))
        }
        .islandTarget(target)
    }

    // MARK: Model and effort

    private var choiceRow: some View {
        HStack(spacing: 8) {
            Text("Model").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2)
            if model.customEditing {
                customField
            } else {
                popup(model.modelTitle, .modelList, name: "Model", open: model.openList == .model)
            }
            Text("Effort").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2).padding(.leading, 8)
            popup(model.effortTitle, .effortList, name: "Effort", open: model.openList == .effort,
                  enabled: model.effortEnabled)
            Spacer(minLength: 0)
        }
        .frame(height: Self.lineHeight)
    }

    /// A pop-up button in System Settings' style: the value and the up-down glyph.
    private func popup(_ value: String, _ action: NewTaskAction, name: String, open: Bool, enabled: Bool = true) -> some View {
        let target = IslandTarget.newTask(action)
        let hot = (ui.hovered == target && enabled) || open
        let label = HStack(spacing: 6) {
            Text(RowText.truncateMiddle(value, limit: 28)).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Theme.text3)
        }
        .foregroundStyle(enabled ? Theme.text1 : Theme.text3)
        .padding(.horizontal, 10)
        .frame(height: Self.lineHeight)
        .fixedSize()
        .background(hot ? Theme.fillStrong : Theme.fillRaised, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("\(name), \(value)")
        return Group {
            if enabled { label.islandTarget(target) } else { label }
        }
    }

    /// The text field that takes the model button's place for Custom….
    private var customField: some View {
        Group {
            if snapshot {
                HStack(spacing: 0) {
                    Text(model.customDraft).font(.system(size: 12)).foregroundStyle(Theme.text1)
                    Rectangle().fill(Theme.text1).frame(width: 1, height: 14)
                    Spacer(minLength: 0)
                }
            } else {
                SearchField(text: $model.customDraft, placeholder: "Model ID", onSubmit: {
                    perform?(.newTask(.commitCustom))
                }, onFocus: { model.focus($0, in: .custom) }, focusOnMount: { model.customEditing })
                .accessibilityLabel("Model ID")
                .nativeRegion(.text)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: Self.modelButtonWidth, height: Self.lineHeight, alignment: .leading)
        .background(Theme.fillHover, in: RoundedRectangle(cornerRadius: 6))
    }

    /// The open list, in the folder section's place: ticked rows in up to three columns, and a status line.
    private func choiceList(_ layout: NewTaskListLayout) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<layout.columns, id: \.self) { column in
                    VStack(spacing: 0) {
                        ForEach(layout.column(column), id: \.index) { _, row in
                            listRow(row)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            .frame(height: CGFloat(layout.rowsPerColumn) * Self.lineHeight, alignment: .top)
            if let status = layout.status {
                HStack(spacing: 10) {
                    Text(status.text).font(.system(size: 11)).foregroundStyle(Theme.text3).lineLimit(1)
                        .accessibilityAddTraits(.updatesFrequently)
                    if status.retry { control("Try Again", .retryModels) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: Self.lineHeight)
            }
        }
    }

    private func listRow(_ row: NewTaskListLayout.Row) -> some View {
        let target = row.target
        return HStack(spacing: 6) {
            Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold))
                .frame(width: 12).opacity(row.selected ? 1 : 0)
            Text(row.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .foregroundStyle(row.selected ? Theme.text1 : Theme.text2)
        .padding(.horizontal, 8)
        .frame(height: Self.lineHeight)
        .background(HoverFill(hot: ui.hovered == target, radius: 5))
        .islandTarget(target)
        .accessibilityLabel(row.name)
        .accessibilityAddTraits(row.selected ? .isSelected : [])
    }

    private var folderPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Folder").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2)
                Text(model.folder.map(abbreviate) ?? "Choose a folder")
                    .font(Theme.mono(11)).foregroundStyle(Theme.text1)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                control("Choose…", .chooseFolder)
            }
            ForEach(Array(model.recent.enumerated()), id: \.offset) { index, path in
                let target = IslandTarget.newTask(.recentFolder(index))
                Label(abbreviate(path), systemImage: model.folder == path ? "checkmark" : "folder")
                    .font(Theme.mono(11)).foregroundStyle(model.folder == path ? Theme.text1 : Theme.text2)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 22)
                    .background(HoverFill(hot: ui.hovered == target, radius: 5))
                    .islandTarget(target)
            }
        }
    }

    private var promptField: some View {
        HStack(spacing: 8) {
            Text("Prompt").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2)
            Group {
                if snapshot {
                    Text(model.prompt.isEmpty ? "What should it do?" : model.prompt).foregroundStyle(Theme.text2)
                } else {
                    SearchField(text: $model.prompt, placeholder: "What should it do?", onSubmit: {
                        perform?(.newTask(.launch))
                    }, onFocus: { model.focus($0, in: .prompt) })
                    .accessibilityLabel("Task prompt")
                    .nativeRegion(.text)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 28)
            .background(Theme.fillHover, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func control(_ title: String, _ action: NewTaskAction, enabled: Bool = true) -> some View {
        let target = IslandTarget.newTask(action)
        let label = Text(title).font(.system(size: 11, weight: .semibold))
            .foregroundStyle(enabled ? Theme.text1 : Theme.text3)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(ui.hovered == target && enabled ? Theme.fillStrong : Theme.fillRaised,
                        in: RoundedRectangle(cornerRadius: 6))
        return Group {
            if enabled { label.islandTarget(target) } else { label }
        }
    }

    private func abbreviate(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
