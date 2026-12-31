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
pub const DAEMON_QUIT_PATH: &str = "/api/v1/daemon/quit";
pub const ACCEL_STATUS_PATH: &str = "/api/v1/acceleration/status";
pub const ACCEL_INSTALL_PATH: &str = "/api/v1/acceleration/install";
pub const ACCEL_CONFIG_PATH: &str = "/api/v1/acceleration";
pub const ACCEL_APPLY_PATH: &str = "/api/v1/acceleration/apply";
pub const ACCEL_RESTART_PATH: &str = "/api/v1/acceleration/restart";
pub const UPGRADE_STATUS_PATH: &str = "/api/v1/upgrade/status";
pub const UPGRADE_PLAN_PATH: &str = "/api/v1/upgrade/plan";
pub const UPGRADE_CHECK_PATH: &str = "/api/v1/upgrade/check";
pub const UPGRADE_CONFIG_PATH: &str = "/api/v1/upgrade/config";
pub const UPGRADE_CLIENT_HELLO_PATH: &str = "/api/v1/upgrade/client-hello";

pub const PANEL_PATH: &str = "/gui/lite";
pub const PRO_PANEL_PATH: &str = "/gui/local/home";
const MODE_PATH: &str = "/api/v1/ui/mode";
pub const CLOUD_NODES_PATH: &str = "/gui/cloud/nodes";
pub const DIAG_PATH: &str = "/gui/diagnostics";
pub const ACCEL_PATH: &str = "/gui/acceleration";

/// 与 mynet_tray/status.go 对齐的响应体读取上限。
pub const MAX_STATUS_BODY_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_CMD_BODY_BYTES: usize = 1024 * 1024;

