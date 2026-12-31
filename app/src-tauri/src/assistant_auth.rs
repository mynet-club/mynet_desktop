use crate::local_api::{safe_text, LocalApiClient, MAX_CMD_BODY_BYTES};
use reqwest::header::{AUTHORIZATION, CONTENT_TYPE, ORIGIN};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

pub const ASSISTANT_CONFIRM_PATH: &str = "/api/v1/assistant/operations/confirm";
pub const ASSISTANT_EXECUTE_PATH: &str = "/api/v1/assistant/operations/execute";
pub const ASSISTANT_CANCEL_PATH: &str = "/api/v1/assistant/operations/cancel";

#[derive(Debug, Clone, Serialize)]
pub struct TrustedHostStatus {
    pub available: bool,
    pub channel: String,
    pub native_dialog: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AssistantConfirmExecuteInput {
    pub operation_id: String,
    pub actor_id: String,
    pub session_id: String,
    pub target_device_id: String,
    pub normalized_params_digest: String,
    pub pre_state_version: String,
    #[serde(default)]
    pub idempotency_key: Option<String>,
    pub title: String,
    #[serde(default)]
    pub target_label: String,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub impact_note: String,
    #[serde(default)]
    pub confirm_label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AssistantConfirmExecuteOutput {
    pub success: bool,
    pub cancelled: bool,
    pub channel: String,
    #[serde(default)]
    pub operation_id: String,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub verified: bool,
    #[serde(default)]
    pub revision: i64,
    #[serde(default)]
    pub code: String,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub result: serde_json::Value,
    #[serde(default)]
    pub recovery_spec: serde_json::Value,
}

fn candidate_token_paths() -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Ok(home) = std::env::var("MYNET_HOME") {
        let trimmed = home.trim();
        if !trimmed.is_empty() {
            paths.push(Path::new(trimmed).join("var").join("assistant-operator.token"));
        }
    }
    #[cfg(target_os = "macos")]
    {
        paths.push(PathBuf::from("/opt/mynet/var/assistant-operator.token"));
        paths.push(PathBuf::from("/Library/Application Support/MyNet/var/assistant-operator.token"));
        if let Ok(home) = std::env::var("HOME") {
            paths.push(
                Path::new(&home)
                    .join("Library/Application Support/MyNet/var/assistant-operator.token"),
            );
            paths.push(Path::new(&home).join(".mynet/var/assistant-operator.token"));
        }
    }
    #[cfg(target_os = "linux")]
    {
        paths.push(PathBuf::from("/etc/mynet/var/assistant-operator.token"));
        if let Ok(home) = std::env::var("HOME") {
            paths.push(Path::new(&home).join(".mynet/var/assistant-operator.token"));
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Ok(pd) = std::env::var("ProgramData") {
            paths.push(Path::new(&pd).join("MyNet").join("var").join("assistant-operator.token"));
        }
    }
    paths
}

/// Reads the local assistant operator token strictly inside the native Rust host.
/// This token MUST NEVER be serialized or returned to the WebView or JS runtime.
pub fn read_assistant_token() -> Option<String> {
    if let Ok(tok) = std::env::var("MYNET_ASSISTANT_OPERATOR_TOKEN") {
        let trimmed = tok.trim();
        if trimmed.len() >= 16 {
            return Some(trimmed.to_string());
        }
    }
    for path in candidate_token_paths() {
        if let Ok(raw) = fs::read_to_string(&path) {
            let trimmed = raw.trim();
            if trimmed.len() >= 16 {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

pub fn trusted_host_status() -> TrustedHostStatus {
    TrustedHostStatus {
        available: read_assistant_token().is_some(),
        channel: "desktop_native".to_string(),
        native_dialog: true,
    }
}

fn generate_host_event_id() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let pid = std::process::id();
    format!("host-dialog-{pid}-{nanos:x}")
}

#[cfg(target_os = "macos")]
fn escape_applescript(input: &str) -> String {
    input
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\r', "")
}

/// Presents a native OS confirmation dialog outside the WebView so that no web script
/// or LLM output can forge a user click event.
pub fn prompt_native_confirmation(input: &AssistantConfirmExecuteInput) -> Result<bool, String> {
    let title = safe_text(&input.title, 80);
    let target = if input.target_label.trim().is_empty() {
        safe_text(&input.target_device_id, 64)
    } else {
        safe_text(&input.target_label, 300)
    };
    let summary = safe_text(&input.summary, 2048);
    let impact = safe_text(&input.impact_note, 180);
    #[cfg(not(target_os = "windows"))]
    let confirm_btn = if input.confirm_label.trim().is_empty() {
        "确认执行".to_string()
    } else {
        safe_text(&input.confirm_label, 24)
    };

    let mut body = format!("设备：{target}");
    if !summary.is_empty() {
        body.push_str(&format!("\n\n{summary}"));
    }
    if !impact.is_empty() {
        body.push_str(&format!("\n\n影响说明：{impact}"));
    }

    #[cfg(target_os = "macos")]
    {
        let script = format!(
            "display dialog \"{}\" with title \"MyNet · {}\" buttons {{\"取消\", \"{}\"}} default button \"取消\" cancel button \"取消\"",
            escape_applescript(&body),
            escape_applescript(&title),
            escape_applescript(&confirm_btn),
        );
        let output = Command::new("osascript")
            .arg("-e")
            .arg(script)
            .output()
            .map_err(|e| format!("无法拉起系统确认弹窗：{e}"))?;
        if output.status.success() {
            let stdout = String::from_utf8_lossy(&output.stdout);
            return Ok(stdout.contains(&confirm_btn));
        }
        return Ok(false);
    }

    #[cfg(target_os = "linux")]
    {
        if let Ok(output) = Command::new("zenity")
            .args([
                "--question",
                "--default-cancel",
                "--title",
                &format!("MyNet · {title}"),
                "--text",
                &body,
                "--ok-label",
                &confirm_btn,
                "--cancel-label",
                "取消",
            ])
            .output()
        {
            return Ok(output.status.success());
        }
        return Err("未检测到系统原生确认弹窗组件（zenity）".to_string());
    }

    #[cfg(target_os = "windows")]
    {
        let ps_body = body.replace('\'', "''");
        let ps_title = format!("MyNet · {title}").replace('\'', "''");
        let ps = format!(
            "Add-Type -AssemblyName PresentationFramework; $r = [System.Windows.MessageBox]::Show('{ps_body}','{ps_title}','YesNo','Question','No'); if ($r -eq 'Yes') {{ exit 0 }} else {{ exit 1 }}"
        );
        let output = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &ps])
            .output()
            .map_err(|e| format!("无法拉起系统确认弹窗：{e}"))?;
        return Ok(output.status.success());
    }

    #[allow(unreachable_code)]
    Err("当前平台暂不支持原生确认弹窗".to_string())
}

fn post_with_bearer(
    api: &LocalApiClient,
    token: &str,
    path: &str,
    payload: &serde_json::Value,
) -> Result<(u16, serde_json::Value), String> {
    let client = reqwest::blocking::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(std::time::Duration::from_secs(90))
        .no_proxy()
        .build()
        .map_err(|e| format!("创建本机 HTTP 客户端失败：{e}"))?;
    let resp = client
        .post(api.route_url(path))
        .header(ORIGIN, api.origin())
        .header(CONTENT_TYPE, "application/json")
        .header(AUTHORIZATION, format!("Bearer {token}"))
        .json(payload)
        .send()
        .map_err(|e| format!("本机服务连接失败：{e}"))?;
    let status = resp.status().as_u16();
    let mut buf = Vec::new();
    resp.take((MAX_CMD_BODY_BYTES + 1) as u64)
        .read_to_end(&mut buf)
        .map_err(|_| "读取本机服务响应失败".to_string())?;
    let val: serde_json::Value = serde_json::from_slice(&buf)
        .map_err(|_| format!("本机服务返回无效 JSON（HTTP {status}）"))?;
    Ok((status, val))
}

fn strip_sensitive_fields(val: &mut serde_json::Value) {
    if let Some(obj) = val.as_object_mut() {
        obj.remove("confirmation_nonce");
        obj.remove("local_token");
        obj.remove("auth_token");
        obj.remove("assistant_token");
        for (_, v) in obj.iter_mut() {
            strip_sensitive_fields(v);
        }
    } else if let Some(arr) = val.as_array_mut() {
        for item in arr.iter_mut() {
            strip_sensitive_fields(item);
        }
    }
}

/// Core confirm -> execute pipeline using a caller-provided token & user confirmation event.
/// Keeps `confirmation_nonce` strictly inside Rust memory.
pub fn confirm_and_execute_with_token(
    api: &LocalApiClient,
    token: &str,
    input: &AssistantConfirmExecuteInput,
    user_event_id: &str,
) -> Result<AssistantConfirmExecuteOutput, String> {
    let confirm_req = serde_json::json!({
        "operation_id": input.operation_id,
        "actor_id": input.actor_id,
        "session_id": input.session_id,
        "target_device_id": input.target_device_id,
        "normalized_params_digest": input.normalized_params_digest,
        "pre_state_version": input.pre_state_version,
        "user_event_id": user_event_id,
        "user_event_type": "host_dialog_confirm",
        "user_confirmed": true,
    });

    let (confirm_status, confirm_json) =
        post_with_bearer(api, token, ASSISTANT_CONFIRM_PATH, &confirm_req)?;
    if confirm_status != 200 || confirm_json["success"] != true {
        return Ok(AssistantConfirmExecuteOutput {
            success: false,
            cancelled: false,
            channel: "desktop_native".to_string(),
            operation_id: input.operation_id.clone(),
            state: confirm_json["state"].as_str().unwrap_or("failed").to_string(),
            verified: false,
            revision: confirm_json["revision"].as_i64().unwrap_or(0),
            code: confirm_json["code"].as_str().unwrap_or("confirm_failed").to_string(),
            message: confirm_json["message"]
                .as_str()
                .unwrap_or("可信确认未通过")
                .to_string(),
            result: serde_json::Value::Null,
            recovery_spec: serde_json::Value::Null,
        });
    }

    let nonce = confirm_json["confirmation_nonce"]
        .as_str()
        .ok_or_else(|| "本机服务未返回一次性确认凭据".to_string())?
        .to_string();

    let idem_key = input
        .idempotency_key
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(&input.operation_id);

    let exec_req = serde_json::json!({
        "operation_id": input.operation_id,
        "confirmation_nonce": nonce,
        "actor_id": input.actor_id,
        "session_id": input.session_id,
        "target_device_id": input.target_device_id,
        "normalized_params_digest": input.normalized_params_digest,
        "idempotency_key": idem_key,
    });

    let (exec_status, mut exec_json) =
        post_with_bearer(api, token, ASSISTANT_EXECUTE_PATH, &exec_req)?;
    strip_sensitive_fields(&mut exec_json);

    let ok = exec_status == 200 && exec_json["success"] == true;
    Ok(AssistantConfirmExecuteOutput {
        success: ok,
        cancelled: false,
        channel: "desktop_native".to_string(),
        operation_id: exec_json["operation_id"]
            .as_str()
            .unwrap_or(&input.operation_id)
            .to_string(),
        state: exec_json["state"]
            .as_str()
            .unwrap_or(if ok { "succeeded" } else { "failed" })
            .to_string(),
        verified: exec_json["verified"].as_bool().unwrap_or(false),
        revision: exec_json["revision"].as_i64().unwrap_or(0),
        code: exec_json["code"].as_str().unwrap_or("").to_string(),
        message: exec_json["message"].as_str().or_else(|| exec_json["result"]["message"].as_str()).unwrap_or("").to_string(),
        result: exec_json.get("result").cloned().unwrap_or(serde_json::Value::Null),
        recovery_spec: exec_json
            .get("recovery_spec")
            .cloned()
            .unwrap_or(serde_json::Value::Null),
    })
}

fn cancellation_task<'a>(preview: &'a serde_json::Value, target: &str) -> Result<&'a str, String> {
    let task = preview["task_id"].as_str()
        .filter(|v| v.len() == 32 && v.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or("无效的巡检任务号")?;
    if target != format!("network:task={task}")
        || preview["task_status"]["task_id"] != task
        || preview["task_status"]["state"] != "running"
    {
        return Err("巡检任务已变化，请刷新后重试".into());
    }
    Ok(task)
}

/// Interactive Desktop confirmation + execution entry point.
// Build the native prompt from the daemon's stored preview, never WebView labels.
pub(crate) fn native_preview(
    api: &LocalApiClient,
    token: &str,
    input: &AssistantConfirmExecuteInput,
) -> Result<AssistantConfirmExecuteInput, String> {
    let response = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(8))
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|e| e.to_string())?
        .get(api.route_url("/api/v1/assistant/operations/status"))
        .query(&[("operation_id", input.operation_id.as_str())])
        .bearer_auth(token)
        .send()
        .and_then(|r| r.error_for_status())
        .map_err(|_| "无法读取待确认操作，请重新预览".to_string())?;
    let op: serde_json::Value = serde_json::from_reader(response.take(MAX_CMD_BODY_BYTES as u64))
        .map_err(|_| "操作预览格式无效".to_string())?;
    if op["state"] != "awaiting_confirm"
        || op["operation_id"] != input.operation_id
        || op["target_identity"] != input.target_device_id
        || op["actor_id"] != input.actor_id
        || op["session_id"] != input.session_id
        || op["normalized_params_digest"] != input.normalized_params_digest
        || op["pre_state_version"] != input.pre_state_version
    {
        return Err("操作已变化，请重新预览".into());
    }
    let preview = &op["redacted_evidence"]["preflight"];
    let mut display = input.clone();
    display.target_label = format!("本机 · {}", input.target_device_id);
    display.confirm_label = "确认执行".into();
    display.impact_note.clear();
    display.title = "域名加速".into();
    display.summary = match op["action_id"].as_str() {
        Some("remote.upgrade.run") => {
            let field = |name: &str| preview[name].as_str()
                .filter(|v| !v.is_empty() && v.len() <= 128 && v.bytes().all(|b|
                    b.is_ascii_alphanumeric() || b".-_+/@:".contains(&b)))
                .ok_or_else(|| format!("远端升级预览缺少有效的 {name}"));
            let target = field("target")?;
            let port = preview["port"].as_u64().filter(|n| (1..=65535).contains(n))
                .ok_or("缺少 SSH 端口")?;
            let node = field("node_id")?;
            let expected = format!("remote:ssh:{}:{port}#node={node}", target.to_ascii_lowercase());
            if expected != input.target_device_id || preview["component"] != "agent"
                || !node.bytes().all(|b| b.is_ascii_digit()) {
                return Err("远端设备或升级组件不匹配，请重新预览".into());
            }
            let from = field("version")?;
            let to = field("target_version")?;
            let channel = field("channel")?;
            display.title = "远端 Agent 升级".into();
            display.target_label = format!("{target}:{port} · 节点 {node}");
            display.confirm_label = "确认升级".into();
            display.impact_note = "管理服务将重启，连接可能短暂中断。仅提交一次，随后需核验版本和原节点身份。".into();
            format!("MyNet Agent  {from} → {to}（{channel}）\n保留节点身份和配置，不安装 LuCI，不重新认领。")
        }
        Some("network.task.cancel") => {
            let task = cancellation_task(preview, &input.target_device_id)?;
            display.title = "取消后台巡检".into();
            display.target_label = format!("本机巡检 · {task}");
            display.confirm_label = "取消巡检".into();
            display.impact_note = "将停止剩余检查，已完成的检查不会撤销。".into();
            format!("停止巡检任务 {task}？")
        }
        Some("local.accel.toggle") => match preview["target_enabled"].as_bool() {
            Some(true) => "开启本机域名加速，已配置域名将使用加速策略。".into(),
            Some(false) => "关闭本机域名加速，保留域名列表。".into(),
            None => return Err("未找到目标开关状态".into()),
        },
        Some("local.accel.domains.manage") => {
            let (verb, key) = match preview["action"].as_str() {
                Some("add") => ("添加", "added_domains"),
                Some("remove") => ("移除", "removed_domains"),
                _ => return Err("请重新生成域名变更预览".into()),
            };
            let domains = preview[key].as_array().ok_or("缺少域名变更清单")?;
            if domains.is_empty() { return Err("没有需要变更的域名".into()); }
            let labels = domains.iter().filter_map(|d| d.as_str()).collect::<Vec<_>>();
            format!("{} {} 个加速域名：{}", verb, domains.len(), labels.join("、"))
        }
        Some("local.repair.restart_gnb") | Some("local.repair.apply_config") | Some("local.repair.run") => {
            display.title = "组网服务".into();
            match preview["action_id"].as_str() {
                Some("restart-gnb") => "重启本机 GNB 组网服务，当前隧道会短暂断开。".into(),
                Some("apply-config") => "重新应用本机当前组网配置，路由和连接可能短暂变化。".into(),
                _ => return Err("请在诊断页核对修复操作".into()),
            }
        }
        _ => return Err("请在对应的设备管理页确认此操作".into()),
    };
    Ok(display)
}

