use reqwest::blocking::Client;
use reqwest::header::{CONTENT_TYPE, ORIGIN};
use reqwest::StatusCode;
use serde::{Deserialize, Serialize};
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr};
use std::time::Duration;

/// 默认本机 API 端口（SSOT：mynetd DefaultLocalAPI = 8096）。
pub const DEFAULT_LOCAL_API_PORT: u16 = 8096;
pub const ENV_LOCAL_API: &str = "MYNET_LOCAL_API";

pub const NODE_STATUS_PATH: &str = "/api/v1/node-status";
pub const COMMAND_PATH: &str = "/api/v1/command";

pub const PANEL_PATH: &str = "/gui/";
pub const DIAG_PATH: &str = "/gui/diagnostics";
pub const ACCEL_PATH: &str = "/gui/acceleration";

/// 与 mynet_tray/status.go 对齐的响应体读取上限。
pub const MAX_STATUS_BODY_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_CMD_BODY_BYTES: usize = 1024 * 1024;

const PROBE_TIMEOUT: Duration = Duration::from_secs(2);
const CMD_TIMEOUT: Duration = Duration::from_secs(90);

pub fn default_local_api() -> String {
    format!("{}:{DEFAULT_LOCAL_API_PORT}", Ipv4Addr::LOCALHOST)
}

/// 解析并规范化本机 API host:port（支持 MYNET_LOCAL_API 环境变量覆盖）。
pub fn resolve_api_base(env_value: Option<&str>) -> String {
    let Some(raw) = env_value else {
        return default_local_api();
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return default_local_api();
    }
    let without_scheme = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))
        .unwrap_or(trimmed);
    let authority = without_scheme.split('/').next().unwrap_or("").trim();
    if authority.is_empty() {
        default_local_api()
    } else {
        authority.to_string()
    }
}

pub fn api_base_from_env() -> String {
    let val = std::env::var(ENV_LOCAL_API).ok();
    resolve_api_base(val.as_deref())
}

pub fn origin_url(base: &str) -> String {
    format!("http://{base}")
}

pub fn route_url(base: &str, path: &str) -> String {
    if path.starts_with('/') {
        format!("http://{base}{path}")
    } else {
        format!("http://{base}/{path}")
    }
}

/// 校验并规范化虚拟 IP（非法或空串返回 None）。
pub fn valid_overlay_ip(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    trimmed.parse::<IpAddr>().ok().map(|ip| ip.to_string())
}

/// 清洗用于展示的单行文本：移除控制字符、压缩空白并按字符截断。
pub fn safe_text(input: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    let mut cleaned = String::with_capacity(input.len());
    let mut prev_space = false;
    for ch in input.chars() {
        if matches!(ch, '\n' | '\r' | '\t') || ch.is_whitespace() {
            if !prev_space && !cleaned.is_empty() {
                cleaned.push(' ');
            }
            prev_space = true;
            continue;
        }
        if ch.is_control() || ch == '\u{FFFD}' {
            continue;
        }
        cleaned.push(ch);
        prev_space = false;
    }
    let trimmed = cleaned.trim();
    let count = trimmed.chars().count();
    if count <= max_chars {
        return trimmed.to_string();
    }
    if max_chars == 1 {
        return "…".to_string();
    }
    let mut out: String = trimmed.chars().take(max_chars - 1).collect();
    out.push('…');
    out
}

/// node-status 的 wire state 归类。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NodeState {
    Running,
    Degraded,
    Failed,
    Stopped,
    Other(String),
}

impl NodeState {
    pub fn from_wire(raw: &str) -> Self {
        match raw {
            "RUNNING" => Self::Running,
            "DEGRADED" => Self::Degraded,
            "FAILED" => Self::Failed,
            "STOPPED" => Self::Stopped,
            other => Self::Other(other.to_string()),
        }
    }
}

/// 节点事实（Up=true, Valid=true）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NodeFact {
    pub raw_state: String,
    pub state: NodeState,
    pub process_up: bool,
    pub overlay_ip: Option<String>,
    pub one_line: String,
}

