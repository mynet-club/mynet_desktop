use crate::local_api::LocalApiClient;
use serde::Serialize;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::menu::MenuItem;
use tauri::{AppHandle, Manager, Runtime};
use tauri_plugin_opener::OpenerExt;
use tauri_plugin_updater::{Update, UpdaterExt};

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

/// 检查并静默下载已签名的 Desktop 更新包（不打断当前会话，下载完成后提示重启生效）。
pub async fn check_and_prepare<R: Runtime>(
    app: &AppHandle<R>,
    tray_item: Option<&MenuItem<R>>,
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
        // A full macOS package must be installed by Installer, never passed to
        // the Tauri app archive unpacker.
        if cfg!(target_os = "macos") && update.download_url.path().ends_with(".pkg") {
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

/// 启动后台静默更新巡检循环（启动后延迟 45s 首次检查，之后每 6 小时检查一次）。
pub fn spawn_background_updater<R: Runtime>(app: AppHandle<R>, tray_item: MenuItem<R>) {
    std::thread::spawn(move || {
        std::thread::sleep(INITIAL_CHECK_DELAY);
        loop {
            let should_check = {
                let state = app.state::<Arc<UpdaterState>>();
                !state.has_prepared()
            };
            if should_check {
                let _ = tauri::async_runtime::block_on(check_and_prepare(&app, Some(&tray_item)));
            }
            std::thread::sleep(CHECK_INTERVAL);
        }
    });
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
}