pub fn confirm_and_execute_interactive(
    api: &LocalApiClient,
    input: &AssistantConfirmExecuteInput,
) -> Result<AssistantConfirmExecuteOutput, String> {
    let addr = api.base().parse::<std::net::SocketAddr>().ok();
    if !addr.is_some_and(|a| a.ip().is_loopback()) && api.base() != "localhost:8096" {
        return Err("可信确认仅用于本机服务".into());
    }
    let token = interactive_token(api)
        .ok_or_else(|| "请先授权本机可信助手".to_string())?;
    run_dialog(api, &token, input)
}

pub(crate) fn interactive_token(api: &LocalApiClient) -> Option<String> {
    #[cfg(not(target_os = "macos"))]
    let _ = api;
    let token = read_assistant_token();
    // The macOS system service owns /opt/mynet/var (0700). Only request
    // elevation for the installed daemon, after an explicit confirmation.
    #[cfg(target_os = "macos")]
    let token = token.or_else(|| {
        if api.base() != "127.0.0.1:8096" && api.base() != "localhost:8096" {
            return None;
        }
        let result = Command::new("/usr/bin/osascript")
            .arg("-e")
            .arg(r#"do shell script "/bin/cat /opt/mynet/var/assistant-operator.token" with administrator privileges"#)
            .output().ok()?;
        if !result.status.success() { return None; }
        let value = String::from_utf8(result.stdout).ok()?.trim().to_owned();
        (value.len() == 64 && value.bytes().all(|c| c.is_ascii_hexdigit())).then_some(value)
    });
    token
}

pub(crate) fn run_dialog(api: &LocalApiClient, token: &str, input: &AssistantConfirmExecuteInput) -> Result<AssistantConfirmExecuteOutput, String> {
    run_dialog_guarded(api, token, input, || true)
}

pub(crate) fn run_dialog_guarded(
    api: &LocalApiClient, token: &str, input: &AssistantConfirmExecuteInput,
    authorized: impl Fn() -> bool,
) -> Result<AssistantConfirmExecuteOutput, String> {
    let display = native_preview(api, token, input)?;
    let confirmed = authorized() && prompt_native_confirmation(&display)? && authorized();
    if !confirmed {
        let (status, _) = post_with_bearer(api, token, ASSISTANT_CANCEL_PATH, &serde_json::json!({
            "operation_id": input.operation_id, "actor_id": input.actor_id, "session_id": input.session_id,
        }))?;
        if status != 200 { return Err("未确认升级，取消回执不可用，请核验原操作".into()); }
        return Ok(AssistantConfirmExecuteOutput {
            success: false,
            cancelled: true,
            channel: "desktop_native".to_string(),
            operation_id: input.operation_id.clone(),
            state: "cancelled".to_string(),
            verified: false,
            revision: 0,
            code: "user_cancelled".to_string(),
            message: "已取消操作".to_string(),
            result: serde_json::Value::Null,
            recovery_spec: serde_json::Value::Null,
        });
    }
    let event_id = generate_host_event_id();
    confirm_and_execute_with_token(api, token, input, &event_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::{Ipv4Addr, SocketAddr, TcpListener};
    use std::sync::{Arc, Mutex};
    use std::thread;

    #[test]
    fn cancellation_binds_running_task_to_stored_target() {
        let id = "abcdef0123456789abcdef0123456789";
        let mut v = serde_json::json!({"task_id":id, "task_status":{"task_id":id, "state":"running"}});
        let target = format!("network:task={id}");
        assert_eq!(cancellation_task(&v, &target).unwrap(), id);
        assert!(cancellation_task(&v, "network:task=other").is_err());
        v["task_status"]["state"] = "completed".into();
        assert!(cancellation_task(&v, &target).is_err());
    }

    #[test]
    fn strip_sensitive_fields_removes_nonce_recursively() {
        let mut v = serde_json::json!({
            "success": true,
            "confirmation_nonce": "secret-nonce",
            "nested": { "assistant_token": "tok-123", "ok": 1 }
        });
        strip_sensitive_fields(&mut v);
        assert!(v.get("confirmation_nonce").is_none());
        assert!(v["nested"].get("assistant_token").is_none());
        assert_eq!(v["nested"]["ok"], 1);
    }

    #[test]
    fn confirm_and_execute_keeps_nonce_in_rust_and_sends_bearer() {
        let listener = TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0))).unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let captured = Arc::new(Mutex::new(Vec::<(String, Option<String>, String)>::new()));
        let cap_clone = Arc::clone(&captured);

        thread::spawn(move || {
            let responses = [
                r#"{"success":true,"operation_id":"op-1","revision":2,"state":"awaiting_confirm","confirmation_nonce":"nonce-secret-xyz"}"#,
                r#"{"success":true,"operation_id":"op-1","revision":5,"state":"succeeded","verified":true,"result":{"enabled":false}}"#,
            ];
            for body in responses {
                let (mut stream, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut req_line = String::new();
                let _ = reader.read_line(&mut req_line);
                let mut auth = None;
                let mut clen = 0usize;
                loop {
                    let mut line = String::new();
                    let n = reader.read_line(&mut line).unwrap_or(0);
                    if n == 0 || line == "\r\n" || line == "\n" {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("authorization") {
                            auth = Some(v.trim().to_string());
                        } else if k.trim().eq_ignore_ascii_case("content-length") {
                            clen = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut req_body = vec![0u8; clen];
                if clen > 0 {
                    let _ = reader.read_exact(&mut req_body);
                }
                cap_clone.lock().unwrap().push((
                    req_line.trim().to_string(),
                    auth,
                    String::from_utf8_lossy(&req_body).to_string(),
                ));
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(resp.as_bytes());
                let _ = stream.flush();
            }
        });

        let api = LocalApiClient::new(&addr);
        let input = AssistantConfirmExecuteInput {
            operation_id: "op-1".to_string(),
            actor_id: "desktop-user".to_string(),
            session_id: "sess-1".to_string(),
            target_device_id: "local:fp-1".to_string(),
            normalized_params_digest: "digest-1".to_string(),
            pre_state_version: "pre-1".to_string(),
            idempotency_key: Some("idem-1".to_string()),
            title: "关闭 DNS 加速".to_string(),
            target_label: "本机".to_string(),
            summary: "关闭后将使用系统默认 DNS。".to_string(),
            impact_note: String::new(),
            confirm_label: "确认关闭".to_string(),
        };

        let out = confirm_and_execute_with_token(&api, "strong-secret-token-123456", &input, "host-dialog-001")
            .expect("confirm+execute ok");
        assert!(out.success);
        assert!(out.verified);
        assert_eq!(out.state, "succeeded");
        let serialized = serde_json::to_string(&out).unwrap();
        assert!(!serialized.contains("nonce-secret-xyz"));
        assert!(!serialized.contains("strong-secret-token-123456"));

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 2);
        assert!(reqs[0].0.starts_with("POST /api/v1/assistant/operations/confirm "));
        assert_eq!(reqs[0].1.as_deref(), Some("Bearer strong-secret-token-123456"));
        assert!(reqs[0].2.contains("\"host_dialog_confirm\""));
        assert!(reqs[1].0.starts_with("POST /api/v1/assistant/operations/execute "));
        assert!(reqs[1].2.contains("\"nonce-secret-xyz\""));
    }
}

#[cfg(all(test, target_os = "macos"))]
#[test]
#[ignore = "Interactive only. Requires a temporary console daemon on 18096."]
fn isolated_desktop_confirmation() {
    let api = LocalApiClient::new("127.0.0.1:18096");
    let client = reqwest::blocking::Client::builder().no_proxy().build().unwrap();
    let host = std::env::var("MYNET_HOME").unwrap();
    assert!(host.starts_with("/private/tmp/mynet-assistant-"));
    let domain = "assistant-check.example";
    for (action, cancel) in [("add", true), ("add", false), ("remove", false)] {
        let response: serde_json::Value = client.post(api.route_url("/api/v1/assistant/operations/preview"))
            .json(&serde_json::json!({"name":"local.accel.domains.manage","session_id":"native-check",
                "arguments":{"action":action,"domains":[domain]}}))
            .send().unwrap().json().unwrap();
        assert_eq!(response["success"],true);
        let p = &response["preview"];
        let input: AssistantConfirmExecuteInput = serde_json::from_value(serde_json::json!({
            "actor_id":"local-user","session_id":"native-check","operation_id":p["operation_id"],
            "target_device_id":p["target_identity"],"normalized_params_digest":p["normalized_params_digest"],
            "pre_state_version":p["pre_state_version"],"title":"ignored"
        })).unwrap();
        eprintln!("native prompt: {action}, expect cancel={cancel}");
        let result = confirm_and_execute_interactive(&api,&input).unwrap();
        assert_eq!(result.cancelled,cancel);
        if !cancel { assert!(result.success && result.verified, "state={}", result.state); }
        let state: serde_json::Value = client.get(api.route_url("/api/v1/acceleration")).send().unwrap().json().unwrap();
        assert_eq!(state["success"],true);
        let present = state["data"]["custom_domains"].as_array().is_some_and(|v|v.iter().any(|d|d==domain));
        assert_eq!(present, !cancel && action=="add");
        eprintln!("readback: present={present}");
    }
}
