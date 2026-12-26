import AppKit
import GitManagerCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the last window keeps the app in the menu bar; quitting ends everything.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Set before the app has finished launching.
    var model: AppModel?

    // Here and not in the window, which may be closed, or not open at launch.
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(checkLocalRepositories), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(sheetWillOpen), name: NSWindow.willBeginSheetNotification, object: nil)
        Task { await model?.start() }
    }

    func applicationDidBecomeActive(_ notification: Notification) { checkLocalRepositories() }

    @objc private func checkLocalRepositories() { Task { await model?.refreshLocal() } }

    // By default macOS refuses to quit, log out or shut down while a sheet is open. Nothing is lost here but
    // unsaved text, and a running merge still shows its notice.
    @objc private func sheetWillOpen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        // The sheet is attached right after this notification.
        Task { for sheet in window.sheets { sheet.preventsApplicationTerminationWhenModal = false } }
    }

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
        // Before this, macOS gives VoiceOver nothing to read or press.
        NSApplication.shared.finishLaunching()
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

    /// Only the main window shows the model's message, so it opens when there is one.
    static func showMessage(of model: AppModel, using openWindow: OpenWindowAction) {
        if model.message != nil { openMain(using: openWindow) }
    }
}
