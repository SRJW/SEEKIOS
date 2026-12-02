import SoulseekKit
import SwiftUI

/// Nicotine+-style Users hub: full User Share Browser, Buddies/Blocked list with live presence,
/// user stats/profiles, and 1-to-1 Private Messages — styled like Apple Music / native iOS.
struct UsersView: View {
    @EnvironmentObject private var soulseek: SoulseekModel
    @EnvironmentObject private var router: AppRouter

    @State private var browseUsernameInput = ""
    @State private var newBuddyInput = ""
    @State private var newChatInput = ""
    @State private var showAddBuddyAlert = false
    @State private var showNewChatAlert = false
    @State private var navPath = NavigationPath()

    private enum Route: Hashable {
        case browse(BrowseTarget)
        case chat(String)
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                if !soulseek.isLoggedIn {
                    Section { ConnectionBanner() }
                }

                Section {
                    Picker("Section", selection: $router.usersSection) {
                        ForEach(UsersSection.allCases) { section in
                            if section == .messages, soulseek.totalUnreadMessages > 0 {
                                Text("\(section.rawValue) (\(soulseek.totalUnreadMessages))").tag(section)
                            } else {
                                Text(section.rawValue).tag(section)
                            }
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                switch router.usersSection {
                case .browse:
                    browseSection
                case .buddies:
                    buddiesSection
                case .messages:
                    messagesSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Users")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    switch router.usersSection {
                    case .buddies:
                        Button {
                            newBuddyInput = ""
                            showAddBuddyAlert = true
                        } label: {
                            Label("Add User", systemImage: "person.badge.plus")
                        }
                    case .messages:
                        Button {
                            newChatInput = ""
                            showNewChatAlert = true
                        } label: {
                            Label("New Message", systemImage: "square.and.pencil")
                        }
                    case .browse:
                        EmptyView()
                    }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case let .browse(target):
                    RemoteFolderBrowserView(target: target)
                case let .chat(username):
                    PrivateChatView(username: username)
                }
            }
            .navigationDestination(for: BrowseTarget.self) { target in
                RemoteFolderBrowserView(target: target)
            }
            .alert("Add Favorite User", isPresented: $showAddBuddyAlert) {
                TextField("Soulseek username", text: $newBuddyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") {
                    let trimmed = newBuddyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !soulseek.isFavoriteUser(trimmed) {
                        soulseek.toggleFavoriteUser(trimmed)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Favorite users are watched for online status and prioritized in search results.")
            }
            .alert("New Private Message", isPresented: $showNewChatAlert) {
                TextField("Soulseek username", text: $newChatInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Open Chat") {
                    let trimmed = newChatInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        navPath.append(Route.chat(trimmed))
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .onAppear { consumePendingRoutes() }
            .onChange(of: router.pendingBrowseUsername) { _, _ in consumePendingRoutes() }
            .onChange(of: router.pendingChatUsername) { _, _ in consumePendingRoutes() }
        }
    }

    private func consumePendingRoutes() {
        if let user = router.pendingBrowseUsername, !user.isEmpty {
            router.pendingBrowseUsername = nil
            router.usersSection = .browse
            navPath = NavigationPath()
            navPath.append(Route.browse(BrowseTarget(username: user, folder: "")))
        } else if let user = router.pendingChatUsername, !user.isEmpty {
            router.pendingChatUsername = nil
            router.usersSection = .messages
            navPath = NavigationPath()
            navPath.append(Route.chat(user))
        }
    }

    // MARK: - Browse Tab

    @ViewBuilder
    private var browseSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Enter Soulseek username…", text: $browseUsernameInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { openBrowseInput() }
                if !browseUsernameInput.isEmpty {
                    Button {
                        browseUsernameInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Button("Browse") { openBrowseInput() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(browseUsernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !soulseek.isLoggedIn)
            }
        } header: {
            Text("Browse User Shares")
        } footer: {
            Text("Inspect any user's complete shared folder tree, search inside their library, and download individual files or whole folders.")
        }

        if !soulseek.recentBrowsedUsers.isEmpty {
            Section("Recently Browsed") {
                ForEach(soulseek.recentBrowsedUsers, id: \.self) { user in
                    userRow(user, primaryAction: .browse)
                }
            }
        }

        if !soulseek.favoriteUsers.isEmpty {
            Section("Favorite Users") {
                ForEach(soulseek.favoriteUsers, id: \.self) { user in
                    userRow(user, primaryAction: .browse)
                }
            }
        }
    }

    private func openBrowseInput() {
        let trimmed = browseUsernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        browseUsernameInput = ""
        soulseek.requestUserProfile(trimmed)
        navPath.append(Route.browse(BrowseTarget(username: trimmed, folder: "")))
    }

    // MARK: - Buddies / Blocked Tab

    @ViewBuilder
    private var buddiesSection: some View {
        Section("Favorite Users (\(soulseek.favoriteUsers.count))") {
            if soulseek.favoriteUsers.isEmpty {
                EmptyStateView(
                    title: "No Favorite Users",
                    message: "Star peers from Search or Transfers, or tap + to watch their online status and browse their shares quickly.",
                    systemImage: "star"
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(soulseek.favoriteUsers, id: \.self) { user in
                    userRow(user, primaryAction: .browse)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                soulseek.toggleFavoriteUser(user)
                            } label: {
                                Label("Remove", systemImage: "star.slash")
                            }
                        }
                }
            }
        }

        if !soulseek.blockedUsers.isEmpty {
            Section("Blocked Users (\(soulseek.blockedUsers.count))") {
                ForEach(soulseek.blockedUsers, id: \.self) { user in
                    HStack {
                        Image(systemName: "hand.raised.fill")
                            .foregroundStyle(.red)
                        Text(user)
                        Spacer()
                        Button("Unblock") {
                            soulseek.toggleBlockedUser(user)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - Private Messages Tab

    @ViewBuilder
    private var messagesSection: some View {
        if soulseek.chatPartners.isEmpty {
            Section {
                EmptyStateView(
                    title: "No Private Messages",
                    message: "Tap the compose button above or message any peer from Search, Transfers, or Browse to start a private Soulseek chat.",
                    systemImage: "bubble.left.and.bubble.right"
                )
                .listRowBackground(Color.clear)
            }
        } else {
            Section("Conversations") {
                ForEach(soulseek.chatPartners, id: \.self) { user in
                    let msgs = soulseek.messages(with: user)
                    let last = msgs.last
                    let unread = soulseek.unreadCount(for: user)
                    NavigationLink(value: Route.chat(user)) {
                        HStack(spacing: 12) {
                            ZStack(alignment: .bottomTrailing) {
                                Circle()
                                    .fill(Color.accentColor.opacity(0.15))
                                    .frame(width: 42, height: 42)
                                    .overlay {
                                        Text(String(user.prefix(1)).uppercased())
                                            .font(.headline)
                                            .foregroundStyle(.tint)
                                    }
                                UserStatusDot(status: soulseek.status(for: user), size: 10)
                                    .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 1.5))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(user)
                                        .font(.body.weight(unread > 0 ? .semibold : .regular))
                                    Spacer()
                                    if let time = last?.timestamp {
                                        Text(time, style: .time)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                HStack {
                                    Text(last?.text ?? "")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if unread > 0 {
                                        Text("\(unread)")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor, in: Capsule())
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            soulseek.clearConversation(user)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private enum UserRowAction { case browse, chat }

    private func userRow(_ user: String, primaryAction: UserRowAction) -> some View {
        let status = soulseek.status(for: user)
        let stats = soulseek.stats(for: user)
        let route: Route = primaryAction == .browse
            ? .browse(BrowseTarget(username: user, folder: ""))
            : .chat(user)

        return NavigationLink(value: route) {
            HStack(spacing: 12) {
                UserStatusDot(status: status, size: 10)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(user)
                            .font(.body.weight(.medium))
                        if soulseek.isFavoriteUser(user) {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(statusLabel(status))
                        if let stats {
                            if stats.files > 0 {
                                Text("· \(stats.files) files")
                            }
                            if stats.averageSpeed > 0 {
                                Text("· \(Formatting.speed(stats.averageSpeed))")
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu {
            Button {
                navPath.append(Route.browse(BrowseTarget(username: user, folder: "")))
            } label: {
                Label("Browse Shares", systemImage: "folder")
            }
            Button {
                navPath.append(Route.chat(user))
            } label: {
                Label("Send Message", systemImage: "bubble.left")
            }
            Button {
                soulseek.requestUserProfile(user)
            } label: {
                Label("Refresh Status & Stats", systemImage: "arrow.clockwise")
            }
            Divider()
            Button {
                soulseek.toggleFavoriteUser(user)
            } label: {
                Label(
                    soulseek.isFavoriteUser(user) ? "Remove Favorite" : "Add Favorite",
                    systemImage: soulseek.isFavoriteUser(user) ? "star.slash" : "star"
                )
            }
            Button(role: .destructive) {
                soulseek.toggleBlockedUser(user)
            } label: {
                Label("Block User", systemImage: "hand.raised")
            }
        }
    }

    private func statusLabel(_ status: UserStatus?) -> String {
        switch status {
        case .online: return "Online"
        case .away: return "Away"
        case .offline: return "Offline"
        case .none: return "Unknown"
        }
    }
}

// MARK: - 1-to-1 Private Chat View

struct PrivateChatView: View {
    let username: String
    @EnvironmentObject private var soulseek: SoulseekModel
    @EnvironmentObject private var router: AppRouter
    @State private var draft = ""

    private var messages: [PrivateMessage] {
        soulseek.messages(with: username)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if let info = soulseek.info(for: username), !info.description.isEmpty {
                            Text(info.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(10)
                                .frame(maxWidth: .infinity)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                                .padding(.bottom, 6)
                        }

                        if messages.isEmpty {
                            EmptyStateView(
                                title: "Chat with \(username)",
                                message: "Messages are sent through the Soulseek server. Offline users receive them next time they log in.",
                                systemImage: "bubble.left.and.bubble.right"
                            )
                            .padding(.top, 40)
                        } else {
                            ForEach(messages) { msg in
                                messageBubble(msg)
                                    .id(msg.id)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .onChange(of: messages.count) { _, _ in
                    if let last = messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                .onAppear {
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                TextField("Message \(username)…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .submitLabel(.send)
                    .onSubmit { send() }

                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !soulseek.isLoggedIn)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .navigationTitle(username)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        router.browseUser(username)
                    } label: {
                        Label("Browse Shares", systemImage: "folder")
                    }
                    Button {
                        soulseek.toggleFavoriteUser(username)
                    } label: {
                        Label(
                            soulseek.isFavoriteUser(username) ? "Remove Favorite" : "Add Favorite",
                            systemImage: soulseek.isFavoriteUser(username) ? "star.slash" : "star"
                        )
                    }
                    Divider()
                    Button(role: .destructive) {
                        soulseek.clearConversation(username)
                    } label: {
                        Label("Clear Chat History", systemImage: "trash")
                    }
                    Button(role: .destructive) {
                        soulseek.toggleBlockedUser(username)
                    } label: {
                        Label(
                            soulseek.isBlockedUser(username) ? "Unblock User" : "Block User",
                            systemImage: "hand.raised"
                        )
                    }
                } label: {
                    HStack(spacing: 5) {
                        UserStatusDot(status: soulseek.status(for: username), size: 8)
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .onAppear {
            soulseek.markConversationRead(username)
            soulseek.requestUserProfile(username)
        }
        .onChange(of: messages.count) { _, _ in
            soulseek.markConversationRead(username)
        }
    }

    private func send() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        soulseek.sendPrivateMessage(to: username, text: trimmed)
        draft = ""
    }

    private func messageBubble(_ msg: PrivateMessage) -> some View {
        HStack {
            if !msg.isIncoming { Spacer(minLength: 44) }
            VStack(alignment: msg.isIncoming ? .leading : .trailing, spacing: 3) {
                Text(msg.text)
                    .font(.body)
                    .foregroundStyle(msg.isIncoming ? Color.primary : Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        msg.isIncoming
                            ? AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground))
                            : AnyShapeStyle(Color.accentColor),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                Text(msg.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            if msg.isIncoming { Spacer(minLength: 44) }
        }
    }
}
