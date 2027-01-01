use crate::clipboard;
use crate::daemon;
use crate::local_api::{
    AccelMenuSnapshot, LocalApiClient, ProbeOutcome, TunnelOp, ACCEL_PATH, CLOUD_NODES_PATH,
    DIAG_PATH, PANEL_PATH, PRO_PANEL_PATH,
};
use crate::runtime_events::{self, Kind};
use crate::updater;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem, Submenu};
use tauri::tray::TrayIconBuilder;
use tauri::{App, AppHandle, Emitter, Manager, Runtime};
use tauri_plugin_autostart::ManagerExt as AutostartManagerExt;
use url::Url;

const RECONNECT_INTERVAL: Duration = Duration::from_secs(2);
const DISCONNECT_FALLBACK_THRESHOLD: u8 = 2;

const ID_STATUS: &str = "tray_status";
const ID_PEERS: &str = "tray_peers";
const ID_TRAFFIC: &str = "tray_traffic";
const ID_TOGGLE: &str = "tray_toggle";
const ID_REFRESH_ROUTES: &str = "tray_refresh_routes";
const ID_COPY_IP: &str = "tray_copy_ip";
const ID_ACCEL_SUBMENU: &str = "tray_accel_submenu";
const ID_ACCEL_STATUS: &str = "tray_accel_status";
const ID_ACCEL_NODE: &str = "tray_accel_node";
const ID_ACCEL_DNS: &str = "tray_accel_dns";
const ID_ACCEL_TOGGLE: &str = "tray_accel_toggle";
const ID_ACCEL_RESTART: &str = "tray_accel_restart";
const ACCEL_DEVICE_PREFIX: &str = "tray_accel_device_";
const ID_ACCEL_MANAGE: &str = "tray_accel_manage";
const ID_PANEL: &str = "tray_panel";
const ID_PRO_PANEL: &str = "tray_pro_panel";
const ID_CLOUD_NODES: &str = "tray_cloud_nodes";
const ID_DIAG: &str = "tray_diag";
const ID_AUTOSTART: &str = "tray_autostart";
const ID_CHECK_UPDATE: &str = "tray_check_update";
const ID_RELOAD: &str = "tray_reload";
const ID_QUIT: &str = "tray_quit";

const AUTOSTART_UNKNOWN_TITLE: &str = "登录时启动（状态未知）";

pub struct ModeRefresh(SyncSender<()>);

// Only the trusted local GUI can request this invalidation. Never trust a
// webview-provided mode, URL or command.
#[tauri::command]
pub fn ui_mode_changed(refresh: tauri::State<'_, ModeRefresh>) {
    let _ = refresh.0.try_send(());
}

struct TrayState {
    expert: Option<bool>,
    busy: bool,
    pending_op: Option<TunnelOp>,
    next_op: Option<TunnelOp>,
    service_down: bool,
    starting_service: bool,
    overlay_ip: Option<String>,
    refresh_busy: bool,
    accel_busy: bool,
    consecutive_down: u8,
}

static QUITTING: AtomicBool = AtomicBool::new(false);

struct TrayMenuHandles<R: Runtime> {
    status: MenuItem<R>,
    peers: MenuItem<R>,
    traffic: MenuItem<R>,
    toggle: MenuItem<R>,
    refresh_routes: MenuItem<R>,
    copy_ip: MenuItem<R>,
    accel_status: MenuItem<R>,
    accel_node: MenuItem<R>,
    accel_dns: MenuItem<R>,
    accel_toggle: MenuItem<R>,
    accel_restart: MenuItem<R>,
    devices: Submenu<R>,
    autostart: MenuItem<R>,
    check_update: MenuItem<R>,
    quit: MenuItem<R>,
}

