import SwiftUI
import WebKit
import AVFoundation
import AVKit

@MainActor
final class PodcastEmbedControls: ObservableObject {
    let videoOptions = PodcastVideoOptions()
    fileprivate weak var native: PodcastNativePlayback?
    var activeVideo: PodcastNativePlayback? { native?.active == true ? native : nil }
    weak var webView: WKWebView?
    fileprivate var videoFrame: WKFrameInfo?
    @Published fileprivate(set) var readyVideoMode: Bool?
    @Published fileprivate(set) var intermission = false
    fileprivate(set) var interruptedRange: Range<Double>?
    @Published fileprivate(set) var videoFailed = false
    @Published fileprivate var retryCount = 0

    fileprivate var audioFrame: WKFrameInfo?

    func sample(at position: Double, title: String, seconds: Double = 8) async -> (Double, [PodcastPreviewCue])? {
        guard position.isFinite, position >= 0, seconds > 0, !Task.isCancelled,
              PodcastPreviewTranscription.canTranscribe else { return nil }
        if let video = activeVideo {
            guard let item = video.player.currentItem, item.status == .readyToPlay,
                  abs(item.currentTime().seconds - position) < 2,
                  (try? await item.asset.load(.hasProtectedContent)) == false,
                  (try? await item.asset.load(.isExportable)) == true, !Task.isCancelled,
                  activeVideo === video, video.player.currentItem === item,
                  let lines = try? await PodcastPreviewTranscription.cues(
                    for: item.asset, episodeTitle: title, sampleStart: position,
                    sampleDuration: seconds, onPartial: { _ in }
                  ), !Task.isCancelled, activeVideo === video, video.player.currentItem === item else { return nil }
            return (position, lines)
        }
        guard let webView, let audioFrame else { return nil }
        let script = """
        const media = [...document.querySelectorAll('audio,video')].find(m => !m.paused && !m.ended &&
            Math.abs(m.currentTime - position) < 2);
        if (!media || media.mediaKeys || media.webkitKeys) return null;
        const start = media.currentTime;
        if (media.playbackRate !== 1 || !media.captureStream || !window.MediaRecorder?.isTypeSupported('audio/mp4')) {
          return {start, src: media.currentSrc, duration: media.duration};
        }
        const stream = media.captureStream();
        try {
          const audio = stream.getAudioTracks().find(t => !t.muted && t.enabled);
          if (!audio) return null;
          const recorder = new MediaRecorder(new MediaStream([audio]), {mimeType:'audio/mp4'});
          const chunks = [];
          recorder.ondataavailable = e => chunks.push(e.data);
          await new Promise((resolve, reject) => {
            recorder.onstop = resolve;
            recorder.onerror = reject;
            recorder.start();
            setTimeout(() => { if (recorder.state !== 'inactive') recorder.stop(); }, 8000);
          });
          const blob = new Blob(chunks);
          if (!blob.size || blob.size > 524288 || Math.abs(media.currentTime - start - 8) > 0.5) return null;
          const data = await new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(reader.result.split(',')[1]);
            reader.onerror = reject;
            reader.readAsDataURL(blob);
          });
          return {start, data};
        } finally {
          stream.getTracks().forEach(t => t.stop());
        }
        """
        guard let result = try? await webView.callAsyncJavaScript(script, arguments: ["position": position],
                                                                  in: audioFrame, contentWorld: .page) as? [String: Any],
              !Task.isCancelled, let start = result["start"] as? Double, abs(start - position) < 2 else { return nil }
        // Only use the active, unprotected audio asset. Never substitute an episode trailer.
        if let src = result["src"] as? String, let duration = result["duration"] as? Double,
           duration.isFinite, duration > start, let url = URL(string: src),
           PublisherTranscript.publicURL(url) {
            let asset = AVURLAsset(url: url)
            let tolerance = max(3.0, duration * 0.01)
            guard let length = try? await asset.load(.duration), length.seconds.isFinite,
                  abs(length.seconds - duration) <= tolerance,
                  !Task.isCancelled, let cues = try? await PodcastPreviewTranscription.cues(
                    for: asset, episodeTitle: title, sampleStart: start, sampleDuration: seconds, onPartial: { _ in }
                  ) else { return nil }
            return (start, cues)
        }
        guard let raw = result["data"] as? String, raw.utf8.count < 710000,
              let data = Data(base64Encoded: raw) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try data.write(to: url, options: .completeFileProtection)
            let sample = try await PodcastPreviewTranscription.cues(for: AVURLAsset(url: url), episodeTitle: title) { _ in }
            return (start, sample)
        } catch { return nil }
    }

    func retryVideo() {
        retryCount &+= 1
        videoFailed = false
    }

    var backgroundAudio = PodcastBackgroundPlayback()

    func continueAudio() {
        guard activeVideo == nil, let webView else { return }
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        webView.evaluateJavaScript("window.preparePodcastAudio?.();")
    }

    func preservePlayback(progress: PodcastPlaybackProgress?) {
        guard activeVideo == nil, let progress, !progress.paused else { return }
        backgroundAudio.prepare(progress, at: ProcessInfo.processInfo.systemUptime)
        continueAudio()
    }

    func requestPictureInPicture(manual: Bool = false) {
        if let activeVideo {
            // AVKit owns automatic entry. Only start explicitly on a user action.
            if manual { activeVideo.pip.start() }
            return
        }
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
        native?.play(playing)
        if activeVideo != nil { return }
        let command = playing ? "resume" : "pause"
        webView?.evaluateJavaScript("window.podcast?.\(command)();")
    }

    func seek(to seconds: Int) {
        let clamped = max(0, seconds)
        if let activeVideo { activeVideo.seek(clamped); return }
        webView?.evaluateJavaScript("window.podcast?.seek(\(clamped));")
        if let webView, let audioFrame {
            let fallbackJs = """
            setTimeout(() => {
              const media = [...document.querySelectorAll('audio,video')].find(m => Number.isFinite(m.duration) && m.duration > 0);
              if (media && Math.abs((media.currentTime || 0) - \(clamped)) > 2) {
                try { media.currentTime = Math.min(\(clamped), Math.max(0, media.duration - 0.5)); } catch (_) {}
              }
            }, 140);
            """
            webView.evaluateJavaScript(fallbackJs, in: audioFrame, in: .page) { _ in }
        }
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
    var supportsVideoSettings = false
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
        coordinator.nativePlaybackAllowed = supportsVideoSettings
        coordinator.expectedMs = episode.durationMs
        guard SpotifyPodcastPayload.id(episode.id, type: "episode") == episode.id else { return }
        let uri = "spotify:episode:" + episode.id
        let retryCount = controls?.retryCount ?? 0
        let height = controls?.videoOptions.height ?? 0
        let sameEpisode = coordinator.uri == uri && coordinator.retryCount == retryCount
        if sameEpisode && coordinator.preferVideo != preferVideo && coordinator.height == height,
           let activeNative = coordinator.native, activeNative.active {
            // Fast path: native AVPlayer is already playing this episode.
            // Flip mode without tearing down AVPlayer or reloading WKWebView (0ms gap, zero pause).
            coordinator.preferVideo = preferVideo
            if let controls, controls.readyVideoMode != preferVideo {
                Task { @MainActor in
                    controls.readyVideoMode = preferVideo
                    controls.videoFailed = false
                }
            }
        } else if coordinator.uri != uri || coordinator.preferVideo != preferVideo || coordinator.retryCount != retryCount {
            let changingMode = coordinator.uri == uri && (coordinator.preferVideo != preferVideo || coordinator.height != height)
            let wasPlayingBeforeSwitch = changingMode && !coordinator.paused
            coordinator.height = height
            coordinator.captionTask?.cancel()
            coordinator.captionURL = nil
            coordinator.releaseNative()
            coordinator.retryCount = retryCount
            let position = changingMode ? coordinator.positionMs : max(startPositionMs, 0)
            let autoplay = changingMode ? wasPlayingBeforeSwitch : autoplayOnLoad
            coordinator.autoResumeOnSwitch = wasPlayingBeforeSwitch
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
            controls?.audioFrame = nil
            controls?.interruptedRange = nil
            let scripts = webView.configuration.userContentController
            scripts.removeAllUserScripts()
            if preferVideo, supportsVideoSettings || onCaptions != nil {
                let script = PodcastVideoManifest.script(episodeID: episode.id, height: height)
                scripts.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            }
            scripts.addUserScript(WKUserScript(source: mediaScript, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: false))
            webView.loadHTMLString(html(uri: uri, position: position, autoplay: autoplay),
                                   baseURL: URL(string: "https://open.spotify.com/"))
        } else if coordinator.playingAllowed != playingAllowed {
            coordinator.playingAllowed = playingAllowed
            if !playingAllowed { coordinator.native?.play(false) }
            if coordinator.native?.active != true {
                webView.evaluateJavaScript("window.setPlaybackAllowed?.(\(playingAllowed));")
            }
        }
        if coordinator.muted != muted {
            coordinator.muted = muted
            coordinator.native?.player.isMuted = muted
            webView.evaluateJavaScript("window.setPodcastOptions?.(\(muted));")
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.captionTask?.cancel()
        coordinator.releaseNative()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "podcastPlayback")
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private var mediaMetadataJSON: String {
        let urls = ArtworkURL.candidates(primary: episode.show?.artwork ?? episode.artwork,
                                         fallback: episode.artwork)
        let payload: [String: Any] = [
            "title": episode.title,
            "artist": episode.show?.title ?? "Podcast",
            "album": episode.show?.title ?? "",
            "artwork": urls.map { ["src": $0.absoluteString, "sizes": "640x640", "type": "image/jpeg"] }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return "null" }
        return json
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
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
            let selected, sent = "";
            const report = () => {
              if (!selected?.cues?.length || selected.cues.length > 20000 || !media.isConnected) return;
              const signature = selected.cues.length + ':' + selected.cues[0].startTime + ':' +
                selected.cues[selected.cues.length - 1].endTime;
              if (signature === sent) return;
              sent = signature;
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
            if (\(onCaptions != nil)) watchCaptions(media);
            if (media.muted !== muted) media.muted = muted;
            if (!(media instanceof HTMLVideoElement)) return;
            if (videoOnly && media.controls) media.controls = false;
            media.playsInline = true;
            media.autoPictureInPicture = automaticPiP;
          };
          const episodeMeta = \(mediaMetadataJSON);
          const applyMediaSession = media => {
            try {
              if (!navigator.mediaSession || !episodeMeta) return;
              if (typeof MediaMetadata === 'function') {
                const cur = navigator.mediaSession.metadata;
                const curSrc = cur?.artwork?.[0]?.src || '';
                const wantSrc = episodeMeta.artwork?.[0]?.src || '';
                if (!cur || cur.title !== episodeMeta.title || cur.artist !== episodeMeta.artist || curSrc !== wantSrc) {
                  navigator.mediaSession.metadata = new MediaMetadata(episodeMeta);
                }
              }
              if (media instanceof HTMLMediaElement) {
                navigator.mediaSession.playbackState = media.paused ? 'paused' : 'playing';
                if (typeof navigator.mediaSession.setPositionState === 'function' &&
                    Number.isFinite(media.duration) && media.duration > 0) {
                  const pos = Math.min(Math.max(0, media.currentTime || 0), media.duration);
                  navigator.mediaSession.setPositionState({
                    duration: media.duration,
                    playbackRate: media.playbackRate || 1,
                    position: pos
                  });
                }
              }
            } catch (_) {}
          };
          const prepareAudio = () => {
            try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch (_) {}
            applyMediaSession(current || document.querySelector('audio, video'));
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
          document.addEventListener('visibilitychange', () => {
            if (document.hidden) {
              applyMediaSession(current || document.querySelector('audio, video'));
              enter();
            }
          });
          let lastMediaTimeReport = 0;
          document.addEventListener('timeupdate', e => {
            const media = e.target;
            if (!(media instanceof HTMLMediaElement) || media.paused || media.ended) return;
            if (!Number.isFinite(media.currentTime) || !Number.isFinite(media.duration) || media.duration <= 0) return;
            const now = performance.now();
            if (now - lastMediaTimeReport < 180) return;
            lastMediaTimeReport = now;
            window.webkit.messageHandlers.podcastPlayback.postMessage({
              mediaTimeID: '\(episode.id)',
              positionMs: Math.round(media.currentTime * 1000),
              durationMs: Math.round(media.duration * 1000)
            });
          }, true);
          for (const event of ['loadedmetadata','play','playing','pause','seeked','durationchange']) {
            document.addEventListener(event, e => {
              const media = e.target;
              if (!(media instanceof HTMLMediaElement)) return;
              if (event === 'loadedmetadata' || event === 'play' || event === 'playing') {
                configure(media);
              }
              applyMediaSession(media);
              if (event === 'playing' || event === 'play') {
                window.webkit.messageHandlers.podcastPlayback.postMessage({audioFrame:'\(episode.id)'});
              }
              if (!(media instanceof HTMLVideoElement)) return;
              if (event === 'playing' || !current?.isConnected) current = media;
              if (pipAllowed && (event === 'loadedmetadata' || event === 'play' || event === 'playing')) {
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

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var nativePlaybackAllowed = false
        var expectedMs = 0
        var native: PodcastNativePlayback?

        func releaseNative() {
            if controls?.native === native { controls?.native = nil }
            native?.stop()
            native = nil
        }

        private func prepareVideo(_ stream: [String: Any], in webView: WKWebView) {
            guard native == nil, let controls, AVPictureInPictureController.isPictureInPictureSupported(),
                  let source = PodcastHLS(stream, height: height, expectedMs: expectedMs) else { return }
            let session = PodcastNativePlayback(stream: source)
            native = session
            controls.native = session
            session.onReady = { [weak self, weak session, weak webView] in
                guard let self, let session, self.native === session, let webView,
                      let controls = self.controls, self.playingAllowed, (!self.paused || self.autoResumeOnSwitch),
                      !controls.intermission, UIApplication.shared.applicationState == .active else { return }
                self.autoResumeOnSwitch = false
                self.paused = false
                controls.objectWillChange.send()
                session.start(muted: true)
                webView.evaluateJavaScript("window.setPlaybackAllowed?.(false);")
                webView.pauseAllMediaPlayback { [weak self, weak session] in
                    guard let self, let session, self.native === session, session.active else { return }
                    session.player.isMuted = self.muted
                }
                controls.readyVideoMode = self.preferVideo
                controls.videoFailed = false
            }
            session.onProgress = { [weak self, weak session] update in
                guard let self, let session, self.native === session else { return }
                self.positionMs = update.positionMs
                self.paused = update.paused
                self.onProgress(update)
            }
            session.onFailure = { [weak self, weak session, weak webView] in
                guard let self, let session, self.native === session else { return }
                let resume = session.active
                self.controls?.objectWillChange.send()
                self.releaseNative()
                if resume {
                    let play = self.playingAllowed && !self.paused ? "window.podcast?.resume();" : ""
                    webView?.evaluateJavaScript("window.setPlaybackAllowed?.(\(self.playingAllowed)); window.podcast?.seek(\(self.positionMs / 1000)); \(play)")
                }
            }
            session.follow(position: positionMs, playing: playingAllowed && (!paused || autoResumeOnSwitch))
        }

        var uri: String?
        var retryCount = 0
        var height = 0
        var preferVideo = false
        var autoResumeOnSwitch = false
        var playingAllowed = true
        var muted = false
        var positionMs = 0
        var paused = true
        weak var controls: PodcastEmbedControls?
        var captionTask: Task<Void, Never>?
        var captionURL: URL?
        var onCaptions: (([PodcastPreviewCue]) -> Void)?
        var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            if !message.frameInfo.isMainFrame {
                if preferVideo, message.frameInfo.securityOrigin.host == "open.spotify.com",
                   let id = body["optionsID"] as? String, uri == "spotify:episode:" + id,
                   let heights = body["heights"] as? [Int], let subtitles = body["subtitles"] as? [String: String] {
                    let options = PodcastVideoManifest(heights: heights, subtitles: subtitles)
                    controls?.videoOptions.update(options)
                    if let code = options.preferredSubtitle(), let url = options.subtitles[code],
                       captionURL != url, onCaptions != nil {
                        captionTask?.cancel()
                        captionURL = url
                        captionTask = Task { [weak self] in
                            let cues = try? await options.cues(for: code)
                            guard let self, !Task.isCancelled, self.captionURL == url else { return }
                            if let cues { self.onCaptions?(cues) } else { self.captionURL = nil }
                        }
                    }
                    if nativePlaybackAllowed, let stream = body["stream"] as? [String: Any], let webView = message.webView {
                        prepareVideo(stream, in: webView)
                    }
                } else if preferVideo, message.frameInfo.securityOrigin.host == "open.spotify.com",
                   let id = body["videoFrame"] as? String, uri == "spotify:episode:" + id {
                    controls?.videoFrame = message.frameInfo
                } else if message.frameInfo.securityOrigin.host == "open.spotify.com",
                          let id = body["audioFrame"] as? String, uri == "spotify:episode:" + id {
                    controls?.audioFrame = message.frameInfo
                } else if message.frameInfo.securityOrigin.host == "open.spotify.com",
                          let id = body["mediaTimeID"] as? String, uri == "spotify:episode:" + id,
                          let pos = body["positionMs"] as? Int, let dur = body["durationMs"] as? Int,
                          pos >= 0, dur > 0 {
                    if !paused, controls?.intermission != true, native?.active != true {
                        positionMs = pos
                        onProgress(.init(positionMs: pos, durationMs: dur, paused: false, buffering: false))
                    }
                } else if message.frameInfo.securityOrigin.host == "open.spotify.com",
                          let id = body["captionID"] as? String, uri == "spotify:episode:" + id,
                          let onCaptions, JSONSerialization.isValidJSONObject(body),
                          let data = try? JSONSerialization.data(withJSONObject: body) {
                    let cues = SpotifyEngine.parsePodcastTranscript(data: data)
                    if !cues.isEmpty { onCaptions(cues) }
                }
                return
            }
            guard native?.active != true, let playing = body["uri"] as? String, body["video"] as? Bool == preferVideo else { return }
            if playing.hasPrefix("spotify:ad:") {
                if controls?.intermission == false { controls?.intermission = true }
                return
            }
            guard playing == uri else { return }
            if body["failed"] as? Bool == true {
                if let controls, controls.videoOptions.height != 0 {
                    controls.videoOptions.height = 0
                    controls.retryVideo()
                } else {
                    controls?.videoFailed = true
                }
                return
            }
            if body["ready"] as? Bool == true {
                controls?.videoFailed = false
                message.webView?.evaluateJavaScript("window.setPodcastOptions?.(\(muted));")
                if autoResumeOnSwitch && playingAllowed {
                    message.webView?.evaluateJavaScript("window.podcast?.resume();")
                }
                controls?.readyVideoMode = preferVideo
                return
            }
            guard let position = body["position"] as? Int, let duration = body["duration"] as? Int,
                  position >= 0, duration > 0,
                  let paused = body["paused"] as? Bool, let buffering = body["buffering"] as? Bool else { return }
            if let controls, controls.intermission {
                let from = Double(positionMs) / 1000
                let to = Double(position) / 1000
                controls.interruptedRange = to > from ? from..<to : nil
                controls.intermission = false
            }
            positionMs = position
            self.paused = paused
            native?.follow(position: position, playing: playingAllowed && !paused && !buffering)
            onProgress(.init(positionMs: position, durationMs: duration, paused: paused, buffering: buffering))
        }
    }
}
