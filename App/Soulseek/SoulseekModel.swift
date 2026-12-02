import Foundation
import Network
import SoulseekKit

/// Elemento de la Lista de Deseos (Wishlist)
struct WishlistItem: Codable, Identifiable, Equatable {
    var id: String { query.lowercased() }
    let query: String
    var lastMatchCount: Int
    var lastChecked: Date?
}

/// Navegación hacia una carpeta remota de un usuario en Soulseek
struct BrowseTarget: Hashable, Identifiable {
    let username: String
    let folder: String
    var id: String { "\(username)|\(folder)" }
}

struct SoulseekLogEntry: Identifiable, Hashable {
    let id: Int
    let text: String
}

@MainActor
final class SoulseekModel: ObservableObject {
    @Published private(set) var connection: ClientState = .disconnected
    @Published private(set) var listeningPort: UInt16 = 0
    @Published private(set) var wishlistIntervalSeconds: UInt32 = 720
    @Published private(set) var searchHistory: [String] = []
    @Published private(set) var wishlist: [WishlistItem] = []
    @Published private(set) var isCheckingWishlist = false
    @Published private(set) var favoriteUsers: [String] = []
    @Published private(set) var blockedUsers: [String] = []
    @Published private(set) var recentBrowsedUsers: [String] = []
    @Published private(set) var userStatuses: [String: UserStatus] = [:]
    @Published private(set) var userStats: [String: UserStats] = [:]
    @Published private(set) var userInfos: [String: UserInfo] = [:]
    @Published private(set) var conversations: [String: [PrivateMessage]] = [:]
    @Published private(set) var unreadMessagesByUser: [String: Int] = [:]
    @Published private(set) var logLines: [SoulseekLogEntry] = []
    @Published var username: String = UserDefaults.standard.string(forKey: "username") ?? ""
    @Published private(set) var isOnWiFi: Bool = true

    let client: SoulseekClient
    let files: LocalFilesStore
    let transfers: TransfersStore
    let searchStore: SearchStore
    let defaultDownloadsDirectory: URL
    let incompleteDirectory: URL