/// 干净退出整个应用（对齐 mynet_tray/tray.go shutdownApp）：
/// 先隐藏窗口并防重入，后台线程执行 service stop（停 dns-hook / 复位 DNS / 停 gnb / 清路由）
/// + POST /api/v1/daemon/quit（停 utcd 与 mynetd），完成后再退出桌面壳进程。
pub fn request_clean_quit<R: Runtime>(
    app_handle: &AppHandle<R>,
    api: Arc<LocalApiClient>,
    quit_item: Option<MenuItem<R>>,
) {
    if QUITTING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }
    if let Some(item) = quit_item {
        let _ = item.set_text("正在退出…");
        let _ = item.set_enabled(false);
    }
    if let Some(win) = app_handle.get_webview_window("main") {
        let _ = win.hide();
    }
    let handle = app_handle.clone();
    thread::spawn(move || {
        api.shutdown_app();
        handle.exit(0);
    });
}

pub fn focus_main_window<R: Runtime>(app: &AppHandle<R>) {
    if QUITTING.load(Ordering::Relaxed) {
        return;
    }
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
    }
}

pub fn navigate_main_window<R: Runtime>(app: &AppHandle<R>, url_str: &str) {
    if let Some(win) = app.get_webview_window("main") {
        if let Ok(url) = Url::parse(url_str) {
            let _ = win.navigate(url);
        }
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
    }
}

fn reload_main_window<R: Runtime>(app: &AppHandle<R>) {
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.eval("window.location.reload()");
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
    }
}

/// 当运行中连续检测到本机服务离线且主窗口停留在 /gui/ 时，自动回退到本地诊断页。
fn fallback_to_diag_if_on_gui<R: Runtime>(app: &AppHandle<R>, api_base: &str) {
    let Some(win) = app.get_webview_window("main") else {
        return;
    };
    let Ok(current) = win.url() else {
        return;
    };
    if !current.as_str().starts_with(&format!("http://{api_base}/gui")) {
        return;
    }

    #[cfg(target_os = "windows")]
    let local_index = "http://tauri.localhost/index.html";
    #[cfg(not(target_os = "windows"))]
    let local_index = "tauri://localhost/index.html";

    if let Ok(url) = Url::parse(local_index) {
        let _ = win.navigate(url);
    }
}

fn autostart_label(result: Result<bool, String>) -> &'static str {
    match result {
        Ok(true) => "登录时启动 ✓",
        Ok(false) => "登录时启动",
        Err(_) => AUTOSTART_UNKNOWN_TITLE,
    }
}

fn sync_autostart_menu<R: Runtime>(app: &AppHandle<R>, item: &MenuItem<R>) {
    let res = app.autolaunch().is_enabled().map_err(|e| e.to_string());
    let _ = item.set_text(autostart_label(res));
}

fn apply_probe_to_menu<R: Runtime>(
    handles: &TrayMenuHandles<R>,
    state: &Arc<Mutex<TrayState>>,
    outcome: &ProbeOutcome,
) -> bool {
    let (toggle_label, toggle_enabled, next_op) = outcome.tunnel_action();
    let overlay_ip = outcome.overlay_ip().map(ToString::to_string);
    let can_refresh = outcome.can_refresh_routes();

    let is_service_down = matches!(outcome, ProbeOutcome::ServiceDown);
    let (is_busy, pending_op, starting_service, refresh_busy, should_fallback) = {
        let mut guard = state.lock().unwrap();
        guard.next_op = next_op;
        guard.service_down = is_service_down;
        guard.overlay_ip = overlay_ip.clone();
        let fallback = if is_service_down {
            guard.consecutive_down = guard.consecutive_down.saturating_add(1);
            guard.consecutive_down == DISCONNECT_FALLBACK_THRESHOLD
        } else {
            guard.consecutive_down = 0;
            false
        };
        (
            guard.busy,
            guard.pending_op,
            guard.starting_service,
            guard.refresh_busy,
            fallback,
        )
    };

    let _ = handles.status.set_text(outcome.tray_status_label());
    let _ = handles.peers.set_text(outcome.peers_menu_label());
    let _ = handles.traffic.set_text(outcome.traffic_menu_label());

    if starting_service {
        let _ = handles.toggle.set_text("正在启动本机服务…");
        let _ = handles.toggle.set_enabled(false);
    } else if is_service_down {
        let _ = handles.toggle.set_text("启动本机服务");
        let _ = handles.toggle.set_enabled(true);
    } else if is_busy {
        let label = pending_op.map(|op| op.busy_label()).unwrap_or("处理中…");
        let _ = handles.toggle.set_text(label);
        let _ = handles.toggle.set_enabled(false);
    } else {
        let _ = handles.toggle.set_text(toggle_label);
        let _ = handles.toggle.set_enabled(toggle_enabled);
    }

    if refresh_busy {
        let _ = handles.refresh_routes.set_text("正在刷新路由…");
        let _ = handles.refresh_routes.set_enabled(false);
    } else {
        let _ = handles.refresh_routes.set_text("刷新路由");
        let _ = handles.refresh_routes.set_enabled(can_refresh && !is_busy);
    }

    match overlay_ip {
        Some(ip) => {
            let _ = handles.copy_ip.set_text(format!("复制虚拟 IP ({ip})"));
            let _ = handles.copy_ip.set_enabled(true);
        }
        None => {
            let _ = handles.copy_ip.set_text("复制虚拟 IP（无）");
            let _ = handles.copy_ip.set_enabled(false);
        }
    }

    should_fallback
}

