import AppKit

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
    private var server: EventServer?
    private var island: IslandController?
    private var hotKey: HotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            NSApp.terminate(nil)
            return
        }
        UserDefaults.standard.register(defaults: ["sound": true, "hoverOpen": true])

        Paths.ensure()
        store.titleLookup = TitleLookup.resolve
        store.detailsLookup = TitleLookup.details
        store.loadSpool()

        let server = EventServer(path: Paths.socket) { [weak self] in self?.store.ingest($0) }
        do {
            try server.start()
        } catch {
            NSLog("Bellhop: could not listen on \(Paths.socket): \(error)")
        }
        self.server = server

        history.start()
        store.onRemove = { [weak self] id in
            self?.history.refresh(touched: id)
            self?.island?.reconcilePeek(after: id)
        }

        let island = IslandController(store: store, history: history)
        island.show()
        self.island = island

        let hotKey = HotKey { [weak island] in island?.hotKeyPressed() }
        hotKey.register()
        self.hotKey = hotKey

        store.startHousekeeping()
    }
}
