import AVFoundation
import Foundation
import ImageIO
import SoulseekKit
import SwiftVLC
import UIKit

enum ThumbnailMediaKind: String, Hashable, Sendable {
    case audio
    case video
}

/// Identifies what kind of thumbnail to render for a Search result, Transfer item, or Local file.
enum ThumbnailSource: Hashable, Sendable {
    case remoteMedia(query: String, fallbackQuery: String, kind: ThumbnailMediaKind)
    case localFile(url: URL, fallbackQuery: String?, fallbackKind: ThumbnailMediaKind)

    var cacheKey: String {
        switch self {
        case let .remoteMedia(query, fallback, kind):
            return "remote|\(kind.rawValue)|\(query.lowercased())|\(fallback.lowercased())"
        case let .localFile(url, fallbackQuery, fallbackKind):
            return "local|\(url.path)|\(fallbackKind.rawValue)|\(fallbackQuery?.lowercased() ?? "")"
        }
    }
}

/// Cleans Soulseek folder/file names into accurate cover/poster lookup queries for music AND video.
enum ThumbnailQueryBuilder {
    private static let discRegex = try! NSRegularExpression(
        pattern: #"^(?:cd|disc|disk|season|s)\s*\d+$"#,
        options: [.caseInsensitive]
    )

    private static let bracketRegexes: [NSRegularExpression] = [
        #"\[[^\]]*\]"#,
        #"\([^)]*\)"#,
        #"\{[^}]*\}"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let releaseJunkRegex = try! NSRegularExpression(
        pattern: #"\b(?:flac|mp3|wav|aiff|alac|aac|m4a|ogg|opus|320\s?kbps|320k|256k|192k|v0|v2|vbr|cbr|24[\s\-]?bit|16[\s\-]?bit|24-\d+|16-44(?:\.1)?|hi[\-\s]?res|lossless|remaster(?:ed)?|deluxe(?:\s+edition)?|vinyl|cdrip|web[\-\s]?dl|webrip|bluray|bdrip|brrip|dvdrip|hdrip|remux|proper|repack|1080p|2160p|720p|480p|4k|uhd|hdr10\+?|hdr|dv|dovi|x264|x265|h\.?264|h\.?265|hevc|av1|avc|xvid|divx|10bit|8bit|ddp?5\.?1|aac2\.?0|dts(?:\-?hd)?|truehd|atmos|multi|dual|subbed|dubbed|mkv|mp4|avi|s\d{1,2}e\d{1,3}|e\d{1,3}|(?:19|20)\d{2})\b"#,
        options: [.caseInsensitive]
    )

    private static let genericFolders: Set<String> = [
        "music", "musique", "musica", "downloads", "download", "complete", "completed",
        "soulseek", "shared", "share", "audio", "video", "videos", "movies", "films",
        "peliculas", "series", "tv", "shows", "anime", "flac", "mp3", "albums",
        "lossless", "misc", "unsorted", "new", "incoming", "public", "files", "media"
    ]

    /// Returns `(primaryQuery, fallbackSearchQuery)` for a Soulseek folder result.
    static func queries(forFolderPath path: String, fallbackSearch: String, isVideo: Bool) -> (primary: String, fallback: String) {
        var parts = path
            .split(whereSeparator: { $0 == "\\" || $0 == "/" })
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("@@") }

