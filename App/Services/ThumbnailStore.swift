import AVFoundation
import Foundation
import ImageIO
import SoulseekKit
import SwiftVLC
import UIKit

/// Identifies what kind of thumbnail to render for a Search result, Transfer item, or Local file.
enum ThumbnailSource: Hashable, Sendable {
    case remoteAlbum(query: String)
    case localFile(url: URL, fallbackQuery: String?)

    var cacheKey: String {
        switch self {
        case let .remoteAlbum(query):
            return "remote|\(query.lowercased())"
        case let .localFile(url, fallbackQuery):
            return "local|\(url.path)|\(fallbackQuery?.lowercased() ?? "")"
        }
    }
}

/// Cleans Soulseek folder/file names into accurate cover lookup queries (e.g. "Artist - Album [FLAC 24bit]" -> "Artist Album").
enum ThumbnailQueryBuilder {
    private static let noisePatterns: [String] = [
        #"\[[^\]]*\]"#,
        #"\((?:19|20)\d{2}[^)]*\)"#,
        #"\((?:flac|mp3|wav|alac|aac|ogg|opus|web|cd|vinyl|lp|ep|deluxe|remaster(?:ed)?|24[\s\-]?bit|16[\s\-]?bit|320|v0|cbr|vbr)[^)]*\)"#,
        #"\b(?:flac|mp3|wav|aiff|alac|aac|m4a|ogg|opus|320\s?kbps|320k|256k|192k|v0|v2|24bit|16bit|24-96|24-48|24-44\.1|16-44\.1|web[\-\s]?dl|webrip|cdrip|vinyl|lossless|hi[\-\s]?res|disc\s?\d+|cd\s?\d+)\b"#,
    ]

    private static let genericFolders: Set<String> = [
        "music", "downloads", "complete", "completed", "soulseek", "shared", "audio",
        "flac", "mp3", "albums", "lossless", "misc", "unsorted", "new", "cd1", "cd2", "disc 1", "disc 2"
    ]

    static func query(forFolderPath path: String) -> String {
        let parts = path
            .split(whereSeparator: { $0 == "\\" || $0 == "/" })
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("@@") }

        guard !parts.isEmpty else { return "" }
        let leaf = clean(parts[parts.count - 1])
        let parent = parts.count >= 2 ? clean(parts[parts.count - 2]) : ""

