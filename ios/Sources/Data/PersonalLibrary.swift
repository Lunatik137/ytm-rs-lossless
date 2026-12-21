import Foundation
import Combine
import CoreTransferable
import UniformTypeIdentifiers

struct PersonalPlaylist: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var description = ""
    var cover: Data? = nil
    var tracks: [TrackItem] = []
    var podcastEpisodes: [SpotifyPodcastEpisode]?

    var episodes: [SpotifyPodcastEpisode] { podcastEpisodes ?? [] }

    var itemSummary: String {
        let counts = [tracks.isEmpty ? nil : "\(tracks.count) bài hát",
                      episodes.isEmpty ? nil : "\(episodes.count) tập"].compactMap { $0 }
        return counts.isEmpty ? "Trống" : counts.joined(separator: " · ")
    }

    func contains(_ episode: SpotifyPodcastEpisode) -> Bool {
        episodes.contains { $0.id == episode.id }
    }

    func contains(_ track: TrackItem) -> Bool {
        tracks.contains { $0.libraryKey == track.libraryKey }
    }

    var portableCopy: Self {
        var copy = self
        copy.tracks = tracks.compactMap { track in
            let validID = track.isSpotify
                ? track.spotifyTrackId.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil
                : track.youtubeVideoID != nil
            guard validID else { return nil }
            var portable = track
            portable.localPath = nil
            portable.thumb = ArtworkURL.remote(track.thumb)?.absoluteString
            return portable
        }
        var episodeIDs = Set<String>()
        copy.podcastEpisodes = podcastEpisodes?.compactMap { episode in
            guard SpotifyPodcastPayload.id(episode.id, type: "episode") == episode.id,
                  episode.show.map({ SpotifyPodcastPayload.id($0.id, type: "show") == $0.id }) ?? true,
                  episodeIDs.insert(episode.id).inserted else { return nil }
            var portable = episode
            portable.previewURL = nil
            portable.audioPreviewURL = nil
            portable.videoPreview = false
            return portable
        }
        return copy
    }
}

extension TrackItem {
    var libraryPlatform: PlatformMode { isSpotify ? .SPOTIFY : .YOUTUBE }

    var libraryKey: String {
        isSpotify ? "sp:\(spotifyTrackId)" : "yt:\(youtubeVideoID ?? id)"
    }
}

struct SavedArtist: Codable, Identifiable, Hashable {
    let platform: PlatformMode
    let card: CardItem
    var id: String { "\(platform.rawValue):\(card.id)" }
}

enum LibraryEntryID: Codable, Hashable {
    case playlist(UUID)
    case artist(String)
    case providerPlaylist(PlatformMode, String)

    static func providerPlaylist(_ card: CardItem, on mode: PlatformMode) -> Self {
        let prefix = mode == .SPOTIFY ? "spotify:playlist:" : "VL"
        let id = card.id.hasPrefix(prefix) ? String(card.id.dropFirst(prefix.count)) : card.id
        return .providerPlaylist(mode, id)
    }
}

enum LibraryEntry: Identifiable {
    case playlist(PersonalPlaylist)
    case providerPlaylist(CardItem, PlatformMode)
    case artist(SavedArtist)

    var id: LibraryEntryID {
        switch self {
        case .playlist(let playlist): return .playlist(playlist.id)
        case .providerPlaylist(let card, let platform): return .providerPlaylist(card, on: platform)
        case .artist(let artist): return .artist(artist.id)
        }
    }

    var title: String {
        switch self {
        case .playlist(let playlist): return playlist.title
        case .providerPlaylist(let card, _): return card.title
        case .artist(let artist): return artist.card.title
        }
    }

    var isArtist: Bool {
        if case .artist = self { return true }
        return false
    }

    var creator: String {
        switch self {
        case .playlist: return "Bạn"
        case .providerPlaylist(let card, _): return card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        case .artist(let artist): return artist.card.title
        }
    }
}

enum LibrarySortOrder: String, CaseIterable {
    case recent, recentlyAdded, alphabetical

    var title: String {
        switch self {
        case .recent: return "Gần đây"
        case .recentlyAdded: return "Mới thêm gần đây"
        case .alphabetical: return "Thứ tự chữ cái"
        }
    }
}

extension UTType {
    static let spotubePlaylist = UTType(exportedAs: "com.ytmrs.lossless.playlist")
}

