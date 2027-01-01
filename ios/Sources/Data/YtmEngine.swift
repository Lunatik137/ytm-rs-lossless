import Foundation
import CryptoKit

final class YtmEngine {
    static let origin = "https://music.youtube.com"
    static let webRemixVersion = "1.20260401.01.00"
    static let consentCookie = "SOCS=CAISAiAD"
    static let visionOsUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    static let iosProducerUA =
        "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"
    static let androidVrUA =
        "com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"

    private static func squareCrop(_ opts: String) -> Bool {
        let parts = opts.split(separator: "-").map(String.init)
        guard parts.contains("p") || parts.contains("c") else { return false }
        if parts.contains(where: { $0.hasPrefix("s") && Int($0.dropFirst()) != nil }) {
            return true
        }
        let w = parts.compactMap { $0.hasPrefix("w") ? Int($0.dropFirst()) : nil }.first
        let h = parts.compactMap { $0.hasPrefix("h") ? Int($0.dropFirst()) : nil }.first
        return w != nil && w == h
    }

    static func upscaleThumb(_ url: String?, px: Int = 720) -> String? {
        guard let url, !url.isEmpty else { return url }
        if url.contains("googleusercontent.com") || url.contains("ggpht.com"),
           let eq = url.lastIndex(of: "=") {
            let tail = String(url[url.index(after: eq)...])
            if !tail.contains("/") {
                let crop = squareCrop(tail) ? "-p" : ""
                return "\(url[..<eq])=w\(px)-h\(px)\(crop)-l90-rj"
            }
        }
        if url.contains("i.ytimg.com/vi/") || url.contains("i.ytimg.com/vi_webp/") {
            let base = url.split(separator: "?", maxSplits: 1).first.map(String.init) ?? url
            if base.hasSuffix("/default.jpg") {
                return String(base.dropLast("/default.jpg".count)) + "/hqdefault.jpg"
            }
            if base.hasSuffix("/mqdefault.jpg") {
                return String(base.dropLast("/mqdefault.jpg".count)) + "/hqdefault.jpg"
            }
            if base.hasSuffix("/default.webp") {
                return String(base.dropLast("/default.webp".count)) + "/hqdefault.webp"
            }
            if base.hasSuffix("/mqdefault.webp") {
                return String(base.dropLast("/mqdefault.webp".count)) + "/hqdefault.webp"
            }
        }
        return url
    }

    private let session: URLSession
    private let lock = NSLock()
    private var _cookie: String?

