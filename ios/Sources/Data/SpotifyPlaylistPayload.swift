import Foundation

struct SpotifyPlaylistPayload {
    let rows: [Any]?
    let total: Int?

    init(_ playlist: [String: Any]) {
        let container = JsonSafe.dict(playlist["content"]) ?? JsonSafe.dict(playlist["items"])
            ?? JsonSafe.dict(playlist["tracks"])
        let page = JsonSafe.dict(container?["data"]) ?? container
        rows = JsonSafe.array(page?["items"])
        total = JsonSafe.int(page?["totalCount"]) ?? JsonSafe.int(page?["total"])
    }

    var episodes: [SpotifyPodcastEpisode] {
        (rows ?? []).compactMap(JsonSafe.dict).compactMap { row in
            let item = JsonSafe.dict(row["itemV2"]) ?? JsonSafe.dict(row["item"]) ?? JsonSafe.dict(row["track"]) ?? row
            let data = JsonSafe.dict(item["data"]) ?? item
            let uri = JsonSafe.string(item["_uri"]) ?? JsonSafe.string(item["uri"]) ?? JsonSafe.string(data["uri"])
            guard uri?.hasPrefix("spotify:episode:") == true || data["type"] as? String == "episode" else { return nil }
            return SpotifyPodcastPayload.episode(data, uri: uri)
        }
    }

    var isKnownEmpty: Bool {
        if let total { return total == 0 && (rows?.isEmpty ?? true) }
        return rows?.isEmpty == true
    }
}
