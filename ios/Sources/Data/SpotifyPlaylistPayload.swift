import Foundation

struct SpotifyPlaylistPayload {
    let ownerID: String?
    let rows: [Any]?
    let total: Int?

    init(_ playlist: [String: Any]) {
        let wrapper = JsonSafe.dict(playlist["ownerV2"])
        let owner = JsonSafe.dict(wrapper?["data"]) ?? JsonSafe.dict(playlist["owner"])
        ownerID = Self.userID(owner) ?? Self.userID(wrapper)
        let container = JsonSafe.dict(playlist["content"]) ?? JsonSafe.dict(playlist["items"])
            ?? JsonSafe.dict(playlist["tracks"])
        let page = JsonSafe.dict(container?["data"]) ?? container
        rows = JsonSafe.array(page?["items"])
        total = JsonSafe.int(page?["totalCount"]) ?? JsonSafe.int(page?["total"])
    }

    static func userID(_ profile: [String: Any]?) -> String? {
        for field in ["uri", "_uri", "id", "username"] {
            guard let raw = profile?[field] as? String else { continue }
            let value = raw.hasPrefix("spotify:user:") ? String(raw.dropFirst("spotify:user:".count)) : raw
            if !value.isEmpty, !value.contains(":"), !value.contains(where: { $0.isWhitespace }) {
                return value
            }
        }
        return nil
    }

    static func owns(_ ownerID: String?, accountID: String?) -> Bool {
        guard let ownerID, let accountID, !ownerID.isEmpty else { return false }
        return ownerID == accountID
    }

    var orderedURIs: [String]? {
        guard let rows else { return nil }
        var result: [String] = []
        for row in rows {
            guard let raw = JsonSafe.dict(row),
                  let item = JsonSafe.dict(raw["itemV2"] ?? raw["item"] ?? raw["track"]) else { return nil }
            let data = JsonSafe.dict(item["data"]) ?? item
            guard let uri = JsonSafe.string(item["_uri"] ?? item["uri"] ?? data["uri"]),
                  uri.hasPrefix("spotify:track:") || uri.hasPrefix("spotify:episode:") else { return nil }
            result.append(uri)
        }
        return result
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
