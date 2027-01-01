import Foundation

enum ListeningMediaType: String, Codable, Hashable {
    case track
    case podcast
}

enum ListeningActionType: String, Codable, Hashable {
    case played
    case liked
    case addedToPlaylist
}

enum ListeningContextType: String, Codable, Hashable {
    case single
    case playlist
    case album
    case artist
    case liked
    case radio
}

enum RecentMediaFilter: String, CaseIterable, Hashable {
    case all = "Tất cả"
    case music = "Nhạc"
    case podcast = "Podcast"
}

enum RecentPlatformFilter: String, CaseIterable, Hashable {
    case all = "Tất cả"
    case spotify = "Spotify"
    case youtube = "YouTube Music"
}

struct ListeningEvent: Codable, Identifiable, Hashable {
    let id: String
    let platform: PlatformMode
    let mediaType: ListeningMediaType
    let actionType: ListeningActionType
    let itemId: String
    let title: String
    let artist: String
    let artistId: String?
    let artworkUrl: String
    let durationSec: Int
    var listenedSec: Int
    var remainingSec: Int?
    let contextType: ListeningContextType
    let contextId: String?
    let contextTitle: String?
    let contextArtwork: String?
    let timestamp: Date
    let isRemoteImport: Bool
    let track: TrackItem?

    var normalizedKey: String {
        let t = Self.normalizeText(title)
        let a = Self.normalizeText(primaryArtist)
        return "\(t)|\(a)"
    }

    var primaryArtist: String {
        let raw = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "Không rõ nghệ sĩ" }
        let seps = [",", "&", " feat.", " ft.", " x ", " • "]
        var first = raw
        for sep in seps {
            if let range = first.range(of: sep, options: .caseInsensitive) {
                let candidate = String(first[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { first = candidate }
            }
        }
        return first
    }

    var isQualifyingPlay: Bool {
        guard actionType == .played else { return false }
        if isRemoteImport { return true }
        if durationSec > 0 && durationSec < 30 {
            return listenedSec >= max(5, durationSec / 2)
        }
        return listenedSec >= 15
    }

    static func normalizeText(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
        var out = String()
        out.reserveCapacity(folded.count)
        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        if out.last == " " { out.removeLast() }
        return out
    }
}

struct RankedTrackStat: Identifiable, Hashable {
    let id: String
    let rank: Int
    let previousRank: Int?
    let weeksInTop10: Int
    let playCount: Int
    let totalSec: Int
    let title: String
    let artist: String
    let artworkUrl: String
    let platform: PlatformMode
    let track: TrackItem?

    var rankDelta: Int? {
        guard let previousRank else { return nil }
        return previousRank - rank // > 0 moved up, < 0 moved down
    }
}

struct RankedArtistStat: Identifiable, Hashable {
    let id: String
    let rank: Int
    let previousRank: Int?
    let weeksInTop10: Int
    let playCount: Int
    let totalSec: Int
    let name: String
    let artistId: String?
    let artworkUrl: String
    let platform: PlatformMode

    var rankDelta: Int? {
        guard let previousRank else { return nil }
        return previousRank - rank
    }
}

struct WeeklyListeningSummary: Identifiable, Hashable {
    let id: String
    let weekStart: Date
    let weekEnd: Date
    let isCurrentWeek: Bool
    let totalMinutes: Int
    let uniqueTrackCount: Int
    let totalPlayCount: Int
    let topTracks: [RankedTrackStat]
    let topArtists: [RankedArtistStat]

    var hasData: Bool { totalPlayCount > 0 || totalMinutes > 0 }
    var topTrack: RankedTrackStat? { topTracks.first }
    var topArtist: RankedArtistStat? { topArtists.first }

    var dateRangeLabel: String {
        Self.formatRange(start: weekStart, end: weekEnd, includeYear: isCurrentWeek)
    }

