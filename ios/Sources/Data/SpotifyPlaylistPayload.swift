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

    var isKnownEmpty: Bool {
        if let total { return total == 0 && (rows?.isEmpty ?? true) }
        return rows?.isEmpty == true
    }
}
