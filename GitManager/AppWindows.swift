import AppKit
import GitManagerCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the last window keeps the app in the menu bar; quitting ends everything.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        // Background SSH masters and in-flight commands would otherwise outlive the
        // app, and macOS then shows it as running in the background.
        AppShutdown.stopChildProcesses()
    }
}

@MainActor
enum AppWindows {
    static func openMain(using openWindow: OpenWindowAction) {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
