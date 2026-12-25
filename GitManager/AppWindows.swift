import AppKit
import GitManagerCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the last window keeps the app in the menu bar; quitting ends everything.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var isWaitingForMerge = false

    // Quitting in the middle of a merge would leave a half-written working tree.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppShutdown.mustWaitForMerge() else { return .terminateNow }
        // The event names a reason ("why?") only for logging out, restarting and shutting down.
        let isLoggingOut = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: 0x7768_793F) != nil
        if isLoggingOut {
            let deadline = Date(timeIntervalSinceNow: 10)
            while AppShutdown.isMerging, Date() < deadline { pause() }
            return .terminateNow
        }
        // The notice is already open, and the app quits when it closes.
        guard !isWaitingForMerge else { return .terminateCancel }
        isWaitingForMerge = true
        let alert = NSAlert()
        alert.messageText = "Git Manager is finishing a Sync"
        alert.informativeText = "Git is writing files. Git Manager quits by itself when this is done. If you quit now, a repository can be left with half-written changes."
        let quit = alert.addButton(withTitle: "Quit Anyway")
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        alert.layout()
        sender.activate(ignoringOtherApps: true)
        let session = sender.beginModalSession(for: alert.window)
        while AppShutdown.isMerging, sender.runModalSession(session) == .continue { pause() }
        sender.endModalSession(session)
        alert.window.orderOut(nil)
        return .terminateNow
    }

    private func pause() { RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.05)) }

    func applicationWillTerminate(_ notification: Notification) {
        // Background SSH masters and in-flight commands would otherwise outlive the
        // app, and macOS then shows it as running in the background.
        AppShutdown.stopChildProcesses()
    }
}

@MainActor
enum AppWindows {
    /// Reads the saved list only after making sure that no other copy is using it.
    static func makeModel() -> AppModel {
        guard !InstanceLock.acquire() else { return AppModel() }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Git Manager is already running"
        alert.informativeText = "Look for its icon in the menu bar. A second copy would overwrite the list of the first."
        alert.addButton(withTitle: "Quit This Copy")
        alert.runModal()
        exit(0)
    }

    static func openMain(using openWindow: OpenWindowAction) {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
