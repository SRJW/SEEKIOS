import SwiftUI

/// Native iOS file manager for Seekios's app folders (`Seekios › Music` and `Seekios › Downloads`),
/// with instant search, built-in video playback, QuickLook preview, Share to external players
/// (Apple Music, Foobar, VLC, Files), orphan `.part` cleanup, and 1-tap Wi-Fi Transfer.
struct FilesView: View {
    enum FolderScope: String, CaseIterable, Identifiable {
        case music = "Music"
        case downloads = "Downloads"
        var id: String { rawValue }
    }

    @EnvironmentObject private var files: LocalFilesStore
    @EnvironmentObject private var soulseek: SoulseekModel
    @EnvironmentObject private var router: AppRouter

    @State private var scope: FolderScope = .music
    @State private var searchText = ""
    @State private var cleanedOrphansMessage: String?

    private var currentRoot: URL {
        scope == .music ? files.musicRoot : files.downloadsRoot
    }

    var body: some View {
        NavigationStack {
            LocalDirectoryContentView(
                directory: currentRoot,
                rootTitle: "Files",
                scope: $scope,
                searchText: $searchText,
                isRoot: true,
                onCleanOrphans: {
                    let count = soulseek.cleanOrphanedPartials()
                    cleanedOrphansMessage = count == 0
                        ? "No orphaned partial files found."
                        : "Removed \(count) orphaned .part file\(count == 1 ? "" : "s")."
                }
            )
            .navigationTitle("Files")
            .searchable(text: $searchText, prompt: "Filter files and folders")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        router.showWiFiTransfer = true
                    } label: {
                        Label("Wi-Fi Transfer", systemImage: "wifi")
                    }
                }
            }
            .sheet(isPresented: $router.showWiFiTransfer) {
                WiFiTransferView()
            }
            .alert(
                cleanedOrphansMessage ?? "",
                isPresented: Binding(
                    get: { cleanedOrphansMessage != nil },
                    set: { if !$0 { cleanedOrphansMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}

private struct LocalEntry: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: UInt64
    let modified: Date
    let childCount: Int
    var id: String { url.path }
}

struct LocalDirectoryContentView: View {
    let directory: URL
    let rootTitle: String
    @Binding var scope: FilesView.FolderScope
    @Binding var searchText: String
    let isRoot: Bool
    var onCleanOrphans: (() -> Void)? = nil

    @EnvironmentObject private var files: LocalFilesStore
    @State private var entries: [LocalEntry] = []
    @State private var previewURL: URL?
    @State private var videoPlayback: VideoPlaybackItem?
    @State private var deleteTarget: LocalEntry?

    private var filteredEntries: [LocalEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        List {
            if isRoot {
                Section {
                    Picker("Folder", selection: $scope) {
                        ForEach(FilesView.FolderScope.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                Section {
                    HStack(spacing: 16) {
                        storageStat(
                            title: "Music",
                            value: Formatting.bytes(files.storage.musicBytes),
                            subtitle: "\(files.storage.audioFileCount) audio",
                            icon: "music.note",
                            tint: .pink
                        )
                        Divider()
                        storageStat(
                            title: "Downloads",
                            value: Formatting.bytes(files.storage.downloadsBytes),
                            subtitle: "\(files.storage.otherFileCount) files",
                            icon: "arrow.down.circle",
                            tint: .blue
                        )
                    }
                    .padding(.vertical, 4)

                    if files.storage.incompleteCount > 0 {
                        HStack {
                            Label(
                                "\(files.storage.incompleteCount) partial (.part) · \(Formatting.bytes(files.storage.incompleteBytes))",
                                systemImage: "doc.badge.clock"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Spacer()
                            if let onCleanOrphans {
                                Button("Clean Orphans") { onCleanOrphans() }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                            }
                        }
                    }
                } footer: {
                    Text("Visible in the iOS Files app under On My iPhone › Seekios › \(scope.rawValue).")
                }
            }

            if filteredEntries.isEmpty {
                Section {
                    EmptyStateView(
                        title: entries.isEmpty ? "Folder Is Empty" : "No Matching Files",
                        message: entries.isEmpty
                            ? "Completed \(scope == .music ? "audio" : "video and file") downloads appear here automatically."
                            : "Try a different filter term.",
                        systemImage: scope == .music ? "music.note.list" : "folder"
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section(isRoot ? "Seekios › \(scope.rawValue) (\(filteredEntries.count))" : "\(filteredEntries.count) item\(filteredEntries.count == 1 ? "" : "s")") {
                    ForEach(filteredEntries) { entry in
                        if entry.isDirectory {
                            NavigationLink {
                                LocalDirectoryContentView(
                                    directory: entry.url,
                                    rootTitle: entry.name,
                                    scope: $scope,
                                    searchText: .constant(""),
                                    isRoot: false
                                )
                                .navigationTitle(entry.name)
                                .navigationBarTitleDisplayMode(.inline)
                            } label: {
                                directoryRow(entry)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteTarget = entry
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        } else {
                            fileRow(entry)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        deleteTarget = entry
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .onAppear { reload() }
        .onChange(of: scope) { _, _ in reload() }
        .onChange(of: files.revision) { _, _ in reload() }
        .refreshable {
            files.rescan()
            reload()
        }
        .fullScreenCover(item: $videoPlayback) { item in
            VideoPlayerSheet(url: item.url)
        }
        .fullScreenCover(isPresented: Binding(get: { previewURL != nil }, set: { if !$0 { previewURL = nil } })) {
            if let url = previewURL {
                QuickLookPreview(url: url)
                    .ignoresSafeArea()
            }
        }
        .confirmationDialog(
            "Delete \"\(deleteTarget?.name ?? "")\"?",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete from iPhone", role: .destructive) {
                if let entry = deleteTarget {
                    files.deleteItem(at: entry.url)
                    deleteTarget = nil
                    reload()
                }
            }
        } message: {
            Text("This permanently removes the file or folder from Seekios.")
        }
    }

    private func storageStat(title: String, value: String, subtitle: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func directoryRow(_ entry: LocalEntry) -> some View {
        let kind: ThumbnailMediaKind = scope == .music ? .audio : .video
        let q = ThumbnailQueryBuilder.query(forFilename: entry.name, folderName: "", isVideo: kind == .video)
        let thumbSource: ThumbnailSource? = q.isEmpty ? nil : .remoteMedia(query: q, fallbackQuery: "", kind: kind)
        return HStack(spacing: 12) {
            ThumbnailView(
                source: thumbSource,
                placeholderLabel: entry.name,
                extensionHint: "",
                size: 44,
                cornerRadius: 8
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                Text("\(entry.childCount) item\(entry.childCount == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fileRow(_ entry: LocalEntry) -> some View {
        let ext = entry.url.pathExtension.lowercased()
        let isVideo = VideoFileSupport.isVideoExtension(ext)
        let isAudio = LocalFilesStore.audioExtensions.contains(ext)
        let isImage = LocalFilesStore.imageExtensions.contains(ext)
        let thumbSource: ThumbnailSource? = (isVideo || isAudio || isImage)
            ? .localFile(
                url: entry.url,
                fallbackQuery: (isAudio || isVideo)
                    ? ThumbnailQueryBuilder.query(forFilename: entry.name, folderName: directory.lastPathComponent, isVideo: isVideo)
                    : nil,
                fallbackKind: isVideo ? .video : .audio
            )
            : nil

        return HStack(spacing: 12) {
            Button {
                if isVideo {
                    videoPlayback = VideoPlaybackItem(url: entry.url)
                } else {
                    previewURL = entry.url
                }
            } label: {
                HStack(spacing: 12) {
                    ThumbnailView(
                        source: thumbSource,
                        placeholderLabel: entry.name,
                        extensionHint: ext,
                        size: 44,
                        cornerRadius: 8,
                        showVideoPlayBadge: isVideo
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(Formatting.bytes(entry.size))
                            if isVideo {
                                Text("· Tap to play video")
                                    .foregroundStyle(.tint)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ShareLink(item: entry.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
        }
        .contextMenu {
            if isVideo {
                Button {
                    videoPlayback = VideoPlaybackItem(url: entry.url)
                } label: {
                    Label("Play Video", systemImage: "play.circle")
                }
            }
            Button {
                previewURL = entry.url
            } label: {
                Label("Quick Look Preview", systemImage: "eye")
            }
            ShareLink(item: entry.url) {
                Label("Share / Open in App…", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                deleteTarget = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func reload() {
        let dir = directory
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) else {
                await MainActor.run { entries = [] }
                return
            }

            let mapped: [LocalEntry] = urls.compactMap { url in
                guard let vals = try? url.resourceValues(forKeys: keys) else { return nil }
                let isDir = vals.isDirectory ?? false
                let size = UInt64(max(0, vals.fileSize ?? 0))
                let modified = vals.contentModificationDate ?? .distantPast
                let count = isDir ? ((try? fm.contentsOfDirectory(atPath: url.path).count) ?? 0) : 0
                return LocalEntry(
                    url: url,
                    name: url.lastPathComponent,
                    isDirectory: isDir,
                    size: size,
                    modified: modified,
                    childCount: count
                )
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }

            await MainActor.run {
                entries = mapped
            }
        }
    }
}