const ACCEL_UNAVAILABLE: &str = "无法校验云端 AI 加速权限";
const EXECUTOR_TIMEOUT: Duration = Duration::from_secs(12);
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
    pub tun_iface: String,
    pub peers_total: usize,
    pub peers_routed: usize,
    pub direct_peers: usize,
    pub relay_peers: usize,
    pub uptime_sec: u64,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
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

    pub fn overlay_ip(&self) -> Option<&str> {
        match self {
            Self::NodeFact(f) => f.overlay_ip.as_deref(),
            _ => None,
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

    /// 托盘只读「网卡与对端」详情行。
    pub fn peers_menu_label(&self) -> String {
        let Self::NodeFact(fact) = self else {
            return "对端：—".to_string();
        };
        if !fact.process_up {
            return "对端：未连接".to_string();
        }
        let mut parts: Vec<String> = Vec::new();
        if !fact.tun_iface.is_empty() {
            parts.push(format!("网卡 {}", fact.tun_iface));
        }
        if fact.peers_total > 0 {
            let mut s = format!("对端 {}/{}", fact.peers_routed, fact.peers_total);
            if fact.direct_peers > 0 || fact.relay_peers > 0 {
                s.push_str(&format!("（直连 {} / 中继 {}）", fact.direct_peers, fact.relay_peers));
            }
            parts.push(s);
        }
        if parts.is_empty() {
            "对端：已就绪".to_string()
        } else {
            parts.join(" · ")
        }
    }

    /// 托盘只读「流量与运行时长」详情行。
    pub fn traffic_menu_label(&self) -> String {
        let Self::NodeFact(fact) = self else {
            return "流量：—".to_string();
        };
        if !fact.process_up {
            return "流量：—".to_string();
        }
        let mut parts: Vec<String> = Vec::new();
        if fact.rx_bytes > 0 || fact.tx_bytes > 0 {
            parts.push(format!(
                "流量 ↓{} ↑{}",
                format_bytes(fact.rx_bytes),
                format_bytes(fact.tx_bytes)
            ));
        }
        if let Some(up) = format_uptime(fact.uptime_sec) {
            parts.push(format!("运行 {up}"));
        }
        if parts.is_empty() {
            "流量：0 B".to_string()
        } else {
            parts.join(" · ")
        }
    }

    /// 当前是否允许执行「刷新路由」。
    pub fn can_refresh_routes(&self) -> bool {
        matches!(
            self,
            Self::NodeFact(f) if matches!(f.effective_state(), EffectiveTunnelState::Connected | EffectiveTunnelState::Degraded)
        )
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

/// 加速出口节点探测摘要（对齐 mynet_tray exitProbeBrief）。
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ExitProbeBrief {
    #[serde(default)]
    pub recovering: bool,
    #[serde(default)]
    pub reachable: bool,
    #[serde(default)]
    pub rtt_ms: f64,
    #[serde(default)]
    pub monitoring: bool,
}

impl ExitProbeBrief {
    pub fn menu_text(&self) -> String {
        if !self.monitoring {
            return "未监测".to_string();
        }
        if self.reachable && self.recovering {
            return "恢复确认中".to_string();
        }
        if self.reachable {
            if self.rtt_ms > 0.0 {
                format!("可达 {:.0}ms", self.rtt_ms)
            } else {
                "可达".to_string()
            }
        } else {
            "不可达".to_string()
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccelDevice {
    pub id: String,
    pub label: String,
    pub selectable: bool,
}

fn accel_devices(body: &serde_json::Value) -> Result<Vec<AccelDevice>, String> {
    if body["success"] != true || body["data"]["capability"]["effective_enabled"] != true {
        return Err("当前网络区未开启 AI 加速".into());
    }
    let mut devices = Vec::new();
    if let Some(rows) = body["data"]["devices"].as_array() {
        for row in rows {
            let Some(id) = row["node_id"].as_str() else { continue };
            if id.is_empty() || id.len() > 20 || !id.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let name = safe_text(row["node_name"].as_str().unwrap_or_default(), 36);
            let bound = row["bound"] != false;
            let selectable = bound && row["selectable"] == true;
            let suffix = if !bound { "（未绑定）" } else if !selectable { "（不可选）" } else { "" };
            let label = if name.is_empty() { id } else { &name };
            devices.push(AccelDevice {
                id: id.into(),
                label: format!("{label}{suffix}"),
                selectable,
            });
        }
    }
    Ok(devices)
}

/// 托盘加速子菜单的展示快照（对齐 mynet_tray/tray.go accelMenuTextStructured）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccelMenuSnapshot {
    pub legacy_session: bool,
    pub devices: Vec<AccelDevice>,
    pub active_id: String,
    pub available: bool,
    pub can_restart: bool,
    pub title: String,
    pub action: String,
    pub dns: String,
    pub node: String,
}

impl AccelMenuSnapshot {
    pub fn unknown() -> Self {
        Self {
            legacy_session: false,
            devices: Vec::new(),
            active_id: String::new(),
            available: false,
            can_restart: false,
            title: "加速：状态未知".to_string(),
            action: "加速状态不可用".to_string(),
            dns: "DNS：状态未知".to_string(),
            node: "加速节点：—".to_string(),
        }
    }

    pub fn from_status(
        wanted: bool,
        state: &str,
        active: bool,
        domains: usize,
        exit_probe: &ExitProbeBrief,
    ) -> Self {
        let (title, action, dns) = if state == "dns_overridden" {
            (
                "加速：已中断".to_string(),
                "重新开启加速".to_string(),
                "DNS：已被外部更改".to_string(),
            )
        } else if active {
            (
                "加速：运行中".to_string(),
                "关闭加速".to_string(),
                format!("DNS：加速 {domains} 个域名"),
            )
        } else if wanted {
            let (t, d) = match state {
                "waiting_node" => ("加速：已暂停", "DNS：等待加速设备可达"),
                "waiting_dns" => ("加速：已暂停", "DNS：等待解析可用"),
                "failed" => ("加速：启动异常", "DNS：未运行，请重试或查看诊断"),
                _ => ("加速：已暂停", "DNS：等待隧道连接"),
            };
            (t.to_string(), "启动加速".to_string(), d.to_string())
        } else {
            (
                "加速：未开启".to_string(),
                "开启加速".to_string(),
                "DNS：已停止".to_string(),
            )
        };

        Self {
            legacy_session: false,
            devices: Vec::new(),
            active_id: String::new(),
            available: true,
            can_restart: wanted,
            title,
            action,
            dns,
            node: format!("加速节点：{}", exit_probe.menu_text()),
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

fn deserialize_null_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: serde::Deserializer<'de>,
{
    Ok(Option::deserialize(deserializer)?.unwrap_or_default())
}

#[derive(Deserialize)]
struct NodeStatusEnvelope {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    success: bool,
    data: Option<NodeStatusData>,
}

#[derive(Deserialize)]
struct PeerRowWire {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    is_self: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    link: String,
}

#[derive(Deserialize)]
struct NodeStatusData {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    state: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    one_line: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    process_up: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    overlay_ip: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    tun_iface: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    peers_total: usize,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    peers_routed: usize,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    uptime_sec: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    rx_bytes: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    tx_bytes: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    peers: Vec<PeerRowWire>,
}

pub fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = KB * 1024.0;
    const GB: f64 = MB * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.1} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.0} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

pub fn format_uptime(sec: u64) -> Option<String> {
    if sec == 0 {
        return None;
    }
    let d = sec / 86400;
    let h = (sec % 86400) / 3600;
    let m = (sec % 3600) / 60;
    Some(if d > 0 {
        format!("{d}d {h}h")
    } else if h > 0 {
        format!("{h}h {m}m")
    } else if m > 0 {
        format!("{m}m")
    } else {
        format!("{sec}s")
    })
}

#[derive(Deserialize)]
struct AccelStatusEnvelope {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    success: bool,
    data: Option<AccelStatusData>,
}

#[derive(Deserialize)]
struct AccelStatusData {
    #[serde(default)]
    cloud_logged_in: bool,
    #[serde(default)]
    cloud_session_revision: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    active_exit_node_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    config: AccelConfig,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    runtime: AccelRuntime,
}

#[derive(Default, Deserialize)]
struct AccelConfig {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    enabled: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    dns_sources: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    custom_dns: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    custom_domains: Vec<String>,
}

#[derive(Default, Deserialize)]
struct AccelRuntime {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    state: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    active: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    domains: usize,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    exit_probe: ExitProbeBrief,
}

#[derive(Serialize)]
struct AccelPutRequest {
    enabled: bool,
    dns_enabled: bool,
    dns_sources: Vec<String>,
    custom_dns: Vec<String>,
    custom_domains: Vec<String>,
}

#[derive(Serialize)]
struct CommandRequest<'a> {
    argv: &'a [&'a str],
}

#[derive(Deserialize)]
struct ApiMessageEnvelope {
    #[serde(default)]
    success: bool,
    #[serde(default)]
    message: String,
}

/// 全组件版本映射单组件对齐状态。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct UpgradeManifestComponentStatus {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub required: bool,
    #[serde(default)]
    pub aligned: bool,
    #[serde(default)]
    pub expected_version: String,
    #[serde(default)]
    pub actual_version: String,
    #[serde(default)]
    pub expected_sha256: String,
    #[serde(default)]
    pub actual_sha256: String,
    #[serde(default)]
    pub delivery: String,
    #[serde(default)]
    pub reason: String,
}

/// Desktop 壳启动/重连向 mynetd 上报真实版本与二进制指纹。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ClientHelloRequest {
    pub client_type: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub desktop_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub desktop_exe_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub desktop_exe_sha256: Option<String>,
    pub tray_bundled: bool,
}

/// mynetd /api/v1/upgrade/status 返回结构。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct UpgradeStatusData {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub channel: String,
    #[serde(default)]
    pub mode: String,
    #[serde(default)]
    pub check_interval_hours: i32,
    #[serde(default)]
    pub maintenance_window: String,
    #[serde(default)]
    pub pinned_version: String,
    #[serde(default)]
    pub require_signature: bool,
    #[serde(default)]
    pub current_version: String,
    #[serde(default)]
    pub available_version: String,
    #[serde(default)]
    pub last_check_at: i64,
    #[serde(default)]
    pub last_result: String,
    #[serde(default)]
    pub last_error: String,
    #[serde(default)]
    pub pending_rollback: bool,
    #[serde(default)]
    pub install_mode: String,
    #[serde(default)]
    pub installed_product_version: String,
    #[serde(default)]
    pub target_product_version: String,
    #[serde(default)]
    pub manifest_loaded: bool,
    #[serde(default)]
    pub manifest_aligned: bool,
    #[serde(default)]
    pub misaligned_components: Vec<String>,
    #[serde(default)]
    pub manifest_components: Vec<UpgradeManifestComponentStatus>,
    #[serde(default)]
    pub mcp_tools_digest: String,
    #[serde(default)]
    pub gui_tree_sha256: String,
}

/// mynetd /api/v1/upgrade/config 写请求。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct UpgradeConfigPatch {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub check_interval_hours: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub maintenance_window: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
}

