import Foundation

struct SpotifyPodcastShow: Identifiable, Hashable {
    let id: String
    let title: String
    let publisher: String
    let artwork: String?
    var description: String = ""
    var totalEpisodes: Int?

    var url: URL { URL(string: "https://open.spotify.com/show/\(id)")! }
}

struct SpotifyPodcastEpisode: Identifiable, Hashable {
    let id: String
    let title: String
    let description: String
    let artwork: String?
    let durationMs: Int
    let releaseDate: String
    let explicit: Bool
    let show: SpotifyPodcastShow?
    var previewURL: URL?
    var videoArtwork: String?
    var videoPreview = false

    var url: URL { URL(string: "https://open.spotify.com/episode/\(id)")! }
    var embedURL: URL { URL(string: "https://open.spotify.com/embed/episode/\(id)")! }
}

struct SpotifyPodcastFeed {
    var shows: [SpotifyPodcastShow] = []
    var episodes: [SpotifyPodcastEpisode] = []
    var fromHome = false
}

struct SpotifyPodcastPage<Item> {
    let items: [Item]
    let nextOffset: Int?
}

enum SpotifyPodcastPayload {
    static func id(_ raw: String?, type: String) -> String? {
        guard let raw else { return nil }
        let prefix = "spotify:\(type):"
        let value = raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
        return value.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil ? value : nil
    }

    static func show(_ raw: [String: Any], uri: String? = nil) -> SpotifyPodcastShow? {
        let data = JsonSafe.dict(raw["data"]) ?? raw
        let type = JsonSafe.string(data["type"]) ?? JsonSafe.string(data["__typename"])
        if let type, !["show", "podcast"].contains(type.lowercased()) { return nil }
        guard let id = id(uri ?? JsonSafe.string(raw["_uri"]) ?? JsonSafe.string(data["uri"]) ?? JsonSafe.string(data["id"]),
                          type: "show"),
              let title = JsonSafe.string(data["name"]), !title.isEmpty else { return nil }
        let publisher = JsonSafe.string(JsonSafe.dict(data["publisher"])?["name"])
            ?? (data["publisher"] as? String) ?? ""
        return SpotifyPodcastShow(id: id, title: title, publisher: publisher, artwork: artwork(data),
                                  description: JsonSafe.string(data["description"]) ?? JsonSafe.string(data["htmlDescriptionPlain"]) ?? "",
                                  totalEpisodes: JsonSafe.int(data["total_episodes"])
                                      ?? JsonSafe.int(JsonSafe.dict(data["episodesV2"])?["totalCount"]))
    }

    static func episode(_ raw: [String: Any], uri: String? = nil, show fallback: SpotifyPodcastShow? = nil) -> SpotifyPodcastEpisode? {
        let data = JsonSafe.dict(raw["data"]) ?? raw
        let type = JsonSafe.string(data["type"]) ?? JsonSafe.string(data["__typename"])
        if let type, !["episode", "podcast_episode"].contains(type.lowercased()) { return nil }
        guard let id = id(uri ?? JsonSafe.string(raw["_uri"]) ?? JsonSafe.string(data["uri"]) ?? JsonSafe.string(data["id"]),
                          type: "episode"),
              let title = JsonSafe.string(data["name"]), !title.isEmpty else { return nil }
        let series = JsonSafe.dict(data["showOrAudiobook"]) ?? JsonSafe.dict(data["show"]) ?? JsonSafe.dict(data["podcastV2"])
        let parent = series.flatMap { show($0) } ?? fallback
        let date = JsonSafe.string(data["release_date"])
            ?? JsonSafe.string(JsonSafe.dict(data["releaseDate"])?["isoString"]) ?? ""
        let duration = JsonSafe.int(data["duration_ms"])
            ?? JsonSafe.int(JsonSafe.dict(data["duration"])?["totalMilliseconds"]) ?? 0
        let ratings = JsonSafe.array(JsonSafe.dict(data["contentRatingsV2"])?["labels"]) ?? []
        let explicit = JsonSafe.bool(data["explicit"])
            ?? (JsonSafe.string(JsonSafe.dict(data["contentRating"])?["label"]) == "EXPLICIT"
                || ratings.contains { JsonSafe.string($0) == "EXPLICIT" })
        let preview = JsonSafe.dict(data["preview"])
        let video = ArtworkURL.remote(JsonSafe.string(JsonSafe.dict(preview?["video"])?["url"]))
        let audio = ArtworkURL.remote(JsonSafe.string(JsonSafe.dict(preview?["audio"])?["url"])
                                     ?? JsonSafe.string(data["audio_preview_url"]))
        let thumbnail = JsonSafe.dict(JsonSafe.dict(data["videoPreviewThumbnail"])?["imagePreview"])
        let videoArtwork = JsonSafe.dictArray(JsonSafe.dict(thumbnail?["data"])?["sources"]).last
            .flatMap { ArtworkURL.remote(JsonSafe.string($0["url"]))?.absoluteString }
        return SpotifyPodcastEpisode(id: id, title: title, description: JsonSafe.string(data["description"]) ?? "",
                                     artwork: artwork(data) ?? parent?.artwork, durationMs: duration,
                                     releaseDate: String(date.prefix(10)), explicit: explicit, show: parent,
                                     previewURL: video ?? audio, videoArtwork: videoArtwork, videoPreview: video != nil)
    }