/// 结合 state + process_up 得出的有效隧道连接态（对齐 mynet_tray/status.go eventFromProbe）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EffectiveTunnelState {
    Connected,
    Degraded,
    Failed,
    Stopped,
}

impl NodeFact {
    pub fn effective_state(&self) -> EffectiveTunnelState {
        match self.state {
            NodeState::Running if self.process_up => EffectiveTunnelState::Connected,
            NodeState::Degraded if self.process_up => EffectiveTunnelState::Degraded,
            NodeState::Failed if self.process_up => EffectiveTunnelState::Failed,
            _ => EffectiveTunnelState::Stopped,
        }
    }
}

/// GET /api/v1/node-status 的严格三态判定。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbeOutcome {
    /// 本机 API 无响应（连接失败 / 超时）。
    ServiceDown,
    /// 本机 API 有响应，但非 200 / 超限 / 非法 JSON / success != true / 缺 data。
    InvalidResponse { reason: String },
    /// 拿到可信的节点事实信封。
    NodeFact(NodeFact),
}

/// 隧道启停操作（固定 POST /api/v1/command，不写死驱动名）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TunnelOp {
    Start,
    Stop,
}

impl TunnelOp {
    pub fn argv(self) -> &'static [&'static str] {
        match self {
            Self::Start => &["service", "start"],
            Self::Stop => &["service", "stop"],
        }
    }

    pub fn busy_label(self) -> &'static str {
        match self {
            Self::Start => "正在连接…",
            Self::Stop => "正在断开…",
        }
    }
}

impl ProbeOutcome {
    pub fn is_ready_for_gui(&self) -> bool {
        matches!(self, Self::NodeFact(_))
    }

    pub fn kind_str(&self) -> &'static str {
        match self {
            Self::ServiceDown => "service_down",
            Self::InvalidResponse { .. } => "invalid_response",
            Self::NodeFact(_) => "node_fact",
        }
    }

    pub fn summary(&self) -> String {
        match self {
            Self::ServiceDown => {
                "无法连接到本机 MyNet 服务，请确认 mynetd 已启动。".to_string()
            }
            Self::InvalidResponse { reason } => {
                format!("本机服务响应异常（{}）。", safe_text(reason, 64))
            }
            Self::NodeFact(fact) => match fact.effective_state() {
                EffectiveTunnelState::Connected => match &fact.overlay_ip {
                    Some(ip) => format!("隧道已连接（{ip}）"),
                    None => "隧道已连接".to_string(),
                },
                EffectiveTunnelState::Degraded => "隧道连接降级".to_string(),
                EffectiveTunnelState::Failed => "隧道连接异常".to_string(),
                EffectiveTunnelState::Stopped => "本机服务在线，隧道未连接".to_string(),
            },
        }
    }

    /// 托盘只读状态行文案。
    pub fn tray_status_label(&self) -> String {
        match self {
            Self::ServiceDown => "状态：本机服务未启动".to_string(),
            Self::InvalidResponse { .. } => "状态：服务响应异常".to_string(),
            Self::NodeFact(fact) => match fact.effective_state() {
                EffectiveTunnelState::Connected => match &fact.overlay_ip {
                    Some(ip) => format!("状态：已连接 ({ip})"),
                    None => "状态：已连接".to_string(),
                },
                EffectiveTunnelState::Degraded => match &fact.overlay_ip {
                    Some(ip) => format!("状态：连接降级 ({ip})"),
                    None => "状态：连接降级".to_string(),
                },
                EffectiveTunnelState::Failed => "状态：连接异常".to_string(),
                EffectiveTunnelState::Stopped => "状态：未连接".to_string(),
            },
        }
    }

    /// 托盘「连接/断开隧道」合并项的文案、可点性与目标动作。
    pub fn tunnel_action(&self) -> (&'static str, bool, Option<TunnelOp>) {
        match self {
            Self::ServiceDown | Self::InvalidResponse { .. } => ("连接隧道", false, None),
            Self::NodeFact(fact) => match fact.effective_state() {
                EffectiveTunnelState::Connected | EffectiveTunnelState::Degraded => {
                    ("断开隧道", true, Some(TunnelOp::Stop))
                }
                EffectiveTunnelState::Failed | EffectiveTunnelState::Stopped => {
                    ("连接隧道", true, Some(TunnelOp::Start))
                }
            },
        }
    }
}

