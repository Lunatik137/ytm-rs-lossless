import Foundation

/// In-memory VOD playlists for single-period, clear fMP4. AVPlayer fetches
/// media directly from the original CDN; only playlists use the local scheme.
struct PodcastHLS {
    struct Rendition {
        let id: Int
        let codec: String
        let bandwidth: Int
        let width: Int
        let height: Int
    }

    let audio: Rendition
    let video: [Rendition]
    let durationMs: Int
    private let segmentSeconds: Int
    private let initialization: String
    private let segment: String

    init?(_ manifest: [String: Any], height: Int, expectedMs: Int) {
        guard let periods = manifest["contents"] as? [[String: Any]], periods.count == 1,
              let period = periods.first, let encryption = period["encryption_infos"] as? [Any], encryption.isEmpty,
              period["start_time_millis"] as? Int == 0,
              let end = period["end_time_millis"] as? Int, (1000...86_400_000).contains(end),
              expectedMs <= 0 || abs(expectedMs - end) <= 5000,
              let length = period["segment_length"] as? Int, (1...30).contains(length),
              end / (length * 1000) <= 24000,
              let profiles = period["profiles"] as? [[String: Any]],
              let bases = manifest["base_urls"] as? [String],
              let base = bases.first(where: { $0.hasPrefix("https://video-") && $0.hasSuffix(".scdn.co/segments/") }),
              let initPath = manifest["initialization_template"] as? String,
              let segmentPath = manifest["segment_template"] as? String,
              segmentPath.contains("{{segment_timestamp}}") else { return nil }
        for path in [initPath, segmentPath] {
            guard path.utf8.count < 4096, path.hasPrefix("v1/"), path.contains("{{profile_id}}"),
                  !path.contains(".."), !(base + path).contains("\""),
                  (base + path).rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  let url = URL(string: base), url.user == nil, url.password == nil, url.port == nil,
                  url.host?.hasSuffix(".scdn.co") == true, url.path == "/segments" || url.path == "/segments/"
            else { return nil }
        }
        var sound: Rendition?
        var tracks: [Rendition] = []
        for profile in profiles {
            guard profile["file_type"] as? String == "mp4",
                  let id = profile["id"] as? Int, id >= 0,
                  let rate = profile["max_bitrate"] as? Int, (1...500_000_000).contains(rate) else { continue }
            if profile["audio_codec"] as? String == "mp4a.40.2" {
                sound = Rendition(id: id, codec: "mp4a.40.2", bandwidth: rate, width: 0, height: 0)
            } else if let codec = profile["video_codec"] as? String,
                      codec.range(of: #"^avc1\.[0-9a-fA-F]{6}$"#, options: .regularExpression) != nil,
                      let w = profile["video_width"] as? Int, let h = profile["video_height"] as? Int,
                      (96...16384).contains(w), (96...8640).contains(h), height == 0 || height == h {
                tracks.append(Rendition(id: id, codec: codec, bandwidth: rate, width: w, height: h))
            }
        }
        guard let sound, !tracks.isEmpty else { return nil }
        audio = sound
        video = tracks.sorted { $0.bandwidth < $1.bandwidth }
        durationMs = end
        segmentSeconds = length
        initialization = base + initPath.replacingOccurrences(of: "{{file_type}}", with: "mp4")
        segment = base + segmentPath.replacingOccurrences(of: "{{file_type}}", with: "mp4")
    }

    func playlist(_ name: String) -> String? {
        var list = "#EXTM3U\n#EXT-X-VERSION:7\n"
        if name == "master.m3u8" {
            list += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"main\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"\n"
            for v in video {
                list += "#EXT-X-STREAM-INF:BANDWIDTH=\(v.bandwidth + audio.bandwidth),RESOLUTION=\(v.width)x\(v.height),CODECS=\"\(v.codec),\(audio.codec)\",AUDIO=\"main\"\nvideo-\(v.id).m3u8\n"
            }
            return list
        }
        guard let track = name == "audio.m3u8" ? audio : video.first(where: { name == "video-\($0.id).m3u8" })
        else { return nil }
        let initURL = initialization.replacingOccurrences(of: "{{profile_id}}", with: String(track.id))
        let template = segment.replacingOccurrences(of: "{{profile_id}}", with: String(track.id))
        list += "#EXT-X-TARGETDURATION:\(segmentSeconds)\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"\(initURL)\"\n"
        let interval = segmentSeconds * 1000
        for ms in stride(from: 0, to: durationMs, by: interval) {
            let url = template.replacingOccurrences(of: "{{segment_timestamp}}", with: String(ms / 1000))
            list += "#EXTINF:\(Double(min(interval, durationMs - ms)) / 1000),\n\(url)\n"
        }
        return list + "#EXT-X-ENDLIST\n"
    }
}
