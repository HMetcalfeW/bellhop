import AppKit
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
        let reset = limit.resetsAt.map { "resets in \(duration($0.timeIntervalSince(now)))" } ?? "reset unknown"
        return Window(remaining: "\(durationLabel(limit.minutes)) \(percent(limit)) left", reset: reset,
                      isLow: limit.used >= 80)
    }

    static func percent(_ limit: LimitWindow) -> String {
        let remaining = limit.remainingPercent
        return remaining > 0 && remaining < 1 ? "<1%" : "\(Int(remaining))%"
    }

    static func spokenPercent(_ limit: LimitWindow) -> String {
        let value = percent(limit)
        return value == "<1%" ? "Less than 1%" : value
    }

    /// Whether a tile says "More headroom": this agent has at least 15 points more left than the other.
    /// An agent that is switched off, or has no fresh reading, takes no part in the comparison.
    static func hasMoreHeadroom(own: Double?, other: Double?, ownShown: Bool, otherShown: Bool) -> Bool {
        guard ownShown, otherShown, let own, let other else { return false }
        return own - other >= 15
    }

    static func detail(_ summary: UsageSummary, now: Date, compact: Bool = false) -> String {
        let age = (summary.limitReportedAt ?? summary.quotaSeenAt).map { ageSince($0, now: now) } ?? ""
        switch summary.status {
        case .missing: return "No usage reading"
        case .reset: return compact ? "Reset · \(age)" : "Reset · reading \(age)"
        case .fresh: return "Read \(age)"
        case .stale: return "Stale · \(age)"
        }
    }

    static func readAge(_ seenAt: Date, now: Date) -> String {
        "Read \(ageSince(seenAt, now: now))"
    }

    static func ageSince(_ date: Date, now: Date) -> String {
        "\(duration(now.timeIntervalSince(date))) ago"
    }

    static let waitingTitle = "No reading yet"

    static func waitingDetail(for source: UsageSource) -> String {
        let origin = source == .codex ? "local sessions" : "the status line"
        return "From \(origin) or an enabled idle check"
    }

    static func rateLimitTitle(isStale: Bool) -> String {
        isStale ? "Past rate limit report" : "Rate limit reported"
    }

    static func durationLabel(_ minutes: Int?) -> String {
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

struct NewTaskButton: View {
    let hot: Bool

    var body: some View {
        HeaderDisc(symbol: "plus", hot: hot, target: .newTask(.open), label: "New task", weight: .semibold)
    }
}

struct NewTaskView: View {
    static let lineHeight: CGFloat = 24
    static let regionHeight = CGFloat(NewTaskListLayout.lines) * lineHeight
    static let modelButtonWidth: CGFloat = 232
    private static let effortButtonWidth: CGFloat = 136
    static let horizontalInset: CGFloat = 20
    static let tileSpacing: CGFloat = 8
    static let tileInset: CGFloat = 8
    static let usageSpacing: CGFloat = 8
    static let resetMinimumScale: CGFloat = 0.9
    private static let topInset: CGFloat = 6
    private static let tileHeight: CGFloat = 76
    private static let sectionGap: CGFloat = 10
    static let noteHeight: CGFloat = 20
    private static let folderHeight: CGFloat = 28
    private static let promptGap: CGFloat = 8
    private static let promptLabelHeight: CGFloat = 16
    private static let promptLabelGap: CGFloat = 4
    fileprivate static let promptHeight: CGFloat = 54
    private static let destinationHeight: CGFloat = 48
    private static let launchGap: CGFloat = 8
    private static let launchHeight: CGFloat = 42
    private static let launchButtonHeight: CGFloat = 32
    private static let bottomInset: CGFloat = 12

    /// The form's height with one note line for each agent the launcher cannot start.
    static func height(unavailable: Int) -> CGFloat {
        topInset + folderHeight + promptGap + promptLabelHeight + promptLabelGap + promptHeight
            + sectionGap + tileHeight + CGFloat(unavailable) * noteHeight + sectionGap + lineHeight
            + sectionGap + destinationHeight + launchGap + launchHeight + bottomInset
    }

    /// The height for the shipped agents, which is what the island sizes its panel to.
    static let height = height(unavailable: NewTaskModel.notes().count)

    static func height(chooserOpen: Bool) -> CGFloat { height + (chooserOpen ? regionHeight : 0) }

    let ui: IslandUI
    @Bindable var model: NewTaskModel
    let usage: TaskUsage
    let now: Date
    @Environment(\.islandPerform) private var perform
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.islandGradientActive) private var gradientActive

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            folderRow.padding(.top, Self.topInset)
            if model.openList == .folder {
                folderList.frame(height: Self.regionHeight, alignment: .top)
            }
            promptField.padding(.top, Self.promptGap)
            HStack(spacing: Self.tileSpacing) {
                ForEach(model.liveHarnesses, id: \.self) { liveTile($0) }
            }
            .padding(.top, Self.sectionGap)
            ForEach(model.notes) { note($0) }
            choiceRow.padding(.top, Self.sectionGap)
            if model.openList == .model || model.openList == .effort {
                presentChoiceList()
            }
            destinationRow.padding(.top, Self.sectionGap)
            if model.openList == .terminal || model.openList == .style || model.openList == .location {
                presentChoiceList()
            }
            launchRow.padding(.top, Self.launchGap)
        }
        .padding(.horizontal, Self.horizontalInset)
        .padding(.bottom, Self.bottomInset)
        .frame(height: Self.height(unavailable: model.notes.count) + (model.openList != nil ? Self.regionHeight : 0) + ui.notch.height, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 10) {
            SettingsBackDisc(hot: ui.hovered == .newTask(.back))
                .accessibilityLabel("Back to sessions")
                .islandTarget(.newTask(.back))
            Text("New task")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text1)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.leading, -2)
        .frame(height: ui.notch.height)
    }

    /// An agent that cannot launch: its name and the registry's reason, flat and named by no target.
    private func note(_ note: NewTaskNote) -> some View {
        Text(note.text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text3)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, Self.tileInset)
            .frame(maxWidth: .infinity, minHeight: Self.noteHeight, maxHeight: Self.noteHeight, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(note.agent)
            .accessibilityValue(note.accessibilityValue)
    }

    private func liveTile(_ harness: TaskHarness) -> some View {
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
                    Image(systemName: "checkmark").accessibilityHidden(true).foregroundStyle(Theme.text1)
                }
                Spacer(minLength: 0)
                if more { Text("More headroom").foregroundStyle(Theme.text2) }
            }
            if shown {
                if summary.reportedLimit {
                    Text("Rate limit reported").foregroundStyle(Theme.text1)
                } else {
                    ForEach(Array(UsageStrip.windows(summary, now: now).enumerated()), id: \.offset) { _, label in
                        HStack(spacing: Self.usageSpacing) {
                            Text(label.remaining)
                                .fontWeight(label.isLow ? .semibold : .regular)
                                .foregroundStyle(label.isLow ? Theme.text1 : Theme.text2)
                                .layoutPriority(1)
                            Text(label.reset)
                                .foregroundStyle(Theme.text2)
                                .minimumScaleFactor(Self.resetMinimumScale)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(label.full)
                    }
                }
                Text(UsageLabel.detail(summary, now: now))
                    .foregroundStyle(Theme.text2)
                    .fontWeight(summary.status == .stale || summary.status == .reset ? .semibold : .regular)
            }
            Spacer(minLength: 0)
        }
        .font(Theme.mono(10))
        .lineLimit(1)
        .padding(Self.tileInset)
        .frame(height: Self.tileHeight, alignment: .top)
        .background(backing, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(ui.hovered == target ? AnyShapeStyle(Theme.text3) : AnyShapeStyle(Theme.hairline))
        }
        .islandTarget(target)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            Text(value).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Theme.text3)
                .fixedSize()
        }
        .foregroundStyle(enabled ? Theme.text1 : Theme.text3)
        .padding(.horizontal, 10)
        .frame(width: popupWidth(action), height: Self.lineHeight)
        .background(hot ? Theme.fillStrong : Theme.fillRaised, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("\(name), \(value)")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .help(value)
        return Group {
            if enabled { label.islandTarget(target) } else { label }
        }
    }

    private func popupWidth(_ action: NewTaskAction) -> CGFloat? {
        switch action {
        case .modelList: Self.modelButtonWidth
        case .effortList: Self.effortButtonWidth
        default: nil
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

    @ViewBuilder private func presentChoiceList() -> some View {
        if let layout = model.listLayout {
            choiceList(layout).frame(height: Self.regionHeight, alignment: .top)
        }
    }

    /// Ticked rows in up to three columns, with a status line when needed.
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
                    Spacer(minLength: 0)
                    ForEach(status.actions, id: \.self) { action in
                        control(listActionTitle(action), action)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: Self.lineHeight)
            }
        }
    }

    private func listActionTitle(_ action: NewTaskAction) -> String {
        switch action {
        case .profilePage(let delta): delta < 0 ? "Previous" : "Next"
        default: "Try Again"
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
        .help(row.name)
    }

    private var folderRow: some View {
        let target = IslandTarget.newTask(.folderList)
        let open = model.openList == .folder
        return HStack(spacing: 8) {
            Label("Folder", systemImage: "folder")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .fixedSize()
            Spacer(minLength: 4)
            Text(model.folder.map(abbreviate) ?? "Choose a folder")
                .font(Theme.mono(11))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: open ? "chevron.up" : "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.folderHeight)
        .background(open || ui.hovered == target ? Theme.fillStrong : Theme.fillRaised,
                    in: RoundedRectangle(cornerRadius: 6))
        .islandTarget(target)
        .accessibilityLabel(model.folder.map { "Folder, \($0)" } ?? "Choose a folder")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .help(model.folder ?? "Choose a folder")
    }

    private var folderList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.recent.enumerated()), id: \.offset) { index, path in
                let target = IslandTarget.newTask(.recentFolder(index))
                folderListRow(abbreviate(path), symbol: model.folder == path ? "checkmark" : "folder", target: target)
                    .accessibilityLabel(path)
                    .accessibilityAddTraits(model.folder == path ? .isSelected : [])
                    .help(path)
            }
            folderListRow("Browse…", symbol: "folder.badge.plus", target: .newTask(.chooseFolder))
        }
    }

    private func folderListRow(_ title: String, symbol: String, target: IslandTarget) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 14).accessibilityHidden(true)
            Text(title).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.text1)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.lineHeight)
        .background(HoverFill(hot: ui.hovered == target, radius: 5))
        .islandTarget(target)
    }

    private var promptField: some View {
        VStack(alignment: .leading, spacing: Self.promptLabelGap) {
            Text("Prompt")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.text2)
                .frame(height: Self.promptLabelHeight)
                .accessibilityHidden(true)
            ZStack(alignment: .topLeading) {
                if !snapshot {
                    TaskPromptEditor(text: $model.prompt, focusRequest: model.promptFocusRequest,
                                     onFocus: { model.focus($0, in: .prompt) })
                        .nativeRegion(.text)
                }
                if snapshot || model.prompt.isEmpty {
                    Text(model.prompt.isEmpty ? "What should it do?" : model.prompt)
                        .font(.system(size: 12))
                        .foregroundStyle(model.prompt.isEmpty ? Theme.text3 : Theme.text1)
                        .lineLimit(3)
                        .padding(.horizontal, 10)
                        .padding(.top, 7)
                        .allowsHitTesting(false)
                        .accessibilityHidden(!snapshot)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .frame(height: Self.promptHeight)
            .background(Theme.fillRaised, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                let focused = model.focusedField == .prompt || ui.hovered == .newTask(.editPrompt)
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(focused ? AnyShapeStyle(Theme.text2) : AnyShapeStyle(Theme.hairline))
                    .allowsHitTesting(false)
            }
        }
    }

    private var destinationRow: some View {
        HStack(spacing: 8) {
            destinationPopup("Open in", model.destination.app.name, list: .terminal)
            destinationPopup("Terminal style", model.terminalStyleTitle, list: .style)
            destinationPopup("Launch as", model.terminalLocationTitle, list: .location)
        }
        .padding(.horizontal, 6)
        .frame(height: Self.destinationHeight)
        .background(Theme.fillHover, in: RoundedRectangle(cornerRadius: 8))
    }

    private func destinationPopup(_ name: String, _ value: String, list: NewTaskList) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2)
                .accessibilityHidden(true)
            popup(value, .destinationList(list), name: name, open: model.openList == list)
        }
        .frame(maxWidth: .infinity)
    }

    private var launchRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.destinationSummary)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.destinationSummary)
                if let message = model.message {
                    Text(message).font(.system(size: 11)).foregroundStyle(Theme.text1)
                        .lineLimit(2).accessibilityAddTraits(.updatesFrequently)
                }
            }
            Spacer(minLength: 0)
            control(model.launching ? "Opening \(model.destination.app.name)…" : "Launch task",
                    .launch, enabled: !model.launching)
                .accessibilityLabel("Launch task with \(model.harness.name)")
                .fixedSize()
        }
        .frame(height: Self.launchHeight)
    }

    private func control(_ title: String, _ action: NewTaskAction, enabled: Bool = true) -> some View {
        let target = IslandTarget.newTask(action)
        let primary = action == .launch && enabled
        let hot = ui.hovered == target && enabled
        let label = Text(title).font(.system(size: 11, weight: .semibold))
            .foregroundStyle(enabled ? Theme.text1 : Theme.text3)
            .padding(.horizontal, 10)
            .frame(height: action == .launch ? Self.launchButtonHeight : Self.lineHeight)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(primary ? AnyShapeStyle(Theme.fillControl) : AnyShapeStyle(hot ? Theme.fillStrong : Theme.fillRaised))
                    .overlay(HoverFill(hot: primary && hot, radius: 6))
            }
        return Group {
            if enabled { label.islandTarget(target) } else { label }
        }
    }

    private func abbreviate(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}

