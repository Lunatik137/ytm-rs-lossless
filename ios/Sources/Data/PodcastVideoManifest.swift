import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PodcastVideoManifest: Equatable {
    let heights: [Int]
    let subtitles: [String: URL]

    static func qualityLabel(_ height: Int) -> String {
        switch height {
        case 0: return "Tự động"
        case 1440: return "1440p · 2K"
        case 2160: return "2160p · 4K"
        default: return "\(height)p"
        }
    }

    init(heights: [Int] = [], subtitles: [String: String] = [:]) {
        self.heights = Set(heights.filter { (96...8640).contains($0) }).sorted(by: >)
        var valid: [String: URL] = [:]
        for (code, raw) in subtitles {
            guard code.range(of: #"^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{1,8})*$"#, options: .regularExpression) != nil,
                  let url = URL(string: raw), url.scheme == "https", url.host == "subtitles.spotifycdn.com",
                  url.port == nil, url.user == nil, url.password == nil,
                  url.path.hasPrefix("/subtitles/"), ["webvtt", "vtt"].contains(url.pathExtension.lowercased())
            else { continue }
            valid[code] = url
        }
        self.subtitles = valid
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    func preferredSubtitle(languages: [String] = Locale.preferredLanguages) -> String? {
        let available = subtitles.keys.sorted()
        for language in languages {
            let target = language.lowercased().replacingOccurrences(of: "_", with: "-")
            if let match = available.first(where: { $0.lowercased() == target })
                ?? available.first(where: { $0.lowercased().split(separator: "-").first == target.split(separator: "-").first }) {
                return match
            }
        }
        return available.first
    }

    func cues(for code: String) async throws -> [PodcastPreviewCue] {
        guard let url = subtitles[code] else { throw URLError(.badURL) }
        let (data, response) = try await Self.session.data(from: url)
        try Task.checkCancellation()
        guard response.url?.host == url.host, response.url?.scheme == "https",
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8_000_000 else {
            throw URLError(.badServerResponse)
        }
        let lines = SpotifyEngine.parsePodcastTranscript(data: data)
        guard !lines.isEmpty else { throw URLError(.cannotParseResponse) }
        return lines
    }

    // The embed requests its own manifest. Restrict the selected resolution only
    // when every period offers it and the stream is unencrypted.
    static func script(episodeID: String, height: Int) -> String {
        """
        (() => {
          if (location.hostname !== 'open.spotify.com' || !location.pathname.startsWith('/embed/episode/\(episodeID)')) return;
          const read = Response.prototype.json;
          Response.prototype.json = async function(...args) {
            const manifest = await read.apply(this,args);
            try {
              const url = new URL(this.url);
              if (!url.hostname.endsWith('.spotify.com') || !url.pathname.startsWith('/manifests/') ||
                  !url.pathname.includes('/unauth/json/sources/') || !manifest?.contents?.length) return manifest;
              const periods = manifest.contents;
              const supported = p => {
                if (!p.video_height || !p.video_codec) return false;
                const type = p.mime_type + '; codecs="' + p.video_codec + '"';
                const mse = window.MediaSource || window.ManagedMediaSource;
                return !!(mse?.isTypeSupported?.(type) || document.createElement('video').canPlayType(type));
              };
              const heights = periods.every(c => !c.encryption_infos?.length && Array.isArray(c.profiles))
                ? [...new Set(periods[0].profiles.filter(supported).map(p => p.video_height))]
                  .filter(h => periods.every(c => c.profiles.some(p => p.video_height === h && supported(p))))
                : [];
              const subtitles = {};
              const base = manifest.subtitle_base_urls?.[0];
              if (base && manifest.subtitle_template?.includes('{{language_code}}')) {
                for (const code of manifest.subtitle_language_codes || []) {
                  subtitles[code] = new URL(manifest.subtitle_template.replace('{{language_code}}',encodeURIComponent(code)),base).href;
                }
              }
              const stream = heights.length && periods.length === 1 ? {
                contents: periods, base_urls: manifest.base_urls,
                initialization_template: manifest.initialization_template,
                segment_template: manifest.segment_template
              } : null;
              window.webkit.messageHandlers.podcastPlayback.postMessage({stream, optionsID:'\(episodeID)', heights, subtitles});
              const height = \(height);
              if (height && heights.includes(height)) {
                for (const c of periods) {
                  c.profiles = c.profiles.filter(p => !p.video_height || p.video_height === height);
                }
              }
            } catch (_) {}
            return manifest;
          };
        })();
        """
    }
}
