use crate::local_api::{ClientHelloRequest, LocalApiClient, LocalUpgradePlanData, UpgradeStatusData};
use serde::Serialize;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::menu::MenuItem;
use tauri::{AppHandle, Manager, Runtime};
use tauri_plugin_opener::OpenerExt;
use tauri_plugin_updater::{Update, UpdaterExt};

/// 编译期内嵌的受信任发布公钥（与 mynet_agent/mynet/upgrade/pubkeys.go 同源，key_id=7785d077）。
pub const TRUSTED_RELEASE_PUBKEY_ID: &str = "7785d077";
pub const TRUSTED_RELEASE_PUBKEY_B64: &str = "dIvXqA8X8o5i27n5UVAQ9fox5ma0o0T3K4rzVwOnPis=";

/// 首次后台检查延迟（避免刚启动抢占 CPU/网络）
const INITIAL_CHECK_DELAY: Duration = Duration::from_secs(45);
/// 后台巡检周期（6 小时）
const CHECK_INTERVAL: Duration = Duration::from_secs(6 * 3600);

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdatePhase {
    Idle,
    Checking,
    Downloading,
    ReadyToRestart,
    InstallerAvailable,
    Misaligned,
    UpToDate,
    Error,
}

#[derive(Debug, Clone, Serialize)]
pub struct DesktopUpdateSnapshot {
    pub phase: UpdatePhase,
    pub current_version: String,
    pub available_version: Option<String>,
    pub notes: Option<String>,
    pub ready_to_restart: bool,
    pub installer_url: Option<String>,
    pub last_error: Option<String>,
    pub manifest_aligned: Option<bool>,
    pub misaligned_components: Vec<String>,
}

impl DesktopUpdateSnapshot {
    pub fn initial(current_version: impl Into<String>) -> Self {
        Self {
            phase: UpdatePhase::Idle,
            current_version: current_version.into(),
            available_version: None,
            notes: None,
            ready_to_restart: false,
            installer_url: None,
            last_error: None,
            manifest_aligned: None,
            misaligned_components: Vec::new(),
        }
    }

    pub fn tray_label(&self) -> String {
        match self.phase {
            UpdatePhase::Idle => "检查更新".to_string(),
            UpdatePhase::Checking => "正在检查更新…".to_string(),
            UpdatePhase::Downloading => match &self.available_version {
                Some(v) => format!("正在静默下载更新 ({v})…"),
                None => "正在静默下载更新…".to_string(),
            },
            UpdatePhase::ReadyToRestart => match &self.available_version {
                Some(v) => format!("更新已就绪 v{v}（点击重启生效）"),
                None => "更新已就绪（点击重启生效）".to_string(),
            },
            UpdatePhase::InstallerAvailable => "下载新版安装包…".to_string(),
            UpdatePhase::Misaligned => "发现组件更新（点击更新）".to_string(),
            UpdatePhase::UpToDate => "检查更新（已是最新）".to_string(),
            UpdatePhase::Error => "检查更新（重试）".to_string(),
        }
    }
}

struct PreparedUpdate {
    update: Update,
    bytes: Vec<u8>,
}

pub struct UpdaterState {
    snapshot: Mutex<DesktopUpdateSnapshot>,
    prepared: Mutex<Option<PreparedUpdate>>,
    busy: Mutex<bool>,
}

impl UpdaterState {
    pub fn new(current_version: impl Into<String>) -> Self {
        Self {
            snapshot: Mutex::new(DesktopUpdateSnapshot::initial(current_version)),
            prepared: Mutex::new(None),
            busy: Mutex::new(false),
        }
    }

    pub fn snapshot(&self) -> DesktopUpdateSnapshot {
        self.snapshot.lock().unwrap().clone()
    }

    pub fn has_prepared(&self) -> bool {
        self.prepared.lock().unwrap().is_some()
    }

