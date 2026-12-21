import SwiftUI
import WebKit

@MainActor
final class PodcastEmbedControls: ObservableObject {
    weak var webView: WKWebView?
    fileprivate var videoFrame: WKFrameInfo?
    @Published fileprivate(set) var readyVideoMode: Bool?
    @Published fileprivate(set) var videoFailed = false
    fileprivate var retryCount = 0

    func retryVideo() {
        retryCount &+= 1
        videoFailed = false
    }

    var backgroundAudio = PodcastBackgroundPlayback()

    func continueAudio() {
        guard readyVideoMode == false, let webView else { return }
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        webView.evaluateJavaScript("window.preparePodcastAudio?.();")
    }

    func requestPictureInPicture(manual: Bool = false) {
        guard let webView else { return }
        if let videoFrame {
            webView.evaluateJavaScript("window.requestPodcastPiP?.(\(manual));", in: videoFrame, in: .page) { result in
                if case .failure = result { webView.evaluateJavaScript("window.podcastBackground?.(\(manual));") }
            }
        } else {
            webView.evaluateJavaScript("window.podcastBackground?.(\(manual));")
        }
    }

    func setPlaying(_ playing: Bool) {
        if !playing { backgroundAudio.cancel() }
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
    var allowsPictureInPicture = false
    var automaticPictureInPicture = false
    var backgroundAudioEnabled = false
    var muted = false
    var previewLimitMs: Int? = nil
    var controls: PodcastEmbedControls?
    var onCaptions: (([PodcastPreviewCue]) -> Void)?
    var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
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
        coordinator.onCaptions = onCaptions
        coordinator.onProgress = onProgress
        coordinator.controls = controls
        guard SpotifyPodcastPayload.id(episode.id, type: "episode") == episode.id else { return }
        let uri = "spotify:episode:" + episode.id
        let retryCount = controls?.retryCount ?? 0
        if coordinator.uri != uri || coordinator.preferVideo != preferVideo || coordinator.retryCount != retryCount {
            let changingMode = coordinator.uri == uri && coordinator.preferVideo != preferVideo
            coordinator.retryCount = retryCount
            let position = changingMode ? coordinator.positionMs : max(startPositionMs, 0)
            let autoplay = changingMode ? !coordinator.paused : autoplayOnLoad
            coordinator.uri = uri
            coordinator.preferVideo = preferVideo
            coordinator.playingAllowed = playingAllowed
            coordinator.muted = muted
            coordinator.positionMs = position
            if let controls, controls.readyVideoMode != nil || controls.videoFailed {
                Task { @MainActor in
                    controls.readyVideoMode = nil
                    controls.videoFailed = false
                }
            }
            controls?.videoFrame = nil
            let scripts = webView.configuration.userContentController
            scripts.removeAllUserScripts()
            scripts.addUserScript(WKUserScript(source: mediaScript, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: false))
            webView.loadHTMLString(html(uri: uri, position: position, autoplay: autoplay),
                                   baseURL: URL(string: "https://open.spotify.com/"))
        } else if coordinator.playingAllowed != playingAllowed {
            coordinator.playingAllowed = playingAllowed
            webView.evaluateJavaScript("window.setPlaybackAllowed?.(\(playingAllowed));")
        }
        if coordinator.muted != muted {
            coordinator.muted = muted
            webView.evaluateJavaScript("window.setPodcastOptions?.(\(muted));")
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "podcastPlayback")
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private var mediaScript: String {
        """
        (() => {
          if (window === window.top || location.hostname !== 'open.spotify.com' ||
              !location.pathname.startsWith('/embed/')) return;
          const videoOnly = \(preferVideo);
          let pipAllowed = \(allowsPictureInPicture);
          let automaticPiP = \(automaticPictureInPicture && playingAllowed);
          let muted = \(muted);
          let current = null;
          const style = document.createElement('style');
          // Keep the original video attached to its player while suppressing sibling overlays.
          style.textContent = videoOnly ?
            'body *:not(video):not(:has(video)),body *::before,body *::after,body::before,body::after' +
            '{visibility:hidden!important;pointer-events:none!important;}' +
            'body,body *:has(video){color:transparent!important;text-shadow:none!important;}' +
            'body *:has(video),video{visibility:visible!important;opacity:1!important;filter:none!important;' +
            'background:transparent!important;box-shadow:none!important;outline:none!important;}' +
            'video{object-fit:contain!important;width:100%!important;height:100%!important;}' +
            'video::-webkit-media-controls{display:none!important;}' :
            'a[href*="open.spotify.com"],[data-testid="save-on-spotify-button"],[data-testid="spotify-logo"]' +
            '{display:none!important;}';
          const install = () => {
            if (!style.isConnected) (document.head || document.documentElement)?.appendChild(style);
          };
          install();
          new MutationObserver(install).observe(document, {childList:true, subtree:true});
          const captionSources = new WeakSet();
          const watchCaptions = media => {
            if (!media.textTracks || captionSources.has(media)) return;
            captionSources.add(media);
            let selected, sent = 0;
            const report = () => {
              if (!selected?.cues?.length || selected.cues.length === sent || !media.isConnected) return;
              sent = selected.cues.length;
              if (sent > 20000) return;
              const lines = Array.from(selected.cues, cue => ({
                startMs: Math.round(cue.startTime * 1000), endMs: Math.round(cue.endTime * 1000),
                text: cue.getCueAsHTML?.().textContent || cue.text
              }));
              window.webkit.messageHandlers.podcastPlayback.postMessage({captionID:'\(episode.id)', lines});
            };
            const select = () => {
              if (selected) return;
              const tracks = Array.from(media.textTracks).filter(t => ['captions','subtitles'].includes(t.kind));
              selected = tracks.find(t => t.mode === 'showing') ||
                tracks.find(t => t.language === navigator.language) || tracks[0];
              if (!selected) return;
              selected.addEventListener('cuechange', report);
              selected.mode = 'hidden';
              report();
            };
            media.textTracks.addEventListener('addtrack', select);
            media.addEventListener('timeupdate', report);
            select();
          };
          const configure = media => {
            if (!(media instanceof HTMLMediaElement)) return;
            if (videoOnly && \(onCaptions != nil)) watchCaptions(media);
            if (media.muted !== muted) media.muted = muted;
            if (!(media instanceof HTMLVideoElement)) return;
            if (videoOnly && media.controls) media.controls = false;
            media.playsInline = true;
            media.autoPictureInPicture = automaticPiP;
          };
          const prepareAudio = () => {
            try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch (_) {}
          };
          const inPiP = video => video.webkitPresentationMode === 'picture-in-picture' ||
            document.pictureInPictureElement === video;
          let requesting = false;
          let resumeUntil = 0;
          const onPresentationChange = event => {
            const video = event.target;
            if (!(video instanceof HTMLVideoElement) || !inPiP(video)) return;
            requesting = false;
            // WebKit can pause inline playback while handing the video to PiP.
            if (video === current && video.paused && !video.ended && performance.now() < resumeUntil) {
              video.play().catch(() => {});
            }
            resumeUntil = 0;
          };
          document.addEventListener('webkitpresentationmodechanged', onPresentationChange, true);
          document.addEventListener('enterpictureinpicture', onPresentationChange, true);
          const enter = (manual = false) => {
            if (!pipAllowed || (!manual && !automaticPiP) || requesting) return;
            const video = Array.from(document.querySelectorAll('video')).find(v =>
              v.isConnected && !v.paused && !v.ended && v.readyState >= 2 && v.videoWidth > 0) ||
              (current?.isConnected ? current : document.querySelector('video'));
            if (!video || inPiP(video) || video.disablePictureInPicture || video.ended ||
                video.readyState < 2 || (!manual && video.paused)) return;
            current = video;
            resumeUntil = video.paused ? 0 : performance.now() + 1800;
            prepareAudio();
            const standard = () => {
              if (inPiP(video) || !video.requestPictureInPicture || video.ended ||
                  (!manual && (!automaticPiP || video.paused))) return;
              requesting = true;
              video.requestPictureInPicture().catch(() => {}).finally(() => { requesting = false; });
            };
            if (typeof video.webkitSetPresentationMode === 'function' &&
                video.webkitSupportsPresentationMode?.('picture-in-picture') !== false) {
              try {
                requesting = true;
                video.webkitSetPresentationMode('picture-in-picture');
                setTimeout(() => {
                  if (!requesting) return;
                  requesting = false;
                  standard();
                }, 450);
                return;
              } catch (_) { requesting = false; }
            }
            standard();
          };
          if (automaticPiP) {
            try { navigator.mediaSession?.setActionHandler('enterpictureinpicture', () => enter()); } catch (_) {}
          }
          window.requestPodcastPiP = enter;
          document.addEventListener('visibilitychange', () => { if (document.hidden) enter(); });
          for (const event of ['loadedmetadata','play','playing']) {
            document.addEventListener(event, e => {
              const media = e.target;
              configure(media);
              if (!(media instanceof HTMLVideoElement)) return;
              if (event === 'playing' || !current?.isConnected) current = media;
              if (pipAllowed) {
                if (automaticPiP) prepareAudio();
                window.webkit.messageHandlers.podcastPlayback.postMessage({videoFrame: '\(episode.id)'});
                if (event === 'playing') window.parent.postMessage({podcastVideoPlaying:true}, 'https://open.spotify.com');
              }
            }, true);
          }
          window.addEventListener('message', event => {
            if (event.source !== window.parent) return;
            if (event.data?.podcastAudioPlayback === true) { prepareAudio(); return; }
            if (event.data?.podcastBackground === true) { enter(event.data.manual === true); return; }
            if (typeof event.data?.podcastMuted !== 'boolean') return;
            automaticPiP = event.data.automaticPiP === true;
            pipAllowed = event.data.allowPodcastPiP === true;
            if (!automaticPiP) resumeUntil = 0;
            muted = event.data.podcastMuted;
            document.querySelectorAll('video, audio').forEach(configure);
          });
          window.parent.postMessage({podcastAudioReady:true}, 'https://open.spotify.com');
        })();
        """
    }

    private func html(uri: String, position: Int, autoplay: Bool) -> String {
        let fallbackURL = (preferVideo ? episode.videoEmbedURL : episode.embedURL).absoluteString
        return """
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <link rel="preconnect" href="https://embed-cdn.spotifycdn.com">
        <link rel="preconnect" href="https://i.scdn.co">
        <style>
          html,body {width:100%;height:100%;margin:0;background:#000;overflow:hidden;}
          #embed,iframe {width:100%;height:100%;border:0;background:#000;}
        </style></head><body><div id="embed"></div>
        <script>
          window.allowPlayback = \(playingAllowed);
          const embedOrigin = 'https://open.spotify.com';
          window.preparePodcastAudio = () => {
            if (!\(backgroundAudioEnabled) || !window.allowPlayback) return;
            try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch (_) {}
            document.querySelectorAll('iframe').forEach(frame => {
              frame.contentWindow?.postMessage({podcastAudioPlayback: true}, embedOrigin);
            });
          };
          window.podcastBackground = (manual = false) => {
            if (!window.allowPlayback || !\(allowsPictureInPicture) || (!manual && !\(automaticPictureInPicture))) return;
            document.querySelectorAll('iframe').forEach(frame => {
              // Avoid queuing another event while WebKit is suspending the page.
              try {
                if (typeof frame.contentWindow?.requestPodcastPiP === 'function') {
                  frame.contentWindow.requestPodcastPiP(manual);
                  return;
                }
              } catch (_) {}
              frame.contentWindow?.postMessage({podcastBackground: true, manual}, embedOrigin);
            });
          };
          let podcastMuted = \(muted);
          window.setPlaybackAllowed = allowed => {
            window.allowPlayback = allowed;
            if (!allowed) window.podcast?.pause();
            window.setPodcastOptions(podcastMuted);
          };
          window.setPodcastOptions = value => {
            podcastMuted = value;
            document.querySelectorAll('iframe').forEach(frame => {
              frame.contentWindow?.postMessage({podcastMuted, automaticPiP: window.allowPlayback && \(automaticPictureInPicture), allowPodcastPiP: \(allowsPictureInPicture)}, embedOrigin);
            });
          };
          window.addEventListener('message', event => {
            if (event.origin === embedOrigin && event.data?.podcastAudioReady === true) {
              window.setPodcastOptions(podcastMuted);
              window.preparePodcastAudio();
            }
          });
          let apiReady = false;
          function showFallback() {
            if (apiReady) return;
            if (\(preferVideo)) {
              // A standalone fallback iframe has no API controller for the native controls.
              window.webkit.messageHandlers.podcastPlayback.postMessage({uri: '\(uri)', video: true, failed: true});
              return;
            }
            const frame = document.createElement('iframe');
            frame.src = '\(fallbackURL)';
            frame.title = 'Spotify';
            frame.allow = 'autoplay; clipboard-write; encrypted-media; fullscreen; picture-in-picture';
            frame.allowFullscreen = true;
            document.getElementById('embed')?.replaceChildren(frame);
            window.webkit.messageHandlers.podcastPlayback.postMessage({uri: '\(uri)', video: \(preferVideo), ready: true});
          }
          const fallbackTimer = setTimeout(showFallback, 4500);
          window.onSpotifyIframeApiReady = (api) => {
            const uri = '\(uri)';
            const preferVideo = \(preferVideo);
            const position = \(max(position, 0) / 1000);
            const options = {uri, width:'100%', height:'100%'};
            if (preferVideo) { options.preferVideo = true; }
            if (position > 0) options.startAt = position;
            api.createController(document.getElementById('embed'), options, (player) => {
              window.podcast = player;
              if (\(allowsPictureInPicture)) {
                const frame = document.querySelector?.('iframe');
                if (frame && !(frame.allow || '').includes('picture-in-picture')) {
                  frame.allow += '; picture-in-picture';
                }
              }
              let clipEnd = null;
              let clipStart = null;
              window.playPodcastClip = (start, end) => {
                clipStart = start * 1000;
                clipEnd = end * 1000;
                player.seek(start);
                player.resume();
              };
              const previewLimit = \(previewLimitMs ?? 0);
              let previewTimer;
              let starting = preferVideo && \(automaticPictureInPicture) && \(autoplay) && window.allowPlayback;
              let startupTimer;
              let reportedReady = false;
              const reportReady = () => {
                if (reportedReady) return;
                reportedReady = true;
                starting = false;
                clearTimeout(startupTimer);
                window.webkit.messageHandlers.podcastPlayback.postMessage({uri, video: preferVideo, ready: true});
              };
              player.addListener('ready', () => {
                if (apiReady) return;
                apiReady = true;
                clearTimeout(fallbackTimer);
                if (window.allowPlayback && \(autoplay)) {
                  try { player.play(); } catch (_) { starting = false; }
                }
                window.preparePodcastAudio();
                // Keep manual playback available if the provider declines autoplay.
                if (starting && window.allowPlayback) startupTimer = setTimeout(reportReady, 3000);
                else reportReady();
              });
              const videoStarted = () => {
                if (apiReady && starting) reportReady();
              };
              player.addListener('playback_started', videoStarted);
              window.addEventListener('message', event => {
                if (event.origin === embedOrigin && event.data?.podcastVideoPlaying === true &&
                    event.source === document.querySelector('iframe')?.contentWindow) videoStarted();
              });
              player.addListener('playback_update', ({data}) => {
                if (starting) {
                  if (data.isPaused || data.isBuffering || !apiReady) return;
                  reportReady();
                }
                if (previewLimit > 0) {
                  clearTimeout(previewTimer);
                  if (data.position >= previewLimit) {
                    if (!data.isPaused) player.pause();
                  } else if (!data.isPaused && !data.isBuffering && data.position > 0) {
                    previewTimer = setTimeout(() => {
                      player.pause();
                      window.webkit.messageHandlers.podcastPlayback.postMessage({
                        uri, position: previewLimit, duration: data.duration,
                        paused: true, buffering: false, video: preferVideo
                      });
                    }, previewLimit - data.position);
                  }
                }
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
        var retryCount = 0
        var preferVideo = false
        var playingAllowed = true
        var muted = false
        var positionMs = 0
        var paused = true
        weak var controls: PodcastEmbedControls?
        var onCaptions: (([PodcastPreviewCue]) -> Void)?
        var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            if !message.frameInfo.isMainFrame {
                if preferVideo, message.frameInfo.securityOrigin.host == "open.spotify.com",
                   let id = body["videoFrame"] as? String, uri == "spotify:episode:" + id {
                    controls?.videoFrame = message.frameInfo
                } else if preferVideo, message.frameInfo.securityOrigin.host == "open.spotify.com",
                          let id = body["captionID"] as? String, uri == "spotify:episode:" + id,
                          let onCaptions, JSONSerialization.isValidJSONObject(body),
                          let data = try? JSONSerialization.data(withJSONObject: body) {
                    let cues = SpotifyEngine.parsePodcastTranscript(data: data)
                    if !cues.isEmpty { onCaptions(cues) }
                }
                return
            }
            guard let playing = body["uri"] as? String, playing == uri, body["video"] as? Bool == preferVideo else { return }
            if body["failed"] as? Bool == true {
                controls?.videoFailed = true
                return
            }
            if body["ready"] as? Bool == true {
                controls?.videoFailed = false
                message.webView?.evaluateJavaScript("window.setPodcastOptions?.(\(muted));")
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
