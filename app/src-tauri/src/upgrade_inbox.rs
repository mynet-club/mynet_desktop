//! Only the native process may claim an external preview. A claim never approves it.
use super::assistant_auth::{
    interactive_token, read_assistant_token, run_dialog_guarded, AssistantConfirmExecuteInput,
};
use super::local_api::{LocalApiClient, MAX_CMD_BODY_BYTES};
use std::{
    io::Read,
    sync::{
        atomic::{AtomicU8, Ordering},
        Arc,
    },
    time::Duration,
};

#[cfg(target_os = "macos")]
pub const ENABLE: &str = "授权并记住 MCP 升级确认…";
#[cfg(not(target_os = "macos"))]
pub const ENABLE: &str = "授权本次会话接收 MCP 升级确认";
const OFF: u8 = 0;
const BUSY: u8 = 1;
const SAVED: u8 = 2;
const STOPPING: u8 = 3;
static STATE: AtomicU8 = AtomicU8::new(OFF);

#[cfg(target_os = "macos")]
mod keychain {
    use security_framework::passwords::{
        delete_generic_password, get_generic_password, set_generic_password,
    };
    const SERVICE: &str = "club.mynet.desktop.mcp-upgrade";
    const ACCOUNT: &str = "local-system-service";
    pub fn valid(value: &str) -> bool {
        value.len() == 64 && value.bytes().all(|c| c.is_ascii_hexdigit())
    }
    pub fn load() -> Option<String> {
        String::from_utf8(get_generic_password(SERVICE, ACCOUNT).ok()?)
            .ok()
            .filter(|s| valid(s))
    }
    pub fn save(value: &str) -> bool {
        valid(value) && set_generic_password(SERVICE, ACCOUNT, value.as_bytes()).is_ok()
    }
    pub fn forget() -> bool {
        match delete_generic_password(SERVICE, ACCOUNT) {
            Ok(()) => true,
            Err(e) => e.code() == -25300, // errSecItemNotFound
        }
    }
}

#[derive(Debug, PartialEq)]
enum ClaimError {
    Retry,
    Unauthorized,
}

fn claim(
    client: &reqwest::blocking::Client,
    api: &LocalApiClient,
    token: &str,
) -> Result<Option<AssistantConfirmExecuteInput>, ClaimError> {
    let response = client
        .post(api.route_url("/api/v1/assistant/operations/claim-upgrade?wait=1"))
        .bearer_auth(token)
        .send()
        .map_err(|_| ClaimError::Retry)?;
    match response.status().as_u16() {
        204 => Ok(None),
        401 => Err(ClaimError::Unauthorized),
        200 => {
            let input: AssistantConfirmExecuteInput =
                serde_json::from_reader(response.take(MAX_CMD_BODY_BYTES as u64))
                    .map_err(|_| ClaimError::Retry)?;
            if !input.target_device_id.starts_with("remote:ssh:") || input.operation_id.is_empty() {
                return Err(ClaimError::Retry);
            }
            Ok(Some(input))
        }
        _ => Err(ClaimError::Retry),
    }
}