    fn try_begin(&self) -> bool {
        let mut guard = self.busy.lock().unwrap();
        if *guard {
            return false;
        }
        *guard = true;
        true
    }

    fn finish(&self) {
        *self.busy.lock().unwrap() = false;
    }

    fn update_snapshot(&self, f: impl FnOnce(&mut DesktopUpdateSnapshot)) -> DesktopUpdateSnapshot {
        let mut guard = self.snapshot.lock().unwrap();
        f(&mut guard);
        guard.clone()
    }
}

fn sync_tray_label<R: Runtime>(item: Option<&MenuItem<R>>, snap: &DesktopUpdateSnapshot) {
    if let Some(mi) = item {
        let _ = mi.set_text(snap.tray_label());
        let enabled = !matches!(snap.phase, UpdatePhase::Checking | UpdatePhase::Downloading);
        let _ = mi.set_enabled(enabled);
    }
}

fn update_endpoint(base: &str, channel: &str) -> Result<tauri::Url, String> {
    let channel = channel.trim().to_ascii_lowercase();
    if !matches!(channel.as_str(), "stable" | "beta" | "dev") {
        return Err("本机升级渠道无效，请检查升级设置".to_string());
    }
    let mut url = tauri::Url::parse(base).map_err(|e| e.to_string())?;
    url.set_query(None);
    url.query_pairs_mut().append_pair("channel", &channel);
    Ok(url)
}

/// 判断本次检查是否允许执行：当处于后台自动触发且用户已关闭自动升级时，严禁自动下载或执行。
pub fn should_run_update_check(auto_triggered: bool, auto_upgrade_enabled: bool) -> bool {
    !auto_triggered || auto_upgrade_enabled
}

/// 检查并静默下载已签名的 Desktop 更新包（不打断当前会话，下载完成后提示重启生效）。
pub async fn check_and_prepare<R: Runtime>(
    app: &AppHandle<R>,
    tray_item: Option<&MenuItem<R>>,
) -> Result<DesktopUpdateSnapshot, String> {
    check_and_prepare_mode(app, tray_item, false).await
}

