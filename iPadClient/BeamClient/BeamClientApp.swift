import SwiftUI
import UIKit

@main
struct BeamClientApp: App {
    @StateObject private var store = ClientSettingsStore()
    /// The only session there is. It owns the decoder, the sockets and Metal, so no view may create one: SwiftUI makes a new
    /// view value whenever a setting changes.
    private let session = ClientSession()

    var body: some Scene {
        WindowGroup {
            HomeView(store: store, session: session)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    if session.state != .idle { AppSwitcherCover.show() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    AppSwitcherCover.remove()
                }
        }
    }
}

/// iPadOS takes a picture of the app when it goes into the background, and the app switcher shows that to whoever has the iPad in
/// their hands. The Mac's screen must not be on it.
@MainActor
private enum AppSwitcherCover {
    private static var covers: [UIView] = []

    static func show() {
        remove()
        covers = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.map { window in
            let cover = UILabel(frame: window.bounds)
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.backgroundColor = .black
            cover.textColor = .lightGray
            cover.textAlignment = .center
            cover.text = "BeamDesk"
            window.addSubview(cover)
            return cover
        }
    }

    static func remove() {
        covers.forEach { $0.removeFromSuperview() }
        covers = []
    }
}
