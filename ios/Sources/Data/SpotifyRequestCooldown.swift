import Foundation

actor SpotifyRequestCooldown {
    static let shared = SpotifyRequestCooldown()
    enum Intent: Int { case playback, search, browse, suggestion, background }
    @TaskLocal static var intent: Intent = .browse
    private var waiting: [String: [(UUID, Intent)]] = [:]
    private var penalties: [String: Int] = [:]
    private var quotaHosts = Set<String>()
    private var inFlight: [String: Int] = [:]
    private(set) var metrics: [String: (sent: Int, limited: Int)] = [:]

    static func canRetry(_ error: Error) -> Bool {
        deadline(for: error) != nil && (error as NSError).userInfo["quota"] as? Bool != true
    }

    private func endpoint(_ request: URLRequest) -> String {
        let host = request.url?.host ?? ""
        if host == "api-partner.spotify.com", let body = request.httpBody,
           let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let operation = json["operationName"] as? String {
            return host + "/" + operation
        }
        let resource = request.url?.pathComponents.dropFirst().first { $0 != "v1" } ?? ""
        let known = ["me", "search", "shows", "episodes", "playlists", "albums", "artists", "tracks", "transcript-read-along"]
        return host + "/" + (known.contains(resource) ? resource : "other")
    }

    private func reserve(host: String, intent: Intent) async throws {
        let id = UUID()
        waiting[host, default: []].append((id, intent))
        defer { waiting[host]?.removeAll { $0.0 == id } }
        while true {
            try Task.checkCancellation()
            try check(host: host)
            let first = waiting[host]?.min { $0.1.rawValue < $1.1.rawValue }
            let limit = intent == .background || intent == .suggestion ? 1 : 3
            if first?.0 == id, (inFlight[host] ?? 0) < limit {
                if let next = nextStart[host], next > .now {
                    try await Task.sleep(until: next, clock: .continuous)
                    continue
                }
                let spacing = (intent == .background ? 400 : 200) * (1 << min(3, penalties[host] ?? 0))
                nextStart[host] = ContinuousClock.now.advanced(by: .milliseconds(spacing))
                inFlight[host, default: 0] += 1
                return
            }
            try await Task.sleep(for: .milliseconds(80))
        }
    }
    private var deadlines: [String: Date] = [:]
    private var nextStart: [String: ContinuousClock.Instant] = [:]

    static func deadline(for error: Error) -> Date? {
        let failure = error as NSError
        guard failure.domain == "SpotifyEngine", failure.code == 429 else { return nil }
        return failure.userInfo["retryAt"] as? Date
    }

    func data(for request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        let host = request.url?.host ?? ""
        let paced = ["api.spotify.com", "api-partner.spotify.com", "open.spotify.com", "spclient.wg.spotify.com"].contains(host)
        try Task.checkCancellation()
        try check(host: host)
        if paced {
            let intent = Self.intent == .browse && Task.currentPriority <= .utility ? Intent.background : Self.intent
            try await reserve(host: host, intent: intent)
        }
        defer { if paced { inFlight[host, default: 1] -= 1 } }
        try Task.checkCancellation()
        try check(host: host)
        let key = endpoint(request)
        metrics[key, default: (0, 0)].sent += 1
        let pair = try await session.data(for: request)
        if let response = pair.1 as? HTTPURLResponse, response.statusCode == 429 {
            metrics[key, default: (0, 0)].limited += 1
            let json = try? JSONSerialization.jsonObject(with: pair.0) as? [String: Any]
            let reason = (json?["error"] as? [String: Any])?["reason"] as? String
            throw limited(host: host, retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
                          quota: reason == "QUOTA_EXCEEDED")
        }
        if deadlines[host] == nil, let response = pair.1 as? HTTPURLResponse, (200...299).contains(response.statusCode) {
            penalties[host] = max(0, (penalties[host] ?? 0) - 1)
        }
        return pair
    }

    func check(host: String, now: Date = .now) throws {
        guard let deadline = deadlines[host] else { return }
        guard deadline > now else {
            deadlines[host] = nil
            quotaHosts.remove(host)
            return
        }
        throw error(until: deadline, now: now, quota: quotaHosts.contains(host))
    }

    func limited(host: String, retryAfter: String?, now: Date = .now, quota: Bool = false) -> NSError {
        if quota { quotaHosts.insert(host) }
        let level = penalties[host] ?? 0
        penalties[host] = min(level + 1, 5)
        let fallback = quota ? 3600 : 30 * (1 << level)
        let seconds = Self.delay(for: retryAfter, now: now, fallback: Double(fallback))
        let deadline = max(deadlines[host] ?? now, now.addingTimeInterval(seconds))
        deadlines[host] = deadline
        return error(until: deadline, now: now, quota: quotaHosts.contains(host))
    }

    private static func delay(for value: String?, now: Date, fallback: Double) -> TimeInterval {
        guard let value else { return fallback }
        let header = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(header), seconds.isFinite, seconds >= 0 {
            return min(max(1, seconds), 31_536_000)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: header) else { return fallback }
        return min(max(1, date.timeIntervalSince(now)), 31_536_000)
    }

    private func error(until deadline: Date, now: Date, quota: Bool) -> NSError {
        let seconds = max(1, Int(ceil(deadline.timeIntervalSince(now))))
        let wait = seconds < 60 ? "\(seconds) giây" : "\((seconds + 59) / 60) phút"
        return NSError(domain: "SpotifyEngine", code: 429, userInfo: [
            "retryAt": deadline,
            "quota": quota,
            NSLocalizedDescriptionKey: "Spotify đang giới hạn yêu cầu. Hãy thử lại sau \(wait)."
        ])
    }
}

actor SpotifySearchCache<Value: Sendable> {
    private struct Key: Hashable {
        let query: String
        let generation: Int
    }

    private var running: [Key: (id: UUID, task: Task<Value, Error>, callers: Set<UUID>)] = [:]

    func result(query: String, generation: Int, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let key = Key(query: query, generation: generation)
        let caller = UUID()
        if running[key] == nil {
            running[key] = (UUID(), Task { try Task.checkCancellation(); return try await load() }, [])
        }
        running[key]?.callers.insert(caller)
        guard let job = running[key] else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            let result = await job.task.result
            if running[key]?.id == job.id {
                running[key] = nil
            }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            Task { await self.cancel(caller, for: key) }
        }
    }

    private func cancel(_ caller: UUID, for key: Key) {
        guard running[key]?.callers.remove(caller) != nil, running[key]?.callers.isEmpty == true else { return }
        running.removeValue(forKey: key)?.task.cancel()
    }
}
