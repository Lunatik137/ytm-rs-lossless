import Foundation
import ImageIO
import UIKit

enum ArtworkURL {
    static func remote(_ reference: String?) -> URL? {
        guard var value = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.hasPrefix("spotify:image:") {
            value = "https://i.scdn.co/image/" + String(value.dropFirst("spotify:image:".count))
        } else if value.hasPrefix("//") {
            value = "https:" + value
        }
        guard var parts = URLComponents(string: value), let host = parts.host, !host.isEmpty else { return nil }
        let secureHosts = ["i.ytimg.com", "i.scdn.co", "lh3.googleusercontent.com", "yt3.ggpht.com", "img.youtube.com"]
        if parts.scheme == "http" && secureHosts.contains(host.lowercased()) {
            parts.scheme = "https"
        }
        guard parts.scheme == "https" else { return nil }
        return parts.url
    }

    static func spotifyVariants(_ url: URL, pixels: Int) -> [URL] {
        guard url.scheme == "https" else { return [url] }
        let path = url.pathComponents
        if url.host == "mosaic.scdn.co", path.count > 2, ["60", "300", "640"].contains(path[1]) {
            let size = pixels <= 64 ? "60" : pixels <= 300 ? "300" : "640"
            let scaled = url.absoluteString.replacingOccurrences(of: "mosaic.scdn.co/" + path[1] + "/", with: "mosaic.scdn.co/" + size + "/")
            return [URL(string: scaled), url].compactMap { $0 }
        }
        guard url.host == "i.scdn.co", path.count == 3, path[1] == "image",
              path[2].hasPrefix("ab67616d0000"), path[2].count > 16,
              ["4851", "1e02", "b273", "82c1"].contains(String(path[2].dropFirst(12).prefix(4))),
              path[2].dropFirst(16).allSatisfy({ $0.isHexDigit }) else { return [url] }
        let suffix = String(path[2].dropFirst(16))
        let sizes = pixels >= 544 ? ["82c1", "b273"] : [pixels <= 64 ? "4851" : pixels <= 300 ? "1e02" : "b273"]
        return sizes.compactMap { URL(string: "https://i.scdn.co/image/ab67616d0000" + $0 + suffix) } + [url]
    }

    static func candidates(primary: String?, fallback: String?) -> [URL] {
        let smaller = fallback?.replacingOccurrences(of: "/hqdefault.jpg", with: "/mqdefault.jpg")
        var seen = Set<URL>()
        return [primary, fallback, smaller].compactMap(remote).filter { seen.insert($0).inserted }
    }
}

actor ArtworkLoader {
    static let shared = ArtworkLoader()

    private let session: URLSession
    private let cache: URLCache
    private let decoded = NSCache<NSString, UIImage>()
    private var downloads: [URL: Task<Data, Error>] = [:]

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        let cache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 80 * 1024 * 1024,
                             diskPath: "SpotubeArtwork")
        configuration.urlCache = cache
        self.cache = cache
        session = URLSession(configuration: configuration)
        decoded.totalCostLimit = 20 * 1024 * 1024
    }

    func image(from candidates: [URL], maximumPixels: Int) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        var seen = Set<URL>()
        let candidates = candidates.flatMap { ArtworkURL.spotifyVariants($0, pixels: maximumPixels) }
            .filter { seen.insert($0).inserted }
        for url in candidates {
            if let cached = decoded.object(forKey: "\(maximumPixels)|\(url.absoluteString)" as NSString) { return cached }
        }
        var pending = candidates
        for attempt in 0..<3 {
            var retry: [URL] = []
            for url in pending {
                guard !Task.isCancelled else { return nil }
                let key = "\(maximumPixels)|\(url.absoluteString)" as NSString
                if let cached = decoded.object(forKey: key) { return cached }
                do {
                    let data = try await download(url)
                    guard !Task.isCancelled else { return nil }
                    if let cached = decoded.object(forKey: key) { return cached }
                    guard let image = Self.thumbnail(from: data, maximumPixels: maximumPixels) else {
                        cache.removeCachedResponse(for: URLRequest(url: url))
                        continue
                    }
                    let artwork = UIImage(cgImage: image)
                    decoded.setObject(artwork, forKey: key, cost: image.bytesPerRow * image.height)
                    return artwork
                } catch {
                    if Self.canRetry(error) { retry.append(url) }
                }
            }
            guard attempt < 2, !retry.isEmpty else { return nil }
            pending = retry
            do { try await Task.sleep(nanoseconds: attempt == 0 ? 400_000_000 : 1_200_000_000) }
            catch { return nil }
        }
        return nil
    }

    func evictMemoryCache() {
        decoded.removeAllObjects()
    }

    func clearCache() {
        decoded.removeAllObjects()
        cache.removeAllCachedResponses()
    }

    private func download(_ url: URL) async throws -> Data {
        if let task = downloads[url] { return try await task.value }
        let task = Task { [session, cache] in
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200..<300).contains(http.statusCode) else {
                let failure = HTTPFailure(status: http.statusCode)
                if Self.canRetry(failure) {
                    cache.removeCachedResponse(for: URLRequest(url: url))
                }
                throw failure
            }
            return data
        }
        downloads[url] = task
        defer { downloads[url] = nil }
        return try await task.value
    }

    private static func thumbnail(from data: Data, maximumPixels: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixels
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    }

    private struct HTTPFailure: Error {
        let status: Int
    }

    private static func canRetry(_ error: Error) -> Bool {
        if let http = error as? HTTPFailure {
            return http.status == 408 || http.status == 429 || (500..<600).contains(http.status)
        }
        guard let network = error as? URLError else { return false }
        switch network.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet, .resourceUnavailable:
            return true
        default:
            return false
        }
    }
}
