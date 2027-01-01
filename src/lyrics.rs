//! Time-synced lyrics from every source the Better Lyrics extension uses, parsed the way
//! its parsers (`@braccato/parsers`) parse them, so any of them can be shown and the
//! listener can switch between them.
//!
//! - The Better Lyrics API streams its providers as server-sent events: Better Lyrics
//!   (Apple-style TTML), BiniLyrics (TTML), LRCLib (LRC and plain), Legato (KuGou LRC) and
//!   Portato (QQ QRC). It dropped Musixmatch, as the extension did.
//! - Unison, the community lyrics service, answers a plain GET.
//! - YouTube Music's own Lyrics tab, plain text (see `ytm::lyrics`).
//! - LRCLib directly, by the song's bare title, when the stream brought nothing from it.
//! - The original's LRCLib lyrics, retimed for a speed edit with no synced lyrics.
//!
//! The API needs a JWT, obtained by exchanging a Cloudflare Turnstile token (see
//! turnstile.rs). JWTs last 24 h and are cached on disk.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use unicode_normalization::UnicodeNormalization;

const API: &str = "https://lyrics.api.dacubeking.com/";
const UNISON_API: &str = "https://unison.betterlyrics.org/lyrics";
const LRCLIB_SEARCH: &str = "https://lrclib.net/api/search";
const NETEASE: &str = "https://music.163.com";
pub static AUDIO_TRANSCRIPTION: AtomicBool = AtomicBool::new(false);

/// Only files already downloaded by the user are eligible. No stream URLs or cookies leave the device.
pub async fn transcribe_download(http: &reqwest::Client, path: PathBuf, track: Option<(&str, &str, &str)>) -> Option<Value> {
    transcribe_download_with_reference(http, path, track, None, 0).await
}

async fn post_transcribe_bytes(
    http: &reqwest::Client,
    route: &str,
    audio: Vec<u8>,
    ext: &str,
    mime: &str,
    track: Option<(&str, &str, &str)>,
    reference_lyrics: Option<&[String]>,
    duration_ms: i32,
) -> Option<Value> {
    if audio.is_empty() || audio.len() > 15_500_000 {
        return None;
    }
    let boundary = format!("Spotube{:x}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_nanos());
    let mut body = vec![];
    if let Some((key, title, artist)) = track {
        for (name, value) in [("key", key), ("title", title), ("artist", artist)] {
            body.extend(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").bytes());
        }
        if duration_ms > 0 {
            body.extend(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"durationMs\"\r\n\r\n{duration_ms}\r\n").bytes());
        }
        if let Some(refs) = reference_lyrics
            && refs.len() >= 3
            && let Ok(ref_json) = serde_json::to_string(&refs[..refs.len().min(220)])
        {
            body.extend(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"referenceLyrics\"\r\n\r\n{ref_json}\r\n").bytes());
        }
    }
    body.extend(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sample.{ext}\"\r\nContent-Type: {mime}\r\n\r\n").bytes());
    body.extend(audio);
    body.extend(format!("\r\n--{boundary}--\r\n").bytes());
    http.post(format!("{SPOTUBE_LYRICS_WORKER}/{route}/transcribe"))
        .header("Content-Type", format!("multipart/form-data; boundary={boundary}"))
        .timeout(Duration::from_secs(45))
        .body(body)
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?
        .json()
        .await
        .ok()
}

/// Same as `transcribe_download`, optionally attaching `reference_lyrics` so the Worker
/// runs forced-alignment (100% verbatim original text + Whisper word timestamps) and upgrades
/// any older ASR-only cache entry in `LYRICS_KV` to `quality: "ref-aligned"`.
pub async fn transcribe_download_with_reference(
    http: &reqwest::Client,
    path: PathBuf,
    track: Option<(&str, &str, &str)>,
    reference_lyrics: Option<&[String]>,
    duration_ms: i32,
) -> Option<Value> {
    if !AUDIO_TRANSCRIPTION.load(Ordering::Relaxed) { return None; }
    let (route, limit) = if track.is_some() { ("lyrics", 15_500_000) } else { ("podcast", 6 * 1024 * 1024) };
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    let mime = match ext.as_str() {
        "mp3" => "audio/mpeg", "m4a" | "mp4" => "audio/mp4", "flac" => "audio/flac",
        "aac" => "audio/aac", "opus" | "ogg" => "audio/ogg", _ => return None,
    };
    let audio = tokio::task::spawn_blocking(move || {
        use std::io::Read;
        let mut data = Vec::new();
        let file = std::fs::File::open(path).ok()?;
        if file.metadata().ok()?.len() > limit { return None; }
        file.take(limit + 1).read_to_end(&mut data).ok()?;
        (!data.is_empty() && data.len() as u64 <= limit).then_some(data)
    }).await.ok()??;
    if !AUDIO_TRANSCRIPTION.load(Ordering::Relaxed) { return None; }
    post_transcribe_bytes(http, route, audio, &ext, mime, track, reference_lyrics, duration_ms).await
}

/// Downloads a lightweight direct audio stream for a YouTube Music track (<= 15.5 MB)
/// and runs reference-guided forced-alignment on the Worker so YouTube plain lyrics
/// become accurately word-synced and cached in `LYRICS_KV` for Desktop & iOS.
async fn align_youtube_stream_with_reference(
    http: &reqwest::Client,
    video_id: &str,
    song: &str,
    artist: &str,
    reference_lyrics: &[String],
    duration_ms: i32,
) -> Option<Value> {
    if video_id.len() != 11 || video_id.starts_with("sp:") || reference_lyrics.len() < 3 {
        return None;
    }
    let (stream, ua) = match crate::innertube::audio_stream(http, video_id, "", crate::innertube::Want::Aac).await {
        Ok(s) => (s, crate::innertube::UA),
        Err(_) => match crate::innertube::ios_producer_audio_stream(http, video_id, "").await {
            Ok(s) => (s, crate::innertube::IOS_PRODUCER_UA),
            Err(_) => return None,
        },
    };
    if stream.size > 15_500_000 {
        return None;
    }
    let resp = http
        .get(&stream.url)
        .header(reqwest::header::USER_AGENT, ua)
        .timeout(Duration::from_secs(25))
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?;
    let bytes = resp.bytes().await.ok()?;
    if bytes.is_empty() || bytes.len() > 15_500_000 {
        return None;
    }
    let (ext, mime) = if stream.opus { ("webm", "audio/webm") } else { ("m4a", "audio/mp4") };
    let key = format!("yt:{video_id}");
    post_transcribe_bytes(
        http,
        "lyrics",
        bytes.to_vec(),
        ext,
        mime,
        Some((&key, song, artist)),
        Some(reference_lyrics),
        duration_ms,
    )
    .await
}

/// Extracts clean non-empty human lyric lines from the best available plain source
/// to guide Worker forced-alignment without section labels like `[Chorus]`.
fn extract_reference_lines(sources: &[Lyrics]) -> Option<Vec<String>> {
    let best_plain = sources.iter().find(|l| {
        matches!(
            l.provider,
            Provider::YoutubePlain | Provider::LrclibPlain | Provider::UnisonPlain | Provider::SpotifyPlain
        )
    })?;
    let lines: Vec<String> = best_plain
        .lines
        .iter()
        .map(|l| l.text.trim())
        .filter(|t| !t.is_empty() && t.len() <= 260 && !(t.starts_with('[') && t.ends_with(']')))
        .take(220)
        .map(ToOwned::to_owned)
        .collect();
    (lines.len() >= 3).then_some(lines)
}

static NETEASE_ENABLED: AtomicBool = AtomicBool::new(false);

pub fn set_netease_enabled(enabled: bool) {
    NETEASE_ENABLED.store(enabled, Ordering::Relaxed);
}

/// One source of lyrics, in the extension's default priority order (its
/// `PROVIDER_CONFIGS`, with YouTube Music's own plain lyrics last instead of its two
/// YouTube sources).
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug, Serialize, Deserialize)]
pub enum Provider {
    BLyricsRich,
    UnisonRich,
    BinimumRich,
    UnisonWord,
    PortatoRich,
    NeteaseWord,
    BLyricsSynced,
    UnisonSynced,
    BinimumSynced,
    SpotifySynced,
    NctSynced,
    LrclibSynced,
    LegatoSynced,
    NeteaseSynced,
    YoutubeCaptionsManual,
    YoutubeCaptions,
    CloudLyrics,
    OriginalRetimed,
    UnisonPlain,
    LrclibPlain,
    SpotifyPlain,
    NeteasePlain,
    YoutubePlain,
    /// Musixmatch lyrics a downloaded song kept from when it was a source. Never asked
    /// for, and not in the listener's order: shown after every source that is.
    #[serde(alias = "MusixmatchRich", alias = "MusixmatchSynced")]
    MusixmatchSaved,
}

/// How finely a provider's lyrics are timed.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SyncKind {
    Syllable,
    Word,
    Line,
    Unsynced,
}

impl Provider {
    pub const ALL: [Provider; 23] = [
        Provider::BLyricsRich,
        Provider::UnisonRich,
        Provider::BinimumRich,
        Provider::UnisonWord,
        Provider::PortatoRich,
        Provider::NeteaseWord,
        Provider::BLyricsSynced,
        Provider::UnisonSynced,
        Provider::BinimumSynced,
        Provider::SpotifySynced,
        Provider::NctSynced,
        Provider::LrclibSynced,
        Provider::LegatoSynced,
        Provider::NeteaseSynced,
        Provider::YoutubeCaptionsManual,
        Provider::CloudLyrics,
        Provider::YoutubeCaptions,
        Provider::OriginalRetimed,
        Provider::UnisonPlain,
        Provider::LrclibPlain,
        Provider::SpotifyPlain,
        Provider::NeteasePlain,
        Provider::YoutubePlain,
    ];

    /// The extension's key for it (also how the order is stored).
    pub fn key(self) -> &'static str {
        match self {
            Provider::BLyricsRich => "bLyrics-richsynced",
            Provider::UnisonRich => "unison-richsynced",
            Provider::BinimumRich => "binimum-richsynced",
            Provider::UnisonWord => "unison-wordsynced",
            Provider::PortatoRich => "portato-richsynced",
            Provider::NeteaseWord => "netease-wordsynced",
            Provider::BLyricsSynced => "bLyrics-synced",
            Provider::UnisonSynced => "unison-synced",
            Provider::BinimumSynced => "binimum-synced",
            Provider::SpotifySynced => "spotify-synced",
            Provider::NctSynced => "nct-synced",
            Provider::LrclibSynced => "lrclib-synced",
            Provider::LegatoSynced => "legato-synced",
            Provider::NeteaseSynced => "netease-synced",
            Provider::YoutubeCaptionsManual => "yt-captions-manual",
            Provider::YoutubeCaptions => "yt-captions",
            Provider::CloudLyrics => "cloud-lyrics",
            Provider::OriginalRetimed => "original-retimed",
            Provider::UnisonPlain => "unison-plain",
            Provider::LrclibPlain => "lrclib-plain",
            Provider::SpotifyPlain => "spotify-plain",
            Provider::NeteasePlain => "netease-plain",
            Provider::YoutubePlain => "yt-lyrics",
            Provider::MusixmatchSaved => "musixmatch-saved",
        }
    }

    pub fn from_key(key: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|p| p.key() == key)
    }

    /// [`Self::from_key`], also for the saved Musixmatch lyrics a song was pinned to or
    /// timed for, under its key now or either it had as a source.
    pub fn from_pin_key(key: &str) -> Option<Self> {
        Self::from_key(key).or_else(|| Self::saved_key(key).then_some(Provider::MusixmatchSaved))
    }

    /// Whether `key` is the saved Musixmatch lyrics', now or from when it was a source.
    pub fn saved_key(key: &str) -> bool {
        matches!(key, "musixmatch-saved" | "musixmatch-richsync" | "musixmatch-synced")
    }

    pub fn name(self) -> &'static str {
        match self {
            Provider::BLyricsRich | Provider::BLyricsSynced => "Better Lyrics",
            Provider::UnisonRich | Provider::UnisonWord | Provider::UnisonSynced | Provider::UnisonPlain => "Unison",
            Provider::BinimumRich | Provider::BinimumSynced => "BiniLyrics",
            // Named by where they come from, as LRCLib through the same API is: Better
            // Lyrics' names for them don't say it (#507).
            Provider::PortatoRich => "QQ Music (Portato)",
            Provider::SpotifySynced | Provider::SpotifyPlain => "Spotify",
            Provider::NctSynced => "NCT",
            Provider::LrclibSynced | Provider::LrclibPlain => "LRCLib",
            Provider::LegatoSynced => "KuGou (Legato)",
            Provider::NeteaseWord | Provider::NeteaseSynced | Provider::NeteasePlain => "NetEase Cloud Music",
            Provider::YoutubeCaptionsManual => "YouTube CC",
            Provider::YoutubeCaptions => "YouTube CC (ASR)",
            Provider::CloudLyrics => "Cloud Lyrics",
            Provider::OriginalRetimed => crate::tr!("player-lyrics-original-retimed"),
            Provider::YoutubePlain => "YouTube Music",
            Provider::MusixmatchSaved => "Musixmatch",
        }
    }

    pub fn is_unison(self) -> bool {
        matches!(self, Provider::UnisonRich | Provider::UnisonWord | Provider::UnisonSynced | Provider::UnisonPlain)
    }

    /// NetEase is only asked while one of these is on; they start off.
    pub fn is_netease(self) -> bool {
        matches!(self, Provider::NeteaseWord | Provider::NeteaseSynced | Provider::NeteasePlain)
    }

    pub fn sync(self) -> SyncKind {
        match self {
            Provider::BLyricsRich | Provider::UnisonRich | Provider::BinimumRich => SyncKind::Syllable,
            Provider::UnisonWord | Provider::PortatoRich | Provider::NeteaseWord => SyncKind::Word,
            Provider::BLyricsSynced
            | Provider::UnisonSynced
            | Provider::BinimumSynced
            | Provider::SpotifySynced
            | Provider::NctSynced
            | Provider::LrclibSynced
            | Provider::LegatoSynced
            | Provider::NeteaseSynced
            | Provider::YoutubeCaptionsManual
            | Provider::YoutubeCaptions
            | Provider::CloudLyrics
            | Provider::OriginalRetimed
            | Provider::MusixmatchSaved => SyncKind::Line,
            Provider::UnisonPlain | Provider::LrclibPlain | Provider::SpotifyPlain | Provider::NeteasePlain | Provider::YoutubePlain => SyncKind::Unsynced,
        }
    }
}

/// How a set of lines is timed, decided from the lines themselves (`deriveSyncType`).
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug, Serialize, Deserialize)]
pub enum Sync {
    None,
    Line,
    Word,
}

/// A timed piece of a line: a syllable, a word or several words.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Part {
    pub start: i32,
    pub dur: i32,
    pub text: String,
    /// Background vocals, shown on their own row under the line.
    pub bg: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Line {
    pub start: i32,
    pub dur: i32,
    pub text: String,
    /// Empty for line-synced and plain lyrics.
    pub parts: Vec<Part>,
    /// Singer: `v1`, `v2`, … or `v1000` for everyone.
    pub agent: Option<String>,
    /// A gap of more than five seconds nobody sings over.
    pub instrumental: bool,
    /// Translations shipped with the lyrics, by language.
    pub translations: Vec<(String, String)>,
    /// Romanization shipped with the lyrics, and its timing when it has some.
    pub romanization: Option<String>,
    pub timed_roman: Vec<Part>,
}

impl Line {
    pub fn end(&self) -> i32 {
        self.start + self.dur
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Lyrics {
    pub lines: Vec<Line>,
    pub sync: Sync,
    pub provider: Provider,
    /// Language the source says the lyrics are in.
    pub language: Option<String>,
    pub songwriters: Vec<String>,
    /// Unison's credit: its song page and who submitted the lyrics.
    #[serde(default)]
    pub unison: Option<UnisonCredit>,
}

/// Unison asks every app to credit it and the lyrics' submitter, both linked.
#[derive(Clone, Debug, PartialEq, Hash, Serialize, Deserialize)]
pub struct UnisonCredit {
    pub video_id: String,
    /// `submitter.displayName` and `submitter.keyId`.
    pub submitter: Option<(String, String)>,
}

impl UnisonCredit {
    pub fn song_url(&self) -> String {
        format!("https://unison.betterlyrics.org/song/{}", self.video_id)
    }

    pub fn submitter_url(key_id: &str) -> String {
        format!("https://unison.betterlyrics.org/curator/{key_id}")
    }
}

impl Lyrics {
    pub fn new(provider: Provider, lines: Vec<Line>, language: Option<String>, songwriters: Vec<String>) -> Option<Self> {
        let lines: Vec<Line> = lines
            .into_iter()
            .filter(|l| l.instrumental || !is_credit_line(&l.text))
            .collect();
        if lines.is_empty() {
            return None;
        }
        let sync = derive_sync(&lines);
        Some(Self { lines, sync, provider, language, songwriters, unison: None })
    }
}

/// `deriveSyncType`: richsync if any sung line has a part with a duration.
fn derive_sync(lines: &[Line]) -> Sync {
    if lines.iter().any(|l| !l.instrumental && l.parts.iter().any(|p| p.dur != 0)) {
        Sync::Word
    } else if lines.iter().all(|l| l.start == 0) {
        Sync::None
    } else {
        Sync::Line
    }
}

/// Every source that had lyrics for a song, in default priority order.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct LyricsSet {
    #[serde(deserialize_with = "known_sources")]
    pub sources: Vec<Lyrics>,
}

/// A downloaded song's saved lyrics without any source the app can't read: the rest of
/// the song's lyrics still do.
fn known_sources<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Vec<Lyrics>, D::Error> {
    let all = Vec::<Value>::deserialize(d)?;
    let mut sources: Vec<Lyrics> = all.into_iter().filter_map(|l| serde_json::from_value(l).ok()).collect();
    // Musixmatch's word and line timed lyrics both read as the one saved source: the first
    // with words sung is kept.
    let saved = |l: &Lyrics| l.provider == Provider::MusixmatchSaved;
    if let Some(keep) = sources.iter().position(|l| saved(l) && usable(l)).or_else(|| sources.iter().position(saved)) {
        let mut i = 0;
        sources.retain(|l| {
            i += 1;
            !saved(l) || i - 1 == keep
        });
    }
    Ok(sources)
}

impl LyricsSet {
    pub fn get(&self, p: Provider) -> Option<&Lyrics> {
        self.sources.iter().find(|l| l.provider == p)
    }

    /// Unison lyrics saved before they carried its credit get one crediting Unison alone,
    /// linked to `video_id`'s page there: who submitted them comes with the next fresh look.
    pub fn credit_unison(&mut self, video_id: &str) {
        for l in self.sources.iter_mut().filter(|l| l.provider.is_unison() && l.unison.is_none()) {
            l.unison = Some(UnisonCredit { video_id: video_id.to_owned(), submitter: None });
        }
    }
}

/// Lyrics worth showing: some line is sung (the extension's `hideInstrumentalOnly`).
pub fn usable(l: &Lyrics) -> bool {
    l.lines.iter().any(|x| !x.instrumental && !x.text.trim().is_empty())
}

/// Sources that have lyrics for a song, in the listener's `order` (switched-off ones
/// left out), then Musixmatch lyrics a download kept.
pub fn available(order: &[(Provider, bool)], set: &LyricsSet) -> Vec<Provider> {
    let saved = Some(Provider::MusixmatchSaved).filter(|p| set.get(*p).is_some_and(usable));
    order.iter().filter(|(p, on)| *on && set.get(*p).is_some_and(usable)).map(|(p, _)| *p).chain(saved).collect()
}

/// The source a song's lyrics come from: its pick when that has lyrics, else the first
/// in the listener's order that does (`orderByPin`, then fall through on failure).
pub fn choose(order: &[(Provider, bool)], pins: &HashMap<String, Provider>, video_id: &str, set: &LyricsSet) -> Option<Provider> {
    let available = available(order, set);
    pins.get(video_id).filter(|p| available.contains(p)).copied().or_else(|| available.first().copied())
}

/// Lyrics as LRC, a `[mm:ss.xx]` line each, for players that read timed lyrics from a
/// file's lyrics tag. A break nobody sings over is an empty timed line, so the last
/// line sung doesn't stay up through it. Lyrics without timing are just their words.
/// `shift_ms` is added to every stamp: the song's own timing, as set in the app.
pub fn to_lrc(l: &Lyrics, shift_ms: i32) -> String {
    if l.sync == Sync::None {
        return plain_words(l);
    }
    let stamp = |ms: i32| {
        let cs = (ms + shift_ms).max(0) / 10;
        format!("[{:02}:{:02}.{:02}]", cs / 6000, cs / 100 % 60, cs % 100)
    };
    let mut out = Vec::with_capacity(l.lines.len());
    for (i, line) in l.lines.iter().enumerate() {
        if line.instrumental {
            out.push(stamp(line.start));
            continue;
        }
        let text = line.text.trim();
        if text.is_empty() {
            out.push(stamp(line.start));
            continue;
        }
        out.push(format!("{}{text}", stamp(line.start)));
        // A long quiet after this line that the lyrics don't mark: clear it at its end.
        let next = l.lines.get(i + 1);
        let quiet = next.map_or(line.dur > 0, |n| !n.instrumental && line.dur > 0 && n.start - line.end() > 5000);
        if quiet {
            out.push(stamp(line.end()));
        }
    }
    out.join("\n")
}

/// The words, a sung line each.
pub fn plain_words(l: &Lyrics) -> String {
    l.lines.iter().filter(|l| !l.instrumental).map(|l| l.text.trim()).collect::<Vec<_>>().join("\n").trim().to_owned()
}

// ------------------------------------------------------------------- API client

pub struct Client {
    http: reqwest::Client,
    jwt_file: PathBuf,
    webview_profile: PathBuf,
    cache_dir: PathBuf,
    health_file: PathBuf,
    jwt: tokio::sync::Mutex<Option<String>>,
    /// When the Turnstile challenge last failed; it isn't retried for a while, so
    /// every new song doesn't start another WebView2.
    challenge_failed: std::sync::Mutex<Option<std::time::Instant>>,
    /// The last few songs' lyrics, for replays and going back.
    recent: std::sync::Mutex<std::collections::VecDeque<(String, bool, LyricsSet)>>,
    health: std::sync::Mutex<HashMap<String, LaneHealth>>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct LaneHealth {
    ema_ms: f64,
    ok: u64,
    fail: u64,
    streak: u32,
    cooldown_until: u64,
}

const CHALLENGE_RETRY: Duration = Duration::from_secs(15 * 60);
const RECENT: usize = 12;
const CACHE_MAX_AGE_SECS: u64 = 7 * 24 * 3600;
const CACHE_MAX_FILES: usize = 250;

pub struct Query<'a> {
    pub video_id: &'a str,
    pub song: &'a str,
    pub artist: &'a str,
    pub album: Option<&'a str>,
    pub duration: Option<u32>,
    /// The title and artist to match by name alone (LRCLib): see `ytm::lyrics_names`.
    pub bare_song: &'a str,
    pub main_artist: &'a str,
}

impl Client {
    pub fn new(http: reqwest::Client, data_dir: &Path) -> Self {
        let jwt_file = data_dir.join("lyrics_jwt");
        let cache_dir = data_dir.join("lyrics_cache");
        let health_file = data_dir.join("lyrics_health.json");
        let _ = std::fs::create_dir_all(&cache_dir);
        let cached = std::fs::read_to_string(&jwt_file).ok().filter(|t| jwt_seconds_left(t) > 3600);
        let health = std::fs::read_to_string(&health_file)
            .ok()
            .and_then(|s| serde_json::from_str::<HashMap<String, LaneHealth>>(&s).ok())
            .unwrap_or_default();
        Self {
            http,
            jwt_file,
            webview_profile: data_dir.join("webview-lyrics"),
            cache_dir,
            health_file,
            jwt: tokio::sync::Mutex::new(cached),
            challenge_failed: Default::default(),
            recent: Default::default(),
            health: std::sync::Mutex::new(health),
        }
    }

