import Foundation

struct SpotifyPodcastShow: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let publisher: String
    let artwork: String?
    var description: String = ""
    var totalEpisodes: Int?
    var rating: Double?
    var ratingCount: Int?
    var category: String?
    var followerCount: Int?

    var librarySubtitle: String {
        let author = publisher.trimmingCharacters(in: .whitespacesAndNewlines)
        return author.isEmpty ? "Podcast" : "Podcast · \(author)"
    }

    static func updatingLibrary(_ current: [Self], with selection: [Self], following: Bool) -> [Self] {
        var ids = Set<String>()
        let unique = selection.filter { ids.insert($0.id).inserted }
        return (following ? unique : []) + current.filter { ids.insert($0.id).inserted }
    }

    var url: URL { URL(string: "https://open.spotify.com/show/\(id)")! }
}

struct SpotifyPodcastEpisode: Codable, Identifiable, Hashable {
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
    var videoAvailable: Bool?
    var audioPreviewURL: URL?

    var hasVideo: Bool { videoPreview || videoAvailable == true }
    var shortVideoURL: URL? { videoPreview ? previewURL : nil }
    var needsEmbeddedPreview: Bool { hasVideo && shortVideoURL == nil }
    static let feedPreviewLimitMs = 30_000
    var url: URL { URL(string: "https://open.spotify.com/episode/\(id)")! }
    var embedURL: URL { URL(string: "https://open.spotify.com/embed/episode/\(id)")! }
    var videoEmbedURL: URL { URL(string: "https://open.spotify.com/embed/episode/\(id)/video")! }
}

struct SpotifyPodcastFeed: Codable, Equatable {
    var shows: [SpotifyPodcastShow] = []
    var episodes: [SpotifyPodcastEpisode] = []
    var fromHome = false
    var recentEpisodes: [SpotifyPodcastEpisode] = []
    var sections: [SpotifyPodcastSection] = []

    var videos: [SpotifyPodcastEpisode] { episodes.filter(\.hasVideo) }

    var recommendedShorts: [SpotifyPodcastEpisode] {
        let videos = self.videos
        var seen = Set<String>()
        if fromHome {
            let byID = Dictionary(videos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let home = sections.flatMap(\.episodeIDs).compactMap { byID[$0] }.filter { seen.insert($0.id).inserted }
            if !home.isEmpty { return home }
        }
        return videos.filter { seen.insert($0.id).inserted }
    }

    var discoveryRows: [SpotifyPodcastFeedRow] {
        let lookup = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { existing, _ in existing })
        var displayed = Set<String>()
        var rows: [SpotifyPodcastFeedRow] = []
        var episodeCount = 0
        let hasVideos = !videos.isEmpty
        let recentIDs = Set(recentEpisodes.map(\.id))
        let rankings = episodes.map(\.id).filter { !recentIDs.contains($0) }
        let groups = sections + [SpotifyPodcastSection(id: "charts", title: fromHome ? "Đang phổ biến trên Spotify" : "Đề xuất từ Spotify",
                                                     episodeIDs: rankings)]
        for group in groups {
            let items = group.episodeIDs.compactMap { lookup[$0] }.filter { displayed.insert($0.id).inserted }
            guard !items.isEmpty else { continue }
            rows.append(.header(group))
            for episode in Self.interleave(items) {
                rows.append(.episode(episode))
                episodeCount += 1
                if episodeCount == 2 && hasVideos { rows.append(.shorts) }
            }
        }
        if hasVideos && episodeCount < 2 { rows.append(.shorts) }
        return rows
    }

    static func interleave(_ episodes: [SpotifyPodcastEpisode]) -> [SpotifyPodcastEpisode] {
        var seen = Set<String>()
        let unique = episodes.filter { seen.insert($0.id).inserted }
        let video = unique.filter(\.hasVideo)
        let audio = unique.filter { !$0.hasVideo }
        return (0..<max(video.count, audio.count)).flatMap { index in
            [index < video.count ? video[index] : nil, index < audio.count ? audio[index] : nil].compactMap { $0 }
        }
    }
}

enum SpotifyPodcastFeedRow: Identifiable {
    case header(SpotifyPodcastSection)
    case episode(SpotifyPodcastEpisode)
    case shorts

    var id: String {
        switch self {
        case .header(let section): return "section-" + section.id
        case .episode(let episode): return "episode-" + episode.id
        case .shorts: return "shorts"
        }
    }
}

struct SpotifyPodcastSection: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let episodeIDs: [String]
}