/// 返回给前端冷启动页的探活结果。
#[derive(Debug, Clone, Serialize)]
pub struct ProbePayload {
    pub ready: bool,
    pub kind: String,
    pub summary: String,
    pub api_base: String,
    pub gui_url: String,
    pub node_state: Option<String>,
    pub process_up: Option<bool>,
    pub overlay_ip: Option<String>,
}

#[derive(Deserialize)]
struct NodeStatusEnvelope {
    #[serde(default)]
    success: bool,
    data: Option<NodeStatusData>,
}

#[derive(Deserialize)]
struct NodeStatusData {
    #[serde(default)]
    state: String,
    #[serde(default)]
    one_line: String,
    #[serde(default)]
    process_up: bool,
    #[serde(default)]
    overlay_ip: String,
}

#[derive(Serialize)]
struct CommandRequest<'a> {
    argv: &'a [&'a str],
}

#[derive(Deserialize)]
struct CommandEnvelope {
    #[serde(default)]
    success: bool,
    #[serde(default)]
    message: String,
}

pub struct LocalApiClient {
    base: String,
    probe_client: Client,
    cmd_client: Client,
}

impl LocalApiClient {
    pub fn from_env() -> Self {
        Self::new(api_base_from_env())
    }

    pub fn new(base: impl Into<String>) -> Self {
        let base = resolve_api_base(Some(&base.into()));
        let probe_client = Client::builder()
            .timeout(PROBE_TIMEOUT)
            .no_proxy()
            .build()
            .expect("failed to build local API probe client");
        let cmd_client = Client::builder()
            .timeout(CMD_TIMEOUT)
            .no_proxy()
            .build()
            .expect("failed to build local API command client");
        Self {
            base,
            probe_client,
            cmd_client,
        }
    }

    pub fn base(&self) -> &str {
        &self.base
    }

    pub fn origin(&self) -> String {
        origin_url(&self.base)
    }

    pub fn gui_url(&self) -> String {
        route_url(&self.base, PANEL_PATH)
    }

    pub fn route_url(&self, path: &str) -> String {
        route_url(&self.base, path)
    }

    /// GET /api/v1/node-status，携带 Origin 头并做严格三态判定。
    pub fn probe_node_status(&self) -> ProbeOutcome {
        let url = self.route_url(NODE_STATUS_PATH);
        let resp = match self
            .probe_client
            .get(&url)
            .header(ORIGIN, self.origin())
            .send()
        {
            Ok(r) => r,
            Err(_) => return ProbeOutcome::ServiceDown,
        };

        let status = resp.status();
        if status != StatusCode::OK {
            return ProbeOutcome::InvalidResponse {
                reason: format!("HTTP {}", status.as_u16()),
            };
        }

        let mut buf = Vec::new();
        let read_limit = (MAX_STATUS_BODY_BYTES + 1) as u64;
        if resp.take(read_limit).read_to_end(&mut buf).is_err() {
            return ProbeOutcome::InvalidResponse {
                reason: "读取响应体失败".to_string(),
            };
        }
        if buf.len() > MAX_STATUS_BODY_BYTES {
            return ProbeOutcome::InvalidResponse {
                reason: "响应体超过上限".to_string(),
            };
        }

        let env: NodeStatusEnvelope = match serde_json::from_slice(&buf) {
            Ok(v) => v,
            Err(_) => {
                return ProbeOutcome::InvalidResponse {
                    reason: "JSON 解析失败".to_string(),
                };
            }
        };

        if !env.success {
            return ProbeOutcome::InvalidResponse {
                reason: "success=false".to_string(),
            };
        }

        let Some(data) = env.data else {
            return ProbeOutcome::InvalidResponse {
                reason: "缺少 data 字段".to_string(),
            };
        };

        let state = NodeState::from_wire(&data.state);
        ProbeOutcome::NodeFact(NodeFact {
            raw_state: data.state,
            state,
            process_up: data.process_up,
            overlay_ip: valid_overlay_ip(&data.overlay_ip),
            one_line: safe_text(&data.one_line, 96),
        })
    }

