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

    #if DEBUG
    private static var lifecycleTestStarted = false

    // Opt-in native lifecycle check for development; no Accessibility permissions
    // or Apple Events needed. It exercises the same action as the menu item.
    static func startLifecycleTest(using openWindow: OpenWindowAction) {
        guard ProcessInfo.processInfo.environment["GIT_MANAGER_WINDOW_LIFECYCLE_TEST"] == "1",
              !lifecycleTestStarted else { return }
        lifecycleTestStarted = true
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .normal }) else {
                fail("Main window did not open")
            }
            window.performClose(nil)
            try? await Task.sleep(for: .milliseconds(500))
            guard !window.isVisible else { fail("Main window did not close") }
            guard NSApp.windows.contains(where: { $0.level == .statusBar }) else {
                fail("Menu bar window disappeared after closing the main window")
            }
            openMain(using: openWindow)
            try? await Task.sleep(for: .milliseconds(500))
            guard NSApp.windows.contains(where: { $0.isVisible && $0.level == .normal }) else {
                fail("Open Window did not reopen the main window")
            }
            print("WINDOW LIFECYCLE PASSED: closing kept the menu bar; Open Window reopened the main window")
            exit(0)
        }
    }

    private static var quitTestStarted = false

    // Opt-in check that the main menu's Command-Q item ends the process rather
    // than leaving it running in the background.
    static func startQuitTest() {
        guard ProcessInfo.processInfo.environment["GIT_MANAGER_QUIT_TEST"] == "1",
              !quitTestStarted else { return }
        quitTestStarted = true
        Task {
            let delay = Double(ProcessInfo.processInfo.environment["GIT_MANAGER_QUIT_TEST_DELAY"] ?? "") ?? 0.8
            try? await Task.sleep(for: .seconds(delay))
            guard let quitItem = findQuitItem(in: NSApp.mainMenu) else {
                fail("Main menu has no Command-Q item", test: "QUIT TEST")
            }
            print("QUIT TEST: invoking \"\(quitItem.title)\"")
            NSApp.sendAction(quitItem.action!, to: quitItem.target, from: quitItem)
            try? await Task.sleep(for: .seconds(3))
            fail("Process still running 3 seconds after Command-Q", test: "QUIT TEST")
        }
    }

    private static func findQuitItem(in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.keyEquivalent == "q", item.keyEquivalentModifierMask == .command, item.action != nil {
                return item
            }
            if let found = findQuitItem(in: item.submenu) { return found }
        }
        return nil
    }

    private static func fail(_ reason: String, test: String = "WINDOW LIFECYCLE") -> Never {
        print("\(test) FAILED: \(reason)")
        exit(1)
    }
    #endif
}
