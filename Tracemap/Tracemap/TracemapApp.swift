import TracemapCore
import SwiftUI

@main
struct TracemapApp: App {
    @State private var model = AppModel()
    @StateObject private var updater = AppUpdater()

    var body: some Scene {
        // One map per app, so a single window rather than a window group.
        Window(AppInfo.name, id: "main") {
            MainView().environment(model)
        }
        .defaultSize(width: 1180, height: 760)
        .commands { AppCommands(model: model, updater: updater) }

        Settings {
            SettingsView().environment(model).environmentObject(updater)
        }
        .windowResizability(.contentSize)
    }
}

struct AppCommands: Commands {
    let model: AppModel
    @ObservedObject var updater: AppUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
        CommandGroup(after: .toolbar) {
            ForEach(Array(MapMode.allCases.enumerated()), id: \.element) { index, mode in
                Button(mode.title) { model.settings.mode = mode }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Divider()
            Button("Zoom Out") { model.zoomOut() }
                .keyboardShortcut(.upArrow, modifiers: .command)
            Button("Refresh") { model.reload() }
                .keyboardShortcut("r", modifiers: .command)
            Button("Toggle Inspector") { model.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Divider()
        }
    }
}