    fn lane_timeout(&self, lane: &str, base: Duration) -> Duration {
        let now = crate::unix_secs();
        let guard = self.health.lock().unwrap();
        let Some(h) = guard.get(lane) else {
            return base;
        };
        if h.cooldown_until > now {
            return Duration::from_millis(1800);
        }
        if h.streak >= 2 {
            return base.min(Duration::from_secs(4));
        }
        base
    }

    fn record_lane(&self, lane: &str, elapsed_ms: u64, ok: bool) {
        let now = crate::unix_secs();
        let snapshot = {
            let mut guard = self.health.lock().unwrap();
            let h = guard.entry(lane.to_owned()).or_default();
            let sample = (elapsed_ms as f64).clamp(20.0, 20_000.0);
            h.ema_ms = if h.ema_ms <= 1.0 { sample } else { h.ema_ms * 0.7 + sample * 0.3 };
            if ok {
                h.ok += 1;
                h.streak = 0;
                h.cooldown_until = 0;
            } else {
                h.fail += 1;
                h.streak = h.streak.saturating_add(1);
                if h.streak >= 3 {
                    h.cooldown_until = now.saturating_add(90);
                }
            }
            serde_json::to_string_pretty(&*guard).ok()
        };
        if let Some(json) = snapshot {
            let _ = std::fs::write(&self.health_file, json);
        }
    }

    fn cache_path(&self, video_id: &str, netease_on: bool) -> PathBuf {
        let safe: String = video_id
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '-' | '_') { c } else { '_' })
            .collect();
        self.cache_dir.join(format!("{safe}_v2_n{}_a{}.json", u8::from(netease_on), u8::from(AUDIO_TRANSCRIPTION.load(Ordering::Relaxed))))
    }

    fn load_disk_cache(&self, video_id: &str, netease_on: bool) -> Option<LyricsSet> {
        let p = self.cache_path(video_id, netease_on);
        let meta = std::fs::metadata(&p).ok()?;
        let age = meta.modified().ok().and_then(|t| t.elapsed().ok()).map_or(u64::MAX, |d| d.as_secs());
        if age > CACHE_MAX_AGE_SECS {
            return None;
        }
        let set: LyricsSet = serde_json::from_slice(&std::fs::read(&p).ok()?).ok()?;
        // Invalidate stale cached lyrics corrupted with U+FFFD replacement chars from older chunked UTF-8 decoding.
        let has_corrupted_utf8 = set.sources.iter().any(|s| {
            s.lines.iter().any(|l| l.text.contains('\u{FFFD}'))
        });
        if has_corrupted_utf8 {
            return None;
        }
        (!set.sources.is_empty()).then_some(set)
    }

    fn save_disk_cache(&self, video_id: &str, netease_on: bool, set: &LyricsSet) {
        if set.sources.is_empty() {
            return;
        }
        let p = self.cache_path(video_id, netease_on);
        if let Ok(bytes) = serde_json::to_vec(set) {
            let _ = std::fs::write(&p, bytes);
        }
        if let Ok(entries) = std::fs::read_dir(&self.cache_dir) {
            let mut files: Vec<_> = entries
                .flatten()
                .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
                .collect();
            if files.len() > CACHE_MAX_FILES {
                files.sort_by_key(|(t, _)| *t);
                for (_, old) in files.iter().take(files.len() - CACHE_MAX_FILES) {
                    let _ = std::fs::remove_file(old);
                }
            }
        }
    }

    /// Every source's lyrics for a song (returns merged final set; see `fetch_streaming`
    /// for incremental updates).
    #[allow(dead_code)]
    pub async fn fetch(&self, q: &Query<'_>, youtube: impl Future<Output = anyhow::Result<Option<String>>>) -> anyhow::Result<LyricsSet> {
        self.fetch_streaming(q, youtube, async { Ok(vec![]) }, |_| {}).await
    }

    /// Parallel + progressive SSE lyrics fetcher with fast-first delivery and adaptive provider
    /// timeouts. Calls `on_update` as fast providers land, then refines when slower rich lyrics arrive.
    pub async fn fetch_streaming(
        &self,
        q: &Query<'_>,
        youtube: impl Future<Output = anyhow::Result<Option<String>>>,
        spotify: impl Future<Output = anyhow::Result<Vec<Lyrics>>>,
        mut on_update: impl FnMut(LyricsSet),
    ) -> anyhow::Result<LyricsSet> {
        let netease_on = NETEASE_ENABLED.load(Ordering::Relaxed);
        if let Some((_, _, l)) = self.recent.lock().unwrap().iter().find(|(id, on, _)| id == q.video_id && *on == netease_on) {
            return Ok(l.clone());
        }
        if let Some(cached) = self.load_disk_cache(q.video_id, netease_on) {
            let mut recent = self.recent.lock().unwrap();
            if recent.len() == RECENT {
                recent.pop_front();
            }
            recent.push_back((q.video_id.to_owned(), netease_on, cached.clone()));
            return Ok(cached);
        }

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Vec<Lyrics>>();
        let tx_stream = tx.clone();
        let tx_unison = tx.clone();
        let tx_spotify = tx.clone();
        let tx_lrclib = tx.clone();
        let tx_yt = tx.clone();
        let tx_netease = tx.clone();
        let tx_nct = tx.clone();
        let tx_cc = tx.clone();
        let tx_cloud = tx.clone();
        drop(tx);

        let f_stream = async {
            let t0 = std::time::Instant::now();
            match self.fetch_stream_incremental(q, |chunk| { let _ = tx_stream.send(chunk); }).await {
                Ok(hit) => self.record_lane("stream", t0.elapsed().as_millis() as u64, hit),
                Err(e) => {
                    self.record_lane("stream", t0.elapsed().as_millis() as u64, false);
                    log::warn!("better lyrics failed: {e:#}");
                }
            }
        };
        let f_unison = async {
            let t0 = std::time::Instant::now();
            match self.fetch_unison(q).await {
                Ok(s) => {
                    self.record_lane("unison", t0.elapsed().as_millis() as u64, !s.is_empty());
                    if !s.is_empty() {
                        let _ = tx_unison.send(s);
                    }
                }
                Err(e) => {
                    self.record_lane("unison", t0.elapsed().as_millis() as u64, false);
                    log::info!("unison: {e:#}");
                }
            }
        };
        let f_spotify = async {
            let t0 = std::time::Instant::now();
            match spotify.await {
                Ok(s) => {
                    self.record_lane("spotify", t0.elapsed().as_millis() as u64, !s.is_empty());
                    if !s.is_empty() {
                        let _ = tx_spotify.send(s);
                    }
                }
                Err(e) => {
                    self.record_lane("spotify", t0.elapsed().as_millis() as u64, false);
                    log::info!("spotify lyrics: {e:#}");
                }
            }
        };
        let f_lrclib = async {
            let t0 = std::time::Instant::now();
            match self.fetch_lrclib(q).await {
                Ok(s) => {
                    self.record_lane("lrclib", t0.elapsed().as_millis() as u64, !s.is_empty());
                    if !s.is_empty() {
                        let _ = tx_lrclib.send(s);
                    }
                }
                Err(e) => {
                    self.record_lane("lrclib", t0.elapsed().as_millis() as u64, false);
                    log::info!("lrclib: {e:#}");
                }
            }
        };
        let f_yt = async {
            let t0 = std::time::Instant::now();
            match youtube.await {
                Ok(Some(text)) => {
                    let s: Vec<_> = Lyrics::new(Provider::YoutubePlain, parse_plain(&text), None, vec![]).into_iter().collect();
                    self.record_lane("youtube", t0.elapsed().as_millis() as u64, !s.is_empty());
                    if !s.is_empty() {
                        let _ = tx_yt.send(s);
                    }
                }
                Ok(None) => self.record_lane("youtube", t0.elapsed().as_millis() as u64, false),
                Err(e) => {
                    self.record_lane("youtube", t0.elapsed().as_millis() as u64, false);
                    log::info!("youtube lyrics: {e:#}");
                }
            }
        };
        let f_netease = async {
            if !netease_on {
                return;
            }
            let t0 = std::time::Instant::now();
            match self.fetch_netease(q).await {
                Ok(s) => {
                    self.record_lane("netease", t0.elapsed().as_millis() as u64, !s.is_empty());
                    if !s.is_empty() {
                        let _ = tx_netease.send(s);
                    }
                }
                Err(err) => {
                    self.record_lane("netease", t0.elapsed().as_millis() as u64, false);
                    log::info!("NetEase lyrics: {err:#}");
                }
            }
        };
        let f_nct = async {
            let t0 = std::time::Instant::now();
            let s = fetch_nct_synced(&self.http, q.bare_song, q.main_artist, q.duration).await;
            self.record_lane("nct", t0.elapsed().as_millis() as u64, !s.is_empty());
            if !s.is_empty() {
                let _ = tx_nct.send(s);
            }
        };
        let f_cc = async {
            let is_yt = !q.video_id.starts_with("sp:") && q.video_id.len() == 11;
            if !is_yt {
                return;
            }
            let t0 = std::time::Instant::now();
            let dur_ms = q.duration.unwrap_or(0) as u64 * 1000;
            let hit = crate::ytm::video_captions(&self.http, q.video_id, dur_ms).await;
            if let Some((lines, is_manual)) = hit {
                let prov = if is_manual { Provider::YoutubeCaptionsManual } else { Provider::YoutubeCaptions };
                if let Some(l) = Lyrics::new(prov, lines, None, vec![]) {
                    self.record_lane("yt_cc", t0.elapsed().as_millis() as u64, true);
                    let _ = tx_cc.send(vec![l]);
                    return;
                }
            }
            self.record_lane("yt_cc", t0.elapsed().as_millis() as u64, false);
        };
        let f_cloud = async {
            let key = if !q.video_id.starts_with("sp:") && q.video_id.len() == 11 {
                format!("yt:{}", q.video_id)
            } else {
                q.video_id.to_owned()
            };
            let dur_ms = q.duration.unwrap_or(0) as i32 * 1000;
            if let Some(lines) = cloud_fetch_cached_lyrics(&self.http, &key, dur_ms).await
                && let Some(l) = Lyrics::new(Provider::CloudLyrics, lines, None, vec![])
            {
                let _ = tx_cloud.send(vec![l]);
            }
        };

        let mut sources: Vec<Lyrics> = Vec::new();
        let started = std::time::Instant::now();
        let early_window = Duration::from_millis(420);
        let mut emitted_once = false;
        let mut last_count = 0usize;

        let dur_ms = (q.duration.unwrap_or(0) as i32).saturating_mul(1000);
        let sort_sources = |sources: &mut Vec<Lyrics>| {
            sources.sort_by_key(|l| {
                let truncated = l.sync != Sync::None && is_severely_truncated_synced(&l.lines, dur_ms);
                let rank = Provider::ALL.iter().position(|p| *p == l.provider).unwrap_or(usize::MAX);
                (truncated, rank)
            });
        };

        let consumer = async {
            while let Some(batch) = rx.recv().await {
                let mut changed = false;
                for item in batch {
                    sources.retain(|o| o.provider != item.provider);
                    sources.push(item);
                    changed = true;
                }
                if !changed {
                    continue;
                }
                sort_sources(&mut sources);
                let has_rich = sources.iter().any(|l| matches!(l.provider.sync(), SyncKind::Syllable | SyncKind::Word));
                if has_rich || started.elapsed() >= early_window || !emitted_once && sources.iter().any(|l| l.provider.sync() == SyncKind::Line) {
                    if !emitted_once || sources.len() != last_count || has_rich {
                        emitted_once = true;
                        last_count = sources.len();
                        on_update(LyricsSet { sources: sources.clone() });
                    }
                }
            }
        };

        tokio::join!(
            async { tokio::join!(f_stream, f_unison, f_spotify, f_lrclib, f_yt, f_netease, f_nct, f_cc, f_cloud); },
            consumer
        );

        // If only ASR YouTube Captions landed and no Cloud Lyrics / synced source did, try polishing once via Worker.
        let has_better_than_asr = sources.iter().any(|l| {
            l.provider != Provider::YoutubeCaptions && l.provider.sync() != SyncKind::Unsynced
        });
        if !has_better_than_asr
            && let Some(asr) = sources.iter().find(|l| l.provider == Provider::YoutubeCaptions).cloned()
        {
            let key = if !q.video_id.starts_with("sp:") && q.video_id.len() == 11 {
                format!("yt:{}", q.video_id)
            } else {
                q.video_id.to_owned()
            };
            let dur_ms = q.duration.unwrap_or(0) as i32 * 1000;
            if let Some(polished) = cloud_polish_asr_lyrics(&self.http, &key, q.song, q.artist, &asr.lines, dur_ms).await
                && let Some(l) = Lyrics::new(Provider::CloudLyrics, polished, None, vec![])
            {
                sources.push(l);
            }
        }

        if let Some((title, edit, duration)) = original_lookup(q, &sources) {
            match self.search_lrclib(&title, q.main_artist).await {
                Ok(hits) => sources.extend(from_lrclib_original(&hits, &title, q.main_artist, edit, duration)),
                Err(e) => log::info!("lrclib original: {e:#}"),
            }
        }
        if sources.iter().all(|l| l.sync == Sync::None) {
            let dur_ms = (q.duration.unwrap_or(0) as i32).saturating_mul(1000);
            let ref_lines = extract_reference_lines(&sources);
            // Push synthesized line-synced lyrics immediately so YouTube Music plain lyrics
            // never sit stuck showing "chưa được đồng bộ hóa" while AI forced-alignment runs.
            if !sources.is_empty() && dur_ms > 0 {
                let mut preview = sources.clone();
                sort_sources(&mut preview);
                for l in &mut preview {
                    let plain = l.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>().join("\n");
                    let timed = synthesize_plain_lines(&plain, dur_ms);
                    if !timed.is_empty() {
                        l.lines = timed;
                        l.sync = Sync::Line;
                    }
                }
                on_update(LyricsSet { sources: preview });
            }
            let key = if !q.video_id.starts_with("sp:") && q.video_id.len() == 11 {
                format!("yt:{}", q.video_id)
            } else {
                q.video_id.to_owned()
            };
            let aligned_root = if AUDIO_TRANSCRIPTION.load(Ordering::Relaxed)
                && let Some(path) = crate::downloads::path(q.video_id)
            {
                transcribe_download_with_reference(
                    &self.http,
                    path,
                    Some((&key, q.song, q.artist)),
                    ref_lines.as_deref(),
                    dur_ms,
                )
                .await
            } else if let Some(refs) = ref_lines.as_deref()
                && q.duration.is_some_and(|d| (20..=600).contains(&d))
            {
                align_youtube_stream_with_reference(&self.http, q.video_id, q.song, q.artist, refs, dur_ms).await
            } else {
                None
            };
            if let Some(root) = aligned_root
                && let Some(lines) = parse_worker_lines(&root, dur_ms)
                && let Some(l) = Lyrics::new(Provider::CloudLyrics, lines, None, vec![])
            {
                sources.push(l);
                sort_sources(&mut sources);
                on_update(LyricsSet { sources: sources.clone() });
            }
        }
        if sources.is_empty() {
            return Ok(LyricsSet::default());
        }
        sort_sources(&mut sources);
        if sources.iter().all(|l| l.sync == Sync::None)
            && let Some(seconds) = q.duration.filter(|d| *d > 0)
        {
            for l in &mut sources {
                let plain = l.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>().join("\n");
                let timed = synthesize_plain_lines(&plain, (seconds as i32).saturating_mul(1000));
                if !timed.is_empty() {
                    l.lines = timed;
                    l.sync = Sync::Line;
                }
            }
        }
        let set = LyricsSet { sources };
        self.save_disk_cache(q.video_id, netease_on, &set);
        let mut recent = self.recent.lock().unwrap();
        if recent.len() == RECENT {
            recent.pop_front();
        }
        recent.push_back((q.video_id.to_owned(), netease_on, set.clone()));
        Ok(set)
    }

    async fn fetch_stream_incremental(&self, q: &Query<'_>, mut on_batch: impl FnMut(Vec<Lyrics>)) -> anyhow::Result<bool> {
        let mut jwt = self.token(false).await?;
        let timeout = self.lane_timeout("stream", Duration::from_secs(10));
        for attempt in 0..2 {
            let mut form = vec![("videoId", q.video_id.to_owned())];
            if !q.song.is_empty() {
                form.push(("song", q.song.to_owned()));
            }
            if !q.artist.is_empty() {
                form.push(("artist", q.artist.to_owned()));
            }
            if let Some(d) = q.duration.filter(|d| *d > 0) {
                form.push(("duration", d.to_string()));
            }
            if let Some(a) = q.album {
                form.push(("album", a.to_owned()));
            }
            form.push(("alwaysFetchMetadata", "false".to_owned()));
            form.push(("token", jwt.clone()));
            let mut resp = self
                .http
                .post(format!("{API}v2/lyrics"))
                .header(reqwest::header::USER_AGENT, concat!("ytm-rs/", env!("CARGO_PKG_VERSION"), " (+https://github.com/grapedjuice/ytm-rs)"))
                .form(&form)
                .timeout(timeout)
                .send()
                .await?;
            if resp.status() == reqwest::StatusCode::FORBIDDEN && attempt == 0 {
                jwt = self.token(true).await?;
                continue;
            }
            resp = resp.error_for_status()?;
            let mut raw_bytes: Vec<u8> = Vec::new();
            let mut dur_ms = q.duration.unwrap_or(0) as i32 * 1000;
            let (mut title, mut artist) = (q.song.to_owned(), q.artist.to_owned());
            let mut any_hit = false;
            while let Some(chunk) = resp.chunk().await? {
                // Accumulate raw bytes before decoding UTF-8 so multi-byte characters (e.g. Vietnamese `ế` = 3 bytes)
                // split across network chunks are never turned into `` (U+FFFD).
                raw_bytes.extend_from_slice(&chunk);
                if let Some((sep_pos, sep_len)) = find_last_sse_sep(&raw_bytes) {
                    let complete_bytes: Vec<u8> = raw_bytes.drain(..sep_pos + sep_len).collect();
                    let complete = String::from_utf8_lossy(&complete_bytes[..sep_pos])
                        .replace("\r\n\r\n", "\n\n");
                    let mut parsed = Vec::new();
                    for block in complete.split("\n\n") {
                        parse_sse_block(block, q, &mut dur_ms, &mut title, &mut artist, &mut parsed);
                    }
                    if !parsed.is_empty() {
                        any_hit = true;
                        on_batch(parsed);
                    }
                }
            }
            if !raw_bytes.is_empty() {
                let tail = String::from_utf8_lossy(&raw_bytes);
                if !tail.trim().is_empty() {
                    let mut parsed = Vec::new();
                    for block in tail.split("\n\n").flat_map(|b| b.split("\r\n\r\n")) {
                        parse_sse_block(block, q, &mut dur_ms, &mut title, &mut artist, &mut parsed);
                    }
                    if !parsed.is_empty() {
                        any_hit = true;
                        on_batch(parsed);
                    }
                }
            }
            return Ok(any_hit);
        }
        unreachable!()
    }

    /// NetEase Cloud Music: the recording `netease_matches` picks, then its lyrics in every
    /// timing it has, with its translation and romanization. Tries up to 3 ranked candidates
    /// (skipping credit-only or empty sheets) and falls back to title-only search when needed.
    async fn fetch_netease(&self, q: &Query<'_>) -> anyhow::Result<Vec<Lyrics>> {
        let Some(duration) = q.duration.filter(|d| *d > 0) else { return Ok(vec![]) };
        let duration = duration.saturating_mul(1000);
        let song_ms = duration.min(i32::MAX as u32) as i32;
        let base_title = netease_base(q.bare_song).unwrap_or_else(|| q.bare_song.to_owned());
        if base_title.trim().is_empty() {
            return Ok(vec![]);
        }
        let get = |path: &str| self.http.get(format!("{NETEASE}{path}")).header(reqwest::header::REFERER, NETEASE)
            .header(reqwest::header::USER_AGENT, "Mozilla/5.0").timeout(Duration::from_secs(4));
        let lyrics = |id: u64| async move {
            let lyrics: Value = get("/api/song/lyric/v1").query(&[("id", id.to_string().as_str()), ("lv", "-1"), ("tv", "-1"), ("rv", "-1"), ("yv", "-1")])
                .send().await?.error_for_status()?.json().await?;
            anyhow::Ok(netease_lyrics(&lyrics, song_ms))
        };
        let word = |l: &Lyrics| l.provider == Provider::NeteaseWord;

        // Primary query: "<title> <artist>" (when artist is known).
        if !q.main_artist.trim().is_empty() {
            let query = format!("{base_title} {}", q.main_artist);
            let found: Value = get("/api/cloudsearch/pc").query(&[("s", query.as_str()), ("type", "1"), ("limit", "10")])
                .send().await?.error_for_status()?.json().await?;
            let ids = netease_matches(&found["result"]["songs"], q.bare_song, q.main_artist, duration);
            let mut first = Vec::new();
            let mut remaining = Vec::new();
            let mut tried = 0usize;
            for id in ids {
                if first.is_empty() && tried < 3 {
                    tried += 1;
                    match lyrics(id).await {
                        Ok(got) if got.iter().any(usable) => first = got,
                        Ok(_) => {}
                        Err(e) => log::info!("NetEase: candidate {id}: {e:#}"),
                    }
                } else if !first.is_empty() && remaining.len() < 2 {
                    remaining.push(id);
                }
            }
            if !first.is_empty() {
                if !first.iter().any(word) && !remaining.is_empty() {
                    let (a, b) = (remaining.first().copied(), remaining.get(1).copied());
                    let ask = |id: Option<u64>| async move { if let Some(id) = id { Some(lyrics(id).await) } else { None } };
                    let (a, b) = tokio::join!(ask(a), ask(b));
                    for other in [a, b].into_iter().flatten() {
                        match other {
                            Ok(other) if other.iter().any(word) => {
                                first.extend(other.into_iter().filter(word));
                                break;
                            }
                            Ok(_) => {}
                            Err(e) => log::info!("NetEase: another release's lyrics: {e:#}"),
                        }
                    }
                }
                return Ok(first);
            }
        }

        // Secondary fallback: title-only search requiring exact normalized title match within 15 s.
        let want_title = netease_norm(&base_title);
        let found: Value = get("/api/cloudsearch/pc").query(&[("s", base_title.as_str()), ("type", "1"), ("limit", "8")])
            .send().await?.error_for_status()?.json().await?;
        let mut fallback: Vec<(u64, u64)> = found["result"]["songs"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|song| {
                let id = song["id"].as_u64()?;
                let len = song["dt"].as_u64().or_else(|| song["duration"].as_u64())?;
                let delta = len.abs_diff(u64::from(duration));
                if delta > 15_000 {
                    return None;
                }
                let names = netease_names(song);
                if !names.iter().any(|n| *n == want_title) {
                    return None;
                }
                Some((delta, id))
            })
            .collect();
        fallback.sort_by_key(|&(delta, id)| (delta, id));
        for (_, id) in fallback.into_iter().take(3) {
            match lyrics(id).await {
                Ok(got) if got.iter().any(usable) => return Ok(got),
                Ok(_) => {}
                Err(e) => log::info!("NetEase fallback candidate {id}: {e:#}"),
            }
        }
        Ok(vec![])
    }

    async fn fetch_unison(&self, q: &Query<'_>) -> anyhow::Result<Vec<Lyrics>> {
        let mut params = vec![("v", q.video_id.to_owned()), ("song", q.song.to_owned()), ("artist", q.artist.to_owned())];
        params.push(("duration", q.duration.unwrap_or(0).to_string()));
        if let Some(a) = q.album {
            params.push(("album", a.to_owned()));
        }
        let resp = self.http.get(UNISON_API).query(&params).timeout(self.lane_timeout("unison", Duration::from_secs(6))).send().await?;
        if resp.status() == reqwest::StatusCode::NOT_FOUND {
            return Ok(vec![]);
        }
        let v: Value = resp.error_for_status()?.json().await?;
        Ok(from_unison(&v["data"], q.video_id, q.duration.unwrap_or(0) as i32 * 1000))
    }

    /// LRCLib's best match by bare title and first artist (preferring <= 3 s, fallback <= 12 s),
    /// then by bare title alone when artists differ across platforms.
    async fn fetch_lrclib(&self, q: &Query<'_>) -> anyhow::Result<Vec<Lyrics>> {
        let Some(dur_s) = q.duration.filter(|d| *d > 0) else { return Ok(vec![]) };
        if q.bare_song.is_empty() {
            return Ok(vec![]);
        }
        let dur_ms = (dur_s as i32).saturating_mul(1000);
        if !q.main_artist.is_empty() {
            let hits = self.search_lrclib(q.bare_song, q.main_artist).await?;
            let found = from_lrclib(&hits, dur_ms);
            if !found.is_empty() {
                return Ok(found);
            }
        }
        let hits = self.search_lrclib_title(q.bare_song).await?;
        Ok(from_lrclib_relaxed_for_artist(&hits, q.bare_song, q.main_artist, dur_ms))
    }

    async fn search_lrclib(&self, title: &str, artist: &str) -> anyhow::Result<Vec<Value>> {
        Ok(self.http
            .get(LRCLIB_SEARCH)
            .query(&[("track_name", title), ("artist_name", artist)])
            // LRCLib asks clients to say who they are.
            .header(reqwest::header::USER_AGENT, concat!("ytm-rs/", env!("CARGO_PKG_VERSION"), " (https://github.com/grapedjuice/ytm-rs)"))
            .timeout(self.lane_timeout("lrclib", Duration::from_secs(5)))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }

    async fn search_lrclib_title(&self, title: &str) -> anyhow::Result<Vec<Value>> {
        Ok(self.http
            .get(LRCLIB_SEARCH)
            .query(&[("track_name", title)])
            .header(reqwest::header::USER_AGENT, concat!("ytm-rs/", env!("CARGO_PKG_VERSION"), " (https://github.com/grapedjuice/ytm-rs)"))
            .timeout(self.lane_timeout("lrclib", Duration::from_secs(5)))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }

    /// A valid JWT, from cache or by running the Turnstile challenge.
    async fn token(&self, force_new: bool) -> anyhow::Result<String> {
        let mut slot = self.jwt.lock().await;
        if let Some(t) = slot.as_ref().filter(|t| !force_new && jwt_seconds_left(t) > 60) {
            return Ok(t.clone());
        }
        if self.challenge_failed.lock().unwrap().is_some_and(|at| at.elapsed() < CHALLENGE_RETRY) {
            anyhow::bail!("lyrics verification failed recently; retrying later");
        }
        let profile = self.webview_profile.clone();
        let turnstile = match tokio::task::spawn_blocking(move || crate::turnstile::obtain(profile)).await? {
            Ok(t) => t,
            Err(e) => {
                *self.challenge_failed.lock().unwrap() = Some(std::time::Instant::now());
                return Err(e);
            }
        };
        // A failed token exchange is a failed challenge like any webview error; without
        // stamping the backoff here, every song re-ran the whole popup.
        let jwt = async {
            let resp: Value = self
                .http
                .post(format!("{API}verify-turnstile"))
                .json(&serde_json::json!({ "token": turnstile }))
                .timeout(Duration::from_secs(15))
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            anyhow::Ok(resp["jwt"].as_str().ok_or_else(|| anyhow::anyhow!("no JWT in response"))?.to_owned())
        }
        .await
        .inspect_err(|_| *self.challenge_failed.lock().unwrap() = Some(std::time::Instant::now()))?;
        let _ = std::fs::write(&self.jwt_file, &jwt);
        log::info!("lyrics: new access token ({}h)", jwt_seconds_left(&jwt) / 3600);
        *slot = Some(jwt.clone());
        Ok(jwt)
    }
}

fn jwt_seconds_left(jwt: &str) -> i64 {
    use base64::Engine;
    let Some(payload) = jwt.split('.').nth(1) else { return 0 };
    let Ok(bytes) = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload.trim_end_matches('=')) else {
        return 0;
    };
    let exp = serde_json::from_slice::<Value>(&bytes).ok().and_then(|v| v["exp"].as_i64()).unwrap_or(0);
    let now = crate::unix_secs() as i64;
    exp - now
}

