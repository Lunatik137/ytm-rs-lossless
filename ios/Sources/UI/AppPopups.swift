import SwiftUI

struct AppOptionsButton<Label: View, Content: View>: View {
    @State private var showing = false
    @ViewBuilder let label: () -> Label
    @ViewBuilder let content: (@escaping () -> Void) -> Content

    var body: some View {
        Button { showing = true } label: { label() }
            .buttonStyle(.plain)
            .sheet(isPresented: $showing) {
                PlaylistActionSheet {
                    content { showing = false }
                }
            }
    }
}

struct VerticalMoreIcon: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .rotationEffect(.degrees(90))
    }
}

private struct AppDialog<Actions: View>: View {
    let title: String
    let message: String?
    let close: () -> Void
    @ViewBuilder let actions: () -> Actions
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.64)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                panel
                ScrollView { panel }
            }
            .frame(maxWidth: 370)
            .padding(20)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
        .onAppear { focused = true }
    }

    private var panel: some View {
        VStack(spacing: 14) {
            Text(title)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focused)
            if let message, !message.isEmpty {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            actions()
        }
        .multilineTextAlignment(.center)
        .padding(22)
        .frame(maxWidth: .infinity)
        .background(Color(hex: 0x242730), in: RoundedRectangle(cornerRadius: 24))
        .shadow(color: .black.opacity(0.38), radius: 24, y: 10)
        .preferredColorScheme(.dark)
    }
}

private struct AppDialogModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let message: String?
    @Binding var isPresented: Bool
    let confirmTitle: String
    let cancelTitle: String
    let role: ButtonRole?
    let confirm: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!isPresented)
            .accessibilityHidden(isPresented)
            .overlay {
                if isPresented {
                    AppDialog(title: title, message: message, close: { isPresented = false }) {
                        if let confirm {
                            Button(confirmTitle, role: role) {
                                confirm()
                                isPresented = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                        Button(cancelTitle) { isPresented = false }
                            .font(.body.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: isPresented)
    }
}

extension View {
    func appDialog(_ title: String, message: String? = nil, isPresented: Binding<Bool>,
                   confirmTitle: String = "", cancelTitle: String = "Đóng", role: ButtonRole? = nil,
                   confirm: (() -> Void)? = nil) -> some View {
        modifier(AppDialogModifier(title: title, message: message, isPresented: isPresented,
                                   confirmTitle: confirmTitle, cancelTitle: cancelTitle, role: role, confirm: confirm))
    }
}
