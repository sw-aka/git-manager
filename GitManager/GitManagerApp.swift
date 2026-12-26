import GitManagerCore
import SwiftUI

@main
struct GitManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel
    @State private var window = MainWindowState()
    @StateObject private var updater = Updater()

    init() {
        // Here and not later: a second copy must stop before it reads or shows anything.
        let model = AppWindows.makeModel()
        _model = State(initialValue: model)
        delegate.model = model
    }

    var body: some Scene {
        // One window: the list, its selection and its sheets belong together.
        Window("Git Manager", id: "main") {
            MainWindow(model: model, window: window)
                .frame(minWidth: 960, minHeight: 580)
        }
        .defaultSize(width: 1150, height: 760)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton(updater: updater) }
            MainMenu(model: model, window: window)
        }
        Settings { SettingsView(model: model, updater: updater) }
        MenuBarExtra {
            MenuBarView(model: model)
        } label: {
            HStack(spacing: 3) {
                Image("MenuBarIcon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                if !model.menuBarTitle.isEmpty {
                    Text(model.menuBarTitle)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Git Manager, \(model.syncRepos.count) to sync")
        }
    }
}
