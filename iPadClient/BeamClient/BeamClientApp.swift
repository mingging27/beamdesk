import SwiftUI

@main
struct BeamClientApp: App {
    @StateObject private var store = ClientSettingsStore()

    var body: some Scene {
        WindowGroup {
            HomeView(store: store)
        }
    }
}
