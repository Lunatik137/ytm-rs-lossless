import AVFoundation
import SwiftUI

@MainActor
final class PodcastVideoOptions: ObservableObject {
    @Published private(set) var manifest = PodcastVideoManifest()
    @Published var height = 0
    @Published var language = ""
    @Published private(set) var nativeLanguages: [String: String] = [:]
    private weak var item: AVPlayerItem?
    private var group: AVMediaSelectionGroup?
    private var tracks: [String: AVMediaSelectionOption] = [:]
    private var sizes: [Int: CGSize] = [:]

    var languages: [String: String] {
        if item != nil { return nativeLanguages }
        let locale = Locale(identifier: "vi")
        return Dictionary(uniqueKeysWithValues: manifest.subtitles.keys.map { code in
            let name = locale.localizedString(forIdentifier: code) ?? code
            return (code, name.prefix(1).uppercased() + name.dropFirst())
        })
    }

    func update(_ value: PodcastVideoManifest) {
        if manifest != value { manifest = value }
        if !value.heights.contains(height), height != 0 { height = 0 }
        if !language.isEmpty, languages[language] == nil { language = "" }
    }

    func inspect(_ current: AVPlayerItem) async {
        guard let asset = current.asset as? AVURLAsset else { return }
        item = current
        let variants = (try? await asset.load(.variants)) ?? []
        let captions = try? await asset.loadMediaSelectionGroup(for: .legible)
        guard !Task.isCancelled, item === current else { return }
        sizes.removeAll()
        for variant in variants {
            guard let size = variant.videoAttributes?.presentationSize,
                  size.height.isFinite, size.height >= 96, size.height <= 8640 else { continue }
            sizes[Int(size.height)] = size
        }
        group = captions
        tracks.removeAll()
        for (index, track) in (captions?.options ?? []).enumerated() {
            tracks["native-\(index)"] = track
        }
        nativeLanguages = tracks.mapValues(\.displayName)
        update(PodcastVideoManifest(heights: Array(sizes.keys)))
    }

    func selectHeight(_ value: Int, embed: PodcastEmbedControls?) {
        guard height != value else { return }
        height = value
        if let item {
            item.preferredMaximumResolution = sizes[value] ?? .zero
        } else {
            embed?.retryVideo()
        }
    }

    func selectLanguage(_ code: String) {
        if let item, let group {
            if let track = tracks[code] { item.select(track, in: group) }
            else { item.selectMediaOptionAutomatically(in: group) }
        }
        language = code
    }
}

struct PodcastVideoSettings: View {
    @ObservedObject var options: PodcastVideoOptions
    let embed: PodcastEmbedControls?
    @Binding var enabled: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var section: Section?

    private enum Section: String {
        case quality = "Chất lượng video"
        case language = "Ngôn ngữ phụ đề"
    }

    private func row(_ title: String, symbol: String, value: String? = nil,
                     checked: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).frame(width: 24)
                Text(title).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                Spacer()
                if let value {
                    Text(value).font(.subheadline).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                } else if checked {
                    Image(systemName: "checkmark").font(.headline).foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 16).frame(minHeight: 58).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    var body: some View {
        VStack(spacing: 18) {
            Text(section?.rawValue ?? "Cài đặt video").font(.headline)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .leading) {
                    Button {
                        if section == nil { dismiss() } else { section = nil }
                    } label: {
                        Image(systemName: section == nil ? "xmark" : "chevron.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(section == nil ? "Đóng" : "Quay lại")
                }
            ScrollView {
                VStack(spacing: 0) {
                    switch section {
                    case nil:
                        row(Section.quality.rawValue, symbol: "slider.horizontal.3",
                            value: PodcastVideoManifest.qualityLabel(options.height)) { section = .quality }
                        Divider()
                        row(Section.language.rawValue, symbol: "captions.bubble",
                            value: enabled ? options.languages[options.language] ?? "Tự động" : "Tắt") { section = .language }
                    case .quality:
                        row("Tự động", symbol: "sparkles", checked: options.height == 0) {
                            options.selectHeight(0, embed: embed)
                            dismiss()
                        }
                        ForEach(options.manifest.heights, id: \.self) { height in
                            row(PodcastVideoManifest.qualityLabel(height), symbol: "rectangle", checked: options.height == height) {
                                options.selectHeight(height, embed: embed)
                                dismiss()
                            }
                        }
                    case .language:
                        row("Tắt", symbol: "captions.bubble", checked: !enabled) { enabled = false; dismiss() }
                        row("Tự động", symbol: "globe", checked: enabled && options.language.isEmpty) {
                            options.selectLanguage("")
                            enabled = true
                            dismiss()
                        }
                        ForEach(options.languages.keys.sorted(), id: \.self) { code in
                            row(options.languages[code] ?? code, symbol: "character.bubble",
                                checked: enabled && options.language == code) {
                                options.selectLanguage(code)
                                enabled = true
                                dismiss()
                            }
                        }
                    }
                }
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                if section == .quality && options.manifest.heights.isEmpty {
                    Text("Video này hiện chỉ hỗ trợ chất lượng tự động.").font(.footnote).foregroundStyle(.secondary).padding()
                } else if section == .language && options.languages.isEmpty {
                    Text("Chưa có ngôn ngữ phụ đề để chọn cho tập này.").font(.footnote).foregroundStyle(.secondary).padding()
                }
            }
        }
        .padding(.horizontal, 18).padding(.top, 18)
        .foregroundStyle(.white).preferredColorScheme(.dark)
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}