    var cookie: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _cookie
        }
        set {
            lock.lock()
            _cookie = newValue
            lock.unlock()
        }
    }

    var isSignedIn: Bool {
        extractSapisid(cookie) != nil
    }

    private func extractSapisid(_ ck: String?) -> String? {
        Self.extractSapisidStatic(ck)
    }

    init(session: URLSession) {
        self.session = session
    }

    func home(mood: String = "Tất cả", previous: [ShelfItem] = [],
              firstPage: (@MainActor (YtmHomeResponse) -> Void)? = nil) async throws -> YtmHomeResponse {
        let account = cookie
        let body = ["browseId": "FEmusic_home"]
        var page = try await callWebRemix("browse", body: body, forAccount: account, homePage: true)
        let visitor = JsonSafe.string(JsonSafe.dict(page["responseContext"])?["visitorData"])
        if mood != "Tất cả" {
            guard let params = findMoodParam(page, mood: mood) else {
                throw NSError(domain: "YtmEngine", code: -4, userInfo: [
                    NSLocalizedDescriptionKey: "YouTube Music hiện chưa có đề xuất cho mục này."
                ])
            }
            page = try await callWebRemix("browse", body: ["browseId": "FEmusic_home", "params": params],
                                          forAccount: account, homePage: true, visitor: visitor)
        }
        var shelves: [ShelfItem] = []
        collectShelves(page, into: &shelves)
        var seen = Set<String>()
        var partial = false
        if let firstPage, !shelves.isEmpty, YtmHomeFeed.continuation(page) != nil {
            await firstPage(homeResponse(shelves, previous: previous, partial: true))
        }
        // Bound the number of round trips and keep usable pages on partial failure.
        for _ in 0..<3 {
            guard let cursor = YtmHomeFeed.continuation(page), !cursor.isEmpty,
                  seen.insert(cursor).inserted else { break }
            try Task.checkCancellation()
            guard let next = try? await callWebRemix("browse", body: ["continuation": cursor],
                                                     forAccount: account, homePage: true, visitor: visitor),
                  let continuation = JsonSafe.dict(next["continuationContents"]) else {
                partial = true
                break
            }
            collectShelves(continuation, into: &shelves)
            page = next
        }
        try Task.checkCancellation()
        guard !shelves.isEmpty else {
            throw NSError(domain: "YtmEngine", code: -5, userInfo: [
                NSLocalizedDescriptionKey: "Chưa tải được đề xuất từ YouTube Music. Hãy thử lại."
            ])
        }
        return homeResponse(shelves, previous: previous, partial: partial)
    }

    private func homeResponse(_ shelves: [ShelfItem], previous: [ShelfItem], partial: Bool) -> YtmHomeResponse {
        let merged = YtmHomeFeed.merge(shelves, previous: previous, partial: partial)
        let picks = merged.first { $0.title == "Phát nhanh" }?.tracks ?? []
        let tracks = picks.isEmpty ? merged.flatMap(\.tracks) : picks
        return YtmHomeResponse(quickPicks: deduplicateTracks(tracks, limit: 14), shelves: merged)
    }

    func suggestions(_ query: String) async throws -> SuggestResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return SuggestResponse() }
        let root = try await callWebRemix("music/get_search_suggestions", body: ["input": q])
        var terms: [SuggestTerm] = []
        var hits: [CardItem] = []
        collectSuggestions(root, terms: &terms, hits: &hits)

        var seen = Set<String>()
        var uniqTerms: [SuggestTerm] = []
        for t in terms {
            let k = t.text.lowercased()
            if seen.insert(k).inserted {
                uniqTerms.append(t)
                if uniqTerms.count >= 8 { break }
            }
        }
        return SuggestResponse(suggestions: uniqTerms, hits: Array(hits.prefix(6)))
    }

    // Only submitted searches need all six categories. Background matches use search(_:).
    func searchResults(_ query: String) async throws -> SearchResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return SearchResponse() }
        async let songPage = try? callWebRemix("search", body: [
            "query": q, "params": "EgWKAQIIAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        ])
        async let videoPage = try? searchVideos(q)
        async let artists = searchCards(q, filter: "EgWKAQIgAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D", kind: "artist")
        async let albums = searchCards(q, filter: "EgWKAQIYAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D", kind: "album")
        async let playlists = searchCards(q, filter: "EgeKAQQoADgBahIQAxAEEAkQDhAKEAUQERAQEBU%3D", kind: "playlist")
        async let community = searchCards(q, filter: "EgeKAQQoAEABahIQAxAEEAkQDhAKEAUQERAQEBU%3D", kind: "playlist")
        let root = await songPage
        var songs = parseSearchSongs(root ?? [:])
        var overview: [String: Any]?
        try Task.checkCancellation()
        if songs.isEmpty {
            overview = try? await callWebRemix("search", body: ["query": q])
            songs = parseSearchSongs(overview ?? [:], includeTopCard: true)
        }
        let (videoRows, artistRows, albumRows, playlistRows, communityRows) =
            await (videoPage, artists, albums, playlists, community)
        try Task.checkCancellation()
        if root == nil && overview == nil && videoRows == nil && artistRows.isEmpty && albumRows.isEmpty &&
            playlistRows.isEmpty && communityRows.isEmpty { throw URLError(.badServerResponse) }
        var shelves: [ShelfItem] = []
        if let overview { collectShelves(overview, into: &shelves) }
        func cards(_ rows: [CardItem], _ kind: String) -> [CardItem] {
            rows.isEmpty ? deduplicateCards(shelves.flatMap { $0.cards }.filter { $0.kind == kind }, limit: Int.max) : rows
        }
        return SearchResponse(query: q, tracks: songs, videos: videoRows ?? [],
                              albums: cards(albumRows, "album"), artists: cards(artistRows, "artist"),
                              playlists: cards(playlistRows, "playlist"), community: communityRows)
    }

    private func searchCards(_ query: String, filter: String, kind: String) async -> [CardItem] {
        guard let root = try? await callWebRemix("search", body: ["query": query, "params": filter]) else { return [] }
        return parseSearchCards(root, kind: kind)
    }

    func parseSearchCards(_ root: [String: Any], kind: String) -> [CardItem] {
        var shelves: [ShelfItem] = []
        collectShelves(root, into: &shelves)
        return deduplicateCards(shelves.flatMap { $0.cards }.filter { $0.kind == kind }, limit: Int.max)
    }

    func search(_ query: String) async throws -> SearchResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return SearchResponse() }
        async let songPage = try? callWebRemix("search", body: [
            "query": q, "params": "EgWKAQIIAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        ])
        async let videoPage = try? searchVideos(q)
        let generalRoot = try? await callWebRemix("search", body: ["query": q])
        let songRoot = await songPage
        let videoResults = await videoPage
        guard generalRoot != nil || songRoot != nil || videoResults != nil else {
            try Task.checkCancellation()
            throw URLError(.badServerResponse)
        }
        var songTracks: [TrackItem] = []
        if let songRoot {
            collectAllTracks(songRoot, into: &songTracks)
        }
        let videos = videoResults ?? []
        let root = generalRoot ?? [:]
        var shelves: [ShelfItem] = []
        collectShelves(root, into: &shelves)

        var topHits: [TrackItem] = []
        collectCardShelfTracks(root, into: &topHits)

        var tracks: [TrackItem] = topHits
        var albums: [CardItem] = []
        var playlists: [CardItem] = []

        for shelf in shelves {
            let tLower = shelf.title.lowercased()
            for tr in shelf.tracks {
                if tLower.contains("album") {
                    albums.append(CardItem(title: tr.title, subtitle: tr.artist, thumb: tr.thumb, kind: "album", id: tr.id))
                } else if tLower.contains("playlist") {
                    playlists.append(CardItem(title: tr.title, subtitle: tr.artist, thumb: tr.thumb, kind: "playlist", id: tr.id))
                } else if !tLower.contains("artist") && !tr.id.isEmpty && !tr.id.hasPrefix("UC") && !tr.id.hasPrefix("MPRE") && !tr.id.hasPrefix("VL") {
                    tracks.append(tr)
                }
            }
            for c in shelf.cards {
                switch c.kind.lowercased() {
                case "album":
                    albums.append(c)
                case "playlist":
                    playlists.append(c)
                case "song", "video":
                    if let tr = c.track { tracks.append(tr) }
                default:
                    break
                }
            }
        }

        if tracks.isEmpty {
            collectAllTracks(root, into: &tracks)
        }

        let videoIDs = Set(videos.map(\.id))
        let songs = deduplicateTracks(songTracks.isEmpty ? tracks.filter { !videoIDs.contains($0.id) } : songTracks, limit: 25)
        let songIDs = Set(songs.map(\.id))
        return SearchResponse(
            query: q,
            tracks: songs,
            videos: deduplicateTracks(videos.filter { !songIDs.contains($0.id) }, limit: 12),
            albums: deduplicateCards(albums, limit: 15),
            artists: parseArtistSearchPage(root).artists,
            playlists: deduplicateCards(playlists, limit: 15)
        )
    }

    func parseSearchSongs(_ root: [String: Any], includeTopCard: Bool = false) -> [TrackItem] {
        var rows: [TrackItem] = []
        if includeTopCard { collectCardShelfTracks(root, into: &rows) }
        collectAllTracks(root, into: &rows)
        return deduplicateTracks(rows)
    }

    func searchArtists(_ query: String, continuation: String? = nil) async throws -> ArtistSearchPage {
        let filter = "EgWKAQIgAWoMEA4QChADEAQQCRAF"
        if let continuation {
            let root = try await callWebRemix("search", body: ["query": query, "params": filter], continuation: continuation)
            return parseArtistSearchPage(root)
        }

        let page = try await firstArtistPage(query, filter: filter)
        let hasLongerMatch = page.artists.contains {
            $0.title.count > query.count && ArtistSearchPage.name($0.title, startsWith: query)
        }
        if query.count < 2 || hasLongerMatch {
            return page
        }
        let hasExactMatch = page.artists.contains { $0.title.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        if hasExactMatch && query.count > 5 {
            return page
        }

        guard let suggestions = try? await suggestions(query) else {
            try Task.checkCancellation()
            return page
        }
        var matches = suggestions.hits.filter {
            $0.kind == "artist" && ArtistSearchPage.name($0.title, startsWith: query)
        }
        if matches.isEmpty, let completion = suggestions.suggestions.first(where: {
            $0.text.count > query.count && ArtistSearchPage.name($0.text, startsWith: query)
        }), let completedPage = try? await firstArtistPage(completion.text, filter: filter) {
            matches = completedPage.artists.filter { ArtistSearchPage.name($0.title, startsWith: query) }
        }
        try Task.checkCancellation()
        return ArtistSearchPage(artists: ArtistSearchPage.ranked(page.artists + matches, for: query), continuation: page.continuation)
    }

    private func firstArtistPage(_ query: String, filter: String) async throws -> ArtistSearchPage {
        let filtered = try? await callWebRemix("search", body: ["query": query, "params": filter])
        try Task.checkCancellation()
        if let filtered {
            let page = parseArtistSearchPage(filtered)
            if !page.artists.isEmpty || page.continuation != nil { return page }
        }
        let root = try await callWebRemix("search", body: ["query": query])
        return ArtistSearchPage(artists: parseArtistSearchPage(root).artists, continuation: nil)
    }

    func searchVideos(_ query: String) async throws -> [TrackItem] {
        let root = try await callWebRemix("search", body: [
            "query": query, "params": "EgWKAQIQAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D"
        ])
        var tracks: [TrackItem] = []
        collectAllTracks(root, into: &tracks)
        return deduplicateTracks(tracks).map { track in
            var video = track
            video.youtubeVideoOnly = true
            return video
        }
    }

    func lyrics(for videoID: String) async throws -> String? {
        let next = try await callWebRemix("next", body: ["videoId": videoID], authenticated: false)
        let contents = JsonSafe.dict(next["contents"])
        let watch = JsonSafe.dict(contents?["singleColumnMusicWatchNextResultsRenderer"])
        let tabbed = JsonSafe.dict(watch?["tabbedRenderer"])
        let renderer = JsonSafe.dict(tabbed?["watchNextTabbedResultsRenderer"])
        let browseID = JsonSafe.dictArray(renderer?["tabs"]).lazy.compactMap { tab -> String? in
            let endpoint = JsonSafe.dict(JsonSafe.dict(tab["tabRenderer"])?["endpoint"])
            return JsonSafe.string(JsonSafe.dict(endpoint?["browseEndpoint"])?["browseId"])
        }.first { $0.hasPrefix("MPLY") }
        guard let browseID else { return nil }
        let page = try await callWebRemix("browse", body: ["browseId": browseID], authenticated: false)
        let sections = JsonSafe.dict(JsonSafe.dict(page["contents"])?["sectionListRenderer"])
        let text = JsonSafe.dictArray(sections?["contents"]).map {
            runsText(JsonSafe.dict($0["musicDescriptionShelfRenderer"])?["description"])
        }.filter { !$0.isEmpty }.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    func validateLogin() async throws {
        guard let account = cookie, isSignedIn else { return }
        let response = try await callWebRemix("browse", body: ["browseId": "FEmusic_library_corpus_artists"],
                                              forAccount: account)
        if JsonSafe.bool(JsonSafe.dict(response["responseContext"])?["loggedOut"]) == true {
            throw LoginFailure.expired
        }
    }

    func subscribedArtists() async throws -> [CardItem] {
        guard isSignedIn else { throw URLError(.userAuthenticationRequired) }
        try Task.checkCancellation()
        let libraryBody = ["browseId": "FEmusic_library_corpus_artists"]
        let response = try await callWebRemix("browse", body: libraryBody)
        var page = try parseSubscribedArtistsPage(response)
        var cursors = Set<String>()
        var ids = Set<String>()
        var artists: [CardItem] = []
        while true {
            try Task.checkCancellation()
            artists.append(contentsOf: page.artists.filter { ids.insert($0.id).inserted })
            guard let cursor = page.continuation else { return artists }
            guard cursors.insert(cursor).inserted else { throw URLError(.badServerResponse) }
            do {
                let response = try await callWebRemix("browse", body: ["continuation": cursor])
                page = try parseSubscribedArtistsPage(response, isContinuation: true)
            } catch {
                try Task.checkCancellation()
                let response = try await callWebRemix("browse", body: libraryBody, continuation: cursor)
                page = try parseSubscribedArtistsPage(response, isContinuation: true)
            }
        }
    }

    func setArtistFollowing(_ id: String, following: Bool) async throws {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard id.range(of: #"^UC[a-zA-Z0-9_-]{22}$"#, options: .regularExpression) != nil else {
            throw URLError(.badURL)
        }
        let endpoint = following ? "subscription/subscribe" : "subscription/unsubscribe"
        let response = try await callWebRemix(endpoint, body: ["channelIds": [id]], forAccount: account)
        try checkLibraryWrite(response)
    }

    func ownsLibraryPlaylist(_ browseID: String) async throws -> Bool {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let id = try YtmLibraryPlaylist.id(browseID)
        let response = try await callWebRemix("browse", body: ["browseId": "VL" + id], forAccount: account)
        return try YtmLibraryPlaylist.isOwned(response, id: id)
    }

    func removeLibraryPlaylist(_ browseID: String, deleteOwned: Bool) async throws {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let id = try YtmLibraryPlaylist.id(browseID)
        let response: [String: Any]
        if deleteOwned {
            response = try await callWebRemix("playlist/delete", body: ["playlistId": id], forAccount: account)
        } else {
            response = try await callWebRemix("like/removelike", body: ["target": ["playlistId": id]], forAccount: account)
        }
        try checkLibraryWrite(response)
    }

    private func checkLibraryWrite(_ response: [String: Any]) throws {
        guard response["error"] == nil, response["errors"] == nil,
              JsonSafe.string(response["status"]).map({ $0 == "STATUS_SUCCEEDED" }) ?? true else {
            throw URLError(.badServerResponse)
        }
    }

    func parseSubscribedArtistsPage(_ response: [String: Any], isContinuation: Bool = false) throws -> ArtistSearchPage {
        if !isContinuation, let contents = JsonSafe.dict(response["contents"]), !contents.isEmpty {
            return parseArtistPage(contents, includeSubscribedChannels: true)
        }
        if isContinuation {
            if let shelf = JsonSafe.dict(JsonSafe.dict(response["continuationContents"])?["musicShelfContinuation"]) {
                return parseArtistPage(shelf, includeSubscribedChannels: true)
            }
            let actions = JsonSafe.dictArray(response["onResponseReceivedActions"])
                + JsonSafe.dictArray(response["onResponseReceivedEndpoints"])
            let appended = actions.compactMap { action in
                let append = JsonSafe.dict(action["appendContinuationItemsAction"])
                return JsonSafe.array(append?["continuationItems"])
            }
            if !appended.isEmpty {
                return parseArtistPage(["items": appended.flatMap { $0 }], includeSubscribedChannels: true)
            }
        }
        throw URLError(.badServerResponse)
    }

    func library() async -> YtmLibraryResponse {
        guard isSignedIn else { return YtmLibraryResponse() }
        var liked: [TrackItem] = []
        if let likedRoot = try? await callWebRemix("browse", body: ["browseId": "FEmusic_liked_videos"]) {
            collectAllTracks(likedRoot, into: &liked)
        }
        var playlists: [CardItem] = []
        if let plRoot = try? await callWebRemix("browse", body: ["browseId": "FEmusic_liked_playlists"]) {
            collectTwoRowCards(plRoot, into: &playlists, defaultKind: "playlist")
        }
        return YtmLibraryResponse(
            liked: deduplicateTracks(liked, limit: 200),
            playlists: deduplicateCards(playlists.filter { $0.id != "LM" }, limit: 100)
        )
    }

    func fetchHistoryEvents() async -> [ListeningEvent] {
        guard let account = cookie, isSignedIn,
              let root = try? await callWebRemix("browse", body: ["browseId": "FEmusic_history"], forAccount: account) else {
            return []
        }
        var shelves: [ShelfItem] = []
        collectShelves(root, into: &shelves)

        let now = Date()
        let cal = Calendar.current
        var results: [ListeningEvent] = []

        func bucketBaseDate(for title: String, shelfIndex: Int) -> Date {
            let low = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            if low.contains("hom nay") || low.contains("today") {
                return now
            }
            if low.contains("hom qua") || low.contains("yesterday") {
                return cal.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86400)
            }
            if low.contains("tuan nay") || low.contains("this week") {
                return cal.date(byAdding: .day, value: -2, to: now) ?? now.addingTimeInterval(-172800)
            }
            if low.contains("tuan truoc") || low.contains("last week") {
                return cal.date(byAdding: .day, value: -8, to: now) ?? now.addingTimeInterval(-691200)
            }
            if low.contains("thang nay") || low.contains("this month") {
                return cal.date(byAdding: .day, value: -12, to: now) ?? now.addingTimeInterval(-1036800)
            }
            return cal.date(byAdding: .day, value: -(shelfIndex * 3), to: now) ?? now
        }

        for (shelfIdx, shelf) in shelves.enumerated() {
            let baseDate = bucketBaseDate(for: shelf.title, shelfIndex: shelfIdx)
            let tracks = shelf.tracks.isEmpty ? shelf.cards.compactMap(\.track) : shelf.tracks
            for (idx, track) in tracks.prefix(40).enumerated() {
                guard !track.id.isEmpty, !track.title.isEmpty else { continue }
                let ts = baseDate.addingTimeInterval(TimeInterval(-idx * 190))
                let dur = max(0, track.effectiveDurationSec)
                let art = track.thumb ?? ""
                results.append(ListeningEvent(
                    id: "yt:\(shelfIdx):\(idx):\(track.id)",
                    platform: .YOUTUBE,
                    mediaType: .track,
                    actionType: .played,
                    itemId: track.id,
                    title: track.title,
                    artist: track.artist,
                    artistId: nil,
                    artworkUrl: art,
                    durationSec: dur,
                    listenedSec: dur > 0 ? dur : 180,
                    remainingSec: nil,
                    contextType: .single,
                    contextId: nil,
                    contextTitle: nil,
                    contextArtwork: art,
                    timestamp: ts,
                    isRemoteImport: true,
                    track: track
                ))
            }
        }
        return results
    }

    func collection(browseId: String, kind: String, fallbackTitle: String, fallbackThumb: String?) async throws -> CollectionDetail {
        let root = try await callWebRemix("browse", body: ["browseId": browseId])
        var tracks: [TrackItem] = []
        collectAllTracks(root, into: &tracks)
        let title = findHeaderText(root, key: "title") ?? fallbackTitle
        let sub = findHeaderText(root, key: "subtitle") ?? kind.capitalized
        let thumb = findFirstThumb(root) ?? fallbackThumb
        return CollectionDetail(
            id: browseId,
            kind: kind,
            title: title,
            subtitle: sub,
            thumb: thumb,
            tracks: deduplicateTracks(tracks, limit: 300),
            platform: .YOUTUBE,
            playlistDescription: kind == "playlist" ? findHeaderText(root, key: "description") : nil
        )
    }

    func createPlaylist(title: String) async throws -> String {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let body = ["title": title, "description": "", "privacyStatus": "PRIVATE"]
        let response = try await callWebRemix("playlist/create", body: body, forAccount: account)
        guard let id = JsonSafe.string(response["playlistId"]), !id.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return "VL" + (try YtmLibraryPlaylist.id(id))
    }

    func addToPlaylist(_ playlist: CardItem, track: TrackItem) async throws {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard let videoId = track.youtubeVideoID else { throw URLError(.badURL) }
        try await editPlaylist(playlist.id, actions: [["action": "ACTION_ADD_VIDEO", "addedVideoId": videoId,
                                                       "dedupeOption": "DEDUPE_OPTION_DROP_DUPLICATE"]], account: account)
    }

    func updatePlaylist(_ playlistID: String, title: String, description: String?) async throws {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        var actions = [["action": "ACTION_SET_PLAYLIST_NAME", "playlistName": title]]
        if let description {
            actions.append(["action": "ACTION_SET_PLAYLIST_DESCRIPTION", "playlistDescription": description])
        }
        try await editPlaylist(playlistID, actions: actions, account: account)
    }

    func removePlaylistTrack(_ track: TrackItem, from browseID: String) async throws {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard let videoID = track.youtubeVideoID else { throw URLError(.badURL) }
        let id = try YtmLibraryPlaylist.id(browseID)
        let response = try await callWebRemix("browse", body: ["browseId": "VL" + id], forAccount: account)
        let actions = YtmLibraryPlaylist.removalActions(in: response, videoID: videoID)
        guard !actions.isEmpty else { throw URLError(.badServerResponse) }
        try await editPlaylist(id, actions: actions, account: account)
    }

    func editPlaylistItems(_ detail: CollectionDetail, tracks: [TrackItem]) async throws {
        guard let account = cookie, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let id = try YtmLibraryPlaylist.id(detail.id)
        let response = try await callWebRemix("browse", body: ["browseId": "VL" + id], forAccount: account)
        guard try YtmLibraryPlaylist.isOwned(response, id: id) else { throw PlaylistEditError.changed }
        let original = detail.tracks.compactMap(\.youtubeVideoID)
        let desired = tracks.compactMap(\.youtubeVideoID)
        guard original.count == detail.tracks.count, desired.count == tracks.count,
              Set(original).count == original.count else { throw PlaylistEditError.ambiguous }
        let plan = try PlaylistEditPlan(original: original, desired: desired)
        var actions: [[String: String]] = []
        var cache: [String: String] = [:]
        func itemID(_ video: String) throws -> String {
            if let value = cache[video] { return value }
            let matches = YtmLibraryPlaylist.removalActions(in: response, videoID: video)
            guard matches.count == 1, let value = matches[0]["setVideoId"] else { throw PlaylistEditError.ambiguous }
            cache[video] = value
            return value
        }
        for video in plan.removed {
            actions.append(["action": "ACTION_REMOVE_VIDEO", "removedVideoId": video, "setVideoId": try itemID(video)])
        }
        var current = original.filter { desired.contains($0) }
        for move in plan.moves {
            var action = ["action": "ACTION_MOVE_VIDEO_BEFORE", "setVideoId": try itemID(current[move.from])]
            if move.before < current.count { action["movedSetVideoIdSuccessor"] = try itemID(current[move.before]) }
            actions.append(action)
            let video = current.remove(at: move.from)
            current.insert(video, at: move.before > move.from ? move.before - 1 : move.before)
        }
        if !actions.isEmpty { try await editPlaylist(id, actions: actions, account: account) }
    }

    private func editPlaylist(_ playlistID: String, actions: [[String: String]], account: String) async throws {
        let id = try YtmLibraryPlaylist.id(playlistID)
        let response = try await callWebRemix("browse/edit_playlist", body: ["playlistId": id, "actions": actions], forAccount: account)
        guard JsonSafe.string(response["status"]) == "STATUS_SUCCEEDED" else {
            throw URLError(.badServerResponse)
        }
    }

    func radio(for track: TrackItem) async throws -> [TrackItem] {
        let id = track.id.hasPrefix("yt:") ? String(track.id.dropFirst(3)) : track.id
        let response = try await callWebRemix("next", body: ["videoId": id, "playlistId": "RDAMVM" + id])
        var tracks: [TrackItem] = []
        collectAllTracks(response, into: &tracks)
        return deduplicateTracks(tracks)
    }

    func setLiked(videoId: String, like: Bool) async -> Bool {
        guard isSignedIn else { return false }
        let cleanId = (videoId.hasPrefix("yt:") ? String(videoId.dropFirst(3)) : videoId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }
        let endpoint = like ? "like/like" : "like/removelike"
        return (try? await callWebRemix(endpoint, body: ["target": ["videoId": cleanId]])) != nil
    }

    func resolveAudioStream(videoId: String, fallbackMs: Int64 = 0) async throws -> ResolvedAudio {
        let cleanId = (videoId.hasPrefix("yt:") ? String(videoId.dropFirst(3)) : videoId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else {
            throw NSError(domain: "YtmEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Thiếu YouTube video ID"])
        }

        // 1. VISIONOS client (provides AAC audio/mp4 + HLS playable directly on iOS AVPlayer)
        let visionBody: [String: Any] = [
            "videoId": cleanId,
            "context": [
                "client": [
                    "clientName": "VISIONOS",
                    "clientVersion": "1.02",
                    "deviceMake": "Apple",
                    "deviceModel": "RealityDevice17,1",
                    "osName": "visionOS",
                    "osVersion": "26.5.23O471",
                    "platform": "MOBILE",
                    "hl": "en",
                    "gl": "US"
                ]
            ]
        ]
        let visionRes = try? await callPlayer(body: visionBody, clientName: "101", clientVersion: "1.02", userAgent: Self.visionOsUA)
        if let res = visionRes, let audio = extractStreamFromPlayer(res, videoID: cleanId, fallbackMs: fallbackMs) {
            return audio
        }

        // 2. IOS_PRODUCER client (Apple-native AAC m4a/HLS)
        let iosBody: [String: Any] = [
            "videoId": cleanId,
            "context": [
                "client": [
                    "clientName": "IOS_PRODUCER",
                    "clientVersion": "0.147.945",
                    "deviceMake": "Apple",
                    "deviceModel": "iPhone16,2",
                    "osName": "iOS",
                    "osVersion": "18.3.2",
                    "platform": "MOBILE",
                    "hl": "en",
                    "gl": "US"
                ]
            ]
        ]
        let iosRes = try? await callPlayer(body: iosBody, clientName: "92", clientVersion: "0.147.945", userAgent: Self.iosProducerUA)
        if let res = iosRes, let audio = extractStreamFromPlayer(res, videoID: cleanId, fallbackMs: fallbackMs) {
            return audio
        }

        // 3. ANDROID_VR client (filtering to AAC/mp4 or HLS on iOS)
        let vrBody: [String: Any] = [
            "videoId": cleanId,
            "context": [
                "client": [
                    "clientName": "ANDROID_VR",
                    "clientVersion": "1.61.48",
                    "deviceMake": "Oculus",
                    "deviceModel": "Quest 3",
                    "osName": "Android",
                    "osVersion": "12L",
                    "platform": "MOBILE",
                    "hl": "en",
                    "gl": "US"
                ]
            ]
        ]
        let vrRes = try await callPlayer(body: vrBody, clientName: "28", clientVersion: "1.61.48", userAgent: Self.androidVrUA)
        if let audio = extractStreamFromPlayer(vrRes, videoID: cleanId, fallbackMs: fallbackMs) {
            return audio
        }

        let r1 = JsonSafe.string(JsonSafe.dict(visionRes?["playabilityStatus"])?["reason"])
        let r2 = JsonSafe.string(JsonSafe.dict(iosRes?["playabilityStatus"])?["reason"])
        let r3 = JsonSafe.string(JsonSafe.dict(vrRes["playabilityStatus"])?["reason"])
        throw NSError(domain: "YtmEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: r1 ?? r2 ?? r3 ?? "Không tìm thấy luồng phát cho \(cleanId)"])
    }

    /// Resolves a compact, direct non-HLS audio file (preferring 48–128 kbps m4a/webm)
    /// specifically for uploading to Groq Whisper Large v3 transcription on Cloudflare Worker.
    func resolveDirectAudioForTranscription(videoId: String) async -> (url: URL, mimeType: String, headers: [String: String])? {
        let cleanId = (videoId.hasPrefix("yt:") ? String(videoId.dropFirst(3)) : videoId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return nil }

        let clients: [(body: [String: Any], clientName: String, clientVersion: String, ua: String)] = [
            ([
                "videoId": cleanId,
                "context": ["client": [
                    "clientName": "IOS_PRODUCER", "clientVersion": "0.147.945",
                    "deviceMake": "Apple", "deviceModel": "iPhone16,2",
                    "osName": "iOS", "osVersion": "18.3.2", "platform": "MOBILE", "hl": "en", "gl": "US"
                ]]
            ], "92", "0.147.945", Self.iosProducerUA),
            ([
                "videoId": cleanId,
                "context": ["client": [
                    "clientName": "ANDROID_VR", "clientVersion": "1.61.48",
                    "deviceMake": "Oculus", "deviceModel": "Quest 3",
                    "osName": "Android", "osVersion": "12L", "platform": "MOBILE", "hl": "en", "gl": "US"
                ]]
            ], "28", "1.61.48", Self.androidVrUA),
            ([
                "videoId": cleanId,
                "context": ["client": [
                    "clientName": "VISIONOS", "clientVersion": "1.02",
                    "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
                    "osName": "visionOS", "osVersion": "26.5.23O471", "platform": "MOBILE", "hl": "en", "gl": "US"
                ]]
            ], "101", "1.02", Self.visionOsUA)
        ]

        for c in clients {
            guard let resp = try? await callPlayer(body: c.body, clientName: c.clientName, clientVersion: c.clientVersion, userAgent: c.ua),
                  JsonSafe.string(JsonSafe.dict(resp["videoDetails"])?["videoId"]) == cleanId,
                  let sd = JsonSafe.dict(resp["streamingData"]) else { continue }
            let formats = JsonSafe.dictArray(sd["adaptiveFormats"])
            var best: (url: URL, mime: String, bitrate: Int)?
            for f in formats {
                guard let urlStr = JsonSafe.string(f["url"]),
                      !urlStr.lowercased().contains(".m3u8"),
                      let url = URL(string: urlStr), url.scheme == "https",
                      let rawMime = JsonSafe.string(f["mimeType"])?.lowercased(),
                      rawMime.hasPrefix("audio/") else { continue }
                let cleanMime = rawMime.split(separator: ";").first.map(String.init) ?? "audio/mp4"
                let bitrate = JsonSafe.int(f["bitrate"]) ?? 128_000
                // Prefer compact non-HLS audio (<= 140 kbps) so download & Whisper upload stay fast and < 15 MB.
                if let cur = best {
                    let curPrefer = cur.bitrate >= 40_000 && cur.bitrate <= 140_000
                    let newPrefer = bitrate >= 40_000 && bitrate <= 140_000
                    if (newPrefer && !curPrefer) || (newPrefer == curPrefer && bitrate < cur.bitrate) {
                        best = (url, cleanMime, bitrate)
                    }
                } else {
                    best = (url, cleanMime, bitrate)
                }
            }
            if let best {
                return (best.url, best.mime, ["User-Agent": c.ua])
            }
        }
        return nil
    }

    /// Prioritize Apple-compatible `audio/mp4` (itag 140, 141, 139) and `hlsManifestUrl`; skip `audio/webm` which iOS AVPlayer cannot decode.
    private func extractStreamFromPlayer(_ resp: [String: Any], videoID: String, fallbackMs: Int64) -> ResolvedAudio? {
        guard JsonSafe.string(JsonSafe.dict(resp["videoDetails"])?["videoId"]) == videoID else { return nil }
        guard let sd = JsonSafe.dict(resp["streamingData"]) else { return nil }
        let formats = JsonSafe.dictArray(sd["adaptiveFormats"])
        let priority = [141, 140, 139]

        let mp4Formats = formats.filter { f in
            let url = JsonSafe.string(f["url"]).orEmpty
            let mime = JsonSafe.string(f["mimeType"]).orEmpty.lowercased()
            return !url.isEmpty && mime.hasPrefix("audio/mp4")
        }.sorted { a, b in
            let itagA = JsonSafe.int(a["itag"]) ?? 0
            let itagB = JsonSafe.int(b["itag"]) ?? 0
            let idxA = priority.firstIndex(of: itagA) ?? 100
            let idxB = priority.firstIndex(of: itagB) ?? 100
            if idxA != idxB { return idxA < idxB }
            return (JsonSafe.int(a["bitrate"]) ?? 0) > (JsonSafe.int(b["bitrate"]) ?? 0)
        }

        if let picked = mp4Formats.first, let url = JsonSafe.string(picked["url"]) {
            let bitrateBps = JsonSafe.int(picked["averageBitrate"]) ?? JsonSafe.int(picked["bitrate"]) ?? 128_000
            let approxMs = JsonSafe.int64(picked["approxDurationMs"])
            let seconds = JsonSafe.int64(JsonSafe.dict(resp["videoDetails"])?["lengthSeconds"])
            let durMs = PlaybackDuration.youtube(approxMs: approxMs, lengthSeconds: seconds, fallbackMs: fallbackMs)
            let contentLength = JsonSafe.int64(picked["contentLength"])
            return ResolvedAudio(
                url: url,
                codec: "AAC",
                lossless: false,
                bitrateKbps: max(bitrateBps / 1000, 48),
                sourceLabel: "YouTube Music",
                sourceId: .YOUTUBE,
                durationMs: durMs,
                isHls: false,
                sizeBytes: contentLength,
                streamHost: URL(string: url)?.host?.lowercased()
            )
        }

        if let hls = JsonSafe.string(sd["hlsManifestUrl"]), !hls.isEmpty {
            let durMs = PlaybackDuration.youtube(approxMs: nil, lengthSeconds: JsonSafe.int64(JsonSafe.dict(resp["videoDetails"])?["lengthSeconds"]), fallbackMs: fallbackMs)
            return ResolvedAudio(
                url: hls,
                codec: "HLS AAC",
                lossless: false,
                bitrateKbps: 128,
                sourceLabel: "YouTube Music HLS",
                sourceId: .YOUTUBE,
                durationMs: durMs,
                isHls: true,
                streamHost: URL(string: hls)?.host?.lowercased()
            )
        }

        return nil
    }

    // MARK: - InnerTube HTTP

    private func callWebRemix(_ endpoint: String, body: [String: Any], authenticated: Bool = true,
                              continuation: String? = nil, forAccount account: String? = nil,
                              homePage: Bool = false, visitor: String? = nil) async throws -> [String: Any] {
        let currentCookie = cookie
        if let account, currentCookie != account { throw CancellationError() }
        var fullBody = body
        var client = ["clientName": "WEB_REMIX", "clientVersion": Self.webRemixVersion,
                      "hl": homePage ? "vi" : "en", "gl": homePage ? "VN" : "US"]
        if let visitor { client["visitorData"] = visitor }
        fullBody["context"] = ["client": client]
        var components = URLComponents(string: "\(Self.origin)/youtubei/v1/\(endpoint)?prettyPrint=false")
        if let continuation {
            components?.queryItems?.append(URLQueryItem(name: "ctoken", value: continuation))
            components?.queryItems?.append(URLQueryItem(name: "continuation", value: continuation))
        }
        guard let url = components?.url else {
            throw NSError(domain: "YtmEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid YTM URL"])
        }
        var req = URLRequest(url: url)
        if homePage {
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("vi-VN,vi;q=0.9", forHTTPHeaderField: "Accept-Language")
        }
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: fullBody)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(Self.webRemixVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        req.setValue(Self.origin, forHTTPHeaderField: "Origin")
        req.setValue("\(Self.origin)/", forHTTPHeaderField: "Referer")
        req.setValue(Self.visionOsUA, forHTTPHeaderField: "User-Agent")

        if authenticated, let ck = currentCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !ck.isEmpty,
           let sapisid = extractSapisid(ck) {
            req.setValue(ck, forHTTPHeaderField: "Cookie")
            req.setValue(sapisidHash(sapisid), forHTTPHeaderField: "Authorization")
            req.setValue(Self.origin, forHTTPHeaderField: "X-Origin")
            req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        } else {
            req.setValue(Self.consentCookie, forHTTPHeaderField: "Cookie")
        }

        for retry in [false, true] {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if authenticated, cookie != currentCookie { throw CancellationError() }
            if code == 401, !retry, authenticated, let currentCookie,
               let sapisid = extractSapisid(currentCookie) {
                // The authorization header is time-based. Never replay a mutation.
                guard ["browse", "search", "next"].contains(endpoint) else {
                    throw URLError(.userAuthenticationRequired)
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard cookie == currentCookie else { throw CancellationError() }
                req.setValue(sapisidHash(sapisid), forHTTPHeaderField: "Authorization")
                continue
            }
            guard (200...299).contains(code) else {
                throw NSError(domain: "YtmEngine", code: code, userInfo: [NSLocalizedDescriptionKey: "YTM \(endpoint) HTTP \(code)"])
            }
            guard let obj = JsonSafe.parseObject(data) else {
                throw NSError(domain: "YtmEngine", code: -3, userInfo: [NSLocalizedDescriptionKey: "Invalid YTM \(endpoint) JSON"])
            }
            return obj
        }
        throw URLError(.userAuthenticationRequired)
    }

    private func callPlayer(body: [String: Any], clientName: String, clientVersion: String, userAgent: String) async throws -> [String: Any] {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            throw NSError(domain: "YtmEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Player URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(clientName, forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.consentCookie, forHTTPHeaderField: "Cookie")

        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw NSError(domain: "YtmEngine", code: code, userInfo: [NSLocalizedDescriptionKey: "Player HTTP \(code)"])
        }
        guard let obj = JsonSafe.parseObject(data) else {
            throw NSError(domain: "YtmEngine", code: -3, userInfo: [NSLocalizedDescriptionKey: "Invalid YTM player JSON"])
        }
        return obj
    }

    static func extractSapisidStatic(_ cookieHeader: String?) -> String? {
        guard let ck = cookieHeader, !ck.isEmpty else { return nil }
        let parts = ck.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for name in ["__Secure-3PAPISID", "SAPISID", "__Secure-1PAPISID"] {
            if let found = parts.first(where: { $0.hasPrefix("\(name)=") }) {
                let val = String(found.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    private func sapisidHash(_ sapisid: String) -> String {
        let ts = Int64(Date().timeIntervalSince1970)
        let input = "\(ts) \(sapisid) \(Self.origin)"
        let digest = Insecure.SHA1.hash(data: Data(input.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "SAPISIDHASH \(ts)_\(hex)"
    }

    // MARK: - JSON Recursive Parsers

    func parseArtistSearchPage(_ root: [String: Any]) -> ArtistSearchPage {
        parseArtistPage(root, includeSubscribedChannels: false)
    }

    private func parseArtistPage(_ root: [String: Any], includeSubscribedChannels: Bool) -> ArtistSearchPage {
        var cards: [CardItem] = []
        var continuation: String?

        func visit(_ value: Any) {
            if let object = JsonSafe.dict(value) {
                for key in ["musicResponsiveListItemRenderer", "musicTwoRowItemRenderer", "musicCardShelfRenderer"] {
                    if let row = JsonSafe.dict(object[key]),
                       let artist = parseArtistCard(row, includeSubscribedChannels: includeSubscribedChannels) {
                        cards.append(artist)
                    }
                }
                if continuation == nil {
                    let legacy = JsonSafe.dict(JsonSafe.dictArray(object["continuations"]).first?["nextContinuationData"])
                    let item = JsonSafe.dict(object["continuationItemRenderer"])
                    let endpoint = JsonSafe.dict(item?["continuationEndpoint"])
                    let command = JsonSafe.dict(endpoint?["continuationCommand"])
                    let executor = JsonSafe.dict(endpoint?["commandExecutorCommand"])
                    let browseCommand = JsonSafe.dictArray(executor?["commands"])
                        .compactMap { JsonSafe.dict($0["continuationCommand"]) }
                        .first { JsonSafe.string($0["request"]) == "CONTINUATION_REQUEST_TYPE_BROWSE" }
                    continuation = JsonSafe.string(legacy?["continuation"])
                        ?? JsonSafe.string(command?["token"])
                        ?? JsonSafe.string(browseCommand?["token"])
                }
                for child in object.values { visit(child) }
            } else if let children = JsonSafe.array(value) {
                for child in children { visit(child) }
            }
        }
        visit(root)

        var seen = Set<String>()
        return ArtistSearchPage(artists: cards.filter { seen.insert($0.id).inserted }, continuation: continuation)
    }

    private func parseArtistCard(_ row: [String: Any], includeSubscribedChannels: Bool) -> CardItem? {
        let flex = JsonSafe.dictArray(row["flexColumns"])
        let titleColumn = JsonSafe.dict(flex.first?["musicResponsiveListItemFlexColumnRenderer"])
        let subtitleColumn = flex.dropFirst().first.flatMap { JsonSafe.dict($0["musicResponsiveListItemFlexColumnRenderer"]) }
        let titleText = row["title"] ?? titleColumn?["text"]
        let title = runsText(titleText)
        guard !title.isEmpty else { return nil }

        let titleRun = JsonSafe.dictArray(JsonSafe.dict(titleText)?["runs"]).first
        let endpoints = [row["navigationEndpoint"], row["onTap"], titleRun?["navigationEndpoint"]]
        for endpoint in endpoints {
            let browse = JsonSafe.dict(JsonSafe.dict(endpoint)?["browseEndpoint"])
            guard let id = JsonSafe.string(browse?["browseId"]), !id.isEmpty else { continue }
            let configs = JsonSafe.dict(browse?["browseEndpointContextSupportedConfigs"])
            let music = JsonSafe.dict(configs?["browseEndpointContextMusicConfig"])
            let type = JsonSafe.string(music?["pageType"]).orEmpty
            let subscribedChannel = includeSubscribedChannels && type == "MUSIC_PAGE_TYPE_USER_CHANNEL"
            guard type.contains("ARTIST") || ((type.isEmpty || subscribedChannel) && id.hasPrefix("UC")) else { continue }
            return CardItem(title: title, subtitle: runsText(row["subtitle"] ?? subtitleColumn?["text"]),
                            thumb: lastThumb(row["thumbnail"] ?? row["thumbnailRenderer"]),
                            kind: "artist", id: id, round: true)
        }
        return nil
    }

    private func findMoodParam(_ el: Any, mood: String) -> String? {
        if let dict = JsonSafe.dict(el) {
            if let chip = JsonSafe.dict(dict["chipCloudChipRenderer"]) {
                let label = runsText(chip["text"])
                if YtmHomeFeed.label(label).compare(mood, options: .caseInsensitive) == .orderedSame {
                    return JsonSafe.string(
                        JsonSafe.dict(JsonSafe.dict(chip["navigationEndpoint"])?["browseEndpoint"])?["params"]
                    )
                }
            }
            for v in dict.values {
                if let hit = findMoodParam(v, mood: mood) { return hit }
            }
        } else if let arr = JsonSafe.array(el) {
            for v in arr {
                if let hit = findMoodParam(v, mood: mood) { return hit }
            }
        }
        return nil
    }

    private func collectShelves(_ el: Any, into out: inout [ShelfItem]) {
        if let dict = JsonSafe.dict(el) {
            if let shelf = JsonSafe.dict(dict["musicCarouselShelfRenderer"]), let parsed = parseShelfObj(shelf) {
                out.append(parsed)
                return
            }
            if let shelf = JsonSafe.dict(dict["musicShelfRenderer"]), let parsed = parseShelfObj(shelf) {
                out.append(parsed)
                return
            }
            for v in dict.values { collectShelves(v, into: &out) }
        } else if let arr = JsonSafe.array(el) {
            for v in arr { collectShelves(v, into: &out) }
        }
    }

    private func parseShelfObj(_ shelf: [String: Any]) -> ShelfItem? {
        let headerTitle = runsText(
            JsonSafe.dict(JsonSafe.dict(shelf["header"])?["musicCarouselShelfBasicHeaderRenderer"])?["title"]
        )
        let title = (!headerTitle.isEmpty ? headerTitle : runsText(shelf["title"])).ifEmpty("Recommended")
        guard let contents = JsonSafe.array(shelf["contents"]) else { return nil }
        var tracks: [TrackItem] = []
        var cards: [CardItem] = []

        for raw in contents {
            guard let obj = JsonSafe.dict(raw) else { continue }
            if let r = JsonSafe.dict(obj["musicResponsiveListItemRenderer"]),
               let pair = parseResponsiveItem(r) {
                if let tr = pair.0 { tracks.append(tr) }
                if let card = pair.1 { cards.append(card) }
            }
            if let r = JsonSafe.dict(obj["musicTwoRowItemRenderer"]),
               let card = parseTwoRowItem(r) {
                cards.append(card)
                if let tr = card.track { tracks.append(tr) }
            }
        }
        if tracks.isEmpty && cards.isEmpty { return nil }
        return ShelfItem(title: title, cards: cards, tracks: tracks)
    }

    private func collectCardShelfTracks(_ el: Any, into out: inout [TrackItem]) {
        if let dict = JsonSafe.dict(el) {
            if let cardShelf = JsonSafe.dict(dict["musicCardShelfRenderer"]) {
                let watch = JsonSafe.dict(JsonSafe.dict(cardShelf["onTap"])?["watchEndpoint"])
                let videoId = JsonSafe.string(watch?["videoId"])
                let title = runsText(cardShelf["title"])
                let sub = runsText(cardShelf["subtitle"])
                let thumb = lastThumb(cardShelf["thumbnail"])
                if let vid = videoId, !vid.isEmpty, !title.isEmpty {
                    out.append(TrackItem(id: vid, title: title, artist: cleanArtistSub(sub), thumb: thumb,
                                         youtubeVideoOnly: isVideoRecording(watch) ? true : nil))
                }
            }
            for v in dict.values { collectCardShelfTracks(v, into: &out) }
        } else if let arr = JsonSafe.array(el) {
            for v in arr { collectCardShelfTracks(v, into: &out) }
        }
    }

    private func collectAllTracks(_ el: Any, into out: inout [TrackItem]) {
        if let dict = JsonSafe.dict(el) {
            if let r = JsonSafe.dict(dict["musicResponsiveListItemRenderer"]),
               let tr = parseResponsiveItem(r)?.0 {
                out.append(tr)
            }
            if let panel = JsonSafe.dict(dict["playlistPanelVideoRenderer"]),
               let videoId = JsonSafe.string(panel["videoId"]) {
                let title = runsText(panel["title"])
                if !title.isEmpty {
                    out.append(TrackItem(id: videoId, title: title,
                                         artist: cleanArtistSub(runsText(panel["longBylineText"])),
                                         thumb: lastThumb(panel["thumbnail"]),
                                         durationSec: parseDurationFromSub(runsText(panel["lengthText"])),
                                         youtubeVideoOnly: isVideoRecording(JsonSafe.dict(JsonSafe.dict(panel["navigationEndpoint"])?["watchEndpoint"])) ? true : nil))
                }
            }
            for v in dict.values { collectAllTracks(v, into: &out) }
        } else if let arr = JsonSafe.array(el) {
            for v in arr { collectAllTracks(v, into: &out) }
        }
    }

    private func collectTwoRowCards(_ el: Any, into out: inout [CardItem], defaultKind: String = "playlist") {
        if let dict = JsonSafe.dict(el) {
            if let r = JsonSafe.dict(dict["musicTwoRowItemRenderer"]),
               let card = parseTwoRowItem(r, defaultKind: defaultKind) {
                out.append(card)
            }
            for v in dict.values { collectTwoRowCards(v, into: &out, defaultKind: defaultKind) }
        } else if let arr = JsonSafe.array(el) {
            for v in arr { collectTwoRowCards(v, into: &out, defaultKind: defaultKind) }
        }
    }

    private func collectSuggestions(_ el: Any, terms: inout [SuggestTerm], hits: inout [CardItem]) {
        if let dict = JsonSafe.dict(el) {
            if let sr = JsonSafe.dict(dict["searchSuggestionRenderer"]) {
                let text = runsText(sr["suggestion"]).ifEmpty(
                    JsonSafe.string(JsonSafe.dict(JsonSafe.dict(sr["navigationEndpoint"])?["searchEndpoint"])?["query"]).orEmpty
                )
                if !text.isEmpty { terms.append(SuggestTerm(text: text)) }
            }
            if let hr = JsonSafe.dict(dict["historySuggestionRenderer"]) {
                let text = runsText(hr["suggestion"])
                if !text.isEmpty { terms.append(SuggestTerm(text: text, forget: "1")) }
            }
            if let r = JsonSafe.dict(dict["musicResponsiveListItemRenderer"]),
               let pair = parseResponsiveItem(r) {
                if let card = pair.1 {
                    hits.append(card)
                } else if let tr = pair.0 {
                    hits.append(CardItem(title: tr.title, subtitle: tr.artist, thumb: tr.thumb, kind: "song", id: tr.id, track: tr))
                }
            }
            for v in dict.values { collectSuggestions(v, terms: &terms, hits: &hits) }
        } else if let arr = JsonSafe.array(el) {
            for v in arr { collectSuggestions(v, terms: &terms, hits: &hits) }
        }
    }

    private func parseResponsiveItem(_ r: [String: Any]) -> (TrackItem?, CardItem?)? {
        let flex = JsonSafe.array(r["flexColumns"]) ?? []
        let col0 = JsonSafe.dict(JsonSafe.dict(flex.first)?["musicResponsiveListItemFlexColumnRenderer"])?["text"]
        let col1 = flex.count > 1
            ? JsonSafe.dict(JsonSafe.dict(flex[1])?["musicResponsiveListItemFlexColumnRenderer"])?["text"]
            : nil
        let title = runsText(col0)
        guard !title.isEmpty else { return nil }
        let subRaw = runsText(col1)
        let thumb = lastThumb(r["thumbnail"])

        let overlay = JsonSafe.dict(JsonSafe.dict(r["overlay"])?["musicItemThumbnailOverlayRenderer"])
        let playButton = JsonSafe.dict(JsonSafe.dict(overlay?["content"])?["musicPlayButtonRenderer"])
        let playWatch = JsonSafe.dict(JsonSafe.dict(playButton?["playNavigationEndpoint"])?["watchEndpoint"])
        let rowWatch = JsonSafe.dict(JsonSafe.dict(r["navigationEndpoint"])?["watchEndpoint"])
        let titleWatch = JsonSafe.dictArray(JsonSafe.dict(col0)?["runs"]).compactMap {
            JsonSafe.dict(JsonSafe.dict($0["navigationEndpoint"])?["watchEndpoint"])
        }.first { !(JsonSafe.string($0["videoId"]) ?? "").isEmpty }
        let sources = [JsonSafe.dict(r["playlistItemData"]), titleWatch, playWatch, rowWatch]
        let videoId = sources.compactMap { JsonSafe.string($0?["videoId"]) }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        if let vid = videoId, !vid.isEmpty {
            let durSec = parseDurationFromSub(subRaw) ?? parseDurationFromFixed(JsonSafe.array(r["fixedColumns"]))
            let artist = cleanArtistSub(subRaw)
            let exactVideo = [playWatch, titleWatch, rowWatch].contains {
                JsonSafe.string($0?["videoId"]) == vid && isVideoRecording($0)
            }
            return (TrackItem(id: vid, title: title, artist: artist, thumb: thumb, durationSec: durSec,
                              youtubeVideoOnly: exactVideo ? true : nil), nil)
        }

        let browse = JsonSafe.dict(JsonSafe.dict(r["navigationEndpoint"])?["browseEndpoint"])
        if let browseId = JsonSafe.string(browse?["browseId"]), !browseId.isEmpty {
            let pageType = JsonSafe.string(
                JsonSafe.dict(
                    JsonSafe.dict(browse?["browseEndpointContextSupportedConfigs"])?["browseEndpointContextMusicConfig"]
                )?["pageType"]
            ).orEmpty.uppercased()
            let kind: String
            if pageType.contains("ARTIST") || browseId.hasPrefix("UC") {
                kind = "artist"
            } else if pageType.contains("ALBUM") || browseId.hasPrefix("MPRE") {
                kind = "album"
            } else {
                kind = "playlist"
            }
            return (nil, CardItem(title: title, subtitle: subRaw, thumb: thumb, kind: kind, id: browseId, round: kind == "artist"))
        }
        return nil
    }

    private func parseTwoRowItem(_ r: [String: Any], defaultKind: String = "playlist") -> CardItem? {
        let title = runsText(r["title"])
        guard !title.isEmpty else { return nil }
        let sub = runsText(r["subtitle"])
        let thumb = lastThumb(r["thumbnailRenderer"])

        let nav = JsonSafe.dict(r["navigationEndpoint"])
        let watch = JsonSafe.dict(nav?["watchEndpoint"])
        if let videoId = JsonSafe.string(watch?["videoId"]), !videoId.isEmpty {
            let video = isVideoRecording(watch)
            let tr = TrackItem(id: videoId, title: title, artist: cleanArtistSub(sub), thumb: thumb,
                               youtubeVideoOnly: video ? true : nil)
            return CardItem(title: title, subtitle: sub, thumb: thumb, kind: video ? "video" : "song", id: videoId, track: tr)
        }
        guard let browse = JsonSafe.dict(nav?["browseEndpoint"]),
              let browseId = JsonSafe.string(browse["browseId"]), !browseId.isEmpty else {
            return nil
        }
        let pageType = JsonSafe.string(
            JsonSafe.dict(
                JsonSafe.dict(browse["browseEndpointContextSupportedConfigs"])?["browseEndpointContextMusicConfig"]
            )?["pageType"]
        ).orEmpty.uppercased()
        let kind: String
        if pageType.contains("ARTIST") || browseId.hasPrefix("UC") {
            kind = "artist"
        } else if pageType.contains("ALBUM") || browseId.hasPrefix("MPRE") {
            kind = "album"
        } else {
            kind = defaultKind
        }
        return CardItem(title: title, subtitle: sub, thumb: thumb, kind: kind, id: browseId, round: kind == "artist")
    }

    private func findHeaderText(_ el: Any, key: String) -> String? {
        if let dict = JsonSafe.dict(el) {
            if let hdr = JsonSafe.dict(dict["musicResponsiveHeaderRenderer"])
                ?? JsonSafe.dict(dict["musicDetailHeaderRenderer"])
                ?? JsonSafe.dict(dict["musicImmersiveHeaderRenderer"]) {
                let t = runsText(hdr[key])
                if !t.isEmpty { return t }
            }
            for v in dict.values {
                if let hit = findHeaderText(v, key: key) { return hit }
            }
        } else if let arr = JsonSafe.array(el) {
            for v in arr {
                if let hit = findHeaderText(v, key: key) { return hit }
            }
        }
        return nil
    }

    private func findFirstThumb(_ el: Any) -> String? {
        if let dict = JsonSafe.dict(el) {
            if let hdr = JsonSafe.dict(dict["musicResponsiveHeaderRenderer"])
                ?? JsonSafe.dict(dict["musicDetailHeaderRenderer"])
                ?? JsonSafe.dict(dict["musicImmersiveHeaderRenderer"]),
               let t = lastThumb(hdr["thumbnail"]) {
                return t
            }
            for v in dict.values {
                if let hit = findFirstThumb(v) { return hit }
            }
        } else if let arr = JsonSafe.array(el) {
            for v in arr {
                if let hit = findFirstThumb(v) { return hit }
            }
        }
        return nil
    }

    private func runsText(_ el: Any?) -> String {
        guard let obj = JsonSafe.dict(el) else { return "" }
        if let runs = JsonSafe.array(obj["runs"]) {
            return runs.compactMap { JsonSafe.string(JsonSafe.dict($0)?["text"]) }.joined()
        }
        return JsonSafe.string(obj["simpleText"]).orEmpty
    }

    private func lastThumb(_ el: Any?) -> String? {
        guard let obj = JsonSafe.dict(el) else { return nil }
        let thumbs = JsonSafe.dictArray(
            JsonSafe.dict(JsonSafe.dict(obj["musicThumbnailRenderer"])?["thumbnail"])?["thumbnails"]
                ?? JsonSafe.dict(JsonSafe.dict(obj["croppedSquareThumbnailRenderer"])?["thumbnail"])?["thumbnails"]
                ?? JsonSafe.dict(obj["thumbnail"])?["thumbnails"]
                ?? obj["thumbnails"]
        )
        return thumbs.reversed().compactMap { ArtworkURL.remote(JsonSafe.string($0["url"])) }.first?.absoluteString
    }

    private func isVideoRecording(_ endpoint: [String: Any]?) -> Bool {
        let configs = JsonSafe.dict(endpoint?["watchEndpointMusicSupportedConfigs"])
        let config = JsonSafe.dict(configs?["watchEndpointMusicConfig"])
        let type = JsonSafe.string(config?["musicVideoType"])
        return type == "MUSIC_VIDEO_TYPE_OMV" || type == "MUSIC_VIDEO_TYPE_UGC"
    }

    private func cleanArtistSub(_ sub: String) -> String {
        let parts = sub.split(whereSeparator: { $0 == "•" || $0 == "·" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let durRegex = try? NSRegularExpression(pattern: #"^\d{1,2}:\d{2}(:\d{2})?$"#)
        let filtered = parts.filter { part in
            let lower = part.lowercased()
            if lower == "song" || lower == "bài hát" || lower == "video" || lower == "track" { return false }
            if lower.hasSuffix("plays") || lower.hasSuffix("views") || lower.hasSuffix("lượt xem") || lower.hasSuffix("lượt phát") { return false }
            if let r = durRegex, r.firstMatch(in: part, range: NSRange(location: 0, length: part.utf16.count)) != nil {
                return false
            }
            return true
        }
        return filtered.first ?? parts.first ?? ""
    }

    private func parseDurationFromSub(_ sub: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"\b(\d{1,2}):(\d{2})(?::(\d{2}))?\b"#) else { return nil }
        let ns = sub as NSString
        guard let m = regex.firstMatch(in: sub, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let g1 = Int(ns.substring(with: m.range(at: 1))) ?? 0
        let g2 = Int(ns.substring(with: m.range(at: 2))) ?? 0
        if m.range(at: 3).location != NSNotFound, let g3 = Int(ns.substring(with: m.range(at: 3))) {
            return g1 * 3600 + g2 * 60 + g3
        }
        return g1 * 60 + g2
    }

    private func parseDurationFromFixed(_ arr: [Any]?) -> Int? {
        guard let first = JsonSafe.dict(arr?.first) else { return nil }
        let text = JsonSafe.dict(first["musicResponsiveListItemFixedColumnRenderer"])?["text"]
        return parseDurationFromSub(runsText(text))
    }

    private func deduplicateTracks(_ list: [TrackItem], limit: Int? = nil) -> [TrackItem] {
        var seen = Set<String>()
        var out: [TrackItem] = []
        for t in list where seen.insert(t.id).inserted {
            out.append(t)
            if let limit, out.count >= limit { break }
        }
        return out
    }

    private func deduplicateCards(_ list: [CardItem], limit: Int) -> [CardItem] {
        var seen = Set<String>()
        var out: [CardItem] = []
        for c in list {
            let k = c.id.isEmpty ? c.title : c.id
            if seen.insert(k).inserted {
                out.append(c)
                if out.count >= limit { break }
            }
        }
        return out
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

extension YtmEngine {
    func podcastCaptions(for episode: SpotifyPodcastEpisode, audit: Bool = false) async throws -> [PodcastPreviewCue] {
        guard let show = episode.show, !show.title.isEmpty, !episode.title.isEmpty,
              episode.durationMs > 0 else {
            if audit { throw URLError(.cannotParseResponse) }
            return []
        }
        let query = show.title + " " + episode.title
        async let generalSearch = try? callWebRemix("search", body: ["query": query], authenticated: false)
        async let videoSearch = try? callWebRemix("search", body: [
            "query": query,
            "params": "EgWKAQIQAWoQEAMQBBAJEAoQBRAREBAQFQ=="
        ], authenticated: false)
        async let ytWebSearch = searchYouTubePodcastVideos(query)
        let roots = [await generalSearch, await videoSearch].compactMap { $0 }
        let webVideos = await ytWebSearch
        guard !roots.isEmpty || !webVideos.isEmpty else { throw URLError(.cannotLoadFromNetwork) }
        var tracks: [TrackItem] = webVideos
        for root in roots {
            collectAllTracks(root, into: &tracks)
        }
        let candidates = deduplicateTracks(tracks, limit: 16).filter {
            PodcastCaptionMatch.title($0.title, for: episode)
        }
        var unverified = candidates.count > 4
        for track in candidates.prefix(4) {
            try Task.checkCancellation()
            var captionURL: URL?
            if let player = try? await callWebRemix("player", body: ["videoId": track.id], authenticated: false) {
                captionURL = PodcastCaptionMatch.url(player, id: track.id, episode: episode)
            }
            if captionURL == nil, let androidPlayer = await fetchAndroidPlayer(videoID: track.id) {
                captionURL = PodcastCaptionMatch.url(androidPlayer, id: track.id, episode: episode)
            }
            if let url = captionURL {
                var request = URLRequest(url: url, timeoutInterval: 8)
                request.httpShouldHandleCookies = false
                let (data, response) = try await session.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8_000_000,
                   response.url?.scheme == "https", response.url?.host == url.host,
                   data.starts(with: Data("WEBVTT".utf8)) {
                    let lines = SpotifyEngine.parsePodcastTranscript(data: data, durationMs: episode.durationMs)
                    if !lines.isEmpty { return lines }
                }
                unverified = true
            }
            if !audit {
                let durSec = Double(episode.durationMs) / 1000
                let candDur = Double(track.effectiveDurationSec)
                let durOk = durSec <= 0 || candDur <= 0 || abs(candDur - durSec) <= max(180, durSec * 0.08)
                if durOk {
                    let reflowed = await videoCaptions(for: track.id, songDurMs: Int64(episode.durationMs)).lines
                    let cues = reflowed.compactMap { line -> PodcastPreviewCue? in
                        guard !line.instrumental, !line.text.isEmpty, line.endMs > line.startMs else { return nil }
                        return PodcastPreviewCue(
                            start: Double(line.startMs) / 1000,
                            end: Double(line.endMs) / 1000,
                            text: line.text,
                            timedWords: line.words
                        )
                    }
                    if !cues.isEmpty { return cues }
                }
            }
        }
        if audit && unverified { throw URLError(.cannotParseResponse) }
        return []
    }

    private func fetchAndroidPlayer(videoID: String) async -> [String: Any]? {
        guard videoID.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil,
              let playerURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else { return nil }
        let androidUA = "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip"
        let payload: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "ANDROID",
                    "clientVersion": "20.10.38",
                    "androidSdkVersion": 34,
                    "hl": "vi",
                    "gl": "VN"
                ]
            ],
            "videoId": videoID
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var req = URLRequest(url: playerURL, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = body
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(androidUA, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else { return nil }
        return JsonSafe.parseObject(data)
    }

    private func searchYouTubePodcastVideos(_ query: String) async -> [TrackItem] {
        guard let searchURL = URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false") else { return [] }
        let payload: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "WEB",
                    "clientVersion": "2.20250101.00.00",
                    "hl": "vi",
                    "gl": "VN"
                ]
            ],
            "query": query
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return [] }
        var req = URLRequest(url: searchURL, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = body
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
              let root = JsonSafe.parseObject(data) else { return [] }
        var out: [TrackItem] = []
        Self.collectWebVideoRenderers(root, into: &out)
        return out
    }

    private static func collectWebVideoRenderers(_ node: Any, into out: inout [TrackItem]) {
        if out.count >= 20 { return }
        if let dict = node as? [String: Any] {
            if let vr = dict["videoRenderer"] as? [String: Any],
               let vid = vr["videoId"] as? String,
               vid.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil {
                let titleRuns = JsonSafe.dictArray(JsonSafe.dict(vr["title"])?["runs"])
                let title = titleRuns.compactMap { JsonSafe.string($0["text"]) }.joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let durText = JsonSafe.string(JsonSafe.dict(vr["lengthText"])?["simpleText"]) ?? ""
                let durSec = Self.parseDurationText(durText)
                let ownerRuns = JsonSafe.dictArray(JsonSafe.dict(vr["ownerText"])?["runs"])
                let author = ownerRuns.compactMap { JsonSafe.string($0["text"]) }.joined()
                if !title.isEmpty {
                    out.append(TrackItem(
                        id: vid,
                        title: title,
                        artist: author,
                        album: nil,
                        thumb: nil,
                        durationSec: durSec > 0 ? durSec : nil
                    ))
                }
            }
            for (_, v) in dict {
                collectWebVideoRenderers(v, into: &out)
            }
        } else if let arr = node as? [Any] {
            for item in arr {
                collectWebVideoRenderers(item, into: &out)
            }
        }
    }

    private static func parseDurationText(_ text: String) -> Int {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":")
            .compactMap { Int($0) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return 0
        }
    }

    // MARK: - Moods & Genres Browse (YouTube Music)

    func fetchMoodsAndGenres() async throws -> [SpotifyBrowseSection] {
        let root = try await callWebRemix("browse", body: ["browseId": "FEmusic_moods_and_genres"], homePage: true)
        let tabs = JsonSafe.dictArray(JsonSafe.dict(JsonSafe.dict(root["contents"])?["singleColumnBrowseResultsRenderer"])?["tabs"])
        let sectionContents = JsonSafe.dictArray(
            JsonSafe.dict(
                JsonSafe.dict(
                    JsonSafe.dict(tabs.first?["tabRenderer"])?["content"]
                )?["sectionListRenderer"]
            )?["contents"]
        )
        var sections: [SpotifyBrowseSection] = []
        for sec in sectionContents {
            guard let grid = JsonSafe.dict(sec["gridRenderer"]) else { continue }
            let header = JsonSafe.dict(JsonSafe.dict(grid["header"])?["gridHeaderRenderer"])
            let secTitle = runsText(header?["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawItems = JsonSafe.dictArray(grid["items"])
            var cats: [SpotifyBrowseCategory] = []
            var seen = Set<String>()
            for item in rawItems {
                guard let btn = JsonSafe.dict(item["musicNavigationButtonRenderer"]) else { continue }
                let title = runsText(btn["buttonText"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let endpoint = JsonSafe.dict(JsonSafe.dict(btn["clickCommand"])?["browseEndpoint"])
                let browseId = JsonSafe.string(endpoint?["browseId"]) ?? ""
                let params = JsonSafe.string(endpoint?["params"]) ?? ""
                guard !title.isEmpty, !browseId.isEmpty else { continue }
                let uri = "ytm:genre:\(browseId)|\(params)"
                guard seen.insert(uri).inserted else { continue }
                let rawColor = JsonSafe.int(JsonSafe.dict(btn["solid"])?["leftStripeColor"])
                let colorHex = Self.ytmGenreColorHex(rawColor, fallbackIndex: cats.count + sections.count * 5)
                cats.append(SpotifyBrowseCategory(uri: uri, title: title, colorHex: colorHex, artworkURL: ""))
            }
            if !cats.isEmpty {
                let finalTitle = secTitle.isEmpty ? "Thể loại" : secTitle
                // Prepend a dedicated "Nhạc Việt" hub card at the top of "Dòng nhạc" (YTM doesn't ship a native V-Pop tile).
                let isGenresSection = finalTitle.lowercased().contains("dòng nhạc") || finalTitle.lowercased().contains("genre")
                if isGenresSection && !cats.contains(where: { $0.uri == "ytm:genre:vn_hub|" }) {
                    let vnCard = SpotifyBrowseCategory(
                        uri: "ytm:genre:vn_hub|",
                        title: "Nhạc Việt",
                        colorHex: "#477D95",
                        artworkURL: ""
                    )
                    cats.insert(vnCard, at: 0)
                }
                sections.append(SpotifyBrowseSection(
                    id: "ytm-genre-\(sections.count)-\(finalTitle)",
                    title: finalTitle,
                    categories: cats
                ))
            }
        }
        return sections
    }

    func fetchMoodGenrePage(uri: String, fallbackTitle: String = "") async throws -> SpotifyBrowsePage {
        let stripped = uri.hasPrefix("ytm:genre:") ? String(uri.dropFirst("ytm:genre:".count)) : uri
        let parts = stripped.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let browseId = parts.first ?? ""
        let params = parts.count > 1 ? parts[1] : ""
        guard !browseId.isEmpty else {
            return SpotifyBrowsePage(uri: uri, title: fallbackTitle, subcategories: [], shelves: [])
        }
        if browseId == "vn_hub" {
            return await fetchVietnameseMusicHub(uri: uri)
        }
        if browseId == "vn_sub" {
            return await fetchVietnameseSubgenrePage(uri: uri, query: params, title: fallbackTitle)
        }
        var body: [String: Any] = ["browseId": browseId]
        if !params.isEmpty { body["params"] = params }
        let root = try await callWebRemix("browse", body: body, homePage: true)
        var shelves: [ShelfItem] = []
        collectShelves(root, into: &shelves)
        collectGridCardShelves(root, into: &shelves)
        let headerTitle = findHeaderText(root, key: "title") ?? ""
        let pageTitle = headerTitle.isEmpty ? fallbackTitle : headerTitle
        return SpotifyBrowsePage(uri: uri, title: pageTitle, subcategories: [], shelves: shelves)
    }

    private func fetchVietnameseMusicHub(uri: String) async -> SpotifyBrowsePage {
        let specs: [(title: String, query: String, color: String)] = [
            ("V-Pop", "V-Pop Hits nhạc Việt", "#477D95"),
            ("Rap Việt", "Rap Việt Hip-Hop", "#E13300"),
            ("Ballad Việt", "Ballad Việt buồn nhẹ nhàng", "#8D1F34"),
            ("Indie Việt", "Indie Việt Nam", "#8D67AB"),
            ("R&B Việt", "R&B Việt Nam chill", "#BA5D07"),
            ("Remix & Vinahouse", "Nhạc trẻ Remix Vinahouse", "#E8115B"),
            ("Lofi Việt", "Lofi Việt Nam chill thư giãn", "#0D73EC"),
            ("Acoustic Việt", "Acoustic Việt Nam mộc", "#148A08"),
            ("Rock Việt", "Rock Việt Nam ban nhạc", "#C82333"),
            ("Bolero & Trữ tình", "Nhạc vàng Bolero trữ tình", "#1E78E8"),
            ("Nhạc Trịnh & Xưa", "Nhạc Trịnh Công Sơn bất hủ", "#6B4E3D"),
            ("Nhạc 8x 9x", "Nhạc trẻ 8x 9x bất hủ Việt Nam", "#7358FF"),
            ("Nhạc Phim Việt", "Nhạc phim Việt Nam OST hay nhất", "#2D6A4F"),
            ("Nhạc Hoa Lời Việt", "Nhạc Hoa lời Việt bất hủ", "#B5651D"),
            ("Dân Ca & Quê Hương", "Nhạc dân ca quê hương Việt Nam", "#2A9D8F"),
            ("Nhạc Đỏ & Cách Mạng", "Nhạc đỏ cách mạng hào hùng", "#B91C1C"),
            ("Nhạc Chế & Parody", "Nhạc chế hài hước Việt Nam", "#D97706"),
            ("Nhạc Không Lời Việt", "Nhạc không lời piano guitar Việt Nam", "#4F46E5"),
            ("Nhạc Tết & Xuân", "Nhạc xuân Tết Việt Nam rộn ràng", "#DC2626"),
            ("Nhạc Thiếu Nhi", "Nhạc thiếu nhi Việt Nam vui nhộn", "#0284C7")
        ]
        async let hubSearch = try? search("playlist nhạc Việt hot nhất")
        async let chartsTask = try? callWebRemix("browse", body: ["browseId": "FEmusic_charts"], homePage: true)

        var subcats = specs.map {
            SpotifyBrowseCategory(uri: "ytm:genre:vn_sub|\($0.query)", title: $0.title, colorHex: $0.color, artworkURL: "")
        }
        var batchStart = 0
        while batchStart < specs.count {
            let end = min(batchStart + 5, specs.count)
            let range = batchStart..<end
            batchStart = end
            await withTaskGroup(of: (Int, String?).self) { group in
                for idx in range {
                    let spec = specs[idx]
                    group.addTask {
                        let res = try? await self.search(spec.query)
                        let thumb = res?.playlists.first(where: { !($0.thumb ?? "").isEmpty })?.thumb
                            ?? res?.albums.first(where: { !($0.thumb ?? "").isEmpty })?.thumb
                            ?? res?.tracks.first(where: { !($0.thumb ?? "").isEmpty })?.thumb
                        return (idx, thumb)
                    }
                }
                for await (idx, thumb) in group {
                    if let thumb, !thumb.isEmpty {
                        let cur = subcats[idx]
                        subcats[idx] = SpotifyBrowseCategory(uri: cur.uri, title: cur.title, colorHex: cur.colorHex, artworkURL: thumb)
                    }
                }
            }
        }

        var shelves: [ShelfItem] = []
        if let res = await hubSearch {
            if !res.playlists.isEmpty {
                shelves.append(ShelfItem(title: "Playlist Nhạc Việt nổi bật", cards: Array(res.playlists.prefix(15))))
            }
            if !res.albums.isEmpty {
                shelves.append(ShelfItem(title: "Album Nhạc Việt", cards: Array(res.albums.prefix(15))))
            }
        }
        if let chartsRoot = await chartsTask {
            var chartShelves: [ShelfItem] = []
            collectShelves(chartsRoot, into: &chartShelves)
            for s in chartShelves where !s.cards.isEmpty {
                shelves.append(s)
            }
        }
        return SpotifyBrowsePage(uri: uri, title: "Nhạc Việt", subcategories: subcats, shelves: shelves)
    }

    private func fetchVietnameseSubgenrePage(uri: String, query: String, title: String) async -> SpotifyBrowsePage {
        let q = query.isEmpty ? title : query
        guard let res = try? await search(q) else {
            return SpotifyBrowsePage(uri: uri, title: title, subcategories: [], shelves: [])
        }
        var shelves: [ShelfItem] = []
        if !res.playlists.isEmpty {
            shelves.append(ShelfItem(title: "Playlist \(title)", cards: Array(res.playlists.prefix(18))))
        }
        if !res.albums.isEmpty {
            shelves.append(ShelfItem(title: "Album nổi bật", cards: Array(res.albums.prefix(15))))
        }
        if !res.tracks.isEmpty {
            let songCards = res.tracks.prefix(15).map { tr in
                CardItem(title: tr.title, subtitle: tr.artist, thumb: tr.thumb, kind: "song", id: tr.id, track: tr)
            }
            shelves.append(ShelfItem(title: "Bài hát thịnh hành", cards: Array(songCards)))
        }
        return SpotifyBrowsePage(uri: uri, title: title, subcategories: [], shelves: shelves)
    }

    private func collectGridCardShelves(_ el: Any, into out: inout [ShelfItem]) {
        if let dict = JsonSafe.dict(el) {
            if let grid = JsonSafe.dict(dict["gridRenderer"]) {
                let headerTitle = runsText(JsonSafe.dict(JsonSafe.dict(grid["header"])?["gridHeaderRenderer"])?["title"])
                let items = JsonSafe.dictArray(grid["items"])
                var cards: [CardItem] = []
                for raw in items {
                    if let r = JsonSafe.dict(raw["musicTwoRowItemRenderer"]),
                       let card = parseTwoRowItem(r) {
                        cards.append(card)
                    }
                }
                if !cards.isEmpty {
                    let title = headerTitle.isEmpty ? "Playlist nổi bật" : headerTitle
                    if !out.contains(where: { $0.title == title }) {
                        out.append(ShelfItem(title: title, cards: cards))
                    }
                }
                return
            }
            for v in dict.values { collectGridCardShelves(v, into: &out) }
        } else if let arr = JsonSafe.array(el) {
            for v in arr { collectGridCardShelves(v, into: &out) }
        }
    }

    /// Converts YouTube Music's ARGB leftStripeColor into a rich, readable card background hex
    /// so bold white titles always have crisp contrast just like Spotify's genre cards.
    private static func ytmGenreColorHex(_ argb: Int?, fallbackIndex: Int) -> String {
        let palette = ["#477D95", "#BA5D07", "#8D1F34", "#E8115B", "#E13300", "#1E78E8", "#8D67AB", "#148A08", "#0D73EC", "#7358FF"]
        guard let argb else { return palette[fallbackIndex % palette.count] }
        var r = Double((argb >> 16) & 0xFF) / 255.0
        var g = Double((argb >> 8) & 0xFF) / 255.0
        var b = Double(argb & 0xFF) / 255.0
        // If too neutral/grey or too bright for white text, darken/tint cleanly.
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        if maxC - minC < 0.08 {
            return palette[fallbackIndex % palette.count]
        }
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        if lum > 0.58 {
            let scale = 0.52 / max(lum, 0.01)
            r = min(1, r * scale)
            g = min(1, g * scale)
            b = min(1, b * scale)
        } else if lum < 0.16 {
            r = min(1, r * 1.45 + 0.05)
            g = min(1, g * 1.45 + 0.05)
            b = min(1, b * 1.45 + 0.05)
        }
        return String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    func videoCaptions(for videoID: String, songDurMs: Int64) async -> (lines: [LyricLine], isManual: Bool) {
        guard videoID.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil,
              let playerURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else { return ([], false) }
        let androidUA = "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip"
        let payload: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "ANDROID",
                    "clientVersion": "20.10.38",
                    "hl": "vi",
                    "gl": "VN"
                ]
            ],
            "videoId": videoID
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return ([], false) }
        var req = URLRequest(url: playerURL, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(androidUA, forHTTPHeaderField: "User-Agent")
        guard let (pData, pResp) = try? await session.data(for: req),
              let pCode = (pResp as? HTTPURLResponse)?.statusCode, (200...299).contains(pCode),
              let root = JsonSafe.parseObject(pData),
              let captions = JsonSafe.dict(root["captions"]),
              let renderer = JsonSafe.dict(captions["playerCaptionsTracklistRenderer"]) else { return ([], false) }
        let tracks = JsonSafe.dictArray(renderer["captionTracks"])
        guard !tracks.isEmpty else { return ([], false) }

        let ranked = tracks.sorted { a, b in
            let aManual = (a["kind"] as? String) != "asr"
            let bManual = (b["kind"] as? String) != "asr"
            if aManual != bManual { return aManual }
            let aVi = (a["languageCode"] as? String)?.lowercased().hasPrefix("vi") == true
            let bVi = (b["languageCode"] as? String)?.lowercased().hasPrefix("vi") == true
            if aVi != bVi { return aVi }
            return false
        }

        for track in ranked.prefix(2) {
            let isManual = (track["kind"] as? String) != "asr"
            guard let base = track["baseUrl"] as? String,
                  let url = URL(string: base), url.scheme == "https" else { continue }
            var cReq = URLRequest(url: url, timeoutInterval: 8)
            cReq.httpShouldHandleCookies = false
            cReq.setValue(androidUA, forHTTPHeaderField: "User-Agent")
            guard let (cData, cResp) = try? await session.data(for: cReq),
                  let cCode = (cResp as? HTTPURLResponse)?.statusCode, (200...299).contains(cCode),
                  !cData.isEmpty else { continue }

            let lines: [LyricLine]
            if let cObj = JsonSafe.parseObject(cData) {
                lines = Self.parseYouTubeJson3Captions(cObj, songDurMs: songDurMs)
            } else if let xmlText = String(data: cData, encoding: .utf8), xmlText.contains("<timedtext") || xmlText.contains("<transcript") {
                lines = Self.parseYouTubeXmlCaptions(cData, songDurMs: songDurMs)
            } else {
                let cues = SpotifyEngine.parsePodcastTranscript(data: cData, durationMs: Int(songDurMs))
                let raw = cues.map { LyricLine(startMs: Int64(($0.start * 1000).rounded()), endMs: Int64(($0.end * 1000).rounded()), text: $0.text) }
                lines = LyricsParser.finalizeLines(raw, songDurMs: songDurMs)
            }
            if lines.contains(where: { !$0.instrumental }) { return (lines, isManual) }
        }
        return ([], false)
    }

    struct CaptionToken {
        let text: String
        let startMs: Int64
        let endMs: Int64
    }

    private static func parseYouTubeXmlCaptions(_ data: Data, songDurMs: Int64) -> [LyricLine] {
        final class Parser: NSObject, XMLParserDelegate {
            var tokens: [CaptionToken] = []
            private var inP = false
            private var pStart: Int64 = 0
            private var pDur: Int64 = 0
            private var inS = false
            private var sOffset: Int64 = 0
            private var sText = ""
            private var pText = ""
            private var pSegs: [(text: String, startMs: Int64)] = []

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                if elementName == "p" {
                    inP = true
                    pStart = Int64(attributeDict["t"] ?? "") ?? 0
                    pDur = Int64(attributeDict["d"] ?? "") ?? 0
                    pText = ""
                    pSegs = []
                } else if elementName == "text" {
                    inP = true
                    pStart = Int64(((Double(attributeDict["start"] ?? "") ?? 0) * 1000).rounded())
                    pDur = Int64(((Double(attributeDict["dur"] ?? "") ?? 0) * 1000).rounded())
                    pText = ""
                    pSegs = []
                } else if inP && elementName == "s" {
                    inS = true
                    sOffset = max(0, Int64(attributeDict["t"] ?? "") ?? 0)
                    sText = ""
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inS { sText += string }
                else if inP { pText += string }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                if elementName == "s" && inS {
                    inS = false
                    let cleaned = YtmEngine.cleanCaptionText(sText)
                    if !cleaned.isEmpty {
                        for part in cleaned.split(whereSeparator: \.isWhitespace) {
                            pSegs.append((String(part), pStart + sOffset))
                        }
                    }
                } else if (elementName == "p" || elementName == "text") && inP {
                    inP = false
                    if pSegs.isEmpty {
                        let cleaned = YtmEngine.cleanCaptionText(pText)
                        if !cleaned.isEmpty {
                            for part in cleaned.split(whereSeparator: \.isWhitespace) {
                                pSegs.append((String(part), pStart))
                            }
                        }
                    }
                    guard !pSegs.isEmpty else { return }
                    let span = max(Int64(250), pDur > 0 ? pDur : Int64(pSegs.count) * 280)
                    for (idx, item) in pSegs.enumerated() {
                        let wStart = (item.startMs > pStart || idx == 0)
                            ? item.startMs
                            : pStart + (span * Int64(idx)) / Int64(pSegs.count)
                        let wEnd: Int64
                        if idx + 1 < pSegs.count, pSegs[idx + 1].startMs > wStart {
                            wEnd = pSegs[idx + 1].startMs
                        } else {
                            wEnd = max(wStart + 120, pStart + (span * Int64(idx + 1)) / Int64(pSegs.count))
                        }
                        if let last = tokens.last, last.text == item.text, abs(last.startMs - wStart) < 120 { continue }
                        tokens.append(CaptionToken(text: item.text, startMs: wStart, endMs: wEnd))
                    }
                }
            }
        }
        let delegate = Parser()
        let xml = XMLParser(data: data)
        xml.shouldResolveExternalEntities = false
        xml.delegate = delegate
        _ = xml.parse()
        return reflowCaptionTokens(delegate.tokens, songDurMs: songDurMs)
    }

    private static func parseYouTubeJson3Captions(_ root: [String: Any], songDurMs: Int64) -> [LyricLine] {
        let events = JsonSafe.dictArray(root["events"])
        guard !events.isEmpty else { return [] }

        var tokens: [CaptionToken] = []
        for (idx, event) in events.enumerated() {
            guard let eventStart = JsonSafe.int64(event["tStartMs"]), eventStart >= 0 else { continue }
            let segs = JsonSafe.dictArray(event["segs"])
            guard !segs.isEmpty else { continue }
            let rawDur = JsonSafe.int64(event["dDurationMs"]) ?? 0
            let nextEventStart = (idx + 1 < events.count) ? (JsonSafe.int64(events[idx + 1]["tStartMs"]) ?? 0) : 0
            let eventEnd: Int64 = {
                if rawDur > 0 { return eventStart + rawDur }
                if nextEventStart > eventStart { return min(nextEventStart, eventStart + 6_000) }
                return eventStart + 2_500
            }()

            var segItems: [(text: String, startMs: Int64)] = []
            for seg in segs {
                guard let raw = JsonSafe.string(seg["utf8"]) else { continue }
                let cleaned = cleanCaptionText(raw)
                guard !cleaned.isEmpty else { continue }
                let offset = max(0, JsonSafe.int64(seg["tOffsetMs"]) ?? 0)
                let start = eventStart + offset
                for part in cleaned.split(whereSeparator: \.isWhitespace) {
                    segItems.append((String(part), start))
                }
            }
            guard !segItems.isEmpty else { continue }
            let span = max(Int64(200), eventEnd - eventStart)
            for (wIdx, item) in segItems.enumerated() {
                let wStart: Int64
                if item.startMs > eventStart || wIdx == 0 {
                    wStart = item.startMs
                } else {
                    wStart = eventStart + (span * Int64(wIdx)) / Int64(segItems.count)
                }
                let wEnd: Int64
                if wIdx + 1 < segItems.count, segItems[wIdx + 1].startMs > wStart {
                    wEnd = segItems[wIdx + 1].startMs
                } else {
                    wEnd = max(wStart + 120, eventStart + (span * Int64(wIdx + 1)) / Int64(segItems.count))
                }
                if let last = tokens.last, last.text == item.text, abs(last.startMs - wStart) < 120 {
                    continue
                }
                tokens.append(CaptionToken(text: item.text, startMs: wStart, endMs: wEnd))
            }
        }
        return reflowCaptionTokens(tokens, songDurMs: songDurMs)
    }

    static func reflowCaptionTokens(_ input: [CaptionToken], songDurMs: Int64) -> [LyricLine] {
        guard input.count >= 2 else { return [] }
        let tokens = input.sorted { $0.startMs < $1.startMs }

        func isSentenceEnd(_ word: String) -> Bool {
            guard let last = word.last, ".!?…".contains(last) else { return false }
            let lower = word.lowercased()
            let abbrevs: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "st.", "jr.", "sr.", "vs.", "no."]
            return !abbrevs.contains(lower)
        }

        func isLyricLineStart(at index: Int, currentCount: Int) -> Bool {
            guard currentCount >= 4, index > 0, index + 1 < tokens.count else { return false }
            let tok = tokens[index]
            let prev = tokens[index - 1]
            let next = tokens[index + 1]
            guard let firstCh = tok.text.first, firstCh.isUppercase else { return false }
            // Skip multi-word proper names ("Trịnh Ngọc Quang") and titled names ("anh Quang", "chị Mai").
            if let prevFirst = prev.text.first, prevFirst.isUppercase { return false }
            if let nextFirst = next.text.first, nextFirst.isUppercase { return false }
            let prevLower = prev.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let titlePrefixes: Set<String> = [
                "anh", "chị", "em", "cô", "chú", "ông", "bà", "thằng", "con", "cậu", "bác",
                "mr", "ms", "mrs", "dr", "dj", "mc"
            ]
            return !titlePrefixes.contains(prevLower)
        }

        // Pass 1: Segment into natural Spotify-style lyric lines (musical pauses, punctuation, or capitalized line starts).
        var sentences: [[CaptionToken]] = []
        var current: [CaptionToken] = []
        for (idx, tok) in tokens.enumerated() {
            if let prev = current.last {
                let gap = tok.startMs - prev.endMs
                let pauseBreak = gap >= 1_400 || (current.count >= 4 && gap >= 900)
                if pauseBreak || isLyricLineStart(at: idx, currentCount: current.count) {
                    sentences.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            }
            current.append(tok)
            if isSentenceEnd(tok.text) {
                sentences.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            sentences.append(current)
        }

        // Merge tiny 1–2 word orphan tails (caused by a held note/pause) back into the previous unfinished sentence.
        var mergedSentences: [[CaptionToken]] = []
        for sent in sentences {
            if var prev = mergedSentences.last,
               sent.count <= 2,
               let prevLast = prev.last,
               let sentFirst = sent.first,
               !isSentenceEnd(prevLast.text),
               sentFirst.startMs - prevLast.endMs < 2_500 {
                prev.append(contentsOf: sent)
                mergedSentences[mergedSentences.count - 1] = prev
            } else {
                mergedSentences.append(sent)
            }
        }

        // Pass 2: Balance long sentences into even, natural lyric lines (no 1–3 word orphan tails).
        let clauseStarters: Set<String> = [
            "nhưng", "mà", "nên", "vì", "khi", "nếu", "để", "rồi", "hay", "hoặc", "còn", "thì",
            "but", "and", "when", "while", "because", "so", "if", "though"
        ]
        let danglingEnders: Set<String> = [
            "của", "và", "với", "cho", "từ", "đến", "ở", "tại", "trong", "trên", "dưới",
            "là", "đã", "đang", "sẽ", "không", "chẳng", "chưa", "cũng", "rất", "quá", "hơn",
            "cả", "mọi", "những", "các", "một", "từng", "vẫn", "đừng", "hãy",
            "the", "a", "an", "to", "of", "in", "on", "for", "with", "at", "by"
        ]

        func charLength(_ slice: ArraySlice<CaptionToken>) -> Int {
            slice.reduce(0) { $0 + $1.text.count } + max(0, slice.count - 1)
        }

        func balanceSentence(_ sent: [CaptionToken]) -> [[CaptionToken]] {
            let totalChars = charLength(sent[...])
            if sent.count <= 12 && totalChars <= 58 {
                return [sent]
            }
            let byChars = Int(ceil(Double(totalChars) / 44.0))
            let byWords = Int(ceil(Double(sent.count) / 10.0))
            var chunksLeft = max(2, max(byChars, byWords))
            var remaining = sent[...]
            var result: [[CaptionToken]] = []

            while chunksLeft > 1 && remaining.count >= 7 {
                let remChars = charLength(remaining)
                let idealChars = Double(remChars) / Double(chunksLeft)
                let minWords = min(4, remaining.count / 2)
                let maxWords = max(minWords, remaining.count - max(4, (chunksLeft - 1) * 4))

                var bestCut = minWords
                var bestScore = -Double.greatestFiniteMagnitude
                var prefixChars = 0

                for offset in 0..<maxWords {
                    let tok = remaining[remaining.index(remaining.startIndex, offsetBy: offset)]
                    prefixChars += tok.text.count + (offset > 0 ? 1 : 0)
                    let cut = offset + 1
                    guard cut >= minWords else { continue }

                    var score = -abs(Double(prefixChars) - idealChars)
                    if let lastCh = tok.text.last, ",;:".contains(lastCh) {
                        score += 18
                    }
                    let nextTok = remaining[remaining.index(remaining.startIndex, offsetBy: cut)]
                    let gap = nextTok.startMs - tok.endMs
                    if gap >= 350 {
                        score += min(18, Double(gap) / 40.0)
                    }
                    let nextLower = nextTok.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if clauseStarters.contains(nextLower) {
                        score += 8
                    }
                    let curLower = tok.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if danglingEnders.contains(curLower) {
                        score -= 12
                    }
                    if score > bestScore {
                        bestScore = score
                        bestCut = cut
                    }
                }

                let splitIdx = remaining.index(remaining.startIndex, offsetBy: bestCut)
                result.append(Array(remaining[..<splitIdx]))
                remaining = remaining[splitIdx...]
                chunksLeft -= 1
            }
            if !remaining.isEmpty {
                result.append(Array(remaining))
            }
            return result
        }

        // Pass 3: Clean lyric typography (capitalize line start, strip trailing '.' / ',' / ';') & non-overlapping word timing.
        func formatLineWord(_ raw: String, isFirst: Bool, isLast: Bool) -> String {
            var s = raw
            if isLast, s.count > 1, !s.hasSuffix("..."), let last = s.last, ".,;:".contains(last) {
                s.removeLast()
            }
            if isFirst, let firstIdx = s.firstIndex(where: { $0.isLetter }) {
                let upper = String(s[firstIdx]).uppercased()
                s.replaceSubrange(firstIdx...firstIdx, with: upper)
            }
            return s
        }

        var rawLines: [LyricLine] = []
        for sent in mergedSentences {
            for chunk in balanceSentence(sent) {
                guard let first = chunk.first, let last = chunk.last else { continue }
                let startMs = first.startMs
                let endMs = max(startMs + 300, last.endMs)
                var formattedTexts: [String] = []
                formattedTexts.reserveCapacity(chunk.count)
                var words: [LyricWord] = []
                words.reserveCapacity(chunk.count)
                for (idx, tok) in chunk.enumerated() {
                    let display = formatLineWord(tok.text, isFirst: idx == 0, isLast: idx == chunk.count - 1)
                    formattedTexts.append(display)
                    let wStart = min(max(startMs, tok.startMs), endMs - 1)
                    let nextStart = idx + 1 < chunk.count ? max(wStart + 1, chunk[idx + 1].startMs) : endMs
                    let wEnd = min(endMs, nextStart)
                    words.append(LyricWord(startMs: wStart, durMs: max(1, wEnd - wStart), text: display))
                }
                let text = formattedTexts.joined(separator: " ")
                rawLines.append(LyricLine(startMs: startMs, endMs: endMs, text: text, words: words))
            }
        }

        guard !rawLines.isEmpty else { return [] }
        for idx in 0..<(rawLines.count - 1) {
            let nextStart = rawLines[idx + 1].startMs
            if rawLines[idx].endMs > nextStart {
                rawLines[idx].endMs = max(rawLines[idx].startMs + 1, nextStart)
            }
        }
        return LyricsParser.finalizeLines(rawLines, songDurMs: songDurMs)
    }

    private static func cleanCaptionText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
        text = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\s*>>\s*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
