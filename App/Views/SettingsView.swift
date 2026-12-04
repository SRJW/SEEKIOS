import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var soulseek: SoulseekModel
    @EnvironmentObject private var files: LocalFilesStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var server: WiFiTransferServer

    @AppStorage(AppSettings.backgroundTransfersKey) private var backgroundTransfers = true
    @AppStorage(AppSettings.transferActivityKey) private var transferActivity = true
    @AppStorage(AppSettings.seedingKey) private var seeding = false
    @AppStorage(AppSettings.sharingEnabledKey) private var sharingEnabled = false
    @AppStorage(AppSettings.shareOnWiFiOnlyKey) private var shareOnWiFiOnly = true
    @AppStorage(AppSettings.distributedSearchKey) private var distributedSearch = true
    @AppStorage(AppSettings.downloadFolderStructureKey) private var folderStructureRaw = DownloadFolderStructure.album.rawValue
    @AppStorage(AppSettings.maxConcurrentDownloadsKey) private var maxConcurrentDownloads = 4
    @AppStorage(AppSettings.maxConcurrentUploadsKey) private var maxConcurrentUploads = 2
    @AppStorage(AppSettings.maxQueuedPerPeerKey) private var maxQueuedPerPeer = 10
    @AppStorage(AppSettings.downloadSpeedLimitKey) private var downloadSpeedLimitKBps = 0
    @AppStorage(AppSettings.uploadSpeedLimitKey) private var uploadSpeedLimitKBps = 0
    @AppStorage(AppSettings.autoRetryOnPeerOnlineKey) private var autoRetryOnPeerOnline = true
    @AppStorage(AppSettings.autoClearCompletedKey) private var autoClearCompleted = false
    @AppStorage(AppSettings.notifyOnCompleteKey) private var notifyOnComplete = true
    @AppStorage(AppSettings.wishlistAutoSearchKey) private var wishlistAutoSearch = true

    @State private var username = ""
    @State private var didSeedUsername = false
    @State private var password = ""
    @State private var cleanupMessage: String?
    @State private var thumbnailCacheBytes: UInt64 = 0

    private static let speedPresetsKBps = [0, 250, 500, 1024, 2048, 5120, 10240]

    private var folderStructure: Binding<DownloadFolderStructure> {
        Binding(
            get: { DownloadFolderStructure(rawValue: folderStructureRaw) ?? .album },
            set: { folderStructureRaw = $0.rawValue }
        )
    }

    private var appVersionText: String {
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        if !buildNumber.isEmpty && !shortVersion.hasSuffix(".\(buildNumber)") {
            return "v\(shortVersion) (\(buildNumber))"
        }
        return "v\(shortVersion)"
    }

    private func speedLimitLabel(_ kbps: Int) -> String {
        if kbps <= 0 { return "Unlimited" }
        if kbps >= 1024 {
            let mb = Double(kbps) / 1024.0
            return mb == mb.rounded() ? "\(Int(mb)) MB/s" : String(format: "%.1f MB/s", mb)
        }
        return "\(kbps) KB/s"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Version") {
                    HStack {
                        Label("Seekios", systemImage: "info.circle")
                        Spacer()
                        Text(appVersionText)
                            .foregroundStyle(.secondary)
                    }
                    Link(destination: URL(string: "https://github.com/SRJW/SEEKIOS/releases")!) {
                        HStack {
                            Label("View Releases on GitHub", systemImage: "globe")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                soulseekSection

                Section {
                    LabeledContent("Listen Port") {
                        Text(soulseek.listeningPort > 0 ? "TCP \(soulseek.listeningPort)" : "Closed")
                            .foregroundStyle(soulseek.listeningPort > 0 ? .green : .secondary)
                    }
                    Stepper(value: $maxConcurrentDownloads, in: 1...16) {
                        LabeledContent("Max Concurrent Downloads", value: "\(maxConcurrentDownloads)")
                    }
                    Picker("Download Speed Limit", selection: $downloadSpeedLimitKBps) {
                        ForEach(Self.speedPresetsKBps, id: \.self) { limit in
                            Text(speedLimitLabel(limit)).tag(limit)
                        }
                    }
                    Stepper(value: $maxQueuedPerPeer, in: 1...50) {
                        LabeledContent("Max Queued per Peer", value: "\(maxQueuedPerPeer)")
                    }
                    Toggle("Auto-Retry When Peer Comes Online", isOn: $autoRetryOnPeerOnline)
                    Toggle("Auto-Clear Completed Downloads", isOn: $autoClearCompleted)
                    Toggle("Notify When Downloads Finish", isOn: $notifyOnComplete)
                    Toggle("Automatic Wishlist Search", isOn: $wishlistAutoSearch)
                } header: {
                    Text("Transfers & Automation")
                } footer: {
                    let minutes = max(1, Int(soulseek.wishlistIntervalSeconds) / 60)
                    Text("Opening a TCP listen port lets Seekios receive indirect transfers from firewalled peers (just like Nicotine+). Automatic Wishlist runs every ~\(minutes) min while connected.")
                }
                .onChange(of: maxConcurrentDownloads) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: maxQueuedPerPeer) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: downloadSpeedLimitKBps) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: autoRetryOnPeerOnline) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: wishlistAutoSearch) { _, _ in soulseek.applyClientSettings() }

                Section {
                    Toggle("Share Downloaded Files", isOn: $sharingEnabled)
                    LabeledContent("Status") {
                        Text(soulseek.sharingStatusSummary)
                            .foregroundStyle(soulseek.isEffectivelySharing ? .green : .secondary)
                    }
                    if sharingEnabled {
                        Toggle("Wi-Fi Only (Protect Cellular Data)", isOn: $shareOnWiFiOnly)
                        Toggle("Distributed Search Network", isOn: $distributedSearch)
                        Stepper(value: $maxConcurrentUploads, in: 1...8) {
                            LabeledContent("Upload Slots", value: "\(maxConcurrentUploads)")
                        }
                        Picker("Upload Speed Limit", selection: $uploadSpeedLimitKBps) {
                            ForEach(Self.speedPresetsKBps, id: \.self) { limit in
                                Text(speedLimitLabel(limit)).tag(limit)
                            }
                        }
                        Toggle("Seeding Mode (Keep Alive)", isOn: $seeding)
                    }
                } header: {
                    Text("Sharing & Privacy")
                } footer: {
                    Text("Off by default to protect your iPhone's battery, mobile data, and privacy. Because of iOS sandboxing, enabling this only ever exposes files inside Seekios's own app folders — never Photos, iCloud, or other apps.")
                }
                .onChange(of: sharingEnabled) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: shareOnWiFiOnly) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: maxConcurrentUploads) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: uploadSpeedLimitKBps) { _, _ in soulseek.applyClientSettings() }
                .onChange(of: distributedSearch) { _, _ in soulseek.applyClientSettings() }

                Section {
                    LabeledContent("Audio Files", value: "Seekios › Music")
                    LabeledContent("Videos & Other Files", value: "Seekios › Downloads")
                    Picker("Subfolder Layout", selection: folderStructure) {
                        ForEach(DownloadFolderStructure.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    Toggle("Keep Transfers Running in Background", isOn: $backgroundTransfers)
                    Toggle("Show Transfers in Dynamic Island", isOn: $transferActivity)
                    Button {
                        router.tab = .files
                        Task { @MainActor in router.showWiFiTransfer = true }
                    } label: {
                        HStack {
                            Label("Wi-Fi Transfer", systemImage: "wifi")
                            Spacer()
                            if server.isRunning {
                                Text("On").foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("App Folders & Background")
                } footer: {
                    Text("Saved inside On My iPhone › Seekios (\((DownloadFolderStructure(rawValue: folderStructureRaw) ?? .album).example)) and visible in the iOS Files app. Background keep-alive uses silent audio with Mix With Others so your external music apps keep playing normally.")
                }

                Section("Accent Colour") {
                    AccentPicker()
                }

                Section {
                    LabeledContent("Music Folder", value: "\(Formatting.bytes(files.storage.musicBytes)) (\(files.storage.audioFileCount))")
                    LabeledContent("Downloads Folder", value: "\(Formatting.bytes(files.storage.downloadsBytes)) (\(files.storage.otherFileCount))")
                    LabeledContent("Incomplete Partials", value: "\(Formatting.bytes(files.storage.incompleteBytes)) (\(files.storage.incompleteCount))")
                    LabeledContent("Thumbnail Cache", value: Formatting.bytes(thumbnailCacheBytes))
                    Button("Refresh Storage Count") {
                        files.rescan()
                        Task { thumbnailCacheBytes = await ThumbnailStore.shared.cacheBytes() }
                    }
                    Button("Clean Orphaned Partial Files") {
                        let removed = soulseek.cleanOrphanedPartials()
                        cleanupMessage = removed == 0
                            ? "No orphaned partial files found."
                            : "Removed \(removed) orphaned partial file\(removed == 1 ? "" : "s")."
                    }
                    Button("Clear Thumbnail Cache") {
                        Task {
                            await ThumbnailStore.shared.clearCache()
                            thumbnailCacheBytes = await ThumbnailStore.shared.cacheBytes()
                            cleanupMessage = "Thumbnail cache cleared."
                        }
                    }
                    if let cleanupMessage {
                        Text(cleanupMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Storage")
                }

                Section {
                    NavigationLink("Diagnostics & Logs") { DiagnosticsView() }
                    NavigationLink("Connection Log") { LogView() }
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                if !didSeedUsername {
                    didSeedUsername = true
                    username = soulseek.username
                }
                files.rescan()
            }
            .task {
                thumbnailCacheBytes = await ThumbnailStore.shared.cacheBytes()
            }
        }
    }

    private var soulseekSection: some View {
        Section {
            if soulseek.isLoggedIn {
                Label("Logged in as \(soulseek.username)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                ConnectionBanner()
            }
            if !soulseek.isLoggedIn && soulseek.hasCredentials {
                Button("Reconnect as \(soulseek.username)") {
                    soulseek.reconnectIfNeeded()
                }
                .fontWeight(.semibold)
            }
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Password", text: $password)
            Button(soulseek.isLoggedIn ? "Switch Account / Reconnect" : "Log In") {
                soulseek.logIn(username: username, password: password)
                password = ""
            }
            .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
            if soulseek.isLoggedIn {
                Button("Disconnect", role: .destructive) { soulseek.logOut() }
            }
        } header: {
            Text("Soulseek Account")
        } footer: {
            Text("Logging in with an unused username registers it. There's no password reset, so pick something you'll remember.")
        }
    }
}

struct LogView: View {
    @EnvironmentObject private var soulseek: SoulseekModel

    var body: some View {
        List(soulseek.logLines.reversed()) { entry in
            Text(entry.text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
        .navigationTitle("Connection Log")
        .navigationBarTitleDisplayMode(.inline)
    }
}