fn apply_accel_to_menu<R: Runtime>(
    handles: &TrayMenuHandles<R>,
    state: &Arc<Mutex<TrayState>>,
    snap: &AccelMenuSnapshot,
) {
    let accel_busy = state.lock().unwrap().accel_busy;
    let _ = handles.accel_status.set_text(&snap.title);
    let _ = handles.accel_node.set_text(&snap.node);
    let _ = handles.accel_dns.set_text(&snap.dns);
    let _ = handles.devices.set_enabled(!accel_busy && !snap.devices.is_empty());
    if accel_busy {
        let _ = handles.accel_toggle.set_text("正在更新加速…");
        let _ = handles.accel_toggle.set_enabled(false);
        let _ = handles.accel_restart.set_enabled(false);
    } else {
        let _ = handles.accel_toggle.set_text(&snap.action);
        let _ = handles.accel_toggle.set_enabled(snap.available);
        let _ = handles.accel_restart.set_enabled(snap.can_restart);
    }
}

pub fn setup_tray<R: Runtime>(app: &App<R>, api: Arc<LocalApiClient>) -> tauri::Result<()> {
    let status = MenuItem::with_id(app, ID_STATUS, "状态：正在检查…", false, None::<&str>)?;
    let peers = MenuItem::with_id(app, ID_PEERS, "对端：—", false, None::<&str>)?;
    let traffic = MenuItem::with_id(app, ID_TRAFFIC, "流量：—", false, None::<&str>)?;
    let toggle = MenuItem::with_id(app, ID_TOGGLE, "连接隧道", false, None::<&str>)?;
    let refresh_routes =
        MenuItem::with_id(app, ID_REFRESH_ROUTES, "刷新路由", false, None::<&str>)?;
    let copy_ip = MenuItem::with_id(app, ID_COPY_IP, "复制虚拟 IP（无）", false, None::<&str>)?;

    let accel_status =
        MenuItem::with_id(app, ID_ACCEL_STATUS, "加速：状态未知", false, None::<&str>)?;
    let accel_node =
        MenuItem::with_id(app, ID_ACCEL_NODE, "加速节点：—", false, None::<&str>)?;
    let accel_dns = MenuItem::with_id(app, ID_ACCEL_DNS, "DNS：—", false, None::<&str>)?;
    let accel_toggle =
        MenuItem::with_id(app, ID_ACCEL_TOGGLE, "开启加速", false, None::<&str>)?;
    let accel_restart =
        MenuItem::with_id(app, ID_ACCEL_RESTART, "重启加速", false, None::<&str>)?;
    let devices = Submenu::new(app, "切换加速设备", false)?;
    let accel_manage =
        MenuItem::with_id(app, ID_ACCEL_MANAGE, "管理加速与域名", true, None::<&str>)?;
    let accel_sep = PredefinedMenuItem::separator(app)?;
    let accel_submenu = Submenu::with_id_and_items(
        app,
        ID_ACCEL_SUBMENU,
        "AI 加速",
        true,
        &[
            &accel_status,
            &accel_node,
            &accel_dns,
            &accel_sep,
            &accel_toggle,
            &accel_restart,
            &devices,
            &accel_manage,
        ],
    )?;

    // Mode is restored from mynetd before enabling the switch.
    let panel = MenuItem::with_id(app, ID_PANEL, "打开极简面板", true, None::<&str>)?;
    let pro_panel = MenuItem::with_id(app, ID_PRO_PANEL, "专业模式", false, None::<&str>)?;
    let cloud_nodes = MenuItem::with_id(app, ID_CLOUD_NODES, "我的设备", true, None::<&str>)?;
    let diag = MenuItem::with_id(app, ID_DIAG, "查看诊断", true, None::<&str>)?;
    let autostart = MenuItem::with_id(
        app,
        ID_AUTOSTART,
        AUTOSTART_UNKNOWN_TITLE,
        true,
        None::<&str>,
    )?;
    #[cfg(target_os = "macos")]
    let transfer = MenuItem::with_id(app, "xfer", "文件快传与相册备份", true, None::<&str>)?;
    #[cfg(target_os = "macos")]
    let album = MenuItem::with_id(app, "album-library", "相册备份目录…", true, None::<&str>)?;
    let inbox = MenuItem::with_id(
        app, "assistant-inbox", crate::upgrade_inbox::ENABLE, true, None::<&str>,
    )?;
    let about = MenuItem::with_id(
        app, "release-build", format!("MyNet · {}", crate::RELEASE_BUILD), false, None::<&str>,
    )?;
    let check_update = MenuItem::with_id(app, ID_CHECK_UPDATE, "检查更新", true, None::<&str>)?;
    let reload = MenuItem::with_id(app, ID_RELOAD, "重新加载页面", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, ID_QUIT, "退出应用", true, None::<&str>)?;

    let sep1 = PredefinedMenuItem::separator(app)?;
    let sep2 = PredefinedMenuItem::separator(app)?;
    let sep3 = PredefinedMenuItem::separator(app)?;
    let sep4 = PredefinedMenuItem::separator(app)?;

    let menu = Menu::with_items(
        app,
        &[
            &status,
            &peers,
            &traffic,
            &sep1,
            &toggle,
            &refresh_routes,
            &copy_ip,
            &sep2,
            &panel,
            &pro_panel,
            &cloud_nodes,
            #[cfg(target_os = "macos")]
            &transfer,
            &diag,
            &accel_submenu,
            &sep3,
            &autostart,
            &inbox,
            &about,
            &check_update,
            &reload,
            &sep4,
            &quit,
        ],
    )?;

    let handles = Arc::new(TrayMenuHandles {
        status,
        peers,
        traffic,
        toggle,
        refresh_routes,
        copy_ip,
        accel_status,
        accel_node,
        accel_dns,
        accel_toggle,
        accel_restart,
        devices,
        autostart,
        check_update,
        quit,
    });
    let state = Arc::new(Mutex::new(TrayState {
        expert: None,
        busy: false,
        pending_op: None,
        next_op: None,
        service_down: false,
        starting_service: false,
        overlay_ip: None,
        refresh_busy: false,
        accel_busy: false,
        consecutive_down: 0,
    }));

    sync_autostart_menu(app.handle(), &handles.autostart);

    let (mode_tx, mode_rx) = sync_channel(1);
    app.manage(ModeRefresh(mode_tx.clone()));
    let click_mode = mode_tx.clone();
    let click_switch = pro_panel.clone();
    let (node_tx, node_rx) = sync_channel(1);
    let (accel_tx, accel_rx) = sync_channel(1);
    let click_node = node_tx.clone();
    let click_accel = accel_tx.clone();
    #[cfg(target_os = "macos")]
    if crate::transfer::album_path().is_some() {
        menu.insert(&album, 11)?;
    }

    crate::upgrade_inbox::start(Arc::clone(&api), false, inbox.clone());
    let click_api = Arc::clone(&api);
    let click_handles = Arc::clone(&handles);
    let click_state = Arc::clone(&state);

    let mut builder = TrayIconBuilder::with_id("mynet-desktop-tray")
        .menu(&menu)
        .tooltip("MyNet Desktop")
        .show_menu_on_left_click(true)
        .on_menu_event(move |app_handle, event| match event.id().as_ref() {
            #[cfg(target_os = "macos")]
            "xfer" => crate::transfer::show(app_handle),
            #[cfg(target_os = "macos")]
            "album-library" => crate::transfer::show_album(false),
            ID_TOGGLE => {
                let (start_svc, op_opt) = {
                    let mut guard = click_state.lock().unwrap();
                    if guard.starting_service || guard.busy {
                        (false, None)
                    } else if guard.service_down {
                        guard.starting_service = true;
                        (true, None)
                    } else if let Some(op) = guard.next_op {
                        guard.busy = true;
                        guard.pending_op = Some(op);
                        (false, Some(op))
                    } else {
                        (false, None)
                    }
                };

                if start_svc {
                    let _ = click_handles.toggle.set_text("正在启动本机服务…");
                    let _ = click_handles.toggle.set_enabled(false);

                    let worker_api = Arc::clone(&click_api);
                    let wake = click_node.clone();
                    let worker_state = Arc::clone(&click_state);
                    thread::spawn(move || {
                        let _ = daemon::ensure_mynetd_running(&worker_api);
                        {
                            let mut guard = worker_state.lock().unwrap();
                            guard.starting_service = false;
                        }
                        let _ = wake.try_send(());
                    });
                } else if let Some(op) = op_opt {
                    let _ = click_handles.toggle.set_text(op.busy_label());
                    let _ = click_handles.toggle.set_enabled(false);

                    let worker_api = Arc::clone(&click_api);
                    let wake = click_node.clone();
                    let worker_state = Arc::clone(&click_state);
                    thread::spawn(move || {
                        let _ = worker_api.run_tunnel_op(op);
                        {
                            let mut guard = worker_state.lock().unwrap();
                            guard.busy = false;
                            guard.pending_op = None;
                        }
                        let _ = wake.try_send(());
                    });
                }
            }
            ID_REFRESH_ROUTES => {
                let should_run = {
                    let mut guard = click_state.lock().unwrap();
                    if guard.busy || guard.refresh_busy {
                        false
                    } else {
                        guard.refresh_busy = true;
                        true
                    }
                };
                if should_run {
                    let _ = click_handles.refresh_routes.set_text("正在刷新路由…");
                    let _ = click_handles.refresh_routes.set_enabled(false);

                    let worker_api = Arc::clone(&click_api);
                    let wake = click_node.clone();
                    let worker_state = Arc::clone(&click_state);
                    thread::spawn(move || {
                        let _ = worker_api.refresh_routes();
                        {
                            let mut guard = worker_state.lock().unwrap();
                            guard.refresh_busy = false;
                        }
                        let _ = wake.try_send(());
                    });
                }
            }
            ID_COPY_IP => {
                let ip = click_state.lock().unwrap().overlay_ip.clone();
                if let Some(ip) = ip {
                    thread::spawn(move || {
                        let _ = clipboard::copy_text(&ip);
                    });
                }
            }
            id if id == ID_ACCEL_TOGGLE
                || id == ID_ACCEL_RESTART
                || id.starts_with(ACCEL_DEVICE_PREFIX) =>
            {
                let is_restart = id == ID_ACCEL_RESTART;
                let device = id.strip_prefix(ACCEL_DEVICE_PREFIX).map(str::to_owned);
                let should_run = {
                    let mut guard = click_state.lock().unwrap();
                    if guard.accel_busy {
                        false
                    } else {
                        guard.accel_busy = true;
                        true
                    }
                };
                if should_run {
                    let _ = click_handles.accel_toggle.set_text(if is_restart {
                        "正在重启加速…"
                    } else {
                        "正在更新加速…"
                    });
                    let _ = click_handles.accel_toggle.set_enabled(false);
                    let _ = click_handles.accel_restart.set_enabled(false);
                    let _ = click_handles.devices.set_enabled(false);
                    let label = click_handles.accel_node.clone();

                    let worker_api = Arc::clone(&click_api);
                    let wake = click_accel.clone();
                    let worker_state = Arc::clone(&click_state);
                    thread::spawn(move || {
                        let result = if is_restart {
                            worker_api.restart_acceleration()
                        } else {
                            match device {
                                Some(id) => worker_api.select_accel_device(&id),
                                None => worker_api.toggle_acceleration().map(|_| ()),
                            }
                        };
                        if result.is_err() {
                            let _ = label.set_text("加速操作失败，请在面板检查");
                        }
                        {
                            let mut guard = worker_state.lock().unwrap();
                            guard.accel_busy = false;
                        }
                        let _ = wake.send(true);
                    });
                }
            }
            ID_ACCEL_MANAGE => {
                let url = click_api.route_url(ACCEL_PATH);
                navigate_main_window(app_handle, &url);
            }
            ID_PANEL => {
                let expert = click_state.lock().unwrap().expert == Some(true);
                let url = click_api.route_url(if expert { PRO_PANEL_PATH } else { PANEL_PATH });
                navigate_main_window(app_handle, &url);
            }
            ID_PRO_PANEL => {
                let Some(current) = click_state.lock().unwrap().expert else {
                    return;
                };
                let _ = click_switch.set_enabled(false);
                let api = click_api.clone();
                let refresh = click_mode.clone();
                thread::spawn(move || {
                    let _ = api.set_expert_mode(!current);
                    let _ = refresh.try_send(());
                });
            }
            ID_CLOUD_NODES => {
                let url = click_api.route_url(CLOUD_NODES_PATH);
                navigate_main_window(app_handle, &url);
            }
            ID_DIAG => {
                let url = click_api.route_url(DIAG_PATH);
                navigate_main_window(app_handle, &url);
            }
            ID_AUTOSTART => {
                let autolaunch = app_handle.autolaunch();
                if let Ok(enabled) = autolaunch.is_enabled() {
                    let _ = if enabled {
                        autolaunch.disable()
                    } else {
                        autolaunch.enable()
                    };
                }
                sync_autostart_menu(app_handle, &click_handles.autostart);
            }
            "assistant-inbox" => crate::upgrade_inbox::start(Arc::clone(&click_api), true, inbox.clone()),
            ID_CHECK_UPDATE => {
                updater::on_tray_update_click(
                    app_handle.clone(),
                    Arc::clone(&click_api),
                    click_handles.check_update.clone(),
                );
            }
            ID_RELOAD => {
                reload_main_window(app_handle);
            }
            ID_QUIT => {
                // 对齐 mynet_tray：退出应用 = 停隧道（gnb/路由/DNS复位）+ 停 mynetd + 退壳。
                request_clean_quit(
                    app_handle,
                    Arc::clone(&click_api),
                    Some(click_handles.quit.clone()),
                );
            }
            _ => {}
        });

    // 菜单栏图标单独用 R 角（squircle）版：App/Dock 图标是整块满底方形，
    // 直接塞进 18pt 的状态项会是个锐角方块；tray-icon.png 只把外形换成圆角，
    // 蓝底与 MN 不变，也没有旧图那圈白边。
    let tray_icon_img =
        tauri::image::Image::from_bytes(include_bytes!("../../../assets/tray-icon.png"))
            .ok()
            .or_else(|| app.default_window_icon().cloned());

    if let Some(icon) = tray_icon_img {
        builder = builder.icon(icon).icon_as_template(false);
    } else {
        builder = builder.title("MyNet");
    }

    let tray = builder.build(app)?;
    app.manage(tray);
    eprintln!("[mynet-desktop] system tray initialized");

    // 启动后台静默更新巡检（45s 后首检，每 6h 巡检一次）
    updater::spawn_background_updater(app.handle().clone(), handles.check_update.clone());

    // Separate coalescing queues keep mode changes responsive even while
    // node probes or the acceleration executor are slow.
    let mode_api = api.clone();
    let mode_state = state.clone();
    let mode_handles = handles.clone();
    let mode_app = app.handle().clone();
    thread::spawn(move || {
        let mut advanced = true;
        while mode_rx.recv().is_ok() {
            let Some(expert) = mode_api.expert_mode() else {
                let _ = pro_panel.set_enabled(false);
                continue;
            };
            let old = mode_state.lock().unwrap().expert.replace(expert);
            if old != Some(expert) {
                let _ = panel.set_text(if expert {
                    "打开专业面板"
                } else {
                    "打开极简面板"
                });
                let _ = pro_panel.set_text(if expert {
                    "极简模式"
                } else {
                    "专业模式"
                });
                if advanced != expert {
                    if expert {
                        let _ = menu.insert(&mode_handles.peers, 1);
                        let _ = menu.insert(&mode_handles.traffic, 2);
                        let _ = menu.insert(&mode_handles.refresh_routes, 5);
                        let _ = menu.insert(&cloud_nodes, 10);
                        let _ = menu.insert(&diag, 11);
                        let _ = accel_submenu.insert(&mode_handles.accel_dns, 2);
                        let _ = accel_submenu.append(&accel_manage);
                    } else {
                        let _ = menu.remove(&mode_handles.peers);
                        let _ = menu.remove(&mode_handles.traffic);
                        let _ = menu.remove(&mode_handles.refresh_routes);
                        let _ = menu.remove(&cloud_nodes);
                        let _ = menu.remove(&diag);
                        let _ = accel_submenu.remove(&mode_handles.accel_dns);
                        let _ = accel_submenu.remove(&accel_manage);
                    }
                    advanced = expert;
                }
                let _ = mode_app.emit_to("main", "mynet:ui-mode-changed", ());
            }
            let _ = pro_panel.set_enabled(true);
        }
    });

    let node_app = app.handle().clone();
    let node_api = api.clone();
    let node_handles = handles.clone();
    let node_state = state.clone();
    thread::spawn(move || {
        while node_rx.recv().is_ok() {
            let outcome = node_api.probe_node_status();
            if apply_probe_to_menu(&node_handles, &node_state, &outcome) {
                fallback_to_diag_if_on_gui(&node_app, node_api.base());
            }
        }
    });
    let accel_api = api.clone();
    let accel_app = app.handle().clone();
    thread::spawn(move || {
        let mut shown = None;
        let mut next_event = std::time::Instant::now();
        // Login changes need not emit runtime events. Probe local status even
        // on a quiet stream. The device cache gates all background cloud reads.
        loop {
            // Bound status traffic even during event storms. Older daemons lack
            // a session identifier, so never reuse their device lists across
            // requests. Instead space out background probes. Clicks wake us now.
            match accel_rx.recv_timeout(Duration::from_secs(15)) {
                Err(RecvTimeoutError::Disconnected) => break,
                Ok(false) if std::time::Instant::now() < next_event => continue,
                _ => {}
            }
            let snap = accel_api.probe_acceleration_status();
            next_event = std::time::Instant::now()
                + Duration::from_secs(if snap.legacy_session { 15 } else { 2 });
            let next = (snap.devices.clone(), snap.active_id.clone());
            if shown.as_ref() != Some(&next) {
                let _ = handles.devices.set_enabled(false);
                while let Ok(Some(_)) = handles.devices.remove_at(0) {}
                for device in &snap.devices {
                    let current = device.id == snap.active_id;
                    let label = if current { format!("✓ {}（生效中）", device.label) } else { device.label.clone() };
                    if let Ok(item) = MenuItem::with_id(
                        &accel_app, format!("{ACCEL_DEVICE_PREFIX}{}", device.id),
                        label, device.selectable, None::<&str>,
                    ) {
                        let _ = handles.devices.append(&item);
                    }
                }
                shown = Some(next);
            }
            apply_accel_to_menu(&handles, &state, &snap);
        }
    });
    thread::spawn(move || {
        let notify = |kind| {
            if matches!(kind, Kind::Snapshot | Kind::Mode) {
                let _ = mode_tx.try_send(());
            }
            if kind != Kind::Mode {
                let _ = node_tx.try_send(());
            }
            if matches!(kind, Kind::Snapshot | Kind::Runtime) {
                let _ = accel_tx.try_send(false);
            }
        };
        while !QUITTING.load(Ordering::Relaxed) {
            runtime_events::subscribe(&api, notify);
            // Disconnected or older daemon: recover service state until SSE returns.
            notify(Kind::Snapshot);
            thread::sleep(RECONNECT_INTERVAL);
        }
    });

    Ok(())
}
