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
    private var matches: [URL] = []
    private let episode: SpotifyPodcastEpisode

    init(_ episode: SpotifyPodcastEpisode) { self.episode = episode }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func publicURL(_ url: URL) -> Bool {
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

    func load() async throws -> [PodcastPreviewCue] {
        guard let show = episode.show, !show.title.isEmpty, episode.releaseDate.count >= 10 else { return [] }
        var query = URLComponents(string: "https://itunes.apple.com/search")
        query?.queryItems = [URLQueryItem(name: "term", value: show.title),
                             URLQueryItem(name: "entity", value: "podcast"),
                             URLQueryItem(name: "limit", value: "8")]
        guard let url = query?.url else { return [] }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        func fetch(_ url: URL) async throws -> Data {
            try Task.checkCancellation()
            guard Self.publicURL(url) else { throw URLError(.badURL) }
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 12_000_000
            else { throw URLError(.badServerResponse) }
            return data
        }
        let directory = try await fetch(url)
        let results = JsonSafe.dictArray(JsonSafe.parseObject(directory)?["results"]).filter {
            Self.normalized($0["collectionName"] as? String ?? "") == Self.normalized(show.title)
        }
        let chosen = results.first {
            !show.publisher.isEmpty && Self.normalized($0["artistName"] as? String ?? "") == Self.normalized(show.publisher)
        } ?? (results.count == 1 ? results.first : nil)
        guard let feed = chosen?["feedUrl"] as? String, let feedURL = URL(string: feed) else { return [] }
        let feedData = try await fetch(feedURL)
        var best: [PodcastPreviewCue] = []
        let duration = Double(episode.durationMs) / 1000
        for link in transcriptURLs(feedData).prefix(3) {
            guard let data = try? await fetch(link) else { continue }
            let cues = SpotifyEngine.parsePodcastTranscript(data: data, durationMs: episode.durationMs)
            best = TranscriptQuality.choose(best, over: cues, duration: duration)
            if TranscriptQuality.coverage(best, duration: duration) >= 0.8 { break }
        }
        return best
    }

    func transcriptURLs(_ data: Data) -> [URL] {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        matches = []
        _ = parser.parse()
        return matches
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        field = elementName
        if field == "item" {
            inItem = true
            title = ""
            date = ""
            links = []
        }
        guard inItem, field.hasSuffix(":transcript"), let raw = attributeDict["url"],
              let url = URL(string: raw), Self.publicURL(url) else { return }
        let mime = attributeDict["type"]?.lowercased().components(separatedBy: ";").first ?? ""
        if ["text/vtt", "application/x-subrip", "application/json"].contains(mime) ||
            ["vtt", "srt", "json"].contains(url.pathExtension.lowercased()) {
            links.append(url)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        if field == "title" { title += string }
        if field == "pubDate" { date += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let value = String(data: CDATABlock, encoding: .utf8) { self.parser(parser, foundCharacters: value) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        field = ""
        guard elementName == "item" else { return }
        inItem = false
        guard !links.isEmpty, !title.isEmpty, Self.normalized(title) == Self.normalized(episode.title) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        guard let published = formatter.date(from: date.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard formatter.string(from: published) == String(episode.releaseDate.prefix(10)) else { return }
        matches = links
        parser.abortParsing()
    }
}