// ------------------------------------------------------------------- provider results

/// Every provider's lyrics out of a complete SSE response (`processStreamData`).
#[cfg(test)]
pub fn from_stream(body: &str, q: &Query) -> Vec<Lyrics> {
    let mut out: Vec<Lyrics> = Vec::new();
    let mut dur_ms = q.duration.unwrap_or(0) as i32 * 1000;
    let (mut title, mut artist) = (q.song.to_owned(), q.artist.to_owned());
    for block in body.split("\n\n").flat_map(|b| b.split("\r\n\r\n")) {
        parse_sse_block(block, q, &mut dur_ms, &mut title, &mut artist, &mut out);
    }
    out
}

/// Finds the byte offset and length of the last SSE event boundary (`\r\n\r\n` or `\n\n`).
/// Because `\r` and `\n` are ASCII bytes (`< 0x80`), splitting at this offset never cuts a multi-byte UTF-8 character.
fn find_last_sse_sep(buf: &[u8]) -> Option<(usize, usize)> {
    if buf.len() < 2 {
        return None;
    }
    let mut i = buf.len();
    while i >= 2 {
        if i >= 4 && &buf[i - 4..i] == b"\r\n\r\n" {
            return Some((i - 4, 4));
        }
        if &buf[i - 2..i] == b"\n\n" {
            return Some((i - 2, 2));
        }
        i -= 1;
    }
    None
}

fn parse_sse_block(
    block: &str,
    q: &Query,
    dur_ms: &mut i32,
    title: &mut String,
    artist: &mut String,
    out: &mut Vec<Lyrics>,
) {
    let mut event = "";
    let mut data = String::new();
    for line in block.lines() {
        if let Some(e) = line.strip_prefix("event:") {
            event = e.trim();
        } else if let Some(d) = line.strip_prefix("data:") {
            data.push_str(d.trim());
        }
    }
    if data.is_empty() || data == "[DONE]" {
        return;
    }
    let Ok(v) = serde_json::from_str::<Value>(&data) else { return };
    if event == "metadata" {
        if let Some(d) = v["duration"].as_str().and_then(|d| d.parse::<f64>().ok()).or_else(|| v["duration"].as_f64()) {
            *dur_ms = (d * 1000.0) as i32;
        }
        if let Some(s) = v["song"].as_str() {
            *title = s.to_owned();
        }
        if let Some(a) = v["artist"].as_str() {
            *artist = a.to_owned();
        }
        return;
    }
    let _ = q;
    let r = &v["results"];
    let s = |k: &str| r[k].as_str().filter(|s| !s.is_empty());
    let mut push = |p: Provider, lines: Vec<Line>, lang: Option<String>, writers: Vec<String>| {
        if let Some(l) = Lyrics::new(p, lines, lang, writers) {
            out.retain(|o| o.provider != p);
            out.push(l);
        }
    };
    match v["provider"].as_str().unwrap_or_default() {
        "lrclib" => {
            if let Some(t) = s("synced") {
                push(Provider::LrclibSynced, parse_lrc(t, *dur_ms), None, lrc_songwriters(t));
            }
            if let Some(t) = s("plain") {
                push(Provider::LrclibPlain, parse_plain(t), None, vec![]);
            }
        }
        "kugou" => {
            if let Some(t) = s("lyrics").and_then(|t| serde_json::from_str::<Value>(t).ok()).and_then(|j| j["lyrics"].as_str().map(str::to_owned)) {
                push(Provider::LegatoSynced, parse_lrc(&t, *dur_ms), None, lrc_songwriters(&t));
            }
        }
        "qq" => {
            if let Some(t) = s("lyrics").and_then(|t| serde_json::from_str::<Value>(t).ok()).and_then(|j| j["lyrics"].as_str().map(str::to_owned)) {
                push(Provider::PortatoRich, parse_qrc(&t, *dur_ms, Some((title, artist))), None, qrc_songwriters(&t));
            }
        }
        "golyrics" => {
            if let Some(raw) = s("lyrics") {
                let ttml = serde_json::from_str::<Value>(raw).ok().and_then(|j| j["ttml"].as_str().map(str::to_owned)).unwrap_or_else(|| raw.to_owned());
                let t = parse_ttml(&ttml, *dur_ms);
                let p = if t.word_synced { Provider::BLyricsRich } else { Provider::BLyricsSynced };
                push(p, t.lines, t.language, t.songwriters);
            }
        }
        "binimum" => {
            if let Some(raw) = s("lyrics") {
                let t = parse_ttml(raw, *dur_ms);
                let word = match r["timingType"].as_str() {
                    Some("syllable") => true,
                    Some("line") => false,
                    _ => t.word_synced,
                };
                let p = if word { Provider::BinimumRich } else { Provider::BinimumSynced };
                push(p, t.lines, t.language, t.songwriters);
            }
        }
        _ => {}
    }
}

/// A name for comparing: letters and digits only, in one width and case, with "Slowed
/// Down" and "Speed Up" spelt as the shorter forms other releases use.
fn netease_norm(name: &str) -> String {
    let n: String = name.nfkc().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect();
    n.replace("sloweddown", "slowed").replace("speedup", "spedup")
}

/// A NetEase song's or artist's name and its other names, for comparing.
fn netease_names(v: &Value) -> Vec<String> {
    let other = ["alia", "alias", "tns", "transNames"].into_iter().filter_map(|k| v[k].as_array()).flatten().filter_map(Value::as_str);
    v["name"].as_str().into_iter().chain(other).map(netease_norm).filter(|n| !n.is_empty()).collect()
}

/// Latin letters, accented ones too.
fn latin(s: &str) -> bool {
    s.chars().filter(|c| c.is_alphabetic()).all(|c| c.is_ascii() || matches!(c, '\u{C0}'..='\u{24F}' | '\u{1E00}'..='\u{1EFF}'))
}

/// The title before its translation: "晴天" for "晴天 (Sunny Day)", "孤勇者" for "孤勇者 -
/// Warrior of the Darkness", and for "孤勇者 (《英雄聯盟》主題曲) - Warrior of the Darkness"
/// too, one at a time from the end. Only a title in another script has one, and a bracket
/// or dash naming a version ("(Live)", "- Slowed") isn't a translation. After a dash it's
/// Latin letters alone, as "A - B" can be all of a title.
fn netease_base(title: &str) -> Option<String> {
    const VERSION_WORDS: &[&str] =
        &["live", "remix", "mix", "edit", "slowed", "sped", "speed", "nightcore", "daycore", "reverb", "acoustic", "instrumental", "inst", "version", "ver", "cover", "demo", "karaoke", "remaster", "remastered"];
    // In one width, so "（Ｌｉｖｅ）" reads as "(Live)".
    let t: String = title.nfkc().collect();
    let t = t.trim_end();
    let (base, extra) = match t.rfind(['(', '[']) {
        Some(open) if t.ends_with([')', ']']) => t.split_at(open),
        _ => [" - ", " – ", " — "].into_iter().find_map(|dash| t.rsplit_once(dash)).filter(|(_, extra)| extra.chars().any(char::is_alphabetic) && latin(extra))?,
    };
    let extra = extra.to_lowercase();
    let version = extra.split(|c: char| !c.is_alphanumeric()).any(|w| VERSION_WORDS.contains(&w))
        || ["版", "现场", "現場", "伴奏", "翻唱"].iter().any(|w| extra.contains(w));
    let base = (!version && base.chars().any(char::is_alphabetic) && !latin(base)).then(|| base.trim_end().to_owned())?;
    Some(netease_base(&base).unwrap_or(base))
}

/// The NetEase recordings that are this song, best first: the same title (or the title
/// before its translation, or one of the hit's other names), an artist going by the
/// artist's name, and a length within 4 s. Slowed and sped-up releases say so in their
/// titles, so they only match their own entry. When YouTube writes the artist in another
/// script ("Kenshi Yonezu" for 米津玄師), the title has to match, the length be within a
/// second, and every such hit be by the same artist. A hit with the whole title beats one
/// with the title before its translation. After the best come its other releases: the same
/// name by the same artists, within a second of its length, whether or not NetEase gives
/// them the artist's other name ("Lemon" on the album isn't by "Kenshi Yonezu").
fn netease_matches(hits: &Value, title: &str, artist: &str, duration: u32) -> Vec<u64> {
    struct Hit<'a> {
        shortened: bool,
        // Only another name of it ("Lemon (Live)", also known as "Lemon") is the title.
        aliased: bool,
        delta: u64,
        id: u64,
        length: u64,
        name: String,
        first: &'a str,
        credits: Vec<String>,
    }
    let titles: Vec<String> = std::iter::once(title.to_owned()).chain(netease_base(title)).map(|t| netease_norm(&t)).filter(|t| !t.is_empty()).collect();
    let (artist_latin, artist) = (latin(artist), netease_norm(artist));
    if titles.is_empty() || artist.is_empty() {
        return vec![];
    }
    // Every hit with the title, and which of them are by the artist's name or by length.
    let mut all = Vec::new();
    let mut named = Vec::new();
    let mut by_length = Vec::new();
    for song in hits.as_array().into_iter().flatten() {
        let (Some(id), Some(length)) = (song["id"].as_u64(), song["dt"].as_u64().or_else(|| song["duration"].as_u64())) else { continue };
        let delta = length.abs_diff(u64::from(duration));
        let artists = song["ar"].as_array().or_else(|| song["artists"].as_array()).map(Vec::as_slice).unwrap_or_default();
        let names = netease_names(song);
        if delta > 4000 || !names.iter().any(|n| titles.contains(n)) {
            continue;
        }
        let first = artists.first().and_then(|a| a["name"].as_str()).unwrap_or_default();
        let mut credits: Vec<String> = artists.iter().map(|a| netease_norm(a["name"].as_str().unwrap_or_default())).collect();
        credits.sort();
        let shortened = !names.contains(&titles[0]);
        let name = netease_norm(song["name"].as_str().unwrap_or_default());
        let hit = Hit { shortened, aliased: !titles.contains(&name), delta, id, length, name, first, credits };
        if artists.iter().any(|a| netease_names(a).contains(&artist)) {
            named.push(all.len());
        } else if !first.is_empty() && delta <= 1000 && latin(first) != artist_latin {
            by_length.push(all.len());
        }
        all.push(hit);
    }
    // By length alone, only when every such hit is by one artist.
    let picks = if !named.is_empty() || by_length.windows(2).any(|w| all[w[0]].first != all[w[1]].first) { named } else { by_length };
    let Some(best) = picks.iter().map(|&i| &all[i]).min_by_key(|h| (h.shortened, h.aliased, h.delta, h.id)) else { return vec![] };
    let mut same: Vec<&Hit> = all.iter().filter(|h| h.name == best.name && h.credits == best.credits && h.length.abs_diff(best.length) <= 1000).collect();
    same.sort_by_key(|h| (h.id != best.id, h.delta, h.id));
    same.iter().map(|h| h.id).collect()
}

/// Lines of NetEase's own that aren't lyrics: who holds the rights, and "pure music,
/// enjoy" on instrumentals.
fn netease_notice(t: &str) -> bool {
    t.contains("纯音乐，请欣赏") || split_label(t.trim()).is_some_and(|(label, _)| label.contains("版权"))
}

/// The writers on NetEase's credit lines, which come as JSON (`{"t":0,"c":[{"tx":"作词: "},{"tx":"米津玄師"}]}`)
/// ahead of the timed lines.
fn netease_songwriters(text: &str) -> Vec<String> {
    let credits = text.lines().filter_map(|l| serde_json::from_str::<Value>(l.trim()).ok()).map(|v| {
        v["c"].as_array().into_iter().flatten().filter_map(|c| c["tx"].as_str()).collect::<String>()
    });
    dedup(credits.flat_map(|c| writers_on(&c)).chain(lrc_songwriters(text)).collect())
}

