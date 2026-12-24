import Foundation

struct SpotifyPublicPodcasts {
    let session: URLSession

    func discovery() async throws -> SpotifyPodcastFeed {
        async let shows = chart("top-podcasts")
        async let episodes = chartEpisodes()
        async let vietnamese = vietnameseDiscovery()
        let local = await vietnamese
        let allEpisodes = local.episodes + (await episodes)
        let allShows = local.shows + (await shows).compactMap(Self.chartShow) + allEpisodes.compactMap(\.show)
        try Task.checkCancellation()
        var showIDs = Set<String>()
        var episodeIDs = Set<String>()
        let feed = SpotifyPodcastFeed(shows: allShows.filter { showIDs.insert($0.id).inserted },
                                      episodes: allEpisodes.filter { episodeIDs.insert($0.id).inserted },
                                      recentEpisodes: local.episodes.filter { !$0.releaseDate.isEmpty }
                                          .sorted { $0.releaseDate > $1.releaseDate })
        guard !feed.shows.isEmpty || !feed.episodes.isEmpty else { throw URLError(.resourceUnavailable) }
        return feed
    }

    private func vietnameseDiscovery() async -> SpotifyPodcastFeed {
        let vietnameseShows = [
            SpotifyPodcastShow(id: "39GCuBVNprJymsZifdwmjg", title: "Have A Sip", publisher: "Vietcetera", artwork: nil),
            SpotifyPodcastShow(id: "3vhBp6pPJEYgGfOXGU8ogu", title: "Tri Kỷ Cảm Xúc", publisher: "Tri Kỷ Cảm Xúc", artwork: nil),
            SpotifyPodcastShow(id: "6vcyNclFEFyS2pVSKFEWJo", title: "Vì sao thế nhỉ!", publisher: "Vì sao thế nhỉ!", artwork: nil),
            SpotifyPodcastShow(id: "5J2nTzOEHjr5lQd48cEr34", title: "Hêu Podcast", publisher: "Hêu Podcast", artwork: nil)
        ]
        let local = await withTaskGroup(of: (Int, SpotifyPodcastShow, SpotifyPodcastEpisode?).self) { group in
            for (index, show) in vietnameseShows.enumerated() {
                group.addTask {
                    guard let page = try? await showPage(show) else { return (index, show, nil) }
                    let newest = page.episodes.filter { !$0.releaseDate.isEmpty }
                        .max { $0.releaseDate < $1.releaseDate }
                    let latest: SpotifyPodcastEpisode?
                    if let id = newest?.id ?? page.episodeIDs.first {
                        latest = (try? await episode(id, show: page.show)) ?? newest
                    } else {
                        latest = nil
                    }
                    return (index, page.show, latest)
                }
            }
            var items: [(Int, SpotifyPodcastShow, SpotifyPodcastEpisode?)] = []
            for await item in group { items.append(item) }
            return items.sorted { $0.0 < $1.0 }
        }
        return SpotifyPodcastFeed(shows: local.filter { $0.1.artwork != nil || $0.2 != nil }.map { $0.1 },
                                  episodes: local.compactMap { $0.2 })
    }

    struct ShowPage: Codable, Sendable {
        let show: SpotifyPodcastShow
        let episodeIDs: [String]
        let episodes: [SpotifyPodcastEpisode]
    }

    func showPage(_ show: SpotifyPodcastShow) async throws -> ShowPage {
        let html = try await html(at: show.url)
        let entity = Self.entity(in: html, uri: "spotify:show:\(show.id)")
        guard let details = entity.flatMap({ SpotifyPodcastPayload.show($0) }) ?? Self.showMetadata(in: html, id: show.id) else {
            throw URLError(.cannotParseResponse)
        }
        let rows = JsonSafe.dictArray(JsonSafe.dict(entity?["pages"])?["items"])
        let episodes = rows.compactMap { row in
            SpotifyPodcastPayload.episode(JsonSafe.dict(row["entity"]) ?? row, show: details)
        }
        var ids = Set<String>()
        guard details.id == show.id else { throw URLError(.cannotParseResponse) }
        return ShowPage(show: details,
                        episodeIDs: (episodes.map(\.id) + Self.episodeIDs(in: html)).filter { ids.insert($0).inserted },
                        episodes: episodes)
    }

