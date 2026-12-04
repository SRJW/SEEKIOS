import SwiftUI
import UIKit

final class SeekiosAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationManager.shared.supportedOrientations
    }
}

/// Single owner of Seekios's Soulseek-focused service graph, held in `@StateObject` so SwiftUI
/// never recreates services or leaks `TransferMonitor` across `App` struct re-evaluations.
@MainActor
final class AppContainer: ObservableObject {
    let files: LocalFilesStore
    let soulseek: SoulseekModel
    let router = AppRouter()
    let wifi: WiFiTransferServer
    let transferMonitor: TransferMonitor

    init() {
        Diagnostics.shared.start()
        let files = LocalFilesStore()
        let soulseek = SoulseekModel(files: files)

        let wifi = WiFiTransferServer(root: files.documentsRoot)
        wifi.onFilesChanged = { [weak files] in files?.rescan() }

        self.files = files
        self.soulseek = soulseek
        self.wifi = wifi
        self.transferMonitor = TransferMonitor(soulseek: soulseek, files: files)
    }
}

@main
struct Colon3App: App {
    @UIApplicationDelegateAdaptor(SeekiosAppDelegate.self) private var appDelegate
    @StateObject private var app = AppContainer()
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false

    var body: some Scene {
        WindowGroup {
            ContentView(app: app)
                .environmentObject(app.soulseek)
                .environmentObject(app.soulseek.transfers)
                .environmentObject(app.soulseek.searchStore)
                .environmentObject(app.files)
                .environmentObject(app.router)
                .environmentObject(app.wifi)
                .onAppear {
                    app.soulseek.start()
                }
                .onOpenURL { url in
                    if let scheme = url.scheme?.lowercased(), scheme == "colon3" || scheme == "seekios" {
                        app.router.handle(url)
                        return
                    }
                    guard url.isFileURL else { return }
                    let inboxURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("Inbox", isDirectory: true)
                    Task {
                        let imported = await app.files.importItems([url])
                        if imported > 0 && url.isContained(in: inboxURL) {
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                app.soulseek.reconnectIfNeeded()
                if wasInBackground {
                    wasInBackground = false
                    app.files.rescan()
                }
            case .background:
                wasInBackground = true
                app.soulseek.transfers.persistNow()
                if app.wifi.isRunning {
                    app.wifi.stop()
                }
            default:
                break
            }
        }
    }
}