    static func home(_ response: [String: Any]) throws -> SpotifyPodcastFeed {
        let home = JsonSafe.dict(JsonSafe.dict(response["data"])?["home"])
        let container = JsonSafe.dict(home?["sectionContainer"])
        let sections = JsonSafe.dict(JsonSafe.dict(container?["sections"])?["data"]) ?? JsonSafe.dict(container?["sections"])
        guard let items = JsonSafe.array(sections?["items"]) else { throw URLError(.badServerResponse) }
        var feed = SpotifyPodcastFeed(fromHome: true)
        var showIDs = Set<String>()
        var episodeIDs = Set<String>()
        for section in items.compactMap({ JsonSafe.dict($0) }) {
            for item in JsonSafe.dictArray(JsonSafe.dict(section["sectionItems"])?["items"]) {
                guard let content = JsonSafe.dict(item["content"]) else { continue }
                let uri = JsonSafe.string(content["uri"]) ?? JsonSafe.string(item["uri"])
                if let episode = episode(content, uri: uri), episodeIDs.insert(episode.id).inserted {
                    feed.episodes.append(episode)
                    if let show = episode.show, showIDs.insert(show.id).inserted {
                        feed.shows.append(show)
                    }
                } else if let show = show(content, uri: uri), showIDs.insert(show.id).inserted {
                    feed.shows.append(show)
                }
            }
        }
        return feed
    }

    static func page<Item>(_ data: [String: Any]?, offset: Int,
                           parse: ([String: Any]) -> Item?) throws -> SpotifyPodcastPage<Item> {
        guard let data, let items = JsonSafe.array(data["items"]) else { throw URLError(.badServerResponse) }
        var nextOffset: Int?
        if let next = JsonSafe.string(data["next"]), !next.isEmpty {
            nextOffset = URLComponents(string: next)?.queryItems?.first { $0.name == "offset" }?.value.flatMap { Int($0) }
            guard let nextOffset, nextOffset > offset else { throw URLError(.badServerResponse) }
        }
        return SpotifyPodcastPage(items: items.compactMap { JsonSafe.dict($0) }.compactMap(parse), nextOffset: nextOffset)
    }

    static func searchShows(_ response: [String: Any], offset: Int, limit: Int) throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        let search = JsonSafe.dict(JsonSafe.dict(response["data"])?["searchV2"])
        return try desktopPage(JsonSafe.dict(search?["podcasts"]), offset: offset, limit: limit) { show($0) }
    }

    static func followedShows(_ response: [String: Any], offset: Int) throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        guard response["errors"] == nil,
              let me = JsonSafe.dict(JsonSafe.dict(response["data"])?["me"]) else {
            throw URLError(.badServerResponse)
        }
        return try desktopPage(JsonSafe.dict(me["libraryV3"]), offset: offset, limit: 50) { item in
            show(JsonSafe.dict(item["podcast"]) ?? JsonSafe.dict(item["show"]) ?? item)
        }
    }

    static func showEpisodes(_ response: [String: Any], show: SpotifyPodcastShow, offset: Int,
                             limit: Int) throws -> SpotifyPodcastPage<SpotifyPodcastEpisode> {
        let podcast = JsonSafe.dict(JsonSafe.dict(response["data"])?["podcastUnionV2"])
        return try desktopPage(JsonSafe.dict(podcast?["episodesV2"]), offset: offset, limit: limit) { item in
            episode(JsonSafe.dict(item["episode"]) ?? item, show: show)
        }
    }

    static func desktopPage<Item>(_ data: [String: Any]?, offset: Int, limit: Int,
                                  parse: ([String: Any]) -> Item?) throws -> SpotifyPodcastPage<Item> {
        guard let data, let rows = JsonSafe.array(data["items"] ?? data["itemsV2"]) else {
            throw URLError(.badServerResponse)
        }
        let consumed = offset + rows.count
        let advertised = JsonSafe.int(JsonSafe.dict(data["pagingInfo"])?["nextOffset"])
        let total = JsonSafe.int(data["totalCount"])
        let next = advertised.flatMap { $0 > offset ? $0 : nil }
            ?? (!rows.isEmpty && (total.map { consumed < $0 } ?? (rows.count >= limit)) ? consumed : nil)
        let items = rows.compactMap { JsonSafe.dict($0) }.compactMap { row in
            parse(JsonSafe.dict(row["itemV2"] ?? row["item"]) ?? row)
        }
        return SpotifyPodcastPage(items: items, nextOffset: next)
    }

    private static func artwork(_ data: [String: Any]) -> String? {
        let sources = JsonSafe.dictArray(data["images"])
            + JsonSafe.dictArray(JsonSafe.dict(data["coverArt"])?["sources"])
        return sources.sorted {
            (JsonSafe.int($0["width"]) ?? 0) > (JsonSafe.int($1["width"]) ?? 0)
        }.lazy.compactMap { ArtworkURL.remote(JsonSafe.string($0["url"]))?.absoluteString }.first
    }
}
