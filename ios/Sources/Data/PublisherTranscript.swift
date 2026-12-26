import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class PublisherTranscript: NSObject, XMLParserDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private var title = ""
    private var date = ""
    private var field = ""
    private var inItem = false
    private var links: [URL] = []
    private var plainText: URL?
    private var enclosure: URL?
    private var length = ""
    private(set) var matchedAudio: URL?
    private(set) var matchedText: URL?
    private var matches: [URL] = []
    private var matchedItem = false
    private var skippedTranscript = false
    private let episode: SpotifyPodcastEpisode?
    private var itemLink = ""
    private var feedShow: SpotifyPodcastShow?
    private var feedItems: [SpotifyPodcastEpisode] = []
    private var seen = Set<String>()

    init(show: SpotifyPodcastShow) {
        episode = nil
        feedShow = show
    }

    init(_ episode: SpotifyPodcastEpisode) { self.episode = episode }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func publicURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(),
              host.contains("."), !host.hasSuffix(".local"), !host.contains(":"),
              let last = host.split(separator: ".").last else { return false }
        return last.allSatisfy(\.isLetter)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.publicURL) == true ? request : nil)
    }

    static func spotifyFileURL(for episode: SpotifyPodcastEpisode) -> URL? {
        guard let show = episode.show,
              let showID = SpotifyPodcastPayload.id(show.id, type: "show"),
              let episodeID = SpotifyPodcastPayload.id(episode.id, type: "episode") else { return nil }
        return URL(string: "https://transcript-files.spotifycdn.com/\(showID)/\(episodeID)/transcript.srt")
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func episodes() async throws -> [SpotifyPodcastEpisode] {
        guard let show = feedShow, !show.title.isEmpty, !show.publisher.isEmpty else { return [] }
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        guard let data = try await feedData(show, session: session, strict: true) else { return [] }
        return parseEpisodes(data)
    }

    func parseEpisodes(_ data: Data) -> [SpotifyPodcastEpisode] {
        feedItems.removeAll()
        seen.removeAll()
        _ = transcriptURLs(data)
        return feedItems
    }

    func load(audit: Bool = false) async throws -> PublicPodcastTranscript.Reading {
        guard let episode else { return .init() }
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        func fetch(_ url: URL) async throws -> Data {
            try Task.checkCancellation()
            guard Self.publicURL(url) else { throw URLError(.badURL) }
            let (data, response): (Data, URLResponse)
            if url.host == "transcript-files.spotifycdn.com" {
                (data, response) = try await SpotifyRequestCooldown.shared.data(for: URLRequest(url: url), using: session)
            } else {
                (data, response) = try await session.data(from: url)
            }
            if (response as? HTTPURLResponse)?.statusCode == 404 { throw URLError(.fileDoesNotExist) }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw NSError(domain: "PublisherTranscript", code: http.statusCode)
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 12_000_000
            else { throw URLError(.badServerResponse) }
            return data
        }
        let duration = Double(episode.durationMs) / 1000
        var unverified = false
        if let file = Self.spotifyFileURL(for: episode) {
            do {
                let data = try await fetch(file)
                let cues = SpotifyEngine.parsePodcastTranscript(data: data, durationMs: episode.durationMs,
                                                               markEstimatedTiming: audit)
                if !cues.isEmpty { return .init(cues: cues) }
                unverified = audit
            } catch let error as URLError where error.code == .fileDoesNotExist {
                // An explicit 404 is a checked negative, not a transport failure.
            } catch {
                try Task.checkCancellation()
                unverified = audit
            }
        } else {
            unverified = audit
        }
        guard let show = episode.show, !show.title.isEmpty, episode.releaseDate.count >= 10 else {
            return .init(hasUnverifiedSources: audit)
        }
        let feeds = try await feedURLs(show, session: session, strict: false)
        guard !feeds.isEmpty else {
            return .init(hasUnverifiedSources: unverified)
        }
        var best: [PodcastPreviewCue] = []
        var bestParagraphs: [String] = []
        var fallbackAudio: URL?
        for feedURL in feeds {
            guard let feedData = try? await downloadFeed(feedURL, session: session) else {
                try Task.checkCancellation()
                unverified = unverified || audit
                continue
            }
            let transcriptLinks = transcriptURLs(feedData)
            if fallbackAudio == nil, let audio = matchedAudio { fallbackAudio = audio }
            unverified = unverified || (audit && (!matchedItem || skippedTranscript || transcriptLinks.count > 3))
            for link in transcriptLinks.prefix(3) {
                guard let data = try? await fetch(link) else {
                    try Task.checkCancellation()
                    unverified = unverified || audit
                    continue
                }
                let cues = SpotifyEngine.parsePodcastTranscript(data: data, durationMs: episode.durationMs,
                                                               markEstimatedTiming: audit)
                unverified = unverified || (audit && cues.isEmpty)
                best = TranscriptQuality.choose(best, over: cues, duration: duration)
                if TranscriptQuality.coverage(best, duration: duration) >= 0.8 { break }
            }
            if best.isEmpty, bestParagraphs.isEmpty, let matchedText, let data = try? await fetch(matchedText),
               data.count <= 2_000_000, let text = String(data: data, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                bestParagraphs = text.split(whereSeparator: \.isNewline).map(String.init)
            }
            unverified = unverified || (audit && best.isEmpty && matchedText != nil && bestParagraphs.isEmpty)
            if !best.isEmpty && (duration <= 0 || TranscriptQuality.coverage(best, duration: duration) >= 0.8) {
                break
            }
        }
        return .init(cues: best, paragraphs: best.isEmpty ? bestParagraphs : [], audioURL: fallbackAudio,
                     hasUnverifiedSources: unverified)
    }

    private func feedData(_ show: SpotifyPodcastShow, session: URLSession, strict: Bool) async throws -> Data? {
        guard let url = try await feedURLs(show, session: session, strict: strict).first else { return nil }
        return try await downloadFeed(url, session: session)
    }

    private func feedURLs(_ show: SpotifyPodcastShow, session: URLSession, strict: Bool) async throws -> [URL] {
        var query = URLComponents(string: "https://itunes.apple.com/search")
        query?.queryItems = [URLQueryItem(name: "term", value: show.title),
                             URLQueryItem(name: "entity", value: "podcast"),
                             URLQueryItem(name: "limit", value: "8")]
        guard let url = query?.url else { return [] }
        let (directory, reply) = try await session.data(from: url)
        guard let http = reply as? HTTPURLResponse, http.statusCode == 200,
              directory.count < 2_000_000 else { throw URLError(.badServerResponse) }
        guard let entries = JsonSafe.parseObject(directory)?["results"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        let results = entries.filter {
            Self.normalized($0["collectionName"] as? String ?? "") == Self.normalized(show.title)
        }
        let exactPublisher = results.filter {
            !show.publisher.isEmpty && Self.normalized($0["artistName"] as? String ?? "") == Self.normalized(show.publisher)
        }
        let ordered: [[String: Any]]
        if strict {
            ordered = exactPublisher
        } else {
            ordered = exactPublisher + results.filter { item in
                let feed = item["feedUrl"] as? String ?? ""
                return !exactPublisher.contains { ($0["feedUrl"] as? String) == feed }
            }
        }
        var seen = Set<URL>()
        let urls = ordered.compactMap { item -> URL? in
            guard let feed = item["feedUrl"] as? String, let feedURL = URL(string: feed),
                  Self.publicURL(feedURL), seen.insert(feedURL).inserted else { return nil }
            return feedURL
        }
        if urls.isEmpty, !results.isEmpty, strict { throw URLError(.cannotParseResponse) }
        return Array(urls.prefix(3))
    }

    private func downloadFeed(_ feedURL: URL, session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        guard Self.publicURL(feedURL) else { throw URLError(.badURL) }
        // Long-running shows can exceed the size limit. Parse complete items in the bounded prefix.
        let (fileURL, response) = try await session.download(from: feedURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let file = try FileHandle(forReadingFrom: fileURL)
        defer { try? file.close() }
        let feedData = try file.read(upToCount: 12_000_000) ?? Data()
        try Task.checkCancellation()
        return feedData
    }

    func transcriptURLs(_ data: Data) -> [URL] {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        matches = []
        matchedItem = false
        matchedAudio = nil
        matchedText = nil
        inItem = false
        _ = parser.parse()
        return matches
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        field = elementName
        if field == "item" {
            inItem = true
            itemLink = ""
            title = ""
            date = ""
            links = []
            skippedTranscript = false
            enclosure = nil
            plainText = nil
            length = ""
        }
        guard inItem else { return }
        guard let raw = attributeDict["url"], let url = URL(string: raw), Self.publicURL(url) else {
            if field.hasSuffix(":transcript") { skippedTranscript = true }
            return
        }
        let mime = attributeDict["type"]?.lowercased().components(separatedBy: ";").first ?? ""
        if field == "enclosure", mime.hasPrefix("audio/") {
            enclosure = url
            return
        }
        guard field.hasSuffix(":transcript") else { return }
        if mime == "text/plain" { plainText = url; return }
        if ["text/vtt", "application/x-subrip", "application/json"].contains(mime) ||
            ["vtt", "srt", "json"].contains(url.pathExtension.lowercased()) {
            links.append(url)
        } else {
            skippedTranscript = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        if field == "link" { itemLink += string }
        if field == "title" { title += string }
        if field == "pubDate" { date += string }
        if field == "itunes:duration" { length += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let value = String(data: CDATABlock, encoding: .utf8) { self.parser(parser, foundCharacters: value) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        field = ""
        guard elementName == "item" else { return }
        inItem = false
        if let show = feedShow {
            // Only Spotify episode permalinks can be opened by the embedded player.
            let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let url = URL(string: itemLink.trimmingCharacters(in: .whitespacesAndNewlines)),
                  url.scheme == "https", url.host == "open.spotify.com",
                  url.pathComponents.count == 3, url.pathComponents[1] == "episode",
                  let id = SpotifyPodcastPayload.id(url.lastPathComponent, type: "episode"),
                  seen.insert(id).inserted else { return }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
            let published = formatter.date(from: date.trimmingCharacters(in: .whitespacesAndNewlines))
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            let parts = length.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
            let seconds = parts.reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            let duration = (0...864000).contains(seconds) ? Int(seconds * 1000) : 0
            feedItems.append(.init(id: id, title: text, description: "", artwork: show.artwork,
                                   durationMs: duration, releaseDate: published.map { formatter.string(from: $0) } ?? "",
                                   explicit: false, show: show))
            if feedItems.count >= 20 { parser.abortParsing() }
            return
        }
        guard let episode else { return }
        let name = Self.normalized(title)
        guard !name.isEmpty, name == Self.normalized(episode.title) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        guard let published = formatter.date(from: date.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let publishedDay = formatter.string(from: published)
        let expectedDay = String(episode.releaseDate.prefix(10))
        if publishedDay != expectedDay {
            guard let expectedDate = formatter.date(from: expectedDay),
                  abs(published.timeIntervalSince(expectedDate)) <= 86_400 * 1.5 else { return }
        }
        let parts = length.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
        let values = parts.compactMap { Double($0) }
        if values.count == parts.count, (1...3).contains(values.count),
           values.allSatisfy({ $0.isFinite && $0 >= 0 }), values.dropFirst().allSatisfy({ $0 < 60 }),
           episode.durationMs > 0, abs(values.reduce(0) { $0 * 60 + $1 } - Double(episode.durationMs) / 1000) <= 2 {
            matchedAudio = enclosure
        }
        matchedItem = true
        matchedText = plainText
        matches = links
        parser.abortParsing()
    }
}