    pub fn probe_payload(&self) -> ProbePayload {
        let outcome = self.probe_node_status();
        let (node_state, process_up, overlay_ip) = match &outcome {
            ProbeOutcome::NodeFact(f) => (
                Some(f.raw_state.clone()),
                Some(f.process_up),
                f.overlay_ip.clone(),
            ),
            _ => (None, None, None),
        };
        ProbePayload {
            ready: outcome.is_ready_for_gui(),
            kind: outcome.kind_str().to_string(),
            summary: outcome.summary(),
            api_base: self.base.clone(),
            gui_url: self.gui_url(),
            node_state,
            process_up,
            overlay_ip,
        }
    }

    /// 隧道启停：固定 POST /api/v1/command，argv 为 ["service", "start"|"stop"]，
    /// 不打 /api/v1/config/connect，不写死驱动名。
    pub fn run_tunnel_op(&self, op: TunnelOp) -> Result<(), String> {
        let url = self.route_url(COMMAND_PATH);
        let payload = CommandRequest { argv: op.argv() };
        let resp = self
            .cmd_client
            .post(&url)
            .header(ORIGIN, self.origin())
            .header(CONTENT_TYPE, "application/json")
            .json(&payload)
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;

        let status = resp.status();
        if status == StatusCode::CONFLICT {
            return Err("已有操作正在进行，请稍后再试".to_string());
        }

        let mut buf = Vec::new();
        let read_limit = (MAX_CMD_BODY_BYTES + 1) as u64;
        resp.take(read_limit)
            .read_to_end(&mut buf)
            .map_err(|_| "读取本机服务响应失败".to_string())?;

        if buf.len() > MAX_CMD_BODY_BYTES {
            return Err("本机服务返回了不可识别的响应".to_string());
        }

        let env: CommandEnvelope = serde_json::from_slice(&buf)
            .map_err(|_| "本机服务返回了不可识别的响应".to_string())?;

        if !status.is_success() || !env.success {
            let msg = safe_text(&env.message, 96);
            if msg.is_empty() {
                return Err(format!("本机服务拒绝了该操作（HTTP {}）", status.as_u16()));
            }
            return Err(msg);
        }

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::{SocketAddr, TcpListener};
    use std::sync::{Arc, Mutex};
    use std::thread;

    #[derive(Debug, Clone)]
    struct CapturedRequest {
        request_line: String,
        origin: Option<String>,
        body: String,
    }

    fn spawn_test_server(
        status_line: &'static str,
        response_body: &'static str,
    ) -> (String, Arc<Mutex<Option<CapturedRequest>>>) {
        let bind_addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let listener = TcpListener::bind(bind_addr).expect("bind test server");
        let addr = listener.local_addr().expect("local addr").to_string();
        let captured = Arc::new(Mutex::new(None));
        let captured_clone = Arc::clone(&captured);

        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut reader = BufReader::new(stream.try_clone().expect("clone stream"));
                let mut request_line = String::new();
                let _ = reader.read_line(&mut request_line);

                let mut origin = None;
                let mut content_length: usize = 0;
                loop {
                    let mut line = String::new();
                    let n = reader.read_line(&mut line).unwrap_or(0);
                    if n == 0 || line == "\r\n" || line == "\n" {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        let key = k.trim().to_ascii_lowercase();
                        let val = v.trim().to_string();
                        if key == "origin" {
                            origin = Some(val);
                        } else if key == "content-length" {
                            content_length = val.parse().unwrap_or(0);
                        }
                    }
                }

                let mut body_bytes = vec![0u8; content_length];
                if content_length > 0 {
                    let _ = reader.read_exact(&mut body_bytes);
                }
                let body = String::from_utf8_lossy(&body_bytes).to_string();

                *captured_clone.lock().unwrap() = Some(CapturedRequest {
                    request_line: request_line.trim().to_string(),
                    origin,
                    body,
                });

                let resp = format!(
                    "HTTP/1.1 {status_line}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{response_body}",
                    response_body.len()
                );
                let _ = stream.write_all(resp.as_bytes());
                let _ = stream.flush();
            }
        });

        (addr, captured)
    }

    #[test]
    fn resolve_api_base_defaults_and_overrides() {
        let host = Ipv4Addr::LOCALHOST;
        let expected_default = format!("{host}:8096");
        let custom = format!("{host}:18096");
        let custom_http = format!("http://{host}:18096/");

        assert_eq!(resolve_api_base(None), expected_default);
        assert_eq!(resolve_api_base(Some("")), expected_default);
        assert_eq!(resolve_api_base(Some("   ")), expected_default);
        assert_eq!(resolve_api_base(Some(&custom)), custom);
        assert_eq!(resolve_api_base(Some(&custom_http)), custom);
        assert_eq!(
            resolve_api_base(Some("http://localhost:18096/gui/")),
            "localhost:18096"
        );
    }

    #[test]
    fn probe_service_down_when_port_closed() {
        let bind_addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let listener = TcpListener::bind(bind_addr).unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        drop(listener);

        let client = LocalApiClient::new(addr);
        let outcome = client.probe_node_status();
        assert_eq!(outcome, ProbeOutcome::ServiceDown);
        assert!(!outcome.is_ready_for_gui());
        assert_eq!(outcome.tray_status_label(), "状态：本机服务未启动");
        assert_eq!(outcome.tunnel_action(), ("连接隧道", false, None));
    }

    #[test]
    fn probe_invalid_response_on_non_200_and_bad_envelope() {
        let cases = [
            ("500 Internal Server Error", r#"{"success":false,"message":"err"}"#),
            ("403 Forbidden", r#"{"success":false,"message":"invalid origin"}"#),
            ("200 OK", "not-json"),
            ("200 OK", r#"{"success":false,"data":{"state":"RUNNING","process_up":true}}"#),
            ("200 OK", r#"{"success":true}"#),
        ];

        for (status, body) in cases {
            let (addr, captured) = spawn_test_server(status, body);
            let client = LocalApiClient::new(&addr);
            let outcome = client.probe_node_status();
            assert!(
                matches!(outcome, ProbeOutcome::InvalidResponse { .. }),
                "expected InvalidResponse for ({status}, {body}), got {outcome:?}"
            );
            assert!(!outcome.is_ready_for_gui());
            assert_eq!(outcome.tray_status_label(), "状态：服务响应异常");
            assert_eq!(outcome.tunnel_action(), ("连接隧道", false, None));

            let req = captured.lock().unwrap().clone().expect("request captured");
            assert_eq!(req.origin.as_deref(), Some(format!("http://{addr}").as_str()));
        }
    }

    #[test]
    fn probe_node_fact_running_degraded_failed_stopped() {
        let (addr, captured) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"state":"RUNNING","process_up":true,"overlay_ip":"10.0.0.10","one_line":"已连接"}}"#,
        );
        let client = LocalApiClient::new(&addr);
        let outcome = client.probe_node_status();
        match &outcome {
            ProbeOutcome::NodeFact(f) => {
                assert_eq!(f.state, NodeState::Running);
                assert!(f.process_up);
                assert_eq!(f.overlay_ip.as_deref(), Some("10.0.0.10"));
                assert_eq!(f.effective_state(), EffectiveTunnelState::Connected);
            }
            other => panic!("expected NodeFact, got {other:?}"),
        }
        assert!(outcome.is_ready_for_gui());
        assert_eq!(outcome.tray_status_label(), "状态：已连接 (10.0.0.10)");
        assert_eq!(outcome.tunnel_action(), ("断开隧道", true, Some(TunnelOp::Stop)));
        let req = captured.lock().unwrap().clone().expect("request captured");
        assert_eq!(req.request_line, "GET /api/v1/node-status HTTP/1.1");
        assert_eq!(req.origin.as_deref(), Some(format!("http://{addr}").as_str()));

        let (addr, _) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"state":"RUNNING","process_up":false,"overlay_ip":"invalid-ip","one_line":"进程已退出"}}"#,
        );
        let outcome = LocalApiClient::new(&addr).probe_node_status();
        match &outcome {
            ProbeOutcome::NodeFact(f) => {
                assert_eq!(f.state, NodeState::Running);
                assert!(!f.process_up);
                assert_eq!(f.overlay_ip, None);
                assert_eq!(f.effective_state(), EffectiveTunnelState::Stopped);
            }
            other => panic!("expected NodeFact, got {other:?}"),
        }
        assert_eq!(outcome.tray_status_label(), "状态：未连接");
        assert_eq!(outcome.tunnel_action(), ("连接隧道", true, Some(TunnelOp::Start)));

        let (addr, _) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"state":"DEGRADED","process_up":true,"overlay_ip":"10.0.0.11","one_line":"降级"}}"#,
        );
        let outcome = LocalApiClient::new(&addr).probe_node_status();
        assert_eq!(outcome.tray_status_label(), "状态：连接降级 (10.0.0.11)");
        assert_eq!(outcome.tunnel_action(), ("断开隧道", true, Some(TunnelOp::Stop)));

        let (addr, _) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"state":"FAILED","process_up":true,"overlay_ip":"","one_line":"握手失败"}}"#,
        );
        let outcome = LocalApiClient::new(&addr).probe_node_status();
        assert_eq!(outcome.tray_status_label(), "状态：连接异常");
        assert_eq!(outcome.tunnel_action(), ("连接隧道", true, Some(TunnelOp::Start)));

        let (addr, _) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"state":"FAILED","process_up":false,"overlay_ip":"","one_line":""}}"#,
        );
        let outcome = LocalApiClient::new(&addr).probe_node_status();
        assert_eq!(outcome.tray_status_label(), "状态：未连接");

        let (addr, _) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"state":"STOPPED","process_up":false,"overlay_ip":"10.0.0.12","one_line":"已停止"}}"#,
        );
        let outcome = LocalApiClient::new(&addr).probe_node_status();
        assert_eq!(outcome.tray_status_label(), "状态：未连接");
        assert_eq!(outcome.tunnel_action(), ("连接隧道", true, Some(TunnelOp::Start)));
    }

    #[test]
    fn tunnel_command_uses_service_start_stop_and_origin() {
        let (addr, captured) = spawn_test_server("200 OK", r#"{"success":true,"data":{}}"#);
        let client = LocalApiClient::new(&addr);
        client.run_tunnel_op(TunnelOp::Start).expect("start ok");
        let req = captured.lock().unwrap().clone().expect("captured start");
        assert_eq!(req.request_line, "POST /api/v1/command HTTP/1.1");
        assert_eq!(req.origin.as_deref(), Some(format!("http://{addr}").as_str()));
        let parsed: serde_json::Value = serde_json::from_str(&req.body).unwrap();
        assert_eq!(parsed, serde_json::json!({"argv": ["service", "start"]}));

        let (addr, captured) = spawn_test_server("200 OK", r#"{"success":true,"data":{}}"#);
        let client = LocalApiClient::new(&addr);
        client.run_tunnel_op(TunnelOp::Stop).expect("stop ok");
        let req = captured.lock().unwrap().clone().expect("captured stop");
        assert_eq!(req.request_line, "POST /api/v1/command HTTP/1.1");
        assert_eq!(req.origin.as_deref(), Some(format!("http://{addr}").as_str()));
        let parsed: serde_json::Value = serde_json::from_str(&req.body).unwrap();
        assert_eq!(parsed, serde_json::json!({"argv": ["service", "stop"]}));

        let (addr, _) = spawn_test_server("409 Conflict", r#"{"success":false,"message":"busy"}"#);
        let err = LocalApiClient::new(&addr)
            .run_tunnel_op(TunnelOp::Start)
            .unwrap_err();
        assert!(err.contains("已有操作正在进行"));

        let (addr, _) = spawn_test_server(
            "200 OK",
            r#"{"success":false,"message":"当前节点未获准启动"}"#,
        );
        let err = LocalApiClient::new(&addr)
            .run_tunnel_op(TunnelOp::Start)
            .unwrap_err();
        assert_eq!(err, "当前节点未获准启动");
    }
}
