import Foundation

enum YtmHomeFeed {
    private static let labels = [
        "song mixes": "Tuyển tập bài hát",
        "trending community playlists": "Danh sách phát thịnh hành của cộng đồng",
        "danh sách phát thịnh hành trong cộng đồng người dùng": "Danh sách phát thịnh hành của cộng đồng",
        "shorts featured section vn": "Video ngắn nổi bật tại Việt Nam",
        "unwind + explore": "Thư giãn và khám phá", "deep grooves": "Nhịp điệu sâu lắng",
        "guitar + groove": "Guitar và nhịp điệu", "new music": "Nhạc mới",
        "chill electronic": "Nhạc điện tử thư giãn", "chill beats": "Nhịp điệu thư giãn",
        "recommended playlists": "Danh sách phát đề xuất", "trending": "Đang thịnh hành",
        "listen again and again": "Nghe đi nghe lại", "your favorites": "Nhạc bạn yêu thích",
        "community playlists": "Danh sách phát của cộng đồng",
        "quick picks": "Phát nhanh", "lựa chọn nhanh": "Phát nhanh",
        "recommended": "Đề xuất", "recommended for you": "Đề xuất dành cho bạn",
        "listen again": "Nghe lại", "mixed for you": "Tuyển tập dành cho bạn",
        "today's hits": "Bài hát nổi bật hôm nay", "new & now": "Mới và nổi bật",
        "this year in music": "Âm nhạc năm nay", "chilled": "Thư giãn",
        "new releases": "Mới phát hành", "new albums & singles": "Đĩa nhạc và đĩa đơn mới phát hành",
        "trending songs for you": "Bài hát thịnh hành dành cho bạn",
        "featured playlists for you": "Danh sách phát nổi bật dành cho bạn",
        "covers & remixes": "Bản hát lại và bản phối lại", "charts": "Bảng xếp hạng",
        "music videos": "Video âm nhạc", "similar to": "Tương tự",
        "forgotten favorites": "Bài yêu thích đã lâu chưa nghe", "from your library": "Từ thư viện của bạn",
        "relax": "Thư giãn", "energize": "Nạp năng lượng", "workout": "Tập thể dục",
        "focus": "Tập trung", "commute": "Trên đường đi làm", "đi làm": "Trên đường đi làm",
        "party": "Tiệc tùng", "feel good": "Vui tươi", "romance": "Lãng mạn",
        "sad": "Buồn", "sleep": "Dễ ngủ"
    ]

    static func label(_ text: String) -> String {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = title.lowercased().replacingOccurrences(of: "’", with: "'")
        return labels[key] ?? (title.isEmpty ? "Đề xuất" : title)
    }

    static func subtitle(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)(\d[\d.,]*\s*[KMB]?)\s+views?\b"#,
                                  with: "$1 lượt xem", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(\d[\d.,]*\s*[KMB]?)\s+plays?\b"#,
                                  with: "$1 lượt phát", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(\d+)\s+songs?\b"#,
                                  with: "$1 bài hát", options: .regularExpression)
    }

    static func continuation(_ root: [String: Any]) -> String? {
        let contents = JsonSafe.dict(root["contents"])
        let browse = JsonSafe.dict(contents?["singleColumnBrowseResultsRenderer"])
        let tabs = JsonSafe.dictArray(browse?["tabs"]).compactMap { JsonSafe.dict($0["tabRenderer"]) }
        let tab = tabs.first { JsonSafe.bool($0["selected"]) == true } ?? tabs.first
        let page = JsonSafe.dict(root["continuationContents"])
        let section = JsonSafe.dict(page?["sectionListContinuation"])
            ?? JsonSafe.dict(JsonSafe.dict(tab?["content"])?["sectionListRenderer"])
        let next = JsonSafe.dictArray(section?["continuations"]).first
        return JsonSafe.string(JsonSafe.dict(next?["nextContinuationData"])?["continuation"])
    }

    static func merge(_ shelves: [ShelfItem], previous: [ShelfItem] = [], partial: Bool = false) -> [ShelfItem] {
        var titles: [String] = []
        var groups: [String: ShelfItem] = [:]
        for shelf in shelves {
            let title = label(shelf.title)
            if groups[title] == nil { titles.append(title) }
            var group = groups[title] ?? ShelfItem(title: title)
            var tracks = Set(group.tracks.map(\.id))
            var cards = Set(group.cards.map { $0.kind + ":" + $0.id })
            group.tracks += shelf.tracks.filter { tracks.insert($0.id).inserted }
            for var card in shelf.cards where card.track == nil && cards.insert(card.kind + ":" + card.id).inserted {
                card.subtitle = subtitle(card.subtitle)
                group.cards.append(card)
            }
            groups[title] = group
        }
        if partial {
            for shelf in previous where groups[shelf.title] == nil { groups[shelf.title] = shelf }
        }
        return (previous.map(\.title) + titles).compactMap { groups.removeValue(forKey: $0) }
    }
}
