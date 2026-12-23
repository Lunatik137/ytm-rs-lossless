#if DEBUG
import Foundation

// Separates stable offsets from provider cursors and URLs. Only IDs/labels leave
// the adapter; credential state stays in the existing engine and store.
struct PodcastAuditRemotePage<Item> {
    let items: [Item]
    let next: String?
    let issue: String?
}

struct PodcastAuditShelf {
    let title: String
    let shows: [SpotifyPodcastShow]
    let episodes: [SpotifyPodcastEpisode]
    let issue: String?
}

enum PodcastAuditCoverage {
    static func issue(_ notes: String?...) -> String? {
        let messages = notes.compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    // Count raw server rows, not successfully parsed/deduplicated objects.
    static func page<Item>(_ data: [String: Any]?, offset: Int, limit: Int,
                           parse: ([String: Any]) throws -> Item?) throws
        -> (items: [Item], next: Int?, issue: String?) {
        guard let data, let rows = JsonSafe.array(data["items"] ?? data["itemsV2"]),
              offset >= 0, offset <= Int.max - rows.count else {
            throw URLError(.badServerResponse)
        }
        var failed = false
        var items: [Item] = []
        for value in rows {
            guard let row = JsonSafe.dict(value) else { failed = true; continue }
            do {
                if let item = try parse(row) { items.append(item) }
            } catch {
                failed = true
            }
        }
        let end = offset + rows.count
        let total = JsonSafe.int(data["total"] ?? data["totalCount"])
        let apiNext = JsonSafe.string(data["next"])
        let restOffset = apiNext.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "offset" }?.value }
            .flatMap { Int($0) }
        let desktopOffset = JsonSafe.int(JsonSafe.dict(data["pagingInfo"])?["nextOffset"])
        let advertised = restOffset ?? desktopOffset
        let malformed = "Phân trang không khớp; chưa xác minh phần còn lại."
        let rowIssue = failed ? "Có mục không đọc được trên trang này." : nil

        if let total, total < 0 || (end > total && !rows.isEmpty) {
            return (items, nil, issue(rowIssue, malformed))
        }
        if apiNext != nil && restOffset == nil {
            return (items, nil, issue(rowIssue, malformed))
        }
        if let advertised {
            // Some Pathfinder payloads use -1/0 as an exhausted marker.
            if advertised <= 0, desktopOffset != nil, restOffset == nil,
               let total, end == total { return (items, nil, rowIssue) }
            guard !rows.isEmpty, advertised > offset else {
                return (items, nil, issue(rowIssue, malformed))
            }
            // Trust neither a gap nor an overlapping server page as exhaustive.
            return (items, advertised, issue(rowIssue, advertised == end ? nil : malformed))
        }
        if let total {
            if end >= total { return (items, nil, rowIssue) }
            return rows.isEmpty ? (items, nil, issue(rowIssue, malformed)) : (items, end, rowIssue)
        }
        // REST uses explicit null to indicate no next page; a positive short
        // page without a total/next may be capped, not an exhaustion signal.
        if data["next"] is NSNull { return (items, nil, rowIssue) }
        if rows.count >= limit && !rows.isEmpty { return (items, end, rowIssue) }
        return (items, nil, issue(rowIssue, "Nguồn không xác nhận đã hết trang."))
    }
}

@MainActor
final class PodcastAuditInventory {
    private enum Source {
        case discovery, following, saved, providerPlaylists
        case search(String, shows: Bool)
        case snapshots([SpotifyPodcastEpisode], [SpotifyPodcastShow], String?)
        case show(SpotifyPodcastShow), providerPlaylist(String)
    }

    private let player: PlayerStore
    private let podcasts: SpotifyPodcastStore
    private let engine: SpotifyEngine
    private let session: UUID
    private let generation: Int
    private var sources: [String: Source] = [:]
    private(set) var episodes: [String: SpotifyPodcastEpisode] = [:]

    init(store: PlayerStore) {
        player = store
        podcasts = store.spotifyPodcasts
        engine = store.podcastAuditEngine
        session = store.spotifyPodcasts.sessionID
        generation = store.podcastAuditEngine.podcastAuditGeneration
    }