/// mynetd /api/v1/upgrade/plan 返回的统一升级计划摘要（桌面端消费，不重复求解）。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LocalUpgradeChangeData {
    #[serde(default)]
    pub package: String,
    #[serde(default)]
    pub from: String,
    #[serde(default)]
    pub to: String,
    #[serde(default)]
    pub restart: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LocalUpgradePlanData {
    #[serde(default)]
    pub plan_id: String,
    #[serde(default)]
    pub generation: String,
    #[serde(default)]
    pub channel: String,
    #[serde(default)]
    pub health: String,
    #[serde(default)]
    pub availability: String,
    #[serde(default)]
    pub strategy: String,
    #[serde(default)]
    pub problems: Vec<String>,
    #[serde(default)]
    pub warnings: Vec<String>,
    #[serde(default)]
    pub changes: Vec<LocalUpgradeChangeData>,
    #[serde(default)]
    pub expires_at: String,
    #[serde(default)]
    pub download_size: u64,
    #[serde(default)]
    pub peak_space: u64,
}

#[derive(Deserialize)]
struct UpgradePlanEnvelope {
    #[serde(default)]
    success: bool,
    data: Option<LocalUpgradePlanData>,
    #[serde(default)]
    error: String,
}

#[derive(Deserialize)]
struct UpgradeStatusEnvelope {
    #[serde(default)]
    success: bool,
    data: Option<UpgradeStatusData>,
    #[serde(default)]
    error: String,
}

const SESSION_EXPIRED: &str = "登录已失效，请重新登录";
struct DeviceCache {
    revision: String,
    result: Result<Vec<AccelDevice>, String>,
    until: Option<std::time::Instant>,
    backoff: u64,
}

pub struct LocalApiClient {
    device_cache: std::sync::Mutex<Option<DeviceCache>>,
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
            device_cache: Default::default(),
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

    pub fn expert_mode(&self) -> Option<bool> {
        let response = self
            .probe_client
            .get(self.route_url(MODE_PATH))
            .header(ORIGIN, self.origin())
            .send()
            .ok()?
            .error_for_status()
            .ok()?;
        let body: serde_json::Value = serde_json::from_reader(response.take(4096)).ok()?;
        if body["success"] != true {
            return None;
        }
        match body["data"]["mode"].as_str()? {
            "expert" => Some(true),
            "lite" => Some(false),
            _ => None,
        }
    }

    pub fn set_expert_mode(&self, expert: bool) -> Result<(), String> {
        let mode = if expert { "expert" } else { "lite" };
        self.put_json_checked(MODE_PATH, &serde_json::json!({"mode":mode,"source":"tray"}))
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
            .timeout(EXECUTOR_TIMEOUT)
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

        let mut direct_peers = 0usize;
        let mut relay_peers = 0usize;
        for peer in &data.peers {
            if peer.is_self {
                continue;
            }
            if peer.link.eq_ignore_ascii_case("direct") {
                direct_peers += 1;
            } else if peer.link.eq_ignore_ascii_case("relay") {
                relay_peers += 1;
            }
        }
        let state = NodeState::from_wire(&data.state);
        ProbeOutcome::NodeFact(NodeFact {
            raw_state: data.state,
            state,
            process_up: data.process_up,
            overlay_ip: valid_overlay_ip(&data.overlay_ip),
            one_line: safe_text(&data.one_line, 96),
            tun_iface: safe_text(&data.tun_iface, 24),
            peers_total: data.peers_total,
            peers_routed: data.peers_routed,
            direct_peers,
            relay_peers,
            uptime_sec: data.uptime_sec,
            rx_bytes: data.rx_bytes,
            tx_bytes: data.tx_bytes,
        })
    }

    pub fn probe_payload(&self) -> ProbePayload {
        // Cold start must not wait for the CLI and its network interface probes.
        let response = self
            .probe_client
            .get(self.route_url("/api/v1/status"))
            // Windows may take just over two seconds to report a refused loopback connection.
            .timeout(Duration::from_secs(4))
            .header(ORIGIN, self.origin())
            .send();
        let (ready, kind, summary) = match response {
            Err(e) if e.is_connect() && !e.is_timeout() => {
                (false, "service_down", "无法连接本机 MyNet 服务")
            }
            Err(_) => (false, "invalid_response", "本机服务探测超时或通信失败"),
            Ok(resp) => {
                let ok = resp.status() == StatusCode::OK;
                let mut body = Vec::new();
                let valid = ok
                    && resp
                        .take((MAX_STATUS_BODY_BYTES + 1) as u64)
                        .read_to_end(&mut body)
                        .is_ok()
                    && body.len() <= MAX_STATUS_BODY_BYTES
                    && serde_json::from_slice::<serde_json::Value>(&body)
                        .map(|v| v["success"] == true && v["data"]["daemon"] == "mynetd")
                        .unwrap_or(false);
                if valid {
                    (true, "ready", "本机 MyNet 服务已启动")
                } else {
                    (false, "invalid_response", "本机服务响应异常")
                }
            }
        };
        ProbePayload {
            ready,
            kind: kind.to_string(),
            summary: summary.to_string(),
            api_base: self.base.clone(),
            gui_url: if ready && self.expert_mode() == Some(true) {
                self.route_url(PRO_PANEL_PATH)
            } else {
                self.gui_url()
            },
            node_state: None,
            process_up: None,
            overlay_ip: None,
        }
    }

    /// GET /api/v1/acceleration/status，返回托盘加速子菜单快照。
    pub fn probe_acceleration_status(&self) -> AccelMenuSnapshot {
        match self.fetch_acceleration_data() {
            Ok(data) => {
                let mut snap = AccelMenuSnapshot::from_status(
                    data.config.enabled,
                    &data.runtime.state,
                    data.runtime.active,
                    data.runtime.domains,
                    &data.runtime.exit_probe,
                );
                snap.legacy_session = data.cloud_logged_in && data.cloud_session_revision.is_empty();
                snap.can_restart = data.config.enabled;
                match self.menu_devices(&data) {
                    Ok(devices) => snap.devices = devices,
                    Err(reason) => {
                        snap.node = format!("加速设备：{reason}");
                        // Stopping an active hook or restarting an already-enabled hook
                        // must stay available offline so cloud/DNS failures never self-lock.
                        if !data.runtime.active && !data.config.enabled {
                            snap.available = false;
                            snap.action = reason;
                        }
                    }
                }
                if data.config.enabled && data.runtime.active {
                    if data.runtime.exit_probe.monitoring && !data.runtime.exit_probe.reachable {
                        snap.title = "加速：暂无可达出口".into();
                    } else if !snap.devices.is_empty() && !data.active_exit_node_id.is_empty() {
                        snap.active_id = data.active_exit_node_id;
                        let name = snap.devices.iter().find(|d| d.id == snap.active_id)
                            .map(|d| d.label.as_str()).unwrap_or(&snap.active_id);
                        snap.node = format!(
                            "加速设备：{} · {}",
                            name,
                            data.runtime.exit_probe.menu_text()
                        );
                    }
                }
                snap
            }
            Err(_) => AccelMenuSnapshot::unknown(),
        }
    }

