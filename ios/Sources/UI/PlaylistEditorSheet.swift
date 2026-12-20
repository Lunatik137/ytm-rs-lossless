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
    private let track: TrackItem?
    private let episode: SpotifyPodcastEpisode?
    private let onClose: () -> Void

    init(store: PlayerStore, library: PersonalLibrary, track: TrackItem, onClose: @escaping () -> Void) {
        self.store = store
        self.library = library
        self.track = track
        self.episode = nil
        self.onClose = onClose
    }

    init(store: PlayerStore, library: PersonalLibrary, episode: SpotifyPodcastEpisode, onClose: @escaping () -> Void) {
        self.store = store
        self.library = library
        self.track = nil
        self.episode = episode
        self.onClose = onClose
    }

    @State private var selected = Set<UUID>()
    @State private var remotePlaylists: [CardItem] = []
    @State private var addedRemote = Set<String>()
    @State private var creating = false
    @State private var saveToYourEpisodes = false
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?
    @State private var selectionEdited = false

    private var mode: PlatformMode { track?.isSpotify == false ? .YOUTUBE : .SPOTIFY }

    var body: some View {
        let visiblePlaylists = remotePlaylists.filter { !library.isHidden(.providerPlaylist($0, on: mode)) }
        return NavigationStack {
            List {
                Section {
                    Button {
                        if store.isLibrarySignedIn(on: mode) { creating = true }
                        else {
                            onClose()
                            store.openLogin(mode)
                        }
                    } label: {
                        Label("Danh sách phát mới", systemImage: "plus.rectangle")
                            .font(.headline)
                    }
                    .disabled(saving)
                    ForEach(library.playlists) { playlist in
                        Button {
                            if selected.remove(playlist.id) == nil { selected.insert(playlist.id) }
                        } label: {
                            HStack(spacing: 12) {
                                PlaylistCover(playlist: playlist, size: 44, platform: mode)
                                VStack(alignment: .leading) {
                                    Text(playlist.title).foregroundStyle(.primary)
                                    Text(playlist.itemSummary).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: selected.contains(playlist.id) ? "checkmark.circle.fill" : "plus.circle")
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityAddTraits(selected.contains(playlist.id) ? .isSelected : [])
                    }
                    if episode != nil && store.spotifyPodcasts.signedIn {
                        Button {
                            selectionEdited = true
                            saveToYourEpisodes.toggle()
                        } label: {
                            Label("Tập của bạn", systemImage: saveToYourEpisodes ? "checkmark.circle.fill" : "bookmark")
                        }
                        .accessibilityAddTraits(saveToYourEpisodes ? .isSelected : [])
                    }
                } header: {
                    Text(track?.title ?? episode?.title ?? "").textCase(nil)
                }
                if loading || !visiblePlaylists.isEmpty {
                    Section(mode == .SPOTIFY ? "Playlist Spotify" : "Playlist YouTube Music") {
                        if loading { ProgressView() }
                        ForEach(visiblePlaylists, id: \.uniqueKey) { playlist in
                            Button { addRemote(playlist) } label: {
                                HStack {
                                    Text(playlist.title).foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: addedRemote.contains(playlist.id) ? "checkmark" : "plus")
                                }
                            }
                            .disabled(saving || addedRemote.contains(playlist.id))
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Lưu vào playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy", action: onClose).disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { save() }.disabled(saving)
                }
            }
        }
        .tint(store.accentColor)
        .sheet(isPresented: $creating) {
            PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(from: remotePlaylists.map(\.title))) { title in
                let playlist = try await store.createPlaylist(title: title, on: mode)
                remotePlaylists.insert(playlist, at: 0)
                await saveRemoteItem(to: playlist)
            }
        }
        .libraryError($error)
        .task {
            if let episode {
                selected = Set(library.playlists.filter { $0.contains(episode) }.map(\.id))
                saveToYourEpisodes = store.spotifyPodcasts.savedEpisodeIDs.contains(episode.id)
                await store.spotifyPodcasts.refreshSavedEpisodes([episode])
                if !selectionEdited {
                    saveToYourEpisodes = store.spotifyPodcasts.savedEpisodeIDs.contains(episode.id)
                }
            }
            if let track { selected = Set(library.playlists.filter { $0.contains(track) }.map(\.id)) }
            guard store.isLibrarySignedIn(on: mode) else { return }
            let cached = mode == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
            remotePlaylists = cached.filter(\.isRegularPlaylist)
            guard remotePlaylists.isEmpty else { return }
            loading = true
            let playlists = await store.playlists(on: mode)
            remotePlaylists = playlists.filter(\.isRegularPlaylist)
            loading = false
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                if let episode {
                    if selectionEdited && store.spotifyPodcasts.signedIn &&
                        saveToYourEpisodes != store.spotifyPodcasts.savedEpisodeIDs.contains(episode.id) {
                        try await store.spotifyPodcasts.toggleSavedEpisode(episode)
                    }
                    try library.setMembership(for: episode, selected: selected)
                } else if let track {
                    try library.setMembership(for: track, selected: selected)
                }
                onClose()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func addRemote(_ playlist: CardItem) {
        Task {
            await saveRemoteItem(to: playlist)
        }
    }

    private func saveRemoteItem(to playlist: CardItem) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            if let track { try await store.addToPlaylist(playlist, track: track) }
            if let episode { try await store.addToPlaylist(playlist, episode: episode) }
            addedRemote.insert(playlist.id)
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct PlaylistTray<Content: View>: View {
    let close: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var expanded = false
    @GestureState private var drag: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let compact = min(height * 0.74, max(275, height * 0.42))
            let full = height * 0.92
            let resting = expanded ? full : compact
            ZStack(alignment: .bottom) {
                Button { if !expanded { close() } } label: { Color.black.opacity(0.48).ignoresSafeArea() }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Đóng danh sách phát")
                    .accessibilityHidden(expanded)
                VStack(spacing: 0) {
                    Button(action: toggleSize) {
                        Capsule().fill(.secondary).frame(width: 36, height: 5)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "Thu gọn danh sách phát" : "Mở rộng danh sách phát")
                    .gesture(DragGesture(minimumDistance: 8).updating($drag) { value, state, _ in
                        state = value.translation.height
                    }.onEnded { value in
                        if value.predictedEndTranslation.height < -55 && !expanded {
                            toggleSize()
                        } else if value.predictedEndTranslation.height > 55 {
                            if expanded { toggleSize() } else { close() }
                        }
                    })
                    content()
                }
                .frame(height: max(1, min(full, resting - drag)))
                .playerGlass(cornerRadius: 28, solid: Color(hex: 0x1B1D23))
                .clipShape(RoundedRectangle(cornerRadius: 28))
                .padding(.horizontal, 8)
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape) { close() }
            }
        }
    }

    private func toggleSize() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { expanded.toggle() }
    }
}

struct PlaylistCover: View {
    let playlist: PersonalPlaylist
    let size: CGFloat
    let platform: PlatformMode

    var body: some View {
        Group {
            if let data = playlist.cover, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                let source = playlist.artworkSource
                AsyncArtworkView(urlString: source.url, cornerRadius: 0,
                                 fallbackURLString: source.fallbackURL,
                                 fallbackTint: AppColors.providerAccent(platform))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size >= 100 ? 18 : 10))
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
                        .foregroundStyle(AppColors.spotifyGreen)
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
