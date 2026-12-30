//! Only the native process may claim an external preview. A claim never approves it.
use super::assistant_auth::{
    interactive_token, read_assistant_token, run_dialog, AssistantConfirmExecuteInput,
};
use super::local_api::{LocalApiClient, MAX_CMD_BODY_BYTES};
use std::{
    io::Read,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};

pub const ENABLE: &str = "授权本次会话接收 MCP 升级确认";
static ACTIVE: AtomicBool = AtomicBool::new(false);

fn claim(
    client: &reqwest::blocking::Client,
    api: &LocalApiClient,
    token: &str,
) -> Result<Option<AssistantConfirmExecuteInput>, ()> {
    let response = client
        .post(api.route_url("/api/v1/assistant/operations/claim-upgrade?wait=1"))
        .bearer_auth(token)
        .send()
        .map_err(|_| ())?;
    match response.status().as_u16() {
        204 => Ok(None),
        200 => {
            let input: AssistantConfirmExecuteInput =
                serde_json::from_reader(response.take(MAX_CMD_BODY_BYTES as u64))
                    .map_err(|_| ())?;
            if !input.target_device_id.starts_with("remote:ssh:") || input.operation_id.is_empty() {
                return Err(());
            }
            Ok(Some(input))
        }
        _ => Err(()),
    }
}

// The privileged macOS installation may require one explicit, user-initiated
// grant per Desktop session. Never let a model trigger system elevation.
pub fn start<R: tauri::Runtime>(
    api: Arc<LocalApiClient>,
    interactive: bool,
    item: tauri::menu::MenuItem<R>,
) {
    if !matches!(api.base(), "127.0.0.1:8096" | "localhost:8096")
        || ACTIVE.swap(true, Ordering::AcqRel)
    {
        return;
    }
    std::thread::spawn(move || {
        let token = if interactive {
            interactive_token(&api)
        } else {
            read_assistant_token()
        };
        if let Some(token) = token {
            if let Ok(client) = reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(26))
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .build()
            {
                let _ = item.set_text("MCP 升级确认已启用");
                let _ = item.set_enabled(false);
                let mut failures = 0;
                loop {
                    match claim(&client, &api, &token) {
                        Ok(Some(input)) => {
                            failures = 0;
                            if run_dialog(&api, &token, &input).is_err() {
                                eprintln!("MyNet: 无法完成远端升级确认，请核验原操作");
                            }
                        }
                        Ok(None) => failures = 0,
                        Err(()) => {
                            failures += 1;
                            if failures >= 10 {
                                break;
                            }
                        }
                    }
                    std::thread::sleep(Duration::from_secs(2));
                }
            }
        }
        let _ = item.set_text(ENABLE);
        let _ = item.set_enabled(true);
        ACTIVE.store(false, Ordering::Release);
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::assistant_auth::native_preview;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    #[test]
    fn claim_only_fetches_bound_native_preview() {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let api = LocalApiClient::new(server.local_addr().unwrap().to_string());
        let worker = std::thread::spawn(move || {
            let mut binding = serde_json::json!({
                "operation_id":"example","actor_id":"a","session_id":"s",
                "target_device_id":"remote:ssh:root@router:22#node=17",
                "normalized_params_digest":"digest","pre_state_version":"before","title":"ignore"
            });
            for path in [
                "POST /api/v1/assistant/operations/claim-upgrade?wait=1 ",
                "GET /api/v1/assistant/operations/status?operation_id=example ",
                "GET /api/v1/assistant/operations/status?operation_id=example ",
            ] {
                let (mut stream, _) = server.accept().unwrap();
                let mut reader = BufReader::new(&stream);
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                assert!(line.starts_with(path));
                let mut auth = false;
                for line in reader.lines() {
                    let line = line.unwrap();
                    if line.is_empty() {
                        break;
                    }
                    auth |= line.eq_ignore_ascii_case("authorization: Bearer test-only");
                }
                assert!(auth);
                let body = binding.to_string();
                write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
                binding["target_identity"] = binding["target_device_id"].clone();
                binding["state"] = "awaiting_confirm".into();
                binding["action_id"] = "remote.upgrade.run".into();
                binding["redacted_evidence"] = serde_json::json!({"preflight":{
                    "target":"root@router","port":22,"node_id":"17","component":"agent","channel":"beta",
                    "version":"0.5.1-rc.24","target_version":"0.5.1-rc.25"}});
            }
        });
        let client = reqwest::blocking::Client::builder()
            .no_proxy()
            .build()
            .unwrap();
        let mut input = claim(&client, &api, "test-only").unwrap().unwrap();
        let prompt = native_preview(&api, "test-only", &input).unwrap();
        assert_eq!(prompt.confirm_label, "确认升级");
        assert!(prompt.summary.contains("0.5.1-rc.25"));
        assert!(prompt.target_label.contains("root@router:22"));
        input.pre_state_version = "changed".into();
        assert!(native_preview(&api, "test-only", &input).is_err());
        worker.join().unwrap();
    }
}
