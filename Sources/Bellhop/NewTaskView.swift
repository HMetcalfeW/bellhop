import BellhopSupport
import SwiftUI

enum UsageLabel {
    struct Window {
        let remaining: String
        let reset: String

        var full: String { "\(remaining) · \(reset)" }
    }

    static func window(_ limit: LimitWindow, now: Date) -> Window {
        let remaining = max(0, 100 - min(max(limit.used, 0), 100))
        let percent = remaining > 0 && remaining < 1 ? "<1%" : "\(Int(remaining))%"
        let reset = limit.resetsAt.map { "resets in \(duration($0.timeIntervalSince(now)))" } ?? "reset unknown"
        return Window(remaining: "\(durationLabel(limit.minutes)) \(percent) left", reset: reset)
    }

    /// Whether a tile says "More headroom": this agent has at least 15 points more left than the other.
    /// An agent that is switched off, or has no fresh reading, takes no part in the comparison.
    static func hasMoreHeadroom(own: Double?, other: Double?, ownShown: Bool, otherShown: Bool) -> Bool {
        guard ownShown, otherShown, let own, let other else { return false }
        return own - other >= 15
    }

    static func detail(_ summary: UsageSummary, now: Date) -> String {
        let age = summary.seenAt.map { duration(now.timeIntervalSince($0)) + " ago" } ?? ""
        switch summary.status {
        case .missing: return "No usage reading"
        case .reset: return "Reset · reading \(age)"
        case .fresh: return "Read \(age)"
        case .stale: return "Stale · \(age)"
        }
    }

    /// What an enabled line says while it has no reading: the left text, the right-hand detail, and the
    /// one sentence VoiceOver reads for both. The detail is an instruction, so it stays true for every account.
    struct WaitingLine: Equatable {
        let text: String
        let detail: String
        var accessibility: String { "\(text). \(detail)." }
    }

    static let waitingLine = WaitingLine(text: "No reading yet", detail: "Start a new Antigravity session to read it")

    /// The right-hand detail of a line: the waiting instruction, or the reading's own age and state.
    static func detail(_ summary: UsageSummary, waiting: Bool, now: Date) -> String {
        waiting ? waitingLine.detail : detail(summary, now: now)
    }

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
    /// Wide enough for the longest source name at 11 pt semibold, so every line's windows start in one column.
    static let nameWidth: CGFloat = 68
    let usage: TaskUsage
    let now: Date

    /// The strip's height for that many lines; no lines, no strip.
    static func height(lines: Int) -> CGFloat { lines == 0 ? 0 : 1 + CGFloat(lines) * lineHeight }

    var body: some View {
        let lines = usage.stripLines(now: now)
        if !lines.isEmpty {
            VStack(spacing: 0) {
                Hairline(leading: 0, trailing: 0)
                ForEach(lines, id: \.self) { line($0) }
            }
            .padding(.horizontal, 20)
            .frame(height: Self.height(lines: lines.count))
        }
    }

    private func line(_ source: UsageSource) -> some View {
        let summary = usage.summary(for: source, now: now)
        let waiting = usage.isWaiting(source, now: now)
        return HStack(spacing: 8) {
            Text(source.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text1)
                .frame(width: Self.nameWidth, alignment: .leading)
            if waiting {
                Text(UsageLabel.waitingLine.text).foregroundStyle(Theme.text2)
            } else if summary.reportedLimit {
                Text("Rate limit reported").foregroundStyle(Phase.error.tint)
            } else {
                ForEach(Array(summary.windows.prefix(2).enumerated()), id: \.offset) { _, limit in
                    let label = UsageLabel.window(limit, now: now)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(label.remaining)
                            .foregroundStyle(limit.used >= 100 ? Phase.error.tint : limit.used >= 80 ? Phase.attention.tint
                                             : Theme.text2.color(increased: false))
                        Text(label.reset).foregroundStyle(Theme.text3)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(label.full)
                }
            }
            Spacer(minLength: 0)
            Text(UsageLabel.detail(summary, waiting: waiting, now: now)).foregroundStyle(Theme.text3)
        }
        .font(Theme.mono(10))
        .lineLimit(1)
        .frame(height: Self.lineHeight)
        .modifier(WaitingLabel(waiting: waiting))
    }
}

/// Reads the waiting line as one sentence instead of its two fragments.
private struct WaitingLabel: ViewModifier {
    let waiting: Bool

    func body(content: Content) -> some View {
        if waiting {
            content.accessibilityElement(children: .ignore).accessibilityLabel(UsageLabel.waitingLine.accessibility)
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
                    ForEach(Array(summary.windows.prefix(2).enumerated()), id: \.offset) { _, limit in
                        Text(UsageLabel.window(limit, now: now).full).foregroundStyle(Theme.text2)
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
        .background(selected ? Theme.fillRaised : Theme.fillHover, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ui.hovered == target ? AnyShapeStyle(Theme.text3.color(increased: false)) : AnyShapeStyle(Theme.hairline)) }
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
        let isModel = model.openList == .model
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<layout.columns, id: \.self) { column in
                    VStack(spacing: 0) {
                        ForEach(layout.column(column), id: \.index) { index, row in
                            listRow(row, target: .newTask(isModel ? .pickModel(index) : .pickEffort(index)))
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

    private func listRow(_ row: NewTaskListLayout.Row, target: IslandTarget) -> some View {
        HStack(spacing: 6) {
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