/// A `yrc` time in ms, if a song could have it (up to a day).
fn yrc_ms(s: &str) -> Option<i32> {
    s.trim().parse().ok().filter(|ms| (0..=86_400_000).contains(ms))
}

/// `(start,dur,0)`: a `yrc` word's timing in ms, and what follows it.
fn yrc_stamp(s: &str) -> Option<(i32, i32, &str)> {
    let (inner, after) = s.strip_prefix('(')?.split_once(')')?;
    let mut n = inner.split(',');
    let (Some(start), Some(dur), Some(flag), None) = (n.next().and_then(yrc_ms), n.next().and_then(yrc_ms), n.next(), n.next()) else { return None };
    flag.trim().parse::<i32>().ok()?;
    Some((start, dur, after))
}

/// NetEase's word-timed `yrc`: `[start,dur](start,dur,0)word(start,dur,0)word…` a line, in ms.
fn parse_yrc(text: &str, song_ms: i32) -> Vec<Line> {
    let mut lines = Vec::new();
    for raw in text.lines() {
        let Some((head, mut rest)) = raw.trim().strip_prefix('[').and_then(|r| r.split_once(']')) else { continue };
        let Some((Some(start), Some(dur))) = head.split_once(',').map(|(s, d)| (yrc_ms(s), yrc_ms(d))) else { continue };
        let mut parts: Vec<Part> = Vec::new();
        while let Some(c) = rest.chars().next() {
            if let Some((start, dur, after)) = yrc_stamp(rest) {
                parts.push(Part { start, dur, text: String::new(), bg: false });
                rest = after;
            } else {
                if let Some(p) = parts.last_mut() {
                    p.text.push(c);
                }
                rest = &rest[c.len_utf8()..];
            }
        }
        let text = parts.iter().map(|p| p.text.as_str()).collect::<String>().trim().to_owned();
        if text.is_empty() || is_credit_line(&text) || netease_notice(&text) {
            continue;
        }
        lines.push(Line { start, dur, text, parts, ..Default::default() });
    }
    insert_instrumentals(lines, song_ms)
}

/// A line with words to sing.
fn sung(l: &Line) -> bool {
    !l.instrumental && !l.text.trim().is_empty()
}

/// Puts each line of a translation (or with `roman`, a romanization) on the sung line
/// starting nearest it, within 80 ms. A line takes one, and the nearest line gets it.
fn attach_extras(lines: &mut [Line], extras: &[Line], roman: bool) {
    for e in extras {
        let near = lines.iter().enumerate().filter(|(_, l)| sung(l) && l.start.abs_diff(e.start) <= 80).min_by_key(|(_, l)| l.start.abs_diff(e.start));
        let Some(i) = near.map(|(i, _)| i) else { continue };
        let line = &mut lines[i];
        if line.text == e.text {
            continue;
        }
        if roman {
            line.romanization.get_or_insert_with(|| e.text.clone());
        } else if line.translations.is_empty() {
            line.translations.push(("zh-Hans".to_owned(), e.text.clone()));
        }
    }
}

/// NetEase's lyrics in every timing it has: word-timed (`yrc`), by line (`lrc`), or as
/// plain text when its `lrc` has no times. Its translation (`tlyric`, into Chinese) and
/// romanization (`romalrc`) are LRC tracks of their own, stamped like `lrc`'s lines;
/// `ytlrc` and `yromalrc` are the same, stamped like `yrc`'s.
fn netease_lyrics(value: &Value, song_ms: i32) -> Vec<Lyrics> {
    let text = |k: &str| value[k]["lyric"].as_str().unwrap_or_default();
    // The credit lines are JSON; the rest is LRC.
    let lrc_only = |t: &str| t.lines().filter(|l| !l.trim_start().starts_with('{')).collect::<Vec<_>>().join("\n");
    let extra = |k: &str| parse_lrc(&lrc_only(text(k)), song_ms).into_iter().filter(|l| !l.text.trim().is_empty()).collect::<Vec<_>>();
    let writers = netease_songwriters(&format!("{}\n{}", text("lrc"), text("yrc")));
    let mut lines = parse_lrc(&lrc_only(text("lrc")), song_ms);
    lines.retain(|l| !netease_notice(&l.text));
    attach_extras(&mut lines, &extra("tlyric"), false);
    attach_extras(&mut lines, &extra("romalrc"), true);
    let mut out = Vec::new();
    let mut words = parse_yrc(text("yrc"), song_ms);
    attach_extras(&mut words, &extra("ytlrc"), false);
    attach_extras(&mut words, &extra("yromalrc"), true);
    // Without those, a `yrc` line takes the extras of `lrc`'s line with the same words: in
    // order when both have the same lines, else the nearest within a second, as `yrc` is
    // timed a little differently.
    let same = |a: &Line, b: &Line| netease_norm(&a.text) == netease_norm(&b.text);
    let by_line: Vec<&Line> = lines.iter().filter(|l| sung(l)).collect();
    let word_lines: Vec<&mut Line> = words.iter_mut().filter(|l| sung(l)).collect();
    let in_order = by_line.len() == word_lines.len() && by_line.iter().zip(&word_lines).all(|(a, b)| same(a, b));
    for (i, line) in word_lines.into_iter().enumerate() {
        let near = || by_line.iter().copied().filter(|l| same(l, line) && l.start.abs_diff(line.start) <= 1000).min_by_key(|l| l.start.abs_diff(line.start));
        let Some(from) = (if in_order { Some(by_line[i]) } else { near() }) else { continue };
        if line.translations.is_empty() {
            line.translations = from.translations.clone();
        }
        if line.romanization.is_none() {
            line.romanization = from.romanization.clone();
        }
    }
    out.extend(Lyrics::new(Provider::NeteaseWord, words, None, writers.clone()));
    // An untimed `lrc` comes as bare lines, or every line at one time.
    let starts: Vec<i32> = lines.iter().filter(|l| sung(l)).map(|l| l.start).collect();
    if starts.windows(2).any(|w| w[0] != w[1]) || (starts.len() == 1 && starts[0] > 0) {
        out.extend(Lyrics::new(Provider::NeteaseSynced, lines, None, writers));
    } else {
        let plain = if lines.is_empty() { parse_plain(&lrc_only(text("lrc"))) } else { lines.into_iter().map(|l| Line { text: l.text, ..Default::default() }).collect() };
        let meta = |t: &str| t.starts_with('[') && t.ends_with(']');
        let plain: Vec<Line> = plain.into_iter().filter(|l| !meta(l.text.trim()) && !netease_notice(&l.text) && !is_credit_line(&l.text)).collect();
        out.extend(Lyrics::new(Provider::NeteasePlain, plain, None, writers).filter(usable));
    }
    out
}

/// Convert Spotify `color-lyrics/v2/track/<id>` lines into finalized `Lyrics` entries.
pub fn from_spotify_lyrics(synced: bool, raw_lines: &[(i32, i32, String)], song_ms: i32) -> Vec<Lyrics> {
    let cleaned: Vec<(i32, i32, String)> = raw_lines
        .iter()
        .filter_map(|(s, e, t)| {
            let text = t.trim();
            if text.is_empty() || text == "♪" || text == "♫" {
                None
            } else {
                Some((*s, *e, text.to_owned()))
            }
        })
        .collect();
    if cleaned.is_empty() {
        return vec![];
    }
    if synced {
        let mut timed = Vec::with_capacity(cleaned.len() + 4);
        if let Some((first_start, _, _)) = cleaned.first()
            && *first_start >= 3000
        {
            timed.push(Line { start: 0, dur: *first_start, instrumental: true, ..Default::default() });
        }
        for i in 0..cleaned.len() {
            let (start, end, ref text) = cleaned[i];
            let next_start = cleaned.get(i + 1).map(|x| x.0);
            let effective_end = if end > start {
                end
            } else if let Some(ns) = next_start.filter(|ns| *ns > start) {
                ns
            } else if song_ms > start {
                song_ms.min(start + 5500)
            } else {
                start + 3600
            };
            timed.push(Line {
                start: start.max(0),
                dur: (effective_end - start.max(0)).max(0),
                text: text.clone(),
                ..Default::default()
            });
            if let Some(ns) = next_start
                && ns - effective_end >= 4000
            {
                timed.push(Line { start: effective_end, dur: ns - effective_end, instrumental: true, ..Default::default() });
            }
        }
        if let Some(last) = timed.last()
            && !last.instrumental
            && song_ms > 0
            && song_ms - (last.start + last.dur) >= 3500
        {
            let outro_start = last.start + last.dur;
            timed.push(Line { start: outro_start, dur: song_ms - outro_start, instrumental: true, ..Default::default() });
        }
        if let Some(l) = Lyrics::new(Provider::SpotifySynced, timed, None, vec![]) {
            return vec![l];
        }
    }
    let plain = cleaned.into_iter().map(|(_, _, text)| Line { text, ..Default::default() }).collect();
    Lyrics::new(Provider::SpotifyPlain, plain, None, vec![]).into_iter().collect()
}

pub const SPOTUBE_LYRICS_WORKER: &str = "https://spotube-lyrics-worker.hoangphongbq123.workers.dev";

/// Decodes plain LRC or NCT's hex-encoded RC4-encrypted LRC (`"Lyr1cjust4nct"`).
pub fn decode_nct_lrc(bytes: &[u8]) -> Option<String> {
    if bytes.is_empty() {
        return None;
    }
    let raw = std::str::from_utf8(bytes).ok()?.trim();
    if raw.contains('[') && raw.contains(']') {
        return Some(raw.to_owned());
    }
    let hex: String = raw.chars().filter(|c| !c.is_whitespace()).collect();
    if hex.len() < 8 || hex.len() % 2 != 0 {
        return None;
    }
    let mut data = Vec::with_capacity(hex.len() / 2);
    let hb = hex.as_bytes();
    for pair in hb.chunks_exact(2) {
        let s = std::str::from_utf8(pair).ok()?;
        data.push(u8::from_str_radix(s, 16).ok()?);
    }
    let key = b"Lyr1cjust4nct";
    let mut s = [0u8; 256];
    for (i, slot) in s.iter_mut().enumerate() {
        *slot = i as u8;
    }
    let mut j = 0usize;
    for i in 0..256 {
        j = (j + s[i] as usize + key[i % key.len()] as usize) & 0xFF;
        s.swap(i, j);
    }
    let mut out = vec![0u8; data.len()];
    let (mut i, mut j) = (0usize, 0usize);
    for (k, &b) in data.iter().enumerate() {
        i = (i + 1) & 0xFF;
        j = (j + s[i] as usize) & 0xFF;
        s.swap(i, j);
        let t = (s[i] as usize + s[j] as usize) & 0xFF;
        out[k] = b ^ s[t];
    }
    String::from_utf8(out).ok()
}

fn norm_simple(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { ' ' })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn extract_nct_lrc_url(html: &str) -> Option<String> {
    let normalized = html.replace("\\/", "/");
    let needle = "https://lyric.nct.vn/";
    let mut offset = 0;
    while let Some(pos) = normalized[offset..].find(needle) {
        let start = offset + pos;
        let rest = &normalized[start..];
        let end = rest
            .find(|c: char| matches!(c, '"' | '\'' | '<' | '>' | ' ' | '\n' | '\r' | '\t'))
            .unwrap_or(rest.len());
        let candidate = &rest[..end];
        if candidate.to_ascii_lowercase().ends_with(".lrc") {
            return Some(candidate.to_owned());
        }
        offset = start + needle.len();
    }
    None
}

async fn fetch_nct_synced(http: &reqwest::Client, clean_title: &str, clean_artist: &str, duration_secs: Option<u32>) -> Vec<Lyrics> {
    let want_title = norm_simple(clean_title);
    let want_artist = norm_simple(clean_artist);
    if want_title.is_empty() {
        return vec![];
    }
    let dur_ms = duration_secs.unwrap_or(0) as i32 * 1000;
    let queries: Vec<String> = {
        let mut q = vec![format!("{clean_title} {clean_artist}").trim().to_owned()];
        if !clean_artist.is_empty() {
            q.push(clean_title.trim().to_owned());
        }
        q.into_iter().filter(|s| !s.is_empty()).collect()
    };
    let mut tried = std::collections::HashSet::new();
    for (q_idx, q) in queries.iter().enumerate() {
        let Ok(resp) = http
            .get("https://www.nhaccuatui.com/ajax/search")
            .query(&[("q", q.as_str())])
            .header("User-Agent", "Mozilla/5.0")
            .header("Referer", "https://www.nhaccuatui.com/")
            .timeout(Duration::from_secs(6))
            .send()
            .await
        else {
            continue;
        };
        if !resp.status().is_success() {
            continue;
        }
        let Ok(root) = resp.json::<Value>().await else { continue };
        let Some(songs) = root["data"]["song"].as_array() else { continue };
        let mut ranked: Vec<(String, i32)> = songs
            .iter()
            .filter_map(|item| {
                let url = item["url"].as_str()?;
                if !url.starts_with("https://www.nhaccuatui.com/bai-hat/") || tried.contains(url) {
                    return None;
                }
                let raw_name = item["name"].as_str().unwrap_or_default();
                let t = norm_simple(raw_name);
                let title_ok = t == want_title || (q_idx == 0 && (t.contains(&want_title) || want_title.contains(&t)));
                if !title_ok {
                    return None;
                }
                let singer = norm_simple(item["singer"].as_str().unwrap_or_default());
                let slug = norm_simple(url);
                let artist_hit = want_artist.is_empty() || singer.contains(&want_artist) || slug.contains(&want_artist);
                let distinctive = clean_title.split_whitespace().count() >= 4;
                if !artist_hit && !(t == want_title && distinctive) {
                    return None;
                }
                let score = if t == want_title { 100 } else { 50 } + if artist_hit { 60 } else { 0 };
                Some((url.to_owned(), score))
            })
            .collect();
        ranked.sort_by(|a, b| b.1.cmp(&a.1));
        for (song_url, _) in ranked.into_iter().take(2) {
            tried.insert(song_url.clone());
            let Ok(page_resp) = http
                .get(&song_url)
                .header("User-Agent", "Mozilla/5.0")
                .timeout(Duration::from_secs(6))
                .send()
                .await
            else {
                continue;
            };
            if !page_resp.status().is_success() {
                continue;
            }
            let Ok(html) = page_resp.text().await else { continue };
            let Some(lrc_url) = extract_nct_lrc_url(&html) else { continue };
            let Ok(lrc_resp) = http
                .get(&lrc_url)
                .header("User-Agent", "Mozilla/5.0")
                .timeout(Duration::from_secs(6))
                .send()
                .await
            else {
                continue;
            };
            if !lrc_resp.status().is_success() {
                continue;
            }
            let Ok(bytes) = lrc_resp.bytes().await else { continue };
            let Some(decoded) = decode_nct_lrc(&bytes) else { continue };
            let parsed = parse_lrc(&decoded, dur_ms);
            let vocal_count = parsed.iter().filter(|l| !l.instrumental).count();
            if vocal_count < 4 {
                continue;
            }
            if dur_ms > 0
                && let Some(last) = parsed.iter().rev().find(|l| !l.instrumental)
                && last.start > dur_ms + 10_000
            {
                continue;
            }
            let paced = apply_vocal_pacing(parsed, dur_ms);
            if let Some(l) = Lyrics::new(Provider::NctSynced, paced, None, vec![]) {
                return vec![l];
            }
        }
    }
    vec![]
}

/// Applies iOS-parity vocal-pacing end-time capping so long instrumental gaps show dots cleanly.
pub fn apply_vocal_pacing(mut lines: Vec<Line>, song_dur_ms: i32) -> Vec<Line> {
    let mut vocal: Vec<Line> = lines.drain(..).filter(|l| !l.instrumental && !l.text.trim().is_empty()).collect();
    if vocal.is_empty() {
        return vec![];
    }
    vocal.sort_by_key(|l| l.start);
    let len = vocal.len();
    for i in 0..len {
        let word_count = vocal[i].text.split_whitespace().count() as i32;
        let char_count = vocal[i].text.chars().count() as i32;
        let est_ms = (word_count * 380 + char_count * 45).clamp(1400, 6200);
        let start = vocal[i].start;
        let end = if i + 1 < len {
            let ns = vocal[i + 1].start;
            let gap = (ns - start).max(0);
            if gap > est_ms + 5000 {
                start + est_ms
            } else {
                ns
            }
        } else if song_dur_ms > start {
            (start + est_ms).min(song_dur_ms)
        } else {
            start + est_ms
        };
        vocal[i].dur = (end - start).max(0);
    }
    let mut out = Vec::with_capacity(vocal.len() + 3);
    if let Some(first) = vocal.first()
        && first.start >= 3000
    {
        out.push(Line { start: 0, dur: first.start, instrumental: true, ..Default::default() });
    }
    for i in 0..vocal.len() {
        let cur_end = vocal[i].start + vocal[i].dur;
        out.push(vocal[i].clone());
        if let Some(next) = vocal.get(i + 1)
            && next.start - cur_end >= 4000
        {
            out.push(Line { start: cur_end, dur: next.start - cur_end, instrumental: true, ..Default::default() });
        }
    }
    if let Some(last) = vocal.last()
        && !last.instrumental
        && song_dur_ms > 0
        && song_dur_ms - (last.start + last.dur) >= 3500
    {
        let outro_start = last.start + last.dur;
        out.push(Line { start: outro_start, dur: song_dur_ms - outro_start, instrumental: true, ..Default::default() });
    }
    out
}

/// Synthesizes estimated line timings for plain-text lyrics (matching iOS `synthesizePlainLines`).
pub fn synthesize_plain_lines(plain: &str, song_dur_ms: i32) -> Vec<Line> {
    let mut entries: Vec<(String, f64, f64)> = Vec::new();
    let mut pending_gap = 0.0f64;
    for raw in plain.lines() {
        let t = raw.trim();
        if t.is_empty() {
            if !entries.is_empty() {
                pending_gap = (pending_gap + 18.0).min(36.0);
            }
            continue;
        }
        let lower = t.to_lowercase();
        if lower.starts_with("nguồn:") || lower.starts_with("source:") {
            continue;
        }
        let weight = 12.0 + t.chars().count().min(50) as f64;
        entries.push((t.to_owned(), weight, pending_gap));
        pending_gap = 0.0;
    }
    if entries.is_empty() {
        return vec![];
    }
    let effective_dur = if song_dur_ms > 10_000 {
        song_dur_ms
    } else {
        120_000.max(entries.len() as i32 * 3500)
    };
    let intro_ms = if effective_dur > 25_000 { (effective_dur / 18).min(8_000) } else { 0 };
    let outro_ms = if effective_dur > 25_000 { effective_dur - (effective_dur / 24).min(6_000) } else { effective_dur };
    let span_ms = (outro_ms - intro_ms).max(entries.len() as i32 * 1000);
    let total_weight = entries.iter().map(|(_, w, g)| w + g).sum::<f64>().max(1.0);
    let mut cursor = 0.0f64;
    let mut built = Vec::with_capacity(entries.len());
    for (text, weight, gap) in entries {
        cursor += gap;
        let start = intro_ms + (span_ms as f64 * (cursor / total_weight)).round() as i32;
        cursor += weight;
        let end = (intro_ms + (span_ms as f64 * (cursor / total_weight)).round() as i32).max(start + 600).min(effective_dur);
        built.push(Line { start, dur: (end - start).max(0), text, ..Default::default() });
    }
    apply_vocal_pacing(built, effective_dur)
}

fn parse_worker_lines(root: &Value, song_dur_ms: i32) -> Option<Vec<Line>> {
    let arr = root["lines"].as_array()?;
    let mut raw = Vec::with_capacity(arr.len());
    for item in arr {
        let text = item["text"].as_str().unwrap_or_default().trim();
        if text.is_empty() {
            continue;
        }
        let start = item["startMs"].as_i64().unwrap_or(0).max(0) as i32;
        let end = item["endMs"].as_i64().unwrap_or((start + 1000) as i64).max((start + 300) as i64) as i32;
        let mut parts: Vec<Part> = item["words"]
            .as_array()
            .map(|ws| {
                ws.iter()
                    .filter_map(|w| {
                        let wt = w["text"].as_str().unwrap_or_default().trim();
                        if wt.is_empty() {
                            return None;
                        }
                        let ws_ms = w["startMs"].as_i64().unwrap_or(start as i64).max(0) as i32;
                        let wd_ms = w["durMs"].as_i64().unwrap_or(120).max(1) as i32;
                        Some(Part { start: ws_ms, dur: wd_ms, text: wt.to_owned(), bg: false })
                    })
                    .collect()
            })
            .unwrap_or_default();
        let n_parts = parts.len();
        for (i, p) in parts.iter_mut().enumerate() {
            if i + 1 < n_parts && !p.text.ends_with(' ') {
                p.text.push(' ');
            }
        }
        raw.push(Line { start, dur: (end - start).max(0), text: text.to_owned(), parts, ..Default::default() });
    }
    if raw.is_empty() {
        return None;
    }
    Some(apply_vocal_pacing(raw, song_dur_ms))
}

