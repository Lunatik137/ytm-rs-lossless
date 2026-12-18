import SwiftUI

struct PlaylistCreationSheet: View {
    let suggestedTitle: String
    let create: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingName: Bool
    @State private var name = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 46, height: 44)
                        .playerGlass(cornerRadius: 14, interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Đóng")
                .disabled(saving)
                .frame(maxWidth: .infinity, alignment: .trailing)

                Text("Đặt tên danh sách phát")
                    .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                    .accessibilityAddTraits(.isHeader)

                TextField("Tên danh sách phát", text: $name, prompt: Text(suggestedTitle).foregroundColor(.white.opacity(0.55)))
                    .font(.title3.weight(.semibold))
                    .padding(15)
                    .frame(minHeight: 55)
                    .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color(hex: 0x91E2D4).opacity(editingName ? 0.75 : 0.28), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .tint(Color(hex: 0x91E2D4))
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .focused($editingName)
                    .onSubmit(save)
                    .disabled(saving)

                Button(action: save) {
                    HStack(spacing: 8) {
                        if saving { ProgressView().tint(Color(hex: 0x102832)) }
                        Text("Tạo").font(.headline)
                    }
                    .foregroundStyle(Color(hex: 0x102832))
                    .padding(.horizontal, 28)
                    .frame(minWidth: 136, minHeight: 50)
                    .background(Color(hex: 0x91E2D4), in: RoundedRectangle(cornerRadius: 17))
                }
                .buttonStyle(.plain)
                .disabled(saving)
                .frame(maxWidth: .infinity)
            }
            .padding(24)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .playlistSheetBackground()
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .interactiveDismissDisabled(saving)
        .libraryError($error)
        .task {
            await Task.yield()
            if !Task.isCancelled { editingName = true }
        }
    }

    private func save() {
        guard !saving else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        saving = true
        Task {
            defer { saving = false }
            do {
                try await create(trimmed.isEmpty ? suggestedTitle : trimmed)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    static func nextTitle(from titles: [String]) -> String {
        let existing = Set(titles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let base = "Danh sách phát của tôi"
        if !existing.contains(base.lowercased()) { return base }

        var index = 2
        while existing.contains("\(base.lowercased()) \(index)") { index += 1 }
        return "\(base) \(index)"
    }
}

struct PlaylistActionRow: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    if let subtitle {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PlaylistActionSheet<Content: View>: View {
    @State private var contentHeight: CGFloat = 240
    @ViewBuilder let content: () -> Content

    var body: some View {
        glassPresentation
            .preferredColorScheme(.dark)
            .presentationDetents([.height(contentHeight)])
            .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var glassPresentation: some View {
        if #available(iOS 26, *) {
            actionList
                .presentationBackground {
                    Color.clear.glassEffect(
                        .regular.tint(Color(hex: 0x101318).opacity(0.18)),
                        in: RoundedRectangle(cornerRadius: 30, style: .continuous)
                    )
                }
                .presentationCornerRadius(30)
        } else if #available(iOS 16.4, *) {
            actionList
                .presentationBackground(.regularMaterial)
                .presentationCornerRadius(30)
        } else {
            actionList.background(.regularMaterial)
        }
    }

    private var actionList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 14)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.height.rounded(.up)
                } action: { height in
                    contentHeight = height
                }
        }
    }
}
