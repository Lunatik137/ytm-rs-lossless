import SwiftUI
import WebKit

@MainActor
final class PodcastEmbedControls: ObservableObject {
    weak var webView: WKWebView?
    @Published fileprivate(set) var readyVideoMode: Bool?

    func setPlaying(_ playing: Bool) {
        let command = playing ? "resume" : "pause"
        webView?.evaluateJavaScript("window.podcast?.\(command)();")
    }

    func seek(to seconds: Int) {
        webView?.evaluateJavaScript("window.podcast?.seek(\(seconds));")
    }

    func playClip(from start: Int, to end: Int) {
        webView?.evaluateJavaScript("window.playPodcastClip?.(\(start), \(end));")
    }
}

struct SpotifyPodcastEmbed: UIViewRepresentable {
    let episode: SpotifyPodcastEpisode
    var preferVideo = false
    var playingAllowed = true
    var startPositionMs = 0
    var autoplayOnLoad = true
    var controls: PodcastEmbedControls?
    var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "podcastPlayback")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        controls?.webView = webView
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onProgress = onProgress
        coordinator.controls = controls
        guard SpotifyPodcastPayload.id(episode.id, type: "episode") == episode.id else { return }
        let uri = "spotify:episode:" + episode.id
        if coordinator.uri != uri || coordinator.preferVideo != preferVideo {
            let changingMode = coordinator.uri == uri
            let position = changingMode ? coordinator.positionMs : max(startPositionMs, 0)
            let autoplay = changingMode ? !coordinator.paused : autoplayOnLoad
            coordinator.uri = uri
            coordinator.preferVideo = preferVideo
            coordinator.playingAllowed = playingAllowed
            coordinator.positionMs = position
            webView.loadHTMLString(html(uri: uri, position: position, autoplay: autoplay),
                                   baseURL: URL(string: "https://open.spotify.com/"))
        } else if coordinator.playingAllowed != playingAllowed {
            coordinator.playingAllowed = playingAllowed
            webView.evaluateJavaScript("window.allowPlayback = \(playingAllowed); if (!window.allowPlayback) { window.podcast?.pause(); }")
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "podcastPlayback")
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func html(uri: String, position: Int, autoplay: Bool) -> String {
        """
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
          html,body {width:100%;height:100%;margin:0;background:#000;overflow:hidden;}
          #embed,iframe {width:100%;height:100%;border:0;}
        </style></head><body><div id="embed"></div>
        <script>
          window.allowPlayback = \(playingAllowed);
          function showFallback() {
            const frame = document.createElement('iframe');
            frame.src = '\(episode.embedURL.absoluteString)';
            frame.title = 'Spotify';
            frame.allow = 'autoplay; clipboard-write; encrypted-media; fullscreen; picture-in-picture';
            frame.allowFullscreen = true;
            document.getElementById('embed')?.replaceChildren(frame);
          }
          window.onSpotifyIframeApiReady = (api) => {
            const uri = '\(uri)';
            const preferVideo = \(preferVideo);
            const position = \(max(position, 0) / 1000);
            api.createController(document.getElementById('embed'),
                {uri, width:'100%', height:'100%'}, (player) => {
              window.podcast = player;
              let clipEnd = null;
              let clipStart = null;
              window.playPodcastClip = (start, end) => {
                clipStart = start * 1000;
                clipEnd = end * 1000;
                player.seek(start);
                player.resume();
              };
              let configured = !preferVideo && position === 0;
              player.addListener('ready', () => {
                if (!configured) {
                  configured = true;
                  player.loadEntity(uri, preferVideo, position);
                }
                window.webkit.messageHandlers.podcastPlayback.postMessage({uri, video: preferVideo, ready: true});
                if (window.allowPlayback && \(autoplay)) {
                  player.play();
                }
              });
              player.addListener('playback_update', ({data}) => {
                if (clipStart !== null && data.position >= clipStart && data.position < clipEnd) {
                  clipStart = null;
                }
                if (clipEnd !== null && clipStart === null && data.position >= clipEnd) {
                  clipEnd = null;
                  player.pause();
                }
                if (!window.allowPlayback && data.isPaused === false) player.pause();
                window.webkit.messageHandlers.podcastPlayback.postMessage({
                  uri: data.playingURI || uri, position: data.position, duration: data.duration,
                  paused: data.isPaused, buffering: data.isBuffering, video: preferVideo
                });
              });
            });
          };
        </script><script src="https://open.spotify.com/embed/iframe-api/v1" onerror="showFallback()" async></script></body></html>
        """
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var uri: String?
        var preferVideo = false
        var playingAllowed = true
        var positionMs = 0
        var paused = true
        weak var controls: PodcastEmbedControls?
        var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                  let playing = body["uri"] as? String, playing == uri, body["video"] as? Bool == preferVideo else { return }
            if body["ready"] as? Bool == true {
                controls?.readyVideoMode = preferVideo
                return
            }
            guard let position = body["position"] as? Int, let duration = body["duration"] as? Int,
                  position >= 0, duration > 0,
                  let paused = body["paused"] as? Bool, let buffering = body["buffering"] as? Bool else { return }
            positionMs = position
            self.paused = paused
            onProgress(.init(positionMs: position, durationMs: duration, paused: paused, buffering: buffering))
        }
    }
}
