import Foundation
import UIKit

enum SpotifyPicture {
    static func embed(track: TrackItem, file: URL, format: String) async {
        guard ["flac", "mp3"].contains(format),
              let url = ArtworkURL.remote(track.thumb), url.host == "i.scdn.co",
              let image = await ArtworkLoader.shared.image(from: [url], maximumPixels: 1500),
              let jpeg = image.jpegData(compressionQuality: 0.9), jpeg.count <= 1_048_576,
              !Task.isCancelled else { return }
        try? insert(jpeg, width: Int(image.size.width), height: Int(image.size.height), file: file, format: format)
    }

    // Stream the audio unchanged into a sibling file. Failed artwork writes leave the download intact.
    static func insert(_ jpeg: Data, width: Int, height: Int, file: URL, format: String) throws {
        let fm = FileManager.default
        let temp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".part")
        defer { try? fm.removeItem(at: temp) }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var header = Data()
        func number(_ value: Int, shift: Int = 8) {
            for i in (0...3).reversed() {
                header.append(UInt8((value >> (i * shift)) & ((1 << shift) - 1)))
            }
        }
        if format == "flac" {
            guard var info = try input.read(upToCount: 42), info.count == 42,
                  info.prefix(4) == Data("fLaC".utf8), info[4] & 127 == 0,
                  info[5] == 0, info[6] == 0, info[7] == 34 else { return }
            let last = Int(info[4] & 128)
            info[4] = 0
            header.append(info)
            number(((last | 6) << 24) | (42 + jpeg.count))
            number(3)
            number(10)
            header.append(Data("image/jpeg".utf8))
            for n in [0, width, height, 24, 0, jpeg.count] { number(n) }
        } else {
            guard let tag = try input.read(upToCount: 10), tag.count == 10 else { return }
            var version: UInt8 = 3
            var old = 0
            if tag.prefix(3) == Data("ID3".utf8) {
                guard (3...4).contains(tag[3]), tag[5] == 0, tag.dropFirst(6).allSatisfy({ $0 < 128 }) else { return }
                version = tag[3]
                old = tag.dropFirst(6).reduce(0) { $0 * 128 + Int($1) }
                guard old <= 16_777_216, try input.seekToEnd() >= UInt64(old + 10) else { return }
                try input.seek(toOffset: 10)
            } else {
                try input.seek(toOffset: 0)
            }
            header.append(Data("ID3".utf8))
            header.append(contentsOf: [version, 0, 0])
            number(old + 24 + jpeg.count, shift: 7)
            header.append(Data("APIC".utf8))
            number(jpeg.count + 14, shift: version == 4 ? 7 : 8)
            header.append(contentsOf: [0, 0, 0])
            header.append(Data("image/jpeg".utf8))
            header.append(contentsOf: [0, 3, 0])
        }
        try header.write(to: temp, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        try output.seekToEnd()
        try output.write(contentsOf: jpeg)
        while let chunk = try input.read(upToCount: 128 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        try output.close()
        _ = try fm.replaceItemAt(file, withItemAt: temp)
    }
}