/// 带自动/手动触发标记的更新检查：关闭自动升级（status.enabled=false）时后台巡检不会自动执行。
pub async fn check_and_prepare_mode<R: Runtime>(
    app: &AppHandle<R>,
    tray_item: Option<&MenuItem<R>>,
    auto_triggered: bool,
) -> Result<DesktopUpdateSnapshot, String> {
    let state = app.state::<Arc<UpdaterState>>();
    if state.has_prepared() || !state.try_begin() {
        return Ok(state.snapshot());
    }

    let snap = state.update_snapshot(|s| {
        s.phase = UpdatePhase::Checking;
        s.installer_url = None;
        s.available_version = None;
        s.last_error = None;
    });
    sync_tray_label(tray_item, &snap);

    let result: Result<DesktopUpdateSnapshot, String> = async {
        // Resolve the same daemon policy used by MCP before fetching the release manifest.
        let api = app.state::<crate::AppState>().api.clone();
        let status = tauri::async_runtime::spawn_blocking(move || api.get_upgrade_status())
            .await
            .map_err(|e| e.to_string())??;
        if !should_run_update_check(auto_triggered, status.enabled) {
            return Ok(state.update_snapshot(|s| {
                s.phase = UpdatePhase::Idle;
                s.last_error = None;
            }));
        }
        let base = app
            .config()
            .plugins
            .0
            .get("updater")
            .and_then(|cfg| cfg.pointer("/endpoints/0"))
            .and_then(|url| url.as_str())
            .ok_or("缺少桌面更新地址")?;
        let endpoint = update_endpoint(base, &status.channel)?;
        let updater = app
            .updater_builder()
            .endpoints(vec![endpoint])
            .map_err(|e| e.to_string())?
            .build()
            .map_err(|e| format!("初始化更新器失败: {e}"))?;
        let maybe_update = updater
            .check()
            .await
            .map_err(|e| format!("拉取更新清单失败: {e}"))?;

        let Some(update) = maybe_update else {
            let s = state.update_snapshot(|s| {
                s.phase = UpdatePhase::UpToDate;
                s.available_version = None;
                s.notes = None;
                s.ready_to_restart = false;
                s.last_error = None;
            });
            return Ok(s);
        };

        let ver = update.version.clone();
        // Desktop 主路径统一使用整包签名安装器（macOS .pkg / Windows .exe），
        // 一次装齐壳体/agent/gnb/utcd/GUI/tips-kb，禁止仅靠 app archive 单更壳体。
        let is_full_pkg = (cfg!(target_os = "macos") && update.download_url.path().ends_with(".pkg"))
            || (cfg!(target_os = "windows") && update.download_url.path().ends_with(".exe"));
        if is_full_pkg {
            let url = &update.download_url;
            if url.scheme() != "https"
                || url.host_str() != Some("ctl.mynet.club")
                || !url.path().starts_with("/d/mynet/")
            {
                return Err("安装包地址不是 MyNet 官方下载源".into());
            }
            return Ok(state.update_snapshot(|s| {
                s.phase = UpdatePhase::InstallerAvailable;
                s.available_version = Some(ver);
                s.installer_url = Some(url.to_string());
            }));
        }
        let notes = update.body.clone();
        let dl_snap = state.update_snapshot(|s| {
            s.phase = UpdatePhase::Downloading;
            s.available_version = Some(ver.clone());
            s.notes = notes.clone();
            s.ready_to_restart = false;
            s.last_error = None;
        });
        sync_tray_label(tray_item, &dl_snap);

        // 静默下载并完成内置 minisign 签名校验，暂不强行重启
        let bytes = update
            .download(|_chunk, _total| {}, || {})
            .await
            .map_err(|e| format!("下载或验签更新包失败: {e}"))?;

        *state.prepared.lock().unwrap() = Some(PreparedUpdate { update, bytes });
        let ready_snap = state.update_snapshot(|s| {
            s.phase = UpdatePhase::ReadyToRestart;
            s.available_version = Some(ver);
            s.notes = notes;
            s.ready_to_restart = true;
            s.last_error = None;
        });
        Ok(ready_snap)
    }
    .await;

    state.finish();
    match result {
        Ok(s) => {
            sync_tray_label(tray_item, &s);
            Ok(s)
        }
        Err(err) => {
            eprintln!("[mynet-desktop] updater error: {err}");
            let s = state.update_snapshot(|s| {
                s.phase = UpdatePhase::Error;
                s.last_error = Some(err.clone());
            });
            sync_tray_label(tray_item, &s);
            Err(err)
        }
    }
}

/// 应用已下载验签的更新并重启桌面端（不停止后台 mynetd 服务）。
pub fn install_prepared_and_restart<R: Runtime>(app: &AppHandle<R>) -> Result<(), String> {
    let state = app.state::<Arc<UpdaterState>>();
    if let Some(url) = state.snapshot().installer_url {
        return app
            .opener()
            .open_url(url, None::<&str>)
            .map_err(|e| e.to_string());
    }
    let prepared = state.prepared.lock().unwrap().take();
    let Some(PreparedUpdate { update, bytes }) = prepared else {
        return Err("当前没有已就绪的更新包".to_string());
    };
    update
        .install(bytes)
        .map_err(|e| format!("安装更新失败: {e}"))?;
    app.restart();
}

