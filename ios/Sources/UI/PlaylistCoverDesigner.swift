import PhotosUI
import SwiftUI
import UIKit

struct PlaylistCoverDesigner: View {
    private enum Tool: String, CaseIterable, Identifiable {
        case label, text, image, background, stickers
        var id: Self { self }

        var title: String {
            switch self {
            case .label: return "Nhãn"
            case .text: return "Văn bản"
            case .image: return "Hình ảnh"
            case .background: return "Nền"
            case .stickers: return "Nhãn dán"
            }
        }

        var icon: String {
            switch self {
            case .label: return "tag"
            case .text: return "textformat"
            case .image: return "photo"
            case .background: return "circle.lefthalf.filled"
            case .stickers: return "sparkles"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var design: CoverDesign
    @State private var tool: Tool?
    @State private var photo: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var confirmingDiscard = false
    @State private var selectedStickerID: UUID?
    @State private var error: String?
    private let accent: Color
    private let onSave: (Data) throws -> Void

    init(title: String, platform: PlatformMode, onSave: @escaping (Data) throws -> Void) {
        let accent = AppColors.providerAccent(platform)
        self.accent = accent
        self.onSave = onSave
        _design = State(initialValue: CoverDesign(title: title, labelColor: accent))
    }

    var body: some View {
        GeometryReader { bounds in
            let size = max(1, min(428, bounds.size.width - 36, bounds.size.height * 0.59))
            VStack(spacing: 0) {
                header
                    .padding(16)

                ScrollView {
                    VStack(spacing: 18) {
                        CoverDesignCanvas(design: $design, size: size, editable: true) { id in
                            selectedStickerID = id
                            tool = .stickers
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("Xem trước ảnh bìa")

                        if let tool {
                            if tool != .background {
                                Text("Kéo các lớp trên ảnh để đổi vị trí.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            inspector(tool)
                                .frame(maxWidth: 510)
                                .padding(16)
                                .playerGlass(cornerRadius: 18)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)

                toolBar
            }
        }
        .background(Color(hex: 0x171922).ignoresSafeArea())
        .tint(accent)
        .interactiveDismissDisabled()
        .alert("Bạn có chắc muốn bỏ thay đổi?", isPresented: $confirmingDiscard) {
            Button("Bỏ thay đổi", role: .destructive) { dismiss() }
            Button("Tiếp tục chỉnh sửa", role: .cancel) {}
        } message: {
            Text("Bản nháp ảnh bìa chưa lưu sẽ bị mất.")
        }
        .libraryError($error)
        .task(id: photo) {
            loadingPhoto = photo != nil
            guard let photo else { return }
            do {
                guard let source = try await photo.loadTransferable(type: Data.self),
                      let data = await Task.detached(priority: .userInitiated, operation: {
                          PlaylistCoverImage.thumbnailData(from: source)
                      }).value,
                      let image = UIImage(data: data) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard !Task.isCancelled else { return }
                design.photo = image
                loadingPhoto = false
            } catch {
                guard !Task.isCancelled else { return }
                loadingPhoto = false
                self.error = "Không thể đọc ảnh đã chọn."
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button("Hủy") { confirmingDiscard = true }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            Text("Tạo ảnh bìa")
                .font(.system(.headline, design: .rounded, weight: .bold))
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Button("Lưu", action: save)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 15)
                .frame(minHeight: 44)
                .playerGlass(cornerRadius: 15, tint: accent.opacity(0.2), interactive: true)
                .disabled(loadingPhoto)
        }
        .buttonStyle(.plain)
    }

    private var toolBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Tool.allCases) { option in
                    let selected = option == tool
                    Button {
                        tool = selected ? nil : option
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: option.icon).font(.body.weight(.semibold)).accessibilityHidden(true)
                            Text(option.title).font(.caption.weight(.medium))
                        }
                        .foregroundStyle(selected ? accent : Color.primary)
                        .padding(.horizontal, 8)
                        .frame(minWidth: 58, minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .playerGlass(cornerRadius: 21)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func inspector(_ option: Tool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch option {
            case .label:
                TextField("Nội dung nhãn", text: $design.label)
                    .textFieldStyle(.roundedBorder)
                ColorPicker("Màu nhãn", selection: $design.labelColor, supportsOpacity: false)
            case .text:
                TextField("Chữ trên ảnh bìa", text: $design.title, axis: .vertical)
                    .lineLimit(1...3)
                    .textFieldStyle(.roundedBorder)
                Picker("Kiểu chữ", selection: $design.font) {
                    ForEach(CoverDesign.FontStyle.allCases) { option in Text(option.title).tag(option) }
                }
                .pickerStyle(.segmented)
                Slider(value: $design.textSize, in: 0.045...0.14) { Text("Cỡ chữ") }
                ColorPicker("Màu chữ", selection: $design.textColor, supportsOpacity: false)
                Toggle("Bóng chữ", isOn: $design.textShadow)
            case .image:
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("Chọn ảnh từ thư viện", systemImage: "photo.on.rectangle")
                }
                .disabled(loadingPhoto)
                if loadingPhoto {
                    ProgressView().accessibilityLabel("Đang đọc ảnh")
                }
                if design.photo != nil {
                    Picker("Khung ảnh", selection: $design.photoMask) {
                        ForEach(CoverDesign.PhotoMask.allCases) { option in Text(option.title).tag(option) }
                    }
                    .pickerStyle(.segmented)
                    if design.photoMask != .full {
                        Slider(value: $design.photoSize, in: 0.2...0.9) { Text("Kích thước ảnh") }
                    }
                    Toggle("Đen trắng", isOn: $design.monochromePhoto)
                    Button("Gỡ ảnh", role: .destructive) { design.photo = nil; photo = nil }
                }
            case .background:
                ColorPicker("Màu nền", selection: $design.startColor, supportsOpacity: false)
                Toggle("Chuyển màu", isOn: $design.gradient)
                if design.gradient {
                    ColorPicker("Màu thứ hai", selection: $design.endColor, supportsOpacity: false)
                }
            case .stickers:
                stickerTools
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stickerTools: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CoverDesign.StickerMark.allCases) { mark in
                        Button {
                            let sticker = CoverDesign.Sticker(mark: mark)
                            design.stickers.append(sticker)
                            selectedStickerID = sticker.id
                        } label: {
                            Text(mark.rawValue)
                                .font(.title2.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Thêm nhãn dán \(mark.title)")
                    }
                }
            }
            if let id = selectedStickerID, let index = design.stickers.firstIndex(where: { $0.id == id }) {
                ColorPicker("Màu nhãn dán", selection: $design.stickers[index].color, supportsOpacity: false)
                Slider(value: $design.stickers[index].size, in: 0.06...0.38) { Text("Kích thước nhãn dán") }
                Button("Gỡ nhãn dán đã chọn", role: .destructive) {
                    design.stickers.removeAll { $0.id == id }
                    selectedStickerID = design.stickers.last?.id
                }
            }
        }
    }

    private func save() {
        let renderer = ImageRenderer(content: CoverDesignCanvas(design: .constant(design), size: 512))
        renderer.scale = 1
        renderer.isOpaque = true
        guard let data = renderer.uiImage?.jpegData(compressionQuality: 0.86) else {
            error = "Không thể lưu ảnh bìa."
            return
        }
        do {
            try onSave(data)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct CoverDesign {
    enum FontStyle: String, CaseIterable, Identifiable {
        case rounded, serif, monospaced
        var id: Self { self }
        var title: String {
            switch self {
            case .rounded: return "Bo tròn"
            case .serif: return "Có chân"
            case .monospaced: return "Đơn cách"
            }
        }
        var design: Font.Design {
            switch self {
            case .rounded: return .rounded
            case .serif: return .serif
            case .monospaced: return .monospaced
            }
        }
    }

    enum PhotoMask: String, CaseIterable, Identifiable {
        case square, rounded, circle, full
        var id: Self { self }
        var title: String {
            switch self {
            case .square: return "Vuông"
            case .rounded: return "Bo góc"
            case .circle: return "Tròn"
            case .full: return "Phủ nền"
            }
        }
    }

    enum StickerMark: String, CaseIterable, Identifiable {
        case star = "✦", heart = "♥", note = "♫", moon = "☾", flower = "✿", diamond = "◆"
        var id: Self { self }
        var title: String {
            switch self {
            case .star: return "ngôi sao"
            case .heart: return "trái tim"
            case .note: return "nốt nhạc"
            case .moon: return "mặt trăng"
            case .flower: return "hoa"
            case .diamond: return "hình thoi"
            }
        }
    }

    struct Sticker: Identifiable {
        let id = UUID()
        let mark: StickerMark
        var position = CGPoint(x: 0.76, y: 0.23)
        var color = Color.white
        var size = 0.17
    }

    var title: String
    var labelColor: Color
    var label = ""
    var labelPosition = CGPoint(x: 0.5, y: 0.28)
    var titlePosition = CGPoint(x: 0.5, y: 0.63)
    var font: FontStyle = .rounded
    var textSize = 0.085
    var textColor = Color.white
    var textShadow = true
    var startColor = Color(hex: 0x292A43)
    var endColor = Color(hex: 0x62416E)
    var gradient = true
    var photo: UIImage?
    var photoMask: PhotoMask = .rounded
    var photoSize = 0.52
    var monochromePhoto = false
    var photoPosition = CGPoint(x: 0.5, y: 0.40)
    var stickers: [Sticker] = []
}

private struct CoverDesignCanvas: View {
    @Binding var design: CoverDesign
    let size: CGFloat
    var editable = false
    var onSelectSticker: ((UUID) -> Void)?

    var body: some View {
        ZStack {
            if design.gradient {
                LinearGradient(colors: [design.startColor, design.endColor], startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                design.startColor
            }

            if let photo = design.photo {
                if design.photoMask == .full {
                    coverImage(photo, side: size)
                } else {
                    let side = size * design.photoSize
                    coverImage(photo, side: side)
                        .clipShape(RoundedRectangle(cornerRadius: photoCorner(side: side)))
                        .modifier(layer(at: $design.photoPosition))
                }
            }

            if !design.label.isEmpty {
                Text(design.label)
                    .font(.system(size: size * 0.038, weight: .heavy, design: .monospaced))
                    .padding(.horizontal, size * 0.035)
                    .padding(.vertical, size * 0.017)
                    .foregroundStyle(.black)
                    .background(design.labelColor, in: Capsule())
                    .lineLimit(1)
                    .frame(maxWidth: size * 0.89)
                    .modifier(layer(at: $design.labelPosition))
            }

            Text(design.title)
                .font(.system(size: size * design.textSize, weight: .bold, design: design.font.design))
                .foregroundStyle(design.textColor)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.55)
                .shadow(color: .black.opacity(design.textShadow ? 0.55 : 0), radius: size * 0.013, y: size * 0.005)
                .frame(maxWidth: size * 0.86)
                .modifier(layer(at: $design.titlePosition))

            ForEach($design.stickers) { $sticker in
                Text(sticker.mark.rawValue)
                    .font(.system(size: size * sticker.size, weight: .semibold))
                    .foregroundStyle(sticker.color)
                    .contentShape(Rectangle())
                    .onTapGesture { onSelectSticker?(sticker.id) }
                    .modifier(layer(at: $sticker.position))
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .coordinateSpace(name: "playlistCoverCanvas")
    }

    private func coverImage(_ image: UIImage, side: CGFloat) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: side, height: side)
            .clipped()
            .saturation(design.monochromePhoto ? 0 : 1)
            .accessibilityHidden(true)
    }

    private func photoCorner(side: CGFloat) -> CGFloat {
        switch design.photoMask {
        case .rounded: return side * 0.12
        case .circle: return side / 2
        case .square, .full: return 0
        }
    }

    private func layer(at position: Binding<CGPoint>) -> CoverLayerPosition {
        CoverLayerPosition(position: position, size: size, editable: editable)
    }
}

private struct CoverLayerPosition: ViewModifier {
    @Binding var position: CGPoint
    let size: CGFloat
    let editable: Bool
    @GestureState private var translation = CGSize.zero

    func body(content: Content) -> some View {
        let preview = moved(by: translation)
        return content
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named("playlistCoverCanvas"))
                    .updating($translation) { value, state, _ in state = value.translation }
                    .onEnded { position = moved(by: $0.translation) },
                including: editable ? .all : .none
            )
            .position(x: preview.x * size, y: preview.y * size)
    }

    private func moved(by delta: CGSize) -> CGPoint {
        CGPoint(x: min(0.96, max(0.04, position.x + delta.width / size)),
                y: min(0.96, max(0.04, position.y + delta.height / size)))
    }
}