    static func formatRange(start: Date, end: Date, includeYear: Bool) -> String {
        let cal = isoCalendar
        let sDay = cal.component(.day, from: start)
        let sMonth = cal.component(.month, from: start)
        let sYear = cal.component(.year, from: start)
        let eDay = cal.component(.day, from: end)
        let eMonth = cal.component(.month, from: end)
        let eYear = cal.component(.year, from: end)

        if includeYear {
            if sYear == eYear && sMonth == eMonth {
                return "\(sDay) – \(eDay) thg \(eMonth), \(eYear)"
            }
            if sYear == eYear {
                return "\(sDay) thg \(sMonth) – \(eDay) thg \(eMonth), \(eYear)"
            }
            return "\(sDay) thg \(sMonth), \(sYear) – \(eDay) thg \(eMonth), \(eYear)"
        } else {
            if sMonth == eMonth {
                return "\(sDay) – \(eDay) thg \(eMonth)"
            }
            return "\(sDay) thg \(sMonth) – \(eDay) thg \(eMonth)"
        }
    }

    static var isoCalendar: Calendar {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = .current
        cal.firstWeekday = 2 // Monday
        return cal
    }
}

struct RecentActivityCluster: Identifiable, Hashable {
    enum Kind: Hashable {
        case playlist(title: String, platform: PlatformMode)
        case artist(name: String, artistId: String?, platform: PlatformMode)
        case standaloneTracks
        case podcastEpisode(episodeTitle: String, showTitle: String, remainingSec: Int?, durationSec: Int)
        case libraryAdded(title: String, isLiked: Bool, count: Int, isPodcast: Bool)
    }

    let id: String
    let kind: Kind
    let primaryArtwork: String
    let secondaryArtworks: [String]
    let events: [ListeningEvent]
    let latestTimestamp: Date

    var platform: PlatformMode {
        events.first?.platform ?? .SPOTIFY
    }

    var distinctTrackCount: Int {
        var seen = Set<String>()
        var count = 0
        for ev in events where seen.insert(ev.normalizedKey).inserted {
            count += 1
        }
        return max(1, count)
    }
}

struct RecentActivityDayGroup: Identifiable, Hashable {
    let id: Date
    let heading: String
    let clusters: [RecentActivityCluster]
}

@MainActor
final class ListeningActivityStore: ObservableObject {
    @Published private(set) var eventsRevision: Int = 0
    @Published private(set) var cachedWeeklySummaries: [WeeklyListeningSummary] = []
    @Published private(set) var isSyncingRemote = false
    @Published private(set) var lastRemoteSync: Date?

    private(set) var events: [ListeningEvent] = []
    private var recentCache: [String: [RecentActivityDayGroup]] = [:]
    private var activeEventId: String?
    private var saveTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private let maxStoredEvents = 4000
    private let storageURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("SpotubeActivity", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("listening_activity_v1.json")
        loadFromDiskAsync()
    }

    // MARK: - Local Recording

    func recordTrackStarted(
        _ track: TrackItem,
        contextType: ListeningContextType = .single,
        contextId: String? = nil,
        contextTitle: String? = nil,
        contextArtwork: String? = nil
    ) {
        let now = Date()
        let platform: PlatformMode = track.isSpotify ? .SPOTIFY : .YOUTUBE
        let dur = max(0, track.effectiveDurationSec)

        // Avoid duplicating the same track if re-triggered within 25s
        if let latest = events.first,
           latest.actionType == .played,
           latest.mediaType == .track,
           !latest.isRemoteImport,
           latest.itemId == track.id,
           now.timeIntervalSince(latest.timestamp) < 25 {
            activeEventId = latest.id
            return
        }

        let id = "loc:\(Int(now.timeIntervalSince1970)):\(UUID().uuidString.prefix(8))"
        let event = ListeningEvent(
            id: id,
            platform: platform,
            mediaType: .track,
            actionType: .played,
            itemId: track.id,
            title: track.title,
            artist: track.artist,
            artistId: nil,
            artworkUrl: track.thumb ?? "",
            durationSec: dur,
            listenedSec: 1,
            remainingSec: nil,
            contextType: contextType,
            contextId: contextId,
            contextTitle: contextTitle,
            contextArtwork: contextArtwork,
            timestamp: now,
            isRemoteImport: false,
            track: track
        )
        events.insert(event, at: 0)
        activeEventId = id
        invalidateAndScheduleSave(recomputeStats: false)
    }