async fn cloud_fetch_cached_lyrics(http: &reqwest::Client, key: &str, song_dur_ms: i32) -> Option<Vec<Line>> {
    if key.is_empty() {
        return None;
    }
    let encoded: String = key
        .bytes()
        .flat_map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b':' => vec![b as char],
            _ => format!("%{b:02X}").chars().collect(),
        })
        .collect();
    let url = format!("{SPOTUBE_LYRICS_WORKER}/lyrics/{encoded}");
    let resp = http
        .get(&url)
        .header("User-Agent", "Spotube/Windows")
        .timeout(Duration::from_secs(4))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let root = resp.json::<Value>().await.ok()?;
    parse_worker_lines(&root, song_dur_ms)
}

async fn cloud_polish_asr_lyrics(
    http: &reqwest::Client,
    key: &str,
    title: &str,
    artist: &str,
    lines: &[Line],
    song_dur_ms: i32,
) -> Option<Vec<Line>> {
    let vocal: Vec<&Line> = lines.iter().filter(|l| !l.instrumental && !l.text.trim().is_empty()).collect();
    if key.is_empty() || vocal.is_empty() || vocal.len() > 300 {
        return None;
    }
    let body = serde_json::json!({
        "key": key,
        "title": title,
        "artist": artist,
        "lines": vocal.iter().map(|l| serde_json::json!({
            "startMs": l.start,
            "endMs": l.start + l.dur,
            "text": l.text,
            "words": l.parts.iter().map(|w| serde_json::json!({
                "startMs": w.start,
                "durMs": w.dur,
                "text": w.text,
            })).collect::<Vec<_>>(),
        })).collect::<Vec<_>>(),
    });
    let url = format!("{SPOTUBE_LYRICS_WORKER}/lyrics/polish");
    let resp = http
        .post(&url)
        .header("User-Agent", "Spotube/Windows")
        .json(&body)
        .timeout(Duration::from_secs(12))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let root = resp.json::<Value>().await.ok()?;
    parse_worker_lines(&root, song_dur_ms)
}

fn is_severely_truncated_synced(lines: &[Line], dur_ms: i32) -> bool {
    if dur_ms < 75_000 {
        return false;
    }
    let vocals: Vec<&Line> = lines.iter().filter(|l| !l.instrumental).collect();
    if vocals.len() < 3 {
        return false;
    }
    let Some(last) = vocals.last() else {
        return false;
    };
    let coverage = f64::from(last.start) / f64::from(dur_ms);
    (vocals.len() < 16 && coverage < 0.55) || coverage < 0.48
}

/// The best of LRCLib's search hits for a song `dur_ms` long.
/// Prefers hits within 3 s; if none exist, accepts the closest match within 12 s.
fn from_lrclib(hits: &[Value], dur_ms: i32) -> Vec<Lyrics> {
    let off = |h: &Value| h["duration"].as_f64().map_or(i32::MAX, |d| ((d * 1000.0) as i32 - dur_ms).abs());
    let text = |h: &Value, k: &str| h[k].as_str().filter(|t| !t.trim().is_empty()).map(str::to_owned);
    let pick = |limit: i32| {
        hits.iter()
            .filter(|h| h["instrumental"] != true && off(h) <= limit)
            .min_by_key(|h| (text(h, "syncedLyrics").is_none(), off(h)))
    };
    let Some(best) = pick(3000).or_else(|| pick(12_000)) else {
        return vec![];
    };
    let eff_dur = if dur_ms > 0 {
        dur_ms
    } else {
        best["duration"].as_f64().map_or(0, |d| (d * 1000.0).round() as i32)
    };
    let mut out = Vec::new();
    let mut truncated = false;
    if let Some(t) = text(best, "syncedLyrics") {
        let parsed = parse_lrc(&t, eff_dur);
        if is_severely_truncated_synced(&parsed, eff_dur) {
            truncated = true;
        } else {
            out.extend(Lyrics::new(Provider::LrclibSynced, parsed, None, lrc_songwriters(&t)));
        }
    }
    if !truncated && let Some(t) = text(best, "plainLyrics") {
        out.extend(Lyrics::new(Provider::LrclibPlain, parse_plain(&t), None, vec![]));
    }
    out
}

/// Title-only LRCLib fallback: requires exact normalized title match and duration within 12 s.
#[cfg_attr(not(test), allow(dead_code))]
fn from_lrclib_relaxed(hits: &[Value], bare_title: &str, dur_ms: i32) -> Vec<Lyrics> {
    from_lrclib_relaxed_for_artist(hits, bare_title, "", dur_ms)
}

/// Title-only LRCLib fallback with artist guard: for short/common titles (< 4 words, like "Last Night"),
/// require the hit's artistName to match `main_artist` so we never grab another artist's song.
fn from_lrclib_relaxed_for_artist(hits: &[Value], bare_title: &str, main_artist: &str, dur_ms: i32) -> Vec<Lyrics> {
    let want = lrclib_name(bare_title);
    if want.is_empty() {
        return vec![];
    }
    let want_artist = lrclib_name(main_artist);
    let distinctive = want.split_whitespace().count() >= 4;
    let filtered: Vec<Value> = hits
        .iter()
        .filter(|h| {
            let title_ok = h["trackName"].as_str().is_some_and(|t| lrclib_name(t) == want);
            if !title_ok {
                return false;
            }
            if want_artist.is_empty() || distinctive {
                return true;
            }
            h["artistName"].as_str().is_some_and(|a| {
                let na = lrclib_name(a);
                !na.is_empty() && (na.contains(&want_artist) || want_artist.contains(&na))
            })
        })
        .cloned()
        .collect();
    from_lrclib(&filtered, dur_ms)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SpeedEdit {
    Slowed,
    SpedUp,
}

impl SpeedEdit {
    fn from_marker(marker: &str) -> Option<Self> {
        let marker = lrclib_name(&marker.replace('-', " "));
        let marker = marker.split_once('+').filter(|(_, rest)| rest.trim() == "reverb").map_or(marker.as_str(), |(speed, _)| speed);
        match marker.trim() {
            "slowed down" | "slowed" | "super slowed" | "daycore" => Some(Self::Slowed),
            "sped up" | "speed up" | "nightcore" => Some(Self::SpedUp),
            _ => None,
        }
    }

    fn ratio(self, duration: f64, original: f64) -> Option<f64> {
        let ratio = duration / original;
        let range = match self {
            Self::Slowed => 1.02..=2.0,
            Self::SpedUp => 0.5..=0.98,
        };
        range.contains(&ratio).then_some(ratio)
    }
}

/// A speed marker has its own brackets or is set off at one end of the title.
fn original_title(title: &str) -> Option<(String, SpeedEdit)> {
    const BRACKETS: &[(char, char)] = &[
        ('(', ')'), ('[', ']'), ('{', '}'), ('<', '>'),
        ('（', '）'), ('［', '］'), ('｛', '｝'), ('＜', '＞'),
        ('【', '】'), ('「', '」'), ('『', '』'), ('〈', '〉'), ('《', '》'), ('〔', '〕'), ('⟨', '⟩'),
    ];
    for (i, c) in title.char_indices() {
        if let Some((_, close)) = BRACKETS.iter().find(|(open, _)| *open == c)
            && let Some((marker, after)) = title[i + c.len_utf8()..].split_once(*close)
            && let Some(edit) = SpeedEdit::from_marker(marker)
        {
            let original = [title[..i].trim(), after.trim()].into_iter().filter(|t| !t.is_empty()).collect::<Vec<_>>().join(" ");
            return (!original.is_empty()).then_some((original, edit));
        }
    }
    for (i, dash) in title.match_indices(['-', '–', '—']) {
        let (lead, tail) = (title[..i].trim(), title[i + dash.len()..].trim());
        if lead.is_empty() || tail.is_empty() {
            continue;
        }
        if let Some(edit) = SpeedEdit::from_marker(lead) {
            return Some((tail.to_owned(), edit));
        }
        if let Some(edit) = SpeedEdit::from_marker(tail) {
            return Some((lead.to_owned(), edit));
        }
    }
    None
}

fn original_lookup(q: &Query<'_>, sources: &[Lyrics]) -> Option<(String, SpeedEdit, f64)> {
    let duration = q.duration.filter(|d| *d > 0)?;
    if q.main_artist.trim().is_empty() || sources.iter().any(|l| l.sync != Sync::None && usable(l)) {
        return None;
    }
    let (title, edit) = original_title(q.bare_song)?;
    Some((title, edit, f64::from(duration)))
}

fn lrclib_name(name: &str) -> String {
    let lower: String = name.nfkc().flat_map(char::to_lowercase).collect();
    lower.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn from_lrclib_original(hits: &[Value], title: &str, artist: &str, edit: SpeedEdit, duration: f64) -> Option<Lyrics> {
    let (title, artist) = (lrclib_name(title), lrclib_name(artist));
    let candidates: Vec<_> = hits.iter().filter_map(|h| {
        if h["instrumental"] == true || lrclib_name(h["trackName"].as_str()?) != title || lrclib_name(h["artistName"].as_str()?) != artist {
            return None;
        }
        let length = h["duration"].as_f64().filter(|d| *d > 0.0)?;
        let text = h["syncedLyrics"].as_str()?;
        let lines = parse_lrc(text, (length * 1000.0).round() as i32);
        let lyrics = Lyrics::new(Provider::OriginalRetimed, lines, None, lrc_songwriters(text))?;
        (lyrics.sync != Sync::None && usable(&lyrics)).then_some((length, lyrics))
    }).collect();

    // The most uploads within a second of the same length, then the first sheet in that
    // group. Search order breaks a tie between groups.
    let near = |a: f64, b: f64| (a - b).abs() <= 1.0;
    let (centre, _) = candidates.iter().rev().max_by_key(|(length, _)| candidates.iter().filter(|(d, _)| near(*length, *d)).count())?;
    let centre = *centre;
    let (length, mut lyrics) = candidates.into_iter().find(|(length, _)| near(centre, *length))?;
    scale_timestamps(&mut lyrics.lines, edit.ratio(duration, length)?);
    Some(lyrics)
}

fn scale_timestamps(lines: &mut [Line], ratio: f64) {
    let scale = |ms: i32| (f64::from(ms) * ratio).round() as i32;
    for line in lines {
        line.start = scale(line.start);
        line.dur = scale(line.dur);
        for part in line.parts.iter_mut().chain(&mut line.timed_roman) {
            part.start = scale(part.start);
            part.dur = scale(part.dur);
        }
    }
}

/// A Unison answer (`unison.ts`): TTML, LRC or plain text.
fn from_unison(data: &Value, video_id: &str, dur_ms: i32) -> Vec<Lyrics> {
    let (Some(format), Some(text)) = (data["format"].as_str(), data["lyrics"].as_str()) else { return vec![] };
    let lyrics = match format {
        "ttml" => {
            let t = parse_ttml(text, dur_ms);
            let p = if t.word_synced { Provider::UnisonRich } else { Provider::UnisonSynced };
            Lyrics::new(p, t.lines, t.language, t.songwriters)
        }
        "lrc" => {
            let p = if data["syncType"] == "richsync" { Provider::UnisonWord } else { Provider::UnisonSynced };
            Lyrics::new(p, parse_lrc(text, dur_ms), data["language"].as_str().map(str::to_owned), lrc_songwriters(text))
        }
        "plain" => Lyrics::new(Provider::UnisonPlain, parse_plain(text), None, vec![]),
        _ => None,
    };
    let s = |v: &Value| v.as_str().filter(|t| !t.trim().is_empty()).map(str::to_owned);
    let sub = &data["submitter"];
    let credit = UnisonCredit {
        video_id: s(&data["videoId"]).unwrap_or_else(|| video_id.to_owned()),
        submitter: s(&sub["displayName"]).zip(s(&sub["keyId"])),
    };
    lyrics.into_iter().map(|l| Lyrics { unison: Some(credit.clone()), ..l }).collect()
}

// ------------------------------------------------------------------- shared helpers

/// Gaps over this long between sung lines become instrumental lines.
const INSTRUMENTAL_GAP_MS: i32 = 5000;

/// `et`: instrumental lines for long gaps before, between and after the sung lines.
fn insert_instrumentals(mut lines: Vec<Line>, song_ms: i32) -> Vec<Line> {
    if lines.is_empty() {
        return lines;
    }
    // A line that ends before it starts (a TTML line with no `end`, or `end="00:00:00.000"`
    // as on Unison's "Cinderella", #254) runs to the next line, the last to the song's end.
    for i in 0..lines.len() {
        if lines[i].dur < 0 {
            let until = lines.get(i + 1).map_or(song_ms, |n| n.start);
            lines[i].dur = (until - lines[i].start).max(0);
        }
    }
    let gap = |start: i32, dur: i32| Line { start, dur, instrumental: true, ..Default::default() };
    let mut out = Vec::with_capacity(lines.len() + 4);
    if lines[0].start > INSTRUMENTAL_GAP_MS {
        out.push(gap(0, lines[0].start));
    }
    let n = lines.len();
    // The latest end, not the last line's: one with a bad end would otherwise put a
    // break spanning the whole song at the bottom, which the view follows all along.
    let last_end = lines.iter().map(Line::end).max().unwrap_or(0);
    for (i, l) in lines.iter().enumerate() {
        out.push(l.clone());
        if i + 1 < n {
            let end = l.end();
            let f = lines[i + 1].start - end;
            if f > INSTRUMENTAL_GAP_MS {
                out.push(gap(end, f));
            }
        }
    }
    if song_ms - last_end > INSTRUMENTAL_GAP_MS {
        out.push(gap(last_end, song_ms - last_end));
    }
    out
}

// Credit lines ("作词 : …", "Written by: …", "Written by …", "Sáng tác: …") that some providers put in the lyrics.
const WRITER_TAGS: &[&str] = &[
    "词", "詞", "作词", "作詞", "曲", "作曲", "词曲", "詞曲", "作词作曲", "作詞作曲",
    "작사", "작곡", "편곡",
    "writtenby", "lyricsby", "composedby", "wordsby", "musicby", "lyricist", "composer",
    "songwriter", "songwriters", "writer", "writers", "author",
    "sángtác", "sangtac", "tácgiả", "tacgia", "lời", "loi", "lờibàihát", "loibaihat",
    "lờiviệt", "loiviet", "nhạc", "nhac", "nhạcsĩ", "nhacsi", "nhạcvàlời", "nhacvaloi", "nhạc&lời", "nhac&loi",
];
const CREDIT_TAGS: &[&str] = &[
    "编曲", "編曲", "和声", "和聲", "混音", "吉他", "制作人", "製作人", "演唱", "原唱", "翻唱", "后期", "後期", "和音", "录音", "錄音", "策划", "策劃", "伴奏", "美工", "海报", "海報", "旁白", "producedby",
    "arrangedby", "performedby", "mixing", "mastering", "vocal", "vocals", "guitar", "bass", "drums", "producer", "arranger", "singer", "artist",
    "casĩ", "casi", "trìnhbày", "trinhbay", "thểhiện", "thehien", "biểudiễn", "bieudien",
    "hòaâm", "hoàâm", "hoaam", "phốikhí", "phoikhi", "hòaâmphốikhí", "hoaamphoikhi", "thuâm", "thuam", "sảnxuất", "sanxuat",
];
const CREDIT_PREFIXES_NO_COLON: &[&str] = &[
    "written by ", "lyrics by ", "composed by ", "produced by ", "arranged by ",
    "music by ", "words by ", "performed by ", "music & lyrics by ", "music and lyrics by ",
    "words & music by ", "words and music by ", "songwriter ", "songwriters ",
    "sáng tác bởi ", "sáng tác ", "tác giả ", "nhạc và lời ", "nhạc & lời ",
    "trình bày bởi ", "trình bày ", "thể hiện ", "hòa âm phối khí ", "hoà âm phối khí ",
];
const CREDIT_SUFFIXES: &[char] = &['词', '詞', '曲', '声', '聲', '音'];

fn norm_tag(t: &str) -> String {
    t.to_lowercase().split_whitespace().collect()
}

fn is_credit_tag(t: &str) -> bool {
    WRITER_TAGS.contains(&t) || CREDIT_TAGS.contains(&t) || (t.chars().count() <= 4 && t.ends_with(CREDIT_SUFFIXES))
}

fn tag_pieces(n: &str) -> Vec<String> {
    let no_latin: String = n.chars().filter(|c| !c.is_ascii_lowercase()).collect();
    no_latin.split(['/', '&', '、', ',', '，', '・', '·']).filter(|s| !s.is_empty()).map(str::to_owned).collect()
}

/// `X`: a label that only names credits.
fn is_credit_label(t: &str) -> bool {
    let n = norm_tag(t);
    if WRITER_TAGS.contains(&n.as_str()) || CREDIT_TAGS.contains(&n.as_str()) {
        return true;
    }
    let pieces = tag_pieces(&n);
    !pieces.is_empty() && pieces.iter().all(|p| is_credit_tag(p))
}

fn is_writer_label(t: &str) -> bool {
    let n = norm_tag(t);
    WRITER_TAGS.contains(&n.as_str()) || (is_credit_label(t) && tag_pieces(&n).iter().any(|p| WRITER_TAGS.contains(&p.as_str())))
}

fn split_label(t: &str) -> Option<(&str, &str)> {
    let i = t.find([':', '：'])?;
    let sep = t[i..].chars().next()?.len_utf8();
    let (name, rest) = (&t[..i], t[i + sep..].trim_start());
    (!name.is_empty() && !rest.is_empty()).then_some((name, rest))
}

/// `yt`: a "Label: names" or "Written by ..." credit line rather than a lyric.
fn is_credit_line(t: &str) -> bool {
    let trimmed = t.trim();
    if trimmed.is_empty() {
        return false;
    }
    if split_label(trimmed).is_some_and(|(name, _)| is_credit_label(name)) {
        return true;
    }
    let lower = trimmed.to_lowercase();
    CREDIT_PREFIXES_NO_COLON.iter().any(|p| lower.starts_with(p) && lower.len() > p.len())
}

fn split_names(t: &str) -> Vec<String> {
    t.split(['/', '、', '，', ',']).map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned).collect()
}

/// `tt`: the writers named on a credit line.
fn writers_on(t: &str) -> Vec<String> {
    match split_label(t.trim()) {
        Some((name, rest)) if is_writer_label(name) => split_names(rest),
        _ => vec![],
    }
}

fn dedup(names: Vec<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for n in names {
        let n = n.trim().to_owned();
        if !n.is_empty() && !out.contains(&n) {
            out.push(n);
        }
    }
    out
}

// ------------------------------------------------------------------- LRC

/// `V`: an LRC timestamp (`mm:ss.xx`, `h:mm:ss.xx` or seconds) in ms.
fn lrc_time(t: &str) -> i32 {
    let p: Vec<&str> = t.split(':').collect();
    let s = match p.len() {
        1 => p[0].parse::<f64>().unwrap_or(0.0) * 1000.0,
        2 => p[0].parse::<f64>().unwrap_or(0.0).trunc() * 60_000.0 + p[1].parse::<f64>().unwrap_or(0.0) * 1000.0,
        3 => p[0].parse::<f64>().unwrap_or(0.0).trunc() * 3_600_000.0 + p[1].parse::<f64>().unwrap_or(0.0).trunc() * 60_000.0 + p[2].parse::<f64>().unwrap_or(0.0) * 1000.0,
        _ => 0.0,
    };
    s.round() as i32
}

const LRC_META_TAGS: &[&str] = &["ti", "ar", "al", "au", "lr", "length", "by", "offset", "re", "tool", "ve", "#"];

/// `[mm:ss.xx]` tags: (byte range, time text).
fn line_stamps(s: &str) -> Vec<(std::ops::Range<usize>, &str)> {
    stamps(s, '[', ']')
}

/// `<mm:ss.xx>` word stamps.
fn word_stamps(s: &str) -> Vec<(std::ops::Range<usize>, &str)> {
    stamps(s, '<', '>')
}

fn stamps(s: &str, open: char, close: char) -> Vec<(std::ops::Range<usize>, &str)> {
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(o) = s[i..].find(open) {
        let o = i + o;
        let Some(c) = s[o + 1..].find(close) else { break };
        let inner = &s[o + 1..o + 1 + c];
        let is_time = inner.split_once(':').is_some_and(|(m, sec)| {
            !m.is_empty() && m.bytes().all(|b| b.is_ascii_digit()) && sec.split_once('.').is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && a.bytes().chain(b.bytes()).all(|b| b.is_ascii_digit()))
        });
        if is_time {
            out.push((o..o + c + 2, inner));
            i = o + c + 2;
        } else {
            i = o + open.len_utf8();
        }
    }
    out
}

/// Text and stamps alternating, the way JS `split` with a capture group returns them.
fn split_stamps(s: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut at = 0;
    for (r, t) in word_stamps(s) {
        out.push(&s[at..r.start]);
        out.push(t);
        at = r.end;
    }
    out.push(&s[at..]);
    out
}

fn remove_ranges(s: &str, ranges: &[(std::ops::Range<usize>, &str)]) -> String {
    let mut out = String::with_capacity(s.len());
    let mut at = 0;
    for (r, _) in ranges {
        out.push_str(&s[at..r.start]);
        at = r.end;
    }
    out.push_str(&s[at..]);
    out
}