        if !parent.isEmpty,
           !genericFolders.contains(parent.lowercased()),
           parent.count >= 2,
           !leaf.lowercased().contains(parent.lowercased()) {
            return "\(parent) \(leaf)".trimmingCharacters(in: .whitespaces)
        }
        return leaf
    }

    static func query(forFilename filename: String, folderName: String) -> String {
        let cleanedFolder = clean(folderName)
        if !cleanedFolder.isEmpty, !genericFolders.contains(cleanedFolder.lowercased()), cleanedFolder.count >= 3 {
            return cleanedFolder
        }
        let stem = (filename as NSString).deletingPathExtension
        let withoutTrackNum = stem.replacingOccurrences(of: #"^\d{1,3}[\s._\-]+"#, with: "", options: .regularExpression)
        return clean(withoutTrackNum)
    }

    private static func clean(_ raw: String) -> String {
        var text = raw
        for pattern in noisePatterns {
            text = text.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        text = text
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: #"^\s*(?:19|20)\d{2}\s*[\-–—]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*[\-–—]+\s*"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text
    }
}

/// Fast, memory-safe thumbnail cache covering:
/// 1. Remote album art for Search & active/queued audio Transfers (iTunes Search API + disk cache).
/// 2. Local video frame thumbnails (AVFoundation for MP4/MOV + SwiftVLC for MKV/AVI/WebM/FLV).
/// 3. Local image downsampling & embedded/sibling audio cover art.
actor ThumbnailStore {
    static let shared = ThumbnailStore()

    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var negativeCache = Set<String>()
    private var activeRemoteLookups = 0
    private var remoteWaiters: [CheckedContinuation<Void, Never>] = []
    private let maxConcurrentRemote = 4
    private let cacheDir: URL

    private init() {
        memory.countLimit = 300
        memory.totalCostLimit = 40 * 1024 * 1024  // 40 MB RAM cap
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheDir = dir
    }

    func image(for source: ThumbnailSource, maxPixel: Int = 180) async -> UIImage? {
        let key = source.cacheKey
        if let cached = memory.object(forKey: key as NSString) {
            return cached
        }
        if negativeCache.contains(key) {
            return nil
        }
        if let existing = inFlight[key] {
            return await existing.value
        }

        let task = Task<UIImage?, Never> {
            await self.load(source: source, key: key, maxPixel: maxPixel)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    func cacheBytes() -> UInt64 {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for url in urls {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += UInt64(max(0, size))
            }
        }
        return total
    }

    func clearCache() {
        memory.removeAllObjects()
        negativeCache.removeAll()
        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
            for url in urls { try? fm.removeItem(at: url) }
        }
    }

    // MARK: - Loading Pipeline

    private func load(source: ThumbnailSource, key: String, maxPixel: Int) async -> UIImage? {
        let diskFile = cacheDir.appendingPathComponent(MD5.hex(key) + ".jpg")

        if let diskData = try? Data(contentsOf: diskFile),
           let img = Self.downsample(data: diskData, maxPixel: maxPixel) {
            storeInMemory(img, forKey: key)
            return img
        }

        let fetchedData: Data?
        switch source {
        case let .remoteAlbum(query):
            fetchedData = await fetchRemoteAlbumArtwork(query: query)
        case let .localFile(url, fallbackQuery):
            fetchedData = await extractLocalThumbnail(url: url, fallbackQuery: fallbackQuery, maxPixel: maxPixel)
        }

        guard let data = fetchedData,
              let img = Self.downsample(data: data, maxPixel: maxPixel) ?? UIImage(data: data) else {
            negativeCache.insert(key)
            return nil
        }

        if let jpeg = img.jpegData(compressionQuality: 0.82) {
            try? jpeg.write(to: diskFile, options: .atomic)
        }
        storeInMemory(img, forKey: key)
        return img
    }

    private func storeInMemory(_ image: UIImage, forKey key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: key as NSString, cost: max(cost, 1))
    }

    // MARK: - Local File Thumbnails (Video / Image / Audio)

    private func extractLocalThumbnail(url: URL, fallbackQuery: String?, maxPixel: Int) async -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            if let fallbackQuery, !fallbackQuery.isEmpty {
                return await fetchRemoteAlbumArtwork(query: fallbackQuery)
            }
            return nil
        }

        let ext = url.pathExtension.lowercased()

        // 1. Local Image
        if LocalFilesStore.imageExtensions.contains(ext) {
            return try? Data(contentsOf: url)
        }

        // 2. Local Video (native AVFoundation first for MP4/MOV/M4V, SwiftVLC for MKV/AVI/WebM/FLV & fallback)
        if VideoFileSupport.isVideoExtension(ext) {
            if ["mp4", "mov", "m4v", "3gp"].contains(ext),
               let avData = await generateAVVideoThumbnail(url: url, maxPixel: maxPixel) {
                return avData
            }
            if let vlcData = await generateVLCVideoThumbnail(url: url, width: max(maxPixel, 240)) {
                return vlcData
            }
            return await generateAVVideoThumbnail(url: url, maxPixel: maxPixel)
        }

        // 3. Local Audio (embedded artwork -> sibling cover image -> remote fallback)
        if LocalFilesStore.audioExtensions.contains(ext) {
            if let embedded = await extractEmbeddedAudioArtwork(url: url) {
                return embedded
            }
            if let sibling = findSiblingCoverImage(nextTo: url) {
                return sibling
            }
            if let fallbackQuery, !fallbackQuery.isEmpty {
                return await fetchRemoteAlbumArtwork(query: fallbackQuery)
            }
        }

        return nil
    }

    private func generateAVVideoThumbnail(url: URL, maxPixel: Int) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel * 2, height: maxPixel * 2)

        let targetTime: CMTime
        if let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 2 {
            let sampleSec = min(max(duration.seconds * 0.12, 1.5), 15.0)
            targetTime = CMTime(seconds: sampleSec, preferredTimescale: 600)
        } else {
            targetTime = CMTime(seconds: 0.5, preferredTimescale: 600)
        }

        return await withCheckedContinuation { cont in
            generator.generateCGImageAsynchronously(for: targetTime) { cgImage, _, _ in
                if let cgImage {
                    let img = UIImage(cgImage: cgImage)
                    cont.resume(returning: img.jpegData(compressionQuality: 0.82))
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func generateVLCVideoThumbnail(url: URL, width: Int) async -> Data? {
        guard let media = try? Media(url: url) else { return nil }
        if let png = try? await media.thumbnail(
            at: .seconds(5),
            width: width,
            height: 0,
            crop: false,
            seekMode: .fast,
            timeout: .seconds(5)
        ), !png.isEmpty {
            return png
        }
        // Fallback near start for short clips (< 5 seconds).
        if let png = try? await media.thumbnail(
            at: .milliseconds(500),
            width: width,
            height: 0,
            crop: false,
            seekMode: .fast,
            timeout: .seconds(4)
        ), !png.isEmpty {
            return png
        }
        return nil
    }

    private func extractEmbeddedAudioArtwork(url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        for item in metadata where item.commonKey == .commonKeyArtwork {
            if let data = try? await item.load(.dataValue), !data.isEmpty {
                return data
            }
        }
        return nil
    }

    private func findSiblingCoverImage(nextTo fileURL: URL) -> Data? {
        let folder = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let preferred = ["cover", "folder", "front", "album", "artwork"]
        let images = items.filter { LocalFilesStore.imageExtensions.contains($0.pathExtension.lowercased()) }
        for name in preferred {
            if let match = images.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased() == name }),
               let data = try? Data(contentsOf: match) {
                return data
            }
        }
        if let first = images.first, let data = try? Data(contentsOf: first) {
            return data
        }
        return nil
    }

    // MARK: - Remote Album Cover Lookup (iTunes Search API, Concurrency-Throttled)

    private func acquireRemoteSlot() async {
        if activeRemoteLookups < maxConcurrentRemote {
            activeRemoteLookups += 1
            return
        }
        await withCheckedContinuation { cont in
            remoteWaiters.append(cont)
        }
    }

    private func releaseRemoteSlot() {
        if !remoteWaiters.isEmpty {
            let next = remoteWaiters.removeFirst()
            next.resume()
        } else {
            activeRemoteLookups = max(0, activeRemoteLookups - 1)
        }
    }

    private func fetchRemoteAlbumArtwork(query: String) async -> Data? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }

        await acquireRemoteSlot()
        defer { releaseRemoteSlot() }

        guard !Task.isCancelled else { return nil }

        struct ITunesResponse: Decodable {
            struct Result: Decodable {
                let artworkUrl100: String?
            }
            let results: [Result]
        }

        for entity in ["album", "song"] {
            var comps = URLComponents(string: "https://itunes.apple.com/search")
            comps?.queryItems = [
                URLQueryItem(name: "term", value: trimmed),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: entity),
                URLQueryItem(name: "limit", value: "1"),
            ]
            guard let searchURL = comps?.url else { continue }
            var req = URLRequest(url: searchURL)
            req.timeoutInterval = 8

            guard let (data, response) = try? await URLSession.shared.data(for: req),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let decoded = try? JSONDecoder().decode(ITunesResponse.self, from: data),
                  let art100 = decoded.results.first?.artworkUrl100 else {
                continue
            }

            let hiRes = art100.replacingOccurrences(of: "100x100bb", with: "300x300bb")
            guard let imgURL = URL(string: hiRes) ?? URL(string: art100) else { continue }
            var imgReq = URLRequest(url: imgURL)
            imgReq.timeoutInterval = 8
            if let (imgData, imgResp) = try? await URLSession.shared.data(for: imgReq),
               let imgHTTP = imgResp as? HTTPURLResponse,
               (200..<300).contains(imgHTTP.statusCode),
               !imgData.isEmpty {
                return imgData
            }
        }
        return nil
    }

    // MARK: - Fast ImageIO Downsampling

    private nonisolated static func downsample(data: Data, maxPixel: Int) -> UIImage? {
        let cfData = data as CFData
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(cfData, sourceOpts) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 64),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