    fn fetch_acceleration_data(&self) -> Result<AccelStatusData, String> {
        let url = self.route_url(ACCEL_STATUS_PATH);
        let resp = self
            .probe_client
            .get(&url)
            .timeout(EXECUTOR_TIMEOUT)
            .header(ORIGIN, self.origin())
            .send()
            .map_err(|_| "加速状态不可用".to_string())?;

        if !resp.status().is_success() {
            return Err("加速状态不可用".to_string());
        }

        let mut buf = Vec::new();
        resp.take((MAX_CMD_BODY_BYTES + 1) as u64)
            .read_to_end(&mut buf)
            .map_err(|_| "加速状态不可用".to_string())?;
        if buf.len() > MAX_CMD_BODY_BYTES {
            return Err("加速状态不可用".to_string());
        }

        let env: AccelStatusEnvelope =
            serde_json::from_slice(&buf).map_err(|_| "加速状态不可用".to_string())?;
        if !env.success {
            return Err("加速状态不可用".to_string());
        }
        env.data.ok_or_else(|| "加速状态不可用".to_string())
    }

    fn menu_devices(&self, data: &AccelStatusData) -> Result<Vec<AccelDevice>, String> {
        let mut cache = self.device_cache.lock().unwrap_or_else(|e| e.into_inner());
        if !data.cloud_logged_in {
            *cache = None;
            return Err("请先登录云端账号".into());
        }
        let revision = &data.cloud_session_revision;
        let mut backoff = 5;
        if let Some(entry) = cache.as_ref().filter(|c| c.revision == *revision) {
            if entry.until.map_or(true, |t| std::time::Instant::now() < t) {
                return entry.result.clone();
            }
            backoff = entry.backoff;
        }
        let mut retry_after = None;
        let result = self.fetch_accel_devices(true, &mut retry_after);
        let error = result.as_ref().err().map(String::as_str);
        let seconds = match error {
            Some(SESSION_EXPIRED) if !revision.is_empty() => None,
            Some(ACCEL_UNAVAILABLE) => Some(backoff),
            Some(_) => Some(retry_after.unwrap_or(60)),
            None if revision.is_empty() => return result,
            None => Some(30),
        };
        *cache = Some(DeviceCache {
            revision: revision.clone(),
            until: seconds.and_then(|s| std::time::Instant::now().checked_add(Duration::from_secs(s))),
            backoff: if error == Some(ACCEL_UNAVAILABLE) { (backoff * 2).min(300) } else { 5 },
            result: result.clone(),
        });
        result
    }