        if let last = parts.last,
           discRegex.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)) != nil,
           parts.count > 1 {
            parts.removeLast()
        }

        let cleanFallback = clean(fallbackSearch)
        guard !parts.isEmpty else { return (cleanFallback, cleanFallback) }

        let rawLeaf = parts[parts.count - 1]
        let leaf = clean(rawLeaf)

        // Videos: movie/episode folder or filename itself is the best title; parent is usually "Movies"/"Series".
        if isVideo {
            if !leaf.isEmpty && !genericFolders.contains(leaf.lowercased()) {
                return (leaf, cleanFallback)
            }
            return (cleanFallback, leaf)
        }

        // Audio: if leaf already contains "Artist - Album", keep it standalone without prepending parent.
        if rawLeaf.contains(" - ") || rawLeaf.contains(" – ") || parts.count < 2 {
            let resolved = leaf.isEmpty ? cleanFallback : leaf
            return (resolved, cleanFallback)
        }

        let parent = clean(parts[parts.count - 2])
        if !parent.isEmpty,
           !genericFolders.contains(parent.lowercased()),
           parent.count >= 2,
           !leaf.lowercased().contains(parent.lowercased()) {
            let combined = "\(parent) \(leaf)".trimmingCharacters(in: .whitespaces)
            return (combined, leaf.isEmpty ? cleanFallback : leaf)
        }

        let resolved = leaf.isEmpty ? cleanFallback : leaf
        return (resolved, cleanFallback)
    }

    static func query(forFolderPath path: String) -> String {
        queries(forFolderPath: path, fallbackSearch: "", isVideo: false).primary
    }

    static func query(forFilename filename: String, folderName: String, isVideo: Bool = false) -> String {
        let stem = (filename as NSString).deletingPathExtension
        let withoutTrackNum = stem.replacingOccurrences(of: #"^\d{1,3}[\s._\-]+"#, with: "", options: .regularExpression)
        let cleanedStem = clean(withoutTrackNum)
        if isVideo, !cleanedStem.isEmpty {
            return cleanedStem
        }
        let cleanedFolder = clean(folderName)
        if !cleanedFolder.isEmpty, !genericFolders.contains(cleanedFolder.lowercased()), cleanedFolder.count >= 3 {
            return cleanedFolder
        }
        return cleanedStem
    }

    static func clean(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")

        for regex in bracketRegexes {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        }
        let junkRange = NSRange(text.startIndex..., in: text)
        text = releaseJunkRegex.stringByReplacingMatches(in: text, range: junkRange, withTemplate: " ")

        text = text
            .replacingOccurrences(of: #"\s*[\-–—]+\s*"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-.–_")))
        return text
    }
}

/// Fast, rate-limit-safe thumbnail cache covering:
/// 1. Remote artwork for Search & active/queued Transfers (Audio albums/songs + Video movies/TV via iTunes Search API,
///    strictly paced at >= 0.85s between requests so Apple never HTTP-403/429 blocks bursts).
/// 2. Local video frame thumbnails (AVFoundation for MP4/MOV + SwiftVLC for MKV/AVI/WebM/FLV).
/// 3. Local image downsampling & embedded/sibling audio cover art.
actor ThumbnailStore {
    static let shared = ThumbnailStore()

    private enum LookupOutcome {
        case found(Data)
        case notFound
        case transientFailure
    }

    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var negativeCache = Set<String>()
    private var remoteWaiters: [CheckedContinuation<Void, Never>] = []
    private var isRemoteWorkerRunning = false
    private var lastRemoteRequestAt = Date.distantPast
    private let remoteMinSpacing: TimeInterval = 0.85
    private let cacheDir: URL

    private init() {
        memory.countLimit = 350
        memory.totalCostLimit = 45 * 1024 * 1024  // 45 MB RAM cap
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

        // Detached / unstructured worker so SwiftUI row scroll cancellation doesn't poison inFlight
        // or permanently mark cancelled rows as missing.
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

        let outcome: LookupOutcome
        switch source {
        case let .remoteMedia(query, fallbackQuery, kind):
            outcome = await fetchRemoteArtworkWithFallback(primary: query, fallback: fallbackQuery, kind: kind)
        case let .localFile(url, fallbackQuery, fallbackKind):
            outcome = await extractLocalThumbnail(url: url, fallbackQuery: fallbackQuery, fallbackKind: fallbackKind, maxPixel: maxPixel)
        }

        switch outcome {
        case let .found(data):
            guard let img = Self.downsample(data: data, maxPixel: maxPixel) ?? UIImage(data: data) else {
                negativeCache.insert(key)
                return nil
            }
            if let jpeg = img.jpegData(compressionQuality: 0.84) {
                try? jpeg.write(to: diskFile, options: .atomic)
            }
            storeInMemory(img, forKey: key)
            return img

        case .notFound:
            // Genuine HTTP 200 empty match -> remember so we don't repeat useless queries.
            negativeCache.insert(key)
            return nil

        case .transientFailure:
            // Network timeout / rate limit -> NEVER poison negativeCache so next scroll retries cleanly!
            return nil
        }
    }

    private func storeInMemory(_ image: UIImage, forKey key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: key as NSString, cost: max(cost, 1))
    }

    // MARK: - Local File Thumbnails (Video / Image / Audio)

    private func extractLocalThumbnail(
        url: URL,
        fallbackQuery: String?,
        fallbackKind: ThumbnailMediaKind,
        maxPixel: Int
    ) async -> LookupOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else {
            if let fallbackQuery, !fallbackQuery.isEmpty {
                return await fetchRemoteArtworkWithFallback(primary: fallbackQuery, fallback: "", kind: fallbackKind)
            }
            return .transientFailure
        }

        let ext = url.pathExtension.lowercased()

        if LocalFilesStore.imageExtensions.contains(ext) {
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return .found(data)
            }
            return .notFound
        }

        if VideoFileSupport.isVideoExtension(ext) {
            if ["mp4", "mov", "m4v", "3gp"].contains(ext),
               let avData = await generateAVVideoThumbnail(url: url, maxPixel: maxPixel) {
                return .found(avData)
            }
            if let vlcData = await generateVLCVideoThumbnail(url: url, width: max(maxPixel, 240)) {
                return .found(vlcData)
            }
            if let avData = await generateAVVideoThumbnail(url: url, maxPixel: maxPixel) {
                return .found(avData)
            }
            return .notFound
        }

        if LocalFilesStore.audioExtensions.contains(ext) {
            if let embedded = await extractEmbeddedAudioArtwork(url: url) {
                return .found(embedded)
            }
            if let sibling = findSiblingCoverImage(nextTo: url) {
                return .found(sibling)
            }
            if let fallbackQuery, !fallbackQuery.isEmpty {
                return await fetchRemoteArtworkWithFallback(primary: fallbackQuery, fallback: "", kind: .audio)
            }
        }

        return .notFound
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
                    cont.resume(returning: img.jpegData(compressionQuality: 0.84))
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

        let preferred = ["cover", "folder", "front", "album", "artwork", "poster"]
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

    // MARK: - Paced Remote Artwork Lookup (Music + Movies/TV via iTunes Search API)

    private func acquirePacedRemoteTurn() async {
        if isRemoteWorkerRunning {
            await withCheckedContinuation { cont in
                remoteWaiters.append(cont)
            }
        } else {
            isRemoteWorkerRunning = true
        }

        let elapsed = Date().timeIntervalSince(lastRemoteRequestAt)
        if elapsed < remoteMinSpacing {
            let waitNs = UInt64((remoteMinSpacing - elapsed) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: waitNs)
        }
        lastRemoteRequestAt = Date()
    }

    private func releasePacedRemoteTurn() {
        if !remoteWaiters.isEmpty {
            let next = remoteWaiters.removeFirst()
            next.resume()
        } else {
            isRemoteWorkerRunning = false
        }
    }

    private func fetchRemoteArtworkWithFallback(
        primary: String,
        fallback: String,
        kind: ThumbnailMediaKind
    ) async -> LookupOutcome {
        var candidates: [String] = []
        let p = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.count >= 2 { candidates.append(p) }
        if f.count >= 2 && f.caseInsensitiveCompare(p) != .orderedSame {
            candidates.append(f)
        }
        guard !candidates.isEmpty else { return .notFound }

        var sawTransientError = false
        for candidate in candidates {
            let outcome = await queryITunesArtwork(term: candidate, kind: kind)
            switch outcome {
            case .found:
                return outcome
            case .notFound:
                continue
            case .transientFailure:
                sawTransientError = true
            }
        }
        return sawTransientError ? .transientFailure : .notFound
    }

    private func queryITunesArtwork(term: String, kind: ThumbnailMediaKind) async -> LookupOutcome {
        struct ITunesResponse: Decodable {
            struct Result: Decodable {
                let artworkUrl100: String?
            }
            let results: [Result]
        }

        let searchSpecs: [(media: String, entity: String)] = switch kind {
        case .audio:
            [("music", "album"), ("music", "song")]
        case .video:
            [("movie", "movie"), ("tvShow", "tvSeason"), ("musicVideo", "musicVideo")]
        }

        var hadNetworkSuccess = false
        for spec in searchSpecs {
            await acquirePacedRemoteTurn()
            let queryResult: Result<(Data, URLResponse), Error>
            do {
                var comps = URLComponents(string: "https://itunes.apple.com/search")
                comps?.queryItems = [
                    URLQueryItem(name: "term", value: term),
                    URLQueryItem(name: "media", value: spec.media),
                    URLQueryItem(name: "entity", value: spec.entity),
                    URLQueryItem(name: "limit", value: "3"),
                ]
                guard let searchURL = comps?.url else {
                    releasePacedRemoteTurn()
                    continue
                }
                var req = URLRequest(url: searchURL)
                req.timeoutInterval = 10
                let pair = try await URLSession.shared.data(for: req)
                queryResult = .success(pair)
            } catch {
                queryResult = .failure(error)
            }
            releasePacedRemoteTurn()

            guard case let .success((data, response)) = queryResult,
                  let http = response as? HTTPURLResponse else {
                continue
            }

            if http.statusCode == 403 || http.statusCode == 429 || http.statusCode >= 500 {
                // Back off slightly if Apple signals rate pressure.
                lastRemoteRequestAt = Date().addingTimeInterval(2.5)
                return .transientFailure
            }
            guard http.statusCode == 200 else { continue }
            hadNetworkSuccess = true

            guard let decoded = try? JSONDecoder().decode(ITunesResponse.self, from: data),
                  let art100 = decoded.results.compactMap(\.artworkUrl100).first else {
                continue
            }

            let hiRes = art100.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            guard let imgURL = URL(string: hiRes) ?? URL(string: art100) else { continue }

            var imgReq = URLRequest(url: imgURL)
            imgReq.timeoutInterval = 10
            if let (imgData, imgResp) = try? await URLSession.shared.data(for: imgReq),
               (imgResp as? HTTPURLResponse)?.statusCode == 200,
               !imgData.isEmpty {
                return .found(imgData)
            }
        }

        return hadNetworkSuccess ? .notFound : .transientFailure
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
