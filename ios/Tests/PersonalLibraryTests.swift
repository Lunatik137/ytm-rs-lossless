import XCTest
@testable import YtmRsLossless

final class PersonalLibraryTests: XCTestCase {
    @MainActor
    func testReloadPlaylistRefreshesFromDiskAndPreservesLastGoodDataOnFailure() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let library = PersonalLibrary(file: file)
        let other = PersonalLibrary(file: file)
        let playlist = PersonalPlaylist(title: "Fresh")
        try other.savePlaylist(playlist)
        try library.reloadPlaylists()
        XCTAssertEqual(library.playlists, [playlist])
        try Data("invalid".utf8).write(to: file)
        XCTAssertThrowsError(try library.reloadPlaylists())
        XCTAssertEqual(library.playlists, [playlist])
    }

    @MainActor
    func testLegacyLibrarySplitsMixedPlaylistsAndProviderMetadataOnlyOnce() throws {
        let legacyFile = temporaryFile()
        let directory = legacyFile.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spotifyFile = directory.appendingPathComponent("Spotify.json")
        let youtubeFile = directory.appendingPathComponent("YouTube.json")
        let legacy = PersonalLibrary(file: legacyFile)
        let spotifyTrack = TrackItem(id: "sp:abcdefghijklmnopqrstuv", spotify: true)
        let youtubeTrack = TrackItem(id: "yt:NKrBzHU_6Fk")
        let episode = SpotifyPodcastEpisode(id: "abcdefghijklmnopqrstuv", title: "Episode", description: "",
                                            artwork: nil, durationMs: 132_000, releaseDate: "", explicit: false, show: nil)
        let mixed = PersonalPlaylist(title: "Mixed", tracks: [spotifyTrack, youtubeTrack], podcastEpisodes: [episode])
        let empty = PersonalPlaylist(title: "Empty")
        let spotifyArtist = SavedArtist(platform: .SPOTIFY, card: CardItem(title: "Artist", kind: "artist", id: "same"))
        let youtubeArtist = SavedArtist(platform: .YOUTUBE, card: CardItem(title: "Artist", kind: "artist", id: "same"))
        try legacy.savePlaylist(mixed)
        try legacy.savePlaylist(empty)
        try legacy.addArtists([spotifyArtist, youtubeArtist])
        try legacy.togglePin(.playlist(mixed.id))
        try legacy.recordPlaylistPlayback(mixed.id)
        try legacy.hideProviderPlaylist(CardItem(id: "spotify:playlist:test"), on: .SPOTIFY)

        let spotify = PersonalLibrary(file: spotifyFile, platform: .SPOTIFY, legacyFile: legacyFile)
        let youtube = PersonalLibrary(file: youtubeFile, platform: .YOUTUBE, legacyFile: legacyFile)
        XCTAssertEqual(spotify.playlists.map(\.id), [empty.id, mixed.id])
        XCTAssertEqual(spotify.playlists.last?.tracks, [spotifyTrack])
        XCTAssertEqual(spotify.playlists.last?.episodes, [episode])
        XCTAssertEqual(youtube.playlists.map(\.id), [mixed.id])
        XCTAssertEqual(youtube.playlists.first?.tracks, [youtubeTrack])
        XCTAssertEqual(youtube.playlists.first?.episodes, [])
        XCTAssertEqual(spotify.artists, [spotifyArtist])
        XCTAssertEqual(youtube.artists, [youtubeArtist])
        XCTAssertTrue(spotify.isPinned(.playlist(mixed.id)))
        XCTAssertTrue(youtube.isPinned(.playlist(mixed.id)))
        XCTAssertTrue(spotify.hasHiddenPlaylists(on: .SPOTIFY))
        XCTAssertFalse(youtube.hasHiddenPlaylists(on: .SPOTIFY))
        XCTAssertEqual(youtube.frequentPlaylists().map(\.id), [mixed.id])
        XCTAssertThrowsError(try youtube.toggleTrack(spotifyTrack, in: mixed.id))

        try spotify.removePlaylist(mixed.id)
        let reopened = PersonalLibrary(file: spotifyFile, platform: .SPOTIFY, legacyFile: legacyFile)
        XCTAssertEqual(reopened.playlists.map(\.id), [empty.id])
        XCTAssertEqual(youtube.playlists.map(\.id), [mixed.id])
        XCTAssertEqual(legacy.playlists.last?.tracks, [spotifyTrack, youtubeTrack])
    }

    @MainActor
    func testEpisodeSelectionUpdatesMultiplePlaylistsWithoutDuplicates() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file, platform: .SPOTIFY)
        let first = PersonalPlaylist(title: "First")
        let second = PersonalPlaylist(title: "Second")
        try library.savePlaylist(first)
        try library.savePlaylist(second)
        let episode = SpotifyPodcastEpisode(id: "abcdefghijklmnopqrstuv", title: "Episode", description: "",
                                            artwork: nil, durationMs: 500_000, releaseDate: "", explicit: false, show: nil)
        try library.setMembership(for: episode, selected: [first.id, second.id])
        XCTAssertEqual(library.playlists.map(\.episodes), [[episode], [episode]])
        try library.setMembership(for: episode, selected: [second.id])
        let reopened = PersonalLibrary(file: file, platform: .SPOTIFY)
        XCTAssertEqual(reopened.playlists.filter { $0.contains(episode) }.map(\.id), [second.id])
        XCTAssertEqual(reopened.playlists.flatMap(\.episodes), [episode])
    }

    @MainActor
    func testPodcastMembershipAndFrequentlyPlayedPlaylistsSurviveReload() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let frequent = PersonalPlaylist(title: "Frequent")
        let occasional = PersonalPlaylist(title: "Occasional")
        let unused = PersonalPlaylist(title: "Unused")
        for playlist in [frequent, occasional, unused] { try library.savePlaylist(playlist) }
        let episode = SpotifyPodcastEpisode(id: "abcdefghijklmnopqrstuv", title: "An episode", description: "",
                                            artwork: nil, durationMs: 500_000, releaseDate: "", explicit: false, show: nil)
        try library.setMembership(for: episode, selected: [frequent.id])
        try library.setMembership(for: episode, selected: [frequent.id])
        try library.recordPlaylistPlayback(frequent.id)
        try library.recordPlaylistPlayback(frequent.id)
        try library.recordPlaylistPlayback(occasional.id)

        let reopened = PersonalLibrary(file: file)
        XCTAssertEqual(reopened.frequentPlaylists().map(\.id), [frequent.id, occasional.id])
        XCTAssertEqual(reopened.playlists.first { $0.id == frequent.id }?.episodes, [episode])
    }

    @MainActor
    func testOlderLibraryCanSavePinsAndRemovingAnItemClearsItsPin() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"playlists":[],"artists":[]}"#.utf8).write(to: file)
        let library = PersonalLibrary(file: file)
        let playlist = PersonalPlaylist(title: "Playlist")
        let artist = SavedArtist(platform: .SPOTIFY, card: CardItem(title: "Artist", kind: "artist", id: "artist"))
        try library.savePlaylist(playlist)
        try library.addArtists([artist])
        try library.togglePin(.playlist(playlist.id))
        try library.togglePin(.artist(artist.id))

        let reopened = PersonalLibrary(file: file)
        XCTAssertTrue(reopened.isPinned(.playlist(playlist.id)))
        XCTAssertTrue(reopened.isPinned(.artist(artist.id)))

        try reopened.removePlaylist(playlist.id)
        try reopened.removeArtist(artist)
        let afterRemoval = PersonalLibrary(file: file)
        XCTAssertTrue(afterRemoval.playlists.isEmpty)
        XCTAssertTrue(afterRemoval.artists.isEmpty)
        XCTAssertFalse(afterRemoval.isPinned(.playlist(playlist.id)))
        XCTAssertFalse(afterRemoval.isPinned(.artist(artist.id)))
    }

    @MainActor
    func testHiddenPlaylistsPersistAndAreRestoredByProvider() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let spotify = CardItem(id: "spotify:playlist:saved")
        let spotifyAlias = CardItem(id: "saved")
        let youtube = CardItem(id: "VLsaved")
        try library.togglePin(.providerPlaylist(spotify, on: .SPOTIFY))
        try library.hideProviderPlaylist(spotify, on: .SPOTIFY)
        try library.hideProviderPlaylist(youtube, on: .YOUTUBE)

        let reopened = PersonalLibrary(file: file)
        XCTAssertFalse(reopened.isPinned(.providerPlaylist(spotifyAlias, on: .SPOTIFY)))
        XCTAssertTrue(reopened.isHidden(.providerPlaylist(spotifyAlias, on: .SPOTIFY)))
        try reopened.restoreHiddenPlaylists(on: .SPOTIFY)
        XCTAssertFalse(reopened.isHidden(.providerPlaylist(spotify, on: .SPOTIFY)))
        XCTAssertTrue(reopened.isHidden(.providerPlaylist(youtube, on: .YOUTUBE)))
    }

    @MainActor
    func testSyncedArtistsUseCurrentMetadataAndCanBeHiddenAndRestored() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let saved = SavedArtist(platform: .SPOTIFY, card: CardItem(title: "Old name", kind: "artist", id: "same"))
        let spotify = SavedArtist(platform: .SPOTIFY, card: CardItem(title: "New name", kind: "artist", id: "same"))
        let youtube = SavedArtist(platform: .YOUTUBE, card: CardItem(title: "Another artist", kind: "artist", id: "same"))
        try library.addArtists([saved])

        XCTAssertEqual(library.visibleArtists(including: [spotify, youtube]), [spotify, youtube])
        try library.removeArtist(spotify, hideFromProvider: true)
        let reopened = PersonalLibrary(file: file)
        XCTAssertEqual(reopened.visibleArtists(including: [spotify, youtube]), [youtube])

        try reopened.addArtists([spotify])
        XCTAssertEqual(reopened.visibleArtists(including: [spotify, youtube]), [spotify, youtube])
    }

    @MainActor
    func testOpeningLocalOrProviderPlaylistKeepsLibraryOrder() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let old = PersonalPlaylist(title: "Old")
        let newer = PersonalPlaylist(title: "Newer")
        let pinned = SavedArtist(platform: .SPOTIFY, card: CardItem(title: "Pinned", kind: "artist", id: "artist"))
        let oldEntry = LibraryEntry.playlist(old)
        let newerEntry = LibraryEntry.playlist(newer)
        let pinnedEntry = LibraryEntry.artist(pinned)
        try library.savePlaylist(old, addedAt: Date(timeIntervalSince1970: 100))
        try library.savePlaylist(newer, addedAt: Date(timeIntervalSince1970: 200))
        try library.savePlaylist(old, addedAt: Date(timeIntervalSince1970: 300))
        let provider = LibraryEntry.providerPlaylist(CardItem(title: "Remote", id: "remote"), .SPOTIFY)
        try library.recordOpening(oldEntry.id, at: Date(timeIntervalSince1970: 400))
        try library.recordOpening(provider.id, at: Date(timeIntervalSince1970: 500))
        try library.togglePin(pinnedEntry.id)

        let reopened = PersonalLibrary(file: file)
        let entries = [newerEntry, oldEntry, pinnedEntry, provider]
        let expected = [pinnedEntry.id, newerEntry.id, oldEntry.id, provider.id]
        XCTAssertEqual(reopened.orderedEntries(entries, by: .recent).map(\.id), expected)
        XCTAssertEqual(reopened.orderedEntries(entries, by: .recentlyAdded).map(\.id), expected)
    }

    @MainActor
    func testAlphabeticalSortUsesTitlesAndRecentlyAddedUsesEntryOrder() {
        let file = temporaryFile()
        let library = PersonalLibrary(file: file)
        let first = LibraryEntry.providerPlaylist(CardItem(title: "Zebra", subtitle: "Alice", id: "a"), .SPOTIFY)
        let second = LibraryEntry.providerPlaylist(CardItem(title: "Bird", subtitle: "Zoe", id: "b"), .SPOTIFY)
        let last = LibraryEntry.providerPlaylist(CardItem(title: "Ant", id: "c"), .YOUTUBE)
        let entries = [last, second, first]

        XCTAssertEqual(library.orderedEntries(entries, by: .alphabetical).map(\.id), [last.id, second.id, first.id])
        XCTAssertEqual(library.orderedEntries(entries, by: .recentlyAdded).map(\.id), entries.map(\.id))
    }

    @MainActor
    func testSelectingPlaylistsDoesNotDuplicateProviderAliasesAndPersistsAcrossLaunches() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let first = PersonalPlaylist(title: "First")
        let second = PersonalPlaylist(title: "Second")
        try library.savePlaylist(first)
        try library.savePlaylist(second)

        let track = TrackItem(id: "NKrBzHU_6Fk", title: "Track")
        let alias = TrackItem(id: "yt:NKrBzHU_6Fk", title: "Track")
        try library.setMembership(for: track, selected: [first.id, second.id])
        try library.setMembership(for: alias, selected: [second.id])

        let reopened = PersonalLibrary(file: file)
        XCTAssertEqual(reopened.playlists.first { $0.id == first.id }?.tracks, [])
        XCTAssertEqual(reopened.playlists.first { $0.id == second.id }?.tracks, [track])
    }

    @MainActor
    func testEditingMetadataKeepsTracksAddedAfterTheEditorOpened() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        var draft = PersonalPlaylist(title: "Before")
        try library.savePlaylist(draft)
        let track = TrackItem(id: "NKrBzHU_6Fk", title: "Track")
        try library.toggleTrack(track, in: draft.id)
        draft.title = "After"
        draft.description = "Description"
        draft.cover = Data([1, 2, 3])
        try library.savePlaylist(draft)

        let saved = PersonalLibrary(file: file).playlists.first
        XCTAssertEqual(saved?.title, "After")
        XCTAssertEqual(saved?.description, "Description")
        XCTAssertEqual(saved?.cover, draft.cover)
        XCTAssertEqual(saved?.tracks, [track])
    }

    @MainActor
    func testImportKeepsTheOriginalAndRemovesDevicePaths() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let track = TrackItem(id: "NKrBzHU_6Fk", title: "Track", thumb: "file:///cache/artwork.png", localPath: "/cache/track.m4a")
        let playlist = PersonalPlaylist(title: "Playlist", description: "Description", tracks: [track, track])
        try library.savePlaylist(playlist)
        let shared = file.deletingLastPathComponent().appendingPathComponent("Shared.spotubeplaylist")
        try JSONEncoder().encode(playlist).write(to: shared)
        let importedID = try library.importPlaylist(from: shared)

        XCTAssertNotEqual(importedID, playlist.id)
        let imported = try XCTUnwrap(library.playlists.first { $0.id == importedID })
        XCTAssertEqual(imported.description, "Description")
        XCTAssertEqual(imported.tracks.count, 1)
        XCTAssertNil(imported.tracks.first?.localPath)
        XCTAssertNil(imported.tracks.first?.thumb)
        XCTAssertEqual(library.playlists.first { $0.id == playlist.id }?.tracks.first?.localPath, "/cache/track.m4a")
    }

    @MainActor
    func testSavedArtistsAreUniquePerProviderAcrossLaunches() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = PersonalLibrary(file: file)
        let card = CardItem(title: "Artist", kind: "artist", id: "artist-id")
        let youtube = SavedArtist(platform: .YOUTUBE, card: card)
        let spotify = SavedArtist(platform: .SPOTIFY, card: card)
        try library.addArtists([youtube, youtube, spotify])

        XCTAssertEqual(PersonalLibrary(file: file).artists, [youtube, spotify])
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Library.json")
    }
}