    var isCurrentSession: Bool {
        podcasts.sessionID == session && engine.podcastAuditGeneration == generation
    }

    private func requireSession() throws {
        try Task.checkCancellation()
        guard isCurrentSession else { throw URLError(.userAuthenticationRequired) }
    }

    func roots() -> [AuditList] {
        sources.removeAll()
        episodes.removeAll()
        var lists = [register("discovery", "Khám phá podcast", .discovery)]
        if podcasts.signedIn {
            lists += [register("following", "Chương trình đang theo dõi", .following),
                      register("saved", "Tập đã lưu trên Spotify", .saved),
                      register("playlists", "Playlist Spotify", .providerPlaylists)]
        }
        let latest = podcasts.latest
        if !latest.isEmpty {
            lists.append(register("latest", "Tập mới đang hiển thị", .snapshots(latest, [], nil)))
        }
        let history = podcasts.listeningHistory.map(\.episode)
        if !history.isEmpty {
            lists.append(register("history", "Lịch sử nghe trên thiết bị", .snapshots(history, [], nil)))
        }
        let current = player.podcastAuditCurrentEpisodes
        if !current.isEmpty || player.podcastShow != nil {
            lists.append(register("current", "Tập và chương trình đang mở",
                                  .snapshots(current, [player.podcastShow].compactMap { $0 }, nil)))
        }
        if !podcasts.playbackQueue.upcoming.isEmpty || podcasts.playbackQueueOffset != nil {
            let activeShow = player.podcastPlaybackEpisode?.show ?? player.podcastVideo?.episode.show
            let issue = podcasts.playbackQueueOffset != nil && activeShow == nil
                ? "Hàng chờ còn trang; không xác định được chương trình để tải tiếp." : nil
            lists.append(register("queue", "Hàng chờ đang mở",
                                  .snapshots(podcasts.playbackQueue.upcoming, [activeShow].compactMap { $0 }, issue)))
        }
        for playlist in player.spotifyPersonalLibrary.playlists where !playlist.episodes.isEmpty {
            lists.append(register("local:\(playlist.id)", "Playlist trên thiết bị: \(playlist.title)",
                                  .snapshots(playlist.episodes, [], nil)))
        }
        if let collection = player.collectionDetail, collection.platform == .SPOTIFY, collection.kind == "playlist",
           let id = SpotifyPodcastPayload.id(collection.id, type: "playlist") {
            lists.append(register("playlist:\(id)", "Playlist Spotify đang mở: \(collection.title)", .providerPlaylist(id)))
        }
        if player.platform == .SPOTIFY, let results = player.searchResults, let search = results.podcasts {
            let query = results.query.isEmpty ? player.searchQuery : results.query
            lists.append(register("search", "Kết quả tìm kiếm đang hiển thị",
                                  .snapshots(search.episodes, search.shows,
                                             query.isEmpty ? "Không xác định được truy vấn để tải tiếp." : nil)))
            if !query.isEmpty {
                lists.append(register("search:shows", "Tìm kiếm: chương trình", .search(query, shows: true)))
                lists.append(register("search:episodes", "Tìm kiếm: tập podcast", .search(query, shows: false)))
            }
        }
        return lists
    }

