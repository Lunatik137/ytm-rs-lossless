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
        guard url.host == "i.scdn.co", path.count == 3, path[1] == "image", path[2].count > 16 else { return [url] }
        let id = path[2]
        let prefix = String(id.prefix(12))
        let sizeCode = String(id.dropFirst(12).prefix(4))
        let suffix = String(id.dropFirst(16))
        guard suffix.allSatisfy({ $0.isHexDigit }) else { return [url] }

        if prefix == "ab67616d0000", ["4851", "1e02", "b273", "82c1"].contains(sizeCode) {
            let sizes = pixels >= 544 ? ["82c1", "b273"] : [pixels <= 64 ? "4851" : pixels <= 300 ? "1e02" : "b273"]
            return sizes.compactMap { URL(string: "https://i.scdn.co/image/ab67616d0000" + $0 + suffix) } + [url]
        }
        if prefix == "ab6761610000", ["f174", "5174", "e5eb"].contains(sizeCode), pixels > 320 {
            return [URL(string: "https://i.scdn.co/image/ab6761610000e5eb" + suffix), url].compactMap { $0 }
        }
        if prefix == "ab6765630000", ["5f69", "ba8a"].contains(sizeCode), pixels > 320 {
            return [URL(string: "https://i.scdn.co/image/ab6765630000ba8a" + suffix), url].compactMap { $0 }
        }
        return [url]
    }

    static func youtubeVariants(_ url: URL, pixels: Int) -> [URL] {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return [url] }
        let raw = url.absoluteString

        // Adaptive upscaling for YouTube Music artwork (lh3.googleusercontent.com / yt3.ggpht.com)
        if (host.contains("googleusercontent.com") || host.contains("ggpht.com")),
           let eq = raw.lastIndex(of: "=") {
            let tail = String(raw[raw.index(after: eq)...])
            if !tail.contains("/") {
                let targetPx: Int
                if pixels <= 200 { targetPx = 256 }
                else if pixels <= 360 { targetPx = 360 }
                else if pixels <= 660 { targetPx = 640 }
                else { targetPx = 1080 }
                let parts = tail.split(separator: "-").map(String.init)
                let squareCrop = (parts.contains("p") || parts.contains("c")) && (
                    parts.contains(where: { $0.hasPrefix("s") && Int($0.dropFirst()) != nil }) ||
                    {
                        let w = parts.compactMap { $0.hasPrefix("w") ? Int($0.dropFirst()) : nil }.first
                        let h = parts.compactMap { $0.hasPrefix("h") ? Int($0.dropFirst()) : nil }.first
                        return w != nil && w == h
                    }()
                )
                let cropFlag = squareCrop ? "-p" : ""
                if let scaled = URL(string: "\(raw[..<eq])=w\(targetPx)-h\(targetPx)\(cropFlag)-l90-rj"), scaled != url {
                    return [scaled, url]
                }
            }
            return [url]
        }

        // High-res YouTube video thumbnails ONLY for large hero surfaces (avoids 404 probes on small list rows)
        if pixels >= 544, (host == "i.ytimg.com" || host == "img.youtube.com") {
            let parts = url.pathComponents
            if parts.count >= 4, (parts[1] == "vi" || parts[1] == "vi_webp"), parts[2].count == 11 {
                let vid = parts[2]
                let maxRes = URL(string: "https://i.ytimg.com/vi/\(vid)/maxresdefault.jpg")
                let sdRes = URL(string: "https://i.ytimg.com/vi/\(vid)/sddefault.jpg")
                return [maxRes, sdRes, url].compactMap { $0 }
            }
        }
        return [url]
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
        let candidates = candidates.flatMap { url -> [URL] in
            let sp = ArtworkURL.spotifyVariants(url, pixels: maximumPixels)
            return sp.flatMap { ArtworkURL.youtubeVariants($0, pixels: maximumPixels) }
        }.filter { seen.insert($0).inserted }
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
