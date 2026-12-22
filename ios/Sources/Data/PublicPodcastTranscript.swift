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

    private static func slug(_ name: String) -> String {
        let words = name.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "đ", with: "d")
            .split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
        var result = ""
        for word in words {
            let next = result.isEmpty ? String(word) : result + "-" + word
            if next.count > 80 { break }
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
    }

    static func load(for episode: SpotifyPodcastEpisode) async throws -> Reading {
        guard let show = episode.show?.title, !episode.releaseDate.isEmpty,
              let url = url(show: show, title: episode.title) else { return Reading() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https" else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { return Reading() }
        guard http.url?.host == host, http.statusCode == 200, data.count <= 5_000_000,
              let html = String(data: data, encoding: .utf8) else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        var paragraphs: [String] = []
        let cues = parse(html, show: show, title: episode.title, date: episode.releaseDate,
                         durationMs: episode.durationMs) { paragraphs = $0 }
        return Reading(cues: cues, paragraphs: paragraphs)
    }

    static func parse(_ html: String, show: String, title: String, date: String,
                      durationMs: Int, unsynced: ([String]) -> Void = { _ in }) -> [PodcastPreviewCue] {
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
                published.prefix(10) == date.prefix(10)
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
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&nbsp;", with: " ")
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
                                              text: words[first..<limit].joined(separator: " ")))
                first = limit
            }
        }
        return cues
    }
}
