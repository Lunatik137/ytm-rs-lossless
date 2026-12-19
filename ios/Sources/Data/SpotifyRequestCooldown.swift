import Foundation

actor SpotifyRequestCooldown {
    private var deadlines: [String: Date] = [:]

    func check(host: String, now: Date = .now) throws {
        guard let deadline = deadlines[host] else { return }
        guard deadline > now else {
            deadlines[host] = nil
            return
        }
        throw error(until: deadline, now: now)
    }

    func limited(host: String, retryAfter: String?, now: Date = .now) -> NSError {
        let seconds = Self.delay(for: retryAfter, now: now)
        let deadline = max(deadlines[host] ?? now, now.addingTimeInterval(seconds))
        deadlines[host] = deadline
        return error(until: deadline, now: now)
    }

    private static func delay(for value: String?, now: Date) -> TimeInterval {
        guard let value else { return 30 }
        let header = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(header), seconds.isFinite, seconds >= 0 {
            return min(max(1, seconds), 31_536_000)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: header) else { return 30 }
        return min(max(1, date.timeIntervalSince(now)), 31_536_000)
    }

    private func error(until deadline: Date, now: Date) -> NSError {
        let seconds = max(1, Int(ceil(deadline.timeIntervalSince(now))))
        let wait = seconds < 60 ? "\(seconds) giây" : "\((seconds + 59) / 60) phút"
        return NSError(domain: "SpotifyEngine", code: 429, userInfo: [
            NSLocalizedDescriptionKey: "Spotify đang giới hạn yêu cầu. Hãy thử lại sau \(wait)."
        ])
    }
}
