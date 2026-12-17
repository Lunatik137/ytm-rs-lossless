import XCTest
@testable import YtmRsLossless

final class PersonalLibraryTests: XCTestCase {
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
        try library.savePlaylist(draft)

        XCTAssertEqual(library.playlists.first?.title, "After")
        XCTAssertEqual(library.playlists.first?.description, "Description")
        XCTAssertEqual(library.playlists.first?.tracks, [track])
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
