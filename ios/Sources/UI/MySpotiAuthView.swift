import SwiftUI
import WebKit

struct MySpotiAuthView: View {
    let challenge: MySpoti.Challenge
    let finish: (URL?) -> Void

    var body: some View {
        NavigationStack {
            MySpotiAuthBrowser(challenge: challenge, finish: finish)
                .navigationTitle(challenge.url.host ?? "MySpoti")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Đóng") { finish(nil) }
                    }
                }
        }
    }
}

private struct MySpotiAuthBrowser: UIViewRepresentable {
    let challenge: MySpoti.Challenge
    let finish: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(expected: challenge.callback, finish: finish)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: challenge.url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let expected: URL
        let finish: (URL?) -> Void
        private var finished = false

        init(expected: URL, finish: @escaping (URL?) -> Void) {
            self.expected = expected
            self.finish = finish
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, !finished else {
                decisionHandler(.cancel)
                return
            }
            if action.targetFrame?.isMainFrame == true, matchesCallback(url) {
                finished = true
                decisionHandler(.cancel)
                finish(url)
            } else {
                decisionHandler(url.scheme == "https" || url.absoluteString == "about:blank" ? .allow : .cancel)
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil, action.request.url?.scheme == "https" {
                webView.load(action.request)
            }
            return nil
        }

        private func matchesCallback(_ url: URL) -> Bool {
            guard let actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let expected = URLComponents(url: expected, resolvingAgainstBaseURL: false),
                  actual.user == nil, actual.password == nil else { return false }
            return actual.scheme?.lowercased() == expected.scheme?.lowercased()
                && actual.host?.lowercased() == expected.host?.lowercased()
                && (actual.port ?? (actual.scheme == "https" ? 443 : -1))
                    == (expected.port ?? (expected.scheme == "https" ? 443 : -1))
                && actual.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    == expected.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                && (expected.queryItems ?? []).allSatisfy { (actual.queryItems ?? []).contains($0) }
        }
    }
}