/// `parseLRC`: line LRC, enhanced (word-by-word) LRC and `[bg: …]` background vocals.
pub fn parse_lrc(text: &str, song_ms: i32) -> Vec<Line> {
    let mut lines: Vec<Line> = Vec::new();
    let mut meta: HashMap<String, String> = HashMap::new();
    for raw in text.split('\n') {
        let a = raw.trim();
        if let Some(inner) = a.strip_prefix('[').and_then(|r| r.strip_suffix(']'))
            && let Some((tag, val)) = inner.split_once(':')
            && !tag.is_empty()
            && tag.chars().all(|c| c.is_alphanumeric() || c == '_')
            && LRC_META_TAGS.contains(&tag)
        {
            meta.insert(tag.to_owned(), val.to_owned());
            continue;
        }
        let ls = line_stamps(a);
        if ls.is_empty() {
            continue;
        }
        let times: Vec<i32> = ls.iter().map(|(_, t)| lrc_time(t)).collect();
        let (c, u) = (*times.iter().min().unwrap(), *times.iter().max().unwrap());
        let g = remove_ranges(a, &ls).trim().to_owned();
        // `[bg: …]` at the end of the line.
        let (main, bg) = match g.rfind("[bg:") {
            Some(i) if g[i..].trim_end().ends_with(']') => {
                let inner = g[i + 4..].trim_end();
                (g[..i].to_owned(), Some(inner[..inner.len() - 1].to_owned()))
            }
            _ => (g.clone(), None),
        };
        let o = split_stamps(&main);
        // Whitespace-only text between two stamps: the words are spaced by their own segments.
        let spaced = o.iter().enumerate().any(|(e, w)| e % 2 == 0 && e > 0 && e < o.len() - 1 && !w.is_empty() && w.trim().is_empty());
        let mut parts: Vec<Part> = Vec::new();
        let mut prev: Option<i32> = None;
        let mut b = String::new();
        let mut walk = |w: &str, is_bg: bool, parts: &mut Vec<Part>, b: &mut String| {
            for (m, seg) in split_stamps(w).into_iter().enumerate() {
                if m % 2 == 0 {
                    let mut d = seg.to_owned();
                    if spaced {
                        let t = d.trim();
                        d = if t.is_empty() && !d.is_empty() { " ".to_owned() } else { t.to_owned() };
                    }
                    b.push_str(&d);
                    if let Some(last) = parts.last_mut() {
                        last.text.push_str(&d);
                    }
                } else {
                    let d = lrc_time(seg);
                    if let (Some(p), Some(last)) = (prev, parts.last_mut()) {
                        last.dur = d - p;
                    }
                    parts.push(Part { start: d, dur: 0, text: String::new(), bg: is_bg });
                    prev = Some(d);
                }
            }
        };
        walk(&main, false, &mut parts, &mut b);
        if let Some(bg) = &bg {
            walk(bg, true, &mut parts, &mut b);
        }
        let plain: String = remove_ranges(&main, &word_stamps(&main));
        if is_credit_line(&plain) {
            continue;
        }
        lines.push(Line { start: c, dur: u - c, text: b.trim().to_owned(), parts, ..Default::default() });
    }
    let n = lines.len();
    for l in 0..n {
        if l + 1 < n {
            let next_start = lines[l + 1].start;
            let a = &mut lines[l];
            if a.dur == 0 {
                a.dur = (next_start - a.start).max(0);
            }
            if !a.parts.is_empty() {
                let mut c = next_start;
                for f in &a.parts {
                    c = c.max(f.start);
                }
                let last = a.parts.last_mut().unwrap();
                last.dur = (next_start - last.start).max(0);
                a.dur = (c - a.start).max(0);
            }
        } else {
            let a = &mut lines[l];
            let i = song_ms - a.start;
            if a.dur == 0 && i > 0 {
                a.dur = i;
            }
            if let Some(last) = a.parts.last_mut() {
                let u = song_ms - last.start;
                if u > 0 {
                    last.dur = u;
                }
            }
        }
    }
    if let Some(off) = meta.get("offset") {
        let off = (off.trim().parse::<f64>().unwrap_or(0.0) * 1000.0) as i32;
        for a in &mut lines {
            a.start -= off;
            for p in &mut a.parts {
                p.start -= off;
            }
        }
    }
    lines
}

fn lrc_songwriters(text: &str) -> Vec<String> {
    let mut n = Vec::new();
    for s in text.split('\n') {
        let e = s.trim();
        if let Some(inner) = e.strip_prefix('[').and_then(|r| r.strip_suffix(']'))
            && let Some((tag, val)) = inner.split_once(':')
            && (tag == "au" || tag == "lr")
        {
            n.extend(split_names(val));
            continue;
        }
        let ls = line_stamps(e);
        if !ls.is_empty() {
            let o = remove_ranges(e, &ls);
            let o = match o.rfind("[bg:") {
                Some(i) => o[..i].to_owned(),
                None => o,
            };
            n.extend(writers_on(&remove_ranges(&o, &word_stamps(&o))));
        }
    }
    dedup(n)
}

pub fn parse_plain(text: &str) -> Vec<Line> {
    text.split('\n').map(|s| Line { text: s.to_owned(), ..Default::default() }).collect()
}

// ------------------------------------------------------------------- QRC

struct QrcLine {
    time: i32,
    duration: i32,
    text: String,
    syllables: Vec<(String, i32, i32)>,
    agent: Option<String>,
}

struct Singers {
    aliases: HashMap<String, String>,
    next: u32,
    current: Option<String>,
}

fn qrc_content(t: &str) -> String {
    let Some(i) = t.find("LyricContent=\"") else { return t.to_owned() };
    let rest = &t[i + 14..];
    // Up to the closing quote that ends the attribute (`"/>`, `">` or `" name=`).
    let mut end = None;
    for (j, _) in rest.match_indices('"') {
        let after = rest[j + 1..].trim_start();
        if after.starts_with("/>") || after.starts_with('>') || after.split_once('=').is_some_and(|(k, _)| !k.is_empty() && k.chars().all(|c| c.is_ascii_alphabetic())) {
            end = Some(j);
            break;
        }
    }
    let Some(end) = end else { return t.to_owned() };
    rest[..end].replace("&quot;", "\"").replace("&amp;", "&")
}

/// `[start,duration]` at the start of a QRC line.
fn qrc_header(t: &str) -> Option<(i32, i32, &str)> {
    let inner = t.strip_prefix('[')?;
    let close = inner.find(']')?;
    let (a, b) = inner[..close].split_once(',')?;
    Some((a.parse().ok()?, b.parse().ok()?, &inner[close + 1..]))
}

/// `lt`: `text(start,duration)` syllables.
fn qrc_syllables(t: &str) -> Vec<(String, i32, i32)> {
    let mut out = Vec::new();
    let mut s = 0;
    let mut i = 0;
    while let Some(o) = t[i..].find('(') {
        let o = i + o;
        let parsed = t[o + 1..].find(')').and_then(|c| {
            let (a, b) = t[o + 1..o + 1 + c].split_once(',')?;
            let ok = |x: &str| !x.is_empty() && x.bytes().all(|b| b.is_ascii_digit());
            (ok(a) && ok(b)).then(|| (a.parse::<i32>().ok(), b.parse::<i32>().ok(), o + 2 + c))
        });
        match parsed {
            Some((Some(a), Some(b), end)) => {
                out.push((t[s..o].to_owned(), a, b));
                s = end;
                i = end;
            }
            _ => i = o + 1,
        }
    }
    out
}

fn assign_singer(name: &str, line: &mut QrcLine, st: &mut Singers) {
    if !st.aliases.contains_key(name) {
        let up = name.to_uppercase();
        let group = up == "合" || up == "ALL" || up == "合唱";
        let id = if group {
            "v1000".to_owned()
        } else {
            let id = format!("v{}", st.next);
            st.next += 1;
            id
        };
        st.aliases.insert(name.to_owned(), id);
    }
    line.agent = st.aliases.get(name).cloned();
}

fn retime(line: &mut QrcLine) {
    if let (Some(f), Some(l)) = (line.syllables.first(), line.syllables.last()) {
        line.time = f.1;
        line.duration = l.1 + l.2 - f.1;
    }
}

/// `jt`: Sørensen–Dice similarity of character bigrams.
fn similarity(a: &str, b: &str) -> f32 {
    let (a, b): (Vec<char>, Vec<char>) = (a.to_lowercase().chars().collect(), b.to_lowercase().chars().collect());
    if a.len() < 2 || b.len() < 2 {
        return 0.0;
    }
    let mut map: HashMap<(char, char), i32> = HashMap::new();
    for w in a.windows(2) {
        *map.entry((w[0], w[1])).or_default() += 1;
    }
    let mut hits = 0;
    for w in b.windows(2) {
        if let Some(c) = map.get_mut(&(w[0], w[1]))
            && *c > 0
        {
            *c -= 1;
            hits += 1;
        }
    }
    hits as f32 * 2.0 / (a.len() + b.len() - 2) as f32
}

/// `Bt`: keep a QRC line? Drops title/credit lines and pulls "Singer: …" prefixes into agents.
fn keep_qrc_line(t: &mut QrcLine, st: &mut Singers, early: bool, meta: Option<(&str, &str)>) -> bool {
    if t.syllables.is_empty() {
        if let Some(c) = &st.current {
            t.agent = Some(c.clone());
        }
        return true;
    }
    if early {
        if let Some((title, artist)) = meta
            && (!title.is_empty() || !artist.is_empty())
        {
            let b = |p: &str| p.to_lowercase().chars().filter(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || ('\u{3000}'..='\u{9fff}').contains(c) || ('\u{ac00}'..='\u{d7af}').contains(c)).collect::<String>();
            let (h, tt, r) = (b(&t.text), b(title), b(artist));
            if (!tt.is_empty() && h.contains(&tt) && !r.is_empty() && h.contains(&r))
                || (!tt.is_empty() && h.contains(&tt) && r.is_empty() && h.chars().count() < tt.chars().count() + 15)
                || (!r.is_empty() && h == r)
            {
                return false;
            }
            if similarity(&t.text, &format!("{title} {artist}")) > 0.5 {
                return false;
            }
        }
        if t.syllables.len() > 2 && t.syllables.iter().all(|s| (s.2 - t.syllables[0].2).abs() < 10) {
            return false;
        }
    }
    if let Some(c) = &st.current {
        t.agent = Some(c.clone());
    }
    let mut r = String::new();
    let mut o = 0;
    for p in &t.syllables {
        r.push_str(&p.0);
        o += 1;
        if r.contains(':') || r.contains('：') {
            break;
        }
        if r.chars().count() > 40 {
            return true;
        }
    }
    let colon = r.find([':', '：']);
    let Some(ci) = colon else { return true };
    let name = r[..ci].trim().to_owned();
    let after = &r[ci + r[ci..].chars().next().unwrap().len_utf8()..];
    if name.is_empty() {
        return true;
    }
    if after.trim().is_empty() {
        // "Singer:" on its own.
        if is_credit_label(&name) {
            return false;
        }
        if name.chars().count() <= 30 {
            t.syllables.drain(..o);
            t.text = t.text.get(r.len()..).unwrap_or_default().to_owned();
            assign_singer(&name, t, st);
            st.current = st.aliases.get(&name).cloned();
            retime(t);
        }
        return true;
    }
    if is_credit_label(&name) {
        return false;
    }
    if name.chars().count() > 20 {
        return true;
    }
    let rest = after.trim_start().to_owned();
    let u = o - 1;
    let tail = t.syllables[u].0.find([':', '：']).map(|i| t.syllables[u].0[i..].chars().skip(1).collect::<String>().trim_start().to_owned()).unwrap_or_default();
    if !tail.is_empty() {
        t.syllables[u].0 = tail;
        t.syllables.drain(..u);
    } else {
        t.syllables.drain(..o);
    }
    assign_singer(&name, t, st);
    st.current = st.aliases.get(&name).cloned();
    t.text = rest;
    retime(t);
    true
}

/// `parseQRC`: QQ Music's syllable format.
pub fn parse_qrc(text: &str, song_ms: i32, meta: Option<(&str, &str)>) -> Vec<Line> {
    if text.is_empty() {
        return vec![];
    }
    let content = qrc_content(text);
    let mut r: Vec<QrcLine> = Vec::new();
    let mut st = Singers { aliases: HashMap::new(), next: 1, current: None };
    for a in content.split('\n') {
        let i = a.trim();
        if i.is_empty() || (i.starts_with('[') && i[1..].find(':').is_some_and(|c| c > 0 && i[1..1 + c].chars().all(|ch| ch.is_ascii_alphabetic()))) {
            continue;
        }
        let Some((time, duration, rest)) = qrc_header(i) else { continue };
        let syllables = qrc_syllables(rest);
        let text = syllables.iter().map(|s| s.0.as_str()).collect::<String>();
        let mut g = QrcLine { time, duration, text, syllables, agent: None };
        let early = r.len() < 5;
        if keep_qrc_line(&mut g, &mut st, early, meta) {
            r.push(g);
        }
    }
    if r.is_empty() {
        return vec![];
    }
    let n = r.len();
    let lines = (0..n)
        .map(|i| {
            let a = &r[i];
            let mut parts: Vec<Part> = a.syllables.iter().map(|(t, s, d)| Part { start: *s, dur: *d, text: t.clone(), bg: false }).collect();
            let mut u = a.duration;
            if u == 0 && i + 1 < n {
                u = (r[i + 1].time - a.time).max(0);
            } else if u == 0 {
                u = song_ms - a.time;
            }
            if let Some(f) = parts.last_mut()
                && f.dur == 0
            {
                f.dur = if i + 1 < n { (r[i + 1].time - f.start).max(0) } else { song_ms - f.start };
            }
            Line { start: a.time, dur: u, text: a.text.clone(), parts, agent: a.agent.clone(), ..Default::default() }
        })
        .collect();
    insert_instrumentals(lines, song_ms)
}

fn qrc_songwriters(text: &str) -> Vec<String> {
    let mut n = Vec::new();
    for s in qrc_content(text).split('\n') {
        if let Some((_, _, rest)) = qrc_header(s.trim()) {
            let t: String = qrc_syllables(rest).into_iter().map(|s| s.0).collect();
            n.extend(writers_on(&t));
        }
    }
    dedup(n)
}

// ------------------------------------------------------------------- TTML

pub struct Ttml {
    pub lines: Vec<Line>,
    pub word_synced: bool,
    pub language: Option<String>,
    pub songwriters: Vec<String>,
}

/// `C` (parseTTMLTime): `1.5s` / `2m` / `1h` / `250ms`, or `h:m:s.fff`.
pub fn ttml_time(t: &str) -> i32 {
    let t = t.trim();
    if t.is_empty() {
        return 0;
    }
    for (suffix, mul) in [("ms", 1.0), ("h", 3_600_000.0), ("m", 60_000.0), ("s", 1000.0)] {
        if let Some(n) = t.strip_suffix(suffix)
            && !n.is_empty()
            && n.bytes().all(|b| b.is_ascii_digit() || b == b'.')
        {
            return (n.parse::<f64>().unwrap_or(0.0) * mul).round() as i32;
        }
    }
    let s: Vec<f64> = t.split(':').map(|p| p.chars().filter(|c| c.is_ascii_digit() || *c == '.').collect::<String>().parse::<f64>().unwrap_or(0.0)).collect();
    let ms = match s.len() {
        1 => s[0] * 1000.0,
        2 => s[0].trunc() * 60_000.0 + s[1] * 1000.0,
        3 => s[0].trunc() * 3_600_000.0 + s[1].trunc() * 60_000.0 + s[2] * 1000.0,
        _ => 0.0,
    };
    ms.round() as i32
}

/// `At`: declare prefixes the file uses without binding (an XML parser refuses them).
fn bind_prefixes(t: &str) -> String {
    let Some(start) = t.find("<tt") else { return t.to_owned() };
    let Some(len) = t[start..].find('>') else { return t.to_owned() };
    let tag = &t[start..start + len + 1];
    let mut declared: Vec<String> = vec!["xml".into(), "xmlns".into()];
    for (i, _) in tag.match_indices("xmlns:") {
        let name: String = tag[i + 6..].chars().take_while(|c| c.is_alphanumeric() || matches!(c, '_' | '.' | '-')).collect();
        declared.push(name);
    }
    let mut used: Vec<String> = Vec::new();
    let bytes: Vec<char> = t.chars().collect();
    let mut i = 0;
    while i < bytes.len() {
        // `<prefix:` / `</prefix:` and ` prefix:attr=`
        let at_tag = bytes[i] == '<' || (bytes[i] == '/' && i > 0 && bytes[i - 1] == '<');
        let at_attr = bytes[i].is_whitespace();
        if at_tag || at_attr {
            let mut j = i + 1;
            let mut name = String::new();
            while j < bytes.len() && (bytes[j].is_alphanumeric() || matches!(bytes[j], '_' | '.' | '-')) {
                name.push(bytes[j]);
                j += 1;
            }
            if !name.is_empty() && name.starts_with(|c: char| c.is_ascii_alphabetic()) && j < bytes.len() && bytes[j] == ':' {
                let ok = if at_attr {
                    let mut k = j + 1;
                    while k < bytes.len() && (bytes[k].is_alphanumeric() || matches!(bytes[k], '_' | '.' | '-')) {
                        k += 1;
                    }
                    while k < bytes.len() && bytes[k].is_whitespace() {
                        k += 1;
                    }
                    k < bytes.len() && bytes[k] == '='
                } else {
                    true
                };
                if ok && !used.contains(&name) {
                    used.push(name);
                }
            }
        }
        i += 1;
    }
    let missing: Vec<&String> = used.iter().filter(|u| !declared.contains(u)).collect();
    if missing.is_empty() {
        return t.to_owned();
    }
    let extra: String = missing.iter().map(|m| format!(" xmlns:{m}=\"urn:braccato:unbound:{m}\"")).collect();
    let new_tag = format!("{}{}>", &tag[..tag.len() - 1], extra);
    t.replacen(tag, &new_tag, 1)
}

fn attr<'a>(n: roxmltree::Node<'a, '_>, name: &str) -> Option<&'a str> {
    n.attributes().find(|a| a.name() == name).map(|a| a.value())
}

/// `D`: text of a node and its spans.
fn span_text(n: roxmltree::Node) -> String {
    let mut s = String::new();
    for c in n.children() {
        if let Some(t) = c.text().filter(|_| c.is_text()) {
            s.push_str(t);
        } else if c.is_element() && c.tag_name().name() == "span" {
            s.push_str(&span_text(c));
        }
    }
    s
}

/// `U`: a paragraph's (or transliteration's) children as parts and text.
fn ttml_parts(node: roxmltree::Node, line_start: i32) -> (Vec<Part>, String, bool) {
    let mut s = String::new();
    let mut e: Vec<Part> = Vec::new();
    let mut timed = false;
    for u in node.children() {
        let bg = u.is_element() && attr(u, "role") == Some("x-bg");
        let group: Vec<roxmltree::Node> = if bg { u.children().collect() } else { vec![u] };
        for m in group {
            if m.is_text() {
                let t = m.text().unwrap_or_default();
                if t.is_empty() {
                    continue;
                }
                s.push_str(t);
                let start = e.last().map_or(line_start, |p| p.start + p.dur);
                e.push(Part { start, dur: 0, text: t.to_owned(), bg });
            } else if m.is_element() && m.tag_name().name() == "span" {
                let p = span_text(m);
                if p.is_empty() {
                    continue;
                }
                let b = ttml_time(attr(m, "begin").unwrap_or_default());
                let h = ttml_time(attr(m, "end").unwrap_or_default());
                e.push(Part { start: b, dur: h - b, text: p.clone(), bg });
                s.push_str(&p);
                timed = true;
            }
        }
    }
    if !timed {
        e.clear();
    }
    (e, s, timed)
}

