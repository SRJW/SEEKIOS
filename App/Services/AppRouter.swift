import Foundation
import SwiftUI

enum AppTab: String, Hashable {
    case search, transfers, users, files, settings
}

enum UsersSection: String, CaseIterable, Identifiable {
    case browse = "Browse"
    case buddies = "Users"
    case messages = "Messages"

    var id: String { rawValue }
}

/// App-wide navigation across the 5 Nicotine+-style tabs and deep links (`seekios://`, `colon3://`).
@MainActor
final class AppRouter: ObservableObject {
    @Published var tab: AppTab {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "selectedTab") }
    }
    @Published var usersSection: UsersSection = .browse
    @Published var showWiFiTransfer = false
    @Published var message: String?
    @Published var pendingSearch: String?
    @Published var pendingBrowseUsername: String?
    @Published var pendingChatUsername: String?

    init() {
        let stored = UserDefaults.standard.string(forKey: "selectedTab")
        if stored == "downloads" {
            tab = .transfers
        } else {
            tab = stored.flatMap(AppTab.init(rawValue:)) ?? .search
        }
    }

    func openSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        tab = .search
        pendingSearch = trimmed
    }

    func browseUser(_ username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        usersSection = .browse
        tab = .users
        pendingBrowseUsername = trimmed
    }

    func openChat(with username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        usersSection = .messages
        tab = .users
        pendingChatUsername = trimmed
    }

    /// Handles `colon3://` and `seekios://` links from Dynamic Island, Shortcuts, and Back Tap.
    func handle(_ url: URL) {
        let hostTarget = url.host?.lowercased() ?? ""
        let pathTarget = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let route = hostTarget.isEmpty ? pathTarget : hostTarget

        switch route {
        case "downloads", "transfers":
            tab = .transfers
        case "search":
            tab = .search
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "q" })?.value
            if let query, !query.isEmpty { pendingSearch = query }
        case "users", "browse":
            tab = .users
            let user = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "u" || $0.name == "user" })?.value
            if let user, !user.isEmpty { browseUser(user) }
        case "files", "library":
            tab = .files
        case "settings":
            tab = .settings
        case "wifi", "transfer":
            let needsTabSwitch = tab != .files
            tab = .files
            if needsTabSwitch {
                Task { @MainActor in self.showWiFiTransfer = true }
            } else {
                showWiFiTransfer = true
            }
        default:
            break
        }
    }
}
