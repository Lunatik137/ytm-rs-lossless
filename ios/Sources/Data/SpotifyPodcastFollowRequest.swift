import Foundation

struct SpotifyPodcastFollowRequest {
    let ids: [String]
    let following: Bool

    var method: String { following ? "PUT" : "DELETE" }
    var uris: [String] { ids.map { "spotify:show:\($0)" } }

    func send(_ request: (String, [URLQueryItem], String) async throws -> Void,
              webPlayer: () async throws -> Void) async throws {
        do {
            try await request("/v1/me/library", [.init(name: "uris", value: uris.joined(separator: ","))], method)
        } catch where Self.canFallback(from: error) {
            try Task.checkCancellation()
            do {
                try await request("/v1/me/shows", [.init(name: "ids", value: ids.joined(separator: ","))], method)
            } catch where Self.canFallback(from: error) {
                try Task.checkCancellation()
                try await webPlayer()
            }
        }
    }

    static func canFallback(from error: Error) -> Bool {
        let response = error as NSError
        return response.domain == "SpotifyEngine" && [400, 403, 404, 405].contains(response.code)
    }

    static func errorMessage(for error: Error) -> String {
        if let networkError = error as? URLError {
            switch networkError.code {
            case .userAuthenticationRequired: return "Phiên Spotify đã hết hạn. Hãy đăng nhập lại."
            case .notConnectedToInternet, .networkConnectionLost, .timedOut:
                return "Kết nối bị gián đoạn. Hãy kiểm tra mạng rồi thử lại."
            default: break
            }
        }
        let response = error as NSError
        if response.domain == "SpotifyEngine" {
            switch response.code {
            case 401: return "Phiên Spotify đã hết hạn. Hãy đăng nhập lại."
            case 403: return "Spotify từ chối quyền cập nhật thư viện. Hãy đăng nhập lại rồi thử lại."
            case 429: return response.localizedDescription
            default: break
            }
        }
        return "Không thể cập nhật theo dõi podcast. Hãy thử lại."
    }
}