    private var wishlistTokens: [UInt32: String] = [:]
    private var wishlistCheckTask: Task<Void, Never>?
    private var wishlistAutoTimerTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var userInitiatedLogout = false
    private var started = false
    private var nextLogID = 1
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "seekios.pathmonitor")
    private let messagesURL = AppDirectories.applicationSupport.appendingPathComponent("private-messages.json")

    private let searchHistoryKey = "search_history_v1"
    private let wishlistKey = "wishlist_items_v1"
    private let favoriteUsersKey = "favorite_users_v1"
    private let blockedUsersKey = "blocked_users_v1"
    private let recentBrowsedKey = "recent_browsed_users_v1"

    var totalUnreadMessages: Int {
        unreadMessagesByUser.values.reduce(0, +)
    }

    var isEffectivelySharing: Bool {
        AppSettings.sharingEnabled && (!AppSettings.shareOnWiFiOnly || isOnWiFi)
    }

    var sharingStatusSummary: String {
        guard AppSettings.sharingEnabled else { return "Off (Download Only)" }
        if AppSettings.shareOnWiFiOnly && !isOnWiFi {
            return "Paused on Cellular (Wi-Fi Only)"
        }
        let count = files.shareCount
        return "Sharing \(count) file\(count == 1 ? "" : "s")"
    }

    var otherDownloadsDirectory: URL { defaultDownloadsDirectory }

    var hasCredentials: Bool {
        !username.isEmpty && Keychain.load(account: username) != nil
    }

    var isLoggedIn: Bool { connection == .loggedIn }

    init(files: LocalFilesStore) {
        self.files = files
        self.defaultDownloadsDirectory = files.downloadsRoot
        self.incompleteDirectory = files.incompleteRoot

        self.transfers = TransfersStore()
        self.searchStore = SearchStore()
        self.client = SoulseekClient(downloadDirectory: files.musicRoot, incompleteDirectory: files.incompleteRoot)

        searchStore.blockedUsersProvider = { [weak self] in self?.blockedUsers ?? [] }
        searchStore.favoriteUsersProvider = { [weak self] in self?.favoriteUsers ?? [] }
        searchStore.onQueryMatchesUpdated = { [weak self] query, count in
            self?.updateWishlistCountIfMatching(query: query, count: count)
        }

        transfers.loadHistory(client: client)
        loadSearchHistory()
        loadWishlistAndPeers()
        loadPrivateMessages()
        startNetworkMonitor()
        applyClientSettings()

        client.onEvent = { [weak self] event in self?.handle(event) }
        files.onSharesChanged = { [weak self] shares in self?.client.updateShares(shares) }
    }

    deinit {
        pathMonitor.cancel()
        wishlistAutoTimerTask?.cancel()
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isOnWiFi != wifi {
                    self.isOnWiFi = wifi
                    self.applyClientSettings()
                }
                if online, !self.userInitiatedLogout, case .failed = self.connection {
                    self.reconnectIfNeeded()
                }
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    func applyClientSettings() {
        let effectiveShare = isEffectivelySharing
        client.configure(
            maxConcurrentDownloads: AppSettings.maxConcurrentDownloads,
            maxConcurrentUploads: AppSettings.maxConcurrentUploads,
            maxQueuedPerPeer: AppSettings.maxQueuedPerPeer,
            sharingEnabled: effectiveShare,
            distributedSearchEnabled: effectiveShare && AppSettings.distributedSearchEnabled,
            downloadSpeedLimitKBps: AppSettings.downloadSpeedLimitKBps,
            uploadSpeedLimitKBps: AppSettings.uploadSpeedLimitKBps,
            autoRetryOnPeerOnline: AppSettings.autoRetryOnPeerOnline
        )
        scheduleWishlistAutoLoop()
    }

    // MARK: - Connection

    func start() {
        guard !started else { return }
        started = true
        files.rescan()
        reconnectIfNeeded()
    }

    func reconnectIfNeeded() {
        switch connection {
        case .disconnected, .failed:
            guard hasCredentials, let password = Keychain.load(account: username) else { return }
            userInitiatedLogout = false
            reconnectTask?.cancel()
            reconnectTask = nil
            applyClientSettings()
            client.connect(username: username, password: password)
        case .connecting, .loggedIn:
            break
        }
    }

    func logIn(username: String, password: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !password.isEmpty else { return }
        userInitiatedLogout = false
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        if trimmed != self.username { Keychain.delete(account: self.username) }
        self.username = trimmed
        UserDefaults.standard.set(trimmed, forKey: "username")
        Keychain.save(password, account: trimmed)
        applyClientSettings()
        client.connect(username: trimmed, password: password)
    }

    func logOut() {
        userInitiatedLogout = true
        reconnectTask?.cancel()
        reconnectTask = nil
        wishlistCheckTask?.cancel()
        wishlistCheckTask = nil
        wishlistAutoTimerTask?.cancel()
        wishlistAutoTimerTask = nil
        isCheckingWishlist = false
        client.disconnect()
    }

    private func scheduleAutoReconnect(after message: String) {
        guard !userInitiatedLogout, hasCredentials else { return }
        let lower = message.lowercased()
        if lower.contains("wrong password")
            || lower.contains("invalid username")
            || lower.contains("somewhere else")
            || lower.contains("empty") {
            return
        }
        guard reconnectTask == nil else { return }
        let delays: [UInt64] = [3, 6, 15, 30]
        let delay = delays[min(reconnectAttempt, delays.count - 1)]
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.reconnectIfNeeded()
        }
    }

    // MARK: - Wishlist (Manual + Automatic Server-Interval Polling)

    private func loadWishlistAndPeers() {
        if let data = UserDefaults.standard.data(forKey: wishlistKey),
           let decoded = try? JSONDecoder().decode([WishlistItem].self, from: data) {
            wishlist = decoded
        }
        favoriteUsers = UserDefaults.standard.stringArray(forKey: favoriteUsersKey) ?? []
        blockedUsers = UserDefaults.standard.stringArray(forKey: blockedUsersKey) ?? []
        recentBrowsedUsers = UserDefaults.standard.stringArray(forKey: recentBrowsedKey) ?? []
    }

    private func saveWishlist() {
        if let data = try? JSONEncoder().encode(wishlist) {
            UserDefaults.standard.set(data, forKey: wishlistKey)
        }
    }

    private func updateWishlistCountIfMatching(query: String, count: Int) {
        guard !query.isEmpty,
              let idx = wishlist.firstIndex(where: { $0.query.caseInsensitiveCompare(query) == .orderedSame }) else { return }
        if wishlist[idx].lastMatchCount != count {
            wishlist[idx].lastMatchCount = count
            wishlist[idx].lastChecked = Date()
            saveWishlist()
        }
    }

    func isInWishlist(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return wishlist.contains { $0.query.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    func toggleWishlist(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let index = wishlist.firstIndex(where: { $0.query.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            wishlist.remove(at: index)
        } else {
            let hits = searchStore.currentQuery.caseInsensitiveCompare(trimmed) == .orderedSame ? searchStore.results.count : 0
            wishlist.insert(WishlistItem(query: trimmed, lastMatchCount: hits, lastChecked: Date()), at: 0)
        }
        saveWishlist()
        scheduleWishlistAutoLoop()
    }

    func removeWishlistItem(_ item: WishlistItem) {
        wishlist.removeAll { $0.id == item.id }
        saveWishlist()
        scheduleWishlistAutoLoop()
    }

    private func scheduleWishlistAutoLoop() {
        wishlistAutoTimerTask?.cancel()
        wishlistAutoTimerTask = nil
        guard isLoggedIn, AppSettings.wishlistAutoSearch, !wishlist.isEmpty else { return }

        let interval = max(UInt64(wishlistIntervalSeconds), 120)
        wishlistAutoTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: interval * 1_000_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                guard self.isLoggedIn, AppSettings.wishlistAutoSearch, !self.wishlist.isEmpty else { return }
                self.checkAllWishlist()
            }
        }
    }

    /// Sends wishlist queries paced with Soulseek's native WishlistSearch (code 103).
    func checkAllWishlist() {
        guard isLoggedIn, !wishlist.isEmpty, !isCheckingWishlist else { return }
        isCheckingWishlist = true
        wishlistTokens.removeAll()
        let items = wishlist

        wishlistCheckTask?.cancel()
        wishlistCheckTask = Task { [weak self] in
            guard let self else { return }
            let spacingNs: UInt64 = 4_000_000_000
            for item in items {
                guard !Task.isCancelled, self.isLoggedIn else { break }
                if let idx = self.wishlist.firstIndex(where: { $0.id == item.id }) {
                    self.wishlist[idx].lastMatchCount = 0
                    self.wishlist[idx].lastChecked = Date()
                }
                let token = self.client.wishlistSearch(item.query)
                self.wishlistTokens[token] = item.query
                try? await Task.sleep(nanoseconds: spacingNs)
            }
            self.saveWishlist()
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled else { return }
            self.isCheckingWishlist = false
        }
    }

    // MARK: - Users, Profiles & Private Messages

    func isFavoriteUser(_ user: String) -> Bool {
        favoriteUsers.contains { $0.caseInsensitiveCompare(user) == .orderedSame }
    }

    func toggleFavoriteUser(_ user: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = favoriteUsers.firstIndex(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            let removed = favoriteUsers.remove(at: idx)
            client.unwatchUser(removed)
        } else {
            favoriteUsers.insert(trimmed, at: 0)
            client.watchUser(trimmed)
            client.requestUserStats(trimmed)
        }
        UserDefaults.standard.set(favoriteUsers, forKey: favoriteUsersKey)
        searchStore.rebuildResults()
    }

    func isBlockedUser(_ user: String) -> Bool {
        blockedUsers.contains { $0.caseInsensitiveCompare(user) == .orderedSame }
    }

    func toggleBlockedUser(_ user: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = blockedUsers.firstIndex(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            blockedUsers.remove(at: idx)
        } else {
            blockedUsers.insert(trimmed, at: 0)
            favoriteUsers.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
            UserDefaults.standard.set(favoriteUsers, forKey: favoriteUsersKey)
        }
        UserDefaults.standard.set(blockedUsers, forKey: blockedUsersKey)
        searchStore.rebuildResults()
    }

    func recordBrowsedUser(_ username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recentBrowsedUsers.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        recentBrowsedUsers.insert(trimmed, at: 0)
        if recentBrowsedUsers.count > 20 {
            recentBrowsedUsers = Array(recentBrowsedUsers.prefix(20))
        }
        UserDefaults.standard.set(recentBrowsedUsers, forKey: recentBrowsedKey)
    }

    func requestUserProfile(_ username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLoggedIn, !trimmed.isEmpty else { return }
        client.watchUser(trimmed)
        client.requestUserInfo(trimmed)
    }

    func status(for username: String) -> UserStatus? {
        userStatuses[username.lowercased()]
    }

    func stats(for username: String) -> UserStats? {
        userStats[username.lowercased()]
    }

    func info(for username: String) -> UserInfo? {
        userInfos[username.lowercased()]
    }

    func sendPrivateMessage(to username: String, text: String) {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLoggedIn, !trimmedUser.isEmpty, !trimmedText.isEmpty else { return }
        client.sendPrivateMessage(to: trimmedUser, message: trimmedText)
        let msg = PrivateMessage(username: trimmedUser, text: trimmedText, isIncoming: false)
        appendMessage(msg, markUnread: false)
    }

    func messages(with username: String) -> [PrivateMessage] {
        conversations[username.lowercased()] ?? []
    }

    func unreadCount(for username: String) -> Int {
        unreadMessagesByUser[username.lowercased()] ?? 0
    }

    func markConversationRead(_ username: String) {
        let key = username.lowercased()
        if unreadMessagesByUser[key] != nil {
            unreadMessagesByUser.removeValue(forKey: key)
        }
    }

    func clearConversation(_ username: String) {
        let key = username.lowercased()
        conversations.removeValue(forKey: key)
        unreadMessagesByUser.removeValue(forKey: key)
        savePrivateMessages()
    }

    /// All users we have exchanged private messages with, sorted by most recent message.
    var chatPartners: [String] {
        conversations.values
            .compactMap { list -> (String, Date)? in
                guard let last = list.last else { return nil }
                return (last.username, last.timestamp)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    private func appendMessage(_ msg: PrivateMessage, markUnread: Bool) {
        let key = msg.username.lowercased()
        var list = conversations[key] ?? []
        if let srvID = msg.serverMessageID, list.contains(where: { $0.serverMessageID == srvID }) {
            return
        }
        list.append(msg)
        if list.count > 200 {
            list.removeFirst(list.count - 200)
        }
        conversations[key] = list
        if markUnread {
            unreadMessagesByUser[key, default: 0] += 1
        }
        savePrivateMessages()
    }

    private func loadPrivateMessages() {
        guard let data = try? Data(contentsOf: messagesURL),
              let decoded = try? JSONDecoder().decode([String: [PrivateMessage]].self, from: data) else { return }
        conversations = decoded
    }

    private func savePrivateMessages() {
        let snapshot = conversations
        let target = messagesURL
        DispatchQueue.global(qos: .utility).async {
            AppDirectories.ensureParentDirectory(for: target)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: target, options: .atomic)
            }
        }
    }

    // MARK: - Search History & Search

    private func loadSearchHistory() {
        searchHistory = UserDefaults.standard.stringArray(forKey: searchHistoryKey) ?? []
    }

    private func saveSearchHistory() {
        UserDefaults.standard.set(searchHistory, forKey: searchHistoryKey)
    }

    func recordSearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchHistory.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        searchHistory.insert(trimmed, at: 0)
        if searchHistory.count > 40 {
            searchHistory = Array(searchHistory.prefix(40))
        }
        saveSearchHistory()
    }

    func removeSearchHistoryItem(_ item: String) {
        searchHistory.removeAll { $0 == item }
        saveSearchHistory()
    }

    func clearSearchHistory() {
        searchHistory.removeAll()
        saveSearchHistory()
    }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isLoggedIn else { return }
        recordSearchQuery(trimmed)
        let token = client.search(trimmed)
        searchStore.beginSearch(query: trimmed, token: token)
    }

    func stopActiveSearch() {
        guard let token = searchStore.activeTabID else { return }
        client.stopSearch(token)
        searchStore.markSearchStopped(token: token)
    }

    func closeSearchTab(_ token: UInt32) {
        searchStore.closeTab(token) { [weak self] stoppedToken in
            self?.client.stopSearch(stoppedToken)
        }
    }

    /// Generates a clean query to find alternative peers for a queued/failed download (Nicotine+ "Search for More Sources").
    func findAlternativesQuery(for item: DownloadItem) -> String {
        let stem = (item.filename as NSString).deletingPathExtension
        let cleaned = stem
            .replacingOccurrences(of: #"^\d{1,3}[\s._\-]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let folderHint = item.leafFolder != item.id.username ? item.leafFolder : ""
        let combined = cleaned.count >= 4 ? cleaned : "\(folderHint) \(cleaned)".trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? stem : combined
    }

    /// Lightweight Nicotine+-style browsing:
    /// - If `folder` is non-empty, asks `FolderContentsRequest` (code 36) unless full shares are already cached.
    /// - If `folder` is empty (user root), asks `SharedFileListRequest` (code 4) and caches it.
    func browseUserFolder(username: String, folder: String, forceRefresh: Bool = false) async -> RemoteDirectoryIndex {
        recordBrowsedUser(username)
        if !forceRefresh, searchStore.hasFullShareList(for: username) {
            return await searchStore.directoryIndex(for: username)
        }

        if !folder.isEmpty {
            let folderFiles: [SharedFile]? = await withCheckedContinuation { cont in
                client.browseFolder(username: username, folder: folder) { files in
                    cont.resume(returning: files)
                }
            }
            if let folderFiles, !folderFiles.isEmpty {
                searchStore.mergeIntoCache(username: username, newFiles: folderFiles)
                return await searchStore.directoryIndex(for: username)
            }
            if !searchStore.knownFiles(for: username).isEmpty && !forceRefresh {
                return await searchStore.directoryIndex(for: username)
            }
        }

        let allFiles: [SharedFile]? = await withCheckedContinuation { cont in
            client.browseUserShares(username: username) { files in
                cont.resume(returning: files)
            }
        }
        if let allFiles, !allFiles.isEmpty {
            searchStore.mergeIntoCache(username: username, newFiles: allFiles)
            searchStore.markFullShareListLoaded(for: username)
        }
        return await searchStore.directoryIndex(for: username)
    }

    // MARK: - Downloads & Uploads

    func download(_ file: SharedFile, from username: String, knownImages: [SharedFile] = []) {
        client.download(username: username, file: file)
    }

    func downloadFolder(_ folder: FolderResult) {
        folder.files.forEach { client.download(username: folder.username, file: $0) }
    }

    func downloadFiles(_ files: [SharedFile], from username: String) {
        files.forEach { client.download(username: username, file: $0) }
    }

    func pause(_ item: DownloadItem) {
        client.pause(item.id)
    }

    func pause(_ ids: Set<DownloadID>) {
        for id in ids { client.pause(id) }
    }

    func retry(_ item: DownloadItem) {
        client.retry(item.id, size: item.size)
    }

    func cancel(_ item: DownloadItem, deletePartial: Bool = true) {
        remove([item.id], deletePartial: deletePartial)
    }

    func remove(_ ids: Set<DownloadID>, deletePartial: Bool = false) {
        for id in ids { client.cancel(id, deletePartial: deletePartial) }
        transfers.removeDownloads(ids)
    }

    @discardableResult
    func retry(_ ids: Set<DownloadID>) -> Int {
        var count = 0
        for item in transfers.downloads where ids.contains(item.id) {
            if item.isFailed || item.isPaused {
                client.retry(item.id, size: item.size)
                count += 1
            }
        }
        return count
    }

    func clearFinished() {
        remove(Set(transfers.downloads.filter { $0.isCompleted || $0.isFailed }.map(\.id)))
        transfers.clearFinishedUploads()
    }

    func clearCompleted() {
        remove(Set(transfers.downloads.filter(\.isCompleted).map(\.id)))
    }

    func clearCompleted(in ids: Set<DownloadID>) {
        remove(Set(transfers.downloads.filter { ids.contains($0.id) && $0.isCompleted }.map(\.id)))
    }

    func clearFailed() {
        remove(Set(transfers.downloads.filter(\.isFailed).map(\.id)), deletePartial: true)
    }

    func retryOnlyFailed() {
        retry(Set(transfers.downloads.filter(\.isFailed).map(\.id)))
    }

    func retryAllFailed() {
        retry(Set(transfers.downloads.filter { $0.isFailed || $0.isPaused }.map(\.id)))
    }

    func pauseAllActive() {
        pause(Set(transfers.downloads.filter(\.isActive).map(\.id)))
    }

    func cancelAllActive() {
        remove(Set(transfers.downloads.filter(\.isActive).map(\.id)), deletePartial: true)
    }

    func abortUpload(_ item: UploadItem) {
        client.abortUpload(item.id)
    }

    func clearFinishedUploads() {
        transfers.clearFinishedUploads()
    }

    func cancelAll(from username: String) {
        remove(Set(transfers.downloads.filter { $0.id.username == username }.map(\.id)), deletePartial: true)
    }

    // MARK: - Orphan Partial Cleanup

    func cleanOrphanedPartials() -> Int {
        let activeHashes = Set(
            transfers.downloads
                .filter { !$0.isCompleted }
                .map { MD5.hex($0.id.username + "\n" + $0.id.path) + ".part" }
        )
        return files.clearOrphanPartials(activePartialNames: activeHashes)
    }

    // MARK: - Background File Relocation (off MainActor)

    private nonisolated static func cleanPathComponent(_ raw: String) -> String {
        let cleaned = String(raw.map { "/:\0\\".contains($0) ? "_" : $0 })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "Misc" : cleaned
    }

    private nonisolated static func relocateCompletedFile(
        fileURL: URL,
        username: String,
        remotePath: String,
        structure: DownloadFolderStructure,
        targetBase: URL,
        stagingRoot: URL
    ) -> URL {
        let fm = FileManager.default
        let shared = SharedFile(path: remotePath, size: 0)
        let rawFolderName = shared.folder.split(separator: "\\").last.map(String.init) ?? "Misc"
        let cleanFolderName = cleanPathComponent(rawFolderName)
        let cleanUser = cleanPathComponent(username)

        let targetSubfolder: URL
        switch structure {
        case .album:
            targetSubfolder = targetBase.appendingPathComponent(cleanFolderName, isDirectory: true)
        case .userAndAlbum:
            targetSubfolder = targetBase
                .appendingPathComponent(cleanUser, isDirectory: true)
                .appendingPathComponent(cleanFolderName, isDirectory: true)
        case .flat:
            targetSubfolder = targetBase
        }
        try? fm.createDirectory(at: targetSubfolder, withIntermediateDirectories: true)

        let destinationURL = targetSubfolder.appendingPathComponent(fileURL.lastPathComponent)
        if fileURL.canonicalPath == destinationURL.canonicalPath {
            return fileURL
        }
        try? fm.removeItem(at: destinationURL)
        do {
            try fm.moveItem(at: fileURL, to: destinationURL)
            let parentDir = fileURL.deletingLastPathComponent()
            if parentDir.canonicalPath != stagingRoot.canonicalPath,
               let contents = try? fm.contentsOfDirectory(atPath: parentDir.path),
               contents.isEmpty {
                try? fm.removeItem(at: parentDir)
            }
            return destinationURL
        } catch {
            return fileURL
        }
    }

    // MARK: - Events

    private func handle(_ event: ClientEvent) {
        switch event {
        case let .state(state):
            connection = state
            if state == .loggedIn {
                reconnectAttempt = 0
                reconnectTask?.cancel()
                reconnectTask = nil
                for user in favoriteUsers {
                    client.watchUser(user)
                    client.requestUserStats(user)
                }
                scheduleWishlistAutoLoop()
                let disconnectedIDs = Set(transfers.downloads.compactMap { item -> DownloadID? in
                    if case let .failed(reason) = item.state, reason == "Disconnected" {
                        return item.id
                    }
                    return nil
                })
                if !disconnectedIDs.isEmpty {
                    retry(disconnectedIDs)
                }
            } else if case let .failed(message) = state {
                appendLog(message)
                scheduleAutoReconnect(after: message)
            }

        case let .listeningPort(port):
            listeningPort = port

        case let .wishlistInterval(seconds):
            wishlistIntervalSeconds = max(seconds, 60)
            scheduleWishlistAutoLoop()

        case let .userStatus(username, status):
            userStatuses[username.lowercased()] = status

        case let .userStats(stats):
            userStats[stats.username.lowercased()] = stats

        case let .userInfo(info):
            userInfos[info.username.lowercased()] = info

        case let .privateMessage(pm):
            if !isBlockedUser(pm.username) {
                appendMessage(pm, markUnread: true)
            }

        case let .searchResponse(response):
            if let wishQuery = wishlistTokens[response.token] {
                if !isBlockedUser(response.username) && !response.files.isEmpty {
                    if let idx = wishlist.firstIndex(where: { $0.query.caseInsensitiveCompare(wishQuery) == .orderedSame }) {
                        wishlist[idx].lastMatchCount += 1
                        wishlist[idx].lastChecked = Date()
                        saveWishlist()
                    }
                }
            }
            _ = searchStore.ingestSearchResponse(response)

        case let .download(update):
            let ext = SharedFile(path: update.id.path, size: 0).fileExtension.lowercased()
            let isAudio = LocalFilesStore.audioExtensions.contains(ext)

            if case let .completed(url) = update.state {
                let targetBase = isAudio ? files.musicRoot : files.downloadsRoot
                let structure = AppSettings.downloadFolderStructure
                let stagingRoot = files.musicRoot
                Task { [weak self] in
                    let finalURL = await Task.detached(priority: .userInitiated) {
                        Self.relocateCompletedFile(
                            fileURL: url,
                            username: update.id.username,
                            remotePath: update.id.path,
                            structure: structure,
                            targetBase: targetBase,
                            stagingRoot: stagingRoot
                        )
                    }.value
                    guard let self else { return }
                    self.transfers.applyDownloadUpdate(update, finalState: .completed(finalURL), libraryURL: nil)
                    self.files.rescan()
                }
            } else {
                transfers.applyDownloadUpdate(update, finalState: update.state)
            }

        case let .upload(update):
            transfers.applyUploadUpdate(update)

        case let .log(line):
            appendLog(line)
        }
    }

    private func appendLog(_ line: String) {
        let stamp = Formatting.time.string(from: Date())
        logLines.append(SoulseekLogEntry(id: nextLogID, text: "\(stamp)  \(line)"))
        nextLogID += 1
        if logLines.count > 500 { logLines.removeFirst(logLines.count - 500) }
        Diagnostics.shared.log(line, category: "soulseek")
    }
}
