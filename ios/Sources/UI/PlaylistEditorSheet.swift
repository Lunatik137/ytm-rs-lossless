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
        NavigationStack {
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
                                PlaylistCover(playlist: playlist, size: 44)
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
                if loading || !remotePlaylists.isEmpty {
                    Section(mode == .SPOTIFY ? "Playlist Spotify" : "Playlist YouTube Music") {
                        if loading { ProgressView() }
                        ForEach(remotePlaylists, id: \.uniqueKey) { playlist in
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
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: $creating) {
            PlaylistForm(library: library, draft: PersonalPlaylist(title: ""), didSave: { id in
                selected.insert(id)
            })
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

    var body: some View {
        Group {
            if let data = playlist.cover, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let track = playlist.tracks.first, track.artworkURL != nil {
                AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 0, fallbackURLString: track.youtubeThumbnailURL)
            } else {
                ZStack {
                    LinearGradient(colors: [Color(hex: 0x384467), Color(hex: 0x202437)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note.list")
                        .font(.system(size: size * 0.37, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size >= 100 ? 18 : 10))
        .accessibilityHidden(true)
    }
}

struct PlaylistForm: View {
    let library: PersonalLibrary
    private let createRemotely: ((String) async throws -> Void)?
    private let didSave: ((UUID) -> Void)?
    @State private var draft: PersonalPlaylist

    @Environment(\.dismiss) private var dismiss
    @State private var photo: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var saving = false
    @State private var error: String?

    init(library: PersonalLibrary, draft: PersonalPlaylist,
         createRemotely: ((String) async throws -> Void)? = nil, didSave: ((UUID) -> Void)? = nil) {
        self.library = library
        self.createRemotely = createRemotely
        self.didSave = didSave
        _draft = State(initialValue: draft)
    }

    var body: some View {
        NavigationStack {
            Form {
                if createRemotely == nil {
                    Section("Ảnh bìa") {
                        HStack(spacing: 16) {
                            PlaylistCover(playlist: draft, size: 80)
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
                }
                Section("Thông tin playlist") {
                    TextField("Tên playlist", text: $draft.title)
                    if createRemotely == nil {
                        TextField("Mô tả", text: $draft.description, axis: .vertical)
                            .lineLimit(3...6)
                    }
                }
            }
            .disabled(saving)
            .navigationTitle(library.playlists.contains { $0.id == draft.id } ? "Chỉnh sửa playlist" : "Tạo playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") { save() }
                        .disabled(saving || loadingPhoto || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .libraryError($error)
        .task(id: photo) {
            loadingPhoto = photo != nil
            guard let photo else { return }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self),
                      let cover = await Task.detached(priority: .userInitiated, operation: {
                          Self.thumbnailData(from: data)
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

    private func save() {
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if let createRemotely {
            saving = true
            let title = draft.title
            Task {
                defer { saving = false }
                do {
                    try await createRemotely(title)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            return
        }
        do {
            try library.savePlaylist(draft)
            didSave?(draft.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private nonisolated static func thumbnailData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.82)
    }
}
