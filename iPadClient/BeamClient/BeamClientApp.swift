import SwiftUI

@main
struct BeamClientApp: App {
    @StateObject private var store = ClientSettingsStore()
    /// The only session there is. It owns the decoder, the sockets and Metal, so no view may create one: SwiftUI makes a new
    /// view value whenever a setting changes.
    private let session = ClientSession()

    var body: some Scene {
        WindowGroup {
            HomeView(store: store, session: session)
        }
    }
}
