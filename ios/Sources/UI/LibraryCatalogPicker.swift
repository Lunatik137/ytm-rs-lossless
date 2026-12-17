import SwiftUI

struct LibraryCatalogPicker: View {
    private struct Request: Equatable {
        let term: String
        let mode: PlatformMode
        let retry: Int
    }

    let store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let playlistID: UUID?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mode: PlatformMode
    @State private var query = ""
    @State private var retry = 0
    @State private var results = SearchResponse()
    @State private var completedRequest: Request?
    @State private var searchFailed = false
    @State private var selected: [SavedArtist] = []
    @State private var error: String?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var request: Request { Request(term: term, mode: mode, retry: retry) }
    private var ready: Bool { completedRequest == request }
    private var choosingArtists: Bool { playlistID == nil }
    private var suggestedArtists: [CardItem] {
        let shelves = mode == .SPOTIFY ? store.spotifyHome.shelves : store.ytmHome.shelves
        return shelves.flatMap(\.cards).filter { $0.kind == "artist" }
    }

    init(store: PlayerStore, library: PersonalLibrary, mode: PlatformMode, playlistID: UUID?) {
        self.store = store
        self.library = library
        self.playlistID = playlistID
        _mode = State(initialValue: mode)
    }

    var body: some View {
        let activeRequest = request
        return NavigationStack {
            VStack(spacing: 12) {
                Picker("Nguồn tìm kiếm", selection: $mode) {
                    Text("Spotify").tag(PlatformMode.SPOTIFY)
                    Text("YouTube Music").tag(PlatformMode.YOUTUBE)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                TextField(choosingArtists ? "Tìm tên nghệ sĩ" : "Tìm bài hát", text: $query)
                    .submitLabel(.search)
                    .padding(12)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16)

                if !selected.isEmpty && choosingArtists {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(selected) { artist in
                                Button { toggle(artist) } label: {
                                    Label(artist.card.title, systemImage: "xmark")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(store.accentColor.opacity(0.2), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Bỏ chọn \(artist.card.title)")
                                .transition(reduceMotion ? .opacity : .offset(y: 12).combined(with: .opacity))
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                ScrollView {
                    if !term.isEmpty && !ready {
                        ProgressView().padding(36)
                    } else if !term.isEmpty && searchFailed {
                        message("Không thể tìm kiếm. Hãy kiểm tra kết nối rồi thử lại.")
                        Button("Thử lại") { retry += 1 }
                    } else if let playlistID {
                        trackResults(playlistID)
                    } else {
                        artistResults
                            .transition(reduceMotion ? .opacity : .offset(y: 16).combined(with: .opacity))
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, 8)
            .navigationTitle(choosingArtists ? "Thêm nghệ sĩ" : "Thêm bài hát")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() } }
                if choosingArtists {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Lưu") { saveArtists() }.disabled(selected.isEmpty)
                    }
                }
            }
        }
        .tint(store.accentColor)
        .libraryError($error)
        .task(id: activeRequest) { await search(activeRequest) }
    }

    private var artistResults: some View {
        let cards = term.isEmpty ? suggestedArtists : results.artists
        var ids = Set<String>()
        let artists = cards.filter { !$0.id.isEmpty && ids.insert($0.id).inserted }
            .map { SavedArtist(platform: mode, card: $0) }
        return VStack {
            if artists.isEmpty {
                message(term.isEmpty ? "Nhập tên để tìm nghệ sĩ muốn lưu." : "Không tìm thấy nghệ sĩ.")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 102), spacing: 12)], spacing: 16) {
                    ForEach(artists) { artist in
                        let saved = library.artists.contains { $0.id == artist.id }
                        let chosen = selected.contains { $0.id == artist.id }
                        Button { toggle(artist) } label: {
                            VStack(spacing: 8) {
                                AsyncArtworkView(urlString: artist.card.thumb, cornerRadius: 42)
                                    .frame(width: 84, height: 84)
                                    .overlay(alignment: .bottomTrailing) {
                                        if saved || chosen {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.title3)
                                                .padding(4)
                                                .background(Color(hex: 0x151723), in: Circle())
                                        }
                                    }
                                    .scaleEffect(chosen && !reduceMotion ? 1.07 : 1)
                                    .offset(y: chosen && !reduceMotion ? -5 : 0)
                                Text(artist.card.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(8)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                        .disabled(saved)
                        .accessibilityValue(saved ? "Đã lưu" : chosen ? "Đã chọn" : "")
                    }
                }
                .padding(16)
                .id(term)
                .transition(reduceMotion ? .opacity : .offset(y: 14).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.79), value: artists)
    }

    @ViewBuilder
    private func trackResults(_ playlistID: UUID) -> some View {
        let source = term.isEmpty ? (mode == .SPOTIFY ? store.spotifyHome.recommendedTracks : store.ytmHome.quickPicks) : results.tracks + results.videos
        let playlist = library.playlists.first { $0.id == playlistID }
        var seen = Set<String>()
        let tracks = source.filter { !$0.id.isEmpty && seen.insert($0.libraryKey).inserted }
        if tracks.isEmpty {
            message(term.isEmpty ? "Nhập tên bài hát hoặc nghệ sĩ để tìm." : "Không tìm thấy bài hát.")
        }
        LazyVStack(spacing: 4) {
            ForEach(tracks, id: \.libraryKey) { track in
                let added = playlist?.contains(track) == true
                Button {
                    do { try library.toggleTrack(track, in: playlistID) }
                    catch { self.error = error.localizedDescription }
                } label: {
                    HStack(spacing: 12) {
                        AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title).foregroundStyle(.primary).lineLimit(1)
                            Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                            .font(.title3)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(added ? "Đã thêm" : "Chưa thêm")
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).padding(24)
    }

    private func search(_ pending: Request) async {
        guard pending == request else { return }
        if pending.term.isEmpty {
            completedRequest = pending
            searchFailed = false
            results = SearchResponse()
            return
        }
        completedRequest = nil
        searchFailed = false
        do {
            try await Task.sleep(nanoseconds: 240_000_000)
            let response = try await store.searchLibraryCatalog(pending.term, on: pending.mode)
            guard !Task.isCancelled, pending == request else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.74)) {
                results = response
                completedRequest = pending
            }
        } catch {
            guard !Task.isCancelled, pending == request else { return }
            searchFailed = true
            completedRequest = pending
        }
    }

    private func toggle(_ artist: SavedArtist) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.55)) {
            if let index = selected.firstIndex(where: { $0.id == artist.id }) {
                selected.remove(at: index)
            } else {
                selected.append(artist)
            }
        }
    }

    private func saveArtists() {
        do {
            try library.addArtists(selected)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