/// 托盘点击「检查更新 / 更新已就绪」时的统一入口：
/// - 若已静默下载就绪：立即安装并重启；
/// - 否则同时触发底层 mynetd 升级检查与 Desktop 壳更新检查。
pub fn on_tray_update_click<R: Runtime>(
    app: AppHandle<R>,
    api: Arc<LocalApiClient>,
    tray_item: MenuItem<R>,
) {
    let state = app.state::<Arc<UpdaterState>>();
    if state.has_prepared() || state.snapshot().installer_url.is_some() {
        if let Err(err) = install_prepared_and_restart(&app) {
            eprintln!("[mynet-desktop] install prepared update failed: {err}");
            let snap = state.update_snapshot(|s| {
                s.phase = UpdatePhase::Error;
                s.ready_to_restart = false;
                s.last_error = Some(err);
            });
            sync_tray_label(Some(&tray_item), &snap);
        }
        return;
    }

    // 同步触发底层 mynetd/mynet/gnb/utcd 检查（后台非阻塞）
    let svc_api = Arc::clone(&api);
    std::thread::spawn(move || {
        let _ = svc_api.trigger_upgrade_check();
    });

    tauri::async_runtime::spawn(async move {
        let _ = check_and_prepare(&app, Some(&tray_item)).await;
    });
}

/// 构造 Desktop 壳的 client-hello 握手载荷（含当前可执行文件路径与 SHA-256 指纹）。
pub fn build_desktop_client_hello(current_version: &str) -> ClientHelloRequest {
    let exe_path = std::env::current_exe().ok();
    let exe_sha256 = exe_path
        .as_deref()
        .and_then(|p| std::fs::read(p).ok())
        .map(|b| sha256_hex(&b));
    ClientHelloRequest {
        client_type: "desktop".to_string(),
        desktop_version: Some(current_version.to_string()),
        desktop_exe_path: exe_path.map(|p| p.to_string_lossy().into_owned()),
        desktop_exe_sha256: exe_sha256,
        tray_bundled: true,
    }
}

/// 结合 v2 统一升级计划与旧版对齐状态更新 UpdaterState：
/// 当 mynetd 已返回 v2 计划时，以 v2 计划为唯一权威，消除已由 v2 替代的旧精确 SHA 锁定误报；
/// 仅当旧版 mynetd 无 v2 计划时回退到旧 manifest_aligned 兼容路径。
pub fn apply_alignment_status_with_plan(
    state: &UpdaterState,
    status: &UpgradeStatusData,
    plan: Option<&LocalUpgradePlanData>,
) -> DesktopUpdateSnapshot {
    if let Some(p) = plan {
        if !p.plan_id.is_empty() {
            return state.update_snapshot(|s| {
                let changed: Vec<String> = p.changes.iter().map(|c| c.package.clone()).collect();
                let aligned = changed.is_empty() && p.strategy != "blocked";
                s.manifest_aligned = Some(aligned);
                s.misaligned_components = changed.clone();
                if p.strategy == "blocked" {
                    s.phase = UpdatePhase::Error;
                    s.last_error = Some(if p.problems.is_empty() {
                        "存在兼容性冲突，当前无法执行更新".to_string()
                    } else {
                        p.problems.join("; ")
                    });
                } else if !changed.is_empty() && matches!(p.strategy.as_str(), "components" | "repair") {
                    s.phase = UpdatePhase::Misaligned;
                    s.last_error = Some(format!(
                        "检测到组件有可用更新（{}），请点击更新",
                        changed.join(", ")
                    ));
                } else if matches!(s.phase, UpdatePhase::Misaligned | UpdatePhase::Error) {
                    s.phase = UpdatePhase::Idle;
                    s.last_error = None;
                }
            });
        }
    }
    apply_alignment_status(state, status)
}

/// 根据 mynetd 返回的全组件对齐结果更新 UpdaterState（旧版无 v2 计划时的兼容路径）。
pub fn apply_alignment_status(
    state: &UpdaterState,
    status: &UpgradeStatusData,
) -> DesktopUpdateSnapshot {
    state.update_snapshot(|s| {
        if status.manifest_loaded {
            s.manifest_aligned = Some(status.manifest_aligned);
            s.misaligned_components = status.misaligned_components.clone();
            if !status.manifest_aligned {
                s.phase = UpdatePhase::Misaligned;
                if !status.target_product_version.is_empty() {
                    s.available_version = Some(status.target_product_version.clone());
                }
                s.last_error = Some(format!(
                    "检测到组件有可用更新（{}），请点击更新",
                    status.misaligned_components.join(", ")
                ));
            } else if s.phase == UpdatePhase::Misaligned {
                s.phase = UpdatePhase::Idle;
                s.last_error = None;
            }
        }
    })
}

