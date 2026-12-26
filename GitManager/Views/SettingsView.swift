import GitManagerCore
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @ObservedObject var updater: Updater
    @State private var transferringSetup = false
    @Environment(\.openWindow) private var openWindow
    /// The usual choices, plus the current value if it came from an earlier version or an import.
    private var intervals: [Int] { Set([1, 5, 10, 15, 30, 60, 240, 1440, model.settings.validatedInterval]).sorted() }

    private func title(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide))
    }

    var body: some View {
        Form {
            Toggle("Fetch automatically", isOn: Binding(get: { model.settings.fetchesAutomatically }, set: { model.setFetchesAutomatically($0); AppWindows.showMessage(of: model, using: openWindow) }))
            Picker("Check every", selection: Binding(get: { model.settings.validatedInterval }, set: { model.setInterval($0); AppWindows.showMessage(of: model, using: openWindow) })) {
                ForEach(intervals, id: \.self) { Text(title($0)).tag($0) }
            }
            .fixedSize()
            Text(model.settings.fetchesAutomatically
                 ? "Folders and file changes are checked at the same time. After repeated failures, a repository is fetched less often. After a failed sign-in, a repository is fetched again only when you refresh it."
                 : "Only folders and file changes are checked. New commits on the server appear when you refresh.")
                .font(.caption).foregroundStyle(Color.quiet).fixedSize(horizontal: false, vertical: true)
            Button("Export / Import Setup…") { transferringSetup = true }
            Divider().padding(.vertical, 6)
            if updater.isAvailable {
                Toggle("Check for updates once a day", isOn: $updater.checksAutomatically)
                CheckForUpdatesButton(updater: updater)
                Text("Version \(Updater.version). Updates install only when you choose to.")
                    .font(.caption).foregroundStyle(Color.quiet)
            } else {
                Text("Version \(Updater.version), built from source. It does not look for updates.")
                    .font(.caption).foregroundStyle(Color.quiet)
            }
        }
        .sheet(isPresented: $transferringSetup) { ConfigurationTransferView(model: model) }
        .padding(24).frame(width: 430).navigationTitle("Settings")
    }
}
