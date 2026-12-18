import SwiftUI
import PhotosUI
import ImageIO
import UIKit

struct PlaylistSaveButton: View {
    let store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let track: TrackItem
    let accent: Color
    @State private var chosenTrack: TrackItem?

    var body: some View {
        let saved = library.playlists.contains { $0.contains(track) }
        Button { chosenTrack = track } label: {
            Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                .font(.system(size: 22))
                .foregroundStyle(saved ? accent : AppColors.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Lưu vào playlist")
        .accessibilityValue(saved ? "Đã lưu" : "")
        .sheet(item: $chosenTrack) { chosen in
            PlaylistEditorSheet(store: store, library: library, track: chosen)
        }
    }
}

struct PlaylistEditorSheet: View {
    let store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let track: TrackItem

    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<UUID>()
    @State private var remotePlaylists: [CardItem] = []
    @State private var addedRemote = Set<String>()
    @State private var creating = false
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?

    private var mode: PlatformMode { track.isSpotify ? .SPOTIFY : .YOUTUBE }

    var body: some View {
        let visiblePlaylists = remotePlaylists.filter { !library.isHidden(.providerPlaylist($0, on: mode)) }
        return NavigationStack {
            List {
                Section {
                    Button { creating = true } label: {
                        Label("Tạo playlist mới", systemImage: "plus.rectangle")
                    }
                    ForEach(library.playlists) { playlist in
                        Button {
                            if selected.remove(playlist.id) == nil { selected.insert(playlist.id) }
                        } label: {
                            HStack(spacing: 12) {
                                PlaylistCover(playlist: playlist, size: 44, platform: mode)
                                VStack(alignment: .leading) {
                                    Text(playlist.title).foregroundStyle(.primary)
                                    Text("\(playlist.tracks.count) bài hát").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: selected.contains(playlist.id) ? "checkmark.circle.fill" : "circle")
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityAddTraits(selected.contains(playlist.id) ? .isSelected : [])
                    }
                } header: {
                    Text(track.title).textCase(nil)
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
                ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { save() }.disabled(saving)
                }
            }
        }
        .tint(store.accentColor)
        .playlistSheetBackground()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: $creating) {
            PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(from: library.playlists.map(\.title))) { title in
                let playlist = PersonalPlaylist(title: title)
                try library.savePlaylist(playlist)
                selected.insert(playlist.id)
            }
        }
        .libraryError($error)
        .task {
            selected = Set(library.playlists.filter { $0.contains(track) }.map(\.id))
            let signedIn = track.isSpotify ? store.spotifySignedIn : store.ytmSignedIn
            guard signedIn else { return }
            let cached = track.isSpotify ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
            remotePlaylists = cached.filter(\.isRegularPlaylist)
            guard remotePlaylists.isEmpty else { return }
            loading = true
            let playlists = await store.playlists(on: mode)
            remotePlaylists = playlists.filter(\.isRegularPlaylist)
            loading = false
        }
    }

    private func save() {
        do {
            try library.setMembership(for: track, selected: selected)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func addRemote(_ playlist: CardItem) {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.addToPlaylist(playlist, track: track)
                addedRemote.insert(playlist.id)
            } catch {
                self.error = error.localizedDescription
            }
        }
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
    let library: PersonalLibrary
    let platform: PlatformMode
    let coverOnly: Bool
    private let initialCover: Data?
    @State private var draft: PersonalPlaylist

    @Environment(\.dismiss) private var dismiss
    @State private var photo: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var designingCover = false
    @State private var savedDesign = false
    @State private var confirmingDiscard = false
    @State private var error: String?

    init(library: PersonalLibrary, draft: PersonalPlaylist, platform: PlatformMode, coverOnly: Bool = false) {
        self.library = library
        self.platform = platform
        self.coverOnly = coverOnly
        initialCover = draft.cover
        _draft = State(initialValue: draft)
    }

    var body: some View {
        Group {
            if coverOnly {
                coverEditor
                    .interactiveDismissDisabled(draft.cover != initialCover || loadingPhoto)
                    .fullScreenCover(isPresented: $designingCover, onDismiss: finishDesign) {
                        PlaylistCoverDesigner(title: draft.title, platform: platform) { cover in
                            try persist(cover: cover)
                            draft.cover = cover
                            savedDesign = true
                        }
                    }
                    .alert("Bạn có chắc muốn bỏ thay đổi?", isPresented: $confirmingDiscard) {
                        Button("Bỏ thay đổi", role: .destructive) { dismiss() }
                        Button("Tiếp tục chỉnh sửa", role: .cancel) {}
                    } message: {
                        Text("Ảnh bìa đã lưu của danh sách phát sẽ được giữ lại.")
                    }
            } else {
                metadataEditor
                    .playlistSheetBackground()
                    .presentationDetents([.height(420), .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .libraryError($error)
        .task(id: photo) {
            loadingPhoto = photo != nil
            guard let photo else { return }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self),
                      let cover = await Task.detached(priority: .userInitiated, operation: {
                          PlaylistCoverImage.thumbnailData(from: data)
                      }).value else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard !Task.isCancelled else { return }
                draft.cover = cover
                loadingPhoto = false
            } catch {
                guard !Task.isCancelled else { return }
                loadingPhoto = false
                self.error = "Không thể đọc ảnh đã chọn."
            }
        }
    }

    private var metadataEditor: some View {
        NavigationStack {
            Form {
                Section("Ảnh bìa") {
                    HStack(spacing: 16) {
                        PlaylistCover(playlist: draft, size: 80, platform: platform)
                        VStack(alignment: .leading, spacing: 8) {
                            PhotosPicker(selection: $photo, matching: .images) {
                                Label("Chọn ảnh", systemImage: "photo")
                            }
                            if loadingPhoto { ProgressView() }
                            if draft.cover != nil {
                                Button("Dùng ảnh mặc định") {
                                    draft.cover = nil
                                    photo = nil
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                Section("Thông tin playlist") {
                    TextField("Tên playlist", text: $draft.title)
                    TextField("Mô tả", text: $draft.description, axis: .vertical)
                        .lineLimit(3...6)
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Tên và mô tả")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") { save() }
                        .disabled(loadingPhoto || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var coverEditor: some View {
        GeometryReader { bounds in
            let previewSize = max(1, min(340, bounds.size.width - 48, bounds.size.height * 0.54))
            ScrollView {
                VStack(spacing: 18) {
                    HStack {
                        PlaylistIconButton(icon: "xmark", title: "Hủy") {
                            if draft.cover != initialCover || loadingPhoto {
                                confirmingDiscard = true
                            } else {
                                dismiss()
                            }
                        }
                        Spacer(minLength: 8)
                        Text("Ảnh bìa").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 8)
                        Button("Lưu") { save() }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 13)
                            .frame(minHeight: 44)
                            .playerGlass(cornerRadius: 14, interactive: true)
                            .buttonStyle(.plain)
                            .disabled(loadingPhoto)
                    }

                    Spacer(minLength: 12)
                    PlaylistCover(playlist: draft, size: previewSize, platform: platform)
                    Spacer(minLength: 12)

                    Button {
                        designingCover = true
                    } label: {
                        Label("Tạo ảnh bìa", systemImage: "sparkles")
                            .font(.headline)
                            .padding(.horizontal, 21)
                            .frame(minHeight: 48)
                            .foregroundStyle(Color(hex: 0x12141B))
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingPhoto)

                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("Chọn ảnh từ thư viện", systemImage: "photo")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .playerGlass(cornerRadius: 15, interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingPhoto)

                    if loadingPhoto {
                        ProgressView().accessibilityLabel("Đang đọc ảnh")
                    } else if draft.cover != nil {
                        Button("Dùng ảnh mặc định") { draft.cover = nil; photo = nil }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .frame(minHeight: bounds.size.height)
            }
        }
        .background(Color(hex: 0x1B1D23).ignoresSafeArea())
    }

    private func finishDesign() {
        if savedDesign { dismiss() }
    }

    private func save() {
        do {
            try persist(cover: draft.cover)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func persist(cover: Data?) throws {
        guard var playlist = library.playlists.first(where: { $0.id == draft.id }) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy playlist trong thư viện."])
        }
        if !coverOnly {
            playlist.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
            playlist.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        playlist.cover = cover
        try library.savePlaylist(playlist)
    }
}

enum PlaylistCoverImage {
    nonisolated static func thumbnailData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.82)
    }
}