/// 向本机 mynetd 发送 client-hello 握手，优先消费 v2 /upgrade/plan，缺失时兼容旧 manifest_aligned。
pub fn perform_client_hello(
    api: &LocalApiClient,
    state: &UpdaterState,
) -> Result<UpgradeStatusData, String> {
    let current_ver = state.snapshot().current_version;
    let req = build_desktop_client_hello(&current_ver);
    let status = api.send_client_hello(&req)?;
    let plan = api.get_upgrade_plan().ok();
    let _ = apply_alignment_status_with_plan(state, &status, plan.as_ref());
    Ok(status)
}

/// 启动后台静默更新巡检循环：
/// 1) 启动后立即（带短暂重试）向 mynetd 发送 client-hello 握手校验 manifest_aligned；
/// 2) 延迟 45s 首次检查，之后每 6 小时检查一次。
pub fn spawn_background_updater<R: Runtime>(app: AppHandle<R>, tray_item: MenuItem<R>) {
    std::thread::spawn(move || {
        let api = app.state::<crate::AppState>().api.clone();
        let state = app.state::<Arc<UpdaterState>>().inner().clone();
        for _ in 0..6 {
            if perform_client_hello(&api, &state).is_ok() {
                let snap = state.snapshot();
                sync_tray_label(Some(&tray_item), &snap);
                break;
            }
            std::thread::sleep(Duration::from_secs(3));
        }

        std::thread::sleep(INITIAL_CHECK_DELAY);
        loop {
            if perform_client_hello(&api, &state).is_ok() {
                let snap = state.snapshot();
                sync_tray_label(Some(&tray_item), &snap);
            }
            let should_check = !state.has_prepared();
            if should_check {
                let _ = tauri::async_runtime::block_on(check_and_prepare_mode(&app, Some(&tray_item), true));
            }
            std::thread::sleep(CHECK_INTERVAL);
        }
    });
}