/// `parseTTMLContent`: Apple-style TTML with agents, background vocals, and the
/// translations and transliterations in its iTunes metadata.
pub fn parse_ttml(text: &str, song_ms: i32) -> Ttml {
    let empty = |language| Ttml { lines: vec![], word_synced: false, language, songwriters: vec![] };
    let src = bind_prefixes(&text.replace("\\\"", "\""));
    let Ok(doc) = roxmltree::Document::parse_with_options(&src, roxmltree::ParsingOptions { allow_dtd: true, ..Default::default() }) else {
        return empty(None);
    };
    let tt = doc.root_element();
    if tt.tag_name().name() != "tt" {
        return empty(None);
    }
    let body = tt.children().find(|n| n.tag_name().name() == "body");
    let language = attr(tt, "lang").or_else(|| body.and_then(|b| attr(b, "lang"))).map(str::to_owned);
    let Some(body) = body else { return empty(language) };
    let head_meta = tt.children().find(|n| n.tag_name().name() == "head").and_then(|h| h.children().find(|n| n.tag_name().name() == "metadata"));
    // Agents: people and characters are v1, v2, …; anything else sings for everyone.
    let mut agents: HashMap<String, String> = HashMap::new();
    if let Some(m) = head_meta {
        let mut k = 0;
        for a in m.children().filter(|n| n.tag_name().name() == "agent") {
            let Some(id) = attr(a, "id") else { continue };
            let kind = attr(a, "type").unwrap_or_default();
            if kind == "person" || kind == "character" {
                k += 1;
                agents.insert(id.to_owned(), format!("v{k}"));
            } else {
                agents.insert(id.to_owned(), "v1000".to_owned());
            }
        }
    }
    let ps: Vec<roxmltree::Node> = body.children().filter(|n| n.tag_name().name() == "div").flat_map(|d| d.children().filter(|n| n.tag_name().name() == "p")).collect();
    if ps.is_empty() {
        return empty(language);
    }
    let mut lines: Vec<Line> = Vec::new();
    let mut keys: HashMap<String, Vec<usize>> = HashMap::new();
    let mut word_synced = false;
    for p in ps {
        let Some(begin) = attr(p, "begin") else { continue };
        let start = ttml_time(begin);
        let end = ttml_time(attr(p, "end").unwrap_or_default());
        let (parts, text, timed) = ttml_parts(p, start);
        word_synced |= timed;
        let agent = attr(p, "agent").map(|a| agents.get(a).cloned().unwrap_or_else(|| a.to_owned()));
        if let Some(k) = attr(p, "key") {
            keys.entry(k.to_owned()).or_default().push(lines.len());
        }
        lines.push(Line { start, dur: end - start, text, parts, agent, ..Default::default() });
    }
    // Translations and transliterations, matched to lines by key.
    let meta_root = head_meta.and_then(|m| m.descendants().find(|n| n.tag_name().name() == "iTunesMetadata")).or(head_meta);
    if let Some(m) = meta_root {
        if let Some(ts) = m.descendants().find(|n| n.tag_name().name() == "translations") {
            let default_lang = attr(ts, "lang");
            for t in ts.children().filter(|n| n.tag_name().name() == "translation") {
                let lang = attr(t, "lang").or(default_lang);
                for item in t.children().filter(|n| n.is_element()) {
                    let Some(key) = attr(item, "for").or_else(|| attr(t, "for")) else { continue };
                    let txt = span_text(item);
                    let (Some(lang), false) = (lang, txt.is_empty()) else { continue };
                    for &i in keys.get(key).map(Vec::as_slice).unwrap_or_default() {
                        lines[i].translations.push((lang.to_owned(), txt.clone()));
                    }
                }
            }
        }
        if let Some(ts) = m.descendants().find(|n| n.tag_name().name() == "transliterations") {
            for t in ts.children().filter(|n| n.tag_name().name() == "transliteration") {
                for item in t.children().filter(|n| n.is_element()) {
                    let Some(key) = attr(item, "for") else { continue };
                    for &i in keys.get(key).map(Vec::as_slice).unwrap_or_default() {
                        let (parts, text, _) = ttml_parts(item, lines[i].start);
                        if text.is_empty() {
                            continue;
                        }
                        lines[i].romanization = Some(text);
                        lines[i].timed_roman = parts;
                    }
                }
            }
        }
    }
    let song = attr(body, "dur").map(ttml_time).unwrap_or(song_ms);
    let songwriters = {
        let mut n = Vec::new();
        if let Some(m) = head_meta {
            if let Some(sw) = m.descendants().find(|n| n.tag_name().name() == "songwriters") {
                for w in sw.children().filter(|n| n.tag_name().name() == "songwriter") {
                    n.push(span_text(w));
                }
            }
            for meta in m.children().filter(|n| n.tag_name().name() == "meta") {
                if matches!(attr(meta, "key"), Some("songwriter" | "songwriters"))
                    && let Some(v) = attr(meta, "value")
                {
                    n.push(v.to_owned());
                }
            }
        }
        dedup(n)
    };
    Ttml { lines: insert_instrumentals(lines, song), word_synced, language, songwriters }
}

#[cfg(test)]
mod netease_tests {
    use super::*;
    use serde_json::json;

    fn netease_match(hits: &Value, title: &str, artist: &str, duration: u32) -> Option<u64> {
        netease_matches(hits, title, artist, duration).first().copied()
    }

    #[test]
    fn netease_searches_and_matches_by_the_title_before_its_translation() {
        let found = json!([
            {"name": "孤勇者", "ar": [{"name": "陈奕迅", "alias": ["Eason Chan"]}], "dt": 256000, "id": 1},
            {"name": "孤勇者 (Live)", "ar": [{"name": "陈奕迅", "alias": ["Eason Chan"]}], "dt": 257000, "id": 2}
        ]);
        // YouTube's own title for it has both.
        for title in ["孤勇者 - Warrior of the Darkness", "孤勇者 – Warrior of the Darkness", "孤勇者 (Warrior of the Darkness)", "孤勇者 (《英雄聯盟:雙城之戰》動畫劇集中文主題曲) - Warrior of the Darkness"] {
            assert_eq!(netease_base(title).as_deref(), Some("孤勇者"), "{title}");
            assert_eq!(netease_match(&found, title, "Eason Chan", 256000), Some(1), "{title}");
            // Someone else's of another length isn't this one.
            assert_eq!(netease_match(&found, title, "Someone Else", 258500), None, "{title}");
        }
        // A version, a title in Latin letters, and a dash with more of a title after it stay whole.
        // A number after a dash, or a title in accented Latin letters, too.
        for title in ["孤勇者 - Live", "孤勇者 - Remastered", "Love - Hate", "孤勇者 - 另一条路", "晴天 - 2", "Élan - Part II"] {
            assert_eq!(netease_base(title), None, "{title}");
        }
        // Only a translation comes off: a version before it stays.
        assert_eq!(netease_base("孤勇者 (Live) - Warrior of the Darkness").as_deref(), Some("孤勇者 (Live)"));
        assert_eq!(netease_match(&found, "孤勇者 - Live", "Eason Chan", 257000), Some(2));
        // The whole title beats the title before its translation, a little closer in length.
        let both = json!([
            {"name": "晴天", "ar": [{"name": "周杰伦", "alias": ["Jay Chou"]}], "dt": 180000, "id": 1},
            {"name": "晴天 (Sunny Day)", "ar": [{"name": "周杰伦", "alias": ["Jay Chou"]}], "dt": 180500, "id": 2}
        ]);
        assert_eq!(netease_match(&both, "晴天 (Sunny Day)", "Jay Chou", 180000), Some(2));
    }

    /// The single's lyrics are line by line and the album's word by word: both are asked
    /// for, the closest first. Another artist's, or another length's, isn't.
    #[test]
    fn netease_lists_other_releases_of_the_same_recording() {
        let found = json!([
            {"name": "Lemon", "ar": [{"name": "米津玄師"}], "dt": 256000, "id": 1},
            {"name": "Lemon", "ar": [{"name": "米津玄師"}], "dt": 255883, "id": 2},
            {"name": "Lemon", "ar": [{"name": "米津玄師"}], "dt": 254800, "id": 3},
            {"name": "Lemon (Live)", "alia": ["Lemon"], "ar": [{"name": "米津玄師"}], "dt": 256100, "id": 4}
        ]);
        assert_eq!(netease_matches(&found, "Lemon", "Kenshi Yonezu", 256000), [1, 2]);
        // As NetEase has it: the album's is 1.1 s off YouTube's length, too far to be matched
        // by length alone, but it's the single's other release all the same.
        assert_eq!(netease_matches(&found, "Lemon", "Kenshi Yonezu", 257000), [1, 2]);
        let named = json!([
            {"name": "Lemon", "ar": [{"name": "米津玄師", "alias": ["Kenshi Yonezu"]}], "dt": 256000, "id": 1},
            {"name": "Lemon", "ar": [{"name": "Other", "alias": ["Kenshi Yonezu"]}], "dt": 256000, "id": 2},
            {"name": "Lemon", "ar": [{"name": "米津玄師", "alias": ["Kenshi Yonezu"]}], "dt": 255500, "id": 3},
            // With someone else as well: another recording.
            {"name": "Lemon", "ar": [{"name": "米津玄師", "alias": ["Kenshi Yonezu"]}, {"name": "Other"}], "dt": 256300, "id": 5}
        ]);
        assert_eq!(netease_matches(&named, "Lemon", "Kenshi Yonezu", 256000), [1, 3]);
    }

    #[test]
    fn netease_matches_title_artist_and_recording_length() {
        let found = json!([
            {"name": "Song", "artists": [{"name": "Cover Artist"}], "duration": 180000, "id": 1},
            {"name": "Song (Live)", "artists": [{"name": "Artist"}], "duration": 180000, "id": 2},
            {"name": "Song", "artists": [{"name": "Artist"}], "duration": 189000, "id": 3},
            {"name": "Ｓｏｎｇ", "artists": [{"name": "Artist"}], "duration": 181000, "id": 4}
        ]);
        assert_eq!(netease_match(&found, "Song", "artist", 180000), Some(4));
        assert_eq!(netease_match(&found, "Song", "Al", 180000), None);
    }

    #[test]
    fn netease_slowed_and_sped_up_releases_match_their_own_entry() {
        // NetEase's own search hits for "Apple Vines" by The Autocollants.
        let found = json!([
            {"name": "Apple Vines", "ar": [{"name": "The Autocollants"}], "dt": 159386, "id": 1},
            {"name": "Apple Vines (Slowed Down)", "ar": [{"name": "The Autocollants"}], "dt": 167775, "id": 2},
            {"name": "Apple Vines (Sped Up)", "ar": [{"name": "The Autocollants"}], "dt": 144896, "id": 3}
        ]);
        assert_eq!(netease_match(&found, "Apple Vines (Slowed Down)", "The Autocollants", 167000), Some(2));
        assert_eq!(netease_match(&found, "Apple Vines (Slowed)", "The Autocollants", 168000), Some(2));
        assert_eq!(netease_match(&found, "Apple Vines (Speed Up)", "The Autocollants", 145000), Some(3));
        assert_eq!(netease_match(&found, "Apple Vines", "The Autocollants", 159000), Some(1));
        // Only the original there: a slowed version doesn't take it, even at about its length.
        assert_eq!(netease_match(&json!([found[0]]), "Apple Vines (Slowed Down)", "The Autocollants", 160000), None);
        assert_eq!(netease_match(&json!([found[0]]), "Apple Vines", "The Autocollants", 167775), None);
    }

    #[test]
    fn netease_matches_chinese_names_by_their_other_names() {
        let found = json!([
            {"name": "晴天", "tns": ["Sunny Day"], "ar": [{"name": "周杰伦", "alias": ["Jay Chou"]}], "dt": 269000, "id": 1},
            {"name": "晴天 (Live)", "ar": [{"name": "周杰伦", "alias": ["Jay Chou"]}], "dt": 270000, "id": 2}
        ]);
        assert_eq!(netease_match(&found, "Sunny Day", "Jay Chou", 269500), Some(1));
        assert_eq!(netease_match(&found, "晴天", "周杰伦", 269500), Some(1));
        assert_eq!(netease_match(&found, "晴天 (Sunny Day)", "Jay Chou", 269500), Some(1));
        assert_eq!(netease_match(&found, "晴天 (Live)", "Jay Chou", 270000), Some(2));
        // Someone else's 晴天 of another length isn't this one.
        assert_eq!(netease_match(&found, "晴天", "Someone Else", 271000), None);
    }

    #[test]
    fn netease_matches_an_artist_written_in_another_script_only_by_title_and_length() {
        let found = json!([
            {"name": "Lemon", "ar": [{"name": "米津玄師"}], "dt": 256000, "id": 1},
            {"name": "Lemon", "ar": [{"name": "米津玄師"}], "dt": 255883, "id": 2},
            {"name": "Lemon", "ar": [{"name": "Raon"}], "dt": 256400, "id": 3}
        ]);
        assert_eq!(netease_match(&found, "Lemon", "Kenshi Yonezu", 256000), Some(1));
        assert_eq!(netease_match(&found, "Lemon", "Kenshi Yonezu", 258000), None);
        // Two artists in that script with a "Lemon" that long: too close to call.
        let mut two = found.as_array().unwrap().clone();
        two.push(json!({"name": "Lemon", "ar": [{"name": "柠檬乐队"}], "dt": 256100, "id": 4}));
        assert_eq!(netease_match(&json!(two), "Lemon", "Kenshi Yonezu", 256000), None);
    }

    #[test]
    fn netease_keeps_translations_on_their_timestamps_even_if_a_line_is_missing() {
        let document = json!({
            "lrc": {"lyric": "{\"t\":0,\"c\":[{\"tx\":\"作词: \"},{\"tx\":\"Writer\"}]}\n[00:01.00]First\n[00:02.00]Second\n[00:03.00]Third"},
            "tlyric": {"lyric": "[by:someone]\n[00:01.02]第一\n[00:03.00]第三"},
            "romalrc": {"lyric": "[00:02.00]sekando"}
        });
        let got = netease_lyrics(&document, 5000);
        assert_eq!(got.iter().map(|l| l.provider).collect::<Vec<_>>(), [Provider::NeteaseSynced]);
        let lyrics = &got[0];
        assert_eq!(lyrics.songwriters, ["Writer"]);
        assert_eq!(lyrics.lines.len(), 3);
        assert_eq!(lyrics.lines[0].translations[0], ("zh-Hans".into(), "第一".into()));
        assert!(lyrics.lines[1].translations.is_empty());
        assert_eq!(lyrics.lines[1].romanization.as_deref(), Some("sekando"));
        assert_eq!(lyrics.lines[2].translations[0], ("zh-Hans".into(), "第三".into()));
        // Lyrics without a translation are still lyrics.
        assert_eq!(netease_lyrics(&json!({"lrc": document["lrc"]}), 5000)[0].lines.len(), 3);
    }

    #[test]
    fn netease_word_timed_lines_get_the_line_extras() {
        let document = json!({
            "lrc": {"lyric": "[00:01.00]Hello world\n[00:03.00]版权管理方：Somebody\n[00:04.00]Again"},
            "yrc": {"lyric": "{\"t\":0,\"c\":[{\"tx\":\"作曲: \"},{\"tx\":\"Writer\"}]}\n[0,0](0,0,0) 作词 : Writer\n[1100,1500](1100,600,0)Hello (1700,900,0)world\n[4050,800](4050,800,0)(Again)"},
            "tlyric": {"lyric": "[00:01.00]你好世界\n[00:04.00]再一次"}
        });
        let got = netease_lyrics(&document, 6000);
        assert_eq!(got.iter().map(|l| l.provider).collect::<Vec<_>>(), [Provider::NeteaseWord, Provider::NeteaseSynced]);
        let words = &got[0];
        assert_eq!(words.sync, Sync::Word);
        assert_eq!(words.songwriters, ["Writer"]);
        let sung: Vec<&Line> = words.lines.iter().filter(|l| !l.instrumental).collect();
        assert_eq!(sung.iter().map(|l| l.text.as_str()).collect::<Vec<_>>(), ["Hello world", "(Again)"]);
        assert_eq!(sung[0].parts.iter().map(|p| (p.start, p.dur, p.text.as_str())).collect::<Vec<_>>(), [(1100, 600, "Hello "), (1700, 900, "world")]);
        assert_eq!(sung[1].translations[0].1, "再一次");
        // The rights holder's line isn't a lyric.
        assert_eq!(got[1].lines.iter().map(|l| l.text.as_str()).collect::<Vec<_>>(), ["Hello world", "Again"]);
    }

    #[test]
    fn netease_untimed_lyrics_are_plain_and_instrumentals_have_none() {
        let plain = netease_lyrics(&json!({"lrc": {"lyric": "[by:someone]\nFirst line\nSecond line"}}), 5000);
        assert_eq!(plain.iter().map(|l| l.provider).collect::<Vec<_>>(), [Provider::NeteasePlain]);
        assert_eq!(plain[0].lines.iter().map(|l| l.text.as_str()).collect::<Vec<_>>(), ["First line", "Second line"]);
        assert!(netease_lyrics(&json!({"lrc": {"lyric": "[00:00.00] 纯音乐，请欣赏\n"}}), 5000).is_empty());
        assert!(netease_lyrics(&json!({"nolyric": true}), 5000).is_empty());
        // A closing empty stamp doesn't make lines all at one time synced.
        let one_time = netease_lyrics(&json!({"lrc": {"lyric": "[00:00.00]First\n[00:00.00]Second\n[00:30.00]"}}), 40000);
        assert_eq!(one_time.iter().map(|l| l.provider).collect::<Vec<_>>(), [Provider::NeteasePlain]);
    }

    #[test]
    fn netease_versions_and_artists_in_the_same_script_stay_apart() {
        let found = json!([{"name": "晴天", "ar": [{"name": "周杰伦", "alias": ["Jay Chou"]}], "dt": 269000, "id": 1}]);
        assert_eq!(netease_match(&found, "晴天 (Ｓｌｏｗｅｄ)", "Jay Chou", 269000), None);
        assert_eq!(netease_match(&found, "晴天（现场版）", "Jay Chou", 269000), None);
        let lemon = json!([{"name": "Lemon", "ar": [{"name": "Béatrice"}], "dt": 256000, "id": 1}]);
        assert_eq!(netease_match(&lemon, "Lemon", "Alice", 256000), None);
    }

    #[test]
    fn netease_extras_go_on_one_line_each() {
        let document = json!({
            "lrc": {"lyric": "[00:01.000]Yes\n[00:01.060]No\n[00:03.000]Maybe"},
            "tlyric": {"lyric": "[00:01.000]是"}
        });
        let lines = &netease_lyrics(&document, 5000)[0].lines;
        assert_eq!(lines.iter().map(|l| l.translations.len()).collect::<Vec<_>>(), [1, 0, 0]);
    }

    #[test]
    fn netease_word_timed_lines_take_extras_only_from_the_same_line() {
        let document = json!({
            "lrc": {"lyric": "[00:01.00]A\n[00:02.00]B\n[00:03.00]C"},
            "tlyric": {"lyric": "[00:01.00]甲\n[00:02.00]乙\n[00:03.00]丙"},
            "yrc": {"lyric": "[1000,500](1000,500,0)A\n[3000,500](3000,500,0)C\n[4000,500](4000,500,0)D\n[2147483647,1](2147483647,1,0)x"}
        });
        let words = &netease_lyrics(&document, 6000)[0];
        assert_eq!(words.provider, Provider::NeteaseWord);
        let got: Vec<(&str, Option<&str>)> = words.lines.iter().filter(|l| sung(l)).map(|l| (l.text.as_str(), l.translations.first().map(|t| t.1.as_str()))).collect();
        assert_eq!(got, [("A", Some("甲")), ("C", Some("丙")), ("D", None)]);
        // Its own timed translation comes first.
        let mut own = document.clone();
        own["ytlrc"] = json!({"lyric": "[00:01.00]子"});
        assert_eq!(netease_lyrics(&own, 6000)[0].lines.iter().find(|l| l.text == "A").unwrap().translations[0].1, "子");
    }

}

#[cfg(test)]
mod tests {
    use super::*;

    fn timed(lines: &[(i32, i32, &str, bool)], sync: Sync) -> Lyrics {
        let lines = lines.iter().map(|&(start, dur, text, instrumental)| Line { start, dur, text: text.into(), instrumental, ..Default::default() }).collect();
        Lyrics { lines, sync, provider: Provider::LrclibSynced, language: None, songwriters: vec![], unison: None }
    }