    func accumulateListeningSeconds(_ deltaSec: Int, forTrackId trackId: String) {
        guard deltaSec > 0, let activeId = activeEventId else { return }
        guard let idx = events.firstIndex(where: { $0.id == activeId && $0.itemId == trackId }) else { return }
        let cap = events[idx].durationSec > 0 ? max(events[idx].durationSec + 15, 60) : 1800
        let updated = min(cap, events[idx].listenedSec + deltaSec)
        guard updated != events[idx].listenedSec else { return }
        // Mutate silently without triggering SwiftUI re-renders every 5s during playback
        events[idx].listenedSec = updated
        scheduleSave()
    }

    func recordPodcastPlayed(_ episode: SpotifyPodcastEpisode, remainingSec: Int? = nil) {
        let now = Date()
        let dur = max(0, episode.durationMs / 1000)
        if let idx = events.firstIndex(where: {
            $0.mediaType == .podcast && $0.actionType == .played && $0.itemId == episode.id
                && Calendar.current.isDate($0.timestamp, inSameDayAs: now)
        }) {
            events[idx].remainingSec = remainingSec ?? events[idx].remainingSec
            events[idx].listenedSec = max(events[idx].listenedSec, 30)
            let updated = events.remove(at: idx)
            events.insert(updated, at: 0)
            invalidateAndScheduleSave(recomputeStats: false)
            return
        }

        let showTitle = episode.show?.title ?? "Podcast"
        let showId = episode.show?.id
        let art = episode.artwork ?? episode.show?.artwork ?? ""
        let event = ListeningEvent(
            id: "pod:\(Int(now.timeIntervalSince1970)):\(UUID().uuidString.prefix(8))",
            platform: .SPOTIFY,
            mediaType: .podcast,
            actionType: .played,
            itemId: episode.id,
            title: episode.title,
            artist: showTitle,
            artistId: showId,
            artworkUrl: art,
            durationSec: dur,
            listenedSec: 30,
            remainingSec: remainingSec ?? (dur > 0 ? dur : nil),
            contextType: .single,
            contextId: showId,
            contextTitle: showTitle,
            contextArtwork: art,
            timestamp: now,
            isRemoteImport: false,
            track: nil
        )
        events.insert(event, at: 0)
        invalidateAndScheduleSave(recomputeStats: false)
    }

    func recordLibraryAction(
        _ action: ListeningActionType,
        track: TrackItem,
        playlistTitle: String? = nil,
        playlistArtwork: String? = nil
    ) {
        let now = Date()
        let event = ListeningEvent(
            id: "act:\(Int(now.timeIntervalSince1970)):\(UUID().uuidString.prefix(8))",
            platform: track.isSpotify ? .SPOTIFY : .YOUTUBE,
            mediaType: .track,
            actionType: action,
            itemId: track.id,
            title: track.title,
            artist: track.artist,
            artistId: nil,
            artworkUrl: track.thumb ?? "",
            durationSec: max(0, track.effectiveDurationSec),
            listenedSec: 0,
            remainingSec: nil,
            contextType: action == .liked ? .liked : .playlist,
            contextId: nil,
            contextTitle: action == .liked ? "Bài hát ưa thích" : (playlistTitle ?? "Danh sách phát"),
            contextArtwork: playlistArtwork ?? track.thumb,
            timestamp: now,
            isRemoteImport: false,
            track: track
        )
        events.insert(event, at: 0)
        invalidateAndScheduleSave(recomputeStats: false)
    }

    // MARK: - Remote Merge & Deduplication

    func setSyncing(_ syncing: Bool) {
        isSyncingRemote = syncing
        if !syncing { lastRemoteSync = Date() }
    }

