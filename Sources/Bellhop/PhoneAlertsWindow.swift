import AppKit
import SwiftUI

@MainActor
final class PhoneAlertsWindow: NSWindowController, NSWindowDelegate {
    private let alerts: PhoneAlerts

    init(alerts: PhoneAlerts) {
        self.alerts = alerts
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 430, height: 260),
                            styleMask: [.titled, .closable],
                            backing: .buffered, defer: false)
        panel.title = "Phone Alerts"
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        installContent(in: panel)
    }

    required init?(coder: NSCoder) { nil }

    func open() {
        guard let window else { return }
        if !(window.contentView is NSHostingView<PhoneAlertsView>) { installContent(in: window) }
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        alerts.cancelSetup()
        window?.contentView = nil
    }

    private func installContent(in window: NSWindow) {
        let content = NSHostingView(rootView: PhoneAlertsView(alerts: alerts))
        content.sizingOptions = [.minSize, .intrinsicContentSize]
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
    }
}

@MainActor
private struct PhoneAlertsView: View {
    let alerts: PhoneAlerts
    @State private var server = RelayConfig.defaultServer
    @State private var token = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch alerts.state {
            case .unpaired:
                if let subscription = alerts.subscription {
                    setup(subscription)
                } else {
                    serverForm
                }
            case .enabled, .disabled:
                if let subscription = alerts.subscription { paired(subscription) }
            case .unavailable:
                HStack {
                    Button("Retry Keychain", action: alerts.restore)
                    Button("Remove Pairing", role: .destructive, action: alerts.unpair)
                }
            }
            if let issue = alerts.issue {
                Text(issue.rawValue)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 390, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
    }

    private var serverForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Get a generic alert in ntfy when a session needs you and your Mac is locked, asleep, or idle.")
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("ntfy server", text: $server)
                SecureField("Access token (optional)", text: $token)
            }
            Button("Create Subscription Topic") {
                alerts.prepare(server: server, token: token)
                if alerts.subscription != nil { token = "" }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func setup(_ subscription: PhoneAlerts.Subscription) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Install ntfy on your phone and add a subscription with this server and topic. Keep the topic private.")
                .fixedSize(horizontal: false, vertical: true)
            subscriptionFields(subscription)
            HStack {
                Button("Back", action: alerts.cancelSetup)
                Button("Enable Phone Alerts", action: alerts.enable)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func paired(_ subscription: PhoneAlerts.Subscription) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(alerts.state == .enabled
                 ? "Phone alerts are on. Bellhop only sends them while you’re away from your Mac."
                 : "Phone alerts are off.")
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Subscription Details") { subscriptionFields(subscription) }
            HStack {
                if alerts.state == .enabled {
                    Button("Disable Alerts") { alerts.setPaused(true) }
                } else if alerts.issue == .disableFailed {
                    Button("Retry Disabling") { alerts.setPaused(true) }
                } else {
                    Button("Enable Alerts") { alerts.setPaused(false) }
                }
                Button("Remove Pairing", role: .destructive, action: alerts.unpair)
            }
        }
    }

    @ViewBuilder
    private func subscriptionFields(_ subscription: PhoneAlerts.Subscription) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                Text("Server")
                Text(subscription.server)
                    .textSelection(.enabled)
            }
            GridRow {
                Text("Topic")
                Text(subscription.topic)
                    .monospaced()
                    .textSelection(.enabled)
            }
        }
        Button("Copy Topic") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(subscription.topic, forType: .string)
        }
    }
}
