import AppKit
import BellhopSupport

enum TaskLauncher {
    static var directory: URL { Paths.support.appendingPathComponent("launch", isDirectory: true) }

    static func command(hook: URL, id: UUID) -> String {
        "\(Jumper.shellQuote(hook.path)) launch \(id.uuidString)"
    }

    static func start(_ spec: TaskLaunch, completion: @escaping (String?) -> Void) {
        let hook = Paths.hookBinary
        guard FileManager.default.isExecutableFile(atPath: hook.path) else {
            completion("The Bellhop launcher is missing. Reinstall Bellhop and try again.")
            return
        }
        let directory = self.directory
        let id: UUID
        do {
            id = try spec.publish(in: directory)
        } catch {
            completion("Could not prepare the launch. Check the selected folder and try again.")
            return
        }
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: Jumper.terminalBundle).isEmpty
        let script = Jumper.resumeScript(Jumper.resumePlan(terminalRunning: running), command: command(hook: hook, id: id))
        Run.detached(Jumper.osascript, ["-e", script]) { status, output in
            if status != 0 {
                TaskLaunch.discard(id, in: directory)
                completion(output.contains("-1743") ? "Allow Bellhop to control Terminal in Automation settings."
                           : "Could not open Terminal. Check that Terminal is available and try again.")
            } else {
                completion(nil)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + TaskLaunch.lifetime + 1) {
            TaskLaunch.discard(id, in: directory)
        }
    }
}
