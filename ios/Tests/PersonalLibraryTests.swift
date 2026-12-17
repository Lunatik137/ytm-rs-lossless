import XCTest
@testable import YtmRsLossless

final class PersonalLibraryTests: XCTestCase {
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
