import SoulseekKit
import SwiftUI

/// Clean Apple Music-style rounded tile representing a folder, album, or media type without external API calls.
struct FolderIconCard: View {
    let label: String
    var extensionHint: String = ""
    var size: CGFloat = 54
    var cornerRadius: CGFloat = 10

    private var ext: String { extensionHint.lowercased() }

    private var iconName: String {
        if VideoFileSupport.isVideoExtension(ext) { return "film.fill" }
        if LocalFilesStore.audioExtensions.contains(ext) {
            return (ext == "flac" || ext == "wav" || ext == "alac" || ext == "aiff" || ext == "dsf")
                ? "hifispeaker.fill"
                : "music.note"
        }
        if LocalFilesStore.imageExtensions.contains(ext) { return "photo.fill" }
        if ["zip", "rar", "7z", "tar", "gz"].contains(ext) { return "archivebox.fill" }
        if ["pdf", "epub", "txt", "nfo", "cue", "log"].contains(ext) { return "doc.text.fill" }
        return "folder.fill"
    }

    private var gradientColors: [Color] {
        if VideoFileSupport.isVideoExtension(ext) {
            return [Color.purple.opacity(0.85), Color.indigo.opacity(0.9)]
        }
        if ext == "flac" || ext == "wav" || ext == "alac" || ext == "aiff" || ext == "dsf" {
            return [Color.pink.opacity(0.85), Color.red.opacity(0.9)]
        }
        if LocalFilesStore.audioExtensions.contains(ext) {
            return [Color.orange.opacity(0.85), Color.pink.opacity(0.85)]
        }
        if ["zip", "rar", "7z"].contains(ext) {
            return [Color.teal.opacity(0.85), Color.blue.opacity(0.85)]
        }
        // Stable accent-friendly tint derived from folder label hash
        let palette: [[Color]] = [
            [.pink.opacity(0.8), .orange.opacity(0.85)],
            [.blue.opacity(0.8), .indigo.opacity(0.85)],
            [.purple.opacity(0.8), .pink.opacity(0.85)],
            [.teal.opacity(0.8), .cyan.opacity(0.85)],
            [.indigo.opacity(0.8), .blue.opacity(0.85)],
        ]
        let idx = abs(label.lowercased().hashValue) % palette.count
        return palette[idx]
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: iconName)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !ext.isEmpty && size >= 44 {
                Text(ext.uppercased())
                    .font(.system(size: max(8, size * 0.16), weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(4)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
    }
}

/// Async thumbnail view backed by `ThumbnailStore` (album art, video frames including MKV, local images),
/// falling back instantly to `FolderIconCard` while loading or when no artwork exists.
struct ThumbnailView: View {
    let source: ThumbnailSource?
    let placeholderLabel: String
    var extensionHint: String = ""
    var size: CGFloat = 54
    var cornerRadius: CGFloat = 10
    var showVideoPlayBadge: Bool = false

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var loadedKey: String?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                FolderIconCard(
                    label: placeholderLabel,
                    extensionHint: extensionHint,
                    size: size,
                    cornerRadius: cornerRadius
                )
            }

            if showVideoPlayBadge && image != nil {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: max(16, size * 0.36)))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.55))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .task(id: source?.cacheKey) {
            guard let source else {
                image = nil
                loadedKey = nil
                return
            }
            if loadedKey != source.cacheKey {
                image = nil
            }
            let maxPixel = Int(size * displayScale)
            let loaded = await ThumbnailStore.shared.image(for: source, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                image = loaded
            }
            loadedKey = source.cacheKey
        }
    }
}

/// Live presence indicator for Soulseek peers.
struct UserStatusDot: View {
    let status: UserStatus?
    var size: CGFloat = 9

    private var color: Color {
        switch status {
        case .online: return .green
        case .away: return .orange
        case .offline, .none: return .secondary.opacity(0.45)
        }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }
}

/// Small rounded label used for format, lossless, or queue badges.
struct BadgeLabel: View {
    let text: String
    var systemImage: String?

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1))
        .foregroundStyle(.secondary)
    }
}

struct EmptyStateView: View {
    let title: String
    let message: String
    let systemImage: String

    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(message))
    }
}