    func mergeRemoteEvents(_ remote: [ListeningEvent]) {
        guard !remote.isEmpty else { return }
        let cal = Calendar.current
        var merged = events
        var changed = false

        for item in remote {
            let key = item.normalizedKey
            let duplicate = merged.contains { existing in
                guard existing.actionType == .played, existing.mediaType == item.mediaType else { return false }
                let sameKey = existing.normalizedKey == key || existing.itemId == item.itemId
                guard sameKey else { return false }
                if abs(existing.timestamp.timeIntervalSince(item.timestamp)) <= 300 {
                    return true
                }
                // YTM history only has day-bucket granularity, so dedupe within same day for remote YTM imports
                if item.platform == .YOUTUBE && item.isRemoteImport
                    && cal.isDate(existing.timestamp, inSameDayAs: item.timestamp) {
                    return true
                }
                return false
            }
            if !duplicate {
                merged.append(item)
                changed = true
            }
        }

        if changed {
            merged.sort { $0.timestamp > $1.timestamp }
            events = Array(merged.prefix(maxStoredEvents))
            invalidateAndScheduleSave(recomputeStats: true)
        }
    }

    // MARK: - Weekly Listening Stats (Off-Main-Thread Cached Computation)

    func refreshWeeklyStats(weeksCount: Int = 8) {
        statsTask?.cancel()
        let snapshot = events
        statsTask = Task.detached(priority: .userInitiated) {
            let computed = Self.computeWeeklySummaries(from: snapshot, weeksCount: weeksCount)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.cachedWeeklySummaries != computed {
                    self.cachedWeeklySummaries = computed
                }
            }
        }
    }

    func weeklySummaries(weeksCount: Int = 8) -> [WeeklyListeningSummary] {
        if cachedWeeklySummaries.isEmpty && !events.isEmpty {
            let computed = Self.computeWeeklySummaries(from: events, weeksCount: weeksCount)
            cachedWeeklySummaries = computed
            return computed
        }
        return cachedWeeklySummaries
    }

