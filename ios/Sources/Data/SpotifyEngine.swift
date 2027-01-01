import Foundation
import CryptoKit

final class SpotifyEngine {
    private static let openURL = "https://open.spotify.com/"
    private static let secretsURL =
        "https://code.thetadev.de/ThetaDev/spotify-secrets/raw/branch/main/secrets/secretDict.json"
    private static let cdnBase = "https://open.spotifycdn.com/cdn/build/web-player/"
    private static let sessionTTL: TimeInterval = 30 * 60
    private static let ua =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"

    private static let fallbackVer = 61
    private static let fallbackBytes: [UInt8] = [
        44, 55, 47, 42, 70, 40, 34, 114, 76, 74, 50, 111, 120,
        97, 75, 76, 94, 102, 43, 69, 49, 120, 118, 80, 64, 78
    ]

    private static let requiredOps: Set<String> = [
        "home",
        "searchDesktop",
        "searchPodcasts",
        "searchArtists",
        "searchSuggestions",
        "fetchPlaylist",
        "getAlbum",
        "queryArtistOverview",
        "queryShowMetadataV2",
        "queryPodcastEpisodes",
        "getEpisodeOrChapter",
        "fetchLibraryTracks",
        "libraryV3",
        "profileAttributes",
        "addToLibrary",
        "removeFromLibrary",
        "addToPlaylist",
        "browseAll",
        "browsePage"
    ]

    private static let fallbackHashes: [String: String] = [
        "searchDesktop": "dd4baf2c2759133c5422531bda654eadd8363589991778e0496abb8b9d9a40bc",
        "searchPodcasts": "0195d9f61b43606d490bca64c3456e3593528cea6cc05c7e822c7c42beed0f4e",
        "searchArtists": "7bf95d754fdbe32c8b161fbbe54d1ae50974900df4dce4c8f1afcbcad153224d",
        "searchSuggestions": "384b40abf8539c17d0627bc004f87b92b98bead65ff7173f68895633c66b1c06",
        "home": "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b",
        "getAlbum": "0b6ce3511e1b02e4a40fa95440f992acbe85080eb308af9194322d708fc1914f",
        "queryShowMetadataV2": "7bf63b90dd8f0390e0973bf9ad40ee340732153ee45d942d251183aaa35d4714",
        "queryPodcastEpisodes": "3539d746cf882f3909660de40b4ef472b3f5893a0761d617c282541de5d412c5",
        "queryArtistOverview": "eafb1620d783ece118e72fbfede2b0064483e029d3c1aafafa1c2de0e25a89e7",
        "addToLibrary": "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
        "removeFromLibrary": "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
        "browseAll": "dbd8b55e09a58afc52eab438bc228ba28fd72ac2f2148c6c26354980e4579001",
        "browsePage": "b59fec47e2f28e739e0932e3213132c4feea2d7b0c931872d7d636e83f9d4796"
    ]

    private struct Session {
        let spDcUsed: String?
        let accessToken: String
        let clientToken: String
        let clientVersion: String
        let deviceId: String
        let hashes: [String: String]
        let createdAt: Date
    }

    private let http: URLSession
    private let defaults: UserDefaults
    private let lock = NSLock()
    private let authActor = SpotifySessionCoordinator()
    private let requestCooldown = SpotifyRequestCooldown.shared
    private let reads = SpotifySearchCache<(Data, URLResponse)>()
    private let searchCache = SpotifySearchCache<SearchResponse>()
    private let suggestionCache = SpotifySearchCache<SuggestResponse>()
    private let collections = SpotifySearchCache<CollectionDetail>()
    private let publicShows = SpotifySearchCache<SpotifyPublicPodcasts.ShowPage>()
    private let previews = SpotifySearchCache<SpotifyPodcastEpisode>()
    private let transcripts = SpotifySearchCache<[PodcastPreviewCue]>()
    private let shows = SpotifySearchCache<SpotifyPodcastShow>()
    private let episodes = SpotifySearchCache<SpotifyPodcastPage<SpotifyPodcastEpisode>>()
    private let homes = SpotifySearchCache<SpotifyHomeResponse>()
    private let showSearches = SpotifySearchCache<SpotifyPodcastPage<SpotifyPodcastShow>>()
    private let episodeSearches = SpotifySearchCache<[SpotifyPodcastEpisode]>()

