import Foundation

enum TranscriptFailure: Int {
    case invalid = 1, temporary, restricted, authentication, limited, quota, offline

    init?(_ error: Error) {
        let ns = error as NSError
        if error is CancellationError { return nil }
        if ns.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: ns.code) {
            case .cancelled, .fileDoesNotExist: return nil
            case .notConnectedToInternet, .dataNotAllowed: self = .offline
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
                self = .temporary
            default: self = .invalid
            }
        } else {
            switch ns.code {
            case 404, 410: return nil
            case 401: self = .authentication
            case 403: self = .restricted
            case 429: self = ns.userInfo["quota"] as? Bool == true ? .quota : .limited
            case 408, 500...599: self = .temporary
            default: self = .invalid
            }
        }
    }

    var message: String {
        switch self {
        case .offline: return "Mất kết nối mạng. Ứng dụng sẽ thử lại khi có mạng."
        case .authentication: return "Chưa thể xác thực để tải lời podcast."
        case .limited, .quota: return "Lời podcast tạm thời không khả dụng."
        case .restricted: return "Không thể truy cập lời của tập này."
        case .temporary: return "Tạm thời không kết nối được đến máy chủ. Hãy thử lại."
        case .invalid: return "Không đọc được dữ liệu lời podcast. Hãy thử lại."
        }
    }

    static func retry<T>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do { return try await operation() }
        catch {
            guard TranscriptFailure(error) == .temporary else { throw error }
            try await Task.sleep(for: .milliseconds(750))
            try Task.checkCancellation()
            return try await operation()
        }
    }
}

actor PodcastTranscriptDisk {
    struct Entry: Codable {
        let cues: [PodcastPreviewCue]
        let paragraphs: [String]
    }

    private let directory: URL
    private let limit: Int
    private let manager = FileManager.default
    private let expiry: TimeInterval = 30 * 86400

    init(directory: URL, limit: Int = 20_000_000) {
        self.directory = directory
        self.limit = limit
    }

    private func file(_ key: String) -> URL? {
        guard !key.isEmpty, key.utf8.count < 200,
              key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return directory.appendingPathComponent(key).appendingPathExtension("cues")
    }

    func read(_ key: String, now: Date = Date()) -> Entry? {
        guard let url = file(key), manager.fileExists(atPath: url.path) else { return nil }
        do {
            let info = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            guard let last = info.contentModificationDate, now.timeIntervalSince(last) < expiry,
                  let size = info.fileSize, size <= limit else { throw CocoaError(.fileReadCorruptFile) }
            let bytes = try Data(contentsOf: url)
            #if canImport(Darwin)
            let data = try (bytes as NSData).decompressed(using: .lzfse) as Data
            #else
            let data = bytes
            #endif
            let entry = try JSONDecoder().decode(Entry.self, from: data)
            try manager.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
            return entry
        } catch {
            try? manager.removeItem(at: url)
            return nil
        }
    }

    func save(_ entry: Entry, key: String, now: Date = Date()) {
        guard let url = file(key), !entry.cues.isEmpty || !entry.paragraphs.isEmpty,
              let data = try? JSONEncoder().encode(entry) else { return }
        #if canImport(Darwin)
        guard let bytes = try? (data as NSData).compressed(using: .lzfse) as Data else { return }
        #else
        let bytes = data
        #endif
        guard bytes.count <= limit else { return }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
            try manager.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
            prune(now: now)
        } catch { return }
    }

    func prune(now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var entries: [(URL, Date, Int)] = []
        for url in files where url.pathExtension == "cues" {
            guard let info = try? url.resourceValues(forKeys: keys),
                  let date = info.contentModificationDate, let size = info.fileSize else { continue }
            entries.append((url, date, size))
        }
        var total = 0
        for (url, date, size) in entries.sorted(by: { $0.1 > $1.1 }) {
            if now.timeIntervalSince(date) >= expiry || total + size > limit {
                try? manager.removeItem(at: url)
            } else {
                total += size
            }
        }
    }

    func clear() {
        try? manager.removeItem(at: directory)
    }
}
