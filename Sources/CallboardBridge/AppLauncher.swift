// Starting the App a Bridge belongs to (SPEC §8.3): in the background,
// never brought to the front, and waited for only a bounded time.

import AppKit
import CallboardTransport

public enum AppLauncher {
    /// The App this helper lives inside (`Some.app/Contents/Helpers/helper`
    /// or `…/MacOS/helper`), else the one registered under `bundleIdentifier`.
    public static func app(bundleIdentifier: String) -> URL? {
        let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        let enclosing = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if enclosing.pathExtension == "app" { return enclosing }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    /// Opens the App without activating it and waits until something is
    /// listening at `socketPath`. False if nothing was by the deadline.
    public static func open(bundleIdentifier: String, untilListeningAt socketPath: String,
                            wait: TimeInterval = 15) -> Bool {
        if UnixSocket.probe(socketPath) == .listening { return true }
        guard let app = app(bundleIdentifier: bundleIdentifier) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, _ in opened.signal() }
        let deadline = Date().addingTimeInterval(wait)
        _ = opened.wait(timeout: .now() + wait)
        while Date() < deadline {
            if UnixSocket.probe(socketPath) == .listening { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}
