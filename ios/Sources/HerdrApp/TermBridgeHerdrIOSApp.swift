import SwiftUI

@main
struct TermBridgeHerdrIOSApp: App {
    @StateObject private var controller = AppController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                if controller.screen == .pairing {
                    PairingView(controller: controller)
                } else {
                    // Keep WorkspacesView mounted behind PaneView so scroll position is preserved
                    WorkspacesView(controller: controller)
                        .opacity(controller.screen == .workspaces ? 1 : 0)
                        .allowsHitTesting(controller.screen == .workspaces)

                    if controller.screen == .pane, let viewer = controller.paneViewer {
                        PaneView(controller: controller)
                            .id("\(controller.activeProfileId)::\(viewer.host.hostId)::\(viewer.pane.paneId)")
                            .transition(.opacity)
                    }

                    RadialQuickSwitcherOverlay(controller: controller)
                }
            }
            .preferredColorScheme(.dark)
            .fullScreenCover(item: $controller.desktopLaunch) { req in
                RemoteDesktopContainerView(request: req) {
                    controller.desktopLaunch = nil
                }
            }
            .fullScreenCover(item: $controller.devBrowserLaunch) { req in
                DevBrowserView(request: req) {
                    controller.devBrowserLaunch = nil
                }
            }
            .onOpenURL { url in
                if url.scheme?.lowercased() == "termbridge",
                   url.host?.lowercased() == "pair",
                   let parsed = try? PairingConfig.parsePairingUri(url.absoluteString) {
                    controller.importPairingConfig(parsed)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .active:
                    controller.onScenePhaseChanged(true)
                case .background:
                    controller.onScenePhaseChanged(false)
                default:
                    break
                }
            }
        }
    }
}