    nonisolated private static func computeWeeklySummaries(from events: [ListeningEvent], weeksCount: Int) -> [WeeklyListeningSummary] {
        let cal = WeeklyListeningSummary.isoCalendar
        let now = Date()
        guard let currentWeekInterval = cal.dateInterval(of: .weekOfYear, for: now) else { return [] }

        // Build week intervals from oldest to newest so we can compute rank deltas & weeksInTop10
        var weekStarts: [Date] = []
        for offset in stride(from: weeksCount - 1, through: 0, by: -1) {
            if let ws = cal.date(byAdding: .weekOfYear, value: -offset, to: currentWeekInterval.start) {
                weekStarts.append(ws)
            }
        }

        let qualifyingPlays = events.filter { $0.isQualifyingPlay }

        struct RawTrackBucket {
            var count = 0
            var totalSec = 0
            var latest: ListeningEvent
        }
        struct RawArtistBucket {
            var count = 0
            var totalSec = 0
            var latest: ListeningEvent
        }

        var prevTrackRanks: [String: Int] = [:]
        var prevArtistRanks: [String: Int] = [:]
        var trackTop10Streaks: [String: Int] = [:]
        var artistTop10Streaks: [String: Int] = [:]

        var summaries: [WeeklyListeningSummary] = []

        for (index, start) in weekStarts.enumerated() {
            let endExclusive = cal.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(7 * 86400)
            let endDisplay = cal.date(byAdding: .day, value: 6, to: start) ?? start.addingTimeInterval(6 * 86400)
            let isCurrent = (index == weekStarts.count - 1)

            let weekEvents = qualifyingPlays.filter { $0.timestamp >= start && $0.timestamp < endExclusive }
            let musicEvents = weekEvents.filter { $0.mediaType == .track }

            var totalSec = 0
            for ev in weekEvents {
                if ev.listenedSec > 0 {
                    totalSec += ev.listenedSec
                } else if ev.durationSec > 0 {
                    totalSec += ev.durationSec
                } else {
                    totalSec += 180
                }
            }
            let totalMinutes = totalSec > 0 ? max(1, Int((Double(totalSec) / 60.0).rounded())) : 0

            var trackBuckets: [String: RawTrackBucket] = [:]
            var artistBuckets: [String: RawArtistBucket] = [:]

            for ev in musicEvents {
                let sec = ev.listenedSec > 0 ? ev.listenedSec : (ev.durationSec > 0 ? ev.durationSec : 180)
                let tKey = ev.normalizedKey
                if var b = trackBuckets[tKey] {
                    b.count += 1
                    b.totalSec += sec
                    if ev.timestamp > b.latest.timestamp { b.latest = ev }
                    trackBuckets[tKey] = b
                } else {
                    trackBuckets[tKey] = RawTrackBucket(count: 1, totalSec: sec, latest: ev)
                }

                let aName = ev.primaryArtist
                let aKey = ListeningEvent.normalizeText(aName)
                if !aKey.isEmpty {
                    if var b = artistBuckets[aKey] {
                        b.count += 1
                        b.totalSec += sec
                        if ev.timestamp > b.latest.timestamp { b.latest = ev }
                        artistBuckets[aKey] = b
                    } else {
                        artistBuckets[aKey] = RawArtistBucket(count: 1, totalSec: sec, latest: ev)
                    }
                }
            }

            let sortedTracks = trackBuckets.sorted { lhs, rhs in
                if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
                if lhs.value.totalSec != rhs.value.totalSec { return lhs.value.totalSec > rhs.value.totalSec }
                return lhs.value.latest.timestamp > rhs.value.latest.timestamp
            }

            let sortedArtists = artistBuckets.sorted { lhs, rhs in
                if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
                if lhs.value.totalSec != rhs.value.totalSec { return lhs.value.totalSec > rhs.value.totalSec }
                return lhs.value.latest.timestamp > rhs.value.latest.timestamp
            }

            var currentTrackRanks: [String: Int] = [:]
            let rankedTracks: [RankedTrackStat] = sortedTracks.enumerated().map { idx, pair in
                let rank = idx + 1
                let key = pair.key
                currentTrackRanks[key] = rank
                if rank <= 10 {
                    trackTop10Streaks[key, default: 0] += 1
                }
                let ev = pair.value.latest
                return RankedTrackStat(
                    id: "\(start.timeIntervalSince1970):\(key)",
                    rank: rank,
                    previousRank: prevTrackRanks[key],
                    weeksInTop10: rank <= 10 ? trackTop10Streaks[key, default: 1] : 0,
                    playCount: pair.value.count,
                    totalSec: pair.value.totalSec,
                    title: ev.title,
                    artist: ev.artist,
                    artworkUrl: ev.artworkUrl,
                    platform: ev.platform,
                    track: ev.track
                )
            }

            var currentArtistRanks: [String: Int] = [:]
            let rankedArtists: [RankedArtistStat] = sortedArtists.enumerated().map { idx, pair in
                let rank = idx + 1
                let key = pair.key
                currentArtistRanks[key] = rank
                if rank <= 10 {
                    artistTop10Streaks[key, default: 0] += 1
                }
                let ev = pair.value.latest
                return RankedArtistStat(
                    id: "\(start.timeIntervalSince1970):a:\(key)",
                    rank: rank,
                    previousRank: prevArtistRanks[key],
                    weeksInTop10: rank <= 10 ? artistTop10Streaks[key, default: 1] : 0,
                    playCount: pair.value.count,
                    totalSec: pair.value.totalSec,
                    name: ev.primaryArtist,
                    artistId: ev.artistId,
                    artworkUrl: ev.artworkUrl,
                    platform: ev.platform
                )
            }

            prevTrackRanks = currentTrackRanks
            prevArtistRanks = currentArtistRanks

            summaries.append(WeeklyListeningSummary(
                id: "week:\(Int(start.timeIntervalSince1970))",
                weekStart: start,
                weekEnd: endDisplay,
                isCurrentWeek: isCurrent,
                totalMinutes: totalMinutes,
                uniqueTrackCount: sortedTracks.count,
                totalPlayCount: weekEvents.count,
                topTracks: rankedTracks,
                topArtists: rankedArtists
            ))
        }

        return summaries.reversed()
    }

    // MARK: - Grouped Recent Activity (Spotify "Gần đây" Style)

