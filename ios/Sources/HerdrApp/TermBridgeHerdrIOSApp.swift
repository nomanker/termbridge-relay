import SwiftUI

@main
struct TermBridgeHerdrIOSApp: App {
    @StateObject private var controller = AppController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                switch controller.screen {
                case .pairing:
                    PairingView(controller: controller)
                case .workspaces:
                    WorkspacesView(controller: controller)
                case .pane:
                    if controller.paneViewer != nil {
                        PaneView(controller: controller)
                    } else {
                        WorkspacesView(controller: controller)
                    }
                }
            }
            .preferredColorScheme(.dark)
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