    fn fetch_accel_devices(&self, logged_in: bool, retry_after: &mut Option<u64>) -> Result<Vec<AccelDevice>, String> {
        if !logged_in {
            return Err("请先登录云端账号".into());
        }
        let unavailable = ACCEL_UNAVAILABLE;
        let response = self
            .probe_client
            .get(self.route_url("/api/v1/acceleration/devices"))
            .timeout(Duration::from_secs(8))
            .header(ORIGIN, self.origin())
            .send()
            .map_err(|_| unavailable)?;
        match response.status() {
            StatusCode::UNAUTHORIZED => return Err(SESSION_EXPIRED.into()),
            StatusCode::TOO_MANY_REQUESTS => {
                *retry_after = response.headers().get("Retry-After")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|v| v.parse::<u64>().ok())
                    .map(|s| s.max(5));
                return Err("请求过于频繁，稍后自动重试".into());
            }
            status if !status.is_success() => return Err(unavailable.into()),
            _ => {}
        }
        let body: serde_json::Value =
            serde_json::from_reader(response.take(MAX_CMD_BODY_BYTES as u64))
                .map_err(|_| unavailable)?;
        accel_devices(&body)
    }

    pub fn select_accel_device(&self, id: &str) -> Result<(), String> {
        // mynetd revalidates the session, capability and binding at mutation time.
        self.post_json_checked("/api/v1/acceleration/device", &serde_json::json!({"node_id":id}))
    }

    pub fn clear_accel_device_cache(&self) {
        let mut cache = self.device_cache.lock().unwrap_or_else(|e| e.into_inner());
        *cache = None;
    }

    /// 本地重启已开启的桌面加速，不依赖云端权限校验，避免控制面与数据面自锁。
    pub fn restart_acceleration(&self) -> Result<(), String> {
        self.post_json_checked(ACCEL_RESTART_PATH, &serde_json::json!({}))?;
        self.clear_accel_device_cache();
        Ok(())
    }

    /// A paused/broken hook restarts locally offline; closing an active hook also works offline.
    pub fn toggle_acceleration(&self) -> Result<bool, String> {
        let data = self.fetch_acceleration_data()?;
        // 本机已开启但 runtime 未生效（挂死/暂停/被外部覆盖）：直接走本地重启，不依赖云端。
        if data.config.enabled && !data.runtime.active {
            self.restart_acceleration()?;
            return Ok(true);
        }
        let want_start = !data.config.enabled || !data.runtime.active;

        if want_start {
            self.fetch_accel_devices(data.cloud_logged_in, &mut None)?;
            self.post_json_checked(ACCEL_INSTALL_PATH, &serde_json::json!({}))?;
        }

        let put_body = AccelPutRequest {
            enabled: want_start,
            dns_enabled: want_start,
            dns_sources: data.config.dns_sources,
            custom_dns: data.config.custom_dns,
            custom_domains: data.config.custom_domains,
        };
        self.put_json_checked(ACCEL_CONFIG_PATH, &put_body)?;
        self.post_json_checked(ACCEL_APPLY_PATH, &serde_json::json!({}))?;
        if !want_start {
            self.clear_accel_device_cache();
        }

        Ok(want_start)
    }

    /// 隧道启停：固定 POST /api/v1/command，argv 为 ["service", "start"|"stop"]，
    /// 不打 /api/v1/config/connect，不写死驱动名。
    pub fn run_tunnel_op(&self, op: TunnelOp) -> Result<(), String> {
        let payload = CommandRequest { argv: op.argv() };
        self.post_json_checked(COMMAND_PATH, &payload)
    }

    /// 托盘快捷刷新本机路由：固定 POST /api/v1/command，argv 为 ["refresh-routes"]。
    pub fn refresh_routes(&self) -> Result<(), String> {
        let payload = CommandRequest {
            argv: &["refresh-routes"],
        };
        self.post_json_checked(COMMAND_PATH, &payload)
    }

    /// POST /api/v1/daemon/quit：退出本机 mynetd（停 utcd/utc-edge、兜底停隧道并 bootout/sc stop）。
    pub fn daemon_quit(&self) -> Result<(), String> {
        self.post_json_checked(DAEMON_QUIT_PATH, &serde_json::json!({}))
    }

    /// Windows 由 daemon 在停隧道前记录本次退出意图，仍由 SCM 停止服务。
    pub fn shutdown_app(&self) {
        if cfg!(windows)
            && self
                .post_json_checked("/api/v1/daemon/quit?resume=desktop", &serde_json::json!({}))
                .is_ok()
        {
            return;
        }
        let _ = self.run_tunnel_op(TunnelOp::Stop);
        let _ = self.daemon_quit();
    }

    /// GET /api/v1/upgrade/status：查询本机 mynetd 静默升级策略与状态。
    pub fn get_upgrade_status(&self) -> Result<UpgradeStatusData, String> {
        let url = self.route_url(UPGRADE_STATUS_PATH);
        let resp = self
            .probe_client
            .get(&url)
            .header(ORIGIN, self.origin())
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        parse_upgrade_envelope(resp)
    }

    /// GET /api/v1/upgrade/plan：获取本机 mynetd 统一升级计划（v2）。
    pub fn get_upgrade_plan(&self) -> Result<LocalUpgradePlanData, String> {
        let url = self.route_url(UPGRADE_PLAN_PATH);
        let resp = self
            .cmd_client
            .get(&url)
            .header(ORIGIN, self.origin())
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        let status = resp.status();
        let mut buf = Vec::new();
        let read_limit = (MAX_CMD_BODY_BYTES + 1) as u64;
        resp.take(read_limit)
            .read_to_end(&mut buf)
            .map_err(|_| "读取升级计划响应失败".to_string())?;
        if buf.len() > MAX_CMD_BODY_BYTES {
            return Err("升级计划响应超过上限".to_string());
        }
        let env: UpgradePlanEnvelope =
            serde_json::from_slice(&buf).map_err(|_| "升级计划 JSON 解析失败".to_string())?;
        if !status.is_success() || !env.success {
            let msg = safe_text(&env.error, 96);
            if msg.is_empty() {
                return Err(format!("升级计划接口返回 HTTP {}", status.as_u16()));
            }
            return Err(msg);
        }
        env.data.ok_or_else(|| "升级计划响应缺少 data".to_string())
    }

    /// POST /api/v1/upgrade/check：触发本机 mynetd/mynet/gnb/utcd 版本检查。
    pub fn trigger_upgrade_check(&self) -> Result<UpgradeStatusData, String> {
        let url = self.route_url(UPGRADE_CHECK_PATH);
        let resp = self
            .cmd_client
            .post(&url)
            .header(ORIGIN, self.origin())
            .header(CONTENT_TYPE, "application/json")
            .json(&serde_json::json!({}))
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        parse_upgrade_envelope(resp)
    }

    /// POST /api/v1/upgrade/config：更新 $MYNET_HOME/conf/upgrade.json。
    pub fn set_upgrade_config(&self, patch: &UpgradeConfigPatch) -> Result<UpgradeStatusData, String> {
        let url = self.route_url(UPGRADE_CONFIG_PATH);
        let resp = self
            .cmd_client
            .post(&url)
            .header(ORIGIN, self.origin())
            .header(CONTENT_TYPE, "application/json")
            .json(patch)
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        parse_upgrade_envelope(resp)
    }

    /// POST /api/v1/upgrade/client-hello：上报 Desktop 壳版本与二进制指纹并取回全组件对齐状态。
    pub fn send_client_hello(&self, req: &ClientHelloRequest) -> Result<UpgradeStatusData, String> {
        let url = self.route_url(UPGRADE_CLIENT_HELLO_PATH);
        let resp = self
            .probe_client
            .post(&url)
            .header(ORIGIN, self.origin())
            .header(CONTENT_TYPE, "application/json")
            .json(req)
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        parse_upgrade_envelope(resp)
    }

    fn post_json_checked<T: Serialize>(&self, path: &str, payload: &T) -> Result<(), String> {
        let url = self.route_url(path);
        let resp = self
            .cmd_client
            .post(&url)
            .header(ORIGIN, self.origin())
            .header(CONTENT_TYPE, "application/json")
            .json(payload)
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        check_api_response(resp)
    }

    fn put_json_checked<T: Serialize>(&self, path: &str, payload: &T) -> Result<(), String> {
        let url = self.route_url(path);
        let resp = self
            .cmd_client
            .put(&url)
            .header(ORIGIN, self.origin())
            .header(CONTENT_TYPE, "application/json")
            .json(payload)
            .send()
            .map_err(|_| "无法连接到本机服务".to_string())?;
        check_api_response(resp)
    }
}

