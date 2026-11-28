use crate::local_api::{
    LocalApiClient, ProbeOutcome, TunnelOp, ACCEL_PATH, DIAG_PATH, PANEL_PATH,
};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{App, AppHandle, Manager, Runtime};
use tauri_plugin_opener::OpenerExt;
use url::Url;

const POLL_INTERVAL: Duration = Duration::from_secs(3);

const ID_STATUS: &str = "tray_status";
const ID_TOGGLE: &str = "tray_toggle";
const ID_PANEL: &str = "tray_panel";
const ID_DIAG: &str = "tray_diag";
const ID_ACCEL: &str = "tray_accel";
const ID_BROWSER: &str = "tray_browser";
const ID_RELOAD: &str = "tray_reload";
const ID_QUIT: &str = "tray_quit";

struct TrayState {
    busy: bool,
    pending_op: Option<TunnelOp>,
    next_op: Option<TunnelOp>,
}

struct TrayMenuHandles<R: Runtime> {
    status: MenuItem<R>,
    toggle: MenuItem<R>,
}

pub fn focus_main_window<R: Runtime>(app: &AppHandle<R>) {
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

fn apply_probe_to_menu<R: Runtime>(
    handles: &TrayMenuHandles<R>,
    state: &Arc<Mutex<TrayState>>,
    outcome: &ProbeOutcome,
) {
    let (toggle_label, toggle_enabled, next_op) = outcome.tunnel_action();
    let mut guard = state.lock().unwrap();
    guard.next_op = next_op;
    let is_busy = guard.busy;
    let pending_op = guard.pending_op;
    drop(guard);

    let _ = handles.status.set_text(outcome.tray_status_label());
    if is_busy {
        let label = pending_op.map(|op| op.busy_label()).unwrap_or("处理中…");
        let _ = handles.toggle.set_text(label);
        let _ = handles.toggle.set_enabled(false);
    } else {
        let _ = handles.toggle.set_text(toggle_label);
        let _ = handles.toggle.set_enabled(toggle_enabled);
    }
}

pub fn setup_tray<R: Runtime>(app: &App<R>, api: Arc<LocalApiClient>) -> tauri::Result<()> {
    let status = MenuItem::with_id(app, ID_STATUS, "状态：正在检查…", false, None::<&str>)?;
    let toggle = MenuItem::with_id(app, ID_TOGGLE, "连接隧道", false, None::<&str>)?;
    let panel = MenuItem::with_id(app, ID_PANEL, "打开主面板", true, None::<&str>)?;
    let diag = MenuItem::with_id(app, ID_DIAG, "查看诊断", true, None::<&str>)?;
    let accel = MenuItem::with_id(app, ID_ACCEL, "网络加速", true, None::<&str>)?;
    let browser = MenuItem::with_id(app, ID_BROWSER, "在浏览器中打开", true, None::<&str>)?;
    let reload = MenuItem::with_id(app, ID_RELOAD, "重新加载页面", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, ID_QUIT, "退出客户端", true, None::<&str>)?;

    let sep1 = PredefinedMenuItem::separator(app)?;
    let sep2 = PredefinedMenuItem::separator(app)?;
    let sep3 = PredefinedMenuItem::separator(app)?;
    let sep4 = PredefinedMenuItem::separator(app)?;

    let menu = Menu::with_items(
        app,
        &[
            &status, &sep1, &toggle, &sep2, &panel, &diag, &accel, &sep3, &browser, &reload, &sep4,
            &quit,
        ],
    )?;

    let handles = Arc::new(TrayMenuHandles { status, toggle });
    let state = Arc::new(Mutex::new(TrayState {
        busy: false,
        pending_op: None,
        next_op: None,
    }));

    let click_api = Arc::clone(&api);
    let click_handles = Arc::clone(&handles);
    let click_state = Arc::clone(&state);

    let mut builder = TrayIconBuilder::with_id("mynet-desktop-tray")
        .menu(&menu)
        .tooltip("MyNet Desktop")
        .show_menu_on_left_click(true)
        .on_menu_event(move |app_handle, event| match event.id().as_ref() {
            ID_TOGGLE => {
                let op_opt = {
                    let mut guard = click_state.lock().unwrap();
                    if guard.busy {
                        None
                    } else if let Some(op) = guard.next_op {
                        guard.busy = true;
                        guard.pending_op = Some(op);
                        Some(op)
                    } else {
                        None
                    }
                };

                if let Some(op) = op_opt {
                    let _ = click_handles.toggle.set_text(op.busy_label());
                    let _ = click_handles.toggle.set_enabled(false);

                    let worker_api = Arc::clone(&click_api);
                    let worker_handles = Arc::clone(&click_handles);
                    let worker_state = Arc::clone(&click_state);
                    thread::spawn(move || {
                        let _ = worker_api.run_tunnel_op(op);
                        let outcome = worker_api.probe_node_status();
                        {
                            let mut guard = worker_state.lock().unwrap();
                            guard.busy = false;
                            guard.pending_op = None;
                        }
                        apply_probe_to_menu(&worker_handles, &worker_state, &outcome);
                    });
                }
            }
            ID_PANEL => {
                let url = click_api.route_url(PANEL_PATH);
                navigate_main_window(app_handle, &url);
            }
            ID_DIAG => {
                let url = click_api.route_url(DIAG_PATH);
                navigate_main_window(app_handle, &url);
            }
            ID_ACCEL => {
                let url = click_api.route_url(ACCEL_PATH);
                navigate_main_window(app_handle, &url);
            }
            ID_BROWSER => {
                let url = click_api.gui_url();
                let _ = app_handle.opener().open_url(url, None::<&str>);
            }
            ID_RELOAD => {
                reload_main_window(app_handle);
            }
            ID_QUIT => {
                // 仅退出桌面客户端本身，绝不停后台 mynetd 服务。
                app_handle.exit(0);
            }
            _ => {}
        });

    if let Some(icon) = app.default_window_icon().cloned() {
        builder = builder.icon(icon);
    }

    builder.build(app)?;

    // 每 3 秒后台轮询本机 8096 节点状态并刷新托盘菜单。
    thread::spawn(move || loop {
        let outcome = api.probe_node_status();
        apply_probe_to_menu(&handles, &state, &outcome);
        thread::sleep(POLL_INTERVAL);
    });

    Ok(())
}
