use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde::Serialize;
use url::Url;

type Completion = Box<dyn FnOnce(Option<String>) + Send>;

#[derive(Clone, Serialize)]
pub struct Challenge {
    id: String,
    extension: String,
    url: String,
    callback: String,
}

struct Pending {
    challenge: Challenge,
    opened: Instant,
    complete: Completion,
}

static PENDING: Mutex<Option<Pending>> = Mutex::new(None);

pub fn begin(id: String, extension: &str, url: &str, callback: &str, complete: Completion) -> bool {
    if crate::dash::https_url(url).is_err() || callback_url(callback).is_none() {
        return false;
    }
    let mut pending = PENDING.lock().unwrap();
    if pending
        .as_ref()
        .is_some_and(|job| job.opened.elapsed() <= Duration::from_secs(180))
    {
        return false;
    }
    let challenge = Challenge {
        id,
        extension: extension.into(),
        url: url.into(),
        callback: callback.into(),
    };
    let expired = pending.replace(Pending {
        challenge,
        opened: Instant::now(),
        complete,
    });
    drop(pending);
    if let Some(expired) = expired {
        (expired.complete)(None);
    }
    true
}

pub fn current() -> Option<Challenge> {
    let mut pending = PENDING.lock().unwrap();
    if pending
        .as_ref()
        .is_some_and(|job| job.opened.elapsed() > Duration::from_secs(180))
    {
        let job = pending.take().unwrap();
        drop(pending);
        (job.complete)(None);
        return None;
    }
    pending.as_ref().map(|job| job.challenge.clone())
}

pub fn finish(id: &str, extension: &str, response: Option<String>) {
    let mut pending = PENDING.lock().unwrap();
    let Some(job) = pending.as_ref() else { return };
    if job.challenge.id != id || job.challenge.extension != extension {
        return;
    }
    let job = pending.take().unwrap();
    drop(pending);
    let response = response.filter(|response| {
        job.opened.elapsed() <= Duration::from_secs(180)
            && matches_callback(response, &job.challenge.callback)
    });
    (job.complete)(response);
}

fn callback_url(raw: &str) -> Option<Url> {
    let url = Url::parse(raw).ok()?;
    if matches!(
        url.scheme(),
        "http" | "javascript" | "data" | "file" | "about"
    ) || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    Some(url)
}

fn matches_callback(raw: &str, expected: &str) -> bool {
    let (Some(url), Some(expected)) = (callback_url(raw), callback_url(expected)) else {
        return false;
    };
    url.scheme() == expected.scheme()
        && url.host_str() == expected.host_str()
        && url.port_or_known_default() == expected.port_or_known_default()
        && url.path().trim_end_matches('/') == expected.path().trim_end_matches('/')
        && expected
            .query_pairs()
            .all(|pair| url.query_pairs().any(|candidate| candidate == pair))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_the_declared_callback() {
        assert!(matches_callback(
            "spotiflac://return/login?code=abc",
            "spotiflac://return/login"
        ));
        assert!(!matches_callback(
            "spotiflac://return/login-copy?code=abc",
            "spotiflac://return/login"
        ));
        assert!(!matches_callback(
            "https://music.example.org.attacker.test/return",
            "https://music.example.org/return"
        ));
        assert!(!matches_callback(
            "https://music.example.org/return?provider=other",
            "https://music.example.org/return?provider=tidal"
        ));
    }
}
