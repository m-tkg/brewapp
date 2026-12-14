import AppKit
import SwiftUI

@main struct BrewerApp: App {
    @State private var model: BrewerModel

    init() {
        let environment = ProcessInfo.processInfo.environment
        let isTestHost = environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
        let preferences: any PreferencesStoring = isTestHost ? MemoryPreferences() : UserDefaultsPreferences(.standard)
        let model = BrewerModel(preferences: preferences)
        _model = State(initialValue: model)
        if !isTestHost { model.start() }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPopover()
                .environment(model)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "mug.fill")
                if !model.packages.isEmpty { Text("\(model.packages.count)") }
            }
        }
        .menuBarExtraStyle(.window)

        Window("Brewer", id: "main") {
            MainWindow()
                .environment(model)
                .frame(minWidth: 680, minHeight: 420)
        }
        .defaultSize(width: 800, height: 520)
        .defaultLaunchBehavior(.suppressed)
    }
}
