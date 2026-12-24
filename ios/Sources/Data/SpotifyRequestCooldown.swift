import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

actor SpotifyRequestCooldown {
    static let shared = SpotifyRequestCooldown()
    enum Intent: Int { case playback, search, browse, suggestion, background }
    @TaskLocal static var intent: Intent = .browse
    private var waiting: [(id: UUID, host: String, intent: Intent)] = []
    private var active: [Intent: Int] = [:]
    private var penalties: [String: Int] = [:]
    private var quotaHosts = Set<String>()
    private(set) var metrics: [String: (sent: Int, limited: Int)] = [:]

    static func canRetry(_ error: Error) -> Bool {
        guard let date = deadline(for: error), date.timeIntervalSinceNow <= 3600 else { return false }
        return (error as NSError).userInfo["quota"] as? Bool != true
    }

    // These failures must never trigger an alternative remote request. Existing
    // in-session local rows remain usable without retrying the service.
    static func requiresLocalOnly(after error: Error) -> Bool {
        let failure = error as NSError
        if error is CancellationError { return true }
        if [401, 403, 429].contains(failure.code) { return true }
        guard failure.domain == NSURLErrorDomain else { return false }
        switch URLError.Code(rawValue: failure.code) {
        case .cancelled, .notConnectedToInternet, .dataNotAllowed, .userAuthenticationRequired, .noPermissionsToReadFile:
            return true
        default: return false
        }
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
        waiting.append((id, host, intent))
        defer { waiting.removeAll { $0.id == id } }
        while true {
            try Task.checkCancellation()
            try check(host: host)
            let now = ContinuousClock.now
            let first = waiting.filter { entry in
                (nextStart[entry.host] ?? now) <= now && deadlines[entry.host] == nil &&
                    Self.hasCapacity(for: entry.intent, active: active)
            }.min { $0.intent.rawValue < $1.intent.rawValue }
            if first?.id == id {
                let spacing = Self.spacingMilliseconds(host: host, intent: intent, penalty: penalties[host] ?? 0)
                nextStart[host] = now.advanced(by: .milliseconds(spacing))
                active[intent, default: 0] += 1
                return
            }
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    static func spacingMilliseconds(host: String, intent: Intent, penalty: Int) -> Int {
        let background = intent == .background || intent == .suggestion
        // A self-imposed ceiling for public API metadata, not a claim about
        // Spotify's quota. Media playback is not scheduled by this rule.
        let base = host == "api.spotify.com" ? (background ? 2_000 : 1_000) : (background ? 400 : 200)
        return base * (1 << min(3, max(0, penalty)))
    }

    static func hasCapacity(for intent: Intent, active: [Intent: Int]) -> Bool {
        let background = (active[.background] ?? 0) + (active[.suggestion] ?? 0)
        if intent == .background || intent == .suggestion { return background == 0 }
        return active.values.reduce(0, +) - background < 2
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
        let paced = ["api.spotify.com", "api-partner.spotify.com", "open.spotify.com", "spclient.wg.spotify.com", "transcript-files.spotifycdn.com", "podcastcharts.byspotify.com"].contains(host)
        try Task.checkCancellation()
        try check(host: host)
        let intent = Self.intent == .browse && Task.currentPriority <= .utility ? Intent.background : Self.intent
        if paced {
            try await reserve(host: host, intent: intent)
        }
        defer { if paced { active[intent, default: 1] -= 1 } }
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

    func retryDate(for hosts: [String], now: Date = .now) -> Date? {
        let blocked = hosts.filter { (deadlines[$0] ?? now) > now }
        guard quotaHosts.isDisjoint(with: blocked) else { return nil }
        return blocked.compactMap { deadlines[$0] }.max()
    }

    func waitForEpisodeRetry() async -> Bool {
        let hosts = ["api.spotify.com", "api-partner.spotify.com", "open.spotify.com"]
        guard let date = retryDate(for: hosts) else { return false }
        do {
            // Don't enqueue an enormous sleep for unexpected Retry-After values.
            // A later explicit visit still checks the full, unshortened deadline.
            let delay = max(0, date.timeIntervalSinceNow)
            guard delay <= 3600 else { return false }
            try await Task.sleep(for: .seconds(delay + 0.1))
            return !Task.isCancelled && hosts.allSatisfy { (deadlines[$0] ?? .distantPast) <= .now }
        } catch { return false }
    }

    func check(host: String, now: Date = .now) throws {
        guard let deadline = deadlines[host] else { return }
        guard deadline > now else {
            deadlines[host] = nil
            quotaHosts.remove(host)
            return
        }
        throw error(until: deadline, quota: quotaHosts.contains(host))
    }

    func limited(host: String, retryAfter: String?, now: Date = .now, quota: Bool = false) -> NSError {
        if quota { quotaHosts.insert(host) }
        let level = penalties[host] ?? 0
        penalties[host] = min(level + 1, 5)
        let requested: Date
        if let seconds = Self.retryDelay(for: retryAfter, now: now) {
            requested = now.addingTimeInterval(seconds)
        } else if quota {
            // Without a reset time the client cannot infer when quota returns.
            requested = .distantFuture
        } else {
            requested = now.addingTimeInterval(Double(30 * (1 << level)))
        }
        let deadline = max(deadlines[host] ?? now, requested)
        deadlines[host] = deadline
        return error(until: deadline, quota: quotaHosts.contains(host))
    }

    private static func retryDelay(for value: String?, now: Date) -> TimeInterval? {
        guard let value else { return nil }
        let header = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(header), seconds.isFinite, seconds >= 0 {
            return max(1, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: header) else { return nil }
        return max(1, date.timeIntervalSince(now))
    }

    private func error(until deadline: Date, quota: Bool) -> NSError {
        return NSError(domain: "SpotifyEngine", code: 429, userInfo: [
            "retryAt": deadline,
            "quota": quota,
            NSLocalizedDescriptionKey: "Spotify tạm thời giới hạn yêu cầu. Vui lòng thử lại sau."
        ])
    }
}

actor SpotifySearchCache<Value: Sendable> {
    private struct Key: Hashable {
        let query: String
        let generation: Int
    }

    private struct Job {
        let id: UUID
        let task: Task<Void, Never>
        var listeners: [UUID: CheckedContinuation<Value, Error>]
    }

    private var running: [Key: Job] = [:]

    func result(query: String, generation: Int, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let key = Key(query: query, generation: generation)
        let caller = UUID()
        let value: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if running[key] != nil {
                    running[key]?.listeners[caller] = continuation
                    return
                }
                let id = UUID()
                let task = Task {
                    let result: Result<Value, Error>
                    do { try Task.checkCancellation(); result = .success(try await load()) }
                    catch { result = .failure(error) }
                    finish(key: key, id: id, result: result)
                }
                running[key] = Job(id: id, task: task, listeners: [caller: continuation])
            }
        } onCancel: {
            Task { await self.cancel(caller, for: key) }
        }
        try Task.checkCancellation()
        return value
    }

    private func finish(key: Key, id: UUID, result: Result<Value, Error>) {
        guard running[key]?.id == id, let job = running.removeValue(forKey: key) else { return }
        for listener in job.listeners.values { listener.resume(with: result) }
    }

    private func cancel(_ caller: UUID, for key: Key) {
        guard let listener = running[key]?.listeners.removeValue(forKey: caller) else { return }
        if running[key]?.listeners.isEmpty == true { running.removeValue(forKey: key)?.task.cancel() }
        listener.resume(throwing: CancellationError())
    }
}
