import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var runtime: RelayRuntime?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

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
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("TermBridge Herdr", id: "main") {
            MenuBarView(runtime: runtime)
                .frame(minWidth: 360, idealWidth: 380, maxWidth: 440)
                .onAppear {
                    appDelegate.runtime = runtime
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            VStack(spacing: 0) {
                MenuBarView(runtime: runtime)
                Divider()
                HStack {
                    Button("打开主窗口") {
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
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
