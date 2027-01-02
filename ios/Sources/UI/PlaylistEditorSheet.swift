import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers
import PhotosUI
import ImageIO
import UIKit

enum PlaylistEditorTarget: Identifiable {
    case track(TrackItem)
    case episode(SpotifyPodcastEpisode)

    var id: String {
        switch self {
        case .track(let track): return "track:" + track.libraryKey
        case .episode(let episode): return "episode:" + episode.id
        }
    }
}

struct PlaylistSaveButton: View {
    let store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let track: TrackItem
    let accent: Color

    var body: some View {
        let saved = library.playlists.contains { $0.contains(track) }
        Button { store.playlistEditorTarget = .track(track) } label: {
            Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                .font(.system(size: 22))
                .foregroundStyle(saved ? accent : AppColors.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Lưu vào playlist")
        .accessibilityValue(saved ? "Đã lưu" : "")
    }
}

struct PlaylistEditorSheet: View {
    let store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let track: TrackItem
    let onClose: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var height: PresentationDetent = .medium
    @State private var selected = Set<UUID>()
    @State private var liked: Bool
    @State private var remotePlaylists: [CardItem] = []
    @State private var pendingRemote = Set<String>()
    @State private var creating = false
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?

    init(store: PlayerStore, library: PersonalLibrary, track: TrackItem, onClose: @escaping () -> Void) {
        self.store = store
        self.library = library
        self.track = track
        self.onClose = onClose
        _liked = State(initialValue: store.isLiked(track))
        _selected = State(initialValue: Set(library.playlists.filter { $0.contains(track) }.map(\.id)))
        let initialRemote = store.isLibrarySignedIn(on: track.libraryPlatform)
            ? store.cachedEditablePlaylists(on: track.libraryPlatform)
            : []
        _remotePlaylists = State(initialValue: initialRemote)
    }

    private var mode: PlatformMode { track.libraryPlatform }

    var body: some View {
        let visibleRemote = remotePlaylists.filter { !library.isHidden(.providerPlaylist($0, on: mode)) }
        let likedCount = mode == .SPOTIFY ? store.spotifyLibrary.likedTracks.count : store.ytmLibrary.liked.count
        return VStack(spacing: 0) {
            HStack {
                Button("Hủy") { closeSheet() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(minHeight: 44)
                Spacer()
                Button("Danh sách phát mới") {
                    if store.isLibrarySignedIn(on: mode) {
                        creating = true
                    } else {
                        closeSheet()
                        store.openLogin(mode)
                    }
                }
                .font(.subheadline.bold())
                .foregroundStyle(AppColors.providerAccent(mode))
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 18)

            HStack {
                Text("Lưu vào")
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 10)

            Divider().opacity(0.18)

            ScrollView {
                LazyVStack(spacing: 0) {
                    destinationRow(
                        title: "Bài hát đã thích",
                        subtitle: "\(likedCount) bài hát",
                        badge: "Mặc định",
                        checked: liked
                    ) {
                        LikedSongsHeartIcon(size: 48, cornerRadius: 6, heartSize: 20, filled: true, platform: store.platform)
                    } action: {
                        liked.toggle()
                    }

                    ForEach(library.playlists) { playlist in
                        destinationRow(
                            title: playlist.title,
                            subtitle: playlist.tracks.isEmpty && playlist.episodes.isEmpty ? "Trống" : playlist.itemSummary,
                            badge: nil,
                            checked: selected.contains(playlist.id)
                        ) {
                            PlaylistCover(playlist: playlist, size: 48, platform: mode)
                        } action: {
                            if selected.remove(playlist.id) == nil { selected.insert(playlist.id) }
                        }
                    }

                    ForEach(visibleRemote, id: \.uniqueKey) { playlist in
                        let checked = pendingRemote.contains(playlist.id)
                        destinationRow(
                            title: playlist.title,
                            subtitle: playlist.subtitle.isEmpty ? "Danh sách phát" : playlist.subtitle,
                            badge: nil,
                            checked: checked
                        ) {
                            if let thumb = playlist.thumb, !thumb.isEmpty {
                                AsyncArtworkView(urlString: thumb, cornerRadius: 6)
                                    .frame(width: 48, height: 48)
                            } else {
                                Image(systemName: "music.note")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        } action: {
                            if pendingRemote.remove(playlist.id) == nil { pendingRemote.insert(playlist.id) }
                        }
                    }

                    if loading {
                        ProgressView().padding(.vertical, 16)
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 16)
            }

            Button(action: save) {
                let accent = AppColors.providerAccent(mode)
                let onAccent: Color = mode == .SPOTIFY ? .black : .white
                Group {
                    if saving {
                        ProgressView().tint(onAccent)
                    } else {
                        Text("Xong")
                            .font(.headline.bold())
                            .foregroundStyle(onAccent)
                    }
                }
                .padding(.horizontal, 32)
                .frame(minHeight: 48)
                .background(accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 14)
        }
        .padding(.top, 14)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .disabled(saving)
        .background(Color(hex: 0x1A1B1E).ignoresSafeArea())
        .appSheetBackground()
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large], selection: $height)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: $creating) {
            PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(from: remotePlaylists.map(\.title))) { title in
                let playlist = try await store.createPlaylist(title: title, on: mode)
                remotePlaylists.insert(playlist, at: 0)
                pendingRemote.insert(playlist.id)
                height = .large
            }
        }
        .libraryError($error)
        .task {
            selected = Set(library.playlists.filter { $0.contains(track) }.map(\.id))
            guard store.isLibrarySignedIn(on: mode) else { return }
            loading = remotePlaylists.isEmpty
            let fetched = await store.editablePlaylists(on: mode)
            if !fetched.isEmpty {
                remotePlaylists = fetched
            }
            loading = false
        }
    }

    private func closeSheet() {
        onClose()
        dismiss()
    }

    private func destinationRow<Cover: View>(
        title: String,
        subtitle: String,
        badge: String?,
        checked: Bool,
        @ViewBuilder cover: () -> Cover,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                cover().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if let badge {
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: checked ? "checkmark.circle.fill" : "plus.circle")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(checked ? AppColors.providerAccent(mode) : Color.white.opacity(0.68))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if liked != store.isLiked(track) {
                    store.toggleLocalLike(track)
                }
                try library.setMembership(for: track, selected: selected)
                for playlist in remotePlaylists where pendingRemote.contains(playlist.id) {
                    try await store.addToPlaylist(playlist, track: track)
                    pendingRemote.remove(playlist.id)
                }
                closeSheet()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Renders a 1-to-4 image collage for playlists without a custom cover:
/// 0 -> music note placeholder, 1 -> single cover, 2 -> 2-column split,
/// 3 -> 2 top + 1 bottom, 4+ -> 2x2 grid (like Spotify).
struct PlaylistCollageCover: View {
    let urls: [String]
    let fallbackURL: String?
    let size: CGFloat
    let cornerRadius: CGFloat
    let tint: Color

    private var distinctURLs: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in urls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
            if out.count == 4 { break }
        }
        return out
    }

    var body: some View {
        let items = distinctURLs
        Group {
            if items.isEmpty {
                AsyncArtworkView(urlString: nil, cornerRadius: 0, fallbackURLString: fallbackURL, fallbackTint: tint)
            } else if items.count == 1 {
                AsyncArtworkView(urlString: items[0], cornerRadius: 0, fallbackURLString: fallbackURL, fallbackTint: tint)
            } else if items.count == 2 {
                HStack(spacing: 0) {
                    AsyncArtworkView(urlString: items[0], cornerRadius: 0, fallbackTint: tint)
                        .frame(width: size / 2, height: size)
                    AsyncArtworkView(urlString: items[1], cornerRadius: 0, fallbackTint: tint)
                        .frame(width: size / 2, height: size)
                }
            } else if items.count == 3 {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        AsyncArtworkView(urlString: items[0], cornerRadius: 0, fallbackTint: tint)
                            .frame(width: size / 2, height: size / 2)
                        AsyncArtworkView(urlString: items[1], cornerRadius: 0, fallbackTint: tint)
                            .frame(width: size / 2, height: size / 2)
                    }
                    AsyncArtworkView(urlString: items[2], cornerRadius: 0, fallbackTint: tint)
                        .frame(width: size, height: size / 2)
                }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        AsyncArtworkView(urlString: items[0], cornerRadius: 0, fallbackTint: tint)
                            .frame(width: size / 2, height: size / 2)
                        AsyncArtworkView(urlString: items[1], cornerRadius: 0, fallbackTint: tint)
                            .frame(width: size / 2, height: size / 2)
                    }
                    HStack(spacing: 0) {
                        AsyncArtworkView(urlString: items[2], cornerRadius: 0, fallbackTint: tint)
                            .frame(width: size / 2, height: size / 2)
                        AsyncArtworkView(urlString: items[3], cornerRadius: 0, fallbackTint: tint)
                            .frame(width: size / 2, height: size / 2)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct PlaylistCover: View {
    let playlist: PersonalPlaylist
    let size: CGFloat
    let platform: PlatformMode

    private var collageURLs: [String] {
        let trackArts = playlist.tracks.compactMap { $0.artworkURL ?? $0.youtubeThumbnailURL }
        let episodeArts = playlist.episodes.compactMap { $0.artwork ?? $0.show?.artwork }
        return trackArts + episodeArts
    }

    var body: some View {
        let radius: CGFloat = size >= 100 ? 14 : 10
        Group {
            if let data = playlist.cover, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            } else {
                let source = playlist.artworkSource
                PlaylistCollageCover(
                    urls: collageURLs,
                    fallbackURL: source.fallbackURL,
                    size: size,
                    cornerRadius: radius,
                    tint: AppColors.providerAccent(platform)
                )
            }
        }
        .accessibilityHidden(true)
    }
}

struct PlaylistForm: View {
    let platform: PlatformMode
    let coverOnly: Bool
    let remote: Bool
    let artworkURL: String?
    let onDelete: (() async throws -> Void)?
    let onSave: (PersonalPlaylist, Bool?) async throws -> Void
    private let original: PersonalPlaylist
    private let originalVisibility: Bool?
    @State private var draft: PersonalPlaylist
    @State private var visibility: Bool?
    @State private var choosingCover = false
    @State private var saving = false
    @State private var confirmingDelete = false
    @State private var confirmingDiscard = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(draft: PersonalPlaylist, platform: PlatformMode, coverOnly: Bool, remote: Bool = false,
         artworkURL: String? = nil, isPublic: Bool? = nil, onDelete: (() async throws -> Void)?,
         onSave: @escaping (PersonalPlaylist, Bool?) async throws -> Void) {
        original = draft
        originalVisibility = isPublic
        self.platform = platform
        self.coverOnly = coverOnly
        self.remote = remote
        self.artworkURL = artworkURL
        self.onDelete = onDelete
        self.onSave = onSave
        _draft = State(initialValue: draft)
        _visibility = State(initialValue: isPublic)
    }

    private var changed: Bool {
        draft.title != original.title || draft.description != original.description ||
            draft.cover != original.cover || visibility != originalVisibility
    }

    var body: some View {
        Group {
            if coverOnly {
                coverEditor
            } else {
                metadataEditor
                    .appSheetBackground()
                    .presentationDetents([.height(350), .large])
                    .presentationDragIndicator(.visible)
                    .fullScreenCover(isPresented: $choosingCover) { coverEditor }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(changed || saving)
        .appDialog("Bỏ thay đổi?", message: "Các chỉnh sửa chưa lưu sẽ bị bỏ.",
                   isPresented: $confirmingDiscard, confirmTitle: "Bỏ thay đổi",
                   cancelTitle: "Tiếp tục chỉnh sửa", role: .destructive) { dismiss() }
        .appDialog("Xác nhận", message: remote ? "Bỏ “\(draft.title)” khỏi thư viện?" : "Xóa “\(draft.title)”?",
                   isPresented: $confirmingDelete, confirmTitle: remote ? "Bỏ khỏi thư viện" : "Xóa",
                   cancelTitle: "Hủy", role: .destructive) {
            if let onDelete { perform(onDelete) }
        }
        .libraryError($error)
    }

    private var coverEditor: some View {
        PlaylistCoverEditor(draft: draft, artworkURL: artworkURL, remote: remote, saving: saving) { data in
            draft.cover = data
            if coverOnly { save() } else { choosingCover = false }
        }
    }

    private var metadataEditor: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack {
                    Button("Hủy") {
                        focused = false
                        if changed { confirmingDiscard = true } else { dismiss() }
                    }
                    Spacer()
                    Text("Tên và thông tin chi tiết").font(.headline).multilineTextAlignment(.center)
                    Spacer()
                    Button("Lưu", action: save)
                        .foregroundStyle(AppColors.providerAccent(platform))
                        .disabled(!changed || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.font(.subheadline.bold()).frame(minHeight: 44)
                HStack(spacing: 14) {
                    Button { focused = false; choosingCover = true } label: {
                        DraftArtwork(draft: draft, artworkURL: artworkURL, size: 104)
                            .overlay(alignment: .bottomTrailing) {
                                if !remote || platform == .SPOTIFY {
                                    Image(systemName: "pencil").frame(width: 32, height: 32)
                                        .background(.black.opacity(0.65), in: Circle()).padding(6)
                                }
                            }
                    }
                    .disabled(remote && platform != .SPOTIFY)
                    .accessibilityLabel("Chỉnh sửa ảnh bìa")
                    VStack(spacing: 12) {
                        TextField("Tên danh sách phát", text: $draft.title)
                            .padding(7).background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
                        TextField("Thêm phần mô tả", text: $draft.description, axis: .vertical)
                            .focused($focused).lineLimit(2...5).padding(7)
                            .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
                    }.font(.subheadline)
                }
                VStack(alignment: .leading, spacing: 8) {
                    if remote && platform == .SPOTIFY {
                        Button { visibility = !(visibility ?? true) } label: {
                            Label(visibility == false ? "Đặt thành công khai" : "Đặt thành riêng tư",
                                  systemImage: visibility == false ? "globe" : "lock")
                                .frame(minHeight: 44)
                        }
                    }
                    if onDelete != nil {
                        Button { focused = false; confirmingDelete = true } label: {
                            Label(remote ? "Bỏ khỏi thư viện" : "Xóa danh sách phát", systemImage: "trash")
                                .frame(minHeight: 44)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(18)
        }
        .buttonStyle(.plain).disabled(saving)
        .overlay { if saving { ProgressView() } }
        .onAppear { focused = true }
    }

    private func save() {
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        perform { try await onSave(draft, visibility == originalVisibility ? nil : visibility) }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await action(); dismiss() }
            catch is CancellationError { dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct DraftArtwork: View {
    let draft: PersonalPlaylist
    let artworkURL: String?
    let size: CGFloat

    var body: some View {
        Group {
            if let data = draft.cover, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                AsyncArtworkView(urlString: artworkURL ?? draft.artworkSource.url, cornerRadius: 0,
                                 fallbackURLString: draft.artworkSource.fallbackURL)
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

private struct PlaylistCoverEditor: View {
    @State var draft: PersonalPlaylist
    let artworkURL: String?
    let remote: Bool
    let saving: Bool
    let apply: (Data?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var photo: PhotosPickerItem?
    @State private var changed = false
    @State private var palette: ArtworkPalette?
    @State private var error: String?

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                VStack(spacing: 20) {
                    HStack {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.title2).frame(width: 44, height: 44)
                        }.accessibilityLabel("Đóng")
                        Spacer()
                        if photo != nil || saving { ProgressView() }
                        else if changed { Button("Lưu") { apply(draft.cover) }.font(.headline) }
                    }
                    Spacer(minLength: 16)
                    DraftArtwork(draft: draft, artworkURL: artworkURL,
                                 size: min(bounds.size.width * 0.8, bounds.size.height * 0.54, 420))
                    Spacer(minLength: 16)
                    Button("Tạo ảnh bìa", action: generate)
                        .font(.headline).foregroundStyle(.black).padding(.horizontal, 25)
                        .frame(minHeight: 48).background(.white, in: Capsule())
                    PhotosPicker(selection: $photo, matching: .images) {
                        Text("Thay đổi ảnh bìa").font(.headline).frame(minHeight: 44)
                    }
                    if !remote && draft.cover != nil {
                        Button("Dùng ảnh mặc định") { draft.cover = nil; changed = true }
                    }
                }.padding(18).frame(minHeight: bounds.size.height)
            }
        }
        .buttonStyle(.plain).foregroundStyle(.white).disabled(saving)
        .background(LinearGradient(colors: [palette?.primary ?? .gray, palette?.darkBase ?? .black],
                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .task(id: draft.cover) {
            var source = draft.artworkSource
            source.url = artworkURL ?? source.url
            palette = await source.palette()
        }
        .task(id: photo) {
            guard let selected = photo else { return }
            do {
                guard let value = try await selected.loadTransferable(type: PlaylistCoverImage.self),
                      let image = UIImage(data: value.data) else { throw CocoaError(.fileReadCorruptFile) }
                try Task.checkCancellation()
                let scale = 512 / min(image.size.width, image.size.height)
                let width = image.size.width * scale
                let height = image.size.height * scale
                render { image.draw(in: CGRect(x: (512-width)/2, y: (512-height)/2, width: width, height: height)) }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = "Không thể đọc ảnh đã chọn."
            }
            photo = nil
        }
        .libraryError($error)
    }

    private func generate() {
        let color = Color(hue: Double.random(in: 0...1), saturation: 0.76, brightness: 0.85)
        let art = ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [color, .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "waveform").font(.system(size: 240)).foregroundStyle(.white.opacity(0.2)).offset(x: 155, y: -162)
            Text(draft.title).font(.system(size: 72, weight: .black, design: .rounded))
                .foregroundStyle(.white).lineLimit(4).minimumScaleFactor(0.45).padding(32)
        }.frame(width: 512, height: 512).clipped()
        guard let image = ImageRenderer(content: art).uiImage else { return }
        render { image.draw(at: .zero) }
    }

    private func render(_ draw: () -> Void) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: format)
        let image = renderer.image { _ in draw() }
        for quality in [0.88, 0.72, 0.55, 0.35] {
            if let data = image.jpegData(compressionQuality: CGFloat(quality)), data.base64EncodedData().count <= 256 * 1024 {
                draft.cover = data
                changed = true
                return
            }
        }
        error = "Ảnh quá lớn. Hãy chọn ảnh khác."
    }
}

private struct PlaylistCoverImage: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            try PlaylistCoverImage(source: CGImageSourceCreateWithURL(file.file as CFURL, nil))
        }
        DataRepresentation(importedContentType: .image) { data in
            try PlaylistCoverImage(source: CGImageSourceCreateWithData(data as CFData, nil))
        }
    }

    private init(source: CGImageSource?) throws {
        guard let source,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary),
              let buffer = CFDataCreateMutable(nil, 0),
              let output = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        CGImageDestinationAddImage(output, image, [
            kCGImageDestinationLossyCompressionQuality: 0.82
        ] as CFDictionary)
        guard CGImageDestinationFinalize(output), let bytes = CFDataGetBytePtr(buffer) else {
            throw CocoaError(.fileWriteUnknown)
        }
        data = Data(bytes: bytes, count: CFDataGetLength(buffer))
    }
}
