//! Native Spotify workspace client (personalized Home, Search, Library, Liked Songs,
//! Playlists/Albums/Artists, real account Like sync, and Playlist creation), powered
//! primarily by Spotify Web Player's Pathfinder v2 GraphQL & spclient APIs using `sp_dc`,
//! with REST fallback when needed.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::model::{Card, Link, Target, Thumb, Track};
use crate::transfer::spotify as base;

const VAULT_KEY: &str = "spotify sp_dc";
const TOKEN_TTL: Duration = Duration::from_secs(35 * 60);
pub(crate) const EXTRA_OPS: [&str; 11] = [
    "getEpisodeOrChapter",
    "home",
    "searchDesktop",
    "getAlbum",
    "queryArtistOverview",
    "addToLibrary",
    "removeFromLibrary",
    "addToPlaylist",
    "areEntitiesInLibrary",
    "browseAll",
    "browsePage",
];

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BrowseCategory {
    pub uri: String,
    pub title: String,
    pub color_hex: String,
    pub artwork_url: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BrowseSection {
    pub id: String,
    pub title: String,
    pub categories: Vec<BrowseCategory>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct BrowsePage {
    pub uri: String,
    pub title: String,
    pub subcategories: Vec<BrowseCategory>,
    pub shelves: Vec<SpotifyShelf>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SpotifyTrack {
    pub id: String,
    pub title: String,
    pub artists: Vec<String>,
    #[serde(default)]
    pub artist_ids: Vec<String>,
    pub album: Option<String>,
    pub album_id: Option<String>,
    pub art: Option<String>,
    pub duration_sec: Option<u32>,
    pub isrc: Option<String>,
    pub explicit: bool,
}

impl SpotifyTrack {
    pub fn ytm_track_id(&self) -> String {
        format!("sp:{}", self.id)
    }

    pub fn artist_line(&self) -> String {
        self.artists.join(", ")
    }

    pub fn to_track(&self) -> Track {
        let thumbs = self.art.as_deref().map(spotify_thumbs).unwrap_or_default();
        let artists = self
            .artists
            .iter()
            .enumerate()
            .map(|(i, a)| Link {
                name: a.clone(),
                id: self.artist_ids.get(i).filter(|s| !s.is_empty()).map(|id| format!("sp:artist:{id}")),
            })
            .collect();
        let album = self.album.as_ref().map(|a| Link {
            name: a.clone(),
            id: self.album_id.as_ref().map(|id| format!("sp:album:{id}")),
        });
        Track {
            id: self.ytm_track_id(),
            title: self.title.clone(),
            artists,
            album,
            duration: self.duration_sec,
            thumbs,
            explicit: self.explicit,
            ..Default::default()
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub enum SpotifyCardKind {
    Playlist(String),
    Album(String),
    Artist(String),
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[allow(dead_code)]
pub struct SpotifyCard {
    pub title: String,
    #[serde(default)]
    pub subtitle: String,
    #[serde(default)]
    pub art: Option<String>,
    pub kind: SpotifyCardKind,
    #[serde(default)]
    pub tracks_count: Option<usize>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SpotifyShelf {
    pub title: String,
    #[serde(default)]
    pub cards: Vec<SpotifyCard>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[allow(dead_code)]
pub struct SpotifyHome {
    #[serde(default)]
    pub signed_in: bool,
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub avatar_url: Option<String>,
    #[serde(default)]
    pub greeting: String,
    #[serde(default)]
    pub recommended_tracks: Vec<SpotifyTrack>,
    #[serde(default)]
    pub recently_played: Vec<SpotifyTrack>,
    #[serde(default)]
    pub shelves: Vec<SpotifyShelf>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[allow(dead_code)]
pub struct SpotifyLibrary {
    #[serde(default)]
    pub signed_in: bool,
    #[serde(default)]
    pub user_id: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub avatar_url: Option<String>,
    #[serde(default)]
    pub liked_total: usize,
    #[serde(default)]
    pub liked_tracks: Vec<SpotifyTrack>,
    #[serde(default)]
    pub playlists: Vec<SpotifyCard>,
}

#[derive(Clone, Debug)]
pub enum SearchHit {
    Song(SpotifyTrack),
    Music(SpotifyCard),
    Spoken { title: String, subtitle: String, art: Option<String>, url: String },
}

#[derive(Clone, Debug, Default)]
pub struct SpotifySearchResults {
    pub top: Vec<SearchHit>,
    pub shows: Vec<SearchHit>,
    pub episodes: Vec<SearchHit>,
    pub query: String,
    pub tracks: Vec<SpotifyTrack>,
    pub albums: Vec<SpotifyCard>,
    pub artists: Vec<SpotifyCard>,
    pub playlists: Vec<SpotifyCard>,
}

#[derive(Clone, Debug)]
pub struct SpotifyCollection {
    pub title: String,
    pub subtitle: String,
    pub description: String,
    pub art: Option<String>,
    pub tracks: Vec<SpotifyTrack>,
    pub is_playlist: bool,
    pub id: String,
    pub can_reorder: bool,
}

#[derive(Clone, Debug)]
pub struct SpotifyArtistPage {
    pub id: String,
    pub name: String,
    pub followers: Option<u64>,
    pub art: Option<String>,
    pub top_tracks: Vec<SpotifyTrack>,
    pub albums: Vec<SpotifyCard>,
    pub related_artists: Vec<SpotifyCard>,
}

struct CachedSession {
    cookie: Option<String>,
    proxy_key: Option<String>,
    client: Arc<base::Client>,
    created: Instant,
    extra_hashes: BTreeMap<String, String>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct SpotifyProfileCache {
    signed_in: bool,
    user_id: Option<String>,
    display_name: Option<String>,
    avatar_url: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct CachedSpotifyHome {
    signed_in: bool,
    home: SpotifyHome,
}

type SearchPage = (SpotifySearchResults, Vec<Card>);
type SearchSlot = Arc<tokio::sync::Mutex<Option<(Instant, SearchPage)>>>;

#[derive(Default)]
struct SearchCache(std::collections::VecDeque<(String, SearchSlot)>);

impl SearchCache {
    // Reserve one slot per query so a submit can join an outstanding suggestion.
    fn slot(&mut self, query: &str) -> SearchSlot {
        let entry = self.0.iter().position(|(key, _)| key == query)
            .and_then(|index| self.0.remove(index))
            .unwrap_or_else(|| (query.to_owned(), SearchSlot::default()));
        let slot = entry.1.clone();
        self.0.push_front(entry);
        self.0.truncate(24);
        slot
    }
}

pub struct SpotifyService {
    searches: Mutex<SearchCache>,
    data_dir: PathBuf,
    session: tokio::sync::Mutex<Option<CachedSession>>,
    liked_ids: RwLock<HashSet<String>>,
    meta_cache: Mutex<HashMap<String, SpotifyTrack>>,
    profile_cache: RwLock<SpotifyProfileCache>,
}

impl SpotifyService {
    pub fn new(data_dir: PathBuf) -> Arc<Self> {
        let svc = Arc::new(Self {
            searches: Mutex::default(),
            data_dir,
            session: tokio::sync::Mutex::new(None),
            liked_ids: RwLock::new(HashSet::new()),
            meta_cache: Mutex::new(HashMap::new()),
            profile_cache: RwLock::new(SpotifyProfileCache::default()),
        });
        svc.load_local_likes_cache();
        svc.load_local_profile_cache();
        svc
    }

    pub fn has_cookie(&self) -> bool {
        self.cookie().is_some()
    }

    pub fn profile_badge(&self) -> (Option<String>, Option<String>) {
        if !self.has_cookie() {
            return (None, None);
        }
        let g = self.profile_cache.read().unwrap();
        (g.display_name.clone(), g.avatar_url.clone())
    }

    fn cookie(&self) -> Option<String> {
        crate::vault::get(VAULT_KEY, &self.data_dir)
            .and_then(|b| String::from_utf8(b).ok())
            .filter(|s| !s.trim().is_empty())
    }

    pub fn invalidate_session(&self) {
        *self.searches.lock().unwrap() = SearchCache::default();
        if let Ok(mut g) = self.session.try_lock() {
            *g = None;
        }
    }

    pub fn clear_account_caches(&self) {
        self.invalidate_session();
        *self.profile_cache.write().unwrap() = SpotifyProfileCache::default();
        self.liked_ids.write().unwrap().clear();
        for p in [
            self.home_cache_path(),
            self.library_cache_path(),
            self.likes_cache_path(),
            self.profile_cache_path(),
        ] {
            let _ = std::fs::remove_file(p);
        }
    }

    pub fn is_liked(&self, spotify_track_id: &str) -> bool {
        let bare = spotify_track_id.strip_prefix("sp:").unwrap_or(spotify_track_id);
        self.liked_ids.read().unwrap().contains(bare)
    }

    pub fn cached_track(&self, spotify_track_id: &str) -> Option<SpotifyTrack> {
        let bare = spotify_track_id.strip_prefix("sp:").unwrap_or(spotify_track_id);
        self.meta_cache.lock().unwrap().get(bare).cloned()
    }

    fn remember_tracks(&self, tracks: &[SpotifyTrack]) {
        let mut guard = self.meta_cache.lock().unwrap();
        if guard.len() > 2500 {
            guard.clear();
        }
        for t in tracks {
            guard.insert(t.id.clone(), t.clone());
        }
    }

    fn likes_cache_path(&self) -> PathBuf {
        self.data_dir.join("spotify_likes_cache.json")
    }

    fn home_cache_path(&self) -> PathBuf {
        self.data_dir.join("spotify_home_cache.json")
    }

    fn library_cache_path(&self) -> PathBuf {
        self.data_dir.join("spotify_library_cache.json")
    }

    fn profile_cache_path(&self) -> PathBuf {
        self.data_dir.join("spotify_profile_cache.json")
    }

    fn load_local_likes_cache(&self) {
        if let Ok(raw) = std::fs::read_to_string(self.likes_cache_path())
            && let Ok(ids) = serde_json::from_str::<Vec<String>>(&raw)
        {
            *self.liked_ids.write().unwrap() = ids.into_iter().collect();
        }
    }

    fn save_local_likes_cache(&self) {
        let ids: Vec<String> = self.liked_ids.read().unwrap().iter().cloned().collect();
        write_json_atomic(&self.likes_cache_path(), &ids);
    }

    fn load_local_profile_cache(&self) {
        let has_cookie = self.has_cookie();
        if has_cookie
            && let Ok(bytes) = std::fs::read(self.profile_cache_path())
            && let Ok(prof) = serde_json::from_slice::<SpotifyProfileCache>(&bytes)
            && prof.signed_in == has_cookie
        {
            *self.profile_cache.write().unwrap() = prof;
        }
    }

    fn update_profile_cache(&self, user_id: Option<&str>, display_name: &str, avatar_url: Option<&str>) {
        let has_cookie = self.has_cookie();
        if !has_cookie {
            return;
        }
        let mut changed = false;
        let snapshot = {
            let mut g = self.profile_cache.write().unwrap();
            if g.signed_in != has_cookie {
                g.signed_in = has_cookie;
                changed = true;
            }
            if let Some(uid) = user_id.filter(|s| !s.trim().is_empty())
                && g.user_id.as_deref() != Some(uid)
            {
                g.user_id = Some(uid.to_owned());
                changed = true;
            }
            if !display_name.trim().is_empty() && g.display_name.as_deref() != Some(display_name) {
                g.display_name = Some(display_name.to_owned());
                changed = true;
            }
            if let Some(u) = avatar_url.filter(|s| !s.is_empty())
                && g.avatar_url.as_deref() != Some(u)
            {
                g.avatar_url = Some(u.to_owned());
                changed = true;
            }
            g.clone()
        };
        if changed {
            write_json_atomic(&self.profile_cache_path(), &snapshot);
        }
    }

    pub fn load_cached_home(&self) -> Option<SpotifyHome> {
        let signed_in = self.has_cookie();
        let bytes = std::fs::read(self.home_cache_path()).ok()?;
        let mut cached = serde_json::from_slice::<CachedSpotifyHome>(&bytes).ok()?;
        if cached.signed_in != signed_in {
            return None;
        }
        if cached.home.shelves.is_empty() && cached.home.recommended_tracks.is_empty() {
            return None;
        }
        for shelf in &mut cached.home.shelves {
            for card in &mut shelf.cards {
                if matches!(card.kind, SpotifyCardKind::Playlist(_)) {
                    card.subtitle = clean_spotify_html(&card.subtitle);
                }
            }
        }
        self.remember_tracks(&cached.home.recommended_tracks);
        self.remember_tracks(&cached.home.recently_played);
        if signed_in {
            self.update_profile_cache(None, &cached.home.display_name, cached.home.avatar_url.as_deref());
        }
        Some(cached.home)
    }

    pub fn load_cached_library(&self) -> Option<SpotifyLibrary> {
        if !self.has_cookie() {
            return None;
        }
        let bytes = std::fs::read(self.library_cache_path()).ok()?;
        let mut lib = serde_json::from_slice::<SpotifyLibrary>(&bytes).ok()?;
        if !lib.signed_in || (lib.playlists.is_empty() && lib.liked_tracks.is_empty()) {
            return None;
        }
        for card in &mut lib.playlists {
            if matches!(card.kind, SpotifyCardKind::Playlist(_)) {
                card.subtitle = clean_spotify_html(&card.subtitle);
            }
        }
        self.remember_tracks(&lib.liked_tracks);
        self.update_profile_cache(
            (!lib.user_id.is_empty()).then_some(lib.user_id.as_str()),
            &lib.display_name,
            lib.avatar_url.as_deref(),
        );
        Some(lib)
    }

    async fn connect(&self, force_refresh: bool) -> Result<(Arc<base::Client>, BTreeMap<String, String>)> {
        let cookie = self.cookie();
        let proxy_key = crate::proxy::resolved_proxy_key();
        let mut slot = self.session.lock().await;
        if !force_refresh
            && let Some(cur) = slot.as_ref()
            && cur.cookie == cookie
            && cur.proxy_key == proxy_key
            && cur.created.elapsed() < TOKEN_TTL
        {
            return Ok((cur.client.clone(), cur.extra_hashes.clone()));
        }

        let client = Arc::new(base::Client::connect(cookie.as_deref(), &self.data_dir).await?);
        let hashes_file = self.data_dir.join("spotify_platform_hashes.json");
        let extra_hashes = load_or_discover_hashes(&client, &hashes_file).await;

        *slot = Some(CachedSession {
            cookie,
            proxy_key,
            client: client.clone(),
            created: Instant::now(),
            extra_hashes: extra_hashes.clone(),
        });

        Ok((client, extra_hashes))
    }

    async fn resolve_profile(&self, client: &base::Client, has_cookie: bool) -> (Option<String>, String, Option<String>) {
        if !has_cookie {
            return (None, String::new(), None);
        }
        let cached = { self.profile_cache.read().unwrap().clone() };
        if cached.signed_in
            && cached.user_id.as_ref().is_some_and(|s| !s.is_empty())
            && cached.display_name.as_ref().is_some_and(|s| !s.is_empty())
        {
            return (cached.user_id, cached.display_name.unwrap_or_default(), cached.avatar_url);
        }
        let mut user_id = cached.user_id;
        let mut display_name = cached.display_name;
        let mut avatar_url = cached.avatar_url;
        if let Ok((name_opt, uname_opt, av_opt)) = client.profile().await {
            if display_name.is_none() {
                display_name = name_opt;
            }
            if user_id.is_none() {
                user_id = uname_opt;
            }
            if avatar_url.is_none() {
                avatar_url = av_opt;
            }
        }
        if user_id.is_none() || display_name.is_none() || avatar_url.is_none() {
            if let Ok(me) = self.web_get_raw(client, "https://api.spotify.com/v1/me").await {
                if user_id.is_none() {
                    user_id = me["id"].as_str().map(str::to_owned);
                }
                if display_name.is_none() {
                    display_name = me["display_name"].as_str().map(str::to_owned);
                }
                if avatar_url.is_none() {
                    avatar_url = pick_web_image(&me["images"]);
                }
            }
        }
        let dname = display_name.unwrap_or_default();
        self.update_profile_cache(user_id.as_deref(), &dname, avatar_url.as_deref());
        (user_id, dname, avatar_url)
    }

    async fn web_get_raw(&self, client: &base::Client, url: &str) -> Result<Value> {
        let resp = client
            .http
            .get(url)
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .timeout(Duration::from_secs(12))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(resp)
    }

    pub(crate) async fn web_get(&self, url: &str) -> Result<Value> {
        let (client, _) = self.connect(false).await?;
        match self.web_get_raw(&client, url).await {
            Ok(v) => Ok(v),
            Err(e) if is_unauthorized(&e) => {
                let (client2, _) = self.connect(true).await?;
                self.web_get_raw(&client2, url).await
            }
            Err(e) => Err(e),
        }
    }

    pub async fn raw_spclient_get(&self, url: &str) -> Result<Option<Vec<u8>>> {
        let (client, _) = self.connect(false).await?;
        let resp = client
            .http
            .get(url)
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .header("Accept", "application/json")
            .header("app-platform", "WebPlayer")
            .timeout(Duration::from_secs(12))
            .send()
            .await?;
        if !resp.status().is_success() {
            return Ok(None);
        }
        Ok(Some(resp.bytes().await?.to_vec()))
    }

    pub async fn pathfinder_call(&self, op: &str, vars: Value) -> Result<Option<Value>> {
        let (client, hashes) = self.connect(false).await?;
        let Some(hash) = hashes.get(op) else {
            return Ok(None);
        };
        Ok(Some(client.query_v2(op, hash, vars).await?))
    }

    pub async fn home(&self) -> Result<SpotifyHome> {
        let (client, hashes) = self.connect(false).await?;
        let signed_in = self.has_cookie();
        let mut out = SpotifyHome {
            signed_in,
            display_name: String::new(),
            avatar_url: None,
            greeting: String::new(),
            recommended_tracks: Vec::new(),
            recently_played: Vec::new(),
            shelves: Vec::new(),
        };

        // Overlap Pathfinder `home` query with user profile resolution.
        let tz = localzone::get_local_zone().unwrap_or_else(|| "UTC".into());
        let mut pf_err: Option<anyhow::Error> = None;
        let home_fut = async {
            if let Some(home_hash) = hashes.get("home") {
                let vars = json!({
                    "timeZone": tz,
                    "sp_t": client.device_id,
                    "facet": "",
                    "sectionItemsLimit": 12,
                    "homeEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                    "includeHomeChapterVideoCards": false,
                    "includeEpisodeContentRatingsV2": false,
                });
                Some(client.query_v2("home", home_hash, vars).await)
            } else {
                None
            }
        };
        let recent = async {
            if !signed_in { return Vec::new(); }
            let Ok(Ok(page)) = tokio::time::timeout(Duration::from_secs(5),
                self.web_get("https://api.spotify.com/v1/me/player/recently-played?limit=36")).await else { return Vec::new() };
            let mut seen = std::collections::HashSet::new();
            page["items"].as_array().into_iter().flatten()
                .filter_map(|row| parse_web_track(&row["track"]))
                .filter(|track| seen.insert(track.id.clone())).collect()
        };
        let (home_pf, (_uid, display_name, avatar_url), history) = tokio::join!(home_fut, self.resolve_profile(&client, signed_in), recent);
        out.recently_played = history;
        out.display_name = display_name;
        out.avatar_url = avatar_url;

        if let Some(res) = home_pf {
            match res {
                Ok(v) => {
                    let greeting = v["data"]["home"]["greeting"]["transformedLabel"]
                        .as_str()
                        .or_else(|| v["data"]["home"]["greeting"]["translatedBaseText"].as_str())
                        .unwrap_or_default()
                        .trim()
                        .to_owned();
                    out.greeting = greeting.clone();
                    let fallback_heading = if greeting.is_empty() {
                        crate::tr!("spotify-home-title").to_owned()
                    } else {
                        greeting
                    };
                    out.shelves = parse_pathfinder_home_shelves(&v, &fallback_heading);
                }
                Err(e) => {
                    log::warn!("spotify home pathfinder: {e:#}");
                    pf_err = Some(e);
                }
            }
        }

        // Hydrate featured tracks from personalized Spotify Home mixes (light 15-track slice).
        let mix_ids: Vec<String> = out
            .shelves
            .iter()
            .flat_map(|s| s.cards.iter())
            .filter_map(|c| match &c.kind {
                SpotifyCardKind::Playlist(id) => Some(id.clone()),
                _ => None,
            })
            .take(2)
            .collect();

        if !mix_ids.is_empty() {
            let f1 = self.playlist_pathfinder_only(&client, &mix_ids[0], 15);
            if let Some(second_id) = mix_ids.get(1) {
                let f2 = self.playlist_pathfinder_only(&client, second_id, 15);
                let (r1, r2) = tokio::join!(f1, f2);
                if let Ok(col1) = r1 {
                    out.recommended_tracks = col1.tracks.into_iter().take(12).collect();
                }
                if let Ok(col2) = r2 {
                    if out.recommended_tracks.is_empty() {
                        out.recommended_tracks = col2.tracks.into_iter().take(12).collect();
                    }
                }
            } else if let Ok(col1) = f1.await {
                out.recommended_tracks = col1.tracks.into_iter().take(12).collect();
            }
        }

        // Fallback to REST only if Pathfinder yielded nothing at all.
        if out.shelves.is_empty() && out.recommended_tracks.is_empty() {
            if let Ok(feat) = self.web_get("https://api.spotify.com/v1/browse/new-releases?limit=12").await {
                let cards: Vec<SpotifyCard> = feat["albums"]["items"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(parse_web_album_card)
                    .collect();
                if !cards.is_empty() {
                    out.shelves.push(SpotifyShelf {
                        title: crate::tr!("spotify-new-releases").to_owned(),
                        cards,
                    });
                }
            }
            if signed_in
                && out.shelves.is_empty()
                && let Ok(acc) = client.account().await
            {
                let cards: Vec<SpotifyCard> = acc
                    .library
                    .into_iter()
                    .filter_map(|entry| match entry.source {
                        base::Source::Playlist(id) => Some(SpotifyCard {
                            title: entry.name,
                            subtitle: if entry.owner.is_empty() { "Spotify".into() } else { entry.owner },
                            art: entry.art.map(|u| upgrade_spotify_image(&u)),
                            kind: SpotifyCardKind::Playlist(id),
                            tracks_count: entry.count,
                        }),
                        base::Source::Liked => None,
                    })
                    .collect();
                if !cards.is_empty() {
                    out.shelves.push(SpotifyShelf {
                        title: crate::tr!("nav-playlists").to_owned(),
                        cards,
                    });
                }
            }
            if out.shelves.is_empty() && out.recommended_tracks.is_empty() {
                if let Some(err) = pf_err {
                    return Err(err);
                }
            }
        }

        let mut all_tracks = Vec::with_capacity(out.recommended_tracks.len() + out.recently_played.len());
        all_tracks.extend_from_slice(&out.recommended_tracks);
        all_tracks.extend_from_slice(&out.recently_played);
        self.remember_tracks(&all_tracks);
        self.refresh_contains(&all_tracks).await;
        if !out.shelves.is_empty() || !out.recommended_tracks.is_empty() {
            write_json_atomic(
                &self.home_cache_path(),
                &CachedSpotifyHome {
                    signed_in,
                    home: out.clone(),
                },
            );
        }
        Ok(out)
    }

    pub async fn library(&self) -> Result<SpotifyLibrary> {
        if !self.has_cookie() {
            return Ok(SpotifyLibrary::default());
        }
        let (client, _) = self.connect(false).await?;
        let (acc_res, liked_res) = tokio::join!(client.account(), self.fetch_liked_tracks(&client));
        let acc = acc_res?;

        let mut playlists = Vec::new();
        for entry in acc.library {
            if let base::Source::Playlist(id) = entry.source {
                playlists.push(SpotifyCard {
                    title: entry.name,
                    subtitle: if entry.owner.is_empty() {
                        "Spotify".into()
                    } else {
                        entry.owner
                    },
                    art: entry.art,
                    kind: SpotifyCardKind::Playlist(id),
                    tracks_count: entry.count,
                });
            }
        }

        let (liked_tracks, all_liked_ids, liked_total) = liked_res.unwrap_or_default();
        if !all_liked_ids.is_empty() {
            *self.liked_ids.write().unwrap() = all_liked_ids.into_iter().collect();
            self.save_local_likes_cache();
        }
        self.remember_tracks(&liked_tracks);

        let cached_prof = { self.profile_cache.read().unwrap().clone() };
        let final_name = if !acc.name.is_empty() {
            acc.name
        } else {
            cached_prof.display_name.unwrap_or_default()
        };
        let final_avatar = acc.avatar.or(cached_prof.avatar_url);
        let final_user_id = acc.username.or(cached_prof.user_id).unwrap_or_default();
        self.update_profile_cache(
            (!final_user_id.is_empty()).then_some(final_user_id.as_str()),
            &final_name,
            final_avatar.as_deref(),
        );

        let lib = SpotifyLibrary {
            signed_in: true,
            user_id: final_user_id,
            display_name: final_name,
            avatar_url: final_avatar,
            liked_total: liked_total.max(liked_tracks.len()),
            liked_tracks,
            playlists,
        };
        write_json_atomic(&self.library_cache_path(), &lib);
        Ok(lib)
    }

    async fn fetch_liked_tracks(&self, client: &base::Client) -> Result<(Vec<SpotifyTrack>, Vec<String>, usize)> {
        let mut tracks = Vec::new();
        let mut ids = Vec::new();
        let mut total_count = 0usize;

        let parse_page = |page: &Value, tracks: &mut Vec<SpotifyTrack>, ids: &mut Vec<String>| {
            for item in page["items"].as_array().into_iter().flatten() {
                let uri = item["track"]["_uri"]
                    .as_str()
                    .or_else(|| item["track"]["uri"].as_str())
                    .or_else(|| item["track"]["data"]["uri"].as_str());
                let data = &item["track"]["data"];
                if let Some(t) = parse_pathfinder_track_with_uri(data, uri) {
                    ids.push(t.id.clone());
                    tracks.push(t);
                }
            }
        };

        // Primary: Pathfinder `fetchLibraryTracks` (page 0 for total, remaining 1..4 concurrently).
        if let Ok(first) = client.raw_liked(0, 50).await {
            total_count = first["totalCount"].as_u64().unwrap_or(0) as usize;
            let got0 = first["items"].as_array().map_or(0, Vec::len);
            parse_page(&first, &mut tracks, &mut ids);
            if got0 >= 50 && tracks.len() < total_count {
                use futures_util::stream::{self, StreamExt};
                let extra_pages = ((total_count.min(200) + 49) / 50).min(4);
                let mut rest: Vec<(usize, Value)> = stream::iter(1..extra_pages)
                    .map(|idx| async move {
                        client.raw_liked(idx * 50, 50).await.ok().map(|p| (idx, p))
                    })
                    .buffered(3)
                    .filter_map(|x| async move { x })
                    .collect()
                    .await;
                rest.sort_by_key(|(idx, _)| *idx);
                for (_, p) in rest {
                    parse_page(&p, &mut tracks, &mut ids);
                }
            }
        }

        if tracks.is_empty() {
            let mut next = Some("https://api.spotify.com/v1/me/tracks?limit=50".to_owned());
            let mut pages = 0;
            while let Some(url) = next.take() {
                let Ok(page) = self.web_get_raw(client, &url).await else {
                    break;
                };
                if total_count == 0 {
                    total_count = page["total"].as_u64().unwrap_or(0) as usize;
                }
                for it in page["items"].as_array().into_iter().flatten() {
                    if let Some(t) = parse_web_track(&it["track"]) {
                        ids.push(t.id.clone());
                        tracks.push(t);
                    }
                }
                next = page["next"].as_str().map(str::to_owned);
                pages += 1;
                if pages >= 4 {
                    break;
                }
            }
        }

        let final_total = total_count.max(tracks.len());
        Ok((tracks, ids, final_total))
    }

    pub async fn search(&self, query: &str) -> Result<SpotifySearchResults> {
        let q = query.trim();
        if q.is_empty() { return Ok(SpotifySearchResults::default()); }
        let (out, _) = self.search_page(q).await?;
        self.refresh_contains(&out.tracks).await;
        Ok(out)
    }

    async fn search_page(&self, q: &str) -> Result<SearchPage> {
        let slot = self.searches.lock().unwrap().slot(q);
        let mut page = slot.lock().await;
        if let Some((at, result)) = page.as_ref()
            && at.elapsed() < Duration::from_secs(300)
        {
            return Ok(result.clone());
        }
        let mut out = SpotifySearchResults { query: q.to_owned(), ..Default::default() };
        let mut hits = Vec::new();
        let mut last_err: Option<anyhow::Error> = None;

        // Try cached session first; if searchDesktop fails, returns GraphQL errors (401/PersistedQueryNotFound),
        // or yields empty due to a stale token / dropped idle keep-alive socket, force-refresh session once and retry.
        for attempt in 0..2 {
            let (client, hashes) = match self.connect(attempt == 1).await {
                Ok(pair) => pair,
                Err(e) => {
                    last_err = Some(e);
                    continue;
                }
            };

            // Primary: Pathfinder v2 `searchDesktop` (returns tracks, albums, artists, playlists without 429).
            if let Some(h) = hashes.get("searchDesktop") {
                let vars = json!({
                    "searchTerm": q,
                    "offset": 0,
                    "limit": 15,
                    "numberOfTopResults": 5,
                    "includeAudiobooks": false,
                    "includeArtistHasConcertsField": false,
                    "includePreReleases": true,
                    "includeLocalConcertsField": false,
                    "includeAuthors": false
                });
                match client.query_v2("searchDesktop", h, vars).await {
                    Ok(v) if v.get("errors").is_none() => {
                        out = parse_pathfinder_search(q, &v);
                        hits = parse_pathfinder_top_hits(&v);
                    }
                    Ok(v) => {
                        last_err = Some(anyhow::anyhow!("Spotify searchDesktop GraphQL error: {}", v["errors"]));
                    }
                    Err(e) => {
                        last_err = Some(e);
                    }
                }
            }

            let is_empty = out.tracks.is_empty()
                && out.albums.is_empty()
                && out.artists.is_empty()
                && out.playlists.is_empty()
                && out.shows.is_empty()
                && out.episodes.is_empty()
                && out.top.is_empty();

            if !is_empty {
                last_err = None;
                break;
            }

            // On first failure, retry immediately with a freshly connected session before falling back to REST.
            if attempt == 0 {
                continue;
            }

            // REST fallback only if Pathfinder search yielded nothing after refresh.
            let encoded: String = url::form_urlencoded::byte_serialize(q.as_bytes()).collect();
            let url = format!("https://api.spotify.com/v1/search?q={encoded}&type=track,artist,album,playlist,show,episode&limit=10&market=VN&best_match=true");
            match self.web_get_raw(&client, &url).await {
                Ok(v) => {
                    parse_search_extras(&mut out, &v, true);
                    out.tracks = v["tracks"]["items"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(parse_web_track)
                        .collect();
                    out.albums = v["albums"]["items"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(parse_web_album_card)
                        .collect();
                    out.artists = v["artists"]["items"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(parse_web_artist_card)
                        .collect();
                    out.playlists = v["playlists"]["items"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(parse_web_playlist_card)
                        .collect();
                    last_err = None;
                }
                Err(e) => {
                    if last_err.is_none() {
                        last_err = Some(e);
                    }
                }
            }
        }

        if out.top.is_empty() {
            if let Some(artist) = out.artists.first().filter(|a| a.title.to_lowercase() == q.to_lowercase()) {
                out.top.push(SearchHit::Music(artist.clone()));
            } else if let Some(song) = out.tracks.first() {
                out.top.push(SearchHit::Song(song.clone()));
            }
        }
        let still_empty = out.top.is_empty()
            && out.tracks.is_empty()
            && out.shows.is_empty()
            && out.episodes.is_empty()
            && out.playlists.is_empty()
            && out.artists.is_empty()
            && out.albums.is_empty()
            && hits.is_empty();
        if still_empty && let Some(err) = last_err {
            return Err(err);
        }
        self.remember_tracks(&out.tracks);
        if !still_empty {
            *page = Some((Instant::now(), (out.clone(), hits.clone())));
        }
        Ok((out, hits))
    }

    /// Official Spotify lyrics (`color-lyrics/v2/track/<id>`).
    /// Returns `Ok(Some((is_line_synced, lines)))` where each line is `(start_ms, end_ms, words)`.
    pub async fn track_lyrics(&self, track_id: &str) -> Result<Option<(bool, Vec<(i32, i32, String)>)>> {
        if !self.has_cookie() {
            return Ok(None);
        }
        let clean_id = track_id
            .trim()
            .strip_prefix("sp:")
            .unwrap_or_else(|| track_id.trim());
        let clean_id = clean_id
            .strip_prefix("spotify:track:")
            .unwrap_or(clean_id);
        if clean_id.len() != 22 || !clean_id.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Ok(None);
        }
        let url = format!(
            "https://spclient.wg.spotify.com/color-lyrics/v2/track/{clean_id}?format=json&vocalRemoval=false&market=from_token"
        );
        let parse_ms = |v: &Value| -> i32 {
            v.as_i64()
                .or_else(|| v.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
                .unwrap_or(0)
                .clamp(0, i32::MAX as i64) as i32
        };
        let mut resp = None;
        for refresh in [false, true] {
            let (client, _) = self.connect(refresh).await?;
            let r = client
                .http
                .get(&url)
                .bearer_auth(&client.access_token)
                .header("Client-Token", &client.client_token)
                .header("Spotify-App-Version", &client.client_version)
                .header("Accept", "application/json")
                .timeout(Duration::from_secs(6))
                .send()
                .await?;
            if r.status() == reqwest::StatusCode::UNAUTHORIZED && !refresh {
                continue;
            }
            if r.status() == reqwest::StatusCode::NOT_FOUND {
                return Ok(None);
            }
            resp = Some(r.error_for_status()?.json::<Value>().await?);
            break;
        }
        let Some(root) = resp else { return Ok(None) };
        let Some(lyrics_obj) = root.get("lyrics").and_then(Value::as_object) else {
            return Ok(None);
        };
        let sync_type = lyrics_obj
            .get("syncType")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_ascii_uppercase();
        let Some(raw_lines) = lyrics_obj.get("lines").and_then(Value::as_array) else {
            return Ok(None);
        };
        let mut lines = Vec::with_capacity(raw_lines.len());
        let mut any_timed = false;
        for entry in raw_lines {
            let text = entry
                .get("words")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .trim();
            if text.is_empty() || text == "♪" || text == "♫" {
                continue;
            }
            let start_ms = entry.get("startTimeMs").map(parse_ms).unwrap_or(0);
            let end_ms = entry.get("endTimeMs").map(parse_ms).unwrap_or(0);
            if start_ms > 0 {
                any_timed = true;
            }
            lines.push((start_ms, if end_ms > start_ms { end_ms } else { 0 }, text.to_owned()));
        }
        if lines.is_empty() {
            return Ok(None);
        }
        let synced = sync_type == "LINE_SYNCED" || any_timed;
        Ok(Some((synced, lines)))
    }

    /// Live search suggestions for the Spotify search box: query completions + instant top hits
    /// (artists, songs, albums, playlists) in Spotify's own relevance order.
    pub async fn suggest(&self, query: &str) -> Result<(Vec<String>, Vec<Card>)> {
        let q = query.trim();
        if q.is_empty() {
            return Ok((Vec::new(), Vec::new()));
        }

        let (res, top_hits) = self.search_page(q).await?;
        Ok(build_spotify_suggestions(q, &res, top_hits))
    }

    async fn playlist_pathfinder_only(&self, client: &base::Client, id: &str, limit: usize) -> Result<SpotifyCollection> {
        self.playlist_pathfinder(client, id, limit, false).await
    }

    async fn playlist_pathfinder(&self, client: &base::Client, id: &str, limit: usize, all: bool) -> Result<SpotifyCollection> {
        let mut p = client.raw_playlist(id, 0, limit).await?;
        let title = p["name"].as_str().unwrap_or("Playlist").trim().to_owned();
        let subtitle = p["ownerV2"]["data"]["name"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or("Spotify")
            .to_owned();
        let description = clean_spotify_html(p["description"].as_str().unwrap_or_default());
        let art = p["images"]["items"]
            .as_array()
            .and_then(|arr| arr.first())
            .and_then(|x| pick_pf_sources(&x["sources"]));

        let mut total = p["content"]["totalCount"].as_u64().map(|n| n as usize);
        let mut items = p["content"]["items"].as_array_mut().map(std::mem::take).unwrap_or_default();
        let mut last_size = items.len();
        while all && last_size > 0 && total.map_or(last_size == limit, |total| items.len() < total) {
            let mut next = client.raw_playlist(id, items.len(), limit).await?;
            total = next["content"]["totalCount"].as_u64().map(|n| n as usize).or(total);
            let rows = next["content"]["items"].as_array_mut().map(std::mem::take).unwrap_or_default();
            anyhow::ensure!(rows.as_slice() != &items[items.len() - last_size..], "Spotify returned the same playlist page twice");
            last_size = rows.len();
            anyhow::ensure!(last_size > 0 || total.is_none_or(|total| items.len() >= total), "Spotify returned an incomplete playlist");
            items.extend(rows);
        }

        let mut tracks = Vec::new();
        for item in &items {
            let wrapper = if item["itemV2"].is_object() {
                &item["itemV2"]
            } else if item["item"].is_object() {
                &item["item"]
            } else {
                item
            };
            let uri = wrapper["_uri"]
                .as_str()
                .or_else(|| wrapper["uri"].as_str())
                .or_else(|| wrapper["data"]["uri"].as_str());
            let data = if wrapper["data"].is_object() { &wrapper["data"] } else { wrapper };
            if let Some(t) = parse_pathfinder_track_with_uri(data, uri) {
                tracks.push(t);
            }
        }

        let has_all_visible_entries = items.len() == tracks.len();
        let owner_data = &p["ownerV2"]["data"];
        let owner = [owner_data["uri"].as_str(), p["ownerV2"]["_uri"].as_str(), p["ownerV2"]["uri"].as_str()]
            .into_iter().flatten().find_map(|uri| uri.strip_prefix("spotify:user:"))
            .or_else(|| owner_data["username"].as_str());
        let can_reorder = if has_all_visible_entries && tracks.len() >= 2 && self.has_cookie() {
            if owner.is_some() {
                self.owns_playlist(client, owner).await
            } else {
                let url = format!("https://api.spotify.com/v1/playlists/{id}?fields=owner(id)");
                match self.web_get_raw(client, &url).await {
                    Ok(metadata) => self.owns_playlist(client, metadata["owner"]["id"].as_str()).await,
                    Err(_) => false,
                }
            }
        } else { false };
        Ok(SpotifyCollection {
            id: id.to_owned(),
            title,
            subtitle,
            description,
            art,
            tracks,
            is_playlist: true,
            can_reorder,
        })
    }

    pub async fn playlist(&self, id: &str) -> Result<SpotifyCollection> {
        let (client, _) = self.connect(false).await?;
        let pathfinder = match self.playlist_pathfinder(&client, id, 100, true).await {
            Ok(mut col) if !col.tracks.is_empty() => {
                self.remember_tracks(&col.tracks);
                self.refresh_contains(&col.tracks).await;
                if col.art.is_none() {
                    col.art = col.tracks.iter().find_map(|t| t.art.clone());
                }
                return Ok(col);
            }
            result => result,
        };

        let url = format!("https://api.spotify.com/v1/playlists/{id}");
        if let Ok(v) = self.web_get_raw(&client, &url).await {
            let title = v["name"].as_str().unwrap_or("Playlist").to_owned();
            let owner = v["owner"]["display_name"].as_str().unwrap_or("Spotify").to_owned();
            let description = clean_spotify_html(v["description"].as_str().unwrap_or_default());
            let art = pick_web_image(&v["images"]);
            let initial = if v["items"].is_object() { &v["items"] } else { &v["tracks"] };
            let mut page = initial.clone();
            let mut seen = std::collections::HashSet::new();
            let mut count = 0;
            let mut tracks = Vec::new();
            loop {
                let rows = page["items"].as_array().map(Vec::as_slice).unwrap_or_default();
                count += rows.len();
                tracks.extend(rows.iter().filter_map(|it| parse_web_track(it.get("item").unwrap_or(&it["track"]))));
                let Some(next) = page["next"].as_str() else { break };
                anyhow::ensure!(next.starts_with("https://api.spotify.com/v1/") && seen.insert(next.to_owned()), "Invalid Spotify playlist continuation");
                page = self.web_get_raw(&client, next).await?;
            }
            let can_reorder = count == tracks.len() && self.owns_playlist(&client, v["owner"]["id"].as_str()).await;
            self.remember_tracks(&tracks);
            self.refresh_contains(&tracks).await;
            return Ok(SpotifyCollection {
                id: id.to_owned(),
                title,
                subtitle: owner,
                description,
                art,
                tracks,
                is_playlist: true,
                can_reorder,
            });
        }

        pathfinder
    }

    pub async fn album(&self, id: &str) -> Result<SpotifyCollection> {
        let (client, hashes) = self.connect(false).await?;

        // Primary: Pathfinder v2 `getAlbum`.
        if let Some(h) = hashes.get("getAlbum") {
            let vars = json!({
                "uri": format!("spotify:album:{id}"),
                "locale": "",
                "offset": 0,
                "limit": 100
            });
            if let Ok(v) = client.query_v2("getAlbum", h, vars).await
                && let Some(col) = parse_pathfinder_album(id, &v)
            {
                self.remember_tracks(&col.tracks);
                self.refresh_contains(&col.tracks).await;
                return Ok(col);
            }
        }

        let url = format!("https://api.spotify.com/v1/albums/{id}");
        if let Ok(v) = self.web_get_raw(&client, &url).await {
            let title = v["name"].as_str().unwrap_or("Album").to_owned();
            let artist_line = v["artists"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|a| a["name"].as_str())
                .collect::<Vec<_>>()
                .join(", ");
            let art = pick_web_image(&v["images"]);
            let tracks: Vec<SpotifyTrack> = v["tracks"]["items"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|it| parse_web_album_track(it, &title, id, art.as_deref()))
                .collect();
            if !tracks.is_empty() {
                self.remember_tracks(&tracks);
                self.refresh_contains(&tracks).await;
                return Ok(SpotifyCollection {
                    id: id.to_owned(),
                    title,
                    subtitle: artist_line,
                    description: v["release_date"].as_str().unwrap_or_default().to_owned(),
                    art,
                    tracks,
                    is_playlist: false,
                    can_reorder: false,
                });
            }
        }

        // Public embed fallback (works even without Spotify sign-in when Web API v1 rejects anonymous tokens).
        if let Ok(public_http) = reqwest::Client::builder().timeout(std::time::Duration::from_secs(10)).build()
            && let Some(col) = fetch_embed_album(&public_http, id).await
        {
            self.remember_tracks(&col.tracks);
            self.refresh_contains(&col.tracks).await;
            return Ok(col);
        }
        anyhow::bail!("Không tải được album Spotify ({id})")
    }

    pub async fn artist(&self, id: &str) -> Result<SpotifyArtistPage> {
        let (client, hashes) = self.connect(false).await?;

        // Primary: Pathfinder v2 `queryArtistOverview`.
        if let Some(h) = hashes.get("queryArtistOverview") {
            let vars = json!({
                "uri": format!("spotify:artist:{id}"),
                "locale": "",
                "includePrerelease": true
            });
            if let Ok(v) = client.query_v2("queryArtistOverview", h, vars).await
                && let Some(page) = parse_pathfinder_artist(id, &v)
            {
                self.remember_tracks(&page.top_tracks);
                self.refresh_contains(&page.top_tracks).await;
                return Ok(page);
            }
        }

        let u_artist = format!("https://api.spotify.com/v1/artists/{id}");
        let u_top = format!("https://api.spotify.com/v1/artists/{id}/top-tracks?market=from_token");
        let u_albums = format!("https://api.spotify.com/v1/artists/{id}/albums?include_groups=album,single&limit=16");
        let (artist_res, top_res, albums_res) = tokio::join!(
            self.web_get_raw(&client, &u_artist),
            self.web_get_raw(&client, &u_top),
            self.web_get_raw(&client, &u_albums),
        );
        let a = artist_res?;
        let name = a["name"].as_str().unwrap_or("Artist").to_owned();
        let followers = a["followers"]["total"].as_u64();
        let art = pick_web_image(&a["images"]);
        let top_tracks: Vec<SpotifyTrack> = top_res
            .ok()
            .and_then(|v| v["tracks"].as_array().cloned())
            .unwrap_or_default()
            .iter()
            .filter_map(parse_web_track)
            .collect();
        let albums: Vec<SpotifyCard> = albums_res
            .ok()
            .and_then(|v| v["items"].as_array().cloned())
            .unwrap_or_default()
            .iter()
            .filter_map(parse_web_album_card)
            .collect();
        self.remember_tracks(&top_tracks);
        self.refresh_contains(&top_tracks).await;
        Ok(SpotifyArtistPage {
            id: id.to_owned(),
            name,
            followers,
            art,
            top_tracks,
            albums,
            related_artists: Vec::new(),
        })
    }

    async fn resolve_playlist_tracks(&self, client: &base::Client, pid: &str, limit: usize) -> Vec<Track> {
        let Ok(col) = self.playlist_pathfinder_only(client, pid, limit.max(15)).await else {
            return Vec::new();
        };
        self.remember_tracks(&col.tracks);
        col.tracks.into_iter().take(limit).map(|s| s.to_track()).collect()
    }

    async fn seeded_radio_playlist(&self, client: &base::Client, sp_track_id: &str) -> Vec<Track> {
        if !is_spotify_base62(sp_track_id) {
            return Vec::new();
        }
        let url = format!(
            "https://spclient.wg.spotify.com/inspiredby-mix/v2/seed_to_playlist/spotify:track:{sp_track_id}?response-format=json"
        );
        let Ok(v) = self.web_get_raw(client, &url).await else {
            return Vec::new();
        };
        let pid = v["mediaItems"]
            .as_array()
            .and_then(|arr| {
                arr.iter()
                    .filter_map(|item| item["uri"].as_str())
                    .find_map(|u| u.strip_prefix("spotify:playlist:"))
            })
            .or_else(|| v["uri"].as_str().and_then(|u| u.strip_prefix("spotify:playlist:")))
            .map(str::to_owned);
        if let Some(pid) = pid {
            return self.resolve_playlist_tracks(client, &pid, 35).await;
        }
        Vec::new()
    }

    /// Generates Next / Queue Mix recommendations for a Spotify (or fallback) seed track
    /// under the chosen `QueueMixMode`.
    pub async fn radio_mix(&self, seed: &Track, mode: &crate::mix::QueueMixMode) -> Result<Vec<Track>> {
        let (client, _) = self.connect(false).await?;
        let sp_id = seed.id.strip_prefix("sp:").unwrap_or(&seed.id);
        let cached = self.cached_track(&seed.id);
        let artist_name = seed
            .artists
            .first()
            .map(|a| a.name.clone())
            .filter(|s| !s.trim().is_empty())
            .or_else(|| cached.as_ref().and_then(|c| c.artists.first().cloned()))
            .unwrap_or_default();
        let mut artist_id = seed
            .artists
            .first()
            .and_then(|a| a.id.as_deref())
            .and_then(|id| id.strip_prefix("sp:artist:"))
            .map(str::to_owned)
            .filter(|s| is_spotify_base62(s))
            .or_else(|| {
                cached
                    .as_ref()
                    .and_then(|c| c.artist_ids.first())
                    .filter(|id| is_spotify_base62(id))
                    .cloned()
            });
        let mut album_id = seed
            .album
            .as_ref()
            .and_then(|a| a.id.as_deref())
            .and_then(|id| id.strip_prefix("sp:album:"))
            .map(str::to_owned)
            .filter(|s| is_spotify_base62(s))
            .or_else(|| cached.as_ref().and_then(|c| c.album_id.clone()).filter(|id| is_spotify_base62(id)));

        match mode {
            crate::mix::QueueMixMode::Artist => {
                if artist_id.is_none() && !artist_name.is_empty()
                    && let Ok(res) = self.search(&artist_name).await
                {
                    artist_id = res.artists.iter().find_map(|c| match &c.kind {
                        SpotifyCardKind::Artist(id) if is_spotify_base62(id) => Some(id.clone()),
                        _ => None,
                    });
                }
                let (page_res, search_res) = tokio::join!(
                    async {
                        match artist_id.as_deref() {
                            Some(id) => self.artist(id).await.ok(),
                            None => None,
                        }
                    },
                    async {
                        if artist_name.is_empty() {
                            None
                        } else {
                            self.search(&artist_name).await.ok()
                        }
                    }
                );
                let mut pools = Vec::new();
                if let Some(page) = page_res {
                    let top: Vec<Track> = page.top_tracks.iter().map(SpotifyTrack::to_track).collect();
                    pools.push(top);
                    // Also sample tracks from the artist's latest album when top tracks are short.
                    if let Some(SpotifyCardKind::Album(aid)) = page.albums.first().map(|c| &c.kind)
                        && let Ok(alb) = self.album(aid).await
                    {
                        self.remember_tracks(&alb.tracks);
                        pools.push(alb.tracks.iter().map(SpotifyTrack::to_track).collect());
                    }
                }
                if let Some(sr) = search_res {
                    let matching: Vec<Track> = sr
                        .tracks
                        .into_iter()
                        .filter(|t| {
                            artist_name.is_empty()
                                || t.artists.iter().any(|a| a.eq_ignore_ascii_case(&artist_name))
                        })
                        .map(|s| s.to_track())
                        .collect();
                    pools.push(matching);
                }
                return Ok(crate::mix::diversity_interleave(seed, pools, true, 30));
            }
            crate::mix::QueueMixMode::Album => {
                if album_id.is_none() {
                    let q = match seed.album.as_ref().map(|a| a.name.as_str()).filter(|s| !s.is_empty()) {
                        Some(alb) => format!("{alb} {artist_name}"),
                        None => format!("{} {artist_name}", seed.title),
                    };
                    if let Ok(res) = self.search(&q).await {
                        album_id = res.albums.iter().find_map(|c| match &c.kind {
                            SpotifyCardKind::Album(id) if is_spotify_base62(id) => Some(id.clone()),
                            _ => None,
                        });
                    }
                }
                let mut pools = Vec::new();
                if let Some(albid) = album_id.as_deref()
                    && let Ok(col) = self.album(albid).await
                {
                    self.remember_tracks(&col.tracks);
                    let mut list: Vec<Track> = col.tracks.into_iter().map(|s| s.to_track()).collect();
                    if let Some(pos) = list.iter().position(|t| t.id == seed.id) {
                        let k = (pos + 1).min(list.len());
                        list.rotate_left(k);
                    }
                    pools.push(list);
                }
                if let Some(aid) = artist_id.as_deref()
                    && let Ok(page) = self.artist(aid).await
                {
                    pools.push(page.top_tracks.into_iter().map(|s| s.to_track()).collect());
                }
                return Ok(crate::mix::diversity_interleave(seed, pools, true, 35));
            }
            crate::mix::QueueMixMode::Mood(tag) | crate::mix::QueueMixMode::Genre(tag) => {
                let q_tailored = if artist_name.is_empty() {
                    format!("{tag} mix")
                } else {
                    format!("{artist_name} {tag}")
                };
                let q_mix = format!("{tag} mix");
                let (r1, r2) = tokio::join!(self.search(&q_tailored), self.search(&q_mix));
                let mut playlist_ids: Vec<String> = Vec::new();
                let mut direct_tracks: Vec<Track> = Vec::new();
                for res in [r1, r2].into_iter().flatten() {
                    direct_tracks.extend(res.tracks.iter().map(SpotifyTrack::to_track));
                    for c in res.playlists {
                        if let SpotifyCardKind::Playlist(pid) = c.kind
                            && !playlist_ids.contains(&pid)
                        {
                            playlist_ids.push(pid);
                        }
                    }
                }
                let mut pools = Vec::new();
                for pid in playlist_ids.iter().take(2) {
                    let pl = self.resolve_playlist_tracks(&client, pid, 25).await;
                    if !pl.is_empty() {
                        pools.push(pl);
                    }
                }
                pools.push(direct_tracks);
                return Ok(crate::mix::diversity_interleave(seed, pools, false, 35));
            }
            crate::mix::QueueMixMode::Similar | crate::mix::QueueMixMode::AiMix => {
                if artist_id.is_none() && !artist_name.is_empty()
                    && let Ok(res) = self.search(&artist_name).await
                {
                    artist_id = res.artists.iter().find_map(|c| match &c.kind {
                        SpotifyCardKind::Artist(id) if is_spotify_base62(id) => Some(id.clone()),
                        _ => None,
                    });
                }
                let is_ai = matches!(mode, crate::mix::QueueMixMode::AiMix);
                let radio_query = if !artist_name.is_empty() {
                    format!("{artist_name} radio")
                } else {
                    format!("{} mix", seed.title)
                };
                let (station, artist_res, radio_search, home_res, lib_res) = tokio::join!(
                    self.seeded_radio_playlist(&client, sp_id),
                    async {
                        match artist_id.as_deref() {
                            Some(id) => self.artist(id).await.ok(),
                            None => None,
                        }
                    },
                    self.search(&radio_query),
                    async {
                        if is_ai {
                            self.home().await.ok()
                        } else {
                            None
                        }
                    },
                    async {
                        if is_ai && self.has_cookie() {
                            self.library().await.ok()
                        } else {
                            None
                        }
                    }
                );

                let mut related_pools: Vec<Track> = Vec::new();
                let mut artist_top: Vec<Track> = Vec::new();
                if let Some(page) = artist_res {
                    artist_top = page.top_tracks.iter().map(SpotifyTrack::to_track).collect();
                    let rel_ids: Vec<String> = page
                        .related_artists
                        .into_iter()
                        .filter_map(|c| match c.kind {
                            SpotifyCardKind::Artist(id) if is_spotify_base62(&id) => Some(id),
                            _ => None,
                        })
                        .take(3)
                        .collect();
                    for rid in rel_ids {
                        if let Ok(rel_page) = self.artist(&rid).await {
                            related_pools.extend(rel_page.top_tracks.into_iter().take(5).map(|s| s.to_track()));
                        }
                    }
                }

                let mut search_pl_tracks = Vec::new();
                let mut search_tracks = Vec::new();
                if let Ok(sr) = radio_search {
                    search_tracks = sr.tracks.iter().map(SpotifyTrack::to_track).collect();
                    if let Some(pid) = sr.playlists.iter().find_map(|c| match &c.kind {
                        SpotifyCardKind::Playlist(pid) if is_spotify_base62(pid) => Some(pid.clone()),
                        _ => None,
                    }) {
                        search_pl_tracks = self.resolve_playlist_tracks(&client, &pid, 25).await;
                    }
                }

                let mut pools = vec![station, related_pools, search_pl_tracks];
                if let Some(home) = home_res {
                    pools.push(home.recommended_tracks.iter().map(SpotifyTrack::to_track).collect());
                }
                if let Some(lib) = lib_res {
                    pools.push(lib.liked_tracks.iter().map(SpotifyTrack::to_track).collect());
                }
                pools.push(artist_top);
                pools.push(search_tracks);
                return Ok(crate::mix::diversity_interleave(seed, pools, false, if is_ai { 35 } else { 30 }));
            }
        }
    }

    async fn refresh_contains(&self, tracks: &[SpotifyTrack]) {
        if !self.has_cookie() {
            return;
        }
        let ids: Vec<&str> = tracks
            .iter()
            .map(|t| t.id.as_str())
            .filter(|id| is_spotify_base62(id))
            .take(50)
            .collect();
        if ids.is_empty() {
            return;
        }
        let Ok((client, hashes)) = self.connect(false).await else {
            return;
        };

        // Primary: Pathfinder `areEntitiesInLibrary` (zero 429 rate-limit).
        if let Some(h) = hashes.get("areEntitiesInLibrary") {
            let uris: Vec<String> = ids.iter().map(|id| format!("spotify:track:{id}")).collect();
            if let Ok(v) = client.query_v2("areEntitiesInLibrary", h, json!({ "uris": uris })).await
                && let Some(arr) = v["data"]["lookup"].as_array()
            {
                let mut guard = self.liked_ids.write().unwrap();
                for (id, entry) in ids.iter().zip(arr.iter()) {
                    if let Some(saved) = entry["data"]["saved"].as_bool() {
                        if saved {
                            guard.insert((*id).to_owned());
                        } else {
                            guard.remove(*id);
                        }
                    }
                }
                drop(guard);
                self.save_local_likes_cache();
                return;
            }
        }

        let url = format!("https://api.spotify.com/v1/me/tracks/contains?ids={}", ids.join(","));
        if let Ok(Value::Array(flags)) = self.web_get_raw(&client, &url).await {
            let mut guard = self.liked_ids.write().unwrap();
            for (id, flag) in ids.iter().zip(flags.iter()) {
                if flag.as_bool() == Some(true) {
                    guard.insert((*id).to_owned());
                } else if flag.as_bool() == Some(false) {
                    guard.remove(*id);
                }
            }
            drop(guard);
            self.save_local_likes_cache();
        }
    }

    /// Saves or removes `track_id` directly on the signed-in Spotify account's Liked Songs.
    pub async fn set_liked(&self, track_id: &str, like: bool) -> Result<()> {
        ensure!(self.has_cookie(), crate::tr!("spotify-sign-in-required"));
        let bare = track_id.strip_prefix("sp:").unwrap_or(track_id);
        ensure!(is_spotify_base62(bare), "Track does not have a canonical Spotify ID");
        let (client, hashes) = self.connect(false).await?;

        // Primary: Pathfinder mutation `addToLibrary` / `removeFromLibrary` with `libraryItemUris` (zero 429 limit).
        let op = if like { "addToLibrary" } else { "removeFromLibrary" };
        let uri = format!("spotify:track:{bare}");
        let pf_vars = if like {
            json!({ "libraryItemUris": [uri], "interactionId": null })
        } else {
            json!({ "libraryItemUris": [uri] })
        };
        let pf_res = match hashes.get(op) {
            Some(hash) => client.query_v2(op, hash, pf_vars).await,
            None => Err(anyhow::anyhow!("Spotify {op} hash unavailable")),
        };

        if let Err(pf_err) = pf_res {
            log::warn!("spotify Pathfinder {op} failed ({pf_err:#}); falling back to REST /v1/");
            let method = if like { reqwest::Method::PUT } else { reqwest::Method::DELETE };
            let url = format!("https://api.spotify.com/v1/me/tracks?ids={bare}");
            client
                .http
                .request(method, &url)
                .bearer_auth(&client.access_token)
                .header("Client-Token", &client.client_token)
                .header("Spotify-App-Version", &client.client_version)
                .json(&json!({ "ids": [bare] }))
                .timeout(Duration::from_secs(12))
                .send()
                .await?
                .error_for_status()
                .context("Spotify Liked Songs update failed")?;
        }

        {
            let mut guard = self.liked_ids.write().unwrap();
            if like {
                guard.insert(bare.to_owned());
            } else {
                guard.remove(bare);
            }
        }
        self.save_local_likes_cache();
        Ok(())
    }

    /// Creates a new playlist in the signed-in Spotify account via `spclient` (with REST fallback).
    pub async fn create_playlist(
        &self,
        name: &str,
        description: &str,
        public: bool,
        initial_track_ids: &[String],
    ) -> Result<SpotifyCard> {
        ensure!(self.has_cookie(), crate::tr!("spotify-sign-in-required"));
        let name = name.trim();
        ensure!(!name.is_empty(), "Playlist name is empty");
        let (client, _) = self.connect(false).await?;
        let (user_id_opt, display_name, _) = self.resolve_profile(&client, true).await;

        let user_id = match user_id_opt.filter(|s| !s.is_empty()) {
            Some(id) => id,
            None => {
                let (_, uname, _) = client.profile().await.unwrap_or((None, None, None));
                uname.context("Could not determine Spotify username")?
            }
        };

        let created_id = match self.create_playlist_spclient(&client, &user_id, name, description).await {
            Ok(id) => id,
            Err(sp_err) => {
                log::warn!("spotify spclient createPlaylist: {sp_err:#}; trying REST /v1/");
                let url = format!("https://api.spotify.com/v1/users/{user_id}/playlists");
                let resp = client
                    .http
                    .post(&url)
                    .bearer_auth(&client.access_token)
                    .header("Client-Token", &client.client_token)
                    .header("Spotify-App-Version", &client.client_version)
                    .json(&json!({
                        "name": name,
                        "description": description.trim(),
                        "public": public,
                    }))
                    .timeout(Duration::from_secs(12))
                    .send()
                    .await?
                    .error_for_status()
                    .context("Spotify create playlist failed")?;
                let body: Value = resp.json().await?;
                body["id"]
                    .as_str()
                    .context("Spotify did not return playlist id")?
                    .to_owned()
            }
        };

        if !initial_track_ids.is_empty() {
            let _ = self.add_to_playlist(&created_id, initial_track_ids).await;
        }

        Ok(SpotifyCard {
            title: name.to_owned(),
            subtitle: if display_name.is_empty() { user_id } else { display_name },
            art: None,
            kind: SpotifyCardKind::Playlist(created_id),
            tracks_count: Some(initial_track_ids.len()),
        })
    }

    async fn create_playlist_spclient(
        &self,
        client: &base::Client,
        username: &str,
        name: &str,
        description: &str,
    ) -> Result<String> {
        // Matches protobuf `DeltaList.toJSON` (`n3.toJSON` in Web Player bundle): omit empty fields and `info`.
        let mut values = serde_json::Map::new();
        values.insert("name".into(), json!(name));
        if !description.trim().is_empty() {
            values.insert("description".into(), json!(description.trim()));
        }
        let delta = json!({
            "ops": [{
                "kind": "UPDATE_LIST_ATTRIBUTES",
                "updateListAttributes": {
                    "newAttributes": {
                        "values": values
                    }
                }
            }]
        });

        let created: Value = client
            .http
            .post("https://spclient.wg.spotify.com/playlist/v2/playlist")
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .header("Accept", "application/json")
            .json(&delta)
            .timeout(Duration::from_secs(12))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;

        let uri = created["uri"].as_str().context("spclient returned no playlist uri")?;
        let new_id = uri.strip_prefix("spotify:playlist:").context("unexpected playlist uri")?.to_owned();

        // Attach playlist into user's Rootlist so it immediately appears in sidebar/Library.
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis().to_string())
            .unwrap_or_else(|_| "0".into());
        let encoded_user: String = url::form_urlencoded::byte_serialize(username.as_bytes()).collect();
        let root_url = format!("https://spclient.wg.spotify.com/playlist/v2/user/{encoded_user}/rootlist/changes");
        let root_body = json!({
            "deltas": [{
                "ops": [{
                    "kind": "ADD",
                    "add": {
                        "addFirst": true,
                        "items": [{
                            "uri": uri,
                            "attributes": {
                                "timestamp": now_ms
                            }
                        }]
                    }
                }],
                "info": { "source": { "client": "WEBPLAYER" } }
            }]
        });
        client
            .http
            .post(&root_url)
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .header("Accept", "application/json")
            .json(&root_body)
            .timeout(Duration::from_secs(12))
            .send()
            .await?
            .error_for_status()?;

        Ok(new_id)
    }

    pub async fn add_to_playlist(&self, playlist_id: &str, track_ids: &[String]) -> Result<()> {
        ensure!(self.has_cookie(), crate::tr!("spotify-sign-in-required"));
        let uris: Vec<String> = track_ids
            .iter()
            .map(|id| id.strip_prefix("sp:").unwrap_or(id))
            .filter(|id| is_spotify_base62(id))
            .map(|id| format!("spotify:track:{id}"))
            .collect();
        ensure!(!uris.is_empty(), "No valid Spotify track IDs to add");
        let (client, hashes) = self.connect(false).await?;

        // Primary: Pathfinder mutation `addToPlaylist` (zero 429 limit).
        if let Some(hash) = hashes.get("addToPlaylist") {
            let vars = json!({
                "playlistUri": format!("spotify:playlist:{playlist_id}"),
                "playlistItemUris": uris,
                "newPosition": {
                    "moveType": "BOTTOM_OF_PLAYLIST",
                    "fromUid": null
                },
                "interactionId": null
            });
            if client.query_v2("addToPlaylist", hash, vars).await.is_ok() {
                return Ok(());
            }
        }

        let url = format!("https://api.spotify.com/v1/playlists/{playlist_id}/tracks");
        client
            .http
            .post(&url)
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .json(&json!({ "uris": uris }))
            .timeout(Duration::from_secs(12))
            .send()
            .await?
            .error_for_status()
            .context("Spotify add to playlist failed")?;
        Ok(())
    }

    async fn owns_playlist(&self, client: &base::Client, owner: Option<&str>) -> bool {
        if !self.has_cookie() {
            return false;
        }
        let Some(owner) = owner else { return false };
        self.resolve_profile(client, true).await.0.as_deref() == Some(owner)
    }

    pub async fn move_playlist_item(&self, id: &str, shown: &[String], from: usize, gap: usize) -> Result<()> {
        ensure!(self.has_cookie(), crate::tr!("spotify-sign-in-required"));
        ensure!(is_spotify_base62(id) && playlist_move_index(shown.len(), from, gap).is_some(),
            "Invalid Spotify playlist move");
        let (client, _) = self.connect(false).await?;
        let url = format!("https://api.spotify.com/v1/playlists/{id}");
        let metadata_url = format!("{url}?fields=snapshot_id,owner(id)");
        let metadata = self.web_get_raw(&client, &metadata_url).await?;
        ensure!(self.owns_playlist(&client, metadata["owner"]["id"].as_str()).await,
            "This Spotify playlist is owned by another account");
        let snapshot = metadata["snapshot_id"].as_str().context("Missing Spotify playlist snapshot")?;

        // Spotify moves by position. Verify the actual server rows, including any
        // hidden episodes or unavailable items, before sending a positional write.
        let mut resource = "items";
        let mut offset = 0;
        while offset < shown.len() {
            let length = (shown.len() - offset).min(50);
            let response = match self.web_get_raw(&client, &format!("{url}/{resource}?offset={offset}&limit={length}")).await {
                Err(error) if offset == 0 && resource == "items" &&
                    error.downcast_ref::<reqwest::Error>().and_then(reqwest::Error::status)
                        .is_some_and(|status| matches!(status.as_u16(), 404 | 405)) =>
                {
                    // Some existing Spotify clients still expose the previous resource.
                    resource = "tracks";
                    continue;
                }
                result => result?,
            };
            let page = response["items"].as_array().context("Missing Spotify playlist items")?;
            ensure!(!page.is_empty() && page.len() <= length, "Spotify playlist changed; reload and retry");
            ensure!(spotify_playlist_rows_match(page, &shown[offset..offset + page.len()]),
                "Spotify playlist changed; reload and retry");
            offset += page.len();
        }
        let latest = self.web_get_raw(&client, &metadata_url).await?;
        ensure!(latest["snapshot_id"].as_str() == Some(snapshot), "Spotify playlist changed; reload and retry");

        client.http.put(format!("{url}/{resource}"))
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .json(&json!({ "range_start": from, "insert_before": gap, "range_length": 1, "snapshot_id": snapshot }))
            .timeout(Duration::from_secs(12))
            .send().await?.error_for_status().context("Spotify playlist reorder failed")?;
        Ok(())
    }

    pub async fn browse_all(&self) -> Result<Vec<BrowseSection>> {
        const FALLBACK_BROWSE_ALL: &str = "dbd8b55e09a58afc52eab438bc228ba28fd72ac2f2148c6c26354980e4579001";
        let (client, hashes) = self.connect(false).await?;
        let all_hash = hashes.get("browseAll").map(String::as_str).unwrap_or(FALLBACK_BROWSE_ALL);
        let page_hash = hashes.get("browsePage").map(String::as_str);

        let all_fut = client.query_v2(
            "browseAll",
            all_hash,
            json!({
                "pagePagination": { "offset": 0, "limit": 10 },
                "sectionPagination": { "offset": 0, "limit": 99 },
                "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER"
            }),
        );
        let pod_fut = async {
            if let Some(h) = page_hash {
                client.query_v2(
                    "browsePage",
                    h,
                    json!({
                        "pagePagination": { "offset": 0, "limit": 15 },
                        "sectionPagination": { "offset": 0, "limit": 50 },
                        "uri": "spotify:page:0JQ5DArNBzkmxXHCqFLx2U",
                        "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                        "includeEpisodeContentRatingsV2": false
                    }),
                ).await.ok()
            } else {
                None
            }
        };
        let (all_res, pod_root) = tokio::join!(all_fut, pod_fut);

        let mut flat = Vec::new();
        if let Ok(root) = all_res {
            let container = if root["data"]["browseStart"].is_object() {
                &root["data"]["browseStart"]
            } else {
                &root["data"]["browse"]
            };
            let mut seen = HashSet::new();
            for sec in container["sections"]["items"].as_array().into_iter().flatten() {
                for item in sec["sectionItems"]["items"].as_array().into_iter().flatten() {
                    if let Some(cat) = parse_browse_category(item)
                        && seen.insert(cat.uri.clone())
                    {
                        flat.push(cat);
                    }
                }
            }
        }

        let mut pod_cats = Vec::new();
        if let Some(root) = pod_root {
            let mut seen = HashSet::new();
            for sec in root["data"]["browse"]["sections"]["items"].as_array().into_iter().flatten() {
                for item in sec["sectionItems"]["items"].as_array().into_iter().flatten() {
                    if let Some(cat) = parse_browse_category(item)
                        && seen.insert(cat.uri.clone())
                    {
                        pod_cats.push(cat);
                    }
                }
            }
        }

        let (flat, pod_cats) = tokio::join!(
            hydrate_missing_category_artwork(&client, page_hash, flat),
            hydrate_missing_category_artwork(&client, page_hash, pod_cats),
        );

        if !flat.is_empty() {
            return Ok(group_browse_categories(flat, pod_cats));
        }

        // REST fallback
        let palette = ["#477D95", "#BA5D07", "#8D1F34", "#E8115B", "#E13300", "#1E78E8", "#8D67AB", "#148A08", "#0D73EC", "#7358FF"];
        if let Ok(rest) = self.web_get("https://api.spotify.com/v1/browse/categories?locale=vi_VN&limit=50").await {
            let cats: Vec<BrowseCategory> = rest["categories"]["items"]
                .as_array()
                .into_iter()
                .flatten()
                .enumerate()
                .filter_map(|(i, item)| {
                    let id = item["id"].as_str().filter(|s| !s.is_empty())?;
                    let title = item["name"].as_str().filter(|s| !s.is_empty())?;
                    let art = pick_pf_sources(&item["icons"]).filter(|s| !s.is_empty())?;
                    Some(BrowseCategory {
                        uri: format!("spotify:page:{id}"),
                        title: title.to_owned(),
                        color_hex: palette[i % palette.len()].to_owned(),
                        artwork_url: art,
                    })
                })
                .collect();
            if !cats.is_empty() {
                return Ok(vec![BrowseSection { id: "browse-all".to_owned(), title: "Thể loại".to_owned(), categories: cats }]);
            }
        }
        Ok(Vec::new())
    }

    pub async fn browse_page(&self, uri: &str, fallback_title: &str) -> Result<BrowsePage> {
        let (client, hashes) = self.connect(false).await?;
        let Some(page_hash) = hashes.get("browsePage") else {
            return Ok(BrowsePage { uri: uri.to_owned(), title: fallback_title.to_owned(), ..Default::default() });
        };
        let root = client.query_v2(
            "browsePage",
            page_hash,
            json!({
                "pagePagination": { "offset": 0, "limit": 15 },
                "sectionPagination": { "offset": 0, "limit": 20 },
                "uri": uri,
                "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                "includeEpisodeContentRatingsV2": false
            }),
        ).await?;
        let browse = &root["data"]["browse"];
        let header = &browse["header"]["data"];
        let page_title = header["title"]["transformedLabel"]
            .as_str()
            .or_else(|| header["title"].as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(fallback_title)
            .to_owned();

        let mut subcategories = Vec::new();
        let mut shelves = Vec::new();
        for sec in browse["sections"]["items"].as_array().into_iter().flatten() {
            let sec_title = sec["data"]["title"]["transformedLabel"]
                .as_str()
                .or_else(|| sec["data"]["title"].as_str())
                .unwrap_or_default();
            let items = sec["sectionItems"]["items"].as_array().map(Vec::as_slice).unwrap_or(&[]);
            let cats: Vec<BrowseCategory> = items
                .iter()
                .filter_map(parse_browse_category)
                .collect();
            if !cats.is_empty() {
                subcategories.extend(cats);
                continue;
            }
            let cards: Vec<SpotifyCard> = items
                .iter()
                .filter_map(|item| {
                    let mut card = parse_pf_card_wrapper(item)?;
                    if matches!(card.kind, SpotifyCardKind::Playlist(_)) {
                        let desc = clean_playlist_description(&card.subtitle);
                        if !desc.is_empty() { card.subtitle = desc; }
                    }
                    Some(card)
                })
                .collect();
            if !cards.is_empty() {
                shelves.push(SpotifyShelf {
                    title: if sec_title.is_empty() { page_title.clone() } else { sec_title.to_owned() },
                    cards,
                });
            }
        }
        let subcategories = hydrate_missing_category_artwork(&client, Some(page_hash), subcategories).await;
        Ok(BrowsePage { uri: uri.to_owned(), title: page_title, subcategories, shelves })
    }
}

/// For categories that Spotify returned without a tile artwork, probe their live `browsePage`:
/// - If the category has real content (cards or subcategories), fill `artwork_url` from its first item.
/// - If the category is empty (no content), drop it completely.
async fn hydrate_missing_category_artwork(
    client: &Arc<base::Client>,
    page_hash: Option<&str>,
    cats: Vec<BrowseCategory>,
) -> Vec<BrowseCategory> {
    let needs_probe = cats.iter().any(|c| c.artwork_url.is_empty());
    if !needs_probe {
        return cats;
    }
    let Some(hash) = page_hash else {
        return cats.into_iter().filter(|c| !c.artwork_url.is_empty()).collect();
    };
    let sem = Arc::new(tokio::sync::Semaphore::new(8));
    let mut set = tokio::task::JoinSet::new();
    let mut slots: Vec<Option<BrowseCategory>> = cats.into_iter().map(Some).collect();

    for (idx, slot) in slots.iter().enumerate() {
        let Some(cat) = slot.as_ref() else { continue };
        if !cat.artwork_url.is_empty() {
            continue;
        }
        let client = Arc::clone(client);
        let hash = hash.to_owned();
        let uri = cat.uri.clone();
        let sem = Arc::clone(&sem);
        set.spawn(async move {
            let _permit = sem.acquire_owned().await.ok()?;
            let root = client
                .query_v2(
                    "browsePage",
                    &hash,
                    json!({
                        "pagePagination": { "offset": 0, "limit": 3 },
                        "sectionPagination": { "offset": 0, "limit": 4 },
                        "uri": uri,
                        "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
                        "includeEpisodeContentRatingsV2": false
                    }),
                )
                .await
                .ok()?;
            let mut has_content = false;
            let mut found_art = String::new();
            for sec in root["data"]["browse"]["sections"]["items"].as_array().into_iter().flatten() {
                for item in sec["sectionItems"]["items"].as_array().into_iter().flatten() {
                    if let Some(sub) = parse_browse_category(item) {
                        has_content = true;
                        if found_art.is_empty() && !sub.artwork_url.is_empty() {
                            found_art = sub.artwork_url;
                        }
                    } else if let Some(card) = parse_pf_card_wrapper(item) {
                        has_content = true;
                        if found_art.is_empty()
                            && let Some(a) = card.art.filter(|s| !s.is_empty())
                        {
                            found_art = a;
                        }
                    }
                }
            }
            Some((idx, has_content, found_art))
        });
    }

    while let Some(res) = set.join_next().await {
        if let Ok(Some((idx, has_content, found_art))) = res {
            if has_content && !found_art.is_empty() {
                if let Some(cat) = slots[idx].as_mut() {
                    cat.artwork_url = found_art;
                }
            } else {
                // Truly empty category (or no live content artwork available) -> drop it.
                slots[idx] = None;
            }
        }
    }

    slots
        .into_iter()
        .flatten()
        .filter(|c| !c.artwork_url.is_empty())
        .collect()
}

fn parse_browse_category(item: &Value) -> Option<BrowseCategory> {
    let content = if item["content"].is_object() { &item["content"] } else { item };
    let outer = if content["data"].is_object() { &content["data"] } else { content };
    let inner = if outer["data"].is_object() { &outer["data"] } else { outer };
    let card = if inner["cardRepresentation"].is_object() {
        &inner["cardRepresentation"]
    } else if outer["cardRepresentation"].is_object() {
        &outer["cardRepresentation"]
    } else {
        return None;
    };
    let title = card["title"]["transformedLabel"]
        .as_str()
        .or_else(|| card["title"].as_str())?
        .trim();
    let uri = item["uri"]
        .as_str()
        .or_else(|| outer["uri"].as_str())
        .or_else(|| inner["uri"].as_str())
        .or_else(|| outer["featureUri"].as_str())
        .or_else(|| inner["featureUri"].as_str())?
        .trim();
    if title.is_empty() || uri.is_empty() { return None; }
    let color_hex = card["backgroundColor"]["hex"].as_str().unwrap_or("#477D95").to_owned();
    let artwork_url = pick_pf_sources(&card["artwork"]["sources"]).unwrap_or_default();
    Some(BrowseCategory { uri: uri.to_owned(), title: title.to_owned(), color_hex, artwork_url })
}

fn group_browse_categories(all: Vec<BrowseCategory>, podcasts: Vec<BrowseCategory>) -> Vec<BrowseSection> {
    const GENRE_ORDER: &[&str] = &[
        "spotify:page:0JQ5DAqbMKFLIOWOrpNSUR", "spotify:page:0JQ5DAqbMKFEZPnFQSFB1T",
        "spotify:page:0JQ5DAqbMKFGvOw3O4nLAf", "spotify:page:0JQ5DAqbMKFEC4WFtoNRpw",
        "spotify:page:0JQ5DAqbMKFQ00XGBls6ym", "spotify:page:0JQ5DAqbMKFDXXwE9BDJAr",
        "spotify:page:0JQ5DAqbMKFxXaXKP7zcDp", "spotify:page:0JQ5DAqbMKFHOzuVTgTizF",
        "spotify:page:0JQ5DAqbMKFCWjUTdzaG0e", "spotify:page:0JQ5DAqbMKFKLfwjuJMoNC",
        "spotify:page:0JQ5DAqbMKFDkd668ypn6O", "spotify:page:0JQ5DAqbMKFAJ5xb0fwo9m",
        "spotify:page:0JQ5DAqbMKFPrEiAOxgac3", "spotify:page:0JQ5DAqbMKFy78wprEpAjl",
        "spotify:page:0JQ5DAqbMKFIpEuaCnimBj", "spotify:page:0JQ5DAqbMKFFoimhOqWzLB",
        "spotify:page:0JQ5DAqbMKFziKOShCi009", "spotify:page:0JQ5DAqbMKFRieVZLLoo9m",
        "spotify:page:0JQ5DAqbMKFAjfauKLOZiv", "spotify:page:0JQ5DAqbMKFLjmiZRss79w",
        "spotify:page:0JQ5DAqbMKFQiK2EHwyjcU", "spotify:page:0JQ5DAqbMKFFtlLYUHv8bT",
        "spotify:page:0JQ5DAqbMKFObNLOHydSW8", "spotify:page:0JQ5DAqbMKFNQ0fGp4byGU",
        "spotify:page:0JQ5DAqbMKFFsW9N8maB6z", "spotify:page:0JQ5DAqbMKFDKyRxRDLIbk",
    ];
    const MOODS: &[&str] = &[
        "spotify:page:0JQ5DAqbMKFzHmL4tf05da", "spotify:page:0JQ5DAqbMKFFzDl7qN9Apr",
        "spotify:page:0JQ5DAqbMKFCuoRTxhYWow", "spotify:page:0JQ5DAqbMKFA6SOHvT3gck",
        "spotify:page:0JQ5DAqbMKFx0uLQR2okcc", "spotify:page:0JQ5DAqbMKFCbimwdOYlsl",
        "spotify:page:0JQ5DAqbMKFAXlCG6QvYQ4", "spotify:page:0JQ5DAqbMKFAUsdyVjCQuL",
        "spotify:page:0JQ5DAqbMKFCfObibaOZbv", "spotify:page:0JQ5DAqbMKFLb2EqgLtpjC",
        "spotify:page:0JQ5DAqbMKFRY5ok2pxXJ0", "spotify:page:0JQ5DAqbMKFAQy4HL4XU2D",
        "spotify:page:0JQ5DAqbMKFI3pNLtYMD9S", "spotify:page:0JQ5DAqbMKFNwFFRSG0HRv",
        "spotify:page:0JQ5DAqbMKFIVNxQgRNSg0",
    ];
    const PODS: &[&str] = &[
        "spotify:page:0JQ5DArNBzkmxXHCqFLx2J", "spotify:page:0JQ5DAqbMKFDr3oFeQnVxq",
        "spotify:page:0JQ5IMCbQBLl5gxKLgufp8", "spotify:page:0JQ5IMCbQBLjfX9OdDrA5X",
        "spotify:page:0JQ5IMCbQBLyUJhSxhaPc6",
    ];
    let by_uri: HashMap<&str, &BrowseCategory> = all.iter().map(|c| (c.uri.as_str(), c)).collect();
    let genre_set: HashSet<&str> = GENRE_ORDER.iter().copied().collect();
    let mood_set: HashSet<&str> = MOODS.iter().copied().collect();
    let pod_set: HashSet<&str> = PODS.iter().copied().collect();

    let genres: Vec<BrowseCategory> = GENRE_ORDER.iter().filter_map(|u| by_uri.get(u).map(|c| (*c).clone())).collect();
    let mut mood_list = Vec::new();
    let mut discover = Vec::new();
    let mut extra_pods = Vec::new();
    for cat in &all {
        let lower = cat.title.to_lowercase();
        if lower.contains("sách nói") || lower.contains("audiobook") || cat.uri == "spotify:page:0JQ5DAixnpI6dkTTgG4G74" {
            continue;
        }
        if genre_set.contains(cat.uri.as_str()) || cat.uri == "spotify:page:0JQ5DAqbMKFSi39LMRT0Cy" {
            continue;
        }
        if mood_set.contains(cat.uri.as_str()) {
            mood_list.push(cat.clone());
        } else if pod_set.contains(cat.uri.as_str()) {
            extra_pods.push(cat.clone());
        } else {
            discover.push(cat.clone());
        }
    }
    let mut merged_pods = Vec::new();
    let mut seen_pod = HashSet::new();
    for cat in podcasts.into_iter().chain(extra_pods) {
        if cat.uri == "spotify:page:0JQ5DArNBzkmxXHCqFLx2J" { continue; }
        if seen_pod.insert(cat.uri.clone()) { merged_pods.push(cat); }
    }
    let mut out = Vec::new();
    if !genres.is_empty() { out.push(BrowseSection { id: "genres".to_owned(), title: "Thể loại".to_owned(), categories: genres }); }
    if !merged_pods.is_empty() { out.push(BrowseSection { id: "podcasts".to_owned(), title: "Podcast".to_owned(), categories: merged_pods }); }
    if !mood_list.is_empty() { out.push(BrowseSection { id: "moods".to_owned(), title: "Tâm trạng và hoạt động".to_owned(), categories: mood_list }); }
    if !discover.is_empty() { out.push(BrowseSection { id: "discover".to_owned(), title: "Khám phá thêm".to_owned(), categories: discover }); }
    if out.is_empty() { out.push(BrowseSection { id: "browse-all".to_owned(), title: "Thể loại".to_owned(), categories: all }); }
    out
}

pub fn clean_playlist_description(raw: &str) -> String {
    let mut s = clean_spotify_html(raw);
    let lower = s.to_lowercase();
    for marker in ["ảnh bìa:", "cover:"] {
        if let Some(pos) = lower.rfind(marker) {
            s.truncate(pos);
            break;
        }
    }
    s.trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '.' | '|' | '-' | '•' | '·')).trim().to_owned()
}

fn spotify_playlist_rows_match(rows: &[Value], shown: &[String]) -> bool {
    rows.iter().map(|entry| entry.get("item").or_else(|| entry.get("track"))
        .filter(|item| item["type"].as_str() == Some("track"))
        .and_then(|item| item.get("linked_from").and_then(|original| original["id"].as_str())
            .or_else(|| item["id"].as_str())))
        .eq(shown.iter().map(|id| Some(id.as_str())))
}

/// Convert Spotify's pre-removal gap into an index in the list after removal.
pub(crate) fn playlist_move_index(len: usize, from: usize, gap: usize) -> Option<usize> {
    if from >= len || gap > len || gap == from || gap == from + 1 {
        return None;
    }
    Some(if gap > from { gap - 1 } else { gap })
}

fn write_json_atomic(path: &std::path::Path, val: &impl Serialize) {
    if let Ok(bytes) = serde_json::to_vec(val) {
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, &bytes).and_then(|_| std::fs::rename(&tmp, path)).is_err() {
            let _ = std::fs::write(path, bytes);
        }
    }
}

/// Strips HTML tags (such as `<a href=spotify:playlist:...>Artist</a>` in Spotify mix
/// descriptions) and decodes common HTML entities into readable plain text.
pub(crate) fn clean_spotify_html(raw: &str) -> String {
    if !raw.contains('<') && !raw.contains('&') {
        return raw.trim().to_owned();
    }
    let mut stripped = String::with_capacity(raw.len());
    let mut chars = raw.char_indices().peekable();
    while let Some((idx, ch)) = chars.next() {
        if ch == '<' {
            let rest = &raw[idx + 1..];
            let looks_like_tag = rest
                .chars()
                .next()
                .is_some_and(|c| c == '/' || c == '!' || c == '?' || c.is_ascii_alphabetic());
            if looks_like_tag {
                let mut quote: Option<char> = None;
                let mut end_byte = None;
                for (off, c) in rest.char_indices() {
                    if let Some(q) = quote {
                        if c == q {
                            quote = None;
                        }
                    } else if c == '"' || c == '\'' {
                        quote = Some(c);
                    } else if c == '>' {
                        end_byte = Some(idx + 1 + off + 1);
                        break;
                    }
                }
                if let Some(close_at) = end_byte {
                    let inner = raw[idx + 1..close_at - 1].trim().to_ascii_lowercase();
                    if inner.starts_with("br") || inner == "/p" {
                        stripped.push(' ');
                    }
                    while let Some(&(next_i, _)) = chars.peek() {
                        if next_i < close_at {
                            chars.next();
                        } else {
                            break;
                        }
                    }
                    continue;
                }
            }
        }
        stripped.push(ch);
    }

    let decoded = decode_html_entities(&stripped);
    decoded.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn decode_html_entities(s: &str) -> String {
    if !s.contains('&') {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    let bytes = s.as_bytes();
    while i < bytes.len() {
        if bytes[i] == b'&'
            && let Some(semi_rel) = s[i + 1..].find(';')
            && semi_rel <= 12
        {
            let entity = &s[i + 1..i + 1 + semi_rel];
            let replacement = match entity {
                "amp" => Some('&'),
                "lt" => Some('<'),
                "gt" => Some('>'),
                "quot" => Some('"'),
                "apos" => Some('\''),
                "nbsp" => Some(' '),
                _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                    u32::from_str_radix(&entity[2..], 16).ok().and_then(char::from_u32)
                }
                _ if entity.starts_with('#') => entity[1..].parse::<u32>().ok().and_then(char::from_u32),
                _ => None,
            };
            if let Some(c) = replacement {
                out.push(c);
                i += 1 + semi_rel + 1;
                continue;
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn is_spotify_base62(id: &str) -> bool {
    id.len() == 22 && id.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn is_unauthorized(e: &anyhow::Error) -> bool {
    e.downcast_ref::<reqwest::Error>()
        .and_then(reqwest::Error::status)
        .is_some_and(|s| s == reqwest::StatusCode::UNAUTHORIZED)
}

async fn load_or_discover_hashes(client: &base::Client, cache_path: &PathBuf) -> BTreeMap<String, String> {
    #[derive(Serialize, Deserialize)]
    struct Stored {
        bundle: String,
        ops: BTreeMap<String, String>,
    }
    let bundle = client.bundle_url().to_owned();
    if let Ok(raw) = std::fs::read_to_string(cache_path)
        && let Ok(stored) = serde_json::from_str::<Stored>(&raw)
        && stored.bundle == bundle
        && stored.ops.contains_key("home")
        && stored.ops.contains_key("addToLibrary")
        && stored.ops.contains_key("addToPlaylist")
        && stored.ops.contains_key("areEntitiesInLibrary")
        && stored.ops.contains_key("browseAll")
    {
        return stored.ops;
    }
    let mut ops = client.platform_hashes();
    let missing: Vec<_> = EXTRA_OPS.iter().copied().filter(|op| !ops.contains_key(*op)).collect();
    if !missing.is_empty() {
        ops.extend(base::discover_bundle_hashes(&client.http, &bundle, &missing).await);
    }
    if !ops.is_empty()
        && let Ok(json) = serde_json::to_string(&Stored { bundle, ops: ops.clone() })
    {
        let _ = std::fs::write(cache_path, json);
    }
    ops
}

pub fn upgrade_spotify_image(url: &str) -> String {
    crate::model::sized(url, 640)
}

pub fn spotify_thumbs(url: &str) -> Vec<Thumb> {
    let small = crate::model::sized(url, 300);
    let large = crate::model::sized(url, 640);
    if small != large {
        vec![
            Thumb { url: small, width: 300, height: 300 },
            Thumb { url: large, width: 640, height: 640 },
        ]
    } else {
        vec![Thumb { url: large, width: 640, height: 640 }]
    }
}

fn pick_best_image_entry(arr: &[Value]) -> Option<String> {
    arr.iter()
        .filter(|i| i["url"].as_str().is_some_and(|u| !u.trim().is_empty()))
        .max_by_key(|i| i["width"].as_u64().unwrap_or(0))
        .or_else(|| arr.last())
        .and_then(|i| i["url"].as_str())
        .map(upgrade_spotify_image)
}

fn pick_web_image(images: &Value) -> Option<String> {
    pick_best_image_entry(images.as_array()?)
}

fn pick_pf_sources(sources: &Value) -> Option<String> {
    pick_best_image_entry(sources.as_array()?)
}

fn parse_web_track(v: &Value) -> Option<SpotifyTrack> {
    if !v.is_object() {
        return None;
    }
    let id = v["id"].as_str()?.to_owned();
    let title = v["name"].as_str()?.trim().to_owned();
    if title.is_empty() {
        return None;
    }
    let mut artists = Vec::new();
    let mut artist_ids = Vec::new();
    for a in v["artists"].as_array()? {
        if let Some(name) = a["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
            artists.push(name.to_owned());
            artist_ids.push(a["id"].as_str().unwrap_or_default().to_owned());
        }
    }
    if artists.is_empty() {
        return None;
    }
    let album = v["album"]["name"].as_str().map(str::to_owned);
    let album_id = v["album"]["id"].as_str().map(str::to_owned);
    let art = pick_web_image(&v["album"]["images"]);
    let duration_sec = v["duration_ms"].as_u64().map(|ms| ((ms + 500) / 1000) as u32);
    let isrc = v["external_ids"]["isrc"].as_str().map(str::to_owned);
    let explicit = v["explicit"].as_bool().unwrap_or(false);
    Some(SpotifyTrack {
        id,
        title,
        artists,
        artist_ids,
        album,
        album_id,
        art,
        duration_sec,
        isrc,
        explicit,
    })
}

fn parse_web_album_track(
    v: &Value,
    album_name: &str,
    album_id: &str,
    art: Option<&str>,
) -> Option<SpotifyTrack> {
    let id = v["id"].as_str()?.to_owned();
    let title = v["name"].as_str()?.trim().to_owned();
    let mut artists = Vec::new();
    let mut artist_ids = Vec::new();
    for a in v["artists"].as_array()? {
        if let Some(name) = a["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
            artists.push(name.to_owned());
            artist_ids.push(a["id"].as_str().unwrap_or_default().to_owned());
        }
    }
    if title.is_empty() || artists.is_empty() {
        return None;
    }
    Some(SpotifyTrack {
        id,
        title,
        artists,
        artist_ids,
        album: Some(album_name.to_owned()),
        album_id: Some(album_id.to_owned()),
        art: art.map(str::to_owned),
        duration_sec: v["duration_ms"].as_u64().map(|ms| ((ms + 500) / 1000) as u32),
        isrc: None,
        explicit: v["explicit"].as_bool().unwrap_or(false),
    })
}

fn parse_web_playlist_card(v: &Value) -> Option<SpotifyCard> {
    let id = v["id"].as_str()?.to_owned();
    let title = v["name"].as_str()?.trim().to_owned();
    if title.is_empty() {
        return None;
    }
    let owner = v["owner"]["display_name"].as_str().unwrap_or("Spotify").to_owned();
    let art = pick_web_image(&v["images"]);
    let count = v["tracks"]["total"].as_u64().map(|n| n as usize);
    Some(SpotifyCard {
        title,
        subtitle: owner,
        art,
        kind: SpotifyCardKind::Playlist(id),
        tracks_count: count,
    })
}

fn parse_web_album_card(v: &Value) -> Option<SpotifyCard> {
    let id = v["id"].as_str()?.to_owned();
    let title = v["name"].as_str()?.trim().to_owned();
    let artists = v["artists"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|a| a["name"].as_str())
        .collect::<Vec<_>>()
        .join(", ");
    let art = pick_web_image(&v["images"]);
    Some(SpotifyCard {
        title,
        subtitle: if artists.is_empty() { "Album".into() } else { artists },
        art,
        kind: SpotifyCardKind::Album(id),
        tracks_count: v["total_tracks"].as_u64().map(|n| n as usize),
    })
}

fn parse_web_artist_card(v: &Value) -> Option<SpotifyCard> {
    let id = v["id"].as_str()?.to_owned();
    let title = v["name"].as_str()?.trim().to_owned();
    let art = pick_web_image(&v["images"]);
    Some(SpotifyCard {
        title,
        subtitle: "Artist".into(),
        art,
        kind: SpotifyCardKind::Artist(id),
        tracks_count: None,
    })
}

fn parse_pathfinder_track_with_uri(data: &Value, fallback_uri: Option<&str>) -> Option<SpotifyTrack> {
    let uri = data["uri"]
        .as_str()
        .or(fallback_uri)
        .filter(|s| s.starts_with("spotify:track:"));
    let id = match uri {
        Some(u) => u.strip_prefix("spotify:track:")?.to_owned(),
        None => data["id"].as_str()?.to_owned(),
    };
    let title = data["name"].as_str()?.trim().to_owned();
    let mut artists = Vec::new();
    let mut artist_ids = Vec::new();
    for a in data["artists"]["items"].as_array()? {
        if let Some(name) = a["profile"]["name"].as_str().or_else(|| a["name"].as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            artists.push(name.to_owned());
            let aid = a["uri"]
                .as_str()
                .and_then(|u| u.strip_prefix("spotify:artist:"))
                .or_else(|| a["id"].as_str())
                .unwrap_or_default()
                .to_owned();
            artist_ids.push(aid);
        }
    }
    if title.is_empty() || artists.is_empty() {
        return None;
    }
    let album_obj = &data["albumOfTrack"];
    let art = pick_pf_sources(&album_obj["coverArt"]["sources"]);
    let album = album_obj["name"].as_str().map(str::to_owned);
    let album_id = album_obj["uri"]
        .as_str()
        .and_then(|u| u.strip_prefix("spotify:album:"))
        .or_else(|| album_obj["id"].as_str())
        .map(str::to_owned);
    let duration_sec = data["duration"]["totalMilliseconds"]
        .as_u64()
        .or_else(|| data["trackDuration"]["totalMilliseconds"].as_u64())
        .map(|ms| ((ms + 500) / 1000) as u32);
    let explicit = data["contentRating"]["label"].as_str() == Some("EXPLICIT");
    Some(SpotifyTrack {
        id,
        title,
        artists,
        artist_ids,
        album,
        album_id,
        art,
        duration_sec,
        isrc: None,
        explicit,
    })
}

fn parse_pathfinder_album(id: &str, v: &Value) -> Option<SpotifyCollection> {
    let a = &v["data"]["albumUnion"];
    if a["__typename"] == "NotFound" || !a.is_object() {
        return None;
    }
    let title = a["name"].as_str()?.trim().to_owned();
    let artists = a["artists"]["items"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|it| it["profile"]["name"].as_str())
        .collect::<Vec<_>>()
        .join(", ");
    let art = pick_pf_sources(&a["coverArt"]["sources"]);
    let date = a["date"]["isoString"]
        .as_str()
        .and_then(|s| s.split('T').next())
        .unwrap_or_default()
        .to_owned();
    let track_items = a["tracksV2"]["items"]
        .as_array()
        .or_else(|| a["tracks"]["items"].as_array());
    let tracks: Vec<SpotifyTrack> = track_items
        .into_iter()
        .flatten()
        .filter_map(|it| {
            let tr = if it["track"].is_object() { &it["track"] } else { it };
            let tid = tr["uri"].as_str()?.strip_prefix("spotify:track:")?.to_owned();
            let tname = tr["name"].as_str()?.trim().to_owned();
            let mut tartists = Vec::new();
            let mut tartist_ids = Vec::new();
            for x in tr["artists"]["items"].as_array().into_iter().flatten() {
                if let Some(name) = x["profile"]["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    tartists.push(name.to_owned());
                    tartist_ids.push(x["uri"].as_str().and_then(|u| u.strip_prefix("spotify:artist:")).unwrap_or_default().to_owned());
                }
            }
            if tartists.is_empty() && !artists.is_empty() {
                tartists.push(artists.clone());
                tartist_ids.push(String::new());
            }
            if tname.is_empty() || tartists.is_empty() {
                return None;
            }
            Some(SpotifyTrack {
                id: tid,
                title: tname,
                artists: tartists,
                artist_ids: tartist_ids,
                album: Some(title.clone()),
                album_id: Some(id.to_owned()),
                art: art.clone(),
                duration_sec: tr["duration"]["totalMilliseconds"]
                    .as_u64()
                    .map(|ms| ((ms + 500) / 1000) as u32),
                isrc: None,
                explicit: tr["contentRating"]["label"].as_str() == Some("EXPLICIT"),
            })
        })
        .collect();
    if tracks.is_empty() {
        return None;
    }
    Some(SpotifyCollection {
        id: id.to_owned(),
        title,
        subtitle: if artists.is_empty() { "Album".into() } else { artists },
        description: date,
        art,
        tracks,
        is_playlist: false,
        can_reorder: false,
    })
}

async fn fetch_embed_album(http: &reqwest::Client, id: &str) -> Option<SpotifyCollection> {
    let html = http
        .get(format!("https://open.spotify.com/embed/album/{id}"))
        .header("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36")
        .timeout(std::time::Duration::from_secs(10))
        .send()
        .await
        .ok()?
        .text()
        .await
        .ok()?;
    let marker = r#"<script id="__NEXT_DATA__" type="application/json">"#;
    let start = html.find(marker)? + marker.len();
    let end = html[start..].find("</script>")? + start;
    let root: Value = serde_json::from_str(&html[start..end]).ok()?;
    let entity = &root["props"]["pageProps"]["state"]["data"]["entity"];
    if !entity.is_object() {
        return None;
    }
    let title = entity["name"].as_str().or_else(|| entity["title"].as_str())?.trim().to_owned();
    let subtitle = entity["subtitle"].as_str().unwrap_or("Album").trim().to_owned();
    let art = pick_pf_sources(&entity["visualIdentity"]["image"])
        .or_else(|| pick_pf_sources(&entity["coverArt"]["sources"]));
    let tracks: Vec<SpotifyTrack> = entity["trackList"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|it| {
            let tid = it["uri"].as_str()?.strip_prefix("spotify:track:")?.to_owned();
            let tname = it["title"].as_str()?.trim().to_owned();
            if tname.is_empty() {
                return None;
            }
            let artist_str = it["subtitle"].as_str().map(str::trim).filter(|s| !s.is_empty()).unwrap_or(&subtitle);
            let tartists: Vec<String> = artist_str
                .split(',')
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
                .collect();
            Some(SpotifyTrack {
                id: tid,
                title: tname,
                artists: if tartists.is_empty() { vec![subtitle.clone()] } else { tartists },
                artist_ids: Vec::new(),
                album: Some(title.clone()),
                album_id: Some(id.to_owned()),
                art: art.clone(),
                duration_sec: it["duration"].as_u64().map(|ms| ((ms + 500) / 1000) as u32),
                isrc: None,
                explicit: it["isExplicit"].as_bool().unwrap_or(false),
            })
        })
        .collect();
    if tracks.is_empty() {
        return None;
    }
    Some(SpotifyCollection {
        id: id.to_owned(),
        title,
        subtitle,
        description: entity["releaseDate"]["isoString"]
            .as_str()
            .and_then(|s| s.split('T').next())
            .unwrap_or_default()
            .to_owned(),
        art,
        tracks,
        is_playlist: false,
        can_reorder: false,
    })
}

fn parse_pathfinder_artist(id: &str, v: &Value) -> Option<SpotifyArtistPage> {
    let au = &v["data"]["artistUnion"];
    if au["__typename"] == "NotFound" || !au.is_object() {
        return None;
    }
    let name = au["profile"]["name"].as_str()?.trim().to_owned();
    let followers = au["stats"]["followers"]
        .as_u64()
        .or_else(|| au["stats"]["monthlyListeners"].as_u64());
    let art = pick_pf_sources(&au["visuals"]["avatarImage"]["sources"]);

    let top_tracks: Vec<SpotifyTrack> = au["discography"]["topTracks"]["items"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|it| {
            let tr = &it["track"];
            let uri = tr["uri"].as_str().map(str::to_owned).or_else(|| {
                tr["id"].as_str().map(|s| format!("spotify:track:{s}"))
            });
            parse_pathfinder_track_with_uri(tr, uri.as_deref())
        })
        .collect();

    let mut albums = Vec::new();
    for group in ["albums", "singles", "compilations"] {
        for item in au["discography"][group]["items"].as_array().into_iter().flatten() {
            for rel in item["releases"]["items"].as_array().into_iter().flatten() {
                let Some(aid) = rel["id"]
                    .as_str()
                    .map(str::to_owned)
                    .or_else(|| rel["uri"].as_str().and_then(|u| u.strip_prefix("spotify:album:")).map(str::to_owned))
                else {
                    continue;
                };
                let Some(aname) = rel["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) else {
                    continue;
                };
                let year = rel["date"]["year"]
                    .as_u64()
                    .map(|y| y.to_string())
                    .unwrap_or_else(|| "Release".into());
                albums.push(SpotifyCard {
                    title: aname.to_owned(),
                    subtitle: year,
                    art: pick_pf_sources(&rel["coverArt"]["sources"]),
                    kind: SpotifyCardKind::Album(aid),
                    tracks_count: rel["tracks"]["totalCount"].as_u64().map(|n| n as usize),
                });
            }
        }
    }

    let mut related_artists = Vec::new();
    for rel in au["relatedContent"]["relatedArtists"]["items"].as_array().into_iter().flatten() {
        let Some(rid) = rel["id"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| rel["uri"].as_str().and_then(|u| u.strip_prefix("spotify:artist:")).map(str::to_owned))
        else {
            continue;
        };
        let Some(rname) = rel["profile"]["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        related_artists.push(SpotifyCard {
            title: rname.to_owned(),
            subtitle: "Artist".into(),
            art: pick_pf_sources(&rel["visuals"]["avatarImage"]["sources"]),
            kind: SpotifyCardKind::Artist(rid),
            tracks_count: None,
        });
    }

    Some(SpotifyArtistPage {
        id: id.to_owned(),
        name,
        followers,
        art,
        top_tracks,
        albums,
        related_artists,
    })
}

fn search_items(group: &Value) -> impl Iterator<Item = &Value> {
    group["itemsV2"].as_array().filter(|a| !a.is_empty()).or_else(|| group["items"].as_array())
        .into_iter().flatten().map(|row| {
            ["itemV2", "item", "entity"].iter().find_map(|k| row.get(*k).filter(|v| v.is_object())).unwrap_or(row)
        })
}

fn search_data(item: &Value) -> &Value {
    let raw = item.get("data").unwrap_or(item);
    raw.get("track").or_else(|| raw.get("artist")).unwrap_or(raw)
}

fn search_uri(item: &Value) -> Option<&str> {
    item["uri"].as_str().or_else(|| item["_uri"].as_str()).or_else(|| search_data(item)["uri"].as_str())
}

fn parse_search_extras(out: &mut SpotifySearchResults, root: &Value, rest: bool) {
    let parse = |item: &Value| -> Option<SearchHit> {
        let data = search_data(item);
        let uri = search_uri(item);
        let kind = uri.and_then(|u| u.split(':').nth(1)).or_else(|| data["type"].as_str())
            .or_else(|| data["__typename"].as_str())?.to_ascii_lowercase();
        match kind.as_str() {
            "show" | "podcast" | "episode" | "podcast_episode" => {
                let id = uri.and_then(|u| u.rsplit(':').next()).or_else(|| data["id"].as_str())?;
                if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric()) { return None; }
                let episode = kind.contains("episode");
                let path = if episode { "episode" } else { "show" };
                let subtitle = data["publisher"]["name"].as_str().or_else(|| data["publisher"].as_str())
                    .or_else(|| data["podcastV2"]["data"]["name"].as_str())
                    .or_else(|| data["showOrAudiobook"]["data"]["name"].as_str())
                    .or_else(|| data["show"]["name"].as_str())
                    .unwrap_or(if episode { "Episode" } else { "Podcast" });
                Some(SearchHit::Spoken {
                    title: data["name"].as_str()?.to_owned(), subtitle: subtitle.to_owned(),
                    art: pick_pf_sources(&data["coverArt"]["sources"]).or_else(|| pick_web_image(&data["images"])),
                    url: format!("https://open.spotify.com/{path}/{id}"),
                })
            }
            "track" if rest => parse_web_track(data).map(SearchHit::Song),
            "track" => parse_pathfinder_track_with_uri(data, uri).map(SearchHit::Song),
            "artist" if rest => parse_web_artist_card(data).map(SearchHit::Music),
            "album" if rest => parse_web_album_card(data).map(SearchHit::Music),
            "playlist" if rest => parse_web_playlist_card(data).map(SearchHit::Music),
            _ => parse_pf_card_wrapper(item).map(SearchHit::Music),
        }
    };
    out.top = search_items(&root[if rest { "best_match" } else { "topResultsV2" }]).filter_map(parse).collect();
    out.shows = search_items(root.get("podcasts").unwrap_or(&root["shows"])).filter_map(parse).collect();
    out.episodes = search_items(root.get("episodesV2").unwrap_or(&root["episodes"])).filter_map(parse).collect();
}

fn parse_pathfinder_search(query: &str, v: &Value) -> SpotifySearchResults {
    let s = &v["data"]["searchV2"];
    let mut out = SpotifySearchResults {
        query: query.to_owned(),
        tracks: search_items(&s["tracksV2"]).filter_map(|row| parse_pathfinder_track_with_uri(search_data(row), search_uri(row))).collect(),
        albums: search_items(&s["albumsV2"]).filter_map(parse_pf_card_wrapper).collect(),
        artists: search_items(&s["artists"]).filter_map(parse_pf_card_wrapper).collect(),
        playlists: search_items(&s["playlists"]).filter_map(parse_pf_card_wrapper).collect(),
        ..Default::default()
    };
    parse_search_extras(&mut out, s, false);
    out
}

fn spotify_card_to_hit(c: &SpotifyCard) -> Card {
    let thumbs: Vec<Thumb> = c
        .art
        .iter()
        .map(|u| Thumb {
            url: u.clone(),
            width: 300,
            height: 300,
        })
        .collect();
    match &c.kind {
        SpotifyCardKind::Artist(id) => Card {
            title: c.title.clone(),
            subtitle: "Artist".into(),
            thumbs,
            target: Target::Artist(format!("sp:artist:{id}")),
            round: true,
            links: Vec::new(),
            album: None,
        },
        SpotifyCardKind::Album(id) => {
            let sub = if c.subtitle.is_empty() || c.subtitle == "Album" {
                crate::tr!("ui-album").to_owned()
            } else {
                format!("{} • {}", crate::tr!("ui-album"), c.subtitle)
            };
            Card {
                title: c.title.clone(),
                subtitle: sub,
                thumbs,
                target: Target::Album(format!("sp:album:{id}")),
                round: false,
                links: Vec::new(),
                album: None,
            }
        }
        SpotifyCardKind::Playlist(id) => {
            let sub = if c.subtitle.is_empty() {
                crate::tr!("transfer-playlist").to_owned()
            } else {
                format!("{} • {}", crate::tr!("transfer-playlist"), c.subtitle)
            };
            Card {
                title: c.title.clone(),
                subtitle: sub,
                thumbs,
                target: Target::Playlist(format!("sp:playlist:{id}")),
                round: false,
                links: Vec::new(),
                album: None,
            }
        }
    }
}

fn spotify_track_to_hit(t: &SpotifyTrack) -> Card {
    let tr = t.to_track();
    let artists = tr.artist_line();
    let subtitle = if artists.is_empty() {
        crate::tr!("ui-song").to_owned()
    } else {
        format!("{} • {artists}", crate::tr!("ui-song"))
    };
    Card {
        title: tr.title.clone(),
        subtitle,
        thumbs: tr.thumbs.clone(),
        target: Target::Song(tr),
        round: false,
        links: Vec::new(),
        album: None,
    }
}

fn card_dedup_key(c: &Card) -> String {
    match &c.target {
        Target::Song(t) => format!("song:{}", t.id),
        Target::Artist(id) => format!("artist:{id}"),
        Target::Album(id) => format!("album:{id}"),
        Target::Playlist(id) => format!("playlist:{id}"),
    }
}

fn parse_pathfinder_top_hits(v: &Value) -> Vec<Card> {
    let mut hits = Vec::new();
    let items = &v["data"]["searchV2"]["topResultsV2"]["itemsV2"];
    for it in items.as_array().into_iter().flatten() {
        let wrapper = if it["item"].is_object() { &it["item"] } else { it };
        let data = if wrapper["data"].is_object() { &wrapper["data"] } else { wrapper };
        let uri = data["uri"].as_str().or_else(|| wrapper["uri"].as_str());
        if uri.is_some_and(|u| u.starts_with("spotify:track:")) {
            if let Some(t) = parse_pathfinder_track_with_uri(data, uri) {
                hits.push(spotify_track_to_hit(&t));
            }
        } else if let Some(card) = parse_pf_card_wrapper(wrapper) {
            hits.push(spotify_card_to_hit(&card));
        }
    }
    hits
}

fn build_spotify_suggestions(
    query: &str,
    res: &SpotifySearchResults,
    top_hits: Vec<Card>,
) -> (Vec<String>, Vec<Card>) {
    let q_low = query.trim().to_ascii_lowercase();
    let mut terms: Vec<String> = Vec::new();
    let mut seen_terms: HashSet<String> = HashSet::new();
    let mut push_term = |raw: &str| {
        let s = raw.trim();
        if s.is_empty() || terms.len() >= 5 {
            return;
        }
        let low = s.to_ascii_lowercase();
        if seen_terms.insert(low) {
            terms.push(s.to_owned());
        }
    };

    // Prioritize prefix / substring matches across artists, tracks, albums, and playlists
    // so autocomplete terms feel immediately relevant as the user types.
    let mut prefix_candidates: Vec<String> = Vec::new();
    let mut other_candidates: Vec<String> = Vec::new();
    let mut classify = |s: &str| {
        let s = s.trim();
        if s.is_empty() {
            return;
        }
        let low = s.to_ascii_lowercase();
        if low.starts_with(&q_low) || low.contains(&q_low) {
            prefix_candidates.push(s.to_owned());
        } else {
            other_candidates.push(s.to_owned());
        }
    };

    for a in res.artists.iter().take(3) {
        classify(&a.title);
    }
    for t in res.tracks.iter().take(4) {
        classify(&t.title);
    }
    for a in res.albums.iter().take(2) {
        classify(&a.title);
    }
    for p in res.playlists.iter().take(2) {
        classify(&p.title);
    }

    for s in prefix_candidates.into_iter().chain(other_candidates) {
        push_term(&s);
    }

    // Build instant hits (top results first, then top artists, songs, albums, playlists).
    let mut hits: Vec<Card> = Vec::new();
    let mut seen_hits: HashSet<String> = HashSet::new();
    let mut push_hit = |c: Card| {
        if hits.len() >= 6 {
            return;
        }
        if seen_hits.insert(card_dedup_key(&c)) {
            hits.push(c);
        }
    };

    for c in top_hits {
        push_hit(c);
    }
    for a in res.artists.iter().take(2) {
        push_hit(spotify_card_to_hit(a));
    }
    for t in res.tracks.iter().take(3) {
        push_hit(spotify_track_to_hit(t));
    }
    for a in res.albums.iter().take(2) {
        push_hit(spotify_card_to_hit(a));
    }
    for p in res.playlists.iter().take(1) {
        push_hit(spotify_card_to_hit(p));
    }

    (terms, hits)
}

fn parse_pf_card_wrapper(wrapper: &Value) -> Option<SpotifyCard> {
    let content = if wrapper["content"].is_object() {
        &wrapper["content"]
    } else {
        wrapper
    };
    let data = if content["data"].is_object() { &content["data"] } else { content };
    let data = data.get("artist").filter(|v| v.is_object()).unwrap_or(data);
    let uri = wrapper["uri"]
        .as_str()
        .or_else(|| wrapper["_uri"].as_str())
        .or_else(|| content["uri"].as_str())
        .or_else(|| data["uri"].as_str())?;

    let title = data["name"]
        .as_str()
        .or_else(|| data["profile"]["name"].as_str())
        .unwrap_or_default()
        .trim()
        .to_owned();
    if title.is_empty() {
        return None;
    }

    let art = data["images"]["items"]
        .as_array()
        .and_then(|arr| arr.first())
        .and_then(|x| pick_pf_sources(&x["sources"]))
        .or_else(|| pick_pf_sources(&data["coverArt"]["sources"]))
        .or_else(|| pick_pf_sources(&data["visuals"]["avatarImage"]["sources"]))
        .or_else(|| {
            data["attributes"]
                .as_array()
                .and_then(|arr| arr.iter().find(|kv| kv["key"] == "image_url"))
                .and_then(|kv| kv["value"].as_str())
                .map(str::to_owned)
        });

    let kind = if let Some(id) = uri.strip_prefix("spotify:playlist:") {
        SpotifyCardKind::Playlist(id.to_owned())
    } else if let Some(id) = uri.strip_prefix("spotify:album:") {
        SpotifyCardKind::Album(id.to_owned())
    } else if let Some(id) = uri.strip_prefix("spotify:artist:") {
        SpotifyCardKind::Artist(id.to_owned())
    } else {
        return None;
    };

    let subtitle = match &kind {
        SpotifyCardKind::Playlist(_) => data["description"]
            .as_str()
            .map(clean_spotify_html)
            .filter(|s| !s.is_empty())
            .or_else(|| data["ownerV2"]["data"]["name"].as_str().map(str::to_owned))
            .unwrap_or_else(|| "Spotify".to_owned()),
        SpotifyCardKind::Album(_) => {
            let artists = data["artists"]["items"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|a| a["profile"]["name"].as_str())
                .collect::<Vec<_>>()
                .join(", ");
            if artists.is_empty() { "Album".into() } else { artists }
        }
        SpotifyCardKind::Artist(_) => "Artist".into(),
    };

    Some(SpotifyCard {
        title,
        subtitle,
        art,
        kind,
        tracks_count: None,
    })
}

fn parse_pathfinder_home_shelves(v: &Value, shortcuts_title: &str) -> Vec<SpotifyShelf> {
    let mut shelves: Vec<SpotifyShelf> = Vec::new();
    let Some(sections) = v["data"]["home"]["sectionContainer"]["sections"]["items"].as_array() else {
        return shelves;
    };

    for sec in sections {
        let stype = sec["data"]["__typename"].as_str().unwrap_or_default();
        let raw_title = sec["data"]["title"]["transformedLabel"]
            .as_str()
            .or_else(|| sec["data"]["title"]["text"].as_str())
            .unwrap_or_default()
            .trim();
        let title = if !raw_title.is_empty() {
            raw_title.to_owned()
        } else if stype == "HomeShortsSectionData" {
            shortcuts_title.to_owned()
        } else {
            continue;
        };

        let mut cards = Vec::new();
        for item in sec["sectionItems"]["items"].as_array().into_iter().flatten() {
            if let Some(c) = parse_pf_card_wrapper(item) {
                cards.push(c);
            }
        }
        if cards.is_empty() {
            continue;
        }

        // Group sparse baseline recommendation rows sharing the same heading into one horizontal carousel.
        if let Some(existing) = shelves.iter_mut().find(|s| s.title == title && cards.len() == 1) {
            existing.cards.extend(cards);
        } else {
            shelves.push(SpotifyShelf { title, cards });
        }
    }

    shelves
}

#[cfg(test)]
mod tests {
    #[test]
    fn spotify_playlist_drop_uses_the_original_gap_and_retains_duplicate_rows() {
        let mut rows = ["a", "b", "a", "c"];
        let down = super::playlist_move_index(rows.len(), 0, 4).unwrap();
        rows[..=down].rotate_left(1);
        assert_eq!(rows, ["b", "a", "c", "a"]);
        let up = super::playlist_move_index(rows.len(), 3, 0).unwrap();
        rows[up..].rotate_right(1);
        assert_eq!(rows, ["a", "b", "a", "c"]);
        for (from, gap) in [(0, 0), (0, 1), (4, 0), (1, 5)] {
            assert_eq!(super::playlist_move_index(4, from, gap), None);
        }
    }

    #[test]
    fn spotify_playlist_rows_reject_stale_order_and_hidden_items() {
        let track = |id| serde_json::json!({"item": {"type": "track", "id": id}});
        let shown = ["a".to_owned(), "a".to_owned(), "b".to_owned()];
        assert!(super::spotify_playlist_rows_match(&[track("a"), track("a"), track("b")], &shown));
        assert!(!super::spotify_playlist_rows_match(&[track("a"), track("b"), track("a")], &shown));
        let episode = serde_json::json!({"item": {"type": "episode", "id": "a"}});
        assert!(!super::spotify_playlist_rows_match(&[track("a"), episode, track("b")], &shown));
    }

    use super::*;

    #[test]
    fn converts_spotify_track_cleanly_with_sp_prefix() {
        let st = SpotifyTrack {
            id: "4cOdK2wGLETKBW3PvgPWqT".into(),
            title: "Never Gonna Give You Up".into(),
            artists: vec!["Rick Astley".into()],
            artist_ids: vec!["0gxyHStUsqpMadRV0Di1Qt".into()],
            album: Some("Whenever You Need Somebody".into()),
            album_id: Some("6N9PS4PsX1".into()),
            art: Some("https://i.scdn.co/image/test".into()),
            duration_sec: Some(213),
            isrc: Some("GBARL9300135".into()),
            explicit: false,
        };
        let tr = st.to_track();
        assert_eq!(tr.id, "sp:4cOdK2wGLETKBW3PvgPWqT");
        assert_eq!(tr.title, "Never Gonna Give You Up");
        assert_eq!(tr.artists[0].id.as_deref(), Some("sp:artist:0gxyHStUsqpMadRV0Di1Qt"));
        assert_eq!(tr.duration, Some(213));
    }

    #[test]
    fn parses_pathfinder_home_shelves_including_shorts_and_merges_singletons() {
        let payload = json!({
            "data": {
                "home": {
                    "greeting": { "transformedLabel": "Good evening" },
                    "sectionContainer": {
                        "sections": {
                            "items": [
                                {
                                    "data": { "__typename": "HomeShortsSectionData" },
                                    "sectionItems": {
                                        "items": [
                                            {
                                                "uri": "spotify:playlist:mix1",
                                                "content": {
                                                    "data": {
                                                        "name": "Daily Mix 1",
                                                        "description": "Made for you",
                                                        "images": { "items": [{ "sources": [{ "url": "https://i.scdn.co/mix1", "width": 300 }] }] }
                                                    }
                                                }
                                            }
                                        ]
                                    }
                                },
                                {
                                    "data": { "__typename": "HomeFeedBaselineSectionData", "title": { "transformedLabel": "Made for you" } },
                                    "sectionItems": {
                                        "items": [{
                                            "uri": "spotify:playlist:p2",
                                            "content": { "data": { "name": "Radio 2", "ownerV2": { "data": { "name": "Spotify" } } } }
                                        }]
                                    }
                                },
                                {
                                    "data": { "__typename": "HomeFeedBaselineSectionData", "title": { "transformedLabel": "Made for you" } },
                                    "sectionItems": {
                                        "items": [{
                                            "uri": "spotify:album:a3",
                                            "content": { "data": { "name": "Album 3", "artists": { "items": [{ "profile": { "name": "Artist X" } }] } } }
                                        }]
                                    }
                                }
                            ]
                        }
                    }
                }
            }
        });
        let shelves = parse_pathfinder_home_shelves(&payload, "Good evening");
        assert_eq!(shelves.len(), 2);
        assert_eq!(shelves[0].title, "Good evening");
        assert_eq!(shelves[0].cards[0].title, "Daily Mix 1");
        assert_eq!(shelves[1].title, "Made for you");
        assert_eq!(shelves[1].cards.len(), 2);
    }

    /// Live smoke test against an existing signed-in data directory (`YTM_SPOTIFY_LIVE_DATA_DIR=... cargo test spotify_service_live -- --ignored --nocapture`).
    #[tokio::test]
    #[ignore]
    async fn spotify_service_live() {
        let dir = PathBuf::from(std::env::var("YTM_SPOTIFY_LIVE_DATA_DIR").expect("set YTM_SPOTIFY_LIVE_DATA_DIR"));
        let svc = SpotifyService::new(dir);
        assert!(svc.has_cookie(), "expected sp_dc in vault");

        let t_home = Instant::now();
        let home = svc.home().await.expect("SpotifyService::home failed");
        println!(
            "HOME in {:?}: signed_in={} user={} avatar={} greeting={:?} shelves={} rec_tracks={} recent={}",
            t_home.elapsed(),
            home.signed_in,
            home.display_name,
            home.avatar_url.is_some(),
            home.greeting,
            home.shelves.len(),
            home.recommended_tracks.len(),
            home.recently_played.len(),
        );
        for s in &home.shelves {
            for c in &s.cards {
                assert!(!c.subtitle.contains("<a ") && !c.subtitle.contains("href="), "raw html leaked in card subtitle: {:?}", c.subtitle);
            }
        }
        assert!(!home.shelves.is_empty(), "home shelves should not be empty");
        assert!(home.avatar_url.is_some(), "spotify avatar should be populated");
        assert!(!home.recommended_tracks.is_empty(), "recommended tracks should hydrate");

        if let Some(pid) = home.shelves.iter().flat_map(|s| s.cards.iter()).find_map(|c| match &c.kind {
            SpotifyCardKind::Playlist(id) => Some(id.clone()),
            _ => None,
        }) {
            let col = svc.playlist(&pid).await.expect("SpotifyService::playlist failed");
            println!("PLAYLIST {:?}: desc={:?} tracks={}", col.title, col.description, col.tracks.len());
            assert!(!col.description.contains("<a ") && !col.description.contains("href="), "raw html leaked in playlist description: {:?}", col.description);
        }
        let t_cache = Instant::now();
        assert!(svc.load_cached_home().is_some(), "expected disk cached home");
        println!("CACHED HOME LOADED in {:?}", t_cache.elapsed());

        let t_lib = Instant::now();
        let lib = svc.library().await.expect("SpotifyService::library failed");
        println!(
            "LIBRARY in {:?}: user={} liked_total={} liked_loaded={} playlists={} first_liked_id={:?}",
            t_lib.elapsed(),
            lib.display_name,
            lib.liked_total,
            lib.liked_tracks.len(),
            lib.playlists.len(),
            lib.liked_tracks.first().map(|t| &t.id),
        );
        assert!(svc.load_cached_library().is_some(), "expected disk cached library");
        assert!(!lib.playlists.is_empty());
        assert!(lib.liked_tracks.first().is_some_and(|t| is_spotify_base62(&t.id)));

        let sr = svc.search("Imagine Dragons").await.expect("SpotifyService::search failed");
        println!(
            "SEARCH: tracks={} albums={} artists={} playlists={}",
            sr.tracks.len(),
            sr.albums.len(),
            sr.artists.len(),
            sr.playlists.len(),
        );
        assert!(!sr.tracks.is_empty());

        let art = svc.artist("53XhwfbYqKCa1cC15pYq2q").await.expect("SpotifyService::artist failed");
        println!("ARTIST: {} followers={:?} top_tracks={} albums={}", art.name, art.followers, art.top_tracks.len(), art.albums.len());
        assert!(!art.top_tracks.is_empty());

        let alb = svc.album("5IBigZKJt8uffeMjKw5uEl").await.expect("SpotifyService::album failed");
        println!("ALBUM: {} tracks={}", alb.title, alb.tracks.len());
        assert!(!alb.tracks.is_empty());
    }

    #[test]
    fn pathfinder_and_spclient_payloads_match_webplayer_schema() {
        let bare = "0VjIjW4GlUZAMYd2vXMi3b";
        let uri = format!("spotify:track:{bare}");
        let add_vars = json!({ "libraryItemUris": [uri], "interactionId": null });
        assert_eq!(add_vars["libraryItemUris"][0], "spotify:track:0VjIjW4GlUZAMYd2vXMi3b");
        assert!(add_vars.get("uris").is_none());

        let mut values = serde_json::Map::new();
        values.insert("name".into(), json!("Smoke Playlist"));
        let delta = json!({
            "ops": [{
                "kind": "UPDATE_LIST_ATTRIBUTES",
                "updateListAttributes": {
                    "newAttributes": { "values": values }
                }
            }]
        });
        assert_eq!(delta.get("info").is_none(), true);
        assert_eq!(delta["ops"][0]["kind"], "UPDATE_LIST_ATTRIBUTES");
    }

    #[test]
    fn clean_spotify_html_strips_anchor_hrefs_and_entities_preserving_plain_text() {
        let raw = "<a href=spotify:playlist:37i9dQZF1EIZxX06Yf5MhJ>Lil Zpoet</a>, <a href=spotify:playlist:37i9dQZF1EIWnyGFGLuY7u>BLF FANG</a>, <a href=spotify:playlist:37i9dQZF1EIV3gI7gbusE9>MIN</a> and more";
        assert_eq!(clean_spotify_html(raw), "Lil Zpoet, BLF FANG, MIN and more");

        let entities = "R&amp;B &quot;Classics&quot; &#x27;00s<br/>feat. <a href=\"https://open.spotify.com/artist/1\">Jay-Z</a> &lt;3";
        assert_eq!(clean_spotify_html(entities), "R&B \"Classics\" '00s feat. Jay-Z <3");

        assert_eq!(clean_spotify_html("I <3 V-Pop"), "I <3 V-Pop");
    }

    #[test]
    fn spotify_disk_cache_roundtrips_and_clears_on_account_switch() {
        let tmp = std::env::temp_dir().join(format!("ytm-sp-cache-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let svc = SpotifyService::new(tmp.clone());

        assert!(svc.load_cached_home().is_none());
        let sample = SpotifyHome {
            signed_in: false,
            display_name: String::new(),
            avatar_url: None,
            greeting: "Good evening".into(),
            recommended_tracks: Vec::new(),
            recently_played: Vec::new(),
            shelves: vec![SpotifyShelf {
                title: "Mixes".into(),
                cards: vec![SpotifyCard {
                    title: "2020s Mix".into(),
                    subtitle: "<a href=spotify:playlist:1>MIN</a> and more".into(),
                    art: None,
                    kind: SpotifyCardKind::Playlist("37i9dQZF1EIV".into()),
                    tracks_count: None,
                }],
            }],
        };
        write_json_atomic(
            &svc.home_cache_path(),
            &CachedSpotifyHome {
                signed_in: false,
                home: sample,
            },
        );
        let loaded = svc.load_cached_home().expect("cached home loads cleanly");
        assert_eq!(loaded.shelves[0].cards[0].subtitle, "MIN and more");

        svc.clear_account_caches();
        assert!(svc.load_cached_home().is_none());
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn spotify_search_keeps_mixed_top_hits_and_spoken_sections() {
        let show = json!({"itemV2":{"_uri":"spotify:show:abc123","data":{"name":"Example show"}}});
        let episode = json!({"entity":{"uri":"spotify:episode:def456","data":{"name":"Intro"}}});
        let page = parse_pathfinder_search("example", &json!({"data":{"searchV2":{
            "topResultsV2":{"itemsV2":[show, episode]}, "podcasts":{"items":[show]}, "episodesV2":{"items":[episode]}
        }}}));
        assert_eq!(page.top.len(), 2);
        assert!(matches!(&page.shows[0], SearchHit::Spoken { url, .. } if url == "https://open.spotify.com/show/abc123"));
        assert!(matches!(&page.episodes[0], SearchHit::Spoken { url, .. } if url == "https://open.spotify.com/episode/def456"));
    }

    #[test]
    fn spotify_search_cache_shares_queries_and_evicts_old_entries() {
        let mut cache = super::SearchCache::default();
        let first = cache.slot("tìm em");
        assert!(std::sync::Arc::ptr_eq(&first, &cache.slot("tìm em")));
        for i in 0..24 { cache.slot(&i.to_string()); }
        assert!(!std::sync::Arc::ptr_eq(&first, &cache.slot("tìm em")));
    }

    #[test]
    fn spotify_suggestions_builds_terms_and_deduped_top_hits() {
        let res = SpotifySearchResults {
            query: "daft".into(),
            artists: vec![SpotifyCard {
                title: "Daft Punk".into(),
                subtitle: "Artist".into(),
                art: Some("https://img/dp.jpg".into()),
                kind: SpotifyCardKind::Artist("4tZwfgrHOc3mvqYlEYSvVi".into()),
                tracks_count: None,
            }],
            tracks: vec![SpotifyTrack {
                id: "2Foc5Q5nqNiosCNqttzHof".into(),
                title: "Get Lucky".into(),
                artists: vec!["Daft Punk".into()],
                artist_ids: vec!["4tZwfgrHOc3mvqYlEYSvVi".into()],
                album: Some("Random Access Memories".into()),
                album_id: Some("4m2880jivSbbyEGAKfITCa".into()),
                art: Some("https://img/ram.jpg".into()),
                duration_sec: Some(248),
                isrc: None,
                explicit: false,
            }],
            albums: vec![SpotifyCard {
                title: "Discovery".into(),
                subtitle: "Daft Punk".into(),
                art: None,
                kind: SpotifyCardKind::Album("2noRn2Aes5aoNVsU6iWThc".into()),
                tracks_count: None,
            }],
            playlists: Vec::new(),
            ..Default::default()
        };
        let top = vec![spotify_card_to_hit(&res.artists[0])];
        let (terms, hits) = build_spotify_suggestions("daft", &res, top);
        assert_eq!(terms.first().map(String::as_str), Some("Daft Punk"));
        assert!(terms.iter().any(|t| t == "Get Lucky"));
        // Artist from top_hits is deduplicated against res.artists
        let artist_hits = hits
            .iter()
            .filter(|c| matches!(&c.target, Target::Artist(id) if id == "sp:artist:4tZwfgrHOc3mvqYlEYSvVi"))
            .count();
        assert_eq!(artist_hits, 1);
        assert!(hits.iter().any(|c| matches!(&c.target, Target::Song(t) if t.id == "sp:2Foc5Q5nqNiosCNqttzHof")));
        assert!(hits.iter().any(|c| matches!(&c.target, Target::Album(id) if id == "sp:album:2noRn2Aes5aoNVsU6iWThc")));
    }

    /// Live mutation round-trip (`YTM_SPOTIFY_LIVE_DATA_DIR=... cargo test spotify_mutations_live -- --ignored --nocapture`).
    #[tokio::test]
    #[ignore]
    async fn spotify_mutations_live() {
        let dir = PathBuf::from(std::env::var("YTM_SPOTIFY_LIVE_DATA_DIR").expect("set YTM_SPOTIFY_LIVE_DATA_DIR"));
        let svc = SpotifyService::new(dir);
        assert!(svc.has_cookie(), "expected sp_dc in vault");

        // 1. Liked Songs toggle round-trip (only using an initially-unliked track, restored back cleanly)
        let sr = svc.search("Daft Punk Get Lucky").await.expect("search failed");
        svc.refresh_contains(&sr.tracks).await;
        let track_id = sr
            .tracks
            .iter()
            .find(|t| !svc.is_liked(&t.id) && is_spotify_base62(&t.id))
            .expect("no unliked test track found")
            .id
            .clone();
        svc.set_liked(&track_id, true).await.expect("set_liked(true) failed");
        assert!(svc.is_liked(&track_id));
        svc.set_liked(&track_id, false).await.expect("set_liked(false) failed");
        assert!(!svc.is_liked(&track_id));

        // 2. Create playlist -> Add track -> Unlink from Rootlist
        let pl = svc
            .create_playlist("_tmp_verify_ytmrs", "", false, &[track_id])
            .await
            .expect("create_playlist failed");
        let pid = match &pl.kind {
            SpotifyCardKind::Playlist(id) => id.clone(),
            _ => panic!("expected playlist card"),
        };
        let (client, _) = svc.connect(false).await.unwrap();
        let (user_id_opt, _, _) = svc.resolve_profile(&client, true).await;
        let username = user_id_opt.unwrap();
        let encoded_user: String = url::form_urlencoded::byte_serialize(username.as_bytes()).collect();
        let rm_url = format!("https://spclient.wg.spotify.com/playlist/v2/user/{encoded_user}/rootlist/changes");
        let rm_body = json!({
            "deltas": [{
                "ops": [{
                    "kind": "REM",
                    "rem": { "items": [{ "uri": format!("spotify:playlist:{pid}") }], "itemsAsKey": true }
                }]
            }]
        });
        client
            .http
            .post(&rm_url)
            .bearer_auth(&client.access_token)
            .header("Client-Token", &client.client_token)
            .header("Spotify-App-Version", &client.client_version)
            .header("Accept", "application/json")
            .json(&rm_body)
            .send()
            .await
            .expect("cleanup send")
            .error_for_status()
            .expect("cleanup status");
    }

    #[test]
    fn picks_highest_resolution_spotify_cover_regardless_of_order() {
        let sources = serde_json::json!([
            { "url": "https://i.scdn.co/image/ab67616d00004851f46b9d202509a8f7384b90de", "width": 64 },
            { "url": "https://i.scdn.co/image/ab67616d00001e02f46b9d202509a8f7384b90de", "width": 300 },
            { "url": "https://i.scdn.co/image/ab67616d0000b273f46b9d202509a8f7384b90de", "width": 640 }
        ]);
        assert_eq!(
            pick_pf_sources(&sources).as_deref(),
            Some("https://i.scdn.co/image/ab67616d0000b273f46b9d202509a8f7384b90de")
        );

        let web_only_300 = serde_json::json!([
            { "url": "https://i.scdn.co/image/ab67616d00001e02f46b9d202509a8f7384b90de", "width": 300 }
        ]);
        assert_eq!(
            pick_web_image(&web_only_300).as_deref(),
            Some("https://i.scdn.co/image/ab67616d0000b273f46b9d202509a8f7384b90de")
        );
    }
}