    private func catalogKey(_ resource: String, cookie: String?) -> String {
        let scope = cookie.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() } ?? "guest"
        let identity = "\(scope):\(Locale.current.identifier):\(resource)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func cachedSuggestions(_ query: String) async -> SuggestResponse? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        let session = credentials()
        let key = catalogKey("suggest:" + q, cookie: session.cookie)
        let hit = await SpotifyCatalogCache.shared.read(SuggestResponse.self, group: .search, key: key, age: 300)
        return session.generation == credentials().generation ? hit : nil
    }

    func cachedHome() async -> SpotifyHomeResponse? {
        let session = credentials()
        let key = catalogKey("home", cookie: session.cookie)
        let hit = await SpotifyCatalogCache.shared.read(SpotifyHomeResponse.self, group: .home, key: key, age: 86400)
        return session.generation == credentials().generation ? hit : nil
    }

    private func catalog<T: Codable & Sendable>(
        _ group: SpotifyCatalogCache.Group, _ resource: String, age: TimeInterval,
        requests: SpotifySearchCache<T>, refresh: Bool = false,
        usable: @escaping @Sendable (T) -> Bool,
        load: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let session = credentials()
        let cache = SpotifyCatalogCache.shared
        let revision = await cache.revision(group)
        let key = catalogKey(resource, cookie: session.cookie)
        let value = try await requests.result(query: "\(key):\(revision)", generation: session.generation) { [self] in
            if !refresh, let hit = await cache.read(T.self, group: group, key: key, age: age) { return hit }
            try Task.checkCancellation()
            guard credentials().generation == session.generation else { throw CancellationError() }
            do {
                let result = try await load()
                try Task.checkCancellation()
                guard credentials().generation == session.generation else { throw CancellationError() }
                if usable(result) {
                    await cache.write(result, group: group, key: key, revision: revision)
                } else if group != .collections, let previous = await cache.read(T.self, group: group, key: key, age: age) {
                    return previous
                }
                return result
            } catch {
                try Task.checkCancellation()
                let network = (error as? URLError)?.code
                if SpotifyRequestCooldown.deadline(for: error) != nil || network == .notConnectedToInternet ||
                    network == .timedOut || network == .networkConnectionLost,
                   let hit = await cache.read(T.self, group: group, key: key, age: group == .home ? 86400 : age + 3600) { return hit }
                throw error
            }
        }
        guard await cache.revision(group) == revision, credentials().generation == session.generation else { throw CancellationError() }
        return value
    }

    private var _spDc: String?
    private var sessionGeneration = 0
    var spDc: String? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _spDc
        }
        set {
            lock.lock()
            if _spDc != newValue {
                _spDc = newValue
                sessionGeneration += 1
            }
            let revision = sessionGeneration
            lock.unlock()
            Task { [authActor] in await authActor.invalidate(before: revision) }
        }
    }

    var isSignedIn: Bool {
        !(spDc?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    init(session: URLSession, defaults: UserDefaults = .standard) {
        self.http = session
        self.defaults = defaults
    }

    private func credentials() -> (cookie: String?, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (_spDc, sessionGeneration)
    }

    // MARK: - Strict Chunk Scanner (identical to desktop/Android)

    static func parseStrictChunkUrls(_ js: String) -> [String] {
        var nameMaps: [[(String, String)]] = []
        var hashMaps: [[String: String]] = []

        let utf8 = Array(js.utf8)
        let n = utf8.count
        var idx = 0
        while idx < n {
            guard utf8[idx] == 0x7B else { idx += 1; continue } // '{'
            var end = idx + 1
            while end < n && utf8[end] != 0x7D && (end - idx - 1) <= 25000 { // '}'
                end += 1
            }
            let len = end - idx - 1
            if end < n && utf8[end] == 0x7D && len >= 8 && len <= 25000 {
                if let body = String(bytes: utf8[(idx + 1)..<end], encoding: .utf8),
                   body.contains("\""),
                   let pairs = parseIdMapBody(body) {
                    if pairs.allSatisfy({ isHex8($0.1) }) {
                        var map: [String: String] = [:]
                        for (k, v) in pairs { map[k] = v }
                        hashMaps.append(map)
                    } else {
                        nameMaps.append(pairs)
                    }
                }
            }
            idx += 1
        }

        var seen = Set<String>()
        var urls: [String] = []
        for nm in nameMaps {
            for hm in hashMaps {
                for (id, name) in nm {
                    guard let h = hm[id], h != name else { continue }
                    let u = "\(cdnBase)\(name).\(h).js"
                    if seen.insert(u).inserted {
                        urls.append(u)
                    }
                }
            }
        }
        let hints = ["search", "home", "playlist", "album", "artist", "library"]
        return urls.sorted { a, b in
            let la = a.lowercased()
            let lb = b.lowercased()
            let pa = hints.firstIndex { la.contains($0) } ?? 100
            let pb = hints.firstIndex { lb.contains($0) } ?? 100
            return pa < pb
        }
    }

    private static func parseIdMapBody(_ body: String) -> [(String, String)]? {
        let bytes = Array(body.utf8)
        var out: [(String, String)] = []
        var pos = 0
        let n = bytes.count
        while pos < n {
            var comma = pos
            while comma < n && bytes[comma] != 0x2C { comma += 1 } // ','
            var colon = pos
            while colon < comma && bytes[colon] != 0x3A { colon += 1 } // ':'
            if colon <= pos || colon >= comma { return nil }
            var idStart = pos
            var idEnd = colon
            if idEnd - idStart >= 3 && bytes[idStart] == 0x22 && bytes[idEnd - 1] == 0x22 {
                idStart += 1
                idEnd -= 1
            }
            if idStart >= idEnd { return nil }
            for i in idStart..<idEnd {
                if bytes[i] < 0x30 || bytes[i] > 0x39 { return nil }
            }
            if colon + 2 >= comma || bytes[colon + 1] != 0x22 || bytes[comma - 1] != 0x22 { return nil }
            for i in (colon + 2)..<(comma - 1) {
                if bytes[i] == 0x22 { return nil }
            }
            guard let id = String(bytes: bytes[idStart..<idEnd], encoding: .utf8),
                  let valStr = String(bytes: bytes[(colon + 2)..<(comma - 1)], encoding: .utf8),
                  !id.isEmpty, !valStr.isEmpty else {
                return nil
            }
            out.append((id, valStr))
            pos = comma + 1
        }
        return out.count >= 2 ? out : nil
    }

    private static func isHex8(_ s: String) -> Bool {
        guard s.utf8.count == 8 else { return false }
        return s.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
        }
    }

    // MARK: - Session & Pathfinder

    private actor SpotifySessionCoordinator {
        var cachedSession: Session?
        var cachedTotp: (Int, [UInt8])?
        private var generation = 0
        private var pending: Task<(Session, (Int, [UInt8])), Error>?

        func invalidate(before revision: Int) {
            guard revision > generation else { return }
            generation = revision
            pending?.cancel()
            pending = nil
            cachedSession = nil
        }

        func getSession(force: Bool, spDc: String?, generation requestedGeneration: Int,
                        loader: @escaping () async throws -> (Session, (Int, [UInt8]))) async throws -> Session {
            guard requestedGeneration >= generation else { throw CancellationError() }
            invalidate(before: requestedGeneration)
            if let pending {
                let (session, _) = try await pending.value
                guard generation == requestedGeneration else { throw CancellationError() }
                return session
            }
            if !force, let cur = cachedSession, cur.spDcUsed == spDc,
               Date().timeIntervalSince(cur.createdAt) < SpotifyEngine.sessionTTL {
                return cur
            }
            let task = Task { try await loader() }
            pending = task
            defer { if generation == requestedGeneration { pending = nil } }
            let (sess, totp) = try await task.value
            guard generation == requestedGeneration else { throw CancellationError() }
            cachedSession = sess
            cachedTotp = totp
            return sess
        }

        func currentTotp() -> (Int, [UInt8])? { cachedTotp }
    }

    func validateLogin() async throws {
        guard isSignedIn else { return }
        _ = try await ensureSession()
    }

    private func ensureSession(force: Bool = false) async throws -> Session {
        let snapshot = credentials()
        let dc = snapshot.cookie?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dcUsed = (dc?.isEmpty == false) ? dc : nil
        let accountSession = try await authActor.getSession(force: force, spDc: dcUsed,
                                                            generation: snapshot.generation) { [self] in
            let (html, spT) = try await fetchOpenSpotifyHtml()
            let deviceId = spT ?? UUID().uuidString

            let clientVersion: String = {
                guard let b64 = between(html, start: #"<script id="appServerConfig" type="text/plain">"#, end: "</script>")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !b64.isEmpty,
                      let data = Data(base64Encoded: b64),
                      let obj = JsonSafe.parseObject(data),
                      let ver = JsonSafe.string(obj["clientVersion"]) else {
                    return "1.2.58.0"
                }
                return ver
            }()

            guard let bundlePath = firstRegexCapture(html, pattern: #"src="([^"]*web-player/web-player[^"]*\.js)""#) else {
                throw NSError(domain: "SpotifyEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy web-player JS của Spotify"])
            }
            let bundleUrl = bundlePath.hasPrefix("http") ? bundlePath : "https://open.spotify.com\(bundlePath)"
            async let hashes = loadOrScanHashes(bundleUrl: bundleUrl, force: force)

            let totpPair = await getTotpSecret()
            let nowSec = Int64(Date().timeIntervalSince1970)
            let totp = generateTotp(secretBytes: totpPair.1, unixSec: nowSec)
            var cookieHeader = "sp_t=\(deviceId)"
            if let dcUsed = dcUsed { cookieHeader += "; sp_dc=\(dcUsed)" }

            let tokenUrlStr = "https://open.spotify.com/api/token?reason=init&productType=web-player&totp=\(totp)&totpServer=\(totp)&totpVer=\(totpPair.0)"
            guard let tokenUrl = URL(string: tokenUrlStr) else {
                throw NSError(domain: "SpotifyEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL token không hợp lệ"])
            }
            var tokenReq = URLRequest(url: tokenUrl)
            tokenReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            tokenReq.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            tokenReq.setValue(Self.openURL, forHTTPHeaderField: "Referer")

            let (tData, tResp) = try await spotifyResponse(for: tokenReq)
            let tCode = (tResp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(tCode), let tObj = JsonSafe.parseObject(tData) else {
                throw NSError(domain: "SpotifyEngine", code: tCode, userInfo: [NSLocalizedDescriptionKey: "Spotify /api/token HTTP \(tCode)"])
            }
            if dcUsed != nil && JsonSafe.bool(tObj["isAnonymous"]) == true {
                throw LoginFailure.expired
            }
            if dcUsed != nil && JsonSafe.bool(tObj["isAnonymous"]) == nil {
                throw URLError(.cannotParseResponse)
            }
            guard let accessToken = JsonSafe.string(tObj["accessToken"]),
                  let clientId = JsonSafe.string(tObj["clientId"]) else {
                throw NSError(domain: "SpotifyEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "Thiếu accessToken/clientId Spotify"])
            }

            let ctPayload: [String: Any] = [
                "client_data": [
                    "client_version": clientVersion,
                    "client_id": clientId,
                    "js_sdk_data": [
                        "device_brand": "unknown",
                        "device_model": "unknown",
                        "os": "windows",
                        "os_version": "NT 10.0",
                        "device_id": deviceId,
                        "device_type": "computer"
                    ]
                ]
            ]
            var ctReq = URLRequest(url: URL(string: "https://clienttoken.spotify.com/v1/clienttoken")!)
            ctReq.httpMethod = "POST"
            ctReq.httpBody = try JSONSerialization.data(withJSONObject: ctPayload)
            ctReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            ctReq.setValue("application/json", forHTTPHeaderField: "Accept")
            ctReq.setValue(Self.ua, forHTTPHeaderField: "User-Agent")

            let (ctData, ctResp) = try await spotifyResponse(for: ctReq)
            let ctCode = (ctResp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(ctCode),
                  let ctObj = JsonSafe.parseObject(ctData),
                  let clientToken = JsonSafe.string(JsonSafe.dict(ctObj["granted_token"])?["token"]) else {
                throw NSError(domain: "SpotifyEngine", code: ctCode, userInfo: [NSLocalizedDescriptionKey: "Spotify clienttoken HTTP \(ctCode)"])
            }

            let session = Session(
                spDcUsed: dcUsed,
                accessToken: accessToken,
                clientToken: clientToken,
                clientVersion: clientVersion,
                deviceId: deviceId,
                hashes: try await hashes,
                createdAt: Date()
            )
            return (session, totpPair)
        }
        try Task.checkCancellation()
        guard credentials().generation == snapshot.generation else { throw CancellationError() }
        return accountSession
    }

    private func fetchOpenSpotifyHtml() async throws -> (String, String?) {
        var req = URLRequest(url: URL(string: Self.openURL)!)
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (data, resp) = try await spotifyResponse(for: req)
        var spT: String? = nil
        if let httpResp = resp as? HTTPURLResponse,
           let url = httpResp.url,
           let fields = httpResp.allHeaderFields as? [String: String] {
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            spT = cookies.first(where: { $0.name == "sp_t" })?.value
        }
        return (String(data: data, encoding: .utf8) ?? "", spT)
    }

    private func getTotpSecret() async -> (Int, [UInt8]) {
        if let existing = await authActor.currentTotp() {
            return existing
        }
        if let url = URL(string: Self.secretsURL) {
            var req = URLRequest(url: url)
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await http.data(for: req),
               let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
               let obj = JsonSafe.parseObject(data) {
                var bestVer = -1
                var bestBytes: [UInt8] = []
                for (k, v) in obj {
                    guard let ver = Int(k), let arr = JsonSafe.array(v), ver > bestVer else { continue }
                    let bytes = arr.compactMap { JsonSafe.int($0) }.map { UInt8(truncatingIfNeeded: $0) }
                    if !bytes.isEmpty {
                        bestVer = ver
                        bestBytes = bytes
                    }
                }
                if bestVer > 0 && !bestBytes.isEmpty {
                    return (bestVer, bestBytes)
                }
            }
        }
        return (Self.fallbackVer, Self.fallbackBytes)
    }

    private func generateTotp(secretBytes: [UInt8], unixSec: Int64) -> String {
        var transformed = ""
        for (i, b) in secretBytes.enumerated() {
            transformed += String(Int(b) ^ ((i % 33) + 9))
        }
        let key = SymmetricKey(data: Data(transformed.utf8))
        var counter = UInt64(unixSec / 30).bigEndian
        let msg = withUnsafeBytes(of: &counter) { Data($0) }
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: key)
        let digest = Array(mac)
        let offset = Int(digest.last! & 0x0F)
        let bin = ((Int(digest[offset]) & 0x7F) << 24)
            | ((Int(digest[offset + 1]) & 0xFF) << 16)
            | ((Int(digest[offset + 2]) & 0xFF) << 8)
            | (Int(digest[offset + 3]) & 0xFF)
        return String(format: "%06d", bin % 1_000_000)
    }

    private func loadOrScanHashes(bundleUrl: String, force: Bool) async throws -> [String: String] {
        let cachedBundle = defaults.string(forKey: "sp_hashes_bundle_v3")
        if !force, cachedBundle == bundleUrl,
           let cachedData = defaults.data(forKey: "sp_hashes_map_v3"),
           let map = try? JSONDecoder().decode([String: String].self, from: cachedData),
           map["searchDesktop"] != nil, map["fetchPlaylist"] != nil, map["browseAll"] != nil {
            return Self.fallbackHashes.merging(map) { _, new in new }
        }

        var bReq = URLRequest(url: URL(string: bundleUrl)!)
        bReq.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        let (bData, bResp) = try await http.data(for: bReq)
        let bCode = (bResp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(bCode) else {
            return Self.fallbackHashes
        }
        let bundleJs = String(data: bData, encoding: .utf8) ?? ""
        var found: [String: String] = [:]
        scanOps(bundleJs, into: &found)

        if Self.requiredOps.contains(where: { found[$0] == nil }) {
            let chunks = Self.parseStrictChunkUrls(bundleJs)
            for sliceStart in stride(from: 0, to: min(chunks.count, 80), by: 8) {
                if Self.requiredOps.allSatisfy({ found[$0] != nil }) { break }
                let slice = Array(chunks[sliceStart..<min(sliceStart + 8, chunks.count)])
                let batchResults: [[String: String]] = await withTaskGroup(of: [String: String].self) { group in
                    for uStr in slice {
                        group.addTask {
                            guard let u = URL(string: uStr) else { return [:] }
                            var r = URLRequest(url: u)
                            r.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
                            guard let (d, resp) = try? await self.http.data(for: r),
                                  let c = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(c),
                                  let js = String(data: d, encoding: .utf8) else {
                                return [:]
                            }
                            var local: [String: String] = [:]
                            self.scanOps(js, into: &local)
                            return local
                        }
                    }
                    var collected: [[String: String]] = []
                    for await item in group { collected.append(item) }
                    return collected
                }
                for item in batchResults {
                    for (k, v) in item where found[k] == nil { found[k] = v }
                }
            }
        }

        let merged = Self.fallbackHashes.merging(found) { _, new in new }
        if !found.isEmpty, let encoded = try? JSONEncoder().encode(merged) {
            defaults.set(bundleUrl, forKey: "sp_hashes_bundle_v3")
            defaults.set(encoded, forKey: "sp_hashes_map_v3")
        }
        return merged
    }

    private func scanOps(_ js: String, into out: inout [String: String]) {
        guard let regex = try? NSRegularExpression(pattern: #""([A-Za-z0-9_]+)","(?:query|mutation)","([0-9a-f]{64})""#) else { return }
        let ns = js as NSString
        for m in regex.matches(in: js, range: NSRange(location: 0, length: ns.length)) {
            let op = ns.substring(with: m.range(at: 1))
            let h = ns.substring(with: m.range(at: 2))
            if Self.requiredOps.contains(op) && out[op] == nil {
                out[op] = h
            }
        }
    }

    private func pathfinder(_ operation: String, variables: [String: Any],
                            forAccount account: String? = nil) async throws -> [String: Any] {
        let endpoint = URL(string: "https://api-partner.spotify.com/pathfinder/v2/query")!
        let host = endpoint.host ?? ""
        try await requestCooldown.check(host: host)
        let revision = credentials().generation
        var sess = try await ensureSession(force: false)
        for attempt in 0...1 {
            if attempt == 1 {
                sess = try await ensureSession(force: true)
            }
            guard credentials().generation == revision else { throw CancellationError() }
            if let account, sess.spDcUsed != account || spDc != account {
                throw URLError(.userAuthenticationRequired)
            }
            guard let hash = sess.hashes[operation] else {
                throw NSError(domain: "SpotifyEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Thiếu Spotify hash cho \(operation)"])
            }
            let payload: [String: Any] = [
                "variables": variables,
                "operationName": operation,
                "extensions": [
                    "persistedQuery": [
                        "version": 1,
                        "sha256Hash": hash
                    ]
                ]
            ]
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(sess.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue(sess.clientToken, forHTTPHeaderField: "Client-Token")
            req.setValue(sess.clientVersion, forHTTPHeaderField: "Spotify-App-Version")
            req.setValue("vi-VN,vi;q=0.9", forHTTPHeaderField: "Accept-Language")
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")

            let readOnly = ["home", "searchDesktop", "searchSuggestions", "searchArtists", "searchPodcasts",
                            "queryPodcastEpisodes", "queryShowMetadataV2", "queryArtistOverview", "getAlbum",
                            "libraryV3", "fetchPlaylist", "fetchLibraryTracks"].contains(operation)
            let (data, resp) = try await spotifyResponse(for: req, shareRead: readOnly)
            guard credentials().generation == revision else { throw CancellationError() }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 && attempt == 0 { continue }
            let rawStr = String(data: data, encoding: .utf8) ?? ""
            if attempt == 0 && rawStr.localizedCaseInsensitiveContains("PersistedQueryNotFound") { continue }
            guard (200...299).contains(code), let parsed = JsonSafe.parseObject(data) else {
                throw NSError(domain: "SpotifyEngine", code: code, userInfo: [NSLocalizedDescriptionKey: "Spotify \(operation) HTTP \(code)"])
            }
            if attempt == 0 && parsed["errors"] != nil && JsonSafe.dict(parsed["data"]) == nil {
                continue
            }
            return parsed
        }
        throw NSError(domain: "SpotifyEngine", code: 401, userInfo: [NSLocalizedDescriptionKey: "Spotify \(operation) unauthorized"])
    }

    private func webApiGet(_ urlStr: String) async throws -> [String: Any] {
        guard let url = URL(string: urlStr) else {
            throw NSError(domain: "SpotifyEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Spotify Web API URL"])
        }
        let data = try await webApiRequest(url)
        guard let object = JsonSafe.parseObject(data) else { throw URLError(.badServerResponse) }
        return object
    }

    private func webApiRequest(_ url: URL, method: String = "GET", forAccount account: String? = nil, jpegBody: Data? = nil) async throws -> Data {
        try await requestCooldown.check(host: url.host ?? "")
        let revision = credentials().generation
        var req = URLRequest(url: url)
        req.httpMethod = method
        if url.host == "spclient.wg.spotify.com" {
            req.setValue("WebPlayer", forHTTPHeaderField: "app-platform")
            req.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
            req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
            req.setValue("vi-VN,vi;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        }
        if url.path.hasPrefix("/transcript-read-along/") || url.path.hasPrefix("/color-lyrics/") {
            req.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if let jpegBody {
            req.httpBody = jpegBody
            req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        }
        for refresh in [false, true] {
            try Task.checkCancellation()
            let sess = try await ensureSession(force: refresh)
            guard credentials().generation == revision else { throw CancellationError() }
            if let account, sess.spDcUsed != account || spDc != account {
                throw URLError(.userAuthenticationRequired)
            }
            req.setValue("Bearer \(sess.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue(sess.clientToken, forHTTPHeaderField: "Client-Token")
            req.setValue(sess.clientVersion, forHTTPHeaderField: "Spotify-App-Version")
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")

            let (data, resp) = try await spotifyResponse(for: req, shareRead: method == "GET")
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard credentials().generation == revision else { throw CancellationError() }
            if code == 401 && !refresh { continue }
            guard (200...299).contains(code) else {
                throw NSError(domain: "SpotifyEngine", code: code, userInfo: [NSLocalizedDescriptionKey: "Spotify Web API HTTP \(code)"])
            }
            return data
        }
        throw URLError(.userAuthenticationRequired)
    }

    private func spotifyResponse(for request: URLRequest, shareRead: Bool = false) async throws -> (Data, URLResponse) {
        guard shareRead, let url = request.url else {
            return try await requestCooldown.data(for: request, using: http)
        }
        // Share identical in-flight reads only. Authentication headers never become stored cache keys.
        var digest = SHA256()
        digest.update(data: Data(url.absoluteString.utf8))
        digest.update(data: try JSONSerialization.data(withJSONObject: request.allHTTPHeaderFields ?? [:], options: [.sortedKeys]))
        if let body = request.httpBody { digest.update(data: body) }
        let key = Data(digest.finalize()).base64EncodedString()
        return try await reads.result(query: key, generation: credentials().generation) { [requestCooldown, http] in
            try await requestCooldown.data(for: request, using: http)
        }
    }

    // MARK: - Public Operations

    static func localizeHomeTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Nghe tiếp" }
        let lower = trimmed.lowercased()

        switch lower.trimmingCharacters(in: CharacterSet(charactersIn: " :")) {
        case "similar to your listening", "more like your listening", "tương tự your listening",
             "similar to your listening history", "similar to your recent listening", "more like your listening history":
            return "Tương tự nội dung bạn đã nghe"
        case "based on your listening", "based on your listening history", "your listening":
            return "Dựa trên nội dung bạn đã nghe"
        case "similar to your interests", "more like your interests": return "Tương tự sở thích của bạn"
        case "episodes you may like", "episodes you might enjoy", "episodes picked for you":
            return "Các tập bạn có thể thích"
        case "discover episodes for you", "explore episodes for you": return "Khám phá các tập dành cho bạn"
        case "shows you might like", "podcasts you might like", "recommended podcasts":
            return "Podcast bạn có thể thích"
        case "popular with listeners like you": return "Phổ biến với người nghe có cùng sở thích"
        case "video podcasts", "popular video podcasts": return "Podcast có video"
        case "continue listening", "keep listening": return "Nghe tiếp"
        case "new episodes from your shows": return "Tập mới từ chương trình bạn theo dõi"
        default: break
        }
        let prefixes: [(String, String)] = [
            ("popular with listeners of ", "Phổ biến với người nghe "),
            ("popular among listeners of ", "Phổ biến với người nghe "),
            ("more like ", "Tương tự "),
            ("similar to ", "Tương tự "),
            ("because you listened to ", "Vì bạn đã nghe "),
            ("because you listen to ", "Vì bạn nghe "),
            ("because you like ", "Vì bạn thích "),
            ("fans of ", "Người hâm mộ "),
            ("best of ", "Tuyển tập "),
        ]
        for (prefix, viPrefix) in prefixes where lower.hasPrefix(prefix) {
            let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return viPrefix + rest }
        }
        if lower.hasPrefix("made for "), lower != "made for you" {
            let rest = trimmed.dropFirst("made for ".count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return "Dành cho " + rest }
        }

        switch lower {
        case "episodes you might like": return "Các tập bạn có thể thích"
        case "top podcasts", "top podcasts in vietnam", "vietnam's top podcasts": return "Podcast hàng đầu"
        case "trending podcasts": return "Podcast thịnh hành"
        case "popular podcasts": return "Podcast phổ biến"
        case "new episodes": return "Tập mới"
        case "recommended episodes": return "Tập đề xuất"
        case "discover podcasts": return "Khám phá podcast"
        case "recently played": return "Nghe gần đây"
        case "jump back in", "listen again": return "Nghe tiếp"
        case "quick picks": return "Phát nhanh"
        case "made for you", "for you", "recommended for you", "picked for you", "mixed for you": return "Dành cho bạn"
        case "recommended for today": return "Đề xuất cho hôm nay"
        case "fresh new music": return "Nhạc mới phát hành"
        case "new releases", "new releases for you": return "Mới phát hành dành cho bạn"
        case "today's biggest hits", "today’s biggest hits": return "Bản hit lớn nhất hôm nay"
        case "based on your recent listening": return "Dựa trên nhạc bạn nghe gần đây"
        case "focus": return "Tập trung"
        case "popular albums": return "Album nổi tiếng"
        case "popular albums and singles": return "Album và đĩa đơn nổi tiếng"
        case "recommended albums": return "Album đề xuất"
        case "popular artists": return "Nghệ sĩ phổ biến"
        case "popular radio", "recommended radio", "recommended radios": return "Đài phát đề xuất"
        case "recommended music videos": return "Video nhạc đề xuất"
        case "charts": return "Bảng xếp hạng"
        case "top hits playlists": return "Playlist thịnh hành"
        case "chill & late night": return "Nhạc thư giãn"
        case "trending picks", "trending now", "trending songs": return "Đang thịnh hành"
        case "your top mixes": return "Tuyển tập hàng đầu của bạn"
        case "your favorite artists": return "Nghệ sĩ yêu thích của bạn"
        case "discover picks for you": return "Khám phá dành cho bạn"
        case "forgotten favorites": return "Bài hát yêu thích cũ"
        case "from your library": return "Từ thư viện của bạn"
        case "throwback": return "Nhạc xưa"
        case "mood": return "Tâm trạng"
        case "chill": return "Thư giãn"
        case "workout": return "Tập luyện"
        case "party": return "Tiệc tùng"
        case "sleep": return "Ngủ ngon"
        case "episodes for you": return "Tập podcast dành cho bạn"
        case "your shows": return "Chương trình của bạn"
        case "shows to try": return "Chương trình đáng thử"
        case "audiobooks for you": return "Sách nói dành cho bạn"
        default: return trimmed
        }
    }

    static func localizeCardSubtitle(_ raw: String, kind: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "artist": return "Nghệ sĩ"
        case "top tracks": return "Bài hát phổ biến"
        default:
            if trimmed.isEmpty && kind == "artist" { return "Nghệ sĩ" }
            if trimmed.lowercased().hasPrefix("song · ") {
                return "Bài hát · " + trimmed.dropFirst("song · ".count)
            }
            return trimmed
        }
    }

    static func mergeHomeShelves(_ shelves: [ShelfItem]) -> [ShelfItem] {
        var merged: [ShelfItem] = []
        var indexByTitle: [String: Int] = [:]
        var seenCardsByShelf: [Int: Set<String>] = [:]
        var seenTracksByShelf: [Int: Set<String>] = [:]

        for shelf in shelves {
            let title = localizeHomeTitle(shelf.title)
            let key = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            let normalizedCards = shelf.cards.map { card -> CardItem in
                let sub = localizeCardSubtitle(card.subtitle, kind: card.kind)
                guard sub != card.subtitle else { return card }
                return CardItem(title: card.title, subtitle: sub, thumb: card.thumb,
                                kind: card.kind, id: card.id, round: card.round, track: card.track)
            }

            if let existingIdx = indexByTitle[key] {
                var seenCards = seenCardsByShelf[existingIdx] ?? []
                for card in normalizedCards {
                    if seenCards.insert("\(card.kind):\(card.id)").inserted {
                        merged[existingIdx].cards.append(card)
                    }
                }
                seenCardsByShelf[existingIdx] = seenCards

                var seenTracks = seenTracksByShelf[existingIdx] ?? []
                for track in shelf.tracks {
                    if seenTracks.insert(track.id).inserted {
                        merged[existingIdx].tracks.append(track)
                    }
                }
                seenTracksByShelf[existingIdx] = seenTracks
            } else {
                var seenCards = Set<String>()
                let uniqueCards = normalizedCards.filter { seenCards.insert("\($0.kind):\($0.id)").inserted }
                var seenTracks = Set<String>()
                let uniqueTracks = shelf.tracks.filter { seenTracks.insert($0.id).inserted }
                guard !uniqueCards.isEmpty || !uniqueTracks.isEmpty else { continue }
                let idx = merged.count
                indexByTitle[key] = idx
                seenCardsByShelf[idx] = seenCards
                seenTracksByShelf[idx] = seenTracks
                merged.append(ShelfItem(title: title, cards: uniqueCards, tracks: uniqueTracks))
            }
        }
        return merged
    }

    private func homePayload(facet: String) async throws -> [String: Any] {
        let sess = try await ensureSession()
        return try await pathfinder(
            "home",
            variables: [
                "timeZone": TimeZone.current.identifier,
                "sp_t": sess.deviceId,
                "facet": facet,
                "sectionItemsLimit": 12,
                "homeEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                "includeHomeChapterVideoCards": facet == "podcasts-chip",
                "includeEpisodeContentRatingsV2": false
            ]
        )
    }

    func home(refresh: Bool = false, firstPage: (@MainActor (SpotifyHomeResponse) -> Void)? = nil) async throws -> SpotifyHomeResponse {
        try await catalog(.home, "home", age: 1800, requests: homes, refresh: refresh,
                          usable: { !$0.shelves.isEmpty || !$0.recommendedTracks.isEmpty }) { [self] in
            try await fetchHome(firstPage: firstPage)
        }
    }

    private func fetchHome(firstPage: (@MainActor (SpotifyHomeResponse) -> Void)?) async throws -> SpotifyHomeResponse {
        _ = try await ensureSession()
        async let recentlyPlayed = homeRecentlyPlayed()
        let homeJson: [String: Any]?
        do { homeJson = try await homePayload(facet: "") }
        catch {
            if SpotifyRequestCooldown.deadline(for: error) != nil { throw error }
            homeJson = nil
        }

        var greeting = ""
        var shelves: [ShelfItem] = []
        var recTracks: [TrackItem] = []

        if let homeData = JsonSafe.dict(JsonSafe.dict(homeJson?["data"])?["home"]) {
            let grObj = JsonSafe.dict(homeData["greeting"])
            greeting = JsonSafe.string(grObj?["transformedLabel"])
                ?? JsonSafe.string(grObj?["translatedBaseText"])
                ?? ""

            let sectionPage = JsonSafe.dict(JsonSafe.dict(homeData["sectionContainer"])?["sections"])
            let sections = JsonSafe.dictArray((JsonSafe.dict(sectionPage?["data"]) ?? sectionPage)?["items"])
            for sec in sections {
                let tObj = JsonSafe.dict(JsonSafe.dict(sec["data"])?["title"])
                let title = JsonSafe.string(tObj?["transformedLabel"])
                    ?? JsonSafe.string(tObj?["translatedBaseText"])
                    ?? ""
                let itemPage = JsonSafe.dict(sec["sectionItems"])
                let items = JsonSafe.dictArray((JsonSafe.dict(itemPage?["data"]) ?? itemPage)?["items"])
                var cards: [CardItem] = []
                for it in items {
                    guard let content = JsonSafe.dict(it["content"]),
                          let data = JsonSafe.dict(content["data"]) else { continue }
                    let tn = JsonSafe.string(data["__typename"]) ?? ""
                    if tn.localizedCaseInsensitiveContains("Track") {
                        if let tr = parsePfTrack(data, uriHint: JsonSafe.string(content["uri"])) {
                            recTracks.append(tr)
                            cards.append(CardItem(title: tr.title, subtitle: tr.artist, thumb: tr.thumb, kind: "song", id: tr.id, track: tr))
                        }
                    } else if tn.localizedCaseInsensitiveContains("Playlist") {
                        let uri = JsonSafe.string(content["uri"]) ?? JsonSafe.string(data["uri"]) ?? ""
                        let pid = uri.split(separator: ":").last.map(String.init) ?? ""
                        let name = JsonSafe.string(data["name"]) ?? ""
                        let owner = JsonSafe.string(JsonSafe.dict(JsonSafe.dict(data["ownerV2"])?["data"])?["name"]) ?? "Playlist"
                        let thumb = pickPfImages(JsonSafe.dict(data["images"])?["items"])
                        if !pid.isEmpty && !name.isEmpty {
                            cards.append(CardItem(title: name, subtitle: owner, thumb: thumb, kind: "playlist", id: pid))
                        }
                    } else if tn.localizedCaseInsensitiveContains("Album") {
                        let uri = JsonSafe.string(content["uri"]) ?? JsonSafe.string(data["uri"]) ?? ""
                        let aid = uri.split(separator: ":").last.map(String.init) ?? ""
                        let name = JsonSafe.string(data["name"]) ?? ""
                        let artist = JsonSafe.dictArray(JsonSafe.dict(data["artists"])?["items"])
                            .compactMap { JsonSafe.string(JsonSafe.dict($0["profile"])?["name"]) }
                            .joined(separator: ", ")
                        let thumb = pickPfCoverSources(JsonSafe.dict(data["coverArt"])?["sources"])
                        if !aid.isEmpty && !name.isEmpty {
                            cards.append(CardItem(title: name, subtitle: artist.isEmpty ? "Album" : artist, thumb: thumb, kind: "album", id: aid))
                        }
                    } else if tn.localizedCaseInsensitiveContains("Artist") {
                        let uri = JsonSafe.string(content["uri"]) ?? JsonSafe.string(data["uri"]) ?? ""
                        let arid = uri.split(separator: ":").last.map(String.init) ?? ""
                        let name = JsonSafe.string(JsonSafe.dict(data["profile"])?["name"]) ?? ""
                        let thumb = pickPfCoverSources(
                            JsonSafe.dict(JsonSafe.dict(data["visuals"])?["avatarImage"])?["sources"]
                        )
                        if !arid.isEmpty && !name.isEmpty {
                            cards.append(CardItem(title: name, subtitle: "Nghệ sĩ", thumb: thumb, kind: "artist", id: arid, round: true))
                        }
                    }
                }
                if !cards.isEmpty {
                    shelves.append(ShelfItem(title: Self.localizeHomeTitle(title), cards: cards))
                }
            }
        }

        if shelves.isEmpty && recTracks.isEmpty {
            try Task.checkCancellation()
            async let topHits = try? search("Today's Top Hits")
            async let chillHits = try? search("Chill Pop Hits")
            async let trending = try? search("V-Pop Trending")
            let (top, chill, vpop) = await (topHits, chillHits, trending)
            if let top = top {
                recTracks.append(contentsOf: top.tracks.prefix(10))
                if !top.playlists.isEmpty { shelves.append(ShelfItem(title: "Playlist thịnh hành", cards: Array(top.playlists.prefix(8)))) }
                if !top.albums.isEmpty { shelves.append(ShelfItem(title: "Album nổi tiếng", cards: Array(top.albums.prefix(8)))) }
            }
            if let chill = chill, !chill.playlists.isEmpty {
                shelves.append(ShelfItem(title: "Nhạc thư giãn", cards: Array(chill.playlists.prefix(8))))
            }
            if let vpop = vpop, !vpop.playlists.isEmpty {
                shelves.append(ShelfItem(title: "Đang thịnh hành", cards: Array(vpop.playlists.prefix(8))))
            }
        }

        let hour = Calendar.current.component(.hour, from: Date())
        let fallbackGreeting: String
        if (5...11).contains(hour) { fallbackGreeting = "Chào buổi sáng" }
        else if (12...17).contains(hour) { fallbackGreeting = "Chào buổi chiều" }
        else { fallbackGreeting = "Chào buổi tối" }

        var seen = Set<String>()
        let uniqRec = recTracks.filter { seen.insert($0.id).inserted }.prefix(12)
        var page = SpotifyHomeResponse(
            greeting: greeting.isEmpty ? fallbackGreeting : greeting,
            recommendedTracks: Array(uniqRec),
            shelves: Self.mergeHomeShelves(shelves)
        )
        if !page.shelves.isEmpty || !page.recommendedTracks.isEmpty { await firstPage?(page) }
        page.recentlyPlayed = await recentlyPlayed
        return page
    }

    private func homeRecentlyPlayed() async -> [TrackItem] {
        guard let account = spDc, isSignedIn,
              let url = URL(string: "https://api.spotify.com/v1/me/player/recently-played?limit=36"),
              let data = try? await webApiRequest(url, forAccount: account), spDc == account,
              let response = JsonSafe.parseObject(data) else { return [] }
        var seen = Set<String>()
        return JsonSafe.dictArray(response["items"]).compactMap { parseRestTrack(JsonSafe.dict($0["track"])) }
            .filter { seen.insert($0.libraryKey).inserted }
    }

    func fetchRecentlyPlayedEvents() async -> [ListeningEvent] {
        guard let account = spDc, isSignedIn,
              let url = URL(string: "https://api.spotify.com/v1/me/player/recently-played?limit=50"),
              let data = try? await webApiRequest(url, forAccount: account), spDc == account,
              let response = JsonSafe.parseObject(data) else { return [] }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]

        return JsonSafe.dictArray(response["items"]).compactMap { item -> ListeningEvent? in
            guard let track = parseRestTrack(JsonSafe.dict(item["track"])) else { return nil }
            let playedAtStr = JsonSafe.string(item["played_at"])
            let playedAt = playedAtStr.flatMap { isoFrac.date(from: $0) ?? isoBasic.date(from: $0) } ?? Date()
            let ctx = JsonSafe.dict(item["context"])
            let ctxTypeRaw = (JsonSafe.string(ctx?["type"]) ?? "").lowercased()
            let ctxUri = JsonSafe.string(ctx?["uri"]) ?? ""
            let contextType: ListeningContextType
            switch ctxTypeRaw {
            case "playlist": contextType = .playlist
            case "album": contextType = .album
            case "artist": contextType = .artist
            default: contextType = .single
            }
            let dur = max(0, track.effectiveDurationSec)
            let art = track.thumb ?? ""
            return ListeningEvent(
                id: "sp:\(Int(playedAt.timeIntervalSince1970)):\(track.id)",
                platform: .SPOTIFY,
                mediaType: .track,
                actionType: .played,
                itemId: track.id,
                title: track.title,
                artist: track.artist,
                artistId: nil,
                artworkUrl: art,
                durationSec: dur,
                listenedSec: dur > 0 ? dur : 180,
                remainingSec: nil,
                contextType: contextType,
                contextId: ctxUri.isEmpty ? nil : ctxUri,
                contextTitle: contextType == .artist ? track.artist : nil,
                contextArtwork: art,
                timestamp: playedAt,
                isRemoteImport: true,
                track: track
            )
        }
    }

    func suggestions(_ query: String) async throws -> SuggestResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return SuggestResponse() }
        return try await SpotifyRequestCooldown.$intent.withValue(.suggestion) {
            try await catalog(.search, "suggest:" + q.lowercased(), age: 300, requests: suggestionCache, usable: {
                !$0.suggestions.isEmpty || !$0.spotifyHits.isEmpty
            }) { [self] in
                try await fetchSearchSuggestionsRaw(q)
            }
        }
    }

    private func fetchSearchSuggestionsRaw(_ q: String) async throws -> SuggestResponse {
        do {
            let response = try await pathfinder("searchSuggestions", variables: [
                "query": q, "offset": 0, "limit": 12, "numberOfTopResults": 12,
                "includeAuthors": false, "includeAlbumPreReleases": false, "includeEpisodeContentRatingsV2": false
            ])
            try Task.checkCancellation()
            let search = JsonSafe.dict(JsonSafe.dict(response["data"])?["searchV2"])
            let rows = JsonSafe.dictArray(JsonSafe.dict(search?["topResultsV2"])?["itemsV2"])

            var terms: [SuggestTerm] = []
            var seenTerms = Set<String>()
            var topHits: [SpotifySearchHit] = []
            var seenHits = Set<SpotifySearchHit>()

            for row in rows {
                let item = JsonSafe.dict(row["item"]) ?? row
                let data = JsonSafe.dict(item["data"]) ?? item
                let itemType = JsonSafe.string(item["__typename"]) ?? ""
                let dataType = JsonSafe.string(data["__typename"]) ?? ""
                if itemType == "SearchAutoCompleteEntity" || dataType == "SearchAutoCompleteEntity" {
                    if let rawText = JsonSafe.string(data["text"]) ?? JsonSafe.string(item["text"]) {
                        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty && seenTerms.insert(text.lowercased()).inserted {
                            terms.append(SuggestTerm(text: text))
                        }
                    }
                    continue
                }
                if let hit = parseSpotifyTopHit(item), seenHits.insert(hit).inserted {
                    topHits.append(hit)
                }
            }

            if !terms.isEmpty || !topHits.isEmpty {
                return SuggestResponse(
                    suggestions: Array(terms.prefix(6)),
                    spotifyHits: Array(topHits.prefix(10))
                )
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            if SpotifyRequestCooldown.deadline(for: error) != nil { throw error }
        }

        // Fallback when searchSuggestions returns empty or fails (e.g. guest session)
        let fallback = try await search(q, suggestion: true)
        var hits: [SpotifySearchHit] = fallback.spotifyTop ?? []
        if hits.isEmpty {
            hits.append(contentsOf: fallback.tracks.prefix(4).map(SpotifySearchHit.song))
            hits.append(contentsOf: fallback.artists.prefix(2).map(SpotifySearchHit.music))
            hits.append(contentsOf: fallback.playlists.prefix(2).map(SpotifySearchHit.music))
            if let pods = fallback.podcasts {
                hits.append(contentsOf: pods.shows.prefix(2).map(SpotifySearchHit.show))
                hits.append(contentsOf: pods.episodes.prefix(2).map(SpotifySearchHit.episode))
            }
        }
        return SuggestResponse(spotifyHits: Array(hits.prefix(10)))
    }

    private func parseSpotifyTopHit(_ item: [String: Any]) -> SpotifySearchHit? {
        let raw = JsonSafe.dict(item["data"]) ?? item
        let trackData = JsonSafe.dict(raw["track"]) ?? raw
        let uri = JsonSafe.string(item["uri"]) ?? JsonSafe.string(item["_uri"]) ?? JsonSafe.string(raw["uri"]) ?? JsonSafe.string(trackData["uri"])
        if let song = parsePfTrack(trackData, uriHint: uri) { return .song(song) }
        if let artist = parsePfArtistCard(item) { return .music(artist) }
        if let show = SpotifyPodcastPayload.show(item, uri: uri) { return .show(show) }
        if let episode = SpotifyPodcastPayload.episode(item, uri: uri) { return .episode(episode) }
        let kind = JsonSafe.string(raw["__typename"]) ?? ""
        if uri?.hasPrefix("spotify:album:") == true || kind.contains("Album") {
            return parsePfAlbumCard(raw).map(SpotifySearchHit.music)
        }
        if uri?.hasPrefix("spotify:playlist:") == true || kind.contains("Playlist") {
            return parsePfPlaylistCard(raw).map(SpotifySearchHit.music)
        }
        return nil
    }

    func search(_ query: String, suggestion: Bool = false) async throws -> SearchResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return SearchResponse() }
        return try await catalog(.search, "all:" + q, age: suggestion ? 300 : 600, requests: searchCache, usable: {
            !$0.tracks.isEmpty || !$0.artists.isEmpty || !$0.albums.isEmpty || !$0.playlists.isEmpty ||
                $0.spotifyTop?.isEmpty == false || $0.podcasts?.isEmpty == false
        }) { [self] in
            try await searchDesktopRaw(q, limit: 15, topResults: 5)
        }
    }

    func searchArtists(_ query: String, continuation: String? = nil) async throws -> ArtistSearchPage {
        if let continuation, continuation.hasPrefix("web:"),
           let offset = Int(continuation.dropFirst("web:".count)) {
            return try await searchWebArtists(query, offset: offset)
        }

        let offset = continuation.flatMap { Int($0) } ?? 0
        do {
            let page = try await searchWebPlayerArtists(query, offset: offset)
            guard offset == 0 else { return page }
            let matches = await matchingArtistSuggestions(for: query, after: page)
            try Task.checkCancellation()
            if page.artists.isEmpty, matches.isEmpty, page.continuation == nil,
               let fallback = try? await searchWebArtists(query, offset: 0) {
                return fallback
            }
            try Task.checkCancellation()
            return ArtistSearchPage(artists: ArtistSearchPage.ranked(page.artists + matches, for: query),
                                    continuation: page.continuation)
        } catch {
            try Task.checkCancellation()
            guard offset == 0, SpotifyRequestCooldown.deadline(for: error) == nil else { throw error }
            return try await searchWebArtists(query, offset: 0)
        }
    }

    private func searchWebPlayerArtists(_ query: String, offset: Int) async throws -> ArtistSearchPage {
        let limit = 20
        let response = try await pathfinder("searchArtists", variables: [
            "searchTerm": query, "offset": offset, "limit": limit,
            "includeArtistHasConcertsField": false
        ])
        guard let page = parseDesktopArtistPage(response, offset: offset, limit: limit) else {
            throw URLError(.badServerResponse)
        }
        return page
    }

    private func matchingArtistSuggestions(for query: String, after page: ArtistSearchPage) async -> [CardItem] {
        guard (2...5).contains(query.count), !page.artists.contains(where: {
            $0.title.count > query.count && ArtistSearchPage.name($0.title, startsWith: query)
        }) else { return [] }

        let response = try? await pathfinder("searchSuggestions", variables: [
            "query": query, "offset": 0, "limit": 30, "numberOfTopResults": 30,
            "includeAuthors": false, "includeAlbumPreReleases": false, "includeEpisodeContentRatingsV2": false
        ])
        let search = JsonSafe.dict(JsonSafe.dict(response?["data"])?["searchV2"])
        let rows = JsonSafe.dictArray(JsonSafe.dict(search?["topResultsV2"])?["itemsV2"])
        let artists = rows.compactMap { parsePfArtistCard($0) }
            .filter { ArtistSearchPage.name($0.title, startsWith: query) }
        if artists.contains(where: { $0.title.count > query.count }) {
            return artists
        }

        let completions = rows.compactMap { row -> String? in
            let item = JsonSafe.dict(row["item"]) ?? row
            guard JsonSafe.string(item["__typename"]) == "SearchAutoCompleteEntity" else { return nil }
            return JsonSafe.string(JsonSafe.dict(item["data"])?["text"])
        }
        guard !Task.isCancelled, let completion = completions.first(where: {
            $0.count > query.count && ArtistSearchPage.name($0, startsWith: query)
        }), let completed = try? await searchWebPlayerArtists(completion, offset: 0) else { return artists }
        return artists + completed.artists.filter { ArtistSearchPage.name($0.title, startsWith: query) }
    }

    private func desktopSearch(_ query: String, offset: Int, limit: Int, topResults: Int) async throws -> [String: Any] {
        try await pathfinder(
            "searchDesktop",
            variables: [
                "searchTerm": query,
                "offset": offset,
                "limit": limit,
                "numberOfTopResults": topResults,
                "includeAudiobooks": false,
                "includeArtistHasConcertsField": false,
                "includePreReleases": true,
                "includeLocalConcertsField": false,
                "includeAuthors": false
            ]
        )
    }

    func parseDesktopArtistPage(_ response: [String: Any], offset: Int, limit: Int) -> ArtistSearchPage? {
        guard let search = JsonSafe.dict(JsonSafe.dict(response["data"])?["searchV2"]),
              let artists = JsonSafe.dict(search["artists"]),
              let items = JsonSafe.array(artists["items"]) else { return nil }
        let top = offset == 0 ? JsonSafe.dictArray(JsonSafe.dict(search["topResultsV2"])?["itemsV2"]) : []
        let topArtists = top.compactMap { parsePfArtistCard($0) }
        let cards = items.compactMap { parsePfArtistCard(JsonSafe.dict($0)) }
        let consumed = offset + items.count
        let advertisedOffset = JsonSafe.int(JsonSafe.dict(artists["pagingInfo"])?["nextOffset"])
        let total = JsonSafe.int(artists["totalCount"])
        let more = total.map { consumed < $0 } ?? (items.count >= limit)
        let next = advertisedOffset.flatMap { $0 > offset ? $0 : nil }
            ?? (!items.isEmpty && more ? consumed : nil)
        var ids = Set<String>()
        return ArtistSearchPage(artists: (topArtists + cards).filter { ids.insert($0.id).inserted },
                                continuation: next.map { String($0) })
    }

    private func searchWebArtists(_ query: String, offset: Int) async throws -> ArtistSearchPage {
        var url = URLComponents(string: "https://api.spotify.com/v1/search")
        let limit = min(10, 1000 - offset)
        guard offset >= 0, limit > 0 else { return ArtistSearchPage(artists: [], continuation: nil) }
        url?.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "type", value: "artist"),
                           URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "offset", value: String(offset))]
        guard let urlString = url?.url?.absoluteString else { throw URLError(.badURL) }
        let response = try await webApiGet(urlString)
        guard let artists = JsonSafe.dict(response["artists"]) else { throw URLError(.badServerResponse) }
        let nextURL = JsonSafe.string(artists["next"]).flatMap { URLComponents(string: $0) }
        let nextValue = nextURL?.queryItems?.first { $0.name == "offset" }?.value
        let next = nextValue.flatMap { Int($0) }
        let continuation = next.flatMap { $0 > offset && $0 < 1000 ? "web:\($0)" : nil }
        return ArtistSearchPage(artists: JsonSafe.dictArray(artists["items"]).compactMap(parseRestArtistCard),
                                continuation: continuation)
    }

    private func searchDesktopRaw(_ q: String, limit: Int, topResults: Int) async throws -> SearchResponse {
        let pf: [String: Any]?
        do { pf = try await desktopSearch(q, offset: 0, limit: limit, topResults: topResults) }
        catch {
            if SpotifyRequestCooldown.deadline(for: error) != nil { throw error }
            pf = nil
        }
        try Task.checkCancellation()
        if let s = JsonSafe.dict(JsonSafe.dict(pf?["data"])?["searchV2"]),
           ["tracksV2", "artists", "albumsV2", "playlists", "episodes", "episodesV2", "podcasts", "shows", "topResultsV2"].contains(where: { JsonSafe.dict(s[$0]) != nil }) {
            func track(_ item: [String: Any]) -> TrackItem? {
                let raw = JsonSafe.dict(item["data"]) ?? item
                let data = JsonSafe.dict(raw["track"]) ?? raw
                let uri = JsonSafe.string(item["uri"]) ?? JsonSafe.string(item["_uri"]) ?? JsonSafe.string(data["uri"])
                return parsePfTrack(data, uriHint: uri)
            }
            let top = SpotifySearchItems.items(s["topResultsV2"]).compactMap { parseSpotifyTopHit($0) }
            return SearchResponse(
                spotifyTop: top, query: q,
                tracks: SpotifySearchItems.items(s["tracksV2"]).compactMap(track),
                albums: SpotifySearchItems.items(s["albumsV2"]).compactMap { parsePfAlbumCard(JsonSafe.dict($0["data"]) ?? $0) },
                artists: SpotifySearchItems.items(s["artists"]).compactMap { parsePfArtistCard($0) },
                playlists: SpotifySearchItems.items(s["playlists"]).compactMap { parsePfPlaylistCard(JsonSafe.dict($0["data"]) ?? $0) },
                podcasts: SpotifyPodcastMatches.parse(s)
            )
        }

        let url = try podcastEndpoint("/v1/search", query: [
            .init(name: "q", value: q),
            .init(name: "type", value: "track,artist,album,playlist,show,episode"),
            .init(name: "limit", value: String(min(limit, 10))),
            .init(name: "market", value: "VN"),
            .init(name: "best_match", value: "true")
        ])
        let v = try await webApiGet(url.absoluteString)
        func albumCard(_ o: [String: Any]) -> CardItem? {
            guard let id = JsonSafe.string(o["id"]), let name = JsonSafe.string(o["name"]) else { return nil }
            let art = JsonSafe.dictArray(o["artists"]).compactMap { JsonSafe.string($0["name"]) }.joined(separator: ", ")
            let thumb = pickPfCoverSources(o["images"])
            return CardItem(title: name, subtitle: art.isEmpty ? "Album" : art, thumb: thumb, kind: "album", id: id)
        }
        func playlistCard(_ o: [String: Any]) -> CardItem? {
            guard let id = JsonSafe.string(o["id"]), let name = JsonSafe.string(o["name"]) else { return nil }
            let owner = JsonSafe.string(JsonSafe.dict(o["owner"])?["display_name"]) ?? "Spotify"
            let thumb = pickPfCoverSources(o["images"])
            return CardItem(title: name, subtitle: owner, thumb: thumb, kind: "playlist", id: id)
        }
        let top = SpotifySearchItems.items(v["best_match"]).compactMap { item -> SpotifySearchHit? in
            switch item["type"] as? String {
            case "track": return parseRestTrack(item).map(SpotifySearchHit.song)
            case "artist": return parseRestArtistCard(item).map(SpotifySearchHit.music)
            case "album": return albumCard(item).map(SpotifySearchHit.music)
            case "playlist": return playlistCard(item).map(SpotifySearchHit.music)
            case "show": return SpotifyPodcastPayload.show(item).map(SpotifySearchHit.show)
            case "episode": return SpotifyPodcastPayload.episode(item).map(SpotifySearchHit.episode)
            default: return nil
            }
        }
        return SearchResponse(
            spotifyTop: top, query: q,
            tracks: SpotifySearchItems.items(v["tracks"]).compactMap { parseRestTrack($0) },
            albums: SpotifySearchItems.items(v["albums"]).compactMap(albumCard),
            artists: SpotifySearchItems.items(v["artists"]).compactMap(parseRestArtistCard),
            playlists: SpotifySearchItems.items(v["playlists"]).compactMap(playlistCard),
            podcasts: SpotifyPodcastMatches.parse(v)
        )
    }

    var podcastCacheScope: String? {
        guard let spDc, !spDc.isEmpty else { return nil }
        return Data(SHA256.hash(data: Data(spDc.utf8))).base64EncodedString()
    }

    func podcastDiscovery(reusing cached: SpotifyPodcastFeed? = nil, previous: SpotifyPodcastFeed? = nil,
                          onHome: @MainActor @Sendable (SpotifyPodcastFeed) -> Void) async throws
        -> (feed: SpotifyPodcastFeed, publicFeed: SpotifyPodcastFeed?) {
        let publicClient = SpotifyPublicPodcasts(session: http)
        async let publicFeed: SpotifyPodcastFeed? = cached == nil ? (try? await publicClient.discovery()) : nil
        var home: SpotifyPodcastFeed?
        if isSignedIn {
            let response = try await homePayload(facet: "podcasts-chip")
            let recommendations = try SpotifyPodcastPayload.home(response)
            try Task.checkCancellation()
            guard !recommendations.episodes.isEmpty else { throw URLError(.resourceUnavailable) }
            // Publish before waiting for charts or individual preview requests.
            await onHome(recommendations)
            home = recommendations
        }
        let fetched = await publicFeed
        let publicResult = fetched ?? cached
        try Task.checkCancellation()
        if var home {
            let publicEpisodes = publicResult?.episodes ?? []
            let byID = Dictionary(publicEpisodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let reusable = cached == nil ? [] : (previous?.episodes ?? [])
            let prior = Dictionary(reusable.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let episodes = home.episodes
            var hydrated: [SpotifyPodcastEpisode] = []
            for start in stride(from: 0, to: episodes.count, by: 6) {
                try Task.checkCancellation()
                let batch = episodes[start..<min(start + 6, episodes.count)]
                hydrated += await withTaskGroup(of: (Int, SpotifyPodcastEpisode).self) { group in
                    for (index, episode) in batch.enumerated() {
                        group.addTask {
                            if episode.previewURL != nil { return (index, episode) }
                            if let known = prior[episode.id], known.title == episode.title,
                               known.show?.id == episode.show?.id, known.hasVideo || !episode.hasVideo {
                                return (index, known)
                            }
                            if let known = byID[episode.id], known.previewURL != nil { return (index, known) }
                            return (index, (try? await publicClient.episode(episode.id, show: episode.show)) ?? episode)
                        }
                    }
                    var results: [(Int, SpotifyPodcastEpisode)] = []
                    for await result in group { results.append(result) }
                    return results.sorted { $0.0 < $1.0 }.map { $0.1 }
                }
            }
            try Task.checkCancellation()
            var shown = Set(home.shows.map(\.id))
            home.shows += (publicResult?.shows ?? []).filter { shown.insert($0.id).inserted }
            var seen = Set(hydrated.map(\.id))
            home.episodes = hydrated + publicEpisodes.filter { seen.insert($0.id).inserted }
            home.recentEpisodes = publicResult?.recentEpisodes ?? []
            return (home, fetched)
        }
        if let publicResult { return (publicResult, fetched) }
        try Task.checkCancellation()
        do {
            let response = try await podcastSearch("podcast", types: "show,episode", offset: 0)
            let shows = try SpotifyPodcastPayload.page(JsonSafe.dict(response["shows"]), offset: 0) {
                SpotifyPodcastPayload.show($0)
            }
            let episodes = try? SpotifyPodcastPayload.page(JsonSafe.dict(response["episodes"]), offset: 0) {
                SpotifyPodcastPayload.episode($0)
            }
            return (SpotifyPodcastFeed(shows: shows.items, episodes: episodes?.items ?? []), nil)
        } catch {
            try Task.checkCancellation()
            let shows = try await searchWebPlayerPodcasts("podcast", offset: 0)
            return (SpotifyPodcastFeed(shows: shows.items, episodes: []), nil)
        }
    }

    func searchPodcastEpisodes(_ query: String) async throws -> [SpotifyPodcastEpisode] {
        try await catalog(.search, "episodes:" + query, age: 600, requests: episodeSearches,
                          usable: { !$0.isEmpty }) { [self] in
            let response = try await podcastSearch(query, types: "episode", offset: 0)
            return SpotifyPodcastMatches.parse(response).episodes
        }
    }

    func searchPodcastShows(_ query: String, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        try await catalog(.search, "shows:\(offset):\(query)", age: 600, requests: showSearches,
                          usable: { !$0.items.isEmpty }) { [self] in
            try await fetchShowSearch(query, offset: offset)
        }
    }

    private func fetchShowSearch(_ query: String, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        if offset == 0, let id = SpotifyPublicPodcasts.showID(from: query) {
            let reference = SpotifyPodcastShow(id: id, title: "", publisher: "", artwork: nil)
            return SpotifyPodcastPage(items: [try await podcastShow(reference)], nextOffset: nil)
        }
        do {
            let page = try await searchWebPlayerPodcasts(query, offset: offset)
            if !page.items.isEmpty || page.nextOffset != nil || offset > 0 { return page }
        } catch {
            try Task.checkCancellation()
            if SpotifyRequestCooldown.deadline(for: error) != nil { throw error }
        }
        return try await searchPublicWebAPIPodcasts(query, offset: offset)
    }

    private func searchPublicWebAPIPodcasts(_ query: String, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        let response = try await podcastSearch(query, types: "show", offset: offset)
        return try SpotifyPodcastPayload.page(JsonSafe.dict(response["shows"]), offset: offset) {
            SpotifyPodcastPayload.show($0)
        }
    }

    private func searchWebPlayerPodcasts(_ query: String, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        let limit = 10
        let response = try await pathfinder("searchPodcasts", variables: [
            "searchTerm": query,
            "offset": offset,
            "limit": limit,
            "includeAudiobooks": false
        ])
        return try SpotifyPodcastPayload.searchShows(response, offset: offset, limit: limit)
    }

    private func publicShow(_ show: SpotifyPodcastShow) async throws -> SpotifyPublicPodcasts.ShowPage {
        try await catalog(.podcasts, "public:\(show.id)", age: 3600, requests: publicShows,
                          usable: { !$0.episodes.isEmpty }) { [self] in
            try await SpotifyPublicPodcasts(session: http).showPage(show)
        }
    }

    func podcastShow(_ show: SpotifyPodcastShow) async throws -> SpotifyPodcastShow {
        try await catalog(.podcasts, "show:\(show.id)", age: 21600, requests: shows,
                          usable: { !$0.title.isEmpty }) { [self] in
            try await fetchShow(show)
        }
    }

    private func fetchShow(_ show: SpotifyPodcastShow) async throws -> SpotifyPodcastShow {
        guard let id = SpotifyPodcastPayload.id(show.id, type: "show") else { throw URLError(.badURL) }
        do { return try await publicShow(show).show }
        catch {
            if SpotifyRequestCooldown.deadline(for: error) != nil { throw error }
        }
        try Task.checkCancellation()
        let url = try podcastEndpoint("/v1/shows/\(id)", query: [
            .init(name: "market", value: Locale.current.region?.identifier ?? "VN")
        ])
        do {
            let response = try await webApiGet(url.absoluteString)
            guard let details = SpotifyPodcastPayload.show(response) else { throw URLError(.badServerResponse) }
            return details
        } catch {
            try Task.checkCancellation()
            if SpotifyRequestCooldown.deadline(for: error) != nil { throw error }
            let response = try await pathfinder("queryShowMetadataV2", variables: [
                "uri": "spotify:show:\(id)",
                "includeContentCapabilityTrait": false,
                "includeEpisodeContentRatingsV2": false
            ])
            guard let data = JsonSafe.dict(JsonSafe.dict(response["data"])?["podcastUnionV2"]),
                  let details = SpotifyPodcastPayload.show(data, uri: "spotify:show:\(id)") else {
                throw URLError(.badServerResponse)
            }
            return details
        }
    }

    private func podcastSearch(_ query: String, types: String, offset: Int) async throws -> [String: Any] {
        let market = Locale.current.region?.identifier ?? "VN"
        return try await webApiGet(podcastEndpoint("/v1/search", query: [
            .init(name: "q", value: query), .init(name: "type", value: types),
            .init(name: "market", value: market), .init(name: "limit", value: "10"),
            .init(name: "offset", value: String(offset))
        ]).absoluteString)
    }

    func followedPodcasts() async throws -> [SpotifyPodcastShow] {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        do {
            return try await loadFollowedPodcasts { offset in
                let url = try self.podcastEndpoint("/v1/me/shows", query: [
                    .init(name: "limit", value: "50"), .init(name: "offset", value: String(offset))
                ])
                let data = try await self.webApiRequest(url, forAccount: account)
                guard let response = JsonSafe.parseObject(data) else { throw URLError(.badServerResponse) }
                return try SpotifyPodcastPayload.page(response, offset: offset) { row in
                    JsonSafe.dict(row["show"]).flatMap { SpotifyPodcastPayload.show($0) }
                }
            }
        } catch {
            try Task.checkCancellation()
            guard spDc == account else { throw URLError(.userAuthenticationRequired) }
            return try await loadFollowedPodcasts { offset in
                var variables = self.libraryVariables(filter: "Podcasts & Shows", offset: offset)
                variables["features"] = ["LIKED_SONGS", "YOUR_EPISODES_V2"]
                let response = try await self.pathfinder("libraryV3", variables: variables, forAccount: account)
                return try SpotifyPodcastPayload.followedShows(response, offset: offset)
            }
        }
    }

    private func loadFollowedPodcasts(
        _ fetchPage: (Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow>
    ) async throws -> [SpotifyPodcastShow] {
        var shows: [SpotifyPodcastShow] = []
        var ids = Set<String>()
        var offset: Int? = 0
        while let current = offset {
            try Task.checkCancellation()
            let page = try await fetchPage(current)
            shows.append(contentsOf: page.items.filter { ids.insert($0.id).inserted })
            offset = page.nextOffset
        }
        return shows
    }

    func latestPodcastEpisodes(for shows: [SpotifyPodcastShow]) async throws -> [SpotifyPodcastEpisode] {
        guard !shows.isEmpty else { return [] }
        let followed = Set(shows.map(\.id))
        let response: [String: Any]?
        do { response = try await homePayload(facet: "podcasts-following-chip") }
        catch {
            try Task.checkCancellation()
            if SpotifyRequestCooldown.deadline(for: error) != nil {
                var cached: [SpotifyPodcastEpisode] = []
                for show in shows.prefix(6) {
                    let rows = await cachedEpisodes(for: show, age: 7 * 86400)
                    cached.append(contentsOf: rows.prefix(3))
                }
                guard !cached.isEmpty else { throw error }
                return cached.sorted { $0.releaseDate > $1.releaseDate }
            }
            response = nil
        }
        if let response,
           let feed = try? SpotifyPodcastPayload.home(response) {
            let episodes = feed.episodes.filter { episode in
                episode.show.map { followed.contains($0.id) } ?? false
            }
            if !episodes.isEmpty { return episodes.sorted { $0.releaseDate > $1.releaseDate } }
        }
        try Task.checkCancellation()
        var episodes: [SpotifyPodcastEpisode] = []
        var hadResponse = false
        try await withThrowingTaskGroup(of: (Int, [SpotifyPodcastEpisode]?).self) { group in
            var pending = shows.prefix(6).enumerated().makeIterator()
            func schedule(_ index: Int, _ show: SpotifyPodcastShow) {
                group.addTask(priority: .utility) {
                    let items = try? await SpotifyRequestCooldown.$intent.withValue(.background) {
                        try await self.podcastEpisodes(for: show, limit: 3, offset: 0).items
                    }
                    return (index, items)
                }
            }
            for _ in 0..<2 {
                if let (index, show) = pending.next() { schedule(index, show) }
            }
            var received: [(Int, [SpotifyPodcastEpisode])] = []
            while let (index, items) = try await group.next() {
                try Task.checkCancellation()
                if let items { received.append((index, items)) }
                if let (next, show) = pending.next() { schedule(next, show) }
            }
            try Task.checkCancellation()
            hadResponse = !received.isEmpty
            episodes = received.sorted { $0.0 < $1.0 }.flatMap { $0.1 }
        }
        guard hadResponse else { throw URLError(.badServerResponse) }
        return episodes.sorted { $0.releaseDate > $1.releaseDate }
    }

    func cachedEpisodes(for show: SpotifyPodcastShow, age: TimeInterval = 21600) async -> [SpotifyPodcastEpisode] {
        let session = credentials()
        let cache = SpotifyCatalogCache.shared
        let revision = await cache.revision(.podcasts)
        let pageKey = catalogKey("public:\(show.id)", cookie: session.cookie)
        var items = await cache.read(SpotifyPublicPodcasts.ShowPage.self, group: .podcasts,
                                     key: pageKey, age: age)?.episodes ?? []
        for size in [20, 3] where items.count < size {
            let key = catalogKey("episodes:\(show.id):\(size):0", cookie: session.cookie)
            if let page = await cache.read(SpotifyPodcastPage<SpotifyPodcastEpisode>.self,
                                           group: .podcasts, key: key, age: age), page.items.count > items.count {
                items = page.items
            }
        }
        guard revision == (await cache.revision(.podcasts)), session.generation == credentials().generation,
              !Task.isCancelled else { return [] }
        return items.filter { $0.show?.id == show.id }
    }

    func podcastEpisodes(for show: SpotifyPodcastShow, limit: Int = 20, offset: Int) async throws
        -> SpotifyPodcastPage<SpotifyPodcastEpisode> {
        guard limit > 0, offset >= 0, SpotifyPodcastPayload.id(show.id, type: "show") != nil else {
            throw URLError(.badURL)
        }
        let session = credentials()
        let cache = SpotifyCatalogCache.shared
        let revision = await cache.revision(.podcasts)
        let resource = "episodes:\(show.id):\(limit):\(offset)"
        func cached(_ size: Int, age: TimeInterval) async -> SpotifyPodcastPage<SpotifyPodcastEpisode>? {
            let key = catalogKey("episodes:\(show.id):\(size):\(offset)", cookie: session.cookie)
            return await cache.read(SpotifyPodcastPage<SpotifyPodcastEpisode>.self, group: .podcasts, key: key, age: age)
        }
        func validate() async throws {
            try Task.checkCancellation()
            guard revision == (await cache.revision(.podcasts)), credentials().generation == session.generation else {
                throw CancellationError()
            }
        }
        if limit < 20, let page = await cached(20, age: 21600) {
            try await validate()
            return page.prefixPage(limit, offset: offset)
        }
        if offset == 0, let page = await cache.read(SpotifyPublicPodcasts.ShowPage.self, group: .podcasts,
            key: catalogKey("public:\(show.id)", cookie: session.cookie), age: 3600),
           await cached(limit, age: 21600) == nil,
           let local = SpotifyPodcastPage<SpotifyPodcastEpisode>.cachedPrefix(
               ids: page.episodeIDs, rows: page.episodes.filter { $0.show?.id == show.id },
               id: \.id, total: page.show.totalEpisodes, limit: limit) {
            try await validate()
            return local
        }
        do {
            try await validate()
            return try await catalog(.podcasts, resource, age: 21600, requests: episodes,
                                     usable: { !$0.items.isEmpty }) { [self] in
                try await fetchEpisodes(for: show, limit: limit, offset: offset)
            }
        } catch {
            try await validate()
            guard !(error is CancellationError) else { throw error }
            for size in Set([limit, 20, 3]).sorted(by: >) {
                if let page = await cached(size, age: 7 * 86400), !page.items.isEmpty {
                    try await validate()
                    return page.prefixPage(limit, offset: offset)
                }
            }
            guard offset == 0 else { throw error }
            if let stale = await cache.read(SpotifyPublicPodcasts.ShowPage.self, group: .podcasts,
                key: catalogKey("public:\(show.id)", cookie: session.cookie), age: 7 * 86400), !stale.episodes.isEmpty {
                try await validate()
                return SpotifyPodcastPage(items: Array(stale.episodes.prefix(limit)), nextOffset: 0)
            }
            guard !SpotifyRequestCooldown.requiresLocalOnly(after: error) else { throw error }
            let snapshot = try? await publicShow(show)
            try await validate()
            if let snapshot, !snapshot.episodeIDs.isEmpty {
                return try await SpotifyPublicPodcasts(session: http).episodes(from: snapshot, limit: limit, offset: offset)
            }
            throw error
        }
    }

    private func fetchEpisodes(for show: SpotifyPodcastShow, limit: Int, offset: Int) async throws
        -> SpotifyPodcastPage<SpotifyPodcastEpisode> {
        guard let id = SpotifyPodcastPayload.id(show.id, type: "show") else { throw URLError(.badURL) }
        let market = Locale.current.region?.identifier ?? "VN"
        let url = try podcastEndpoint("/v1/shows/\(id)/episodes", query: [
            .init(name: "limit", value: String(limit)), .init(name: "offset", value: String(offset)),
            .init(name: "market", value: market)
        ])
        do {
            let response = try await webApiGet(url.absoluteString)
            let page = try SpotifyPodcastPayload.page(response, offset: offset) {
                SpotifyPodcastPayload.episode($0, show: show)
            }
            guard !page.items.isEmpty || (page.nextOffset == nil && show.totalEpisodes == 0
                && JsonSafe.int(response["total"]) == 0) else {
                throw URLError(.cannotParseResponse)
            }
            return page
        } catch {
            try Task.checkCancellation()
            if SpotifyRequestCooldown.requiresLocalOnly(after: error) { throw error }
            do {
                let response = try await pathfinder("queryPodcastEpisodes", variables: [
                    "uri": "spotify:show:\(id)", "offset": offset, "limit": limit,
                    "includeEpisodeContentRatingsV2": true
                ])
                let page = try SpotifyPodcastPayload.showEpisodes(response, show: show, offset: offset, limit: limit)
                guard !page.items.isEmpty || (page.nextOffset == nil && show.totalEpisodes == 0) else {
                    throw URLError(.cannotParseResponse)
                }
                return page
            } catch {
                try Task.checkCancellation()
                if SpotifyRequestCooldown.requiresLocalOnly(after: error) { throw error }
                guard offset > 0 else { throw error }
                let snapshot = try await publicShow(show)
                return try await SpotifyPublicPodcasts(session: http).episodes(from: snapshot, limit: limit, offset: offset)
            }
        }
    }

    func podcastPreview(_ episode: SpotifyPodcastEpisode) async throws -> SpotifyPodcastEpisode {
        try await previews.result(query: episode.id, generation: credentials().generation) { [http] in
            try await SpotifyRequestCooldown.$intent.withValue(.background) {
                try await SpotifyPublicPodcasts(session: http).episode(episode.id, show: episode.show)
            }
        }
    }

    func fetchTrackLyrics(trackId: String, durationMs: Int64) async -> LyricsResponse? {
        guard isSignedIn,
              let cleanId = SpotifyPodcastPayload.id(trackId, type: "track"),
              let url = URL(string: "https://spclient.wg.spotify.com/color-lyrics/v2/track/\(cleanId)?format=json&vocalRemoval=false&market=from_token") else {
            return nil
        }
        guard let data = try? await SpotifyRequestCooldown.$intent.withValue(.background, operation: {
            try await webApiRequest(url)
        }),
              let root = JsonSafe.parseObject(data),
              let lyricsObj = JsonSafe.dict(root["lyrics"]) else {
            return nil
        }
        let syncType = (JsonSafe.string(lyricsObj["syncType"]) ?? "").uppercased()
        let rawLines = JsonSafe.dictArray(lyricsObj["lines"])
        guard !rawLines.isEmpty else { return nil }

        var parsed: [LyricLine] = []
        var plainLines: [String] = []
        for entry in rawLines {
            let text = (JsonSafe.string(entry["words"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != "♪", text != "♫" else { continue }
            plainLines.append(text)
            let startMs = JsonSafe.int64(entry["startTimeMs"]) ?? 0
            let endMs = JsonSafe.int64(entry["endTimeMs"]) ?? 0
            parsed.append(LyricLine(startMs: max(0, startMs), endMs: endMs > startMs ? endMs : 0, text: text))
        }
        guard !plainLines.isEmpty else { return nil }
        let plain = plainLines.joined(separator: "\n")
        if syncType == "LINE_SYNCED" || parsed.contains(where: { $0.startMs > 0 }) {
            let finalized = LyricsParser.finalizeLines(parsed, songDurMs: durationMs)
            if !finalized.isEmpty {
                return LyricsResponse(lines: finalized, plain: plain, source: "Spotify", isWordSynced: false)
            }
        }
        return LyricsResponse(plain: plain, source: "Spotify")
    }

    func podcastTranscript(for episodeID: String, durationMs: Int = 0,
                           markEstimatedTiming: Bool = false) async throws -> [PodcastPreviewCue] {
        try await transcripts.result(query: "\(episodeID):\(durationMs):\(markEstimatedTiming)",
                                     generation: credentials().generation) { [self] in
            try await fetchTranscript(episodeID, durationMs: durationMs, markEstimatedTiming: markEstimatedTiming)
        }
    }

    private func fetchTranscript(_ episodeID: String, durationMs: Int, markEstimatedTiming: Bool) async throws -> [PodcastPreviewCue] {
        guard let id = SpotifyPodcastPayload.id(episodeID, type: "episode") else { throw URLError(.badURL) }

        let candidates = [
            URL(string: "https://spclient.wg.spotify.com/transcript-read-along/v2/episode/\(id)?format=json"),
            URL(string: "https://spclient.wg.spotify.com/transcript-read-along/v2/episode/\(id)")
        ].compactMap { $0 }

        var lastError: Error?
        var sawNotFound = false

        for url in candidates {
            try Task.checkCancellation()
            do {
                let data = try await SpotifyRequestCooldown.$intent.withValue(.background) {
                    try await webApiRequest(url)
                }
                let cues = try await resolveTranscriptPayload(data: data, durationMs: durationMs,
                                                              markEstimatedTiming: markEstimatedTiming)
                if !cues.isEmpty { return cues }
                if data.isEmpty { sawNotFound = true }
            } catch let error as NSError where error.domain == "SpotifyEngine" && error.code == 404 {
                sawNotFound = true
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }

        // Fallback: Spotify Web Player Pathfinder `getEpisodeOrChapter` exposes CDN transcript URLs
        // (e.g. episode-transcripts.spotifycdn.com) even when spclient read-along returns HTTP 500.
        if let pf = try? await SpotifyRequestCooldown.$intent.withValue(.background, operation: {
            try await pathfinder("getEpisodeOrChapter", variables: ["uri": "spotify:episode:\(id)"])
        }), JsonSafe.dict(pf["data"]) != nil {
            let urls = Self.transcriptURLs(in: pf)
            if urls.isEmpty {
                // Spotify responded cleanly and confirmed this episode has no read-along transcript.
                return []
            }
            var cdnError: Error?
            for url in urls.prefix(4) {
                try Task.checkCancellation()
                do {
                    let nested = try await fetchTranscriptData(url)
                    let result = Self.parsePodcastTranscript(data: nested, durationMs: durationMs,
                                                             markEstimatedTiming: markEstimatedTiming)
                    if !result.isEmpty { return result }
                } catch {
                    try Task.checkCancellation()
                    if cdnError == nil || SpotifyRequestCooldown.deadline(for: error) != nil { cdnError = error }
                }
            }
            if let cdnError { throw cdnError }
            return []
        }

        if let lastError { throw lastError }
        if sawNotFound { return [] }
        return []
    }

    private func resolveTranscriptPayload(data: Data, durationMs: Int,
                                          markEstimatedTiming: Bool) async throws -> [PodcastPreviewCue] {
        let cues = Self.parsePodcastTranscript(data: data, durationMs: durationMs,
                                               markEstimatedTiming: markEstimatedTiming)
        if !cues.isEmpty || data.isEmpty { return cues }
        if let obj = JsonSafe.parseObject(data) {
            var failure: Error?
            for url in Self.transcriptURLs(in: obj).prefix(4) {
                try Task.checkCancellation()
                let nested: Data
                do { nested = try await fetchTranscriptData(url) }
                catch {
                    try Task.checkCancellation()
                    if failure == nil || SpotifyRequestCooldown.deadline(for: error) != nil { failure = error }
                    continue
                }
                let result = Self.parsePodcastTranscript(data: nested, durationMs: durationMs,
                                                         markEstimatedTiming: markEstimatedTiming)
                if !result.isEmpty { return result }
            }
            if let failure { throw failure }
        }
        throw URLError(.cannotParseResponse)
    }

    private func fetchTranscriptData(_ url: URL) async throws -> Data {
        if url.scheme == "https", url.host == "spclient.wg.spotify.com" {
            return try await webApiRequest(url)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await spotifyResponse(for: req)
        guard let code = (resp as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard (200...299).contains(code) else { throw NSError(domain: "SpotifyEngine", code: code) }
        return data
    }

    static func parsePodcastTranscript(data: Data, durationMs: Int = 0, markEstimatedTiming: Bool = false) -> [PodcastPreviewCue] {
        if let root = JsonSafe.parseObject(data) {
            let payload = JsonSafe.dict(root["data"]) ?? root
            let object = JsonSafe.dict(payload["transcript"]) ?? payload
            var rawEntries: [(start: Double, end: Double?, text: String, unknownStart: Bool)] = []
            for segment in JsonSafe.dictArray(object["segments"]) {
                let startMs = JsonSafe.double(segment["startMs"] ?? segment["startTimeMs"] ?? segment["start_ms"])
                let endMs = JsonSafe.double(segment["endMs"] ?? segment["endTimeMs"] ?? segment["end_ms"])
                let start = startMs.map { $0 / 1000 } ?? JsonSafe.double(segment["startTime"] ?? segment["start"])
                let end = endMs.map { $0 / 1000 } ?? JsonSafe.double(segment["endTime"] ?? segment["end"])
                guard let start, start.isFinite, start >= 0, start * 1000 < Double(Int64.max),
                      let text = JsonSafe.string(segment["body"] ?? segment["text"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { continue }
                if let end, !end.isFinite || end <= start || end * 1000 >= Double(Int64.max) { continue }
                rawEntries.append((start, end, text, false))
            }
            let sections = JsonSafe.dictArray(object["section"]) + JsonSafe.dictArray(object["sections"])
            for sec in (rawEntries.isEmpty ? sections : []) {
                let textObj = JsonSafe.dict(sec["text"])
                let sentence = JsonSafe.dict(textObj?["sentence"] ?? sec["sentence"])
                let sectionStart = JsonSafe.int64(sec["startMs"]) ?? JsonSafe.int64(sec["start_ms"])
                    ?? JsonSafe.int64(sec["startTimeMs"])
                let sentenceStart = JsonSafe.int64(sentence?["startMs"] ?? sentence?["startTimeMs"] ?? sentence?["start_ms"])
                let providedStart = sentenceStart == 0 ? sectionStart ?? 0 : sentenceStart ?? sectionStart
                guard let startMs = providedStart ?? (sentence != nil && rawEntries.isEmpty ? 0 : nil),
                      startMs >= 0 else { continue }
                let titleObj = JsonSafe.dict(sec["title"])
                let fallbackObj = JsonSafe.dict(sec["fallback"])
                let text = JsonSafe.string(sentence?["text"])
                    ?? JsonSafe.string(textObj?["text"])
                    ?? JsonSafe.string(sec["text"])
                    ?? JsonSafe.string(titleObj?["text"])
                    ?? JsonSafe.string(fallbackObj?["text"])
                    ?? ""
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let sentenceEnd = JsonSafe.int64(sentence?["endMs"] ?? sentence?["endTimeMs"] ?? sentence?["end_ms"])
                let endMs = sentenceEnd ?? JsonSafe.int64(sec["endMs"] ?? sec["end_ms"] ?? sec["endTimeMs"])
                rawEntries.append((Double(startMs) / 1_000, endMs.map { Double($0) / 1_000 }, clean, providedStart == nil))
            }

            if rawEntries.isEmpty {
                let lines = JsonSafe.dictArray(object["lines"]) + JsonSafe.dictArray(object["cues"])
                for line in lines {
                    let ms = JsonSafe.double(line["startTimeMs"] ?? line["startMs"] ?? line["start_ms"])
                    let start = ms.map { $0 / 1000 } ?? JsonSafe.double(line["start"] ?? line["startTime"])
                    let words = (JsonSafe.string(line["words"]) ?? JsonSafe.string(line["text"]) ?? JsonSafe.string(line["body"]) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let start, start.isFinite, start >= 0, start * 1000 < Double(Int64.max), !words.isEmpty else { continue }
                    let endMs = JsonSafe.double(line["endTimeMs"] ?? line["endMs"] ?? line["end_ms"])
                    let end = endMs.map { $0 / 1000 } ?? JsonSafe.double(line["end"] ?? line["endTime"])
                    rawEntries.append((start, end.flatMap { $0.isFinite && $0 * 1000 < Double(Int64.max) ? $0 : nil }, words, false))
                }
            }

            if !rawEntries.isEmpty {
                rawEntries.sort { $0.start < $1.start }
                let totalSec = durationMs > 0 ? Double(durationMs) / 1_000 : 0
                return rawEntries.enumerated().map { idx, item in
                    let nextStart = idx + 1 < rawEntries.count ? rawEntries[idx + 1].start : max(totalSec, item.start + 4.0)
                    let reportedEnd = item.end.flatMap { $0 > item.start ? $0 : nil }
                    let end = reportedEnd ?? max(nextStart, item.start + 1.0)
                    return PodcastPreviewCue(start: item.start, end: end, text: item.text,
                                             startIsEstimated: markEstimatedTiming && item.unknownStart ? true : nil,
                                             endIsEstimated: markEstimatedTiming && reportedEnd == nil ? true : nil)
                }
            }
        }

        if let text = String(data: data, encoding: .utf8), text.contains("-->") {
            return parseWebVTT(text)
        }
        return []
    }

    static func transcriptURLs(in object: [String: Any]) -> [URL] {
        var urls: [URL] = []
        func collect(_ item: [String: Any], depth: Int) {
            guard depth < 6, urls.count < 4 else { return }
            for key in ["transcriptUrl", "transcript_url", "cdnUrl", "url", "uri"] {
                if let raw = JsonSafe.string(item[key]), let url = URL(string: raw), url.scheme == "https",
                   url.host != nil, url.user == nil, url.password == nil, !urls.contains(url) { urls.append(url) }
            }
            for key in ["data", "episodeUnionV2", "episode", "readAlong", "transcript", "transcripts", "items", "variants", "subtitles", "captions"] {
                if let child = JsonSafe.dict(item[key]) { collect(child, depth: depth + 1) }
                for child in JsonSafe.dictArray(item[key]) { collect(child, depth: depth + 1) }
            }
        }
        collect(object, depth: 0)
        return urls
    }

    private static func parseWebVTT(_ raw: String) -> [PodcastPreviewCue] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var cues: [PodcastPreviewCue] = []
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.contains("-->") {
                let parts = line.components(separatedBy: "-->")
                if parts.count >= 2,
                   let start = parseVttTimestamp(parts[0]),
                   let endToken = parts[1].split(whereSeparator: { $0.isWhitespace }).first,
                   let end = parseVttTimestamp(String(endToken)) {
                    i += 1
                    var body: [String] = []
                    while i < lines.count {
                        let next = lines[i].trimmingCharacters(in: .whitespaces)
                        if next.isEmpty { break }
                        body.append(next.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression))
                        i += 1
                    }
                    let joined = body.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty, start >= 0, end > start, end * 1000 < Double(Int64.max) {
                        cues.append(PodcastPreviewCue(start: start, end: end, text: joined))
                    }
                    continue
                }
            }
            i += 1
        }
        return cues
    }

    private static func parseVttTimestamp(_ raw: String) -> Double? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        }
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60 + s
        }
        return nil
    }

    func setPodcastLibrary(_ ids: [String], type: String, saved: Bool) async throws {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let normalizedIDs = ids.compactMap { SpotifyPodcastPayload.id($0, type: type) }
        guard ["show", "episode"].contains(type), normalizedIDs.count == ids.count, !ids.isEmpty, ids.count <= 40 else {
            throw URLError(.badURL)
        }
        if type == "show" {
            let follow = SpotifyPodcastFollowRequest(ids: normalizedIDs, following: saved)
            do {
                try await setLibraryFromWebPlayer(follow.uris, saved: saved, account: account)
                return
            } catch where shouldFallbackFromWebPlayer(error) {
                try Task.checkCancellation()
            }
            try await follow.send { path, query, method in
                let url = try self.podcastEndpoint(path, query: query)
                _ = try await self.webApiRequest(url, method: method, forAccount: account)
            } webPlayer: {
                throw URLError(.badServerResponse)
            }
            return
        }
        let uris = normalizedIDs.map { "spotify:episode:\($0)" }
        do {
            try await setLibraryFromWebPlayer(uris, saved: saved, account: account)
            return
        } catch where shouldFallbackFromWebPlayer(error) {
            try Task.checkCancellation()
        }
        let url = try podcastEndpoint("/v1/me/library", query: [.init(name: "uris", value: uris.joined(separator: ","))])
        _ = try await webApiRequest(url, method: saved ? "PUT" : "DELETE", forAccount: account)
    }

    private func shouldFallbackFromWebPlayer(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError, urlError.code == .userAuthenticationRequired { return false }
        let nsError = error as NSError
        if nsError.domain == "SpotifyEngine" && nsError.code == 401 { return false }
        return true
    }

    private func setLibraryFromWebPlayer(_ uris: [String], saved: Bool, account: String) async throws {
        let operation = saved ? "addToLibrary" : "removeFromLibrary"
        let response = try await pathfinder(operation, variables: ["libraryItemUris": uris], forAccount: account)
        guard response["errors"] == nil, JsonSafe.dict(response["data"]) != nil else {
            throw URLError(.badServerResponse)
        }
    }

    func setArtistFollowing(_ id: String, following: Bool) async throws {
        guard let id = SpotifyPodcastPayload.id(id, type: "artist") else { throw URLError(.badURL) }
        try await updateLibraryItem("spotify:artist:\(id)", saved: following, legacyPath: "/v1/me/following",
                                    legacyQuery: [.init(name: "type", value: "artist"), .init(name: "ids", value: id)])
    }

    func currentSpotifyUserID() async throws -> String {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let data = try await webApiRequest(podcastEndpoint("/v1/me", query: []), forAccount: account)
        guard spDc == account, let id = SpotifyPlaylistPayload.userID(JsonSafe.parseObject(data)) else {
            throw URLError(.badServerResponse)
        }
        return id
    }

    func setPlaylistSaved(_ rawID: String, saved: Bool) async throws {
        guard let id = SpotifyPodcastPayload.id(rawID, type: "playlist") else { throw URLError(.badURL) }
        try await updateLibraryItem("spotify:playlist:\(id)", saved: saved, legacyPath: "/v1/playlists/\(id)/followers",
                                    legacyQuery: [])
    }

    private func updateLibraryItem(_ uri: String, saved: Bool, legacyPath: String, legacyQuery: [URLQueryItem]) async throws {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        do {
            try await setLibraryFromWebPlayer([uri], saved: saved, account: account)
            return
        } catch where shouldFallbackFromWebPlayer(error) {
            try Task.checkCancellation()
        }
        let method = saved ? "PUT" : "DELETE"
        let url = try podcastEndpoint("/v1/me/library", query: [.init(name: "uris", value: uri)])
        do {
            _ = try await webApiRequest(url, method: method, forAccount: account)
        } catch where SpotifyPodcastFollowRequest.canFallback(from: error) {
            try Task.checkCancellation()
            let legacyURL = try podcastEndpoint(legacyPath, query: legacyQuery)
            _ = try await webApiRequest(legacyURL, method: method, forAccount: account)
        }
    }

    func savedPodcastEpisodeIDs(_ ids: [String]) async throws -> Set<String> {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard !ids.isEmpty, ids.count <= 40,
              ids.allSatisfy({ SpotifyPodcastPayload.id($0, type: "episode") == $0 }) else { throw URLError(.badURL) }
        let uris = ids.map { "spotify:episode:\($0)" }.joined(separator: ",")
        let url = try podcastEndpoint("/v1/me/library/contains", query: [.init(name: "uris", value: uris)])
        let data = try await webApiRequest(url, forAccount: account)
        let statuses = try JSONDecoder().decode([Bool].self, from: data)
        guard statuses.count == ids.count else { throw URLError(.badServerResponse) }
        return Set(zip(ids, statuses).compactMap { id, saved in saved ? id : nil })
    }

    private func podcastEndpoint(_ path: String, query: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.spotify.com"
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }

    func followedArtists() async throws -> [CardItem] {
        guard isSignedIn else { throw URLError(.userAuthenticationRequired) }
        do {
            return try await followedArtistsFromWebPlayer()
        } catch where shouldFallbackFromWebPlayer(error) {
            try Task.checkCancellation()
        }
        var url = URLComponents(string: "https://api.spotify.com/v1/me/following")!
        let query = [URLQueryItem(name: "type", value: "artist"), URLQueryItem(name: "limit", value: "50")]
        var cursor: String?
        var cursors = Set<String>()
        var ids = Set<String>()
        var artists: [CardItem] = []
        repeat {
            try Task.checkCancellation()
            url.queryItems = query + (cursor.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
            guard let requestURL = url.url else { throw URLError(.badURL) }
            let response = try await webApiGet(requestURL.absoluteString)
            let page = try parseFollowedArtistsPage(response)
            artists.append(contentsOf: page.artists.filter { ids.insert($0.id).inserted })
            cursor = page.continuation
            if let cursor, !cursors.insert(cursor).inserted { throw URLError(.badServerResponse) }
        } while cursor != nil
        return artists
    }

    func parseFollowedArtistsPage(_ response: [String: Any]) throws -> ArtistSearchPage {
        guard let artists = JsonSafe.dict(response["artists"]),
              let items = JsonSafe.array(artists["items"]) else { throw URLError(.badServerResponse) }
        var cursor: String?
        if let next = JsonSafe.string(artists["next"]), !next.isEmpty {
            let query = URLComponents(string: next)?.queryItems
            cursor = query?.first { $0.name == "after" }?.value
                ?? JsonSafe.string(JsonSafe.dict(artists["cursors"])?["after"])
            guard let cursor, !cursor.isEmpty else { throw URLError(.badServerResponse) }
        }
        return ArtistSearchPage(artists: items.compactMap { JsonSafe.dict($0) }.compactMap(parseRestArtistCard),
                                continuation: cursor)
    }

    private func followedArtistsFromWebPlayer() async throws -> [CardItem] {
        var offset = 0
        var ids = Set<String>()
        var artists: [CardItem] = []
        while true {
            try Task.checkCancellation()
            let response = try await pathfinder("libraryV3", variables: libraryVariables(filter: "Artists", offset: offset))
            let library = JsonSafe.dict(JsonSafe.dict(response["data"])?["me"])?["libraryV3"]
            guard response["errors"] == nil, let page = JsonSafe.dict(library),
                  let items = JsonSafe.array(page["items"]), let total = JsonSafe.int(page["totalCount"]) else {
                throw URLError(.badServerResponse)
            }
            let cards = items.compactMap { parsePfArtistCard(JsonSafe.dict($0)) }
            artists.append(contentsOf: cards.filter { ids.insert($0.id).inserted })
            offset += items.count
            if offset >= total { return artists }
            guard !items.isEmpty else { throw URLError(.badServerResponse) }
        }
    }

    private func libraryVariables(filter: String, offset: Int = 0) -> [String: Any] {
        [
            "filters": [filter],
            "order": NSNull(),
            "textFilter": "",
            "features": ["LIKED_SONGS", "YOUR_EPISODES"],
            "limit": 50,
            "offset": offset,
            "flatten": false,
            "expandedFolders": [],
            "folderUri": NSNull(),
            "includeFoldersWhenFlattening": true
        ]
    }

    func library() async -> SpotifyLibraryResponse {
        guard isSignedIn else { return SpotifyLibraryResponse() }
        async let liked = libraryLikedTracks()
        async let playlists = libraryPlaylists()
        let ((total, tracks), cards) = await (liked, playlists)
        return SpotifyLibraryResponse(likedTotal: max(total, tracks.count), likedTracks: tracks, playlists: cards)
    }

    private func libraryLikedTracks() async -> (Int, [TrackItem]) {
        var likedTotal = 0
        var likedTracks: [TrackItem] = []

        if let likedPf = try? await pathfinder("fetchLibraryTracks", variables: ["offset": 0, "limit": 50]),
           let tracksNode = JsonSafe.dict(
            JsonSafe.dict(
                JsonSafe.dict(JsonSafe.dict(likedPf["data"])?["me"])?["library"]
            )?["tracks"]
           ) {
            likedTotal = JsonSafe.int(tracksNode["totalCount"]) ?? 0
            for item in JsonSafe.dictArray(tracksNode["items"]) {
                guard let tWrap = JsonSafe.dict(item["track"]) else { continue }
                let uri = JsonSafe.string(tWrap["_uri"]) ?? JsonSafe.string(tWrap["uri"])
                if let tr = parsePfTrack(JsonSafe.dict(tWrap["data"]), uriHint: uri) {
                    likedTracks.append(tr)
                }
            }
        }
        if likedTracks.isEmpty,
           let page = try? await webApiGet("https://api.spotify.com/v1/me/tracks?limit=50") {
            likedTotal = JsonSafe.int(page["total"]) ?? 0
            for item in JsonSafe.dictArray(page["items"]) {
                if let tr = parseRestTrack(JsonSafe.dict(item["track"])) {
                    likedTracks.append(tr)
                }
            }
        }

        return (likedTotal, likedTracks)
    }

    private func libraryPlaylists() async -> [CardItem] {
        var playlists: [CardItem] = []
        if let libV3 = try? await pathfinder("libraryV3", variables: libraryVariables(filter: "Playlists")) {
            let items = JsonSafe.dictArray(
                JsonSafe.dict(
                    JsonSafe.dict(JsonSafe.dict(libV3["data"])?["me"])?["libraryV3"]
                )?["items"]
            )
            for row in items {
                guard let itemObj = JsonSafe.dict(row["item"]),
                      let data = JsonSafe.dict(itemObj["data"]) else { continue }
                let uri = JsonSafe.string(itemObj["_uri"]) ?? JsonSafe.string(itemObj["uri"]) ?? ""
                guard uri.contains(":playlist:") else { continue }
                let pid = uri.split(separator: ":").last.map(String.init) ?? ""
                let name = JsonSafe.string(data["name"]) ?? ""
                let owner = JsonSafe.string(JsonSafe.dict(JsonSafe.dict(data["ownerV2"])?["data"])?["name"]) ?? "Spotify"
                let thumb = pickPfImages(JsonSafe.dict(data["images"])?["items"])
                if !pid.isEmpty && !name.isEmpty {
                    playlists.append(CardItem(title: name, subtitle: owner, thumb: thumb, kind: "playlist", id: pid,
                                              spotifyOwnerID: SpotifyPlaylistPayload(data).ownerID))
                }
            }
        }

        if playlists.isEmpty,
           let page = try? await webApiGet("https://api.spotify.com/v1/me/playlists?limit=50") {
            for o in JsonSafe.dictArray(page["items"]) {
                guard let id = JsonSafe.string(o["id"]), let name = JsonSafe.string(o["name"]) else { continue }
                let owner = JsonSafe.string(JsonSafe.dict(o["owner"])?["display_name"]) ?? "Spotify"
                let thumb = pickPfCoverSources(o["images"])
                playlists.append(CardItem(title: name, subtitle: owner, thumb: thumb, kind: "playlist", id: id,
                                          spotifyOwnerID: SpotifyPlaylistPayload(o).ownerID))
            }
        }

        var seen = Set<String>()
        return playlists.filter { seen.insert($0.id).inserted }
    }

    func collection(id: String, kind: String, fallbackTitle: String, fallbackThumb: String?) async throws -> CollectionDetail {
        try await catalog(.collections, "\(kind):\(id)", age: kind == "artist" ? 86400 : 900,
                          requests: collections, usable: {
            !$0.tracks.isEmpty || $0.playlistEpisodes?.isEmpty == false
        }) { [self] in
            try await fetchCollection(id: id, kind: kind, fallbackTitle: fallbackTitle, fallbackThumb: fallbackThumb)
        }
    }

    private func fetchCollection(id: String, kind: String, fallbackTitle: String, fallbackThumb: String?) async throws -> CollectionDetail {
        let cleanId = id.split(separator: ":").last.map(String.init) ?? id
        switch kind.lowercased() {
        case "album":
            if let pf = try? await pathfinder("getAlbum", variables: ["uri": "spotify:album:\(cleanId)", "locale": "", "offset": 0, "limit": 100]),
               let album = JsonSafe.dict(JsonSafe.dict(pf["data"])?["albumUnion"]) {
                let title = JsonSafe.string(album["name"]) ?? fallbackTitle
                let thumb = pickPfCoverSources(JsonSafe.dict(album["coverArt"])?["sources"]) ?? fallbackThumb
                let artLine = JsonSafe.dictArray(JsonSafe.dict(album["artists"])?["items"])
                    .compactMap { JsonSafe.string(JsonSafe.dict($0["profile"])?["name"]) }
                    .joined(separator: ", ")
                let tracks = JsonSafe.dictArray(JsonSafe.dict(album["tracksV2"])?["items"]).compactMap { row -> TrackItem? in
                    guard let tObj = JsonSafe.dict(row["track"]),
                          var tr = parsePfTrack(tObj, uriHint: JsonSafe.string(tObj["uri"])) else { return nil }
                    tr.album = title
                    tr.thumb = thumb ?? fallbackThumb
                    return tr
                }
                if !tracks.isEmpty {
                    return CollectionDetail(id: cleanId, kind: "album", title: title, subtitle: artLine.isEmpty ? "Album" : artLine, thumb: thumb, tracks: tracks, platform: .SPOTIFY)
                }
            }
            let v = try await webApiGet("https://api.spotify.com/v1/albums/\(cleanId)")
            let title = JsonSafe.string(v["name"]) ?? fallbackTitle
            let thumb = pickPfCoverSources(v["images"]) ?? fallbackThumb
            let artLine = JsonSafe.dictArray(v["artists"]).compactMap { JsonSafe.string($0["name"]) }.joined(separator: ", ")
            let tracks = JsonSafe.dictArray(JsonSafe.dict(v["tracks"])?["items"]).compactMap { o -> TrackItem? in
                guard let tid = JsonSafe.string(o["id"]), let tname = JsonSafe.string(o["name"]) else { return nil }
                let tArt = JsonSafe.dictArray(o["artists"]).compactMap { JsonSafe.string($0["name"]) }.joined(separator: ", ")
                let dur = JsonSafe.int64(o["duration_ms"]).map { Int(($0 + 500) / 1000) }
                return TrackItem(id: "sp:\(tid)", title: tname, artist: tArt.isEmpty ? artLine : tArt, album: title, thumb: thumb, durationSec: dur, spotify: true)
            }
            return CollectionDetail(id: cleanId, kind: "album", title: title, subtitle: artLine.isEmpty ? "Album" : artLine, thumb: thumb, tracks: tracks, platform: .SPOTIFY)

        case "artist":
            if let pf = try? await pathfinder("queryArtistOverview", variables: ["uri": "spotify:artist:\(cleanId)", "locale": "", "includePrerelease": true]),
               let artist = JsonSafe.dict(JsonSafe.dict(pf["data"])?["artistUnion"]),
               JsonSafe.string(artist["__typename"]) != "NotFound" {
                let profileObj = JsonSafe.dict(artist["profile"])
                let visualsObj = JsonSafe.dict(artist["visuals"])
                let statsObj = JsonSafe.dict(artist["stats"])
                let discogObj = JsonSafe.dict(artist["discography"])
                let relatedObj = JsonSafe.dict(artist["relatedContent"])

                let name = JsonSafe.string(profileObj?["name"]) ?? fallbackTitle
                let avatar = pickPfCoverSources(JsonSafe.dict(visualsObj?["avatarImage"])?["sources"]) ?? fallbackThumb
                let header = pickPfCoverSources(JsonSafe.dict(visualsObj?["headerImage"])?["sources"])
                let gallery: [String] = JsonSafe.dictArray(JsonSafe.dict(visualsObj?["gallery"])?["items"]).compactMap {
                    pickPfCoverSources($0["sources"])
                }
                let verified = JsonSafe.bool(profileObj?["verified"]) ?? false
                let monthlyListeners = JsonSafe.int64(statsObj?["monthlyListeners"])
                let followers = JsonSafe.int64(statsObj?["followers"])
                let isFollowed = JsonSafe.bool(artist["saved"]) ?? false
                let rawBio = JsonSafe.string(JsonSafe.dict(profileObj?["biography"])?["text"]) ?? ""
                let cleanBio = Self.cleanArtistBiography(rawBio)

                let tracks = JsonSafe.dictArray(JsonSafe.dict(discogObj?["topTracks"])?["items"]).compactMap { row -> TrackItem? in
                    guard let tObj = JsonSafe.dict(row["track"]),
                          var item = parsePfTrack(tObj, uriHint: JsonSafe.string(tObj["uri"])) else { return nil }
                    if let pcStr = JsonSafe.string(tObj["playcount"]), let pc = Int64(pcStr) {
                        item.playcount = pc
                    } else if let pc = JsonSafe.int64(tObj["playcount"]) {
                        item.playcount = pc
                    }
                    if let rating = JsonSafe.string(JsonSafe.dict(tObj["contentRating"])?["label"]),
                       rating.uppercased() == "EXPLICIT" {
                        item.explicit = true
                    }
                    return item
                }

                func parseReleaseItems(_ container: Any?, defaultType: String) -> [ArtistReleaseItem] {
                    var out: [ArtistReleaseItem] = []
                    var seen = Set<String>()
                    for entry in JsonSafe.dictArray(JsonSafe.dict(container)?["items"]) {
                        let innerList = JsonSafe.dictArray(JsonSafe.dict(entry["releases"])?["items"])
                        let candidates = innerList.isEmpty ? [entry] : innerList
                        for rel in candidates {
                            let uri = JsonSafe.string(rel["uri"]) ?? ""
                            let rid = JsonSafe.string(rel["id"])
                                ?? (uri.hasPrefix("spotify:album:") ? String(uri.dropFirst("spotify:album:".count)) : nil)
                            guard let rid, !rid.isEmpty, seen.insert(rid).inserted,
                                  let rname = JsonSafe.string(rel["name"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !rname.isEmpty else { continue }
                            let rType = JsonSafe.string(rel["type"]) ?? defaultType
                            let year = JsonSafe.int(JsonSafe.dict(rel["date"])?["year"])
                            let cover = pickPfCoverSources(JsonSafe.dict(rel["coverArt"])?["sources"])
                            let trackCount = JsonSafe.int(JsonSafe.dict(rel["tracks"])?["totalCount"])
                            out.append(ArtistReleaseItem(
                                id: rid, title: rname, releaseType: rType, year: year, thumb: cover, trackCount: trackCount
                            ))
                        }
                    }
                    return out
                }

                let popularReleases = parseReleaseItems(discogObj?["popularReleasesAlbums"], defaultType: "ALBUM")
                let albums = parseReleaseItems(discogObj?["albums"], defaultType: "ALBUM")
                let singles = parseReleaseItems(discogObj?["singles"], defaultType: "SINGLE")
                let compilations = parseReleaseItems(discogObj?["compilations"], defaultType: "COMPILATION")

                var featuring: [CardItem] = []
                var seenFeat = Set<String>()
                for item in JsonSafe.dictArray(JsonSafe.dict(relatedObj?["featuringV2"])?["items"]) {
                    let data = JsonSafe.dict(item["data"]) ?? item
                    if let card = parsePfPlaylistCard(data), seenFeat.insert(card.id).inserted {
                        let desc = Self.cleanPlaylistDescription(JsonSafe.string(data["description"]))
                        var enriched = card
                        if let desc, !desc.isEmpty { enriched.subtitle = desc }
                        featuring.append(enriched)
                    }
                }
                for item in JsonSafe.dictArray(JsonSafe.dict(relatedObj?["appearsOn"])?["items"]) {
                    for rel in JsonSafe.dictArray(JsonSafe.dict(item["releases"])?["items"]) {
                        if let card = parsePfAlbumCard(rel), seenFeat.insert(card.id).inserted {
                            featuring.append(card)
                        }
                    }
                }

                let relatedArtists = JsonSafe.dictArray(JsonSafe.dict(relatedObj?["relatedArtists"])?["items"]).compactMap {
                    parsePfArtistCard($0)
                }

                let externalLinks = JsonSafe.dictArray(JsonSafe.dict(profileObj?["externalLinks"])?["items"]).compactMap { item -> ArtistSocialLink? in
                    guard let linkName = JsonSafe.string(item["name"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                          let linkUrl = JsonSafe.string(item["url"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !linkName.isEmpty, !linkUrl.isEmpty else { return nil }
                    return ArtistSocialLink(name: linkName, url: linkUrl)
                }

                let artistProfile = ArtistProfileDetail(
                    headerImage: header,
                    avatarImage: avatar,
                    galleryImages: gallery,
                    verified: verified,
                    monthlyListeners: monthlyListeners,
                    followers: followers,
                    isFollowed: isFollowed,
                    biography: cleanBio,
                    popularReleases: popularReleases,
                    albums: albums,
                    singles: singles,
                    compilations: compilations,
                    featuring: featuring,
                    relatedArtists: relatedArtists,
                    externalLinks: externalLinks
                )

                if !tracks.isEmpty || !artistProfile.allReleases.isEmpty {
                    return CollectionDetail(
                        id: cleanId,
                        kind: "artist",
                        title: name,
                        subtitle: "Nghệ sĩ",
                        thumb: avatar,
                        tracks: tracks,
                        platform: .SPOTIFY,
                        artistProfile: artistProfile
                    )
                }
            }
            let top = try await webApiGet("https://api.spotify.com/v1/artists/\(cleanId)/top-tracks?market=US")
            let tracks = JsonSafe.dictArray(top["tracks"]).compactMap { parseRestTrack($0) }
            return CollectionDetail(id: cleanId, kind: "artist", title: fallbackTitle, subtitle: "Bài hát phổ biến", thumb: fallbackThumb, tracks: tracks, platform: .SPOTIFY)

        default:
            let pf: [String: Any]?
            do {
                pf = try await pathfinder("fetchPlaylist", variables: ["uri": "spotify:playlist:\(cleanId)", "offset": 0, "limit": 100, "enableWatchFeedEntrypoint": false])
            } catch let error as NSError where error.domain == "SpotifyEngine" && error.code == 429 {
                throw error
            } catch {
                try Task.checkCancellation()
                pf = nil
            }
            if let pf, pf["errors"] == nil, let p = JsonSafe.dict(JsonSafe.dict(pf["data"])?["playlistV2"]) {
                let title = JsonSafe.string(p["name"]) ?? fallbackTitle
                let owner = JsonSafe.string(JsonSafe.dict(JsonSafe.dict(p["ownerV2"])?["data"])?["name"]) ?? "Spotify"
                let thumb = pickPfImages(JsonSafe.dict(p["images"])?["items"]) ?? fallbackThumb
                let content = SpotifyPlaylistPayload(p)
                let tracks = (content.rows ?? []).compactMap(JsonSafe.dict).compactMap { row -> TrackItem? in
                    let wrap = JsonSafe.dict(row["itemV2"]) ?? JsonSafe.dict(row["item"]) ?? row
                    let data = JsonSafe.dict(wrap["data"]) ?? wrap
                    let uri = JsonSafe.string(wrap["_uri"]) ?? JsonSafe.string(wrap["uri"]) ?? JsonSafe.string(data["uri"])
                    guard uri?.hasPrefix("spotify:episode:") != true else { return nil }
                    return parsePfTrack(data, uriHint: uri)
                }
                if content.isKnownEmpty || !tracks.isEmpty || !content.episodes.isEmpty {
                    return CollectionDetail(id: cleanId, kind: "playlist", title: title, subtitle: owner, thumb: thumb ?? tracks.first?.thumb, tracks: tracks, platform: .SPOTIFY, playlistDescription: Self.cleanPlaylistDescription(JsonSafe.string(p["description"])),
                                            playlistPublic: p["public"] as? Bool ?? p["isPublic"] as? Bool,
                                            playlistEpisodes: content.episodes, playlistOrder: content.orderedURIs, spotifyOwnerID: content.ownerID)
                }
            }
            let v = try await webApiGet("https://api.spotify.com/v1/playlists/\(cleanId)")
            let title = JsonSafe.string(v["name"]) ?? fallbackTitle
            let owner = JsonSafe.string(JsonSafe.dict(v["owner"])?["display_name"]) ?? "Spotify"
            let thumb = pickPfCoverSources(v["images"]) ?? fallbackThumb
            let content = SpotifyPlaylistPayload(v)
            guard content.rows != nil || content.isKnownEmpty else { throw URLError(.badServerResponse) }
            let tracks = (content.rows ?? []).compactMap(JsonSafe.dict)
                .compactMap { row -> TrackItem? in
                    let item = JsonSafe.dict(row["item"]) ?? JsonSafe.dict(row["track"])
                    guard item?["type"] as? String != "episode" else { return nil }
                    return parseRestTrack(item)
                }
            return CollectionDetail(id: cleanId, kind: "playlist", title: title, subtitle: owner, thumb: thumb ?? tracks.first?.thumb, tracks: tracks, platform: .SPOTIFY, playlistDescription: Self.cleanPlaylistDescription(JsonSafe.string(v["description"])),
                                            playlistPublic: v["public"] as? Bool ?? v["isPublic"] as? Bool,
                                            playlistEpisodes: content.episodes, playlistOrder: content.orderedURIs, spotifyOwnerID: content.ownerID)
        }
    }

    func createPlaylist(title: String) async throws -> String {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        let body: [String: Any] = ["name": title, "public": false]
        let result: [String: Any]
        do {
            result = try await playlistRequest("https://api.spotify.com/v1/me/playlists", body: body, account: account)
        } catch let error as NSError where error.domain == "SpotifyEngine" && [404, 405].contains(error.code) {
            let profile = try await webApiRequest(podcastEndpoint("/v1/me", query: []), forAccount: account)
            guard let id = JsonSafe.string(JsonSafe.parseObject(profile)?["id"]), !id.isEmpty else { throw URLError(.badServerResponse) }
            let endpoint = URL(string: "https://api.spotify.com/v1/users")!
                .appendingPathComponent(id)
                .appendingPathComponent("playlists")
            result = try await playlistRequest(endpoint.absoluteString, body: body, account: account)
        }
        guard let id = JsonSafe.string(result["id"]), !id.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return id
    }

    func radio(for track: TrackItem) async throws -> [TrackItem] {
        let id = track.spotifyTrackId
        guard id.range(of: #"^[a-zA-Z0-9]{22}$"#, options: .regularExpression) != nil else { return [] }
        let response = try await webApiGet(
            "https://spclient.wg.spotify.com/inspiredby-mix/v2/seed_to_playlist/spotify:track:\(id)?response-format=json"
        )
        let uris = JsonSafe.dictArray(response["mediaItems"]).compactMap { JsonSafe.string($0["uri"]) }
            + [JsonSafe.string(response["uri"])].compactMap { $0 }
        guard let playlist = uris.first(where: { $0.hasPrefix("spotify:playlist:") }) else { return [] }
        return try await collection(id: playlist, kind: "playlist", fallbackTitle: track.title,
                                    fallbackThumb: track.thumb).tracks
    }

    func addToPlaylist(_ playlistId: String, track: TrackItem) async throws {
        guard track.isSpotify, let trackID = SpotifyPodcastPayload.id(track.spotifyTrackId, type: "track") else {
            throw URLError(.badURL)
        }
        try await addPlaylistItem("spotify:track:\(trackID)", to: playlistId)
    }

    func addToPlaylist(_ playlistId: String, episode: SpotifyPodcastEpisode) async throws {
        guard let id = SpotifyPodcastPayload.id(episode.id, type: "episode") else { throw URLError(.badURL) }
        try await addPlaylistItem("spotify:episode:\(id)", to: playlistId)
    }

    private func addPlaylistItem(_ uri: String, to playlistID: String) async throws {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard let id = SpotifyPodcastPayload.id(playlistID, type: "playlist") else { throw URLError(.badURL) }
        if let result = try? await pathfinder("addToPlaylist", variables: [
            "playlistUri": "spotify:playlist:\(id)",
            "playlistItemUris": [uri],
            "newPosition": ["moveType": "BOTTOM_OF_PLAYLIST", "fromUid": NSNull()],
            "interactionId": NSNull()
        ], forAccount: account), result["errors"] == nil, JsonSafe.dict(result["data"]) != nil {
            await SpotifyCatalogCache.shared.clear(.collections)
            return
        }
        let endpoint = "https://api.spotify.com/v1/playlists/\(id)"
        do {
            _ = try await playlistRequest("\(endpoint)/items", body: ["uris": [uri]], account: account)
        } catch let error as NSError where error.domain == "SpotifyEngine" && [404, 405].contains(error.code) {
            _ = try await playlistRequest("\(endpoint)/tracks", body: ["uris": [uri]], account: account)
        }
    }

    func searchPlaylistEpisodes(_ query: String) async throws -> [SpotifyPodcastEpisode] {
        try await searchPodcastEpisodes(query)
    }

    func uploadPlaylistCover(_ playlistID: String, jpeg: Data) async throws {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard let id = SpotifyPodcastPayload.id(playlistID, type: "playlist"),
              let url = URL(string: "https://api.spotify.com/v1/playlists/\(id)/images") else { throw URLError(.badURL) }
        let body = jpeg.base64EncodedData()
        guard body.count <= 256 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        _ = try await webApiRequest(url, method: "PUT", forAccount: account, jpegBody: body)
        await SpotifyCatalogCache.shared.clear(.collections)
    }

    func updatePlaylist(_ playlistID: String, title: String, description: String?, isPublic: Bool? = nil) async throws {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard let id = SpotifyPodcastPayload.id(playlistID, type: "playlist") else { throw URLError(.badURL) }
        var body: [String: Any] = ["name": title]
        if let description { body["description"] = description }
        if let isPublic { body["public"] = isPublic }
        _ = try await playlistRequest("https://api.spotify.com/v1/playlists/\(id)", body: body, method: "PUT", account: account)
    }

    func removePlaylistTrack(_ track: TrackItem, from playlistID: String) async throws {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        guard track.isSpotify, let trackID = SpotifyPodcastPayload.id(track.spotifyTrackId, type: "track"),
              let id = SpotifyPodcastPayload.id(playlistID, type: "playlist") else { throw URLError(.badURL) }
        let items = [["uri": "spotify:track:\(trackID)"]]
        let endpoint = "https://api.spotify.com/v1/playlists/\(id)"
        do {
            _ = try await playlistRequest("\(endpoint)/items", body: ["items": items], method: "DELETE", account: account)
        } catch let error as NSError where error.domain == "SpotifyEngine" && [404, 405].contains(error.code) {
            _ = try await playlistRequest("\(endpoint)/tracks", body: ["tracks": items], method: "DELETE", account: account)
        }
    }

    func editPlaylistItems(_ detail: CollectionDetail, desired: [String]) async throws {
        guard let account = spDc, isSignedIn,
              let id = SpotifyPodcastPayload.id(detail.id, type: "playlist"),
              let original = detail.playlistOrder else { throw PlaylistEditError.changed }
        let plan = try PlaylistEditPlan(original: original, desired: desired)
        let path = "/v1/playlists/\(id)"
        let url = try podcastEndpoint(path, query: [.init(name: "additional_types", value: "track,episode")])
        let data = try await webApiRequest(url, forAccount: account)
        guard let object = JsonSafe.parseObject(data), var snapshot = JsonSafe.string(object["snapshot_id"]),
              !snapshot.isEmpty else { throw PlaylistEditError.changed }
        let remote = SpotifyPlaylistPayload(object)
        guard remote.ownerID == detail.spotifyOwnerID, remote.ownerID != nil,
              var order = remote.orderedURIs, let total = remote.total, total >= original.count else {
            throw PlaylistEditError.changed
        }
        while order.count < total {
            let pageURL = try podcastEndpoint(path + "/items", query: [
                .init(name: "offset", value: String(order.count)), .init(name: "limit", value: "50"),
                .init(name: "additional_types", value: "track,episode")
            ])
            let pageData = try await webApiRequest(pageURL, forAccount: account)
            guard let page = JsonSafe.parseObject(pageData),
                  let more = SpotifyPlaylistPayload(["items": page]).orderedURIs, !more.isEmpty else {
                throw PlaylistEditError.changed
            }
            order += more
        }
        guard order.count == total, order.starts(with: original),
              Set(order.dropFirst(original.count)).isDisjoint(with: plan.removed) else {
            throw PlaylistEditError.changed
        }
        let endpoint = "https://api.spotify.com\(path)/items"
        func apply(_ method: String, _ fields: [String: Any]) async throws {
            var body = fields
            body["snapshot_id"] = snapshot
            let result = try await playlistRequest(endpoint, body: body, method: method, account: account)
            guard let next = JsonSafe.string(result["snapshot_id"]), !next.isEmpty else {
                throw PlaylistEditError.partial
            }
            snapshot = next
        }
        do {
            for offset in stride(from: 0, to: plan.removed.count, by: 100) {
                let items = plan.removed.dropFirst(offset).prefix(100).map { ["uri": $0] }
                try await apply("DELETE", ["items": items])
            }
            for move in plan.moves {
                try await apply("PUT", ["range_start": move.from, "insert_before": move.before, "range_length": 1])
            }
        } catch {
            throw PlaylistEditError.partial
        }
    }

    private func playlistRequest(_ address: String, body: [String: Any], method: String = "POST", account: String) async throws -> [String: Any] {
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        try await requestCooldown.check(host: url.host ?? "")
        let session = try await ensureSession(force: false)
        guard session.spDcUsed == account, spDc == account else { throw CancellationError() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(session.clientToken, forHTTPHeaderField: "Client-Token")
        request.setValue(session.clientVersion, forHTTPHeaderField: "Spotify-App-Version")
        request.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await spotifyResponse(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw NSError(domain: "SpotifyEngine", code: status,
                          userInfo: [NSLocalizedDescriptionKey: "Spotify HTTP \(status)"])
        }
        await SpotifyCatalogCache.shared.clear(.collections)
        return JsonSafe.parseObject(data) ?? [:]
    }

    func setArtistFollowed(_ artistId: String, follow: Bool) async -> Bool {
        let cleanId = artistId.hasPrefix("spotify:artist:") ? String(artistId.dropFirst("spotify:artist:".count)) : artistId
        guard !cleanId.isEmpty else { return false }
        let op = follow ? "addToLibrary" : "removeFromLibrary"
        if let resp = try? await pathfinder(op, variables: ["libraryItemUris": ["spotify:artist:\(cleanId)"]]),
           resp["errors"] == nil {
            return true
        }
        return false
    }

    func resolvePrimaryArtist(forTrackId trackId: String) async -> CardItem? {
        let cleanId = trackId.hasPrefix("sp:") ? String(trackId.dropFirst(3)) : trackId
        guard cleanId.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil else { return nil }
        if let obj = try? await webApiGet("https://api.spotify.com/v1/tracks/\(cleanId)"),
           let first = JsonSafe.dictArray(obj["artists"]).first,
           let aid = JsonSafe.string(first["id"]), !aid.isEmpty,
           let name = JsonSafe.string(first["name"]), !name.isEmpty {
            return CardItem(title: name, subtitle: "Nghệ sĩ", thumb: nil, kind: "artist", id: aid, round: true)
        }
        return nil
    }

    /// Fetches Spotify's lightweight 30-second MP3 chorus preview (~300 KB, instant playback, zero rate-limit)
    /// from the public embed page first, falling back to Web API `preview_url`.
    func trackPreviewURL(trackId: String) async -> URL? {
        let cleanId = trackId.hasPrefix("sp:") ? String(trackId.dropFirst(3)) : trackId
        guard cleanId.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil else { return nil }
        if let embedURL = URL(string: "https://open.spotify.com/embed/track/\(cleanId)") {
            var req = URLRequest(url: embedURL, timeoutInterval: 5)
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await http.data(for: req),
               let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
               let html = String(data: data, encoding: .utf8),
               let range = html.range(of: #"https://p\.scdn\.co/mp3-preview/[A-Za-z0-9_\-\.?=&%]+"#, options: .regularExpression) {
                let raw = String(html[range])
                    .replacingOccurrences(of: "\\u0026", with: "&")
                    .replacingOccurrences(of: "&amp;", with: "&")
                if let url = URL(string: raw) {
                    return url
                }
            }
        }
        return nil
    }

    private static func cleanArtistBiography(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "</p>", with: "\n\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        while s.contains("\n\n\n") {
            s = s.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setLiked(spotifyTrackId: String, like: Bool) async -> Bool {
        guard isSignedIn else { return false }
        let cleanId = (spotifyTrackId.hasPrefix("sp:") ? String(spotifyTrackId.dropFirst(3)) : spotifyTrackId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }
        let op = like ? "addToLibrary" : "removeFromLibrary"
        if (try? await pathfinder(op, variables: ["libraryItemUris": ["spotify:track:\(cleanId)"]])) != nil {
            return true
        }
        guard let sess = try? await ensureSession(force: false),
              let url = URL(string: "https://api.spotify.com/v1/me/tracks?ids=\(cleanId)") else {
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = like ? "PUT" : "DELETE"
        req.setValue("Bearer \(sess.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(sess.clientToken, forHTTPHeaderField: "Client-Token")
        req.setValue(sess.clientVersion, forHTTPHeaderField: "Spotify-App-Version")
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        if like {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{\"ids\":[\"\(cleanId)\"]}".utf8)
        }
        guard let (_, resp) = try? await spotifyResponse(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else {
            return false
        }
        return (200...299).contains(code)
    }

    // MARK: - Parsers

    private func parsePfTrack(_ data: [String: Any]?, uriHint: String?) -> TrackItem? {
        guard let data = data, let uri = uriHint ?? JsonSafe.string(data["uri"]), uri.contains(":track:") else {
            return nil
        }
        let id = uri.split(separator: ":").last.map(String.init) ?? ""
        let title = (JsonSafe.string(data["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !title.isEmpty else { return nil }

        let artists = JsonSafe.dictArray(JsonSafe.dict(data["artists"])?["items"]).compactMap { item in
            JsonSafe.string(JsonSafe.dict(item["profile"])?["name"]) ?? JsonSafe.string(item["name"])
        }.joined(separator: ", ")

        let albumObj = JsonSafe.dict(data["albumOfTrack"])
        let albumName = JsonSafe.string(albumObj?["name"])
        let thumb = pickPfCoverSources(JsonSafe.dict(albumObj?["coverArt"])?["sources"])
        let durMs = JsonSafe.int64(JsonSafe.dict(data["trackDuration"])?["totalMilliseconds"])
            ?? JsonSafe.int64(JsonSafe.dict(data["duration"])?["totalMilliseconds"])
            ?? JsonSafe.int64(data["duration_ms"])
        let durSec = durMs.map { Int(($0 + 500) / 1000) }
        let explicit = JsonSafe.string(JsonSafe.dict(data["contentRating"])?["label"]) == "EXPLICIT"

        return TrackItem(
            id: "sp:\(id)",
            title: title,
            artist: artists,
            album: albumName,
            thumb: thumb,
            durationSec: durSec,
            explicit: explicit,
            spotify: true
        )
    }

    private func parsePfArtistCard(_ row: [String: Any]?) -> CardItem? {
        guard let row else { return nil }
        let item = JsonSafe.dict(row["item"]) ?? row
        let rawData = JsonSafe.dict(item["data"]) ?? item
        let data = JsonSafe.dict(rawData["artist"]) ?? rawData
        let uri = JsonSafe.string(data["uri"]) ?? JsonSafe.string(item["uri"]) ?? JsonSafe.string(item["_uri"])
        let name = JsonSafe.string(JsonSafe.dict(data["profile"])?["name"]) ?? JsonSafe.string(data["name"])
        guard let uri, uri.hasPrefix("spotify:artist:"), let name, !name.isEmpty else { return nil }
        let id = String(uri.dropFirst("spotify:artist:".count))
        guard !id.isEmpty else { return nil }
        let thumb = pickPfCoverSources(JsonSafe.dict(JsonSafe.dict(data["visuals"])?["avatarImage"])?["sources"])
        return CardItem(title: name, subtitle: "Nghệ sĩ", thumb: thumb, kind: "artist", id: id, round: true)
    }

    private func parseRestArtistCard(_ artist: [String: Any]) -> CardItem? {
        guard let id = JsonSafe.string(artist["id"]), !id.isEmpty,
              let name = JsonSafe.string(artist["name"]), !name.isEmpty else { return nil }
        let thumb = pickPfCoverSources(artist["images"])
        return CardItem(title: name, subtitle: "Nghệ sĩ", thumb: thumb, kind: "artist", id: id, round: true)
    }

    private func parsePfAlbumCard(_ data: [String: Any]?) -> CardItem? {
        guard let data = data, let uri = JsonSafe.string(data["uri"]),
              let name = JsonSafe.string(data["name"]) else { return nil }
        let id = uri.split(separator: ":").last.map(String.init) ?? ""
        let artist = JsonSafe.dictArray(JsonSafe.dict(data["artists"])?["items"])
            .compactMap { JsonSafe.string(JsonSafe.dict($0["profile"])?["name"]) }
            .joined(separator: ", ")
        let thumb = pickPfCoverSources(JsonSafe.dict(data["coverArt"])?["sources"])
        return CardItem(title: name, subtitle: artist.isEmpty ? "Album" : artist, thumb: thumb, kind: "album", id: id)
    }

    private func parsePfPlaylistCard(_ data: [String: Any]?) -> CardItem? {
        guard let data = data, let uri = JsonSafe.string(data["uri"]),
              let name = JsonSafe.string(data["name"]) else { return nil }
        let id = uri.split(separator: ":").last.map(String.init) ?? ""
        let owner = JsonSafe.string(JsonSafe.dict(JsonSafe.dict(data["ownerV2"])?["data"])?["name"]) ?? "Spotify"
        let thumb = pickPfImages(JsonSafe.dict(data["images"])?["items"])
        return CardItem(title: name, subtitle: owner, thumb: thumb, kind: "playlist", id: id)
    }

    private func parseRestTrack(_ o: [String: Any]?) -> TrackItem? {
        guard let o = o, let id = JsonSafe.string(o["id"]), let title = JsonSafe.string(o["name"]) else { return nil }
        let artist = JsonSafe.dictArray(o["artists"]).compactMap { JsonSafe.string($0["name"]) }.joined(separator: ", ")
        let albumObj = JsonSafe.dict(o["album"])
        let albumName = JsonSafe.string(albumObj?["name"])
        let thumb = pickPfCoverSources(albumObj?["images"])
        let durSec = JsonSafe.int64(o["duration_ms"]).map { Int(($0 + 500) / 1000) }
        let isrc = JsonSafe.string(JsonSafe.dict(o["external_ids"])?["isrc"])
        return TrackItem(
            id: "sp:\(id)",
            title: title,
            artist: artist,
            album: albumName,
            thumb: thumb,
            durationSec: durSec,
            explicit: JsonSafe.bool(o["explicit"]) == true,
            spotify: true,
            isrc: isrc
        )
    }

    private func pickPfImages(_ itemsValue: Any?) -> String? {
        let first = JsonSafe.dictArray(itemsValue).first
        return pickPfCoverSources(first?["sources"])
    }

    private func pickPfCoverSources(_ sourcesValue: Any?) -> String? {
        JsonSafe.dictArray(sourcesValue)
            .compactMap { source -> (url: URL, width: Int)? in
                guard let url = ArtworkURL.remote(JsonSafe.string(source["url"])) else { return nil }
                return (url, JsonSafe.int(source["width"]) ?? 0)
            }
            .max { $0.width < $1.width }?.url.absoluteString
    }

    private func between(_ text: String, start: String, end: String) -> String? {
        guard let r1 = text.range(of: start) else { return nil }
        let tail = text[r1.upperBound...]
        guard let r2 = tail.range(of: end) else { return nil }
        return String(tail[..<r2.lowerBound])
    }

    private func firstRegexCapture(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    // MARK: - Spotify Browse Categories & Genre Pages

    func fetchBrowseAll() async throws -> [SpotifyBrowseSection] {
        async let allTask = pathfinder("browseAll", variables: [
            "pagePagination": ["offset": 0, "limit": 10],
            "sectionPagination": ["offset": 0, "limit": 99],
            "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER"
        ])
        async let podcastCatsTask = pathfinder("browsePage", variables: [
            "pagePagination": ["offset": 0, "limit": 15],
            "sectionPagination": ["offset": 0, "limit": 50],
            "uri": "spotify:page:0JQ5DArNBzkmxXHCqFLx2U",
            "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
            "includeEpisodeContentRatingsV2": false
        ])

        let allRoot = try? await allTask
        let podcastRoot = try? await podcastCatsTask

        var flatCats: [SpotifyBrowseCategory] = []
        if let root = allRoot {
            let data = JsonSafe.dict(root["data"]) ?? [:]
            let container = JsonSafe.dict(data["browseStart"]) ?? JsonSafe.dict(data["browse"]) ?? [:]
            let rawSections = JsonSafe.dictArray(JsonSafe.dict(container["sections"])?["items"])
            var seen = Set<String>()
            for sec in rawSections {
                let items = JsonSafe.dictArray(JsonSafe.dict(sec["sectionItems"])?["items"])
                for item in items {
                    if let letCat = parseBrowseCategory(item), seen.insert(letCat.uri).inserted {
                        flatCats.append(letCat)
                    }
                }
            }
        }

        // Collect real Spotify Podcast categories from Spotify's Podcast Categories hub.
        var podcastCats: [SpotifyBrowseCategory] = []
        if let pRoot = podcastRoot {
            let data = JsonSafe.dict(pRoot["data"]) ?? [:]
            let browse = JsonSafe.dict(data["browse"]) ?? [:]
            let rawSections = JsonSafe.dictArray(JsonSafe.dict(browse["sections"])?["items"])
            var seenPodcast = Set<String>()
            for sec in rawSections {
                let items = JsonSafe.dictArray(JsonSafe.dict(sec["sectionItems"])?["items"])
                for item in items {
                    if let cat = parseBrowseCategory(item), seenPodcast.insert(cat.uri).inserted {
                        podcastCats.append(cat)
                    }
                }
            }
        }

        async let hydratedFlat = hydrateMissingCategoryArtwork(flatCats)
        async let hydratedPod = hydrateMissingCategoryArtwork(podcastCats)
        let finalFlat = await hydratedFlat
        let finalPod = await hydratedPod

        if !finalFlat.isEmpty {
            return Self.groupBrowseCategories(finalFlat, podcastCategories: finalPod)
        }

        // Fallback: Spotify REST v1 browse categories (localized vi_VN)
        if let rest = try? await webApiGet("https://api.spotify.com/v1/browse/categories?locale=vi_VN&limit=50"),
           let catsObj = JsonSafe.dict(rest["categories"]) {
            let palette = ["#477D95", "#BA5D07", "#8D1F34", "#E8115B", "#E13300", "#1E78E8", "#8D67AB", "#148A08", "#0D73EC", "#7358FF"]
            let rawItems = JsonSafe.dictArray(catsObj["items"])
            let cats = rawItems.enumerated().compactMap { idx, item -> SpotifyBrowseCategory? in
                guard let id = JsonSafe.string(item["id"]), !id.isEmpty,
                      let name = JsonSafe.string(item["name"]), !name.isEmpty else { return nil }
                let icon = pickPfCoverSources(item["icons"]) ?? ""
                return SpotifyBrowseCategory(
                    uri: "spotify:page:\(id)",
                    title: name,
                    colorHex: palette[idx % palette.count],
                    artworkURL: icon
                )
            }
            if !cats.isEmpty {
                return [SpotifyBrowseSection(id: "browse-all", title: "Thể loại", categories: cats)]
            }
        }
        return []
    }

    /// Groups Spotify's flat Web Player browse categories into Spotify iOS-style sections
    /// ("Thể loại", "Podcast", "Tâm trạng và hoạt động", "Khám phá thêm") using stable Spotify page URIs.
    private static func groupBrowseCategories(
        _ all: [SpotifyBrowseCategory],
        podcastCategories: [SpotifyBrowseCategory]
    ) -> [SpotifyBrowseSection] {
        // Stable Spotify page IDs for flagship music genres in Spotify iOS display order.
        let genreOrder: [String] = [
            "spotify:page:0JQ5DAqbMKFLIOWOrpNSUR", // Nhạc Việt
            "spotify:page:0JQ5DAqbMKFEZPnFQSFB1T", // R&B
            "spotify:page:0JQ5DAqbMKFGvOw3O4nLAf", // K-Pop
            "spotify:page:0JQ5DAqbMKFEC4WFtoNRpw", // Pop
            "spotify:page:0JQ5DAqbMKFQ00XGBls6ym", // Hip-Hop
            "spotify:page:0JQ5DAqbMKFDXXwE9BDJAr", // Rock
            "spotify:page:0JQ5DAqbMKFxXaXKP7zcDp", // La-tinh
            "spotify:page:0JQ5DAqbMKFHOzuVTgTizF", // Dance/Điện tử
            "spotify:page:0JQ5DAqbMKFCWjUTdzaG0e", // Indie
            "spotify:page:0JQ5DAqbMKFKLfwjuJMoNC", // Đồng quê
            "spotify:page:0JQ5DAqbMKFDkd668ypn6O", // Metal
            "spotify:page:0JQ5DAqbMKFAJ5xb0fwo9m", // Jazz
            "spotify:page:0JQ5DAqbMKFPrEiAOxgac3", // Cổ điển
            "spotify:page:0JQ5DAqbMKFy78wprEpAjl", // Dân gian & Acoustic
            "spotify:page:0JQ5DAqbMKFIpEuaCnimBj", // Soul
            "spotify:page:0JQ5DAqbMKFFoimhOqWzLB", // Trẻ em & Gia đình
            "spotify:page:0JQ5DAqbMKFziKOShCi009", // Anime
            "spotify:page:0JQ5DAqbMKFRieVZLLoo9m", // Nhạc không lời
            "spotify:page:0JQ5DAqbMKFAjfauKLOZiv", // Punk
            "spotify:page:0JQ5DAqbMKFLjmiZRss79w", // Ambient
            "spotify:page:0JQ5DAqbMKFQiK2EHwyjcU", // Blues
            "spotify:page:0JQ5DAqbMKFFtlLYUHv8bT", // Alternative
            "spotify:page:0JQ5DAqbMKFObNLOHydSW8", // Caribe
            "spotify:page:0JQ5DAqbMKFNQ0fGp4byGU", // Gốc Phi
            "spotify:page:0JQ5DAqbMKFFsW9N8maB6z", // Funk
            "spotify:page:0JQ5DAqbMKFDKyRxRDLIbk"  // Nghỉ lễ vui vẻ
        ]
        let moodURIs: Set<String> = [
            "spotify:page:0JQ5DAqbMKFzHmL4tf05da", // Tâm trạng
            "spotify:page:0JQ5DAqbMKFFzDl7qN9Apr", // Thư giãn
            "spotify:page:0JQ5DAqbMKFCuoRTxhYWow", // Ngủ ngon
            "spotify:page:0JQ5DAqbMKFA6SOHvT3gck", // Tiệc tùng
            "spotify:page:0JQ5DAqbMKFx0uLQR2okcc", // Ở nhà
            "spotify:page:0JQ5DAqbMKFCbimwdOYlsl", // Tập trung
            "spotify:page:0JQ5DAqbMKFAXlCG6QvYQ4", // Nhạc tập luyện
            "spotify:page:0JQ5DAqbMKFAUsdyVjCQuL", // Tình yêu
            "spotify:page:0JQ5DAqbMKFCfObibaOZbv", // Chơi game
            "spotify:page:0JQ5DAqbMKFLb2EqgLtpjC", // Sức khỏe
            "spotify:page:0JQ5DAqbMKFRY5ok2pxXJ0", // Nấu nướng & Ăn uống
            "spotify:page:0JQ5DAqbMKFAQy4HL4XU2D", // Du lịch
            "spotify:page:0JQ5DAqbMKFI3pNLtYMD9S", // Thiên nhiên và âm thanh
            "spotify:page:0JQ5DAqbMKFNwFFRSG0HRv", // Karaoke
            "spotify:page:0JQ5DAqbMKFIVNxQgRNSg0"  // Thập niên
        ]
        // Podcast-only & top-level wrapper URIs to exclude from music sections.
        let podcastURIs: Set<String> = [
            "spotify:page:0JQ5DArNBzkmxXHCqFLx2J", // Podcast
            "spotify:page:0JQ5DAqbMKFDr3oFeQnVxq", // Chuyện Podcast 2026
            "spotify:page:0JQ5IMCbQBLl5gxKLgufp8", // Sư phạm
            "spotify:page:0JQ5IMCbQBLjfX9OdDrA5X", // Tài liệu
            "spotify:page:0JQ5IMCbQBLyUJhSxhaPc6"  // Hài kịch
        ]
        let skipWrapperURIs: Set<String> = [
            "spotify:page:0JQ5DAqbMKFSi39LMRT0Cy"  // Nhạc (container)
        ]

        let byURI = Dictionary(uniqueKeysWithValues: all.map { ($0.uri, $0) })
        let genreSet = Set(genreOrder)

        let genres: [SpotifyBrowseCategory] = genreOrder.compactMap { byURI[$0] }
        var moods: [SpotifyBrowseCategory] = []
        var discover: [SpotifyBrowseCategory] = []
        var extraPodcasts: [SpotifyBrowseCategory] = []

        for cat in all {
            let lower = cat.title.lowercased()
            if lower.contains("sách nói") || lower.contains("audiobook") || cat.uri == "spotify:page:0JQ5DAixnpI6dkTTgG4G74" {
                continue
            }
            if genreSet.contains(cat.uri) || skipWrapperURIs.contains(cat.uri) { continue }
            if moodURIs.contains(cat.uri) {
                moods.append(cat)
            } else if podcastURIs.contains(cat.uri) {
                extraPodcasts.append(cat)
            } else {
                discover.append(cat)
            }
        }

        // Merge Podcast categories (prioritizing Spotify's Podcast hub with official artwork).
        var mergedPodcasts: [SpotifyBrowseCategory] = []
        var seenPod = Set<String>()
        for cat in podcastCategories + extraPodcasts {
            if cat.uri == "spotify:page:0JQ5DArNBzkmxXHCqFLx2J" { continue }
            if seenPod.insert(cat.uri).inserted {
                mergedPodcasts.append(cat)
            }
        }

        var result: [SpotifyBrowseSection] = []
        if !genres.isEmpty {
            result.append(SpotifyBrowseSection(id: "genres", title: "Thể loại", categories: genres))
        }
        if !mergedPodcasts.isEmpty {
            result.append(SpotifyBrowseSection(id: "podcasts", title: "Podcast", categories: mergedPodcasts))
        }
        if !moods.isEmpty {
            result.append(SpotifyBrowseSection(id: "moods", title: "Tâm trạng và hoạt động", categories: moods))
        }
        if !discover.isEmpty {
            result.append(SpotifyBrowseSection(id: "discover", title: "Khám phá thêm", categories: discover))
        }
        if result.isEmpty {
            result.append(SpotifyBrowseSection(id: "browse-all", title: "Thể loại", categories: all))
        }
        return result
    }

    func fetchBrowsePage(uri: String, fallbackTitle: String = "") async throws -> SpotifyBrowsePage {
        let root = try await pathfinder("browsePage", variables: [
            "pagePagination": ["offset": 0, "limit": 15],
            "sectionPagination": ["offset": 0, "limit": 20],
            "uri": uri,
            "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
            "includeEpisodeContentRatingsV2": false
        ])
        let data = JsonSafe.dict(root["data"]) ?? [:]
        let browse = JsonSafe.dict(data["browse"]) ?? [:]
        let headerData = JsonSafe.dict(JsonSafe.dict(browse["header"])?["data"]) ?? [:]
        let pageTitle = JsonSafe.string(JsonSafe.dict(headerData["title"])?["transformedLabel"])
            ?? JsonSafe.string(headerData["title"])
            ?? fallbackTitle

        var subcategories: [SpotifyBrowseCategory] = []
        var shelves: [ShelfItem] = []
        let rawSections = JsonSafe.dictArray(JsonSafe.dict(browse["sections"])?["items"])

        for sec in rawSections {
            let secData = JsonSafe.dict(sec["data"]) ?? [:]
            let secTitle = JsonSafe.string(JsonSafe.dict(secData["title"])?["transformedLabel"])
                ?? JsonSafe.string(secData["title"]) ?? ""
            let items = JsonSafe.dictArray(JsonSafe.dict(sec["sectionItems"])?["items"])

            let cats = items.compactMap { parseBrowseCategory($0) }
            if !cats.isEmpty {
                subcategories.append(contentsOf: cats)
                continue
            }

            let cards = items.compactMap { parseBrowseContentCard($0) }
            if !cards.isEmpty {
                shelves.append(ShelfItem(title: secTitle.isEmpty ? pageTitle : secTitle, cards: cards))
            }
        }

        let hydratedSubs = await hydrateMissingCategoryArtwork(subcategories)
        return SpotifyBrowsePage(uri: uri, title: pageTitle, subcategories: hydratedSubs, shelves: shelves)
    }

    /// Probes live `browsePage` for categories lacking tile artwork:
    /// - Keeps non-empty categories and fills `artworkURL` from their first live item.
    /// - Drops empty categories that have no cards or subcategories.
    private func hydrateMissingCategoryArtwork(_ cats: [SpotifyBrowseCategory]) async -> [SpotifyBrowseCategory] {
        guard cats.contains(where: { $0.artworkURL.isEmpty }) else { return cats }
        var slots: [SpotifyBrowseCategory?] = cats.map { $0 }
        let missingIndices = slots.indices.filter { slots[$0]?.artworkURL.isEmpty == true }

        var batchStart = 0
        while batchStart < missingIndices.count {
            let slice = Array(missingIndices[batchStart..<min(batchStart + 8, missingIndices.count)])
            batchStart += 8
            await withTaskGroup(of: (Int, Bool, String).self) { group in
                for idx in slice {
                    guard let cat = slots[idx] else { continue }
                    let uri = cat.uri
                    group.addTask {
                        guard let root = try? await self.pathfinder("browsePage", variables: [
                            "pagePagination": ["offset": 0, "limit": 3],
                            "sectionPagination": ["offset": 0, "limit": 4],
                            "uri": uri,
                            "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                            "includeEpisodeContentRatingsV2": false
                        ]) else {
                            return (idx, false, "")
                        }
                        let data = JsonSafe.dict(root["data"]) ?? [:]
                        let browse = JsonSafe.dict(data["browse"]) ?? [:]
                        let rawSections = JsonSafe.dictArray(JsonSafe.dict(browse["sections"])?["items"])
                        var hasContent = false
                        var foundArt = ""
                        for sec in rawSections {
                            let items = JsonSafe.dictArray(JsonSafe.dict(sec["sectionItems"])?["items"])
                            for item in items {
                                if let sub = self.parseBrowseCategory(item) {
                                    hasContent = true
                                    if foundArt.isEmpty && !sub.artworkURL.isEmpty {
                                        foundArt = sub.artworkURL
                                    }
                                } else if let card = self.parseBrowseContentCard(item) {
                                    hasContent = true
                                    if foundArt.isEmpty, let thumb = card.thumb, !thumb.isEmpty {
                                        foundArt = thumb
                                    }
                                }
                            }
                        }
                        return (idx, hasContent, foundArt)
                    }
                }
                for await (idx, hasContent, foundArt) in group {
                    if hasContent, !foundArt.isEmpty, let cat = slots[idx] {
                        slots[idx] = SpotifyBrowseCategory(uri: cat.uri, title: cat.title, colorHex: cat.colorHex, artworkURL: foundArt)
                    } else {
                        slots[idx] = nil
                    }
                }
            }
        }
        return slots.compactMap { $0 }.filter { !$0.artworkURL.isEmpty }
    }

    private func parseBrowseCategory(_ item: [String: Any]) -> SpotifyBrowseCategory? {
        let content = JsonSafe.dict(item["content"]) ?? item
        let outer = JsonSafe.dict(content["data"]) ?? content
        let inner = JsonSafe.dict(outer["data"]) ?? outer
        guard let card = JsonSafe.dict(inner["cardRepresentation"]) ?? JsonSafe.dict(outer["cardRepresentation"]) else {
            return nil
        }
        let title = JsonSafe.string(JsonSafe.dict(card["title"])?["transformedLabel"])
            ?? JsonSafe.string(card["title"]) ?? ""
        let uri = JsonSafe.string(item["uri"])
            ?? JsonSafe.string(outer["uri"])
            ?? JsonSafe.string(inner["uri"])
            ?? JsonSafe.string(outer["featureUri"])
            ?? JsonSafe.string(inner["featureUri"]) ?? ""
        guard !title.isEmpty, !uri.isEmpty else { return nil }
        let colorHex = JsonSafe.string(JsonSafe.dict(card["backgroundColor"])?["hex"]) ?? "#477D95"
        let artworkURL = pickPfCoverSources(JsonSafe.dict(card["artwork"])?["sources"]) ?? ""
        return SpotifyBrowseCategory(uri: uri, title: title, colorHex: colorHex, artworkURL: artworkURL)
    }

    private func parseBrowseContentCard(_ item: [String: Any]) -> CardItem? {
        let content = JsonSafe.dict(item["content"]) ?? item
        let wrapper = JsonSafe.dict(content["data"]) ?? content
        let typename = JsonSafe.string(wrapper["__typename"]) ?? ""
        let inner = JsonSafe.dict(wrapper["data"]) ?? wrapper

        if typename.contains("Playlist") || (JsonSafe.string(inner["uri"])?.hasPrefix("spotify:playlist:") == true) {
            guard var card = parsePfPlaylistCard(inner) else { return nil }
            if let cleanDesc = Self.cleanPlaylistDescription(JsonSafe.string(inner["description"])), !cleanDesc.isEmpty {
                card = CardItem(title: card.title, subtitle: cleanDesc, thumb: card.thumb, kind: card.kind, id: card.id)
            }
            return card
        }
        if typename.contains("Album") || (JsonSafe.string(inner["uri"])?.hasPrefix("spotify:album:") == true) {
            return parsePfAlbumCard(inner)
        }
        if typename.contains("Artist") || (JsonSafe.string(inner["uri"])?.hasPrefix("spotify:artist:") == true) {
            return parsePfArtistCard(["data": inner])
        }
        if typename.contains("Podcast") || (JsonSafe.string(inner["uri"])?.hasPrefix("spotify:show:") == true) {
            guard let uri = JsonSafe.string(inner["uri"]),
                  let name = JsonSafe.string(inner["name"]), !name.isEmpty else { return nil }
            let id = uri.split(separator: ":").last.map(String.init) ?? ""
            let pub = JsonSafe.string(JsonSafe.dict(inner["publisher"])?["name"]) ?? "Podcast"
            let thumb = pickPfCoverSources(JsonSafe.dict(inner["coverArt"])?["sources"])
            return CardItem(title: name, subtitle: pub, thumb: thumb, kind: "podcast", id: id)
        }
        return nil
    }

    /// Strips HTML tags and Spotify's editorial cover-credit suffix (e.g. "Ảnh bìa: Dangrangto", "Cover: SZA")
    /// from playlist descriptions across both playlist detail pages and browse shelves.
    static func cleanPlaylistDescription(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        // Remove trailing "Ảnh bìa: ..." or "Cover: ..." credit (with optional preceding separator).
        let pattern = #"(?i)(?:[\.\|\-•·\s]*)(?:ảnh\s*bìa|cover)\s*:[^\n]*$"#
        s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(".") || s.hasSuffix("|") || s.hasSuffix("-") || s.hasSuffix("•") {
            s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.isEmpty ? nil : s
    }
}

struct SpotifyBrowseCategory: Identifiable, Hashable, Codable {
    let uri: String
    let title: String
    let colorHex: String
    let artworkURL: String
    var id: String { uri }
}

struct SpotifyBrowseSection: Identifiable, Codable {
    let id: String
    let title: String
    let categories: [SpotifyBrowseCategory]
}

struct SpotifyBrowsePage: Codable {
    let uri: String
    let title: String
    let subcategories: [SpotifyBrowseCategory]
    let shelves: [ShelfItem]
}

#if DEBUG
extension SpotifyEngine {
    var podcastAuditGeneration: Int { credentials().generation }

    // Cursor contains only the selected source and offset. Do not follow a
    // server-supplied URL or mix offsets across fallback APIs.
    private func auditPage<Item>(cursor: String?, sources: [String],
                                 fetch: (String, Int) async throws -> (items: [Item], next: Int?, issue: String?))
        async throws -> PodcastAuditRemotePage<Item> {
        func load(_ source: String, _ offset: Int) async throws -> PodcastAuditRemotePage<Item> {
            let page = try await fetch(source, offset)
            try Task.checkCancellation()
            return PodcastAuditRemotePage(items: page.items, next: page.next.map { "\(source):\($0)" }, issue: page.issue)
        }
        if let cursor {
            let pieces = cursor.split(separator: ":")
            guard pieces.count == 2, sources.contains(String(pieces[0])),
                  let offset = Int(pieces[1]), offset > 0 else { throw URLError(.badServerResponse) }
            return try await load(String(pieces[0]), offset)
        }
        var last: Error = URLError(.resourceUnavailable)
        for source in sources {
            do { return try await load(source, 0) }
            catch {
                try Task.checkCancellation()
                let failure = error as NSError
                if error is CancellationError || (failure.domain == "SpotifyEngine" && failure.code == 429) {
                    throw error
                }
                last = error
            }
        }
        throw last
    }

    private func auditREST(_ route: String, offset: Int, limit: Int, account: String? = nil,
                           query: [URLQueryItem] = []) async throws -> [String: Any] {
        let url = try podcastEndpoint(route, query: [
            .init(name: "limit", value: String(limit)), .init(name: "offset", value: String(offset))
        ] + query)
        let data = try await webApiRequest(url, forAccount: account)
        guard let result = JsonSafe.parseObject(data) else { throw URLError(.badServerResponse) }
        return result
    }

    private func auditLibrary(_ filter: String, offset: Int, account: String) async throws -> [String: Any]? {
        var variables = libraryVariables(filter: filter, offset: offset)
        variables["features"] = ["LIKED_SONGS", "YOUR_EPISODES_V2"]
        if filter == "Playlists" {
            // The UI's first-page list does not include collapsed folders.
            // This reuses its supported flattening options to enumerate them.
            variables["flatten"] = true
            variables["includeFoldersWhenFlattening"] = false
        }
        let response = try await pathfinder("libraryV3", variables: variables, forAccount: account)
        guard response["errors"] == nil else { throw URLError(.badServerResponse) }
        return JsonSafe.dict(JsonSafe.dict(JsonSafe.dict(response["data"])?["me"])?["libraryV3"])
    }

    func podcastAuditFollowed(cursor: String?) async throws -> PodcastAuditRemotePage<SpotifyPodcastShow> {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        return try await auditPage(cursor: cursor, sources: ["rest", "desktop"]) { source, offset in
            let node = source == "rest"
                ? try await self.auditREST("/v1/me/shows", offset: offset, limit: 50, account: account)
                : try await self.auditLibrary("Podcasts & Shows", offset: offset, account: account)
            return try PodcastAuditCoverage.page(node, offset: offset, limit: 50) { row in
                let item = JsonSafe.dict(row["podcast"] ?? row["show"] ?? row["itemV2"] ?? row["item"] ?? row["entity"]) ?? row
                if let show = SpotifyPodcastPayload.show(item) { return show }
                let uri = JsonSafe.string(item["_uri"] ?? item["uri"])
                if uri == "spotify:collection:your-episodes" || uri == "spotify:collection:episodes" { return nil }
                throw URLError(.cannotParseResponse)
            }
        }
    }

    func podcastAuditSaved(cursor: String?) async throws -> PodcastAuditRemotePage<SpotifyPodcastEpisode> {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        return try await auditPage(cursor: cursor, sources: ["rest"]) { _, offset in
            let node = try await self.auditREST("/v1/me/episodes", offset: offset, limit: 50, account: account)
            return try PodcastAuditCoverage.page(node, offset: offset, limit: 50) { row in
                guard let data = JsonSafe.dict(row["episode"]), let episode = SpotifyPodcastPayload.episode(data) else {
                    throw URLError(.cannotParseResponse)
                }
                return episode
            }
        }
    }

    func podcastAuditPlaylists(cursor: String?) async throws -> PodcastAuditRemotePage<(id: String, title: String)> {
        guard let account = spDc, isSignedIn else { throw URLError(.userAuthenticationRequired) }
        return try await auditPage(cursor: cursor, sources: ["rest", "desktop"]) { source, offset in
            let node = source == "rest"
                ? try await self.auditREST("/v1/me/playlists", offset: offset, limit: 50, account: account)
                : try await self.auditLibrary("Playlists", offset: offset, account: account)
            return try PodcastAuditCoverage.page(node, offset: offset, limit: 50) { row in
                let item = JsonSafe.dict(row["itemV2"] ?? row["item"] ?? row["entity"]) ?? row
                let data = JsonSafe.dict(item["data"]) ?? item
                let uri = JsonSafe.string(item["_uri"] ?? item["uri"] ?? data["uri"])
                // Other synthetic library entries are not Spotify playlists.
                if let uri, !uri.hasPrefix("spotify:playlist:") {
                    if uri.contains(":folder:") { throw URLError(.cannotParseResponse) }
                    return nil
                }
                guard let id = SpotifyPodcastPayload.id(uri ?? JsonSafe.string(data["id"]), type: "playlist"),
                      let title = JsonSafe.string(data["name"]) else { throw URLError(.cannotParseResponse) }
                return (id: id, title: title)
            }
        }
    }

    func podcastAuditPlaylist(_ id: String, cursor: String?) async throws -> PodcastAuditRemotePage<SpotifyPodcastEpisode> {
        guard SpotifyPodcastPayload.id(id, type: "playlist") == id else { throw URLError(.badURL) }
        let account = spDc
        return try await auditPage(cursor: cursor, sources: ["desktop", "rest"]) { source, offset in
            let limit = 50
            let node: [String: Any]?
            if source == "rest" {
                let query = [URLQueryItem(name: "additional_types", value: "track,episode")]
                node = try await self.auditREST("/v1/playlists/\(id)/tracks", offset: offset, limit: limit,
                                               account: account, query: query)
            } else {
                let response = try await self.pathfinder("fetchPlaylist", variables: [
                    "uri": "spotify:playlist:\(id)", "offset": offset, "limit": limit, "enableWatchFeedEntrypoint": false
                ], forAccount: account)
                guard response["errors"] == nil,
                      let playlist = JsonSafe.dict(JsonSafe.dict(response["data"])?["playlistV2"]) else {
                    throw URLError(.badServerResponse)
                }
                let container = JsonSafe.dict(playlist["content"] ?? playlist["items"] ?? playlist["tracks"])
                node = JsonSafe.dict(container?["data"]) ?? container
            }
            return try PodcastAuditCoverage.page(node, offset: offset, limit: limit) { row in
                let item = JsonSafe.dict(row["itemV2"] ?? row["item"] ?? row["track"]) ?? row
                let data = JsonSafe.dict(item["data"]) ?? item
                let uri = JsonSafe.string(item["_uri"] ?? item["uri"] ?? data["uri"])
                let type = JsonSafe.string(data["type"] ?? data["__typename"])
                if uri?.hasPrefix("spotify:episode:") == true || type?.lowercased() == "episode" {
                    guard let episode = SpotifyPodcastPayload.episode(data, uri: uri) else {
                        throw URLError(.cannotParseResponse)
                    }
                    return episode
                }
                if uri?.hasPrefix("spotify:track:") == true || uri?.hasPrefix("spotify:local:") == true ||
                    type?.lowercased() == "track" { return nil }
                throw URLError(.cannotParseResponse)
            }
        }
    }

    func podcastAuditShow(_ show: SpotifyPodcastShow, cursor: String?) async throws -> PodcastAuditRemotePage<SpotifyPodcastEpisode> {
        guard let id = SpotifyPodcastPayload.id(show.id, type: "show") else { throw URLError(.badURL) }
        let market = Locale.current.region?.identifier ?? "VN"
        let account = spDc
        return try await auditPage(cursor: cursor, sources: ["rest", "desktop", "public"]) { source, offset in
            let limit = 20
            if source == "public" {
                return try await SpotifyPublicPodcasts(session: self.http).podcastAuditEpisodes(for: show, limit: limit, offset: offset)
            }
            let node: [String: Any]?
            if source == "rest" {
                node = try await self.auditREST("/v1/shows/\(id)/episodes", offset: offset, limit: limit, account: account,
                                               query: [.init(name: "market", value: market)])
            } else {
                let response = try await self.pathfinder("queryPodcastEpisodes", variables: [
                    "uri": "spotify:show:\(id)", "offset": offset, "limit": limit, "includeEpisodeContentRatingsV2": true
                ], forAccount: account)
                guard response["errors"] == nil,
                      let podcast = JsonSafe.dict(JsonSafe.dict(response["data"])?["podcastUnionV2"]) else {
                    throw URLError(.badServerResponse)
                }
                node = JsonSafe.dict(podcast["episodesV2"] ?? podcast["episodes"] ?? podcast["pages"])
            }
            return try PodcastAuditCoverage.page(node, offset: offset, limit: limit) { row in
                let item = JsonSafe.dict(row["itemV2"] ?? row["item"] ?? row["entity"]) ?? row
                guard let episode = SpotifyPodcastPayload.episode(JsonSafe.dict(item["episode"]) ?? item, show: show) else {
                    throw URLError(.cannotParseResponse)
                }
                return episode
            }
        }
    }

    func podcastAuditSearch(_ query: String, shows: Bool, offset: Int) async throws
        -> (episodes: [SpotifyPodcastEpisode], shows: [SpotifyPodcastShow], next: String?, issue: String?) {
        let response = try await podcastSearch(query, types: shows ? "show" : "episode", offset: offset)
        if shows {
            let page = try PodcastAuditCoverage.page(JsonSafe.dict(response["shows"]), offset: offset, limit: 10) { row in
                guard let show = SpotifyPodcastPayload.show(row) else { throw URLError(.cannotParseResponse) }
                return show
            }
            return ([], page.items, page.next.map(String.init), page.issue)
        }
        let page = try PodcastAuditCoverage.page(JsonSafe.dict(response["episodes"]), offset: offset, limit: 10) { row in
            guard let episode = SpotifyPodcastPayload.episode(row) else { throw URLError(.cannotParseResponse) }
            return episode
        }
        return (page.items, [], page.next.map(String.init), page.issue)
    }

    func podcastAuditDiscovery(signedIn: Bool) async throws -> [PodcastAuditShelf] {
        // Public results come from the same configured discovery service, not
        // an unrelated account or a wide catalog search.
        var shelves: [PodcastAuditShelf] = []
        if signedIn {
            for (facet, label) in [("podcasts-chip", "Đề xuất cho phiên Spotify"),
                                   ("podcasts-following-chip", "Tập mới từ chương trình theo dõi")] {
                try Task.checkCancellation()
                do {
                    let response = try await homePayload(facet: facet)
                    shelves += try PodcastAuditHome.shelves(response, label: label)
                } catch {
                    try Task.checkCancellation()
                    shelves.append(PodcastAuditShelf(title: label, shows: [], episodes: [],
                                                     issue: "Không tải được danh sách của phiên hiện tại."))
                }
            }
        }
        let publicShelves = try await SpotifyPublicPodcasts(session: http).podcastAuditDiscoveryShelves()
        return shelves + publicShelves
    }
}
#endif
