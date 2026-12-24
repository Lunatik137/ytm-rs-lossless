import Foundation

struct SpotifyPodcastPage<Item> {
    let items: [Item]
    let nextOffset: Int?

    // Only a verified remote page can advance a remote cursor. Local recovery
    // uses the same offset as a retry marker, even after a caller takes a prefix.
    func prefixPage(_ limit: Int, offset: Int) -> Self {
        guard limit > 0 else { return Self(items: [], nextOffset: offset) }
        guard items.count > limit else { return self }
        let (end, overflow) = offset.addingReportingOverflow(limit)
        let next = overflow ? offset : nextOffset.map { max(offset, min($0, end)) } ?? end
        return Self(items: Array(items.prefix(limit)), nextOffset: next)
    }

    // A cached list of IDs may contain gaps in its materialized rows. Never
    // fetch missing rows here and never advance past a gap or assume it is EOF.
    static func cachedPrefix<ID: Hashable>(ids: [ID], rows: [Item], id: KeyPath<Item, ID>,
                                            total: Int?, limit: Int) -> Self? {
        guard limit > 0, !ids.isEmpty else { return nil }
        var byID: [ID: Item] = [:]
        for row in rows { byID[row[keyPath: id]] = row }
        var seen = Set<ID>()
        var result: [Item] = []
        for key in ids.prefix(limit) {
            guard seen.insert(key).inserted, let row = byID[key] else { return nil }
            result.append(row)
        }
        let exhausted = total == ids.count && result.count == ids.count
        guard result.count == limit || exhausted else { return nil }
        return Self(items: result, nextOffset: exhausted ? nil : result.count)
    }
}

extension SpotifyPodcastPage: Codable where Item: Codable {}
extension SpotifyPodcastPage: Sendable where Item: Sendable {}