    func groupedRecentDays(
        mediaFilter: RecentMediaFilter = .all,
        platformFilter: RecentPlatformFilter = .all
    ) -> [RecentActivityDayGroup] {
        let cacheKey = "\(mediaFilter.rawValue)|\(platformFilter.rawValue)"
        if let cached = recentCache[cacheKey] {
            return cached
        }
        let filtered = events.filter { ev in
            switch mediaFilter {
            case .all: break
            case .music: if ev.mediaType != .track { return false }
            case .podcast: if ev.mediaType != .podcast { return false }
            }
            switch platformFilter {
            case .all: break
            case .spotify: if ev.platform != .SPOTIFY { return false }
            case .youtube: if ev.platform != .YOUTUBE { return false }
            }
            return true
        }

        let cal = Calendar.current
        let byDay = Dictionary(grouping: filtered) { cal.startOfDay(for: $0.timestamp) }
        let sortedDays = byDay.keys.sorted(by: >)

        let groups = sortedDays.map { day in
            let dayEvents = (byDay[day] ?? []).sorted { $0.timestamp > $1.timestamp }
            let clusters = buildClusters(for: dayEvents, day: day)
            return RecentActivityDayGroup(
                id: day,
                heading: dayHeading(day),
                clusters: clusters
            )
        }
        recentCache[cacheKey] = groups
        return groups
    }

    private func buildClusters(for dayEvents: [ListeningEvent], day: Date) -> [RecentActivityCluster] {
        var result: [RecentActivityCluster] = []
        var bucketIndex = 0

        for ev in dayEvents {
            if ev.actionType != .played {
                // Group consecutive library actions for the same destination
                let targetTitle = ev.contextTitle ?? (ev.actionType == .liked ? "Bài hát ưa thích" : "Danh sách phát")
                if let last = result.last,
                   case .libraryAdded(let title, let isLiked, let count, let isPodcast) = last.kind,
                   title == targetTitle, isLiked == (ev.actionType == .liked), isPodcast == (ev.mediaType == .podcast) {
                    let combined = last.events + [ev]
                    result[result.count - 1] = RecentActivityCluster(
                        id: last.id,
                        kind: .libraryAdded(title: title, isLiked: isLiked, count: count + 1, isPodcast: isPodcast),
                        primaryArtwork: last.primaryArtwork,
                        secondaryArtworks: Array(Set(combined.map(\.artworkUrl)).prefix(3)),
                        events: combined,
                        latestTimestamp: last.latestTimestamp
                    )
                } else {
                    bucketIndex += 1
                    result.append(RecentActivityCluster(
                        id: "\(Int(day.timeIntervalSince1970)):lib:\(bucketIndex)",
                        kind: .libraryAdded(
                            title: targetTitle,
                            isLiked: ev.actionType == .liked,
                            count: 1,
                            isPodcast: ev.mediaType == .podcast
                        ),
                        primaryArtwork: ev.contextArtwork ?? ev.artworkUrl,
                        secondaryArtworks: [ev.artworkUrl],
                        events: [ev],
                        latestTimestamp: ev.timestamp
                    ))
                }
                continue
            }

            if ev.mediaType == .podcast {
                bucketIndex += 1
                result.append(RecentActivityCluster(
                    id: "\(Int(day.timeIntervalSince1970)):pod:\(ev.id)",
                    kind: .podcastEpisode(
                        episodeTitle: ev.title,
                        showTitle: ev.artist,
                        remainingSec: ev.remainingSec,
                        durationSec: ev.durationSec
                    ),
                    primaryArtwork: ev.artworkUrl,
                    secondaryArtworks: [],
                    events: [ev],
                    latestTimestamp: ev.timestamp
                ))
                continue
            }

            // Music play clustering
            switch ev.contextType {
            case .playlist, .radio, .album:
                let title = (ev.contextTitle?.isEmpty == false ? ev.contextTitle! : ev.title)
                if let last = result.last,
                   case .playlist(let lastTitle, let lastPlatform) = last.kind,
                   lastTitle == title, lastPlatform == ev.platform {
                    let combined = last.events + [ev]
                    result[result.count - 1] = RecentActivityCluster(
                        id: last.id,
                        kind: last.kind,
                        primaryArtwork: last.primaryArtwork,
                        secondaryArtworks: Array(combined.map(\.artworkUrl).filter { !$0.isEmpty }.prefix(3)),
                        events: combined,
                        latestTimestamp: last.latestTimestamp
                    )
                } else {
                    bucketIndex += 1
                    result.append(RecentActivityCluster(
                        id: "\(Int(day.timeIntervalSince1970)):pl:\(bucketIndex)",
                        kind: .playlist(title: title, platform: ev.platform),
                        primaryArtwork: ev.contextArtwork?.isEmpty == false ? ev.contextArtwork! : ev.artworkUrl,
                        secondaryArtworks: [ev.artworkUrl],
                        events: [ev],
                        latestTimestamp: ev.timestamp
                    ))
                }

            case .artist:
                let name = ev.contextTitle?.isEmpty == false ? ev.contextTitle! : ev.primaryArtist
                if let last = result.last,
                   case .artist(let lastName, _, _) = last.kind,
                   lastName.caseInsensitiveCompare(name) == .orderedSame {
                    let combined = last.events + [ev]
                    result[result.count - 1] = RecentActivityCluster(
                        id: last.id,
                        kind: last.kind,
                        primaryArtwork: last.primaryArtwork,
                        secondaryArtworks: [],
                        events: combined,
                        latestTimestamp: last.latestTimestamp
                    )
                } else {
                    bucketIndex += 1
                    result.append(RecentActivityCluster(
                        id: "\(Int(day.timeIntervalSince1970)):ar:\(bucketIndex)",
                        kind: .artist(name: name, artistId: ev.artistId, platform: ev.platform),
                        primaryArtwork: ev.contextArtwork?.isEmpty == false ? ev.contextArtwork! : ev.artworkUrl,
                        secondaryArtworks: [],
                        events: [ev],
                        latestTimestamp: ev.timestamp
                    ))
                }

            case .single, .liked:
                if let last = result.last, case .standaloneTracks = last.kind {
                    let combined = last.events + [ev]
                    result[result.count - 1] = RecentActivityCluster(
                        id: last.id,
                        kind: .standaloneTracks,
                        primaryArtwork: last.primaryArtwork,
                        secondaryArtworks: Array(combined.map(\.artworkUrl).filter { !$0.isEmpty }.prefix(3)),
                        events: combined,
                        latestTimestamp: last.latestTimestamp
                    )
                } else {
                    bucketIndex += 1
                    result.append(RecentActivityCluster(
                        id: "\(Int(day.timeIntervalSince1970)):tr:\(bucketIndex)",
                        kind: .standaloneTracks,
                        primaryArtwork: ev.artworkUrl,
                        secondaryArtworks: [ev.artworkUrl],
                        events: [ev],
                        latestTimestamp: ev.timestamp
                    ))
                }
            }
        }

        return result
    }

