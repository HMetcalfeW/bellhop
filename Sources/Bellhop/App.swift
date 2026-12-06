import AppKit
import BellhopSupport

@main
enum BellhopMain {
    static let delegate = AppDelegate()

    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot") {
            _ = NSApplication.shared
            Snapshot.run(dir: i + 1 < args.count ? args[i + 1] : "snapshots")
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // no Dock icon, no menu bar
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = SessionStore()
    let history = HistoryStore()
    private let usage = TaskUsage()
    private var server: EventServer?
    private var island: IslandController?
    private var hotKey: HotKey?
    private var phoneAlerts: PhoneAlerts?
    private var phoneAlertsWindow: PhoneAlertsWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            NSApp.terminate(nil)
            return
        }
        UserDefaults.standard.register(defaults: ["hoverOpen": true])

        Paths.ensure()
        let launchDirectory = TaskLauncher.directory
        DispatchQueue.global(qos: .utility).async { TaskLaunch.removeExpired(in: launchDirectory) }
        store.titleLookup = TitleLookup.resolve
        store.detailsLookup = TitleLookup.details
        store.loadSpool()

        let server = EventServer(path: Paths.socket) { [weak self] envelope in
            self?.usage.receive(envelope)
            self?.store.ingest(envelope)
        }
        do {
            try server.start()
        } catch {
            NSLog("Bellhop: could not listen on \(Paths.socket): \(error)")
        }
        self.server = server

        history.start()
        let phoneAlerts = PhoneAlerts()
        self.phoneAlerts = phoneAlerts
        store.onRemove = { [weak self] id in
            self?.history.refresh(touched: id)
            self?.island?.sessionRemoved(id)
            self?.phoneAlerts?.sessionRemoved(id)
        }

        let island = IslandController(store: store, history: history, taskUsage: usage)
        island.openPhoneAlerts = { [weak self] in self?.showPhoneAlerts() }
        island.show()
        self.island = island
        let islandTransition = store.onTransition
        store.onTransition = { [weak phoneAlerts] session, old in
            islandTransition?(session, old)
            phoneAlerts?.transition(session, from: old)
        }

        let hotKey = HotKey { [weak island] in island?.hotKeyPressed() }
        hotKey.register()
        self.hotKey = hotKey

        store.startHousekeeping()
    }

    @MainActor
    private func showPhoneAlerts() {
        guard let phoneAlerts else { return }
        if phoneAlertsWindow == nil { phoneAlertsWindow = PhoneAlertsWindow(alerts: phoneAlerts) }
        phoneAlertsWindow?.open()
    }
}
