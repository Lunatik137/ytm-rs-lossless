import SwiftUI

struct PlaylistEditorSheet: View {
    @ObservedObject var store: PlayerStore
    let platform: PlatformMode
    var track: TrackItem? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var playlists: [CardItem] = []
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                }
                if let track {
                    Section("Thêm \(track.title)") {
                        if loading {
                            ProgressView()
                        } else {
                            ForEach(playlists, id: \.uniqueKey) { playlist in
                                Button(playlist.title) {
                                    save { try await store.addToPlaylist(playlist, track: track) }
                                }
                            }
                            if playlists.isEmpty {
                                Text("Chưa có playlist")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Playlist mới") {
                    TextField("Tên playlist", text: $title)
                    Button(track == nil ? "Tạo playlist" : "Tạo và thêm bài hát") {
                        save {
                            try await store.createPlaylist(title: title, on: platform, firstTrack: track)
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .disabled(saving)
            .navigationTitle(track == nil ? "Tạo playlist" : "Lưu vào playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                        .disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task {
            if track != nil { await refreshPlaylists() }
        }
    }

    private func refreshPlaylists() async {
        loading = true
        playlists = await store.playlists(on: platform)
        loading = false
    }

    private func save(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !saving else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await operation()
                dismiss()
            } catch {
                let issue = error as NSError
                self.error = issue.localizedDescription
                if issue.domain == "Playlist" && track != nil {
                    title = ""
                    await refreshPlaylists()
                }
            }
        }
    }
}