    private func dayHeading(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Hôm Nay" }
        if cal.isDateInYesterday(day) { return "Hôm Qua" }
        if let twoDaysAgo = cal.date(byAdding: .day, value: -2, to: cal.startOfDay(for: Date())),
           cal.isDate(day, inSameDayAs: twoDaysAgo) {
            return "Hôm Kia"
        }
        let d = cal.component(.day, from: day)
        let m = cal.component(.month, from: day)
        let y = cal.component(.year, from: day)
        return "Ngày \(d) Thg \(m), \(y)"
    }

    // MARK: - Persistence

    private func loadFromDiskAsync() {
        let url = storageURL
        Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([ListeningEvent].self, from: data) else {
                return
            }
            let sorted = decoded.sorted { $0.timestamp > $1.timestamp }
            let summaries = Self.computeWeeklySummaries(from: sorted, weeksCount: 8)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.events.isEmpty {
                    self.events = sorted
                } else {
                    let existingIds = Set(self.events.map(\.id))
                    let merged = (self.events + sorted.filter { !existingIds.contains($0.id) })
                        .sorted { $0.timestamp > $1.timestamp }
                    self.events = Array(merged.prefix(self.maxStoredEvents))
                }
                self.recentCache.removeAll()
                self.cachedWeeklySummaries = summaries
                self.eventsRevision &+= 1
            }
        }
    }

    private func invalidateAndScheduleSave(recomputeStats: Bool) {
        if events.count > maxStoredEvents {
            events = Array(events.prefix(maxStoredEvents))
        }
        recentCache.removeAll()
        eventsRevision &+= 1
        if recomputeStats {
            refreshWeeklyStats()
        }
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = events
        let url = storageURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

