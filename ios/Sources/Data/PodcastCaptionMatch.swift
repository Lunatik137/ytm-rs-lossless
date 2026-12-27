import Foundation

enum PodcastCaptionMatch {
    private static func normalized(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func title(_ value: String, for episode: SpotifyPodcastEpisode) -> Bool {
        let name = normalized(episode.title)
        let series = normalized(episode.show?.title ?? "")
        let candidate = normalized(value)
        guard !name.isEmpty, !candidate.isEmpty else { return false }
        if [name, series + name, name + series].contains(candidate) { return true }

        // Match reordered YouTube podcast titles (e.g. Spotify "Guest: Main Topic" vs YouTube "Main Topic - Guest | Show #220").
        if let colon = episode.title.range(of: ":") {
            let sub = normalized(String(episode.title[colon.upperBound...]))
            if sub.count >= 14, candidate.contains(sub) { return true }
        }
        let epWords = Set(LosslessMatching.norm(episode.title).split(separator: " ").map(String.init).filter { $0.count >= 2 })
        let candWords = Set(LosslessMatching.norm(value).split(separator: " ").map(String.init).filter { $0.count >= 2 })
        if epWords.count >= 4 {
            let overlap = epWords.intersection(candWords).count
            if overlap * 100 >= epWords.count * 65 { return true }
        }
        return false
    }

    static func url(_ player: [String: Any], id: String, episode: SpotifyPodcastEpisode) -> URL? {
        guard let show = episode.show, episode.durationMs > 0,
              JsonSafe.dict(player["playabilityStatus"])?["status"] as? String == "OK",
              let details = JsonSafe.dict(player["videoDetails"]), details["videoId"] as? String == id,
              let author = details["author"] as? String else { return nil }
        let normAuthor = normalized(author)
        let normShow = normalized(show.title)
        let normPub = normalized(show.publisher)
        let authorMatches = !normAuthor.isEmpty && (
            normAuthor == normShow || normAuthor == normPub
                || (normShow.count >= 4 && (normAuthor.contains(normShow) || normShow.contains(normAuthor)))
                || (normPub.count >= 4 && (normAuthor.contains(normPub) || normPub.contains(normAuthor)))
        )
        let episodeSec = Double(episode.durationMs) / 1000
        let tolerance = episodeSec >= 900 ? min(300.0, episodeSec * 0.05) : 2.0
        guard authorMatches,
              let name = details["title"] as? String, title(name, for: episode),
              let length = JsonSafe.double(details["lengthSeconds"]),
              abs(length - episodeSec) <= tolerance,
              let captions = JsonSafe.dict(player["captions"]),
              let renderer = JsonSafe.dict(captions["playerCaptionsTracklistRenderer"]) else { return nil }
        let tracks = JsonSafe.dictArray(renderer["captionTracks"])
        for track in tracks.filter({ $0["kind"] as? String != "asr" }) + tracks.filter({ $0["kind"] as? String == "asr" }) {
            guard let base = track["baseUrl"] as? String, var parts = URLComponents(string: base),
                  parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
                  ["www.youtube.com", "youtube.com", "music.youtube.com"].contains(parts.host ?? ""),
                  parts.path == "/api/timedtext", let items = parts.queryItems,
                  items.filter({ $0.name == "v" }).map({ $0.value }) == [id] else { continue }
            parts.queryItems = items.filter { $0.name != "fmt" } + [URLQueryItem(name: "fmt", value: "vtt")]
            return parts.url
        }
        return nil
    }
}