    func page(_ list: AuditList, cursor: String?) async throws -> AuditPage {
        try requireSession()
        guard let source = sources[list.id] else { throw URLError(.badServerResponse) }
        switch source {
        case .snapshots(let episodes, let shows, let issue):
            return makePage(episodes, shows: shows, issue: issue)
        case .discovery:
            // Keep the in-session snapshot even if a refresh fails or the
            // endpoint cannot advertise a continuation for Home sections.
            let current = podcasts.feed
            let shelves: [PodcastAuditShelf]
            do {
                shelves = try await engine.podcastAuditDiscovery(signedIn: podcasts.signedIn)
                try requireSession()
            } catch {
                try requireSession()
                guard current != nil else { throw error }
                return makePage((current?.episodes ?? []) + (current?.recentEpisodes ?? []), shows: current?.shows ?? [],
                                issue: "Không tải được danh sách mới; chỉ quét dữ liệu đang hiển thị.")
            }
            var lists = shelves.enumerated().map { index, shelf in
                register("discovery:\(index)", shelf.title, .snapshots(shelf.episodes, shelf.shows, shelf.issue))
            }
            if !podcasts.signedIn, shelves.allSatisfy({ $0.shows.isEmpty && $0.episodes.isEmpty }) {
                lists.append(register("discovery:search:shows", "Khám phá dự phòng: chương trình", .search("podcast", shows: true)))
                lists.append(register("discovery:search:episodes", "Khám phá dự phòng: tập podcast", .search("podcast", shows: false)))
            }
            return makePage((current?.episodes ?? []) + (current?.recentEpisodes ?? []), shows: current?.shows ?? [],
                            lists: lists)
        case .following:
            do {
                let page = try await engine.podcastAuditFollowed(cursor: cursor)
                try requireSession()
                return makePage([], shows: (cursor == nil ? podcasts.followed ?? [] : []) + page.items,
                                next: page.next, issue: page.issue)
            } catch {
                try requireSession()
                guard cursor == nil, let current = podcasts.followed else { throw error }
                return makePage([], shows: current, issue: "Không tải được các trang; chỉ quét chương trình đang hiển thị.")
            }
        case .saved:
            let page = try await engine.podcastAuditSaved(cursor: cursor)
            try requireSession()
            return makePage(page.items, next: page.next, issue: page.issue)
        case .search(let query, let shows):
            let offset = cursor.flatMap { Int($0) } ?? 0
            guard cursor == nil || offset > 0 else { throw URLError(.badServerResponse) }
            let page = try await engine.podcastAuditSearch(query, shows: shows, offset: offset)
            try requireSession()
            return makePage(page.episodes, shows: page.shows, next: page.next, issue: page.issue)
        case .providerPlaylists:
            let page = try await engine.podcastAuditPlaylists(cursor: cursor)
            try requireSession()
            let lists = page.items.map { register("playlist:\($0.id)", "Playlist Spotify: \($0.title)", .providerPlaylist($0.id)) }
            return makePage([], lists: lists, next: page.next, issue: page.issue)
        case .providerPlaylist(let id):
            let page = try await engine.podcastAuditPlaylist(id, cursor: cursor)
            try requireSession()
            return makePage(page.items, next: page.next, issue: page.issue)
        case .show(let show):
            let page = try await engine.podcastAuditShow(show, cursor: cursor)
            try requireSession()
            return makePage(page.items, expandEpisodeShows: false, next: page.next, issue: page.issue)
        }
    }

    private func register(_ id: String, _ title: String, _ source: Source) -> AuditList {
        sources[id] = source
        return AuditList(id: id, title: title)
    }

    private func makePage(_ raw: [SpotifyPodcastEpisode], shows: [SpotifyPodcastShow] = [], lists: [AuditList] = [],
                          expandEpisodeShows: Bool = true, next: String? = nil, issue: String? = nil) -> AuditPage {
        let valid = raw.filter { SpotifyPodcastPayload.id($0.id, type: "episode") == $0.id }
        var found: [AuditList] = []
        var seen = Set<String>()
        for show in shows + (expandEpisodeShows ? valid.compactMap(\.show) : [])
            where SpotifyPodcastPayload.id(show.id, type: "show") == show.id && seen.insert(show.id).inserted {
            let id = "show:\(show.id)"
            let title = "Chương trình: \(show.title)"
            if case .show(let old)? = sources[id], show.totalEpisodes == nil, old.totalEpisodes != nil {
                found.append(AuditList(id: id, title: title))
            } else {
                found.append(register(id, title, .show(show)))
            }
        }
        for episode in valid {
            guard let old = episodes[episode.id] else { episodes[episode.id] = episode; continue }
            let preferNew = (old.durationMs <= 0 && episode.durationMs > 0) || (old.show == nil && episode.show != nil)
            var preferred = preferNew ? episode : old
            let other = preferNew ? old : episode
            if (preferred.previewURL == nil || other.videoPreview && !preferred.videoPreview),
               let url = other.previewURL {
                preferred.previewURL = url
                preferred.videoPreview = other.videoPreview
            }
            preferred.audioPreviewURL = preferred.audioPreviewURL ?? other.audioPreviewURL
            preferred.videoAvailable = preferred.videoAvailable ?? other.videoAvailable
            episodes[episode.id] = preferred
        }
        return AuditPage(episodes: valid.map {
            let item = episodes[$0.id] ?? $0
            return AuditEpisode(id: item.id, title: item.title, durationMs: item.durationMs > 0 ? item.durationMs : nil)
        }, lists: lists + found, next: next, issue: PodcastAuditCoverage.issue(issue,
            valid.count == raw.count ? nil : "Có ID tập không hợp lệ trên trang này."))
    }
}
#endif