    func episodes(from page: ShowPage, limit: Int, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastEpisode> {
        if page.episodeIDs.isEmpty {
            guard page.show.totalEpisodes == 0 else { throw URLError(.cannotParseResponse) }
            return SpotifyPodcastPage(items: [], nextOffset: nil)
        }
        guard offset < page.episodeIDs.count else { throw URLError(.resourceUnavailable) }
        let ids = Array(page.episodeIDs.dropFirst(offset).prefix(limit))
        let rows = page.episodes
        let missing = ids.filter { id in !rows.contains { $0.id == id } }
        let recovered = await loadEpisodes(missing, show: page.show)
        let result = ids.compactMap { id in (rows + recovered).first { $0.id == id } }
        try Task.checkCancellation()
        if !ids.isEmpty, result.isEmpty { throw URLError(.cannotLoadFromNetwork) }
        let end = offset + ids.count
        let more = end < page.episodeIDs.count || end < (page.show.totalEpisodes ?? 0)
        return SpotifyPodcastPage(items: result, nextOffset: more ? end : nil)
    }

    static func showID(from query: String) -> String? {
        if query.hasPrefix("spotify:show:") { return SpotifyPodcastPayload.id(query, type: "show") }
        guard let url = URL(string: query), url.scheme == "https", url.host == "open.spotify.com",
              let showIndex = url.pathComponents.firstIndex(of: "show"),
              url.pathComponents.indices.contains(showIndex + 1) else { return nil }
        return SpotifyPodcastPayload.id(url.pathComponents[showIndex + 1], type: "show")
    }

    static func matches(_ show: SpotifyPodcastShow, query: String) -> Bool {
        [show.title, show.publisher].contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    static func entity(in html: String, uri: String) -> [String: Any]? {
        guard let encoded = capture(#"<script id="initialState"[^>]*>\s*([A-Za-z0-9+/=]+)\s*</script>"#, in: html).first,
              let data = Data(base64Encoded: encoded), let root = JsonSafe.parseObject(data) else { return nil }
        let entities = JsonSafe.dict(root["entities"])
        return JsonSafe.dict(JsonSafe.dict(entities?["items"])?[uri])
    }

    private static func showMetadata(in html: String, id: String) -> SpotifyPodcastShow? {
        let scripts = capture(#"(?s)<script type="application/ld\+json">\s*(.*?)\s*</script>"#, in: html)
        for script in scripts {
            guard let row = JsonSafe.parseObject(Data(script.utf8)), JsonSafe.string(row["@type"]) == "PodcastSeries",
                  let url = JsonSafe.string(row["url"]), showID(from: url) == id,
                  let title = JsonSafe.string(row["name"]), !title.isEmpty else { continue }
            return SpotifyPodcastShow(id: id, title: title, publisher: JsonSafe.string(row["publisher"]) ?? "",
                                      artwork: ArtworkURL.remote(JsonSafe.string(row["image"]))?.absoluteString,
                                      description: JsonSafe.string(row["description"]) ?? "")
        }
        return nil
    }

    static func episodeIDs(in html: String) -> [String] {
        var seen = Set<String>()
        return capture(#"href="(?:https://open\.spotify\.com)?/(?:intl-[a-z-]+/)?episode/([A-Za-z0-9]{22})(?:[?][^"]*)?""#, in: html)
            .filter { seen.insert($0).inserted }
    }

    private static func capture(_ pattern: String, in input: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: input, range: NSRange(input.startIndex..., in: input)).compactMap { match in
            Range(match.range(at: 1), in: input).map { String(input[$0]) }
        }
    }

    private func chart(_ name: String) async -> [[String: Any]] {
        let region = Locale.current.region?.identifier.lowercased() ?? "vn"
        for market in region == "us" ? ["us"] : [region, "us"] {
            let url = URL(string: "https://podcastcharts.byspotify.com/api/charts/\(name)?region=\(market)")!
            guard !Task.isCancelled else { return [] }
            if let data = try? await fetch(url),
               let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               !rows.isEmpty { return rows }
        }
        return []
    }

    private static func chartShow(_ row: [String: Any]) -> SpotifyPodcastShow? {
        guard let id = SpotifyPodcastPayload.id(JsonSafe.string(row["showUri"]), type: "show"),
              let title = JsonSafe.string(row["showName"]) else { return nil }
        return SpotifyPodcastShow(id: id, title: title, publisher: JsonSafe.string(row["showPublisher"]) ?? "",
                                  artwork: ArtworkURL.remote(JsonSafe.string(row["showImageUrl"]))?.absoluteString,
                                  description: JsonSafe.string(row["showDescription"]) ?? "")
    }

    private static func chartEpisode(_ row: [String: Any]) -> SpotifyPodcastEpisode? {
        guard let id = SpotifyPodcastPayload.id(JsonSafe.string(row["episodeUri"]), type: "episode"),
              let title = JsonSafe.string(row["episodeName"]) else { return nil }
        let show = chartShow(row)
        return SpotifyPodcastEpisode(id: id, title: title, description: JsonSafe.string(row["episodeDescription"]) ?? "",
                                     artwork: ArtworkURL.remote(JsonSafe.string(row["episodeImageUrl"]))?.absoluteString ?? show?.artwork,
                                     durationMs: 0, releaseDate: "", explicit: false, show: show)
    }

    private func chartEpisodes() async -> [SpotifyPodcastEpisode] {
        let rows = await chart("top-episodes")
        return await enrich(Array(rows.prefix(16)))
    }

    private func enrich(_ rows: [[String: Any]]) async -> [SpotifyPodcastEpisode] {
        await withTaskGroup(of: (Int, SpotifyPodcastEpisode).self) { group in
            let candidates = rows.compactMap(Self.chartEpisode)
            for (index, candidate) in candidates.enumerated() {
                group.addTask { (index, (try? await episode(candidate.id, show: candidate.show)) ?? candidate) }
            }
            var episodes: [(Int, SpotifyPodcastEpisode)] = []
            for await item in group { episodes.append(item) }
            return episodes.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    private func loadEpisodes(_ ids: [String], show: SpotifyPodcastShow) async -> [SpotifyPodcastEpisode] {
        await withTaskGroup(of: (Int, SpotifyPodcastEpisode?).self) { group in
            for (index, id) in ids.enumerated() {
                group.addTask {
                    guard let item = try? await episode(id, show: nil), item.show?.id == show.id else { return (index, nil) }
                    return (index, item)
                }
            }
            var episodes: [(Int, SpotifyPodcastEpisode?)] = []
            for await item in group { episodes.append(item) }
            return episodes.sorted { $0.0 < $1.0 }.compactMap { $0.1 }
        }
    }

    func episode(_ id: String, show: SpotifyPodcastShow?) async throws -> SpotifyPodcastEpisode {
        guard SpotifyPodcastPayload.id(id, type: "episode") == id else { throw URLError(.badURL) }
        let url = URL(string: "https://open.spotify.com/episode/\(id)")!
        let html = try await html(at: url)
        guard let entity = Self.entity(in: html, uri: "spotify:episode:\(id)"),
              let episode = SpotifyPodcastPayload.episode(entity, show: show) else {
            throw URLError(.cannotParseResponse)
        }
        return episode
    }

    private func html(at url: URL) async throws -> String {
        let data = try await fetch(url)
        guard let html = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return html
    }

    private func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("vi-VN,vi;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await SpotifyRequestCooldown.shared.data(for: request, using: session)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

#if DEBUG
extension SpotifyPublicPodcasts {
    func podcastAuditEpisodes(for show: SpotifyPodcastShow, limit: Int, offset: Int) async throws
        -> (items: [SpotifyPodcastEpisode], next: Int?, issue: String?) {
        let page = try await showPage(show)
        let count = page.episodeIDs.count
        let total = page.show.totalEpisodes ?? show.totalEpisodes
        guard offset < count || (offset == 0 && count == 0) else { throw URLError(.resourceUnavailable) }
        let ids = Array(page.episodeIDs.dropFirst(offset).prefix(limit))
        var lookup = Dictionary(page.episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in ids where lookup[id] == nil {
            try Task.checkCancellation()
            // No playback or preview refresh is started; retrieve only the
            // metadata missing from the same public show page.
            if let loaded = try? await episode(id, show: nil), loaded.show?.id == page.show.id {
                lookup[id] = loaded
            }
        }
        try Task.checkCancellation()
        let result = ids.compactMap { lookup[$0] }
        let end = offset + ids.count
        let next = end < count ? end : nil
        let issue = PodcastAuditCoverage.issue(
            result.count != ids.count ? "Có tập không tải được thông tin từ trang công khai." : nil,
            next == nil && total != count ? "Trang công khai không xác nhận đủ tập; không có đường tải phần còn lại." : nil)
        return (items: result, next: next, issue: issue)
    }

    func podcastAuditDiscoveryShelves() async throws -> [PodcastAuditShelf] {
        let shows = await chart("top-podcasts")
        try Task.checkCancellation()
        let episodes = await chart("top-episodes")
        try Task.checkCancellation()
        let local = await vietnameseDiscovery()
        try Task.checkCancellation()
        let parsedShows = shows.compactMap(Self.chartShow)
        let parsedEpisodes = episodes.compactMap(Self.chartEpisode)
        // These chart endpoints return arrays (not a paged connection).
        // Do not apply the production UI's 16-row cap to an audit.
        return [
            PodcastAuditShelf(title: "Bảng xếp hạng chương trình Spotify", shows: parsedShows, episodes: [],
                              issue: parsedShows.count != shows.count || shows.isEmpty
                                ? "Không tải được đầy đủ bảng xếp hạng chương trình." : nil),
            PodcastAuditShelf(title: "Bảng xếp hạng tập Spotify", shows: [], episodes: parsedEpisodes,
                              issue: parsedEpisodes.count != episodes.count || episodes.isEmpty
                                ? "Không tải được đầy đủ bảng xếp hạng tập." : nil),
            PodcastAuditShelf(title: "Tập mới của các đề xuất Việt Nam", shows: local.shows, episodes: local.episodes,
                              issue: local.shows.count < 4 || local.episodes.count < 4
                                ? "Không tải được tập mới từ một số chương trình đề xuất." : nil)
        ]
    }
}
#endif
