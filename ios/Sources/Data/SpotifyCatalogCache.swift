import Foundation

actor SpotifyCatalogCache {
    enum Group: String, CaseIterable {
        case search, home, collections, podcasts
    }

    static let shared = SpotifyCatalogCache(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SpotifyCatalog-v1"))

    private struct Entry {
        let data: Data
        let created: Date
        var accessed: Date
    }

    private let directory: URL
    private let memoryLimit: Int
    private let diskLimit: Int
    private var memory: [Group: [String: Entry]] = [:]
    private var revisions: [Group: Int] = [:]
    private var background = false
    private let files = FileManager.default

    init(directory: URL, memoryLimit: Int = 2_000_000, diskLimit: Int = 10_000_000) {
        self.directory = directory
        self.memoryLimit = memoryLimit
        self.diskLimit = diskLimit
    }

    func setBackground(_ active: Bool) {
        background = active
        if active { releaseMemory() }
    }

    func releaseMemory() {
        memory.removeAll()
    }

    func clear(_ group: Group? = nil) {
        for bucket in group.map({ [$0] }) ?? Group.allCases {
            revisions[bucket, default: 0] += 1
            memory[bucket] = nil
            try? files.removeItem(at: directory.appendingPathComponent(bucket.rawValue))
        }
    }

    func revision(_ group: Group) -> Int { revisions[group] ?? 0 }

    private func retain(_ entry: Entry, key: String, group: Group) {
        guard !background, entry.data.count <= memoryLimit else { return }
        memory[group, default: [:]][key] = entry
        var total = memory[group]?.values.reduce(0) { $0 + $1.data.count } ?? 0
        while total > memoryLimit || (memory[group]?.count ?? 0) > 128 {
            guard let oldest = memory[group]?.min(by: { $0.value.accessed < $1.value.accessed }) else { break }
            total -= oldest.value.data.count
            memory[group]?[oldest.key] = nil
        }
    }

    private func validKey(_ key: String) -> Bool {
        !key.isEmpty && key != "." && key != ".." && key.utf8.count <= 255
            && !key.contains("/") && !key.contains("\\") && !key.utf8.contains(0)
    }

    func read<T: Decodable>(_ type: T.Type, group: Group, key: String, age: TimeInterval, now: Date = .now) -> T? {
        guard validKey(key), age >= 0 else { return nil }
        let url = directory.appendingPathComponent(group.rawValue).appendingPathComponent(key)
        let entry: Entry
        if let cached = memory[group]?[key] {
            entry = cached
        } else {
            guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let date = info.contentModificationDate, (0...age).contains(now.timeIntervalSince(date)),
                  let size = info.fileSize, size <= diskLimit, let data = try? Data(contentsOf: url) else { return nil }
            entry = Entry(data: data, created: date, accessed: now)
        }
        guard (0...age).contains(now.timeIntervalSince(entry.created)),
              let value = try? JSONDecoder().decode(type, from: entry.data) else { return nil }
        if memory[group]?[key] != nil {
            memory[group]?[key]?.accessed = now
        } else {
            retain(entry, key: key, group: group)
        }
        if now.timeIntervalSince(entry.accessed) > 30 || entry.accessed == now {
            var file = url
            var attributes = URLResourceValues()
            attributes.contentAccessDate = now
            try? file.setResourceValues(attributes)
        }
        return value
    }

    func write<T: Encodable>(_ value: T, group: Group, key: String, revision: Int) {
        guard validKey(key), revision == self.revision(group), let data = try? JSONEncoder().encode(value),
              !data.isEmpty, data.count <= diskLimit else { return }
        let folder = directory.appendingPathComponent(group.rawValue)
        let url = folder.appendingPathComponent(key)
        let now = Date()
        memory[group]?[key] = nil
        retain(Entry(data: data, created: now, accessed: now), key: key, group: group)
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            let keys: Set<URLResourceKey> = [.contentAccessDateKey, .fileSizeKey]
            let urls = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
            var total = data.count
            var entries: [(URL, Int, Date)] = []
            for file in urls where file.lastPathComponent != key {
                let info = try file.resourceValues(forKeys: keys)
                let lastRead = max(info.contentAccessDate ?? .distantPast,
                                   memory[group]?[file.lastPathComponent]?.accessed ?? .distantPast)
                entries.append((file, info.fileSize ?? 0, lastRead))
            }
            // Once a recent entry no longer fits, evict it and every older
            // one instead of keeping a smaller, less recently used item.
            var evictRemaining = false
            for (index, item) in entries.sorted(by: {
                $0.2 == $1.2 ? $0.0.lastPathComponent < $1.0.lastPathComponent : $0.2 > $1.2
            }).enumerated() {
                if evictRemaining || total + item.1 > diskLimit || index >= 255 {
                    evictRemaining = true
                    try? files.removeItem(at: item.0)
                } else {
                    total += item.1
                }
            }
        } catch { return }
    }
}