fn check_api_response(resp: reqwest::blocking::Response) -> Result<(), String> {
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

    let env: ApiMessageEnvelope = serde_json::from_slice(&buf)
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

fn parse_upgrade_envelope(resp: reqwest::blocking::Response) -> Result<UpgradeStatusData, String> {
    let status = resp.status();
    let mut buf = Vec::new();
    let read_limit = (MAX_CMD_BODY_BYTES + 1) as u64;
    resp.take(read_limit)
        .read_to_end(&mut buf)
        .map_err(|_| "读取升级状态响应失败".to_string())?;
    if buf.len() > MAX_CMD_BODY_BYTES {
        return Err("升级状态响应超过上限".to_string());
    }
    let env: UpgradeStatusEnvelope =
        serde_json::from_slice(&buf).map_err(|_| "升级状态 JSON 解析失败".to_string())?;
    if !status.is_success() || !env.success {
        let msg = safe_text(&env.error, 96);
        if msg.is_empty() {
            return Err(format!("升级接口返回 HTTP {}", status.as_u16()));
        }
        return Err(msg);
    }
    env.data.ok_or_else(|| "升级状态响应缺少 data".to_string())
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

    fn spawn_test_server_seq(
        responses: Vec<(&'static str, &'static str)>,
    ) -> (String, Arc<Mutex<Vec<CapturedRequest>>>) {
        let bind_addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let listener = TcpListener::bind(bind_addr).expect("bind test server");
        let addr = listener.local_addr().expect("local addr").to_string();
        let captured = Arc::new(Mutex::new(Vec::new()));
        let captured_clone = Arc::clone(&captured);

        thread::spawn(move || {
            for (status_line, response_body) in responses {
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

                    captured_clone.lock().unwrap().push(CapturedRequest {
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
            }
        });

        (addr, captured)
    }

    fn spawn_test_server(
        status_line: &'static str,
        response_body: &'static str,
    ) -> (String, Arc<Mutex<Vec<CapturedRequest>>>) {
        spawn_test_server_seq(vec![(status_line, response_body)])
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
    fn desktop_restores_and_writes_shared_mode() {
        let (addr, captured) = spawn_test_server_seq(vec![
            ("200 OK", r#"{"success":true,"data":{"daemon":"mynetd"}}"#),
            ("200 OK", r#"{"success":true,"data":{"mode":"expert"}}"#),
            ("200 OK", r#"{"success":true,"data":{"mode":"lite"}}"#),
        ]);
        let api = LocalApiClient::new(&addr);
        assert_eq!(
            api.probe_payload().gui_url,
            format!("http://{addr}/gui/local/home")
        );
        api.set_expert_mode(false).unwrap();
        let reqs = captured.lock().unwrap();
        assert_eq!(reqs[1].request_line, "GET /api/v1/ui/mode HTTP/1.1");
        assert_eq!(reqs[2].request_line, "PUT /api/v1/ui/mode HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&reqs[2].body).unwrap();
        assert_eq!(body, serde_json::json!({"mode":"lite","source":"tray"}));
    }

    #[test]
    fn disabled_capability_or_missing_login_blocks_start() {
        let (addr, calls) = spawn_test_server_seq(vec![
            ("200 OK", r#"{"success":true,"data":{}}"#),
            (
                "200 OK",
                r#"{"success":true,"data":{"cloud_logged_in":true}}"#,
            ),
            (
                "200 OK",
                r#"{"success":true,"data":{"capability":{"effective_enabled":false}}}"#,
            ),
        ]);
        let api = LocalApiClient::new(addr);
        assert!(api.toggle_acceleration().is_err());
        assert!(api.toggle_acceleration().is_err());
        assert_eq!(calls.lock().unwrap().len(), 3);
    }

    #[test]
    fn cold_start_falls_back_if_mode_api_missing() {
        for (body, expected) in [
            (r#"{"success":true,"data":{"daemon":"mynetd"}}"#, true),
            (r#"{"success":true,"data":{"daemon":"other"}}"#, false),
            (r#"{"success":false,"data":{"daemon":"mynetd"}}"#, false),
            ("not json", false),
        ] {
            let (addr, requests) = spawn_test_server("200 OK", body);
            let result = LocalApiClient::new(addr).probe_payload();
            assert_eq!(result.ready, expected);
            assert_ne!(result.kind, "service_down");
            let calls = requests.lock().unwrap();
            assert_eq!(calls.len(), 1);
            assert!(calls[0].request_line.starts_with("GET /api/v1/status "));
        }
    }

    #[test]
    fn probe_service_down_when_port_closed() {
        let bind_addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let listener = TcpListener::bind(bind_addr).unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        drop(listener);

        let client = LocalApiClient::new(addr);
        assert_eq!(client.probe_payload().kind, "service_down");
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

            let reqs = captured.lock().unwrap();
            assert_eq!(reqs[0].origin.as_deref(), Some(format!("http://{addr}").as_str()));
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
        let req = captured.lock().unwrap()[0].clone();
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
        let req = captured.lock().unwrap()[0].clone();
        assert_eq!(req.request_line, "POST /api/v1/command HTTP/1.1");
        assert_eq!(req.origin.as_deref(), Some(format!("http://{addr}").as_str()));
        let parsed: serde_json::Value = serde_json::from_str(&req.body).unwrap();
        assert_eq!(parsed, serde_json::json!({"argv": ["service", "start"]}));

        let (addr, captured) = spawn_test_server("200 OK", r#"{"success":true,"data":{}}"#);
        let client = LocalApiClient::new(&addr);
        client.run_tunnel_op(TunnelOp::Stop).expect("stop ok");
        let req = captured.lock().unwrap()[0].clone();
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

    #[test]
    fn exit_health_compatibility() {
        for (raw, expected) in [
            (r#"{"monitoring":true,"reachable":true}"#, "可达"),
            (r#"{"monitoring":true,"reachable":true,"recovering":true}"#, "恢复确认中"),
            (r#"{"monitoring":true,"recovering":true}"#, "不可达"),
            (r#"{"recovering":true}"#, "未监测"),
        ] {
            let probe: ExitProbeBrief = serde_json::from_str(raw).unwrap();
            assert_eq!(probe.menu_text(), expected);
        }
    }

    #[test]
    fn accel_menu_snapshot_formats_all_states() {
        let reachable = ExitProbeBrief {
            recovering: false,
            monitoring: true,
            reachable: true,
            rtt_ms: 28.4,
        };
        let active = AccelMenuSnapshot::from_status(true, "running", true, 42, &reachable);
        assert_eq!(active.title, "加速：运行中");
        assert_eq!(active.action, "关闭加速");
        assert_eq!(active.dns, "DNS：加速 42 个域名");
        assert_eq!(active.node, "加速节点：可达 28ms");

        let overridden = AccelMenuSnapshot::from_status(
            true,
            "dns_overridden",
            false,
            0,
            &ExitProbeBrief::default(),
        );
        assert_eq!(overridden.title, "加速：已中断");
        assert_eq!(overridden.action, "重新开启加速");
        assert_eq!(overridden.node, "加速节点：未监测");

        let paused = AccelMenuSnapshot::from_status(
            true,
            "waiting_node",
            false,
            0,
            &ExitProbeBrief {
                recovering: false,
                monitoring: true,
                reachable: false,
                rtt_ms: 0.0,
            },
        );
        assert_eq!(paused.title, "加速：已暂停");
        assert_eq!(paused.action, "启动加速");
        assert_eq!(paused.dns, "DNS：等待加速设备可达");
        assert_eq!(paused.node, "加速节点：不可达");

        let off =
            AccelMenuSnapshot::from_status(false, "stopped", false, 0, &ExitProbeBrief::default());
        assert_eq!(off.title, "加速：未开启");
        assert_eq!(off.action, "开启加速");
    }

    #[test]
    fn tray_waits_for_new_session_and_caches_recovered_list() {
        let (addr, calls) = spawn_test_server_seq(vec![
            ("401 Unauthorized", "{}"),
            ("200 OK", r#"{"success":true,"data":{"capability":{"effective_enabled":true},"devices":[{"node_id":"101","selectable":true}]}}"#),
        ]);
        let api = LocalApiClient::new(&addr);
        let mut data: AccelStatusData = serde_json::from_str(
            r#"{"cloud_logged_in":true,"cloud_session_revision":"a"}"#,
        ).unwrap();
        for _ in 0..5 {
            assert_eq!(api.menu_devices(&data).unwrap_err(), SESSION_EXPIRED);
        }
        assert!(api.device_cache.lock().unwrap().as_ref().unwrap().until.is_none());
        data.cloud_session_revision = "b".into();
        for _ in 0..5 {
            assert_eq!(api.menu_devices(&data).unwrap()[0].id, "101");
        }
        data.cloud_logged_in = false;
        assert!(api.menu_devices(&data).is_err());
        assert!(api.device_cache.lock().unwrap().is_none());
        assert_eq!(calls.lock().unwrap().len(), 2);
    }

    #[test]
    fn tray_rate_limit_and_transient_failures_gate_event_bursts() {
        let (addr, calls) = spawn_test_server_seq(vec![
            ("429 Too Many Requests", "{}"),
            ("429 Too Many Requests\r\nRetry-After: 127", "{}"),
            ("503 Service Unavailable", "{}"),
            ("503 Service Unavailable", "{}"),
        ]);
        let api = LocalApiClient::new(&addr);
        let data: AccelStatusData = serde_json::from_str(r#"{"cloud_logged_in":true}"#).unwrap();
        for seconds in [60, 127, 5, 10] {
            let start = std::time::Instant::now();
            for _ in 0..5 {
                assert!(api.menu_devices(&data).is_err());
            }
            let mut cache = api.device_cache.lock().unwrap();
            let until = &mut cache.as_mut().unwrap().until;
            assert!(until.unwrap() >= start + Duration::from_secs(seconds));
            *until = Some(start);
        }
        assert_eq!(calls.lock().unwrap().len(), 4);
    }

    #[test]
    fn tray_device_list_and_preference_use_authoritative_ids() {
        let (addr, calls) = spawn_test_server_seq(vec![
            ("200 OK", r#"{"success":true,"data":{"cloud_logged_in":true,"config":{"enabled":true},"runtime":{"active":true},"active_exit_node_id":"101"}}"#),
            ("200 OK", r#"{"success":true,"data":{"capability":{"effective_enabled":true},"devices":[{"node_id":"101","node_name":"Office","selectable":true},{"node_id":"102","bound":false,"selectable":true},{"node_id":"103","selectable":true},{"node_id":"bad","selectable":true}]}}"#),
            ("200 OK", r#"{"success":true}"#),
        ]);
        let api = LocalApiClient::new(&addr);
        let snap = api.probe_acceleration_status();
        assert_eq!(snap.devices.len(), 3);
        assert_eq!(snap.active_id, "101");
        assert!(snap.node.contains("Office"));
        assert!(!snap.devices[1].selectable);
        api.select_accel_device(&snap.devices[2].id).unwrap();
        let calls = calls.lock().unwrap();
        assert_eq!(calls[2].request_line, "POST /api/v1/acceleration/device HTTP/1.1");
        assert_eq!(calls[2].body, r#"{"node_id":"103"}"#);
    }

    #[test]
    fn toggle_acceleration_sends_install_put_and_apply_with_origin() {
        let (addr, captured) = spawn_test_server_seq(vec![
            (
                "200 OK",
                r#"{"success":true,"data":{"cloud_logged_in":true,"config":{"enabled":false,"dns_sources":["default"],"custom_dns":[],"custom_domains":["*.example.com"]},"runtime":{"state":"stopped","active":false,"domains":0}}}"#,
            ),
            (
                "200 OK",
                r#"{"success":true,"data":{"capability":{"effective_enabled":true}}}"#,
            ),
            ("200 OK", r#"{"success":true}"#),
            ("200 OK", r#"{"success":true}"#),
            ("200 OK", r#"{"success":true}"#),
        ]);
        let client = LocalApiClient::new(&addr);
        let enabled = client.toggle_acceleration().expect("toggle start ok");
        assert!(enabled);

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 5);
        assert_eq!(
            reqs[0].request_line,
            "GET /api/v1/acceleration/status HTTP/1.1"
        );
        assert_eq!(
            reqs[1].request_line,
            "GET /api/v1/acceleration/devices HTTP/1.1"
        );
        assert_eq!(
            reqs[2].request_line,
            "POST /api/v1/acceleration/install HTTP/1.1"
        );
        assert_eq!(reqs[3].request_line, "PUT /api/v1/acceleration HTTP/1.1");
        assert_eq!(
            reqs[4].request_line,
            "POST /api/v1/acceleration/apply HTTP/1.1"
        );

        let expected_origin = format!("http://{addr}");
        for req in reqs.iter() {
            assert_eq!(req.origin.as_deref(), Some(expected_origin.as_str()));
        }
        let put_json: serde_json::Value = serde_json::from_str(&reqs[3].body).unwrap();
        assert_eq!(put_json["enabled"], serde_json::json!(true));
        assert_eq!(put_json["dns_enabled"], serde_json::json!(true));
        assert_eq!(
            put_json["custom_domains"],
            serde_json::json!(["*.example.com"])
        );
    }

    #[test]
    fn probe_acceleration_keeps_restart_and_stop_unlocked_when_cloud_unavailable() {
        // 1. 本机已开启但 runtime 挂了，云端 /devices 503：不能把恢复按钮锁死。
        let (addr, _) = spawn_test_server_seq(vec![
            (
                "200 OK",
                r#"{"success":true,"data":{"cloud_logged_in":true,"cloud_session_revision":"r1","config":{"enabled":true},"runtime":{"state":"failed","active":false}}}"#,
            ),
            ("503 Service Unavailable", "{}"),
        ]);
        let snap = LocalApiClient::new(&addr).probe_acceleration_status();
        assert!(snap.available, "enabled+inactive must remain actionable offline");
        assert!(snap.can_restart, "enabled must allow local restart offline");
        assert_eq!(snap.action, "启动加速");
        assert!(snap.node.contains(ACCEL_UNAVAILABLE));

        // 2. 本机已开启且运行中，云端 /devices 503：关闭和重启都必须保持可用。
        let (addr, _) = spawn_test_server_seq(vec![
            (
                "200 OK",
                r#"{"success":true,"data":{"cloud_logged_in":true,"cloud_session_revision":"r1","config":{"enabled":true},"runtime":{"state":"running","active":true,"domains":10}}}"#,
            ),
            ("503 Service Unavailable", "{}"),
        ]);
        let snap = LocalApiClient::new(&addr).probe_acceleration_status();
        assert!(snap.available);
        assert!(snap.can_restart);
        assert_eq!(snap.action, "关闭加速");

        // 3. 本机未开启，云端 /devices 503：首次开启仍需云端权限门控。
        let (addr, _) = spawn_test_server_seq(vec![
            (
                "200 OK",
                r#"{"success":true,"data":{"cloud_logged_in":true,"cloud_session_revision":"r1","config":{"enabled":false},"runtime":{"state":"stopped","active":false}}}"#,
            ),
            ("503 Service Unavailable", "{}"),
        ]);
        let snap = LocalApiClient::new(&addr).probe_acceleration_status();
        assert!(!snap.available);
        assert!(!snap.can_restart);
        assert_eq!(snap.action, ACCEL_UNAVAILABLE);
    }

    #[test]
    fn toggle_and_restart_work_offline_when_already_enabled() {
        let (addr, captured) = spawn_test_server_seq(vec![
            (
                "200 OK",
                r#"{"success":true,"data":{"cloud_logged_in":false,"config":{"enabled":true,"dns_sources":["default"],"custom_dns":[],"custom_domains":[]},"runtime":{"state":"failed","active":false,"domains":0}}}"#,
            ),
            ("200 OK", r#"{"success":true}"#),
        ]);
        let client = LocalApiClient::new(&addr);
        let enabled = client.toggle_acceleration().expect("offline restart ok");
        assert!(enabled);

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 2);
        assert_eq!(reqs[0].request_line, "GET /api/v1/acceleration/status HTTP/1.1");
        assert_eq!(reqs[1].request_line, "POST /api/v1/acceleration/restart HTTP/1.1");
    }

    #[test]
    fn upgrade_endpoints_parse_and_send_origin() {
        let (addr, captured) = spawn_test_server_seq(vec![
            (
                "200 OK",
                r#"{"success":true,"data":{"enabled":true,"channel":"stable","mode":"silent","check_interval_hours":6,"require_signature":true,"current_version":"v0.5.0","last_result":"up_to_date"}}"#,
            ),
            (
                "200 OK",
                r#"{"success":true,"data":{"enabled":true,"channel":"stable","mode":"silent","check_interval_hours":6,"require_signature":true,"current_version":"v0.5.0","available_version":"v0.5.1","last_result":"update_available"}}"#,
            ),
            (
                "200 OK",
                r#"{"success":true,"data":{"enabled":true,"channel":"beta","mode":"notify","check_interval_hours":12,"require_signature":true,"current_version":"v0.5.0","last_result":"up_to_date"}}"#,
            ),
        ]);
        let client = LocalApiClient::new(&addr);

        let st = client.get_upgrade_status().expect("status ok");
        assert!(st.enabled);
        assert_eq!(st.channel, "stable");
        assert_eq!(st.current_version, "v0.5.0");

        let chk = client.trigger_upgrade_check().expect("check ok");
        assert_eq!(chk.available_version, "v0.5.1");
        assert_eq!(chk.last_result, "update_available");

        let cfg = client
            .set_upgrade_config(&UpgradeConfigPatch {
                channel: Some("beta".to_string()),
                mode: Some("notify".to_string()),
                check_interval_hours: Some(12),
                ..Default::default()
            })
            .expect("config ok");
        assert_eq!(cfg.channel, "beta");
        assert_eq!(cfg.mode, "notify");

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 3);
        assert_eq!(reqs[0].request_line, "GET /api/v1/upgrade/status HTTP/1.1");
        assert_eq!(reqs[1].request_line, "POST /api/v1/upgrade/check HTTP/1.1");
        assert_eq!(reqs[2].request_line, "POST /api/v1/upgrade/config HTTP/1.1");
        let expected_origin = format!("http://{addr}");
        for req in reqs.iter() {
            assert_eq!(req.origin.as_deref(), Some(expected_origin.as_str()));
        }
    }

    #[test]
    fn client_hello_sends_payload_and_parses_alignment() {
        let (addr, captured) = spawn_test_server(
            "200 OK",
            r#"{"success":true,"data":{"channel":"beta","install_mode":"desktop","installed_product_version":"v0.5.0-rc.13","manifest_loaded":true,"manifest_aligned":false,"misaligned_components":["desktop_shell","tips_kb"]}}"#,
        );
        let client = LocalApiClient::new(&addr);
        let hello = ClientHelloRequest {
            client_type: "desktop".to_string(),
            desktop_version: Some("0.5.0-rc.12".to_string()),
            desktop_exe_path: Some("/Applications/MyNet Desktop.app/Contents/MacOS/mynet-desktop".to_string()),
            desktop_exe_sha256: Some("a".repeat(64)),
            tray_bundled: true,
        };
        let st = client.send_client_hello(&hello).expect("client-hello ok");
        assert_eq!(st.install_mode, "desktop");
        assert!(st.manifest_loaded);
        assert!(!st.manifest_aligned);
        assert_eq!(st.misaligned_components, vec!["desktop_shell", "tips_kb"]);

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs[0].request_line, "POST /api/v1/upgrade/client-hello HTTP/1.1");
        let parsed: serde_json::Value = serde_json::from_str(&reqs[0].body).unwrap();
        assert_eq!(parsed["client_type"], "desktop");
        assert_eq!(parsed["tray_bundled"], true);
    }

    #[cfg(windows)]
    #[test]
    fn desktop_quit_preserves_intent_before_stop() {
        let (addr, captured) = spawn_test_server_seq(vec![("200 OK", r#"{"success":true}"#)]);
        LocalApiClient::new(&addr).shutdown_app();
        let requests = captured.lock().unwrap();
        assert_eq!(
            requests[0].request_line,
            "POST /api/v1/daemon/quit?resume=desktop HTTP/1.1"
        );
    }

    #[cfg(not(windows))]
    #[test]
    fn shutdown_app_calls_service_stop_then_daemon_quit_with_origin() {
        let (addr, captured) = spawn_test_server_seq(vec![
            ("200 OK", r#"{"success":true,"data":{}}"#),
            ("200 OK", r#"{"success":true,"message":"正在退出本机服务"}"#),
        ]);
        let client = LocalApiClient::new(&addr);
        client.shutdown_app();

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 2);
        assert_eq!(reqs[0].request_line, "POST /api/v1/command HTTP/1.1");
        assert_eq!(reqs[1].request_line, "POST /api/v1/daemon/quit HTTP/1.1");
        let expected_origin = format!("http://{addr}");
        assert_eq!(reqs[0].origin.as_deref(), Some(expected_origin.as_str()));
        assert_eq!(reqs[1].origin.as_deref(), Some(expected_origin.as_str()));
        let stop_body: serde_json::Value = serde_json::from_str(&reqs[0].body).unwrap();
        assert_eq!(stop_body, serde_json::json!({"argv": ["service", "stop"]}));
        let quit_body: serde_json::Value = serde_json::from_str(&reqs[1].body).unwrap();
        assert_eq!(quit_body, serde_json::json!({}));
    }
}
