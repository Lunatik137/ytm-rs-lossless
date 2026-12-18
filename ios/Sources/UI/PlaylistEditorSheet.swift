import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers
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
    @State private var original: PersonalPlaylist
    @State private var draft: PersonalPlaylist

    @Environment(\.dismiss) private var dismiss
    @FocusState private var metadataFocus: MetadataField?
    @State private var photo: PhotosPickerItem?
    @State private var confirmingDiscard = false
    @State private var error: String?

    private enum MetadataField: Hashable { case title, description }

    private var loadingPhoto: Bool { photo != nil }
    private var coverChanged: Bool { draft.cover != original.cover }
    private var hasUnsavedChanges: Bool {
        loadingPhoto || coverChanged || draft.title != original.title || draft.description != original.description
    }

    init(library: PersonalLibrary, draft: PersonalPlaylist, platform: PlatformMode, coverOnly: Bool = false) {
        self.library = library
        self.platform = platform
        self.coverOnly = coverOnly
        _original = State(initialValue: draft)
        _draft = State(initialValue: draft)
    }

    var body: some View {
        Group {
            if coverOnly {
                coverEditor
            } else {
                metadataEditor
                    .playlistSheetBackground()
                    .presentationDetents([.height(420), .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .appDialog("Bạn có chắc muốn bỏ thay đổi?",
                   message: "Các chỉnh sửa chưa lưu của danh sách phát sẽ bị bỏ.",
                   isPresented: $confirmingDiscard, confirmTitle: "Bỏ thay đổi",
                   cancelTitle: "Tiếp tục chỉnh sửa", role: .destructive) {
            dismiss()
        }
        .interactiveDismissDisabled(hasUnsavedChanges || confirmingDiscard)
        .libraryError($error)
        .task(id: photo) {
            guard let selected = photo else { return }
            do {
                let image = try await selected.loadTransferable(type: PlaylistCoverImage.self)
                guard !Task.isCancelled, photo == selected else { return }
                guard let image else { throw CocoaError(.fileReadCorruptFile) }
                draft.cover = image.data
                photo = nil
            } catch {
                guard !Task.isCancelled, photo == selected else { return }
                photo = nil
                self.error = "Không thể đọc ảnh đã chọn. Hãy thử chọn lại ảnh."
            }
        }
    }

    private func cancelEditing() {
        guard hasUnsavedChanges else {
            dismiss()
            return
        }
        metadataFocus = nil
        confirmingDiscard = true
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
                        .focused($metadataFocus, equals: .title)
                    TextField("Mô tả", text: $draft.description, axis: .vertical)
                        .focused($metadataFocus, equals: .description)
                        .lineLimit(3...6)
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Tên và mô tả")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy", action: cancelEditing) }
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
                        PlaylistIconButton(icon: "xmark", title: "Hủy", action: cancelEditing)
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

    private func save() {
        guard !loadingPhoto else { return }
        do {
            try persist()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func persist() throws {
        guard var playlist = library.playlists.first(where: { $0.id == draft.id }) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy playlist trong thư viện."])
        }
        if !coverOnly, draft.title != original.title {
            playlist.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !coverOnly, draft.description != original.description {
            playlist.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if coverChanged { playlist.cover = draft.cover }
        try library.savePlaylist(playlist)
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
