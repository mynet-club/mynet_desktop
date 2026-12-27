//! Local SSE events are dirty flags, never trusted state or navigation targets.
use crate::local_api::LocalApiClient;
use reqwest::blocking::Client;
use serde::Deserialize;
use std::io::{BufRead, BufReader, Read};
use std::time::Duration;

#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Snapshot,
    Runtime,
    Metrics,
    Mode,
}

#[derive(Deserialize)]
struct Change {
    kind: Kind,
}

fn read_events(input: impl Read, mut notify: impl FnMut(Kind)) {
    let mut stream = BufReader::new(input);
    let mut line = String::new();
    loop {
        line.clear();
        match (&mut stream).take(4096).read_line(&mut line) {
            Err(_) | Ok(0) | Ok(4096) => break,
            _ => {}
        }
        if let Some(data) = line.strip_prefix("data:") {
            if let Ok(event) = serde_json::from_str::<Change>(data) {
                notify(event.kind);
            }
        }
    }
}

pub fn subscribe(api: &LocalApiClient, notify: impl FnMut(Kind)) {
    let Ok(client) = Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(3))
        .timeout(Duration::from_secs(25))
        .build()
    else {
        return;
    };
    let Ok(response) = client
        .get(api.route_url("/api/v1/runtime/events"))
        .header("Origin", api.origin())
        .header("Accept", "text/event-stream")
        .send()
    else {
        return;
    };
    if response.status() == 200
        && response
            .headers()
            .get("content-type")
            .and_then(|h| h.to_str().ok())
            .is_some_and(|v| v.starts_with("text/event-stream"))
    {
        read_events(response, notify);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ignores_heartbeats_invalid_and_unknown_events() {
        let mut seen = Vec::new();
        read_events(&b"data: {\"kind\":\"snapshot\"}\n\n: keepalive\n\ndata: bad\n\ndata: {\"kind\":\"future\"}\n\ndata: {\"kind\":\"mode\"}\n\ndata: {\"kind\":\"runtime\"}\n\n"[..], |k| seen.push(k));
        assert_eq!(seen, [Kind::Snapshot, Kind::Mode, Kind::Runtime]);
    }
}
