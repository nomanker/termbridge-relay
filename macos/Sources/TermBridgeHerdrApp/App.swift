import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var runtime: RelayRuntime?

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            runtime?.shutdown()
        }
    }
}

@main
struct TermBridgeHerdrApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var runtime = RelayRuntime()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(runtime: runtime)
                .onAppear {
                    appDelegate.runtime = runtime
                }
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder
    private var menuBarLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
            if case .connected = runtime.connectionState, !runtime.onlineHosts.isEmpty {
                Text("\(runtime.onlineHosts.count)")
            }
        }
    }

    private var iconName: String {
        switch runtime.connectionState {
        case .connected:
            return runtime.hostSharingActive ? "terminal.fill" : "terminal"
        case .connecting:
            return "network"
        case .unconfigured, .disconnected:
            return "bolt.horizontal.circle"
        }
    }
}
