import Foundation

enum PodcastCaptionMatch {
    private static func normalized(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func title(_ value: String, for episode: SpotifyPodcastEpisode) -> Bool {
        let name = normalized(episode.title)
        let series = normalized(episode.show?.title ?? "")
        let candidate = normalized(value)
        return !name.isEmpty && [name, series + name, name + series].contains(candidate)
    }

    static func url(_ player: [String: Any], id: String, episode: SpotifyPodcastEpisode) -> URL? {
        guard let show = episode.show, episode.durationMs > 0,
              JsonSafe.dict(player["playabilityStatus"])?["status"] as? String == "OK",
              let details = JsonSafe.dict(player["videoDetails"]), details["videoId"] as? String == id,
              let author = details["author"] as? String, !normalized(author).isEmpty,
              [normalized(show.title), normalized(show.publisher)].contains(normalized(author)),
              let name = details["title"] as? String, title(name, for: episode),
              let length = JsonSafe.double(details["lengthSeconds"]),
              abs(length - Double(episode.durationMs) / 1000) <= 2,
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