// Only a tray click may elevate. A saved grant never substitutes for run_dialog.
pub fn start<R: tauri::Runtime>(
    api: Arc<LocalApiClient>,
    interactive: bool,
    item: tauri::menu::MenuItem<R>,
) {
    if !matches!(api.base(), "127.0.0.1:8096" | "localhost:8096") {
        return;
    }
    #[cfg(target_os = "macos")]
    if interactive
        && STATE
            .compare_exchange(SAVED, STOPPING, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
    {
        let _ = item.set_enabled(false);
        std::thread::spawn(move || {
            if keychain::forget() {
                let _ = item.set_text("已忘记授权，正在停止监听…");
                STATE.store(OFF, Ordering::Release);
            } else {
                let _ = item.set_text("忘记授权失败，点击重试");
                STATE.store(SAVED, Ordering::Release);
                let _ = item.set_enabled(true);
            }
        });
        return;
    }
    if STATE
        .compare_exchange(OFF, BUSY, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return;
    }
    let _ = item.set_enabled(false);
    std::thread::spawn(move || {
        let label = listen(&api, interactive, &item);
        let _ = item.set_text(label);
        STATE.store(OFF, Ordering::Release);
        let _ = item.set_enabled(true);
    });
}

fn grant_active(persistent: bool, state: &AtomicU8) -> bool {
    state.load(Ordering::Acquire) == if persistent { SAVED } else { BUSY }
}

fn wait_for_grant(persistent: bool) -> bool {
    while STATE.load(Ordering::Acquire) == STOPPING {
        std::thread::sleep(Duration::from_millis(50));
    }
    grant_active(persistent, &STATE)
}

fn listen<R: tauri::Runtime>(
    api: &LocalApiClient,
    interactive: bool,
    item: &tauri::menu::MenuItem<R>,
) -> &'static str {
    let direct = read_assistant_token();
    #[cfg(target_os = "macos")]
    let persistent = direct.is_none();
    #[cfg(not(target_os = "macos"))]
    let persistent = false;
    let token = direct.or_else(|| {
        if interactive {
            return interactive_token(api);
        }
        #[cfg(target_os = "macos")]
        return keychain::load();
        #[cfg(not(target_os = "macos"))]
        None
    });
    let Some(token) = token else {
        return ENABLE;
    };
    let Ok(client) = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(26))
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
    else {
        return ENABLE;
    };
    #[cfg(target_os = "macos")]
    if persistent && interactive && !keychain::save(&token) {
        return "钥匙串保存失败，点击重新授权";
    }
    if persistent {
        let _ = item.set_text("忘记 MCP 升级确认授权");
        STATE.store(SAVED, Ordering::Release);
        let _ = item.set_enabled(true);
    } else {
        let _ = item.set_text("MCP 升级确认已启用");
    }
    let mut failures = 0;
    loop {
        if !wait_for_grant(persistent) {
            return ENABLE;
        }
        let result = claim(&client, api, &token);
        if !wait_for_grant(persistent) {
            return ENABLE;
        }
        match result {
            Ok(Some(input)) => {
                failures = 0;
                if run_dialog_guarded(api, &token, &input, || grant_active(persistent, &STATE))
                    .is_err()
                {
                    eprintln!("MyNet: 无法完成远端升级确认，请核验原操作");
                }
            }
            Ok(None) => failures = 0,
            Err(ClaimError::Unauthorized) => {
                #[cfg(target_os = "macos")]
                if persistent {
                    if STATE
                        .compare_exchange(SAVED, BUSY, Ordering::AcqRel, Ordering::Acquire)
                        .is_err()
                    {
                        continue;
                    }
                    let _ = keychain::forget();
                }
                return "MCP 升级确认授权已失效，点击重新授权";
            }
            Err(ClaimError::Retry) => {
                failures += 1;
                if !persistent && failures >= 10 {
                    return ENABLE;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::assistant_auth::native_preview;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    #[test]
    fn revoke_during_prompt_blocks_submission() {
        let state = AtomicU8::new(SAVED);
        assert!(grant_active(true, &state));
        state.store(STOPPING, Ordering::Release);
        assert!(!grant_active(true, &state));
        state.store(OFF, Ordering::Release);
        assert!(!grant_active(true, &state));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn malformed_grant_is_rejected() {
        assert!(keychain::valid(&"a".repeat(64)));
        assert!(!keychain::valid(&"z".repeat(64)));
        assert!(!keychain::valid(&"a".repeat(63)));
    }

    #[test]
    fn only_auth_failure_invalidates_grant() {
        for (status, expected) in [(401, ClaimError::Unauthorized), (503, ClaimError::Retry)] {
            let server = TcpListener::bind("127.0.0.1:0").unwrap();
            let api = LocalApiClient::new(server.local_addr().unwrap().to_string());
            let worker = std::thread::spawn(move || {
                let (mut stream, _) = server.accept().unwrap();
                let mut reader = BufReader::new(&stream);
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap() > 0 && !line.ends_with("\r\n\r\n") {}
                write!(
                    stream,
                    "HTTP/1.1 {status} Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
            });
            let client = reqwest::blocking::Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(2))
                .build()
                .unwrap();
            assert_eq!(claim(&client, &api, "test-only").err(), Some(expected));
            worker.join().unwrap();
        }
    }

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