struct PlaylistTransfer: Transferable {
    let playlist: PersonalPlaylist

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation<PlaylistTransfer>(exportedContentType: .spotubePlaylist) { item in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent(item.playlist.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let safeName = item.playlist.title.unicodeScalars.prefix(48)
                .map { CharacterSet.alphanumerics.contains($0) || $0 == " " ? String($0) : "-" }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let url = folder.appendingPathComponent(safeName.isEmpty ? "Playlist" : safeName)
                .appendingPathExtension("spotubeplaylist")
            try JSONEncoder().encode(item.playlist.portableCopy).write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

@MainActor
final class PersonalLibrary: ObservableObject {
    private struct EntryActivity: Codable {
        var addedAt: Date?
        var openedAt: Date?
        var playedAt: Date?
        var playCount: Int?

        var recentAt: Date { max(addedAt ?? .distantPast, openedAt ?? .distantPast) }
    }

    private struct Contents: Codable {
        var playlists: [PersonalPlaylist] = []
        var artists: [SavedArtist] = []
        var pins: Set<LibraryEntryID>?
        var hiddenPlaylists: Set<LibraryEntryID>?
        var hiddenArtists: Set<String>?
        var activity: [LibraryEntryID: EntryActivity]?

        func scoped(to platform: PlatformMode) -> Contents {
            var result = self
            result.playlists = playlists.compactMap { playlist in
                let tracks = playlist.tracks.filter { $0.libraryPlatform == platform }
                let episodes = platform == .SPOTIFY ? playlist.episodes : []
                let isEmpty = playlist.tracks.isEmpty && playlist.episodes.isEmpty
                guard !tracks.isEmpty || !episodes.isEmpty || (isEmpty && platform == .SPOTIFY) else { return nil }
                var copy = playlist
                copy.tracks = tracks
                copy.podcastEpisodes = episodes.isEmpty ? nil : episodes
                return copy
            }
            result.artists = artists.filter { $0.platform == platform }
            let playlistIDs = Set(result.playlists.map(\.id))
            let prefix = platform.rawValue + ":"
            let belongs: (LibraryEntryID) -> Bool = { id in
                switch id {
                case .playlist(let id): return playlistIDs.contains(id)
                case .artist(let id): return id.hasPrefix(prefix)
                case .providerPlaylist(let provider, _): return provider == platform
                }
            }
            result.pins = pins?.filter(belongs)
            result.hiddenPlaylists = hiddenPlaylists?.filter(belongs)
            result.hiddenArtists = hiddenArtists?.filter { $0.hasPrefix(prefix) }
            result.activity = activity?.filter { belongs($0.key) }
            return result
        }
    }

    @Published private var contents = Contents()
    private let file: URL
    private let platform: PlatformMode?
    private(set) var loadError: Error?

    var playlists: [PersonalPlaylist] { contents.playlists }
    var artists: [SavedArtist] { contents.artists }

    func visibleArtists(including providerArtists: [SavedArtist]) -> [SavedArtist] {
        var seen = contents.hiddenArtists ?? []
        return (providerArtists + artists).filter {
            (platform == nil || $0.platform == platform) && seen.insert($0.id).inserted
        }
    }

    func isPinned(_ item: LibraryEntryID) -> Bool {
        contents.pins?.contains(item) == true
    }

    func orderedEntries(_ entries: [LibraryEntry], by order: LibrarySortOrder) -> [LibraryEntry] {
        entries.sorted { lhs, rhs in
            let lhsPinned = isPinned(lhs.id)
            let rhsPinned = isPinned(rhs.id)
            if lhsPinned != rhsPinned { return lhsPinned }

            let lhsActivity = contents.activity?[lhs.id]
            let rhsActivity = contents.activity?[rhs.id]
            switch order {
            case .recent:
                return (lhsActivity?.recentAt ?? .distantPast) > (rhsActivity?.recentAt ?? .distantPast)
            case .recentlyAdded:
                return (lhsActivity?.addedAt ?? .distantPast) > (rhsActivity?.addedAt ?? .distantPast)
            case .alphabetical:
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }

    func recordOpening(_ id: LibraryEntryID, at date: Date = .now) throws {
        guard case .artist = id else { return }
        var updated = contents
        var activity = updated.activity ?? [:]
        activity[id, default: EntryActivity()].openedAt = date
        updated.activity = activity
        try save(updated)
    }

    func recordPlaylistPlayback(_ playlistID: UUID, at date: Date = .now) throws {
        var updated = contents
        var activity = updated.activity ?? [:]
        let id = LibraryEntryID.playlist(playlistID)
        var entry = activity[id] ?? EntryActivity()
        entry.playedAt = date
        entry.playCount = (entry.playCount ?? 0) + 1
        entry.openedAt = date
        activity[id] = entry
        updated.activity = activity
        try save(updated)
    }

    func playlistDates(_ id: UUID) -> (added: Date?, played: Date?) {
        let activity = contents.activity?[.playlist(id)]
        return (activity?.addedAt, activity?.playedAt)
    }

    func frequentPlaylists() -> [PersonalPlaylist] {
        let activity = contents.activity ?? [:]
        let played = playlists.filter { (activity[.playlist($0.id)]?.playCount ?? 0) > 0 }
        return Array((played.isEmpty ? playlists : played).sorted { lhs, rhs in
            let left = activity[.playlist(lhs.id)]
            let right = activity[.playlist(rhs.id)]
            let leftCount = left?.playCount ?? 0
            let rightCount = right?.playCount ?? 0
            if leftCount != rightCount { return leftCount > rightCount }
            return (left?.recentAt ?? .distantPast) > (right?.recentAt ?? .distantPast)
        }.prefix(2))
    }

    func isHidden(_ playlist: LibraryEntryID) -> Bool {
        contents.hiddenPlaylists?.contains(playlist) == true
    }

    func hasHiddenPlaylists(on platform: PlatformMode) -> Bool {
        !hiddenPlaylists(on: platform).isEmpty
    }

    init(file: URL = URL.applicationSupportDirectory.appendingPathComponent("Spotube/Library.json"),
         platform: PlatformMode? = nil, legacyFile: URL? = nil) {
        self.file = file
        self.platform = platform
        do {
            contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if let platform, let legacyFile {
                do {
                    let legacy = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: legacyFile))
                    try save(legacy.scoped(to: platform))
                } catch let migrationError as CocoaError where migrationError.code == .fileReadNoSuchFile {
                    // Neither library exists on first launch.
                } catch {
                    loadError = error
                }
            }
        } catch {
            loadError = error
        }
    }

    convenience init(platform: PlatformMode) {
        let folder = URL.applicationSupportDirectory.appendingPathComponent("Spotube")
        self.init(file: folder.appendingPathComponent("Library-\(platform.rawValue).json"),
                  platform: platform, legacyFile: folder.appendingPathComponent("Library.json"))
    }

    func reloadPlaylists() throws {
        let data = try Data(contentsOf: file)
        contents = try JSONDecoder().decode(Contents.self, from: data)
        loadError = nil
    }

    func saveItems(_ items: [PlaylistDraftItem], original: PersonalPlaylist) throws {
        var updated = contents
        guard let index = updated.playlists.firstIndex(where: { $0.id == original.id }),
              updated.playlists[index].tracks == original.tracks,
              updated.playlists[index].episodes == original.episodes else { throw PlaylistEditError.changed }
        updated.playlists[index].tracks = items.compactMap(\.track)
        updated.playlists[index].podcastEpisodes = items.compactMap(\.episode)
        try save(updated)
    }

    func savePlaylist(_ draft: PersonalPlaylist, addedAt date: Date = .now) throws {
        var updated = contents
        if let index = updated.playlists.firstIndex(where: { $0.id == draft.id }) {
            updated.playlists[index].title = draft.title
            updated.playlists[index].description = draft.description
            updated.playlists[index].cover = draft.cover
        } else {
            if let platform, draft.tracks.contains(where: { $0.libraryPlatform != platform }) ||
                (platform == .YOUTUBE && !draft.episodes.isEmpty) {
                throw CocoaError(.fileWriteUnknown)
            }
            updated.playlists.insert(draft, at: 0)
            var activity = updated.activity ?? [:]
            activity[.playlist(draft.id), default: EntryActivity()].addedAt = date
            updated.activity = activity
        }
        try save(updated)
    }

    func togglePin(_ item: LibraryEntryID) throws {
        var updated = contents
        var pins = contents.pins ?? []
        if pins.remove(item) == nil { pins.insert(item) }
        updated.pins = pins
        try save(updated)
    }

    func removePlaylist(_ playlistID: UUID) throws {
        var updated = contents
        updated.playlists.removeAll { $0.id == playlistID }
        updated.pins?.remove(.playlist(playlistID))
        updated.activity?.removeValue(forKey: .playlist(playlistID))
        try save(updated)
    }

    func hideProviderPlaylist(_ card: CardItem, on platform: PlatformMode) throws {
        let item = LibraryEntryID.providerPlaylist(card, on: platform)
        var updated = contents
        updated.pins?.remove(item)
        var hidden = updated.hiddenPlaylists ?? []
        hidden.insert(item)
        updated.hiddenPlaylists = hidden
        try save(updated)
    }

    func restoreHiddenPlaylists(on platform: PlatformMode) throws {
        var updated = contents
        updated.hiddenPlaylists?.subtract(hiddenPlaylists(on: platform))
        try save(updated)
    }

    func clearRemovedProviderPlaylist(_ item: LibraryEntryID) throws {
        var updated = contents
        let wasHidden = updated.hiddenPlaylists?.remove(item) != nil
        let wasPinned = updated.pins?.remove(item) != nil
        let hadActivity = updated.activity?.removeValue(forKey: item) != nil
        if wasHidden || wasPinned || hadActivity { try save(updated) }
    }

    private func hiddenPlaylists(on platform: PlatformMode) -> Set<LibraryEntryID> {
        Set((contents.hiddenPlaylists ?? []).filter {
            if case .providerPlaylist(let source, _) = $0 { return source == platform }
            return false
        })
    }

    func setMembership(for track: TrackItem, selected: Set<UUID>) throws {
        guard platform == nil || platform == track.libraryPlatform else { throw CocoaError(.fileWriteUnknown) }
        var updated = contents
        for index in updated.playlists.indices {
            if selected.contains(updated.playlists[index].id) {
                if !updated.playlists[index].contains(track) {
                    updated.playlists[index].tracks.append(track)
                }
            } else {
                updated.playlists[index].tracks.removeAll { $0.libraryKey == track.libraryKey }
            }
        }
        guard updated.playlists != playlists else { return }
        try save(updated)
    }

    func toggleTrack(_ track: TrackItem, in playlistID: UUID) throws {
        var selected = Set(playlists.filter { $0.contains(track) }.map(\.id))
        if selected.remove(playlistID) == nil { selected.insert(playlistID) }
        try setMembership(for: track, selected: selected)
    }

    func setMembership(for episode: SpotifyPodcastEpisode, selected: Set<UUID>) throws {
        guard platform != .YOUTUBE else { throw CocoaError(.fileWriteUnknown) }
        var updated = contents
        for index in updated.playlists.indices {
            var items = updated.playlists[index].episodes
            if selected.contains(updated.playlists[index].id) {
                if !items.contains(where: { $0.id == episode.id }) { items.append(episode) }
            } else {
                items.removeAll { $0.id == episode.id }
            }
            if items != updated.playlists[index].episodes {
                updated.playlists[index].podcastEpisodes = items
            }
        }
        guard updated.playlists != playlists else { return }
        try save(updated)
    }

    func toggleEpisode(_ episode: SpotifyPodcastEpisode, in playlistID: UUID) throws {
        var selected = Set(playlists.filter { $0.contains(episode) }.map(\.id))
        if selected.remove(playlistID) == nil { selected.insert(playlistID) }
        try setMembership(for: episode, selected: selected)
    }

    func addArtists(_ artists: [SavedArtist], addedAt date: Date = .now) throws {
        var updated = contents
        var ids = Set(updated.artists.map(\.id))
        let additions = artists.filter { (platform == nil || platform == $0.platform) && ids.insert($0.id).inserted }
        updated.artists.insert(contentsOf: additions, at: 0)
        var activity = updated.activity ?? [:]
        for artist in additions {
            activity[.artist(artist.id), default: EntryActivity()].addedAt = date
        }
        updated.activity = activity
        updated.hiddenArtists?.subtract(artists.map(\.id))
        try save(updated)
    }

    func removeArtist(_ artist: SavedArtist, hideFromProvider: Bool = false) throws {
        var updated = contents
        updated.artists.removeAll { $0.id == artist.id }
        updated.pins?.remove(.artist(artist.id))
        updated.activity?.removeValue(forKey: .artist(artist.id))
        if hideFromProvider {
            var hidden = updated.hiddenArtists ?? []
            hidden.insert(artist.id)
            updated.hiddenArtists = hidden
        } else {
            updated.hiddenArtists?.remove(artist.id)
        }
        try save(updated)
    }

    func revealProviderArtist(_ artist: SavedArtist) throws {
        var updated = contents
        let wasHidden = updated.hiddenArtists?.remove(artist.id) != nil
        guard wasHidden || updated.artists.contains(where: { $0.id == artist.id }) else { return }
        updated.artists.removeAll { $0.id == artist.id }
        try save(updated)
    }

    func importPlaylist(from url: URL) throws -> UUID {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let limit = 10 * 1024 * 1024
        guard let data = try reader.read(upToCount: limit + 1), data.count <= limit else {
            throw CocoaError(.fileReadTooLarge)
        }
        var playlist = try JSONDecoder().decode(PersonalPlaylist.self, from: data).portableCopy
        playlist.title = playlist.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !playlist.title.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        if let platform {
            let hadItems = !playlist.tracks.isEmpty || !playlist.episodes.isEmpty
            playlist.tracks = playlist.tracks.filter { $0.libraryPlatform == platform }
            if platform == .YOUTUBE { playlist.podcastEpisodes = nil }
            guard !hadItems || !playlist.tracks.isEmpty || !playlist.episodes.isEmpty else {
                throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadCorruptFile.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "Playlist không có nội dung cho thư viện đang mở."])
            }
        }
        playlist.id = UUID()
        var seen = Set<String>()
        playlist.tracks = playlist.tracks.filter { seen.insert($0.libraryKey).inserted }
        if (playlist.cover?.count ?? 0) > 512 * 1024 { playlist.cover = nil }
        try savePlaylist(playlist)
        return playlist.id
    }

    private func save(_ updated: Contents) throws {
        if let loadError { throw loadError }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        contents = updated
    }
}
