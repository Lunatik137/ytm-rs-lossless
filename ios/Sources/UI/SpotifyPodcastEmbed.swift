import SwiftUI
import WebKit

@MainActor
final class PodcastEmbedControls: ObservableObject {
    weak var webView: WKWebView?
    @Published fileprivate(set) var readyVideoMode: Bool?

    var backgroundAudio = PodcastBackgroundPlayback()

    func continueAudio() {
        guard readyVideoMode == false, let webView else { return }
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        webView.evaluateJavaScript("window.preparePodcastAudio?.();")
    }

    func requestBackgroundVideo() {
        webView?.evaluateJavaScript("window.podcastBackground?.();")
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
    var compact = false
    var previewLimitMs: Int? = nil
    var controls: PodcastEmbedControls?
    var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "podcastPlayback")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.videoOverlayCleanupScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        if previewLimitMs != nil {
            config.userContentController.addUserScript(WKUserScript(
                source: Self.previewOnlyScript, injectionTime: .atDocumentStart, forMainFrameOnly: false
            ))
        }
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
            coordinator.muted = muted
            coordinator.compact = compact
            coordinator.positionMs = position
            if let controls, controls.readyVideoMode != nil {
                Task { @MainActor in controls.readyVideoMode = nil }
            }
            webView.loadHTMLString(html(uri: uri, position: position, autoplay: autoplay),
                                   baseURL: URL(string: "https://open.spotify.com/"))
        } else if coordinator.playingAllowed != playingAllowed {
            coordinator.playingAllowed = playingAllowed
            webView.evaluateJavaScript("window.setPlaybackAllowed?.(\(playingAllowed));")
        }
        if coordinator.muted != muted || coordinator.compact != compact {
            coordinator.muted = muted
            coordinator.compact = compact
            webView.evaluateJavaScript("window.setPodcastOptions?.(\(muted), \(compact));")
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "podcastPlayback")
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private static let previewOnlyScript = """
    (() => {
      if (location.hostname !== 'open.spotify.com' || !location.pathname.startsWith('/embed/')) return;
      const style = document.createElement('style');
      style.textContent = `
        [data-testid="video-wrapper"], [data-testid="video-embed"] [role="slider"] { display: none !important; }
        video::-webkit-media-controls { display: none !important; }
      `;
      (document.head || document.documentElement).appendChild(style);
      document.addEventListener('loadedmetadata', event => {
        if (event.target instanceof HTMLVideoElement) event.target.controls = false;
      }, true);
    })();
    """

    private static let videoOverlayCleanupScript = """
    (() => {
      if (window.location.hostname !== 'open.spotify.com' || !window.location.pathname.startsWith('/embed/')) return;
      if (window.__spotubeCleanEmbedInstalled) return;
      window.__spotubeCleanEmbedInstalled = true;

      if (location.pathname.endsWith('/video')) {
        document.documentElement.setAttribute('data-spotube-video', '1');
      }
      let pipAllowed = false;
      let pipButton = null;
      const enterPictureInPicture = video => {
        if (!pipAllowed || !video || video.disablePictureInPicture ||
            video.webkitPresentationMode === 'picture-in-picture' || document.pictureInPictureElement) return;
        try {
          if (video.webkitSupportsPresentationMode?.('picture-in-picture')) {
            video.webkitSetPresentationMode('picture-in-picture');
          } else {
            video.requestPictureInPicture?.().catch(() => {});
          }
        } catch (_) {}
      };
      let automaticPiP = false;
      let playingVideo = null;
      const syncPausedOverlay = () => {
        const paused = automaticPiP && playingVideo?.isConnected && playingVideo.paused &&
          !playingVideo.ended && !playingVideo.error;
        document.documentElement.toggleAttribute('data-podcast-paused', !!paused);
      };
      document.addEventListener('playing', event => {
        if (!(event.target instanceof HTMLVideoElement)) return;
        playingVideo = event.target;
        if (automaticPiP) window.parent.postMessage({podcastVideoPlaying: true}, 'https://open.spotify.com');
        syncPausedOverlay();
      }, true);
      for (const name of ['pause', 'play', 'ended', 'emptied', 'error']) {
        document.addEventListener(name, event => {
          if (event.target !== playingVideo) return;
          if (name === 'emptied' || name === 'error') playingVideo = null;
          syncPausedOverlay();
        }, true);
      }
      let lastPiPAttempt = -Infinity;
      const onBackground = () => {
        if (!pipAllowed || !automaticPiP || performance.now() - lastPiPAttempt < 750) return;
        const video = Array.from(document.querySelectorAll('video')).find(item =>
          !item.paused && !item.ended && !item.disablePictureInPicture && item.readyState >= 2);
        if (!video) return;
        lastPiPAttempt = performance.now();
        enterPictureInPicture(video);
      };
      window.requestPodcastPiP = onBackground;
      document.addEventListener('visibilitychange', () => {
        if (document.hidden) onBackground();
        else lastPiPAttempt = -Infinity;
      });
      const updatePictureInPicture = video => {
        if (!pipAllowed || !video) {
          pipButton?.remove();
          pipButton = null;
          return;
        }
        video.playsInline = true;
        video.autoPictureInPicture = automaticPiP;
        if (video.disablePictureInPicture || pipButton?.isConnected) return;
        const native = video.webkitSupportsPresentationMode?.('picture-in-picture');
        if (!native && !(document.pictureInPictureEnabled && video.requestPictureInPicture)) return;
        pipButton = document.createElement('button');
        pipButton.type = 'button';
        pipButton.id = 'podcast-pip';
        pipButton.setAttribute('aria-label', 'Hình trong hình');
        pipButton.style.cssText = 'position:fixed;right:10px;top:8px;z-index:2147483647;width:40px;height:40px;border:0;border-radius:50%;background:rgba(0,0,0,.65);display:grid;place-items:center;padding:0';
        pipButton.innerHTML = '<svg width="23" height="23" viewBox="0 0 24 24"><rect x="1" y="4" width="22" height="16" rx="3" stroke="white" stroke-width="1.8" fill="none"/><rect x="11" y="10" width="9" height="7" rx="1" fill="white"/></svg>';
        pipButton.onclick = event => {
          event.stopPropagation();
          enterPictureInPicture(document.querySelector('video'));
        };
        document.body.appendChild(pipButton);
      };
      for (const name of ['loadedmetadata', 'playing']) {
        document.addEventListener(name, event => {
          if (event.target instanceof HTMLVideoElement) updatePictureInPicture(event.target);
        }, true);
      }
      let muted = null;
      const applyMute = media => {
        if (muted !== null && media instanceof HTMLMediaElement && media.muted !== muted) media.muted = muted;
      };
      window.addEventListener('message', event => {
        if (event.source !== window.parent) return;
        if (event.data?.podcastAudioPlayback === true) {
          try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch (_) {}
          return;
        }
        if (event.data?.podcastBackground === true) { onBackground(); return; }
        if (typeof event.data?.podcastMuted !== 'boolean') return;
        automaticPiP = event.data.automaticPiP === true;
        syncPausedOverlay();
        pipAllowed = event.data.allowPodcastPiP === true;
        updatePictureInPicture(document.querySelector('video'));
        document.documentElement.toggleAttribute('data-compact', event.data.compact === true);
        muted = event.data.podcastMuted;
        document.querySelectorAll('video, audio').forEach(applyMute);
      });
      for (const name of ['loadedmetadata', 'play']) {
        document.addEventListener(name, event => applyMute(event.target), true);
      }
      window.parent.postMessage({podcastAudioReady: true}, '*');

      const style = document.createElement('style');
      style.id = 'spotube-clean-embed';
      style.textContent = `
        /* Hide the whole pause banner, including its focus ring and empty container. */
        html[data-podcast-paused] body :not(video, #podcast-pip, #podcast-pip *):not(:has(video, #podcast-pip)) {
          visibility: hidden !important;
          pointer-events: none !important;
        }
        /* The header and controls are siblings. Keep the transport available in the expanded player. */
        [data-testid="video-wrapper"] > [class*="Header_"],
        [data-testid="video-wrapper"] > :has([data-testid="header-title"]):not(:has([data-testid="controls-container"])),
        [data-testid="video-embed"] :is([data-testid="header-title"], [data-testid="header-subtitle"],
          [data-testid="save-on-spotify-button"], [class*="Header_coverArt"], [class*="AddToLibraryCompact_"]),
        html[data-compact] #podcast-pip,
        html[data-compact] :is(button, [role="button"], [role="slider"], input, [role="toolbar"]):not(:has(video)),
        html[data-compact] [data-testid="video-wrapper"],
        html[data-compact] [data-testid="video-embed"] [role="slider"],
        [data-spotube-hidden="1"] {
          display: none !important;
          visibility: hidden !important;
          opacity: 0 !important;
          pointer-events: none !important;
        }
        html:is([data-spotube-video], :has(video)) :is(header, h1, h2, h3, [data-testid="cover-art"],
          [data-testid="entity-title"], [data-testid="subtitle"], a[href*="open.spotify.com"]),
        a[aria-label*="Spotify" i],
        a[title*="Spotify" i],
        [data-testid*="spotify-logo" i],
        [data-testid="logo"],
        button[data-testid*="more" i],
        button[aria-label*="More" i],
        button[aria-label*="Thêm" i],
        button[aria-label*="Options" i],
        [data-testid="save-button"],
        [data-testid="add-to-library-button"] {
          display: none !important;
          visibility: hidden !important;
          pointer-events: none !important;
        }
      `;
      const installStyle = () => {
        if (!style.isConnected) (document.head || document.documentElement).appendChild(style);
      };
      installStyle();

      const hide = (el) => {
        if (!el || el.dataset?.spotubeHidden === '1') return;
        if (el.querySelector && el.querySelector('video')) return;
        el.setAttribute('data-spotube-hidden', '1');
      };

      const resumePrompt = /^(?:want to save your place and come back later|bạn có muốn lưu vị trí (?:này |đang phát )?(?:để|và) quay lại sau)(?: không)?[?]?(?: *[x×])?$/i;
      const hideResumePrompt = (root) => {
        if (!root || !/save your place|lưu vị trí/i.test(root.textContent)) return;
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        let text = root.nodeType === Node.TEXT_NODE ? root : walker.nextNode();
        while (text) {
          if (/save your place|lưu vị trí/i.test(text.nodeValue)) {
            let banner = null;
            for (let el = text.parentElement; el && el !== document.body; el = el.parentElement) {
              if (el.matches('script, style, video, audio') || el.querySelector('audio, video, iframe, input, [role="slider"]')) break;
              const label = el.textContent.replace(/\\s+/g, ' ').trim();
              if (resumePrompt.test(label)) banner = el;
              else if (banner) break;
              if (banner && el.querySelector('button, [role="button"]')) break;
            }
            if (banner) hide(banner);
          }
          text = walker.nextNode();
        }
      };
      document.addEventListener('DOMContentLoaded', () => {
        hideResumePrompt(document.body);
        clean();
      }, { once: true });

      const clean = () => {
        if (playingVideo && !playingVideo.isConnected) {
          playingVideo = null;
          syncPausedOverlay();
        }
        const video = document.querySelector('video');
        updatePictureInPicture(video);
        if (!video) return;
        const vw = window.innerWidth || 1;
        const vh = window.innerHeight || 1;

        document.querySelectorAll(
          'a[href*="open.spotify.com"], a[aria-label*="Spotify" i], [data-testid*="logo" i], ' +
          '[data-testid="cover-art"], [data-testid="entity-title"], [data-testid="subtitle"], ' +
          '[data-testid="save-button"], [data-testid="add-to-library-button"], ' +
          'button[data-testid*="more" i], button[aria-label*="More" i], button[aria-label*="Thêm" i], button[aria-label*="Options" i]'
        ).forEach(hide);

        const candidates = document.querySelectorAll('header, a, button, h1, h2, h3, img');
        const bottomRightButtons = [];
        candidates.forEach((el) => {
          if (el === pipButton || el.dataset?.spotubeHidden === '1' || el.querySelector('video')) return;
          const r = el.getBoundingClientRect();
          if (r.width === 0 || r.height === 0) return;

          // Hide top-half overlay cluster (artwork, episode title, show name, + button, Spotify logo)
          if (r.top < vh * 0.42 && r.bottom < vh * 0.56) {
            hide(el);
            const parent = el.parentElement;
            if (parent && !parent.querySelector('video') && !parent.querySelector('input[type="range"]')) {
              const pr = parent.getBoundingClientRect();
              if (pr.top < vh * 0.35 && pr.bottom < vh * 0.56) hide(parent);
            }
            return;
          }

          // Collect bottom-right control buttons to hide the trailing '...' button
          if (el.tagName === 'BUTTON' && r.top > vh * 0.55 && r.right > vw * 0.72) {
            bottomRightButtons.push({ el, right: r.right });
          }
        });

        if (bottomRightButtons.length >= 2) {
          bottomRightButtons.sort((a, b) => b.right - a.right);
          const rightmost = bottomRightButtons[0].el;
          const label = ((rightmost.getAttribute('aria-label') || '') + ' ' + (rightmost.getAttribute('title') || '')).toLowerCase();
          const isVolume = label.includes('mute') || label.includes('volume') || label.includes('unmute') || label.includes('âm');
          if (!isVolume) hide(rightmost);
        }
      };

      clean();
      let raf = 0;
      const schedule = () => {
        if (raf) return;
        raf = requestAnimationFrame(() => { raf = 0; clean(); });
      };
      new MutationObserver((records) => {
        installStyle();
        for (const change of records) {
          if (change.type === 'characterData') hideResumePrompt(change.target);
          else change.addedNodes.forEach(hideResumePrompt);
        }
        if (records.some(change => change.type === 'childList' && change.addedNodes.length)) clean();
        else if (records.some(change => change.type === 'attributes')) schedule();
      }).observe(document.documentElement, { childList: true, subtree: true, characterData: true,
        attributes: true, attributeFilter: ['aria-label', 'data-testid'] });
      window.addEventListener('resize', schedule);
    })();
    """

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
          window.podcastBackground = () => {
            if (!window.allowPlayback || !\(automaticPictureInPicture)) return;
            document.querySelectorAll('iframe').forEach(frame => {
              // Avoid queuing another event while WebKit is suspending the page.
              try {
                if (typeof frame.contentWindow?.requestPodcastPiP === 'function') {
                  frame.contentWindow.requestPodcastPiP();
                  return;
                }
              } catch (_) {}
              frame.contentWindow?.postMessage({podcastBackground: true}, embedOrigin);
            });
          };
          let podcastMuted = \(muted);
          let compact = \(compact);
          window.setPlaybackAllowed = allowed => {
            window.allowPlayback = allowed;
            if (!allowed) window.podcast?.pause();
            window.setPodcastOptions(podcastMuted, compact);
          };
          window.setPodcastOptions = (value, small) => {
            compact = small;
            podcastMuted = value;
            document.querySelectorAll('iframe').forEach(frame => {
              frame.contentWindow?.postMessage({podcastMuted, compact, automaticPiP: window.allowPlayback && \(automaticPictureInPicture), allowPodcastPiP: \(allowsPictureInPicture)}, embedOrigin);
            });
          };
          window.addEventListener('message', event => {
            if (event.origin === embedOrigin && event.data?.podcastAudioReady === true) {
              window.setPodcastOptions(podcastMuted, compact);
              window.preparePodcastAudio();
            }
          });
          let apiReady = false;
          function showFallback() {
            if (apiReady) return;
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
        var preferVideo = false
        var playingAllowed = true
        var muted = false
        var compact = false
        var positionMs = 0
        var paused = true
        weak var controls: PodcastEmbedControls?
        var onProgress: (PodcastPlaybackProgress) -> Void = { _ in }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                  let playing = body["uri"] as? String, playing == uri, body["video"] as? Bool == preferVideo else { return }
            if body["ready"] as? Bool == true {
                message.webView?.evaluateJavaScript("window.setPodcastOptions?.(\(muted), \(compact));")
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