#if DEBUG
enum PodcastAuditHome {
    static func shelves(_ response: [String: Any], label: String) throws -> [PodcastAuditShelf] {
        guard response["errors"] == nil,
              let home = JsonSafe.dict(JsonSafe.dict(response["data"])?["home"]),
              let container = JsonSafe.dict(home["sectionContainer"]),
              let sections = JsonSafe.dict(container["sections"]) else { throw URLError(.badServerResponse) }
        let sectionPage = JsonSafe.dict(sections["data"]) ?? sections
        guard let rows = JsonSafe.array(sectionPage["items"]) else { throw URLError(.badServerResponse) }
        var shelves: [PodcastAuditShelf] = []
        let partial = "Nguồn đề xuất còn mục hoặc không xác nhận đã hết trang; Spotube chưa hỗ trợ tải tiếp danh sách này."
        if unresolved(sectionPage, count: rows.count) {
            shelves.append(PodcastAuditShelf(title: label, shows: [], episodes: [], issue: partial))
        }
        for value in rows {
            guard let section = JsonSafe.dict(value) else {
                shelves.append(PodcastAuditShelf(title: label, shows: [], episodes: [], issue: "Có mục đề xuất không đọc được."))
                continue
            }
            let metadata = JsonSafe.dict(section["data"])
            let title = JsonSafe.dict(metadata?["title"]) ?? JsonSafe.dict(section["title"])
            let name = JsonSafe.string(title?["transformedLabel"]) ?? JsonSafe.string(title?["translatedBaseText"])
                ?? JsonSafe.string(metadata?["title"]) ?? JsonSafe.string(section["title"])
            let shelf = [label, name].compactMap { $0 }.joined(separator: ": ")
            guard let slot = JsonSafe.dict(section["sectionItems"]),
                  let items = JsonSafe.array((JsonSafe.dict(slot["data"]) ?? slot)["items"]) else {
                shelves.append(PodcastAuditShelf(title: shelf, shows: [], episodes: [],
                                                 issue: "Không đọc được các mục của danh sách này."))
                continue
            }
            var episodes: [SpotifyPodcastEpisode] = []
            var shows: [SpotifyPodcastShow] = []
            var failures = false
            for value in items {
                guard let row = JsonSafe.dict(value), let content = JsonSafe.dict(row["content"]) else {
                    failures = true
                    continue
                }
                let uri = JsonSafe.string(content["uri"]) ?? JsonSafe.string(row["uri"])
                if let episode = SpotifyPodcastPayload.episode(content, uri: uri) { episodes.append(episode) }
                else if let show = SpotifyPodcastPayload.show(content, uri: uri) { shows.append(show) }
                else if uri == nil || uri?.hasPrefix("spotify:episode:") == true || uri?.hasPrefix("spotify:show:") == true {
                    failures = true
                }
            }
            let issue = PodcastAuditCoverage.issue(
                unresolved(JsonSafe.dict(slot["data"]) ?? slot, count: items.count) ? partial : nil,
                failures ? "Có mục đề xuất không đọc được." : nil)
            if !episodes.isEmpty || !shows.isEmpty || issue != nil {
                shelves.append(PodcastAuditShelf(title: shelf, shows: shows, episodes: episodes, issue: issue))
            }
        }
        return shelves
    }

    private static func unresolved(_ page: [String: Any], count: Int) -> Bool {
        if JsonSafe.int(JsonSafe.dict(page["pagingInfo"])?["nextOffset"]).map({ $0 > 0 }) == true { return true }
        if let next = page["next"], !(next is NSNull) { return true }
        if let total = JsonSafe.int(page["totalCount"] ?? page["total"]) { return total != count }
        if page["next"] is NSNull { return false }
        return true
    }
}
#endif
