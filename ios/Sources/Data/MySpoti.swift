import Foundation

enum MySpoti {
    typealias Fields = [String: Value]

    enum Value: Codable, Sendable {
        case text(String), bool(Bool), number(Int), list([Value]), object(Fields), null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null }
            else if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Int.self) { self = .number(value) }
            else if let value = try? container.decode(String.self) { self = .text(value) }
            else if let value = try? container.decode([Value].self) { self = .list(value) }
            else if let value = try? container.decode(Fields.self) { self = .object(value) }
            else { self = .null }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .text(value): try container.encode(value)
            case let .bool(value): try container.encode(value)
            case let .number(value): try container.encode(value)
            case let .list(value): try container.encode(value)
            case let .object(value): try container.encode(value)
            case .null: try container.encodeNil()
            }
        }

        var string: String {
            switch self {
            case let .text(value): return value
            case let .number(value): return String(value)
            default: return ""
            }
        }

        var isOn: Bool {
            switch self {
            case let .bool(value): return value
            case let .text(value): return value == "true"
            default: return false
            }
        }
    }

    struct Snapshot: Decodable, Sendable {
        var repos: [Repo] = []
        var entries: [Entry] = []
        var installed: [Installed] = []
    }

    struct Repo: Decodable, Identifiable, Sendable {
        let url: String
        let label: String
        var id: String { url }
    }

    struct Entry: Decodable, Sendable {
        let id: String
        let name: String
        let version: String
        let description: String
        let repoUrl: String

        enum CodingKeys: String, CodingKey {
            case id, name, version, description
            case repoUrl = "repo_url"
        }
    }

    struct Installed: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
        let version: String
        let description: String
        let enabled: Bool
        let status: String
        let settings: [Setting]
        let values: Fields
    }

    struct Setting: Decodable, Identifiable, Sendable {
        let key: String
        let type: String
        let label: String
        let description: String?
        let options: [String]
        let `default`: Value?
        var id: String { key }
    }

    struct Challenge: Decodable, Identifiable, Sendable {
        let id: String
        let extensionId: String
        let url: URL
        let callback: URL

        enum CodingKeys: String, CodingKey {
            case id, url, callback
            case extensionId = "extension"
        }
    }

    private struct Reply<T: Decodable>: Decodable {
        let data: T?
        let error: String?
    }

    private struct Stream: Decodable, Sendable {
        let id: String?
        let url: String
        let name: String
        let codec: String
        let lossless: Bool
        let bitDepth: Int?
        let sampleRate: Int?
        let bitrateKbps: Int?
        let durationMs: Int64?
        let headers: [[String]]
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func manage(_ action: String, _ fields: Fields = [:]) async throws -> Snapshot {
        let snapshot: Snapshot? = try await execute(action, fields)
        guard let snapshot else { throw Failure(message: "Không đọc được kho MySpoti.") }
        return snapshot
    }

    static func nctStatus() async throws -> Bool {
        let connected: Bool? = try await execute("nct_status", [:])
        return connected == true
    }

    static func nctLogin(account: String, password: String) async throws -> Bool {
        let connected: Bool? = try await execute("nct_login", ["account": .text(account), "password": .text(password)])
        return connected == true
    }

    static func nctLogout() async throws {
        let _: Bool? = try await execute("nct_logout", [:])
    }

    static func pendingAuth() async throws -> Challenge? {
        try await execute("auth_pending", [:])
    }

    static func finishAuth(_ challenge: Challenge, url: URL?) async throws {
        let _: Value? = try await execute("auth_finish", [
            "id": .text(challenge.id), "extension": .text(challenge.extensionId),
            "url": url.map { .text($0.absoluteString) } ?? .null
        ])
    }

    static func resolve(_ track: TrackItem, losslessOnly: Bool, provider: AudioSourceId? = nil) async throws -> ResolvedAudio? {
        let artists = LosslessMatching.splitArtists(track.artist)
        let fields: Fields = [
            "id": .text(track.id), "title": .text(track.title), "artist": .text(track.artist),
            "artists": .list(artists.map(Value.text)),
            "album": track.album.map(Value.text) ?? .null,
            "duration_ms": track.effectiveDurationSec > 0 ? .number(track.effectiveDurationSec * 1000) : .null,
            "isrc": track.isrc.map(Value.text) ?? .null, "explicit": .bool(track.explicit),
            "ahead": .bool(false), "again": .bool(false), "test": .bool(false)
        ]
        let stream: Stream? = try await execute("resolve", [
            "track": .object(fields), "lossless_only": .bool(losslessOnly),
            "extension_id": provider.map { .text($0.rawValue) } ?? .null
        ])
        guard let stream, let url = URL(string: stream.url) else { return nil }
        let expectedMs = Int64(track.effectiveDurationSec) * 1000
        if expectedMs > 0, let actualMs = stream.durationMs, actualMs > 0, abs(actualMs - expectedMs) > 12_000 {
            return nil
        }
        let headers = stream.headers.reduce(into: [String: String]()) { result, pair in
            guard pair.count == 2 else { return }
            result[pair[0]] = pair[1]
        }
        return ResolvedAudio(
            url: stream.url, codec: stream.codec.uppercased(), lossless: stream.lossless,
            bitDepth: stream.bitDepth, sampleRate: stream.sampleRate, bitrateKbps: stream.bitrateKbps,
            sourceLabel: stream.name, sourceId: stream.id == AudioSourceId.NCT.rawValue ? .NCT : .MYSPOTI, durationMs: stream.durationMs ?? 0,
            isHls: url.pathExtension.lowercased() == "m3u8", streamHost: url.host, httpHeaders: headers
        )
    }

    private static func execute<T: Decodable & Sendable>(_ action: String, _ fields: Fields) async throws -> T? {
        try Task.checkCancellation()
        let result = try await Task.detached(priority: .userInitiated) { () throws -> T? in
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )
            let directory = support.appendingPathComponent("MySpoti", isDirectory: true)
            var request = fields
            request["action"] = .text(action)
            let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
            guard let response = spotube_myspoti_execute(directory.path, json) else {
                throw Failure(message: "Không kết nối được với MySpoti.")
            }
            defer { spotube_myspoti_free(response) }
            let data = Data(bytes: response, count: strlen(response))
            let reply = try JSONDecoder().decode(Reply<T>.self, from: data)
            if let error = reply.error { throw Failure(message: error) }
            return reply.data
        }.value
        try Task.checkCancellation()
        return result
    }
}
