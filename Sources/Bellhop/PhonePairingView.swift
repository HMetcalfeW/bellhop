import SwiftUI

struct PhonePairingPage: View {
    let model: SettingsModel
    let ui: IslandUI
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        MenuPage {
            if model.route == .phoneInstall {
                install
            } else if model.route == .phonePairing, model.phone.upgradeNeedsPairingReload {
                returnToPhone(
                    title: "Check the saved pairing",
                    detail: "Bellhop couldn’t verify the upgrade in Keychain. Open Phone settings and choose Reload to check the saved pairing.")
            } else if model.route == .phonePairing {
                switch model.phone.setupState {
                case .preparing:
                    waiting("Preparing pairing…")
                case .scan(let url):
                    scan(url)
                case .compare(let code):
                    comparison(code)
                case .manual(let setup):
                    subscription(setup, settingUp: true)
                case .failed(let reason):
                    retry(pairingError(reason))
                case .idle:
                    if let status = model.phone.upgradeStatus {
                        upgradeProgress(status)
                    } else if model.phone.finishedCompanionPairing {
                        pairedCompanion
                    } else {
                        retry("Pairing is ready to start.")
                    }
                }
                if let notice = model.phone.notice { PhoneStatusLine(status: notice) }
            } else if model.route == .phoneSubscription {
                if let setup = model.phone.subscription {
                    subscription(setup, settingUp: false)
                    if let notice = model.phone.notice { PhoneStatusLine(status: notice) }
                } else {
                    returnToPhone(title: "Subscription details are unavailable",
                                  detail: "Open Phone settings to check your current pairing.")
                }
            }
        }
    }

    private func returnToPhone(title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                .modifier(MovesVoiceOverHere())
            Text(detail)
                .font(.system(size: 12)).foregroundStyle(Theme.text2)
            PhoneButton("Continue to Phone", action: .continueCompanion, ui: ui, primary: true)
        }
        .padding(.top, 12)
    }

    private var install: some View {
        VStack(spacing: 12) {
            if model.phone.state == .unpaired || model.phone.upgradingCompanion {
                HStack(alignment: .center, spacing: 18) {
                    if let image = PhoneQRCode.companionInstallImage() {
                        PhoneQRCode(image: image, privateCode: false)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan with your iPhone camera")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                        Text("In Safari, tap Share, then Add to Home Screen. Turn on Open as Web App if shown.")
                        Text("Open Bellhop from your Home Screen. iOS 16.4 or later is required for alerts.")
                        if model.phone.upgradingCompanion {
                            Text("Trying again? Choose Forget this Mac in the iPhone app before scanning a new pairing code.")
                        }
                        if let notice = model.phone.notice {
                            PhoneStatusLine(status: notice)
                        } else {
                            Text("Copy your own HTTPS ntfy server URL. It must allow browser access without credentials.")
                        }
                    }
                    .font(.system(size: 12)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    PhoneButton("Paste relay URL", action: .startCompanionPairing, ui: ui,
                                enabled: canStartPairing, primary: true)
                    if model.phone.upgradingCompanion {
                        PhoneButton("Cancel", action: .cancelPairing, ui: ui)
                    } else {
                        PhoneButton("Use ntfy", action: .setup, ui: ui)
                    }
                }
            } else {
                PhoneButton("Continue to Phone settings", action: .continueCompanion, ui: ui, primary: true)
            }
        }
        .padding(.top, 4)
    }

    private var canStartPairing: Bool {
        !model.phone.upgradingCompanion || model.phone.canStartCompanionUpgradePairing
    }

    private func upgradeProgress(_ status: CompanionStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            PhoneCompanionProgress(status: status, ui: ui, canPractice: model.phone.canPracticeUpgradeCompanion,
                                   upgrading: true)
            SettingsGroupFooter(text: model.phone.preferences?.paused == true
                                ? "Phone alerts are paused. Resume them in Phone settings to finish setup."
                                : "ntfy alerts continue until this Mac verifies your practice Allow. Approvals are optional.")
            PhoneButton("Cancel setup", action: .cancelPairing, ui: ui)
                .frame(maxWidth: .infinity)
        }
    }

    private var pairedCompanion: some View {
        let upgraded = model.phone.upgradingCompanion && model.phone.companionStatus == .ready
        return VStack(spacing: 12) {
            Text(model.phone.pairingNeedsVerification ? "Check the saved pairing" : upgraded ? "iPhone ready" : "iPhone paired")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                .modifier(MovesVoiceOverHere())
            Text(model.phone.pairingNeedsVerification
                 ? "Reload Phone settings to verify the pairing."
                 : upgraded
                 ? "This Mac verified the practice reply. Future alerts go to Bellhop on iPhone."
                 : "Open Bellhop on your iPhone to enable private alerts and try a practice request.")
                .font(.system(size: 12)).foregroundStyle(Theme.text2)
            PhoneButton("Continue", action: .continueCompanion, ui: ui, primary: true)
        }
        .padding(.top, 12)
    }

    private func waiting(_ title: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1)
            alternatives
        }
        .padding(.top, 28)
    }

    private func scan(_ url: URL) -> some View {
        VStack(spacing: 8) {
            if let image = PhoneQRCode.image(for: url, snapshot: snapshot) {
                Text(model.phone.pairingCompanion ? "On iPhone, tap Scan pairing code" : "Scan with your phone’s camera")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                Text(model.phone.pairingCompanion
                     ? "Scan this code in the Home Screen app. Use its camera help if access is blocked."
                     : "Opens the Bellhop pairing page.")
                    .font(.system(size: 11)).foregroundStyle(Theme.text2)
                PhoneQRCode(image: image)
            } else {
                PhoneStatusLine(status: SettingsStatus(
                    text: model.phone.pairingCompanion
                        ? "Couldn’t display the pairing QR code. Cancel and start a new pairing."
                        : "Couldn’t display the pairing QR code. Set up by hand to subscribe.",
                    isError: true))
            }
            alternatives
        }
        .padding(.top, 4)
    }

    private var alternatives: some View {
        HStack(spacing: 8) {
            if !model.phone.pairingCompanion {
                PhoneButton("Set up by hand", action: .manual, ui: ui)
            }
            PhoneButton("Cancel", action: .cancelPairing, ui: ui)
        }
    }

    private func comparison(_ code: String) -> some View {
        VStack(spacing: 12) {
            Text("Does your phone show this code?")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                .modifier(MovesVoiceOverHere())
            Text(Self.groupedCode(code))
                .font(Theme.mono(38, .semibold)).foregroundStyle(Theme.text1)
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Theme.fillRaised, in: RoundedRectangle(cornerRadius: SettingsGrid.radius))
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
                .privacySensitive()
            Text(model.phone.awaitingCompanion
                 ? "Waiting for confirmation on your iPhone."
                 : model.phone.pairingCompanion
                 ? "Confirm on both devices if every digit matches. Cancel if they differ."
                 : "Confirm only if every digit matches.")
                .font(.system(size: 11)).foregroundStyle(Theme.text2)
            HStack(spacing: 8) {
                if model.phone.awaitingCompanion {
                    if snapshot {
                        Image(systemName: "clock")
                            .font(.system(size: 12)).foregroundStyle(Theme.text2).accessibilityHidden(true)
                    } else {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    }
                } else {
                    PhoneButton(model.phone.pairingCompanion ? "Codes match" : "Confirm",
                                action: .confirmPairing, ui: ui, enabled: canStartPairing, primary: true)
                }
                alternatives
            }
        }
        .padding(.top, 8)
    }

    static func groupedCode(_ code: String) -> String {
        "\(code.prefix(3)) \(code.dropFirst(3))"
    }

    private func subscription(_ setup: PhonePairing.ManualSetup, settingUp: Bool) -> some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                subscriptionFields(setup, settingUp: settingUp)
                if let url = Self.subscriptionLink(server: setup.server, topic: setup.topic),
                   let image = PhoneQRCode.image(for: url, snapshot: snapshot) {
                    VStack(spacing: 6) {
                        PhoneQRCode(image: image)
                        Text("ntfy subscription · Android")
                            .font(.system(size: 11)).foregroundStyle(Theme.text2)
                    }
                }
            }
            if settingUp {
                HStack(spacing: 8) {
                    PhoneButton("Enable alerts", action: .confirmPairing, ui: ui, primary: true)
                    PhoneButton("Cancel", action: .cancelPairing, ui: ui)
                }
            }
        }
    }

    private func subscriptionFields(_ setup: PhonePairing.ManualSetup, settingUp: Bool) -> some View {
        VStack(spacing: 8) {
            SettingsGroupFooter(text: settingUp
                                ? "Install ntfy on your phone. In the app, tap + to add this server and topic."
                                : "On your phone, open ntfy and tap + to add this server and topic.")
            VStack(spacing: 0) {
                SettingsRow(height: 36, place: .first) {
                    manualValue(label: "Server", value: setup.server)
                    Spacer(minLength: 0)
                }
                SettingsRow(height: 40, place: .middle) {
                    manualValue(label: "Topic", value: setup.topic).privacySensitive()
                    Spacer(minLength: 0)
                }
                SettingsRow(height: 36, place: .last) {
                    PhoneButton(model.phone.copiedTopic ? "Copied" : "Copy topic", action: .copyTopic, ui: ui)
                    Spacer(minLength: 0)
                }
            }
            SettingsGroupFooter(text: "Keep this topic private.")
        }
    }

    static func subscriptionLink(server: String, topic: String) -> URL? {
        guard var components = URLComponents(string: server),
              NtfyServer.isPlain(components), components.path == "" || components.path == "/" else { return nil }
        components.scheme = "ntfy"
        components.path = "/" + topic
        return components.url
    }

    private func manualValue(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 13)).foregroundStyle(Theme.text1)
                .frame(width: 46, alignment: .leading)
            Text(value).font(Theme.mono(11)).foregroundStyle(Theme.text2)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    private func retry(_ message: String) -> some View {
        VStack(spacing: 12) {
            PhoneStatusLine(status: SettingsStatus(text: message, isError: model.phone.setupState != .idle))
                .modifier(MovesVoiceOverHere())
            HStack(spacing: 8) {
                PhoneButton("Start again", action: .restart, ui: ui, enabled: canStartPairing, primary: true)
                alternatives
            }
        }
        .padding(.top, 12)
    }

    private func pairingError(_ reason: PhonePairing.Failure) -> String {
        guard model.phone.pairingCompanion else { return reason.localizedDescription }
        switch reason {
        case .unavailable: return "Pairing was interrupted. Start again for a new code."
        case .companionSaveFailed: return "Couldn’t save this pairing. Unlock this Mac and start again."
        default: return reason.localizedDescription
        }
    }
}

private struct PhoneQRCode: View {
    private static let tileSize: CGFloat = 144
    private static let quietZone = 4
    private static var maxModules: Int { Int(tileSize) - 2 * quietZone }
    let image: CGImage
    var privateCode = true

    var body: some View {
        let scale = max(1, Int(Self.tileSize) / (image.width + 2 * Self.quietZone))
        let size = CGFloat(image.width * scale)
        Image(decorative: image, scale: 1)
            .interpolation(.none)
            .resizable()
            .frame(width: size, height: size)
            .frame(width: Self.tileSize, height: Self.tileSize)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
            .privacySensitive(privateCode)
            .accessibilityHidden(true)
    }

    static func image(for url: URL, snapshot: Bool) -> CGImage? {
        if snapshot { return PhoneQRImage.snapshot(for: url, maxModules: maxModules) }
        return PhoneQRImage.make(for: url, maxModules: maxModules)
    }

    static func companionInstallImage() -> CGImage? {
        PhoneQRImage.companionInstall(for: PhonePairing.companionURL, maxModules: maxModules)
    }
}
