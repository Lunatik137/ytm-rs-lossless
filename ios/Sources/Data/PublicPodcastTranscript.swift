import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum PublicPodcastTranscript {
    private static let host = "podcasts.whipscribe.com"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 10
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private static func slug(_ name: String, limit: Int = 80) -> String {
        let words = name.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "đ", with: "d")
            .split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
        var result = ""
        for word in words {
            let next = result.isEmpty ? String(word) : result + "-" + word
            if next.count > limit { break }
            result = next
        }
        return result
    }

    static func url(show: String, title: String) -> URL? {
        let series = slug(show)
        let episode = slug(title)
        guard !series.isEmpty, !episode.isEmpty else { return nil }
        return URL(string: "https://\(host)/\(series)/\(episode)")
    }

    struct Reading {
        var cues: [PodcastPreviewCue] = []
        var paragraphs: [String] = []
        var audioURL: URL?
        var hasUnverifiedSources = false
    }

    static func podScripts(for episode: SpotifyPodcastEpisode, audit: Bool = false) async throws -> Reading {
        guard let show = episode.show?.title, episode.releaseDate.count >= 10 else { return Reading(hasUnverifiedSources: audit) }
        let series = slug(show, limit: 200)
        let title = slug(episode.title, limit: 300)
        guard !series.isEmpty, !title.isEmpty,
              let url = URL(string: "https://podscripts.co/podcasts/\(series)/\(title)") else { return Reading(hasUnverifiedSources: audit) }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, http.url?.host == "podscripts.co", http.statusCode == 404 { return Reading() }
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https",
              http.url?.host == "podscripts.co", http.statusCode == 200, data.count <= 5_000_000,
              let html = String(data: data, encoding: .utf8) else { return Reading(hasUnverifiedSources: audit) }
        try Task.checkCancellation()
        var reading = parsePodScripts(html, episode: episode)
        if audit && reading.cues.isEmpty && reading.paragraphs.isEmpty { reading.hasUnverifiedSources = true }
        return reading
    }

    private static func sameOrAdjacentDay(_ lhs: String, _ rhs: String) -> Bool {
        let a = String(lhs.prefix(10)), b = String(rhs.prefix(10))
        if a == b { return true }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let da = formatter.date(from: a), let db = formatter.date(from: b) else { return false }
        return abs(da.timeIntervalSince(db)) <= 86_400
    }

    static func parsePodScripts(_ html: String, episode: SpotifyPodcastEpisode) -> Reading {
        func matches(_ value: Any?, _ expected: String) -> Bool {
            guard let value = value as? String, !expected.isEmpty else { return false }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(expected.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))
        guard let start = html.range(of: "window.__EPISODE__ = ")?.upperBound,
              let end = html[start...].range(of: "</script>")?.lowerBound,
              let root = JsonSafe.parseObject(Data(html[start..<end].trimmingCharacters(in: trim).utf8)),
              let metadata = JsonSafe.dict(root["episode"]),
              let show = episode.show?.title, matches(JsonSafe.dict(root["podcast"])?["title"], show),
              matches(metadata["title"], episode.title), let date = metadata["release_date"] as? String,
              episode.releaseDate.count >= 10, sameOrAdjacentDay(date, episode.releaseDate)
        else { return Reading() }

        var lines: [PodcastPreviewCue] = []
        for segment in JsonSafe.dictArray(root["segments"]) {
            guard let start = JsonSafe.double(segment["currTime"]), let end = JsonSafe.double(segment["endTime"]),
                  start >= 0, start >= (lines.last?.start ?? 0), end.isFinite, end > start,
                  let rawText = (segment["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawText.isEmpty else { continue }
            let text = PodcastTranscriptDisplay.decodeHtmlEntities(rawText)
            lines.append(.init(start: start, end: end, text: text))
        }
        let duration = Double(episode.durationMs) / 1000
        guard let last = lines.last, duration > 0, abs(last.end - duration) <= max(2, duration * 0.015) else {
            return Reading(paragraphs: lines.map(\.text))
        }
        return Reading(cues: lines)
    }

    static func load(for episode: SpotifyPodcastEpisode, audit: Bool = false) async throws -> Reading {
        guard let show = episode.show?.title, !episode.releaseDate.isEmpty,
              let url = url(show: show, title: episode.title) else { return Reading(hasUnverifiedSources: audit) }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https" else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { return Reading() }
        guard http.url?.host == host, http.statusCode == 200, data.count <= 5_000_000,
              let html = String(data: data, encoding: .utf8) else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        var paragraphs: [String] = []
        let cues = parse(html, show: show, title: episode.title, date: episode.releaseDate,
                         durationMs: episode.durationMs, markEstimatedTiming: audit) { paragraphs = $0 }
        return Reading(cues: cues, paragraphs: paragraphs,
                       hasUnverifiedSources: audit && cues.isEmpty && paragraphs.isEmpty)
    }

    static func parse(_ html: String, show: String, title: String, date: String,
                      durationMs: Int, markEstimatedTiming: Bool = false, unsynced: ([String]) -> Void = { _ in }) -> [PodcastPreviewCue] {
        // Slugs truncate long titles. Verify the complete episode identity before using any timing.
        let source = html as NSString
        let scripts = #"<script\b[^>]*\btype\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: scripts, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              date.count >= 10 else { return [] }
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: source.length))
        let verified = matches.contains { match in
            let data = Data(source.substring(with: match.range(at: 1)).utf8)
            guard let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  meta["@type"] as? String == "PodcastEpisode",
                  let series = meta["partOfSeries"] as? [String: Any],
                  let name = meta["name"] as? String, let publisher = series["name"] as? String,
                  let published = meta["datePublished"] as? String else { return false }
            let trim = CharacterSet.whitespacesAndNewlines
            return publisher.trimmingCharacters(in: trim).caseInsensitiveCompare(show.trimmingCharacters(in: trim)) == .orderedSame &&
                name.trimmingCharacters(in: trim).caseInsensitiveCompare(title.trimmingCharacters(in: trim)) == .orderedSame &&
                sameOrAdjacentDay(published, date)
        }
        guard verified else { return [] }

        let pattern = #"<p\b[^>]*\bdata-sec=["']([0-9]+(?:\.[0-9]+)?)["'][^>]*>\s*<a\b[^>]*>[^<]*</a>(.*?)</p>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { return [] }
        var rows: [(start: Double, text: String)] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            guard let seconds = Double(source.substring(with: match.range(at: 1))),
                  seconds.isFinite, seconds > (rows.last?.start ?? -1) else { continue }
            let text = source.substring(with: match.range(at: 2))
                .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&#x27;", with: "'")
                .replacingOccurrences(of: "&#X27;", with: "'")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { rows.append((seconds, text)) }
        }
        let duration = Double(durationMs) / 1000
        // Distribution cuts can have different endings even when the episode identity matches.
        guard let last = rows.last, duration > 0 else { return [] }
        guard last.start - duration <= min(180, duration * 0.05),
              duration - last.start <= max(120, duration * 0.08) else {
            // A different edit is still readable, but must not drive captions or seeking.
            if rows.count >= 5, last.start >= duration * 0.8, last.start <= duration * 1.25 {
                unsynced(rows.map(\.text))
            }
            return []
        }
        // Keep each source timestamp and estimate only the line breaks inside its paragraph.
        var cues: [PodcastPreviewCue] = []
        for (index, row) in rows.enumerated() {
            guard row.start < duration else { break }
            let words = row.text.split(whereSeparator: { $0.isWhitespace })
            guard !words.isEmpty else { continue }
            let end = index + 1 < rows.count ? min(duration, rows[index + 1].start)
                : min(duration, row.start + max(6, Double(words.count) * 0.55))
            let count = (words.count + 13) / 14
            var weights = [0.0]
            for word in words {
                let pause = word.last.map { ".!?…".contains($0) ? 15.0 : (",;:".contains($0) ? 6.0 : 0) } ?? 0
                weights.append(weights[weights.count - 1] + 10 + Double(min(10, word.count)) + pause)
            }
            var first = 0
            for part in 0..<count {
                let remaining = count - part
                var limit = first + (words.count - first) / remaining
                if remaining > 1 {
                    let lower = max(first + 4, limit - 3, words.count - (remaining - 1) * 14)
                    let upper = min(first + 14, limit + 2, words.count - 1)
                    if lower <= upper, let boundary = (lower...upper).last(where: { i in
                        words[i - 1].last.map { ".!?…,:;".contains($0) } ?? false
                    }) { limit = boundary }
                }
                let startTime = row.start + (end - row.start) * (weights[first] / weights[words.count])
                let endTime = limit == words.count ? end : row.start + (end - row.start) * (weights[limit] / weights[words.count])
                cues.append(PodcastPreviewCue(start: startTime, end: endTime,
                                              text: words[first..<limit].joined(separator: " "),
                                              startIsEstimated: markEstimatedTiming && first != 0 ? true : nil,
                                              endIsEstimated: markEstimatedTiming ? true : nil))
                first = limit
            }
        }
        return cues
    }
}