/// 纯 Rust FIPS 180-4 SHA-256（零额外 crate 依赖，用于计算当前可执行文件指纹）。
pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = data.to_vec();
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[4 * i], chunk[4 * i + 1], chunk[4 * i + 2], chunk[4 * i + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = String::with_capacity(64);
    for word in h {
        out.push_str(&format!("{word:08x}"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoint_uses_only_the_current_channel() {
        let base = "https://ctl.mynet.club/d/mynet/latest.json?channel=beta";
        for ch in ["stable", "beta", "dev"] {
            let url = update_endpoint(base, ch).unwrap();
            assert_eq!(url.query().unwrap(), format!("channel={ch}"));
        }
        assert!(update_endpoint(base, "").is_err());
        assert!(update_endpoint(base, "other").is_err());
    }

    #[test]
    fn tray_labels_cover_all_phases() {
        let mut snap = DesktopUpdateSnapshot::initial("0.5.0");
        assert_eq!(snap.tray_label(), "检查更新");

        snap.phase = UpdatePhase::Checking;
        assert_eq!(snap.tray_label(), "正在检查更新…");

        snap.phase = UpdatePhase::Downloading;
        snap.available_version = Some("0.5.1".to_string());
        assert_eq!(snap.tray_label(), "正在静默下载更新 (0.5.1)…");

        snap.phase = UpdatePhase::ReadyToRestart;
        snap.ready_to_restart = true;
        assert_eq!(snap.tray_label(), "更新已就绪 v0.5.1（点击重启生效）");

        snap.phase = UpdatePhase::UpToDate;
        snap.ready_to_restart = false;
        assert_eq!(snap.tray_label(), "检查更新（已是最新）");

        snap.phase = UpdatePhase::Error;
        assert_eq!(snap.tray_label(), "检查更新（重试）");
    }

    #[test]
    fn updater_state_serializes_concurrent_checks() {
        let st = UpdaterState::new("0.5.0");
        assert!(st.try_begin());
        assert!(!st.try_begin());
        st.finish();
        assert!(st.try_begin());
    }

    #[test]
    fn sha256_hex_matches_nist_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn alignment_status_blocks_on_misaligned_manifest() {
        let st = UpdaterState::new("0.5.0-rc.12");
        let misaligned = UpgradeStatusData {
            manifest_loaded: true,
            manifest_aligned: false,
            misaligned_components: vec!["desktop_shell".to_string(), "tips_kb".to_string()],
            target_product_version: "v0.5.0-rc.13".to_string(),
            ..Default::default()
        };
        let snap = apply_alignment_status(&st, &misaligned);
        assert_eq!(snap.phase, UpdatePhase::Misaligned);
        assert_eq!(snap.manifest_aligned, Some(false));
        assert_eq!(snap.tray_label(), "发现组件更新（点击更新）");
        assert!(snap.last_error.unwrap().contains("desktop_shell"));

        let aligned = UpgradeStatusData {
            manifest_loaded: true,
            manifest_aligned: true,
            ..Default::default()
        };
        let snap2 = apply_alignment_status(&st, &aligned);
        assert_eq!(snap2.phase, UpdatePhase::Idle);
        assert_eq!(snap2.manifest_aligned, Some(true));
    }

    #[test]
    fn auto_upgrade_disabled_skips_background_execution() {
        assert!(!should_run_update_check(true, false));
        assert!(should_run_update_check(true, true));
        assert!(should_run_update_check(false, false));
        assert!(should_run_update_check(false, true));
    }

    #[test]
    fn v2_healthy_plan_suppresses_legacy_sha_misalignment_false_positive() {
        let st = UpdaterState::new("0.5.0-rc.14");
        let legacy_misaligned = UpgradeStatusData {
            manifest_loaded: true,
            manifest_aligned: false,
            misaligned_components: vec!["embedded_gui".to_string()],
            ..Default::default()
        };
        let v2_healthy = LocalUpgradePlanData {
            plan_id: "a".repeat(64),
            generation: "gen-1".to_string(),
            channel: "beta".to_string(),
            health: "healthy".to_string(),
            availability: "current".to_string(),
            strategy: "none".to_string(),
            ..Default::default()
        };
        let snap = apply_alignment_status_with_plan(&st, &legacy_misaligned, Some(&v2_healthy));
        assert_eq!(snap.phase, UpdatePhase::Idle);
        assert_eq!(snap.manifest_aligned, Some(true));
        assert!(snap.misaligned_components.is_empty());
    }

    #[test]
    fn local_upgrade_plan_deserializes_real_go_plan_v2_payload() {
        let raw = r#"{
            "plan_id": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "generation": "gen-050-rc14",
            "channel": "beta",
            "health": "healthy",
            "availability": "available",
            "strategy": "components",
            "problems": [],
            "warnings": ["gnb restart required"],
            "changes": [{"package":"gnb","from":"1.6.9-rc.14","to":"1.6.9-rc.15","restart":["mynet_gnb"]}],
            "expires_at": "2026-12-21T01:00:00Z",
            "download_size": 2048,
            "peak_space": 8192
        }"#;
        let plan: LocalUpgradePlanData = serde_json::from_str(raw).expect("deserialize PlanV2");
        assert_eq!(plan.generation, "gen-050-rc14");
        assert_eq!(plan.expires_at, "2026-12-21T01:00:00Z");
        assert_eq!(plan.changes.len(), 1);
        assert_eq!(plan.changes[0].package, "gnb");
        assert_eq!(plan.changes[0].restart, vec!["mynet_gnb"]);
    }
}
