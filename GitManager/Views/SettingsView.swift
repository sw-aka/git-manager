import GitManagerCore
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @ObservedObject var updater: Updater
    @State private var transferringSetup = false
    var body: some View {
        Form {
            Stepper(value: Binding(get: { model.settings.validatedInterval }, set: model.setInterval), in: 1...1440) {
                Text("Fetch every \(model.settings.validatedInterval) minutes")
            }
            Text("Git Manager fetches in the background and rescans local folders. Refresh All fetches immediately.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Export / Import Setup…") { transferringSetup = true }
            Divider().padding(.vertical, 6)
            if updater.isAvailable {
                Toggle("Check for updates once a day", isOn: $updater.checksAutomatically)
                CheckForUpdatesButton(updater: updater)
                Text("Version \(Updater.version). Updates install only when you choose to.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Version \(Updater.version), built from source. This build does not look for updates.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $transferringSetup) { ConfigurationTransferView(model: model) }
        .padding(24).frame(width: 430).navigationTitle("Settings")
    }
}