enum PodcastShortSwipe {
    static func step(vertical: CGFloat, horizontal: CGFloat, projected: CGFloat, height: CGFloat) -> Int {
        guard height > 0, abs(vertical) > abs(horizontal), abs(vertical) >= 10 else { return 0 }
        let flick = projected * vertical > 0 && abs(projected) >= height * 0.30
        guard abs(vertical) >= height * 0.24 || flick else { return 0 }
        return vertical < 0 ? 1 : -1
    }
}

enum PodcastFeedFocus {
    static func allowsPreview(hasPlayer: Bool, minimized: Bool) -> Bool {
        !hasPlayer || minimized
    }

    static func scrollAnchor(in frames: [String: CGRect], viewportHeight: CGFloat) -> String? {
        frames.filter { _, frame in frame.maxY > 0 && frame.minY < viewportHeight }
            .min { first, second in
                first.value.minY == second.value.minY ? first.key < second.key : first.value.minY < second.value.minY
            }?.key
    }

    static func episode(in frames: [String: CGRect], viewportHeight: CGFloat, manualID: String? = nil) -> String? {
        if let manualID, let frame = frames[manualID], viewportHeight > 0,
           frame.height > 0, frame.maxY > 0, frame.minY < viewportHeight {
            return manualID
        }
        let center = viewportHeight / 2
        return frames.filter { _, frame in
            let height = min(frame.height, viewportHeight)
            let visible = min(frame.maxY, viewportHeight) - max(frame.minY, 0)
            return height > 0 && visible / height >= 0.6
        }.min { first, second in
            let firstDistance = abs(first.value.midY - center)
            let secondDistance = abs(second.value.midY - center)
            return firstDistance == secondDistance ? first.key < second.key : firstDistance < secondDistance
        }?.key
    }
}

struct PodcastPlaybackSnapshot {
    let position: Double
    let duration: Double
    let playing: Bool
    let ready: Bool

    var fraction: Double {
        guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
        return min(1, max(0, position / duration))
    }

    func shouldToggleOnVideoTap(controlsVisible: Bool) -> Bool {
        ready && (controlsVisible || !playing)
    }

    func seekTarget(_ seconds: Double) -> Double? {
        guard ready, seconds.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(duration, max(0, seconds))
    }
}

struct PodcastBackgroundPlayback {
    private var deadline: TimeInterval?

    mutating func prepare(_ progress: PodcastPlaybackProgress?, at time: TimeInterval) {
        deadline = nil
        guard let progress, !progress.paused, !progress.buffering,
              progress.durationMs - progress.positionMs > 2_000 else { return }
        deadline = time + 2
    }

    mutating func cancel() { deadline = nil }

    mutating func shouldResume(_ progress: PodcastPlaybackProgress, at time: TimeInterval) -> Bool {
        guard let deadline, time <= deadline, progress.paused, !progress.buffering else { return false }
        cancel()
        return progress.positionMs > 0 && progress.durationMs - progress.positionMs > 1_500
    }
}

struct PodcastPlaybackProgress: Equatable {
    let positionMs: Int
    let durationMs: Int
    let paused: Bool
    let buffering: Bool

    func estimatedPosition(after elapsed: TimeInterval) -> Double {
        let delta = paused || buffering ? 0 : min(max(elapsed, 0), 1.25)
        return min(Double(durationMs) / 1_000, Double(positionMs) / 1_000 + delta)
    }

    var canStartAutomaticPiP: Bool { !paused && !buffering && durationMs > positionMs }

    func finishedEpisode(expectedDurationMs: Int, previous: Self?) -> Bool {
        guard durationMs > 0, !buffering,
              expectedDurationMs <= 0 || durationMs >= expectedDurationMs - 1_500 else { return false }
        if positionMs >= durationMs { return true }
        return paused && positionMs == 0 && previous?.paused == false && previous?.durationMs == durationMs &&
            (previous?.positionMs ?? 0) >= max(durationMs - 1_500, 1)
    }
}

struct PodcastPlaybackBookmark: Codable {
    let episodeID: String
    let audioOnly: Bool

    func restoredEntry(in history: [SpotifyPodcastListeningEntry]) -> SpotifyPodcastListeningEntry? {
        guard let last = history.first, last.id == episodeID, last.durationMs > 0 else { return nil }
        return last
    }
}

struct SpotifyPodcastListeningEntry: Codable, Identifiable {
    var playedAt: Date? = nil
    let episode: SpotifyPodcastEpisode
    let positionMs: Int
    let durationMs: Int