    #[test]
    fn lrc_has_a_timed_line_each_and_clears_the_quiet() {
        let l = timed(
            &[(1500, 2000, " Hello ", false), (3500, 1000, "world", false), (4500, 8000, "", true), (12500, 1000, "again", false), (61_230, 500, "late", false)],
            Sync::Line,
        );
        assert_eq!(to_lrc(&l, 0), "[00:01.50]Hello
[00:03.50]world
[00:04.50]
[00:12.50]again
[00:13.50]
[01:01.23]late
[01:01.73]");
        // Shown 0.5 s later in the app: so in the file; never before the start.
        assert_eq!(to_lrc(&l, 500).lines().next(), Some("[00:02.00]Hello"));
        assert_eq!(to_lrc(&l, -2000).lines().next(), Some("[00:00.00]Hello"));
        // Word-timed lyrics go in by line: what every LRC reader takes.
        assert_eq!(to_lrc(&timed(&[(0, 900, "Hi", false)], Sync::Word), 0), "[00:00.00]Hi
[00:00.90]");
        // Without timing, just the words.
        assert_eq!(to_lrc(&timed(&[(0, 0, "One", false), (0, 0, "Two", false)], Sync::None), 0), "One
Two");
    }

    #[test]
    fn enhanced_lrc_parts() {
        let l = parse_lrc("[00:31.69] <00:31.69> Like <00:35.63>   <00:35.64> the <00:35.69>\n[00:40.00] Next", 60_000);
        assert_eq!(l[0].text, "Like the");
        assert_eq!(l[0].parts[0].start, 31690);
        // Spaced files: word segments are trimmed, spaces get their own parts.
        assert_eq!(l[0].parts[0].text, "Like");
        assert_eq!(l[0].parts[1].text, " ");
        assert_eq!(l[0].parts[0].dur, 3940);
        assert_eq!(l[1].start, 40000);
        // Last line runs to the end of the song.
        assert_eq!(l[1].dur, 20000);
    }

    #[test]
    fn lrc_skips_credits_and_reads_offset() {
        // The extension reads `offset` in seconds.
        let l = parse_lrc("[offset:+0.5]\n[00:01.00]作词 : 野田洋次郎\n[00:05.00]Hello\n[00:07.00]World", 10_000);
        assert_eq!(l.len(), 2);
        assert_eq!(l[0].start, 4500);
        assert_eq!(lrc_songwriters("[00:01.00]作词 : 野田洋次郎\n"), vec!["野田洋次郎"]);
    }

    #[test]
    fn saved_lyrics_keep_musixmatch_and_skip_unknown_sources() {
        // A song downloaded while Musixmatch was a source keeps its lyrics from there, after
        // every source still asked; one the app doesn't know is skipped, the rest read.
        let line = r#"{"start":1000,"dur":1000,"text":"la","parts":[],"agent":null,"instrumental":false,"translations":[],"romanization":null,"timed_roman":[]}"#;
        let source = |p: &str| format!(r#"{{"lines":[{line}],"sync":"Line","provider":"{p}","language":null,"songwriters":[]}}"#);
        let saved = format!(r#"{{"sources":[{},{},{}]}}"#, source("MusixmatchRich"), source("Gone"), source("LrclibSynced"));
        let set: LyricsSet = serde_json::from_str(&saved).unwrap();
        assert_eq!(set.sources.iter().map(|l| l.provider).collect::<Vec<_>>(), [Provider::MusixmatchSaved, Provider::LrclibSynced]);
        let order: Vec<_> = Provider::ALL.iter().map(|p| (*p, true)).collect();
        assert_eq!(available(&order, &set), [Provider::LrclibSynced, Provider::MusixmatchSaved]);
        // Rich and synced both kept: the one with words sung is shown.
        let empty = r#"{"lines":[],"sync":"Line","provider":"MusixmatchRich","language":null,"songwriters":[]}"#;
        let both: LyricsSet = serde_json::from_str(&format!(r#"{{"sources":[{empty},{}]}}"#, source("MusixmatchSynced"))).unwrap();
        assert_eq!(both.sources.len(), 1);
        assert!(usable(&both.sources[0]));
        // A pin on either, or the saved lyrics, still holds.
        for k in ["musixmatch-richsync", "musixmatch-synced", "musixmatch-saved"] {
            assert_eq!(Provider::from_pin_key(k), Some(Provider::MusixmatchSaved));
        }
        assert_eq!(Provider::from_key("musixmatch-saved"), None);
        // Musixmatch alone still shows.
        let only: LyricsSet = serde_json::from_str(&format!(r#"{{"sources":[{}]}}"#, source("MusixmatchSynced"))).unwrap();
        assert_eq!(choose(&order, &HashMap::new(), "v", &only), Some(Provider::MusixmatchSaved));
        // And what's saved reads back as it was written.
        let again: LyricsSet = serde_json::from_str(&serde_json::to_string(&set).unwrap()).unwrap();
        assert_eq!(again.sources.len(), 2);
    }

    #[test]
    fn qrc_drops_title_and_reads_syllables() {
        let xml = "<Lyric_1 LyricContent=\"[ti:x]\n[0,6350]Song - Artist(0,198)\n[1000,2000]Get(1000,500) (1500,10)Lucky(1510,490)\n\"/>";
        let l = parse_qrc(xml, 3000, Some(("Song", "Artist")));
        let sung: Vec<&Line> = l.iter().filter(|l| !l.instrumental).collect();
        assert_eq!(sung.len(), 1);
        assert_eq!(sung[0].text, "Get Lucky");
        assert_eq!(sung[0].parts[2].start, 1510);
    }

    #[test]
    fn ttml_parts_background_agents_and_extras() {
        let xml = r#"<tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xml:lang="ja"><head><metadata><ttm:agent type="person" xml:id="v1"/><ttm:agent type="person" xml:id="v2"/><iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal"><translations><translation xml:lang="en"><text for="L1">Hello world</text></translation></translations><songwriters><songwriter>野田洋次郎</songwriter></songwriters><transliterations><transliteration xml:lang="ja-Latn"><text for="L1"><span begin="1.0" end="2.0">kon</span> <span begin="2.0" end="3.0">nichiwa</span></text></transliteration></transliterations></iTunesMetadata></metadata></head><body dur="20.0"><div>
<p begin="1.0" end="3.0" itunes:key="L1" ttm:agent="v1"><span begin="1.0" end="1.5">こん</span><span begin="1.5" end="2.0">に</span> <span begin="2.0" end="3.0">ちは</span><span ttm:role="x-bg"><span begin="2.5" end="3.5">(yeah)</span></span></p>
<p begin="10.0" end="11.0" itunes:key="L2" ttm:agent="v2">Line two</p></div></body></tt>"#;
        let t = parse_ttml(xml, 0);
        assert!(t.word_synced);
        assert_eq!(t.language.as_deref(), Some("ja"));
        assert_eq!(t.songwriters, vec!["野田洋次郎"]);
        let l = &t.lines[0];
        assert_eq!(l.text, "こんに ちは(yeah)");
        assert_eq!(l.parts.len(), 5);
        assert_eq!(l.parts[2], Part { start: 2000, dur: 0, text: " ".into(), bg: false });
        assert!(l.parts[4].bg && l.parts[4].start == 2500);
        assert_eq!(l.agent.as_deref(), Some("v1"));
        assert_eq!(l.translations, vec![("en".to_owned(), "Hello world".to_owned())]);
        assert_eq!(l.romanization.as_deref(), Some("kon nichiwa"));
        assert_eq!(l.timed_roman.len(), 3);
        // A gap of more than five seconds becomes an instrumental line.
        assert!(t.lines[1].instrumental && t.lines[1].start == 3000);
        assert_eq!(t.lines[2].agent.as_deref(), Some("v2"));
        assert!(t.lines[2].parts.is_empty());
        assert!(t.lines.last().unwrap().instrumental);
    }

    #[test]
    fn ttml_line_ending_before_it_starts_runs_to_the_next() {
        // Unison's "Cinderella" (#254) ends on an empty line whose end is 0: the break
        // after the last line must come after it, not span the whole song from 0.
        let xml = r#"<tt xmlns="http://www.w3.org/ns/ttml"><body dur="00:08:00.000"><div>
<p begin="00:07:48.320" end="00:07:54.200"><span begin="00:07:48.320" end="00:07:54.200">rain</span></p>
<p begin="00:07:54.200"><span begin="00:07:54.200" end="00:07:55.000">la</span></p>
<p begin="00:07:56.000" end="00:00:00.000"></p></div></body></tt>"#;
        let lines = parse_ttml(xml, 0).lines;
        assert!(lines.windows(2).all(|w| w[0].start <= w[1].start), "{lines:?}");
        assert!(lines.iter().all(|l| l.dur >= 0), "{lines:?}");
        // (lines[0] is the break before the first line.) A line without an end runs to
        // the next one, and the empty last line to the song's end.
        assert_eq!((lines[2].start, lines[2].dur), (474_200, 1800));
        assert_eq!((lines[3].start, lines[3].dur), (476_000, 4000));
        assert_eq!(lines.len(), 4);
    }

    #[test]
    fn break_after_the_last_line_follows_the_latest_end() {
        // The last line ends inside the one before it.
        let line = |start, dur| Line { start, dur, text: "x".into(), ..Default::default() };
        let out = insert_instrumentals(vec![line(1000, 20_000), line(2000, 1000)], 60_000);
        let gap = out.last().unwrap();
        assert!(gap.instrumental && gap.start == 21_000 && gap.dur == 39_000, "{out:?}");
    }

    #[test]
    fn lrclib_picks_the_closest_synced_hit() {
        let hits: Vec<Value> = serde_json::from_value(serde_json::json!([
            { "duration": 200.0, "plainLyrics": "far off" },
            { "duration": 181.0, "plainLyrics": "plain only" },
            { "duration": 182.5, "syncedLyrics": "[00:01.00]synced", "plainLyrics": "synced" },
            { "duration": 180.0, "instrumental": true },
        ]))
        .unwrap();
        let got = from_lrclib(&hits, 180_000);
        assert_eq!(got.iter().map(|l| l.provider).collect::<Vec<_>>(), [Provider::LrclibSynced, Provider::LrclibPlain]);
        assert_eq!(got[0].lines.iter().find(|l| !l.instrumental).unwrap().text, "synced");
        // Nothing within 3 s: nothing, rather than another song's lyrics.
        assert!(from_lrclib(&hits, 120_000).is_empty());
    }

    #[test]
    fn speed_markers_leave_the_original_title() {
        for (title, original, edit) in [
            ("Apple Vines (Slowed Down)", "Apple Vines", SpeedEdit::Slowed),
            ("Song [SLOWED]", "Song", SpeedEdit::Slowed),
            ("Song { Slowed + Reverb }", "Song", SpeedEdit::Slowed),
            ("Song <Super Slowed>", "Song", SpeedEdit::Slowed),
            ("Song ［Sped Up］", "Song", SpeedEdit::SpedUp),
            ("Song 【Speed UP】", "Song", SpeedEdit::SpedUp),
            ("Song (Nightcore)", "Song", SpeedEdit::SpedUp),
            ("Song (Daycore)", "Song", SpeedEdit::Slowed),
            ("NIGHTCORE - Song", "Song", SpeedEdit::SpedUp),
            ("Song — DAYCORE", "Song", SpeedEdit::Slowed),
            ("Song (slowed) (2009 Remaster)", "Song (2009 Remaster)", SpeedEdit::Slowed),
        ] {
            assert_eq!(original_title(title), Some((original.to_owned(), edit)));
        }
        for title in ["Song (Reverb)", "Song (Remix)", "Song (Nightcore Remix)", "Slow", "Nightcore", "Nightcore Love", "(Slowed)"] {
            assert_eq!(original_title(title), None, "{title}");
        }
    }

    #[test]
    fn original_length_comes_from_the_largest_duration_group() {
        let hit = |title, artist, duration: Option<f64>, line| serde_json::json!({
            "trackName": title, "artistName": artist, "duration": duration, "syncedLyrics": line,
        });
        let durations = [174.0, 159.0, 159.36, 159.0, 159.386, 159.0, 159.381, 190.0, 159.0, 159.0];
        // A wrong-title hit within the cluster precedes the first real hit.
        let mut hits = vec![
            hit("Apple Vines (Paused)", "The Autocollants", Some(159.386), "[00:05.00]Wrong title"),
            hit("Apple Vines", "Other Artist", Some(159.0), "[00:05.00]Wrong artist"),
            hit("Apple Vines", "The Autocollants", None, "[00:05.00]No duration"),
        ];
        hits.extend(durations.into_iter().enumerate().map(|(i, duration)| {
            let line = if i == 1 { "[00:10.00]First sheet" } else { "[00:15.00]Other sheet" };
            hit("apple  vines", "THE AUTOCOLLANTS", Some(duration), line)
        }));
        let l = from_lrclib_original(&hits, "Apple Vines", "The Autocollants", SpeedEdit::Slowed, 167.8).unwrap();
        assert_eq!(l.provider, Provider::OriginalRetimed);
        assert_eq!(l.sync, Sync::Line);
        assert_eq!(l.lines[0].text, "First sheet");
        assert_eq!(l.lines[0].start, 10_553);
        assert_eq!(l.lines[0].end(), 167_800);
        // The 190 s outlier would fit this marker, but the original's duration doesn't.
        assert!(from_lrclib_original(&hits, "Apple Vines", "The Autocollants", SpeedEdit::SpedUp, 167.8).is_none());

        // Fractional lengths count together even when each is unique.
        let hits = [130.0, 130.0, 120.5, 120.0, 119.6].map(|d| hit("Song", "Artist", Some(d), "[00:01.00]la"));
        let l = from_lrclib_original(&hits, "Song", "Artist", SpeedEdit::Slowed, 150.0).unwrap();
        assert_eq!(l.lines[0].start, 1245);
    }

    #[test]
    fn speed_ratio_agrees_with_the_marker_and_changes_timing_enough() {
        for (edit, valid, invalid) in [
            (SpeedEdit::Slowed, [102.0, 130.0, 200.0], [80.0, 100.0, 101.9, 200.1]),
            (SpeedEdit::SpedUp, [50.0, 80.0, 98.0], [49.9, 98.1, 100.0, 120.0]),
        ] {
            for d in valid {
                assert_eq!(edit.ratio(d, 100.0), Some(d / 100.0));
            }
            for d in invalid {
                assert_eq!(edit.ratio(d, 100.0), None);
            }
        }
    }

    #[test]
    fn retiming_scales_lines_parts_and_timed_romanisation() {
        let part = |start, dur| Part { start, dur, text: "la".into(), bg: false };
        let mut lines = [
            Line { start: 1001, dur: 499, parts: vec![part(1100, 399)], timed_roman: vec![part(1099, 250)], ..Default::default() },
            Line { start: 1500, dur: 1000, instrumental: true, ..Default::default() },
        ];
        scale_timestamps(&mut lines, 1.2);
        assert_eq!((lines[0].start, lines[0].dur), (1201, 599));
        assert_eq!(lines[0].parts, vec![part(1320, 479)]);
        assert_eq!(lines[0].timed_roman, vec![part(1319, 300)]);
        assert_eq!((lines[1].start, lines[1].dur), (1800, 1200));
    }

    #[test]
    fn original_lookup_requires_a_speed_edit_without_usable_synced_lyrics() {
        let mut q = Query {
            video_id: "v", song: "Song (Slowed)", artist: "Artist", album: None,
            duration: Some(180), bare_song: "Song (Slowed)", main_artist: "Artist",
        };
        let plain = timed(&[(0, 0, "plain", false)], Sync::None);
        let instrumental = timed(&[(1000, 8000, "", true)], Sync::Line);
        assert!(original_lookup(&q, &[plain, instrumental]).is_some());
        for sync in [Sync::Line, Sync::Word] {
            assert!(original_lookup(&q, &[timed(&[(1000, 500, "exact", false)], sync)]).is_none());
        }
        q.bare_song = "Song";
        assert!(original_lookup(&q, &[]).is_none());
        q.bare_song = "Song (Slowed)";
        q.duration = None;
        assert!(original_lookup(&q, &[]).is_none());
    }

    #[test]
    fn ttml_times() {
        assert_eq!(ttml_time("1:02.345"), 62345);
        assert_eq!(ttml_time("12.5s"), 12500);
        assert_eq!(ttml_time("250ms"), 250);
        assert_eq!(ttml_time("01:00:01.000"), 3_601_000);
    }

    #[test]
    fn unison_lyrics_saved_without_a_credit_credit_unison_alone() {
        let lyrics = |provider, unison| Lyrics { lines: vec![], sync: Sync::None, provider, language: None, songwriters: vec![], unison };
        let had = UnisonCredit { video_id: "v".into(), submitter: Some(("boidu".into(), "k".into())) };
        let mut set = LyricsSet { sources: vec![lyrics(Provider::UnisonSynced, None), lyrics(Provider::UnisonPlain, Some(had.clone())), lyrics(Provider::LrclibSynced, None)] };
        set.credit_unison("v");
        assert_eq!(set.sources[0].unison, Some(UnisonCredit { video_id: "v".into(), submitter: None }));
        // One that has its credit keeps it, and other sources get none.
        assert_eq!((set.sources[1].unison.as_ref(), set.sources[2].unison.as_ref()), (Some(&had), None));
    }

    #[test]
    fn unison_credits_the_song_and_submitter() {
        let v: Value = serde_json::from_str(include_str!("testdata/unison-hey-boyyy.json")).unwrap();
        let got = from_unison(&v["data"], "asked", 180_000);
        let c = got[0].unison.as_ref().unwrap();
        assert_eq!(got[0].provider, Provider::UnisonRich);
        assert_eq!(c.song_url(), "https://unison.betterlyrics.org/song/Xk_vH2uOb2c");
        let (name, key) = c.submitter.as_ref().unwrap();
        assert_eq!(name, "boidu");
        assert_eq!(UnisonCredit::submitter_url(key), "https://unison.betterlyrics.org/curator/a80e8e35cf2d400a2d6a52abb66118690f0c81a7bfad4c4a1603d61e85ae6ea2");
        // No submitter or video id: Unison alone, linked to the song asked for.
        let bare = serde_json::json!({ "format": "plain", "lyrics": "la la" });
        let c = from_unison(&bare, "asked", 0)[0].unison.clone().unwrap();
        assert_eq!(c, UnisonCredit { video_id: "asked".into(), submitter: None });
    }

    #[test]
    fn adaptive_lane_cooldown_and_disk_cache_roundtrip() {
        let dir = std::env::temp_dir().join(format!("ytm-lyrics-cache-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let client = Client::new(reqwest::Client::new(), &dir);

        // Adaptive cooldown after 3 failures narrows timeout budget cleanly.
        assert_eq!(client.lane_timeout("stream", Duration::from_secs(10)), Duration::from_secs(10));
        for _ in 0..3 {
            client.record_lane("stream", 5000, false);
        }
        assert!(client.lane_timeout("stream", Duration::from_secs(10)) <= Duration::from_secs(2));
        client.record_lane("stream", 300, true);
        assert_eq!(client.lane_timeout("stream", Duration::from_secs(10)), Duration::from_secs(10));

        // Disk cache returns saved LyricsSet immediately.
        let sample = Lyrics::new(Provider::LrclibSynced, parse_lrc("[00:01.00]Hello world", 10_000), None, vec![]).unwrap();
        let set = LyricsSet { sources: vec![sample] };
        client.save_disk_cache("vid123", false, &set);
        let loaded = client.load_disk_cache("vid123", false).expect("cached lyrics");
        assert_eq!(loaded.sources.len(), 1);
        assert_eq!(loaded.sources[0].lines[0].text, "Hello world");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn real_stream_parses_every_provider() {
        let Ok(body) = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/research/nandemonaiya.sse")) else { return };
        let q = Query { video_id: "n89SKAymNfA", song: "Nandemonaiya - movie ver.", artist: "RADWIMPS", album: None, duration: Some(343), bare_song: "", main_artist: "" };
        let got = from_stream(&body, &q);
        let keys: Vec<&str> = got.iter().map(|l| l.provider.key()).collect();
        assert!(keys.contains(&"bLyrics-richsynced"), "{keys:?}");
        let bl = got.iter().find(|l| l.provider == Provider::BLyricsRich).unwrap();
        assert_eq!(bl.sync, Sync::Word);
        assert!(bl.lines.iter().any(|l| l.timed_roman.len() > 3));
        assert_eq!(bl.songwriters, vec!["野田洋次郎"]);
    }

    #[test]
    fn spotify_lyrics_builds_synced_gaps_and_plain_fallback() {
        let lines = vec![
            (4000, 7000, "First line".to_owned()),
            (0, 0, "♪".to_owned()),
            (13_000, 16_000, "Second line".to_owned()),
        ];
        let synced = from_spotify_lyrics(true, &lines, 20_000);
        assert_eq!(synced.len(), 1);
        assert_eq!(synced[0].provider, Provider::SpotifySynced);
        assert_eq!(synced[0].sync, Sync::Line);
        assert_eq!(synced[0].lines.iter().filter(|l| l.instrumental).count(), 3); // intro + interlude + outro
        assert_eq!(synced[0].lines.iter().filter(|l| !l.instrumental).count(), 2);

        let plain = from_spotify_lyrics(false, &lines, 20_000);
        assert_eq!(plain.len(), 1);
        assert_eq!(plain[0].provider, Provider::SpotifyPlain);
        assert_eq!(plain[0].sync, Sync::None);
        assert_eq!(plain[0].lines.len(), 2);
    }

    #[test]
    fn lrclib_relaxed_fallback_matches_exact_title_within_12s() {
        let hits: Vec<Value> = serde_json::from_value(serde_json::json!([
            { "trackName": "Other Song", "duration": 180.0, "syncedLyrics": "[00:01.00]wrong" },
            { "trackName": "Tìm Em", "duration": 189.0, "syncedLyrics": "[00:01.00]matched" },
        ]))
        .unwrap();
        let got = from_lrclib_relaxed(&hits, "tìm em", 180_000);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].provider, Provider::LrclibSynced);
        assert_eq!(got[0].lines.iter().find(|l| !l.instrumental).unwrap().text, "matched");
        assert!(from_lrclib_relaxed(&hits, "tìm em", 160_000).is_empty());
    }

    #[test]
    fn nct_lrc_decodes_plain_and_rc4_hex() {
        let plain = "[00:01.00]Xin chào";
        assert_eq!(decode_nct_lrc(plain.as_bytes()).as_deref(), Some(plain));

        // Encrypt with RC4("Lyr1cjust4nct") and confirm round-trip decode.
        let key = b"Lyr1cjust4nct";
        let mut s = [0u8; 256];
        for (i, slot) in s.iter_mut().enumerate() {
            *slot = i as u8;
        }
        let mut j = 0usize;
        for i in 0..256 {
            j = (j + s[i] as usize + key[i % key.len()] as usize) & 0xFF;
            s.swap(i, j);
        }
        let (mut i, mut j) = (0usize, 0usize);
        let hex: String = plain
            .as_bytes()
            .iter()
            .map(|&b| {
                i = (i + 1) & 0xFF;
                j = (j + s[i] as usize) & 0xFF;
                s.swap(i, j);
                let t = (s[i] as usize + s[j] as usize) & 0xFF;
                format!("{:02x}", b ^ s[t])
            })
            .collect();
        assert_eq!(decode_nct_lrc(hex.as_bytes()).as_deref(), Some(plain));
    }

    #[test]
    fn synthesize_plain_lines_distributes_across_song_and_skips_source_footer() {
        let plain = "Dòng một\nDòng hai\n\nDòng ba\nNguồn: Spotify";
        let lines = synthesize_plain_lines(plain, 120_000);
        let vocal: Vec<_> = lines.iter().filter(|l| !l.instrumental).collect();
        assert_eq!(vocal.len(), 3);
        assert!(vocal[0].start < vocal[1].start && vocal[1].start < vocal[2].start);
        assert!(vocal.iter().all(|l| !l.text.to_lowercase().contains("nguồn:")));
    }
}
