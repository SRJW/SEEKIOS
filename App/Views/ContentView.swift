import Combine
import SwiftUI
import UIKit

struct ContentView: View {
    let app: AppContainer
    @EnvironmentObject private var router: AppRouter
    @AppStorage(AccentPalette.storageKey) private var accentHex = AccentPalette.defaultHex

    @State private var activeDownloadCount = 0
    @State private var unreadMessagesCount = 0

    var body: some View {
        TabView(selection: $router.tab) {
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                SearchView()
            }
            Tab("Transfers", systemImage: "arrow.down.circle", value: AppTab.transfers) {
                DownloadsView()
            }
            .badge(activeDownloadCount)
            Tab("Users", systemImage: "person.2", value: AppTab.users) {
                UsersView()
            }
            .badge(unreadMessagesCount)
            Tab("Files", systemImage: "folder", value: AppTab.files) {
                FilesView()
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsView()
            }
        }
        .modifier(RouterPresenters(active: true))
        .onReceive(app.soulseek.transfers.$activeDownloadCount.removeDuplicates()) { count in
            activeDownloadCount = count
        }
        .onReceive(app.soulseek.$unreadMessagesByUser.map { $0.values.reduce(0, +) }.removeDuplicates()) { count in
            unreadMessagesCount = count
        }
        .onChange(of: accentHex) { _, newHex in
            syncAppIcon(with: newHex)
        }
        .tint(Color(hex: accentHex))
    }

    private func syncAppIcon(with hex: String) {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        let cleanHex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        let iconName = "AppIcon_\(cleanHex)"
        let bundleIcons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        let alternates = bundleIcons?["CFBundleAlternateIcons"] as? [String: Any]
        if alternates?[iconName] != nil {
            if UIApplication.shared.alternateIconName != iconName {
                UIApplication.shared.setAlternateIconName(iconName, completionHandler: nil)
            }
        } else if UIApplication.shared.alternateIconName != nil {
            UIApplication.shared.setAlternateIconName(nil, completionHandler: nil)
        }
    }
}

/// Banner shown on screens that need the Soulseek connection, with one-tap reconnect or Settings link.
struct ConnectionBanner: View {
    @EnvironmentObject private var soulseek: SoulseekModel
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        switch soulseek.connection {
        case .loggedIn:
            EmptyView()
        case .connecting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connecting to Soulseek…")
                    .foregroundStyle(.secondary)
            }
        case let .failed(message):
            HStack {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.subheadline)
                Spacer()
                if soulseek.hasCredentials {
                    Button("Retry") { soulseek.reconnectIfNeeded() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        case .disconnected:
            HStack {
                Label(soulseek.hasCredentials ? "Disconnected" : "Log in under Settings to use Soulseek",
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                Spacer()
                if soulseek.hasCredentials {
                    Button("Reconnect") { soulseek.reconnectIfNeeded() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button("Settings") { router.tab = .settings }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }
}