    var id: String { episode.id }
    var fraction: Double { durationMs > 0 ? min(1, Double(positionMs) / Double(durationMs)) : 0 }
    var resumePositionMs: Int { durationMs - positionMs > 1_500 ? positionMs : 0 }

    static func updating(_ entries: [Self], episode: SpotifyPodcastEpisode, progress: PodcastPlaybackProgress, force: Bool = false) -> [Self]? {
        guard !progress.buffering, progress.durationMs > 0, progress.positionMs > 0 || (force && progress.positionMs == 0 && entries.first?.id == episode.id) else { return nil }
        let position = min(progress.positionMs, progress.durationMs)
        if let latest = entries.first, latest.id == episode.id,
           (!force && !progress.paused && position != progress.durationMs && abs(position - latest.positionMs) < 5_000
            || position == latest.positionMs && latest.durationMs == progress.durationMs) { return nil }
        guard !progress.paused || entries.first?.id == episode.id else { return nil }

        var snapshot = episode
        snapshot.videoAvailable = episode.hasVideo
        snapshot.previewURL = nil
        snapshot.audioPreviewURL = nil
        snapshot.videoPreview = false
        let entry = Self(playedAt: progress.paused ? entries.first?.playedAt : .now, episode: snapshot, positionMs: position, durationMs: progress.durationMs)
        return [entry] + entries.lazy.filter { $0.id != episode.id }.prefix(23)
    }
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
        let rating = JsonSafe.dict(JsonSafe.dict(data["rating"])?["averageRating"])
        let topic = JsonSafe.dictArray(JsonSafe.dict(data["topics"])?["items"]).first
        let followers = JsonSafe.int(data["followerCount"]) ?? JsonSafe.int(JsonSafe.dict(data["followers"])?["total"])
        return SpotifyPodcastShow(id: id, title: title, publisher: publisher, artwork: artwork(data),
                                  description: JsonSafe.string(data["description"]) ?? JsonSafe.string(data["htmlDescriptionPlain"]) ?? "",
                                  totalEpisodes: JsonSafe.int(data["total_episodes"])
                                      ?? JsonSafe.int(JsonSafe.dict(data["episodesV2"])?["totalCount"])
                                      ?? JsonSafe.int(JsonSafe.dict(data["pages"])?["totalCount"]),
                                  rating: rating?["average"] as? Double,
                                  ratingCount: JsonSafe.int(rating?["totalRatings"]),
                                  category: JsonSafe.string(topic?["title"]),
                                  followerCount: followers.flatMap { $0 >= 0 ? $0 : nil })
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
        let mediaPreview = JsonSafe.dict(data["mediaPreview"])
        func previewLink(_ fields: [Any?]) -> URL? {
            for field in fields {
                let raw = JsonSafe.string(JsonSafe.dict(field)?["url"]) ?? JsonSafe.string(field)
                if let url = ArtworkURL.remote(raw) { return url }
            }
            return nil
        }
        let video = previewLink([preview?["video"], data["videoPreview"], mediaPreview?["video"], data["video_preview_url"]])
        let audio = previewLink([preview?["audio"], data["audio_preview_url"], data["audioPreview"], mediaPreview?["audio"]])
        let thumbnail = JsonSafe.dict(JsonSafe.dict(data["videoPreviewThumbnail"])?["imagePreview"])
        let videoArtwork = JsonSafe.dictArray(JsonSafe.dict(thumbnail?["data"])?["sources"]).last
            .flatMap { ArtworkURL.remote(JsonSafe.string($0["url"]))?.absoluteString }
        let mediaTypes = JsonSafe.array(data["mediaTypes"])?.compactMap { JsonSafe.string($0) }
        return SpotifyPodcastEpisode(id: id, title: title, description: JsonSafe.string(data["description"]) ?? "",
                                     artwork: artwork(data) ?? parent?.artwork, durationMs: duration,
                                     releaseDate: String(date.prefix(10)), explicit: explicit, show: parent,
                                     previewURL: video ?? audio, videoArtwork: videoArtwork, videoPreview: video != nil,
                                     videoAvailable: mediaTypes?.contains("VIDEO"), audioPreviewURL: video == nil ? nil : audio)
    }

    static func home(_ response: [String: Any]) throws -> SpotifyPodcastFeed {
        let home = JsonSafe.dict(JsonSafe.dict(response["data"])?["home"])
        let container = JsonSafe.dict(home?["sectionContainer"])
        let sections = JsonSafe.dict(JsonSafe.dict(container?["sections"])?["data"]) ?? JsonSafe.dict(container?["sections"])
        guard let items = JsonSafe.array(sections?["items"]) else { throw URLError(.badServerResponse) }
        var feed = SpotifyPodcastFeed(fromHome: true)
        var showIDs = Set<String>()
        var episodeIDs = Set<String>()
        for (index, section) in items.compactMap({ JsonSafe.dict($0) }).enumerated() {
            let metadata = JsonSafe.dict(section["data"])
            let title = JsonSafe.dict(metadata?["title"]) ?? JsonSafe.dict(section["title"])
            let label = JsonSafe.string(title?["transformedLabel"]) ?? JsonSafe.string(title?["translatedBaseText"])
                ?? JsonSafe.string(metadata?["title"]) ?? JsonSafe.string(section["title"])
            var group: [String] = []
            let sectionItems = JsonSafe.dict(section["sectionItems"])
            let sectionItemsPage = JsonSafe.dict(sectionItems?["data"]) ?? sectionItems
            for item in JsonSafe.dictArray(sectionItemsPage?["items"]) {
                guard let content = JsonSafe.dict(item["content"]) else { continue }
                let uri = JsonSafe.string(content["uri"]) ?? JsonSafe.string(item["uri"])
                if let episode = episode(content, uri: uri), episodeIDs.insert(episode.id).inserted {
                    feed.episodes.append(episode)
                    group.append(episode.id)
                    if let show = episode.show, showIDs.insert(show.id).inserted {
                        feed.shows.append(show)
                    }
                } else if let show = show(content, uri: uri), showIDs.insert(show.id).inserted {
                    feed.shows.append(show)
                }
            }
            if !group.isEmpty {
                feed.sections.append(SpotifyPodcastSection(id: "home-\(index)",
                                                           title: label ?? "Đề xuất từ Spotify", episodeIDs: group))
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
        let episodes = JsonSafe.dict(podcast?["episodesV2"]) ?? JsonSafe.dict(podcast?["episodes"]) ?? JsonSafe.dict(podcast?["pages"])
        return try desktopPage(episodes, offset: offset, limit: limit) { item in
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
            parse(JsonSafe.dict(row["itemV2"] ?? row["item"] ?? row["entity"]) ?? row)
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

struct SpotifyPodcastMatches: Codable, Hashable {
    var shows: [SpotifyPodcastShow] = []
    var episodes: [SpotifyPodcastEpisode] = []
    var isEmpty: Bool { shows.isEmpty && episodes.isEmpty }

    static func parse(_ search: [String: Any]) -> Self {
        func items(_ key: String) -> [[String: Any]] {
            guard let section = JsonSafe.dict(search[key]) else { return [] }
            return JsonSafe.dictArray(section["items"] ?? section["itemsV2"]).map {
                JsonSafe.dict($0["itemV2"] ?? $0["item"] ?? $0["entity"]) ?? $0
            }
        }
        let top = items("topResultsV2")
        let shows = (top + items("podcasts") + items("shows")).compactMap { SpotifyPodcastPayload.show($0) }
        let episodes = (top + items("episodes") + items("episodesV2")).compactMap { SpotifyPodcastPayload.episode($0) }
        return Self(shows: shows, episodes: episodes)
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "vi_VN"))
            .replacingOccurrences(of: "đ", with: "d")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    func ranked(for query: String, local: Self, includeRelated: Bool = true) -> Self {
        let term = Self.normalized(query)
        let words = term.split(separator: " ")
        func sorted<T: Identifiable>(_ remote: [T], _ cached: [T], fields: (T) -> (String, String)) -> [T] {
            var seen = Set<T.ID>()
            var buckets = [[T]](repeating: [], count: 5)
            for (index, item) in (remote + cached).enumerated() where seen.insert(item.id).inserted {
                if term.isEmpty {
                    if query.isEmpty || index < remote.count { buckets[0].append(item) }
                    continue
                }
                let (name, creator) = fields(item)
                let title = Self.normalized(name)
                if title == term { buckets[0].append(item) }
                else if title.hasPrefix(term) { buckets[1].append(item) }
                else if title.contains(term) { buckets[2].append(item) }
                else {
                    let combined = title + " " + Self.normalized(creator)
                    if words.allSatisfy({ combined.contains($0) }) { buckets[3].append(item) }
                    else if includeRelated && index < remote.count { buckets[4].append(item) }
                }
            }
            return buckets.flatMap { $0 }
        }
        return Self(shows: sorted(shows, local.shows) { ($0.title, $0.publisher) },
                    episodes: sorted(episodes, local.episodes) {
                        ($0.title, ($0.show?.title ?? "") + " " + ($0.show?.publisher ?? ""))
                    })
    }
}
