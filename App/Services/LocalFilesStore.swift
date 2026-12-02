import Foundation
import SoulseekKit

struct StorageSummary: Equatable, Sendable {
    var audioFileCount: Int = 0
    var otherFileCount: Int = 0
    var musicBytes: UInt64 = 0
    var downloadsBytes: UInt64 = 0
    var incompleteCount: Int = 0
    var incompleteBytes: UInt64 = 0

    var totalFiles: Int { audioFileCount + otherFileCount }
    var totalBytes: UInt64 { musicBytes + downloadsBytes }
}

/// Lightweight, non-blocking index of Seekios's native iOS app folders (`Seekios/Music`,
/// `Seekios/Downloads`, and `Application Support/Incomplete`). Replaces heavy audio metadata
/// and artwork indexing with fast FileManager enumeration.
@MainActor
final class LocalFilesStore: ObservableObject {
    nonisolated static let audioExtensions: Set<String> = [
        "mp3", "flac", "m4a", "aac", "wav", "aiff", "aif", "ogg", "opus", "alac", "wma", "dsf", "dff", "ape", "wv"
    ]
    nonisolated static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "heic", "bmp", "tif", "tiff"
    ]

    let documentsRoot: URL
    let musicRoot: URL
    let downloadsRoot: URL
    let incompleteRoot: URL

    @Published private(set) var ownedFileNames: Set<String> = []
    @Published private(set) var ownedFolderNames: Set<String> = []
    @Published private(set) var storage = StorageSummary()
    @Published private(set) var shareCount = 0
    @Published private(set) var revision = 0

    var onSharesChanged: (([LocalShare]) -> Void)?
    private var scanTask: Task<Void, Never>?

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let music = docs.appendingPathComponent("Music", isDirectory: true)
        let downloads = docs.appendingPathComponent("Downloads", isDirectory: true)
        let incomplete = AppDirectories.applicationSupport.appendingPathComponent("Incomplete", isDirectory: true)

        try? FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)

        self.documentsRoot = docs
        self.musicRoot = music
        self.downloadsRoot = downloads
        self.incompleteRoot = incomplete
    }

    func ownsFile(named filename: String) -> Bool {
        ownedFileNames.contains(filename.lowercased())
    }

    func ownsFolder(named folderName: String) -> Bool {
        guard !folderName.isEmpty else { return false }
        return ownedFolderNames.contains(folderName.lowercased())
    }

    func rescan() {
        scanTask?.cancel()
        let musicDir = musicRoot
        let downloadsDir = downloadsRoot
        let incompleteDir = incompleteRoot

        scanTask = Task.detached(priority: .utility) {
            let result = Self.performScan(
                musicDir: musicDir,
                downloadsDir: downloadsDir,
                incompleteDir: incompleteDir
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.ownedFileNames = result.fileNames
                self.ownedFolderNames = result.folderNames
                self.storage = result.summary
                self.shareCount = result.shares.count
                self.revision += 1
                self.onSharesChanged?(result.shares)
            }
        }
    }

    /// Removes a file or folder inside Seekios's Documents directory.
    @discardableResult
    func deleteItem(at url: URL) -> Bool {
        guard url.isContained(in: documentsRoot) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            rescan()
            return true
        } catch {
            Diagnostics.shared.log("Delete failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "files")
            return false
        }
    }

    /// Removes `.part` files in `Incomplete` that are not referenced by any active/paused download.
    func clearOrphanPartials(activePartialNames: Set<String>) -> Int {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: incompleteRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var removed = 0
        for file in contents where !activePartialNames.contains(file.lastPathComponent) {
            if (try? fm.removeItem(at: file)) != nil {
                removed += 1
            }
        }
        if removed > 0 {
            rescan()
        }
        return removed
    }

    /// Copies externally opened files (Open In / Files app) into Seekios/Music or Seekios/Downloads.
    func importItems(_ urls: [URL]) async -> Int {
        let musicDir = musicRoot
        let downloadsDir = downloadsRoot
        let imported = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var count = 0
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let ext = url.pathExtension.lowercased()
                let baseDir = Self.audioExtensions.contains(ext) ? musicDir : downloadsDir
                let target = Self.uniqueDestination(in: baseDir, filename: url.lastPathComponent)
                if (try? fm.copyItem(at: url, to: target)) != nil {
                    count += 1
                }
            }
            return count
        }.value

        if imported > 0 {
            rescan()
        }
        return imported
    }

    private nonisolated static func uniqueDestination(in folder: URL, filename: String) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            candidate = folder.appendingPathComponent(name)
            n += 1
        }
        return candidate
    }

    private struct ScanResult: Sendable {
        var fileNames: Set<String>
        var folderNames: Set<String>
        var shares: [LocalShare]
        var summary: StorageSummary
    }

    private nonisolated static func performScan(
        musicDir: URL,
        downloadsDir: URL,
        incompleteDir: URL
    ) -> ScanResult {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]

        var fileNames = Set<String>()
        var folderNames = Set<String>()
        var shares: [LocalShare] = []
        var summary = StorageSummary()

        func walk(root: URL, sharePrefix: String, isMusicRoot: Bool) {
            let canonicalRoot = root.canonicalPath
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) else { return }

            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: keys) else { continue }
                if values.isDirectory == true {
                    folderNames.insert(url.lastPathComponent.lowercased())
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let size = UInt64(max(0, values.fileSize ?? 0))
                let name = url.lastPathComponent
                let ext = url.pathExtension.lowercased()
                fileNames.insert(name.lowercased())

                if isMusicRoot {
                    summary.musicBytes += size
                } else {
                    summary.downloadsBytes += size
                }
                if audioExtensions.contains(ext) {
                    summary.audioFileCount += 1
                } else {
                    summary.otherFileCount += 1
                }

                // Build virtual Soulseek path for optional opt-in sharing.
                let fullPath = url.canonicalPath
                if fullPath.hasPrefix(canonicalRoot + "/") {
                    let rel = String(fullPath.dropFirst(canonicalRoot.count + 1))
                    let virtualPath = sharePrefix + "\\" + rel.replacingOccurrences(of: "/", with: "\\")
                    shares.append(LocalShare(virtualPath: virtualPath, url: url, size: size))
                }
            }
        }

        walk(root: musicDir, sharePrefix: "Music", isMusicRoot: true)
        walk(root: downloadsDir, sharePrefix: "Downloads", isMusicRoot: false)

        if let partials = try? fm.contentsOfDirectory(
            at: incompleteDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for part in partials {
                guard let values = try? part.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true else { continue }
                summary.incompleteCount += 1
                summary.incompleteBytes += UInt64(max(0, values.fileSize ?? 0))
            }
        }

        return ScanResult(fileNames: fileNames, folderNames: folderNames, shares: shares, summary: summary)
    }
}
