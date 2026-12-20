import SwiftUI
import UIKit

struct PlaylistCreationSheet: View {
    let suggestedTitle: String
    let create: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var saving = false
    @State private var error: String?

    init(suggestedTitle: String, create: @escaping (String) async throws -> Void) {
        self.suggestedTitle = suggestedTitle
        self.create = create
        _name = State(initialValue: suggestedTitle)
    }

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

                PlaylistNameField(name: $name, disabled: saving, submit: save)
                    .padding(.horizontal, 15)
                    .frame(minHeight: 55)
                    .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color(hex: 0x91E2D4).opacity(0.75), lineWidth: 1)
                            .allowsHitTesting(false)
                    }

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
        .appSheetBackground()
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .interactiveDismissDisabled(saving)
        .libraryError($error)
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

private struct PlaylistNameField: UIViewRepresentable {
    @Binding var name: String
    let disabled: Bool
    let submit: () -> Void

    func makeUIView(context: Context) -> NameTextField {
        let field = NameTextField()
        field.text = name
        field.placeholder = "Tên danh sách phát"
        field.accessibilityLabel = "Tên danh sách phát"
        field.clearButtonMode = .always
        field.returnKeyType = .done
        field.autocapitalizationType = .sentences
        field.font = .preferredFont(forTextStyle: .title3)
        field.adjustsFontForContentSizeCategory = true
        field.tintColor = UIColor(Color(hex: 0x91E2D4))
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: NameTextField, context: Context) {
        context.coordinator.parent = self
        if field.text != name { field.text = name }
        field.isEnabled = !disabled
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: PlaylistNameField
        init(parent: PlaylistNameField) { self.parent = parent }

        @objc func editingChanged(_ field: UITextField) { parent.name = field.text ?? "" }

        func textFieldShouldClear(_ textField: UITextField) -> Bool {
            parent.name = ""
            return true
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.submit()
            return false
        }
    }

    final class NameTextField: UITextField {
        private var didFocus = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !didFocus else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, !self.didFocus, self.becomeFirstResponder() else { return }
                self.didFocus = true
                self.selectedTextRange = self.textRange(from: self.beginningOfDocument, to: self.endOfDocument)
            }
        }
    }
}

struct PlaylistActionRow: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PlaylistActionLabel(title: title, subtitle: subtitle, icon: icon)
        }
        .buttonStyle(.plain)
    }
}

struct AnimatedGoogleShareIcon: View {
    var animated = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if animated && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let cycle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.6)
                iconCanvas(phase: cycle / 2.6)
            }
        } else {
            iconCanvas(phase: 0.75)
        }
    }

    private func iconCanvas(phase: Double) -> some View {
        // Material Symbols `share` (24x24): root node (6,12) connected to (18,5) & (18,19).
        let branchProgress: Double
        let targetPop: Double
        let rootPulse: Double
        if phase < 0.32 {
            let t = phase / 0.32
            let eased = t * t * (3 - 2 * t)
            branchProgress = 0.25 + 0.75 * eased
            targetPop = 0
            rootPulse = sin(t * .pi)
        } else if phase < 0.56 {
            let t = (phase - 0.32) / 0.24
            branchProgress = 1.0
            targetPop = sin(t * .pi)
            rootPulse = 0
        } else {
            branchProgress = 1.0
            targetPop = 0
            rootPulse = 0
        }

        return Canvas { context, size in
            let s = min(size.width, size.height) / 24.0
            let ox = (size.width - 24 * s) / 2
            let oy = (size.height - 24 * s) / 2
            func pt(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }

            let root = pt(6.0, 12.0)
            let top = pt(18.0 + 0.9 * targetPop, 5.2 - 0.9 * targetPop)
            let bottom = pt(18.0 + 0.9 * targetPop, 18.8 + 0.9 * targetPop)

            func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }

            var branches = Path()
            branches.move(to: root)
            branches.addLine(to: lerp(root, top, branchProgress))
            branches.move(to: root)
            branches.addLine(to: lerp(root, bottom, branchProgress))
            context.stroke(
                branches,
                with: .foreground,
                style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round)
            )

            let rootR = (2.9 + 0.55 * rootPulse) * s
            let nodeR = (2.85 + 0.55 * targetPop) * s
            for (center, radius) in [(root, rootR), (top, nodeR), (bottom, nodeR)] {
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: rect), with: .foreground)
            }
        }
        .frame(width: 22, height: 22)
    }
}

struct PlaylistActionLabel: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    var animated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 16) {
            Group {
                if icon == "square.and.arrow.up" && animated {
                    AnimatedGoogleShareIcon(animated: true)
                } else if animated && !reduceMotion {
                    TimelineView(.animation(minimumInterval: 0.05)) { timeline in
                        let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3)
                        Image(systemName: icon).offset(y: -2 * max(0, sin(phase * .pi * 2)))
                    }
                } else {
                    Image(systemName: icon)
                }
            }
            .font(.title3.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(width: 30)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
        }
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}

struct PlaylistActionSheet<Content: View>: View {
    @Environment(\.appLiquidGlass) private var glassEnabled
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
        if #available(iOS 26, *), glassEnabled {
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
                .appSheetBackground()
                .presentationCornerRadius(30)
        } else {
            actionList.appSheetBackground()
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
