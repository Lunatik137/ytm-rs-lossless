import Foundation

enum YtmLibraryPlaylist {
    static func removalActions(in response: [String: Any], videoID: String) -> [[String: String]] {
        var ids = Set<String>()
        func collect(_ value: Any) {
            if let dict = JsonSafe.dict(value) {
                if let row = JsonSafe.dict(dict["musicResponsiveListItemRenderer"]),
                   let item = JsonSafe.dict(row["playlistItemData"]), JsonSafe.string(item["videoId"]) == videoID {
                    if let id = JsonSafe.string(item["playlistSetVideoId"] ?? item["setVideoId"]), !id.isEmpty { ids.insert(id) }
                    let menu = JsonSafe.dict(JsonSafe.dict(row["menu"])?["menuRenderer"])
                    for entry in JsonSafe.dictArray(menu?["items"]) {
                        let service = JsonSafe.dict(JsonSafe.dict(entry["menuServiceItemRenderer"])?["serviceEndpoint"])
                        let edit = JsonSafe.dict(service?["playlistEditEndpoint"])
                        for action in JsonSafe.dictArray(edit?["actions"]) where JsonSafe.string(action["action"]) == "ACTION_REMOVE_VIDEO" {
                            if let id = JsonSafe.string(action["setVideoId"]), !id.isEmpty { ids.insert(id) }
                        }
                    }
                } else {
                    dict.values.forEach(collect)
                }
            } else if let array = JsonSafe.array(value) {
                array.forEach(collect)
            }
        }
        collect(response)
        return ids.sorted().map { ["action": "ACTION_REMOVE_VIDEO", "setVideoId": $0, "removedVideoId": videoID] }
    }

    static func id(_ browseID: String) throws -> String {
        let id = browseID.hasPrefix("VL") ? String(browseID.dropFirst(2)) : browseID
        guard id != "LM", id.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw URLError(.badURL)
        }
        return id
    }

    static func isOwned(_ response: [String: Any], id: String) throws -> Bool {
        let contents = JsonSafe.dict(response["contents"])
        let page = JsonSafe.dict(contents?["twoColumnBrowseResultsRenderer"])
            ?? JsonSafe.dict(contents?["singleColumnBrowseResultsRenderer"])
        let tab = JsonSafe.dict(JsonSafe.dictArray(page?["tabs"]).first?["tabRenderer"])
        let tabContent = JsonSafe.dict(tab?["content"])
        let section = JsonSafe.dict(tabContent?["sectionListRenderer"])
        let headerRows = JsonSafe.dictArray(section?["contents"])
            + [JsonSafe.dict(response["header"])].compactMap { $0 }
        for row in headerRows {
            if let editor = JsonSafe.dict(row["musicEditablePlaylistDetailHeaderRenderer"]) {
                guard JsonSafe.string(editor["playlistId"]) == id else { throw URLError(.badServerResponse) }
                return true
            }
        }
        guard headerRows.contains(where: {
            $0["musicResponsiveHeaderRenderer"] != nil || $0["musicDetailHeaderRenderer"] != nil
        }) else { throw URLError(.badServerResponse) }
        return false
    }
}
