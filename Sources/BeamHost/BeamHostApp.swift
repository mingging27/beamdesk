import SwiftUI
import AppKit

final class BeamHostAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static weak var activeViewModel: HostViewModel?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure full GUI app presence in Dock + foreground window even when launched via SwiftPM or Finder
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running cleanly in the menu bar when main window is closed
        return false
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        guard let viewModel = BeamHostAppDelegate.activeViewModel else { return .terminateNow }
        isTerminating = true
        Task { @MainActor in
            await viewModel.shutdownForTermination(maxWaitSeconds: 2.0)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
enum BeamHostEntry {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--self-check") {
            var duration: Double = 60.0
            if let idx = args.firstIndex(of: "--duration"), idx + 1 < args.count,
               let parsed = Double(args[idx + 1]), parsed > 0 {
                duration = parsed
            }
            let code = LocalUDPSelfCheck.run(durationSeconds: duration)
            Foundation.exit(code)
        }
        BeamHostApp.main()
    }
}

struct BeamHostApp: App {
    @NSApplicationDelegateAdaptor(BeamHostAppDelegate.self) var appDelegate
    @StateObject private var viewModel: HostViewModel
    @Environment(\.openWindow) private var openWindow

    init() {
        let vm = HostViewModel()
        _viewModel = StateObject(wrappedValue: vm)
        BeamHostAppDelegate.activeViewModel = vm
    }

    var body: some Scene {
        Window("BeamDesk Host", id: "main") {
            MainHostView(viewModel: viewModel)
        }
        .defaultSize(width: 960, height: 640)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarStatusView(viewModel: viewModel) {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        } label: {
            if viewModel.connectedClientName != nil {
                HStack(spacing: 4) {
                    Image(systemName: "bolt.horizontal.circle.fill")
                    Text("접속 중")
                }
            } else {
                Image(systemName: "bolt.horizontal.circle")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