private struct TaskPromptEditor: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let onFocus: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 0, height: NewTaskView.promptHeight))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.scrollerKnobStyle = .light
        let field = TaskPromptTextView(promptFrame: scroll.contentView.bounds)
        field.delegate = context.coordinator
        field.onFocus = { [weak coordinator = context.coordinator] in coordinator?.parent.onFocus($0) }
        field.string = text
        scroll.documentView = field
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let field = scroll.documentView as? TaskPromptTextView else { return }
        let previousRequest = context.coordinator.parent.focusRequest
        context.coordinator.parent = self
        if field.string != text { field.string = text }
        field.textColor = SearchTextField.textColor(Theme.text1)
        if previousRequest != focusRequest {
            DispatchQueue.main.async { [weak field, weak coordinator = context.coordinator] in
                guard let field, let window = field.window, window.isKeyWindow,
                      coordinator?.parent.focusRequest == focusRequest else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TaskPromptEditor
        init(_ parent: TaskPromptEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextView, field.string != parent.text else { return }
            parent.text = field.string
        }
    }
}

final class TaskPromptTextView: NSTextView {
    var onFocus: (Bool) -> Void = { _ in }

    // The text view holds the layout manager through its container. Keep its storage alive here.
    private let promptStorage: NSTextStorage
    private let sendEditAction: @MainActor (Selector, TaskPromptTextView) -> Bool

    init(promptFrame: NSRect,
         sendEditAction: @escaping @MainActor (Selector, TaskPromptTextView) -> Bool = { selector, field in
             NSApp.sendAction(selector, to: nil, from: field)
         }) {
        self.sendEditAction = sendEditAction
        let limit = CGFloat.greatestFiniteMagnitude
        let container = NSTextContainer(containerSize: NSSize(width: promptFrame.width,
                                                              height: limit))
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        promptStorage = storage
        super.init(frame: promptFrame, textContainer: container)
        drawsBackground = false
        focusRingType = .none
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        font = .systemFont(ofSize: 12)
        textColor = SearchTextField.textColor(Theme.text1)
        insertionPointColor = .white
        textContainerInset = NSSize(width: 10, height: 7)
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        minSize = NSSize(width: 0, height: promptFrame.height)
        maxSize = NSSize(width: limit, height: limit)
        isHorizontallyResizable = false
        isVerticallyResizable = true
        autoresizingMask = [.width]
        setAccessibilityLabel("Task prompt")
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              let shortcut = EditShortcut.match(
                  characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags)
        else { return super.performKeyEquivalent(with: event) }
        return sendEditAction(shortcut.selector, self)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocus(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        onFocus(false)
        return true
    }
}
