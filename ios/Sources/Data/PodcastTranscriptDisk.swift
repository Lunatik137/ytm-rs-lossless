import Foundation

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
