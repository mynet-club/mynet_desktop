/// Coordinated release identity, independent of the shell package version.
pub const RELEASE_BUILD: &str = "e2a99408";

pub mod assistant_auth;
pub mod clipboard;
pub mod daemon;
pub mod local_api;
pub mod navigation;
mod runtime_events;
#[cfg(target_os = "macos")]
mod transfer;
pub mod tray;
pub mod tray_lock;
mod upgrade_inbox;
pub mod updater;

use assistant_auth::{
    AssistantConfirmExecuteInput, AssistantConfirmExecuteOutput, TrustedHostStatus,
};
use local_api::{LocalApiClient, ProbePayload, UpgradeConfigPatch, UpgradeStatusData, PANEL_PATH};
use std::sync::Arc;
use tauri::{AppHandle, Manager, RunEvent, State, WebviewUrl, WebviewWindowBuilder, WindowEvent};
use tauri_plugin_autostart::MacosLauncher;
use tauri_plugin_opener::OpenerExt;
use updater::{DesktopUpdateSnapshot, UpdaterState};

pub struct AppState {
    pub api: Arc<LocalApiClient>,
    _tray_lock: Option<tray_lock::TrayLock>,
}

#[tauri::command]
async fn probe_local_api(state: State<'_, AppState>) -> Result<ProbePayload, String> {
    let api = Arc::clone(&state.api);
    tauri::async_runtime::spawn_blocking(move || api.probe_payload())
        .await
        .map_err(|e| format!("probe task join error: {e}"))
}

#[tauri::command]
async fn start_local_service(state: State<'_, AppState>) -> Result<ProbePayload, String> {
    let api = Arc::clone(&state.api);
    tauri::async_runtime::spawn_blocking(move || {
        daemon::ensure_mynetd_running(&api)?;
        Ok(api.probe_payload())
    })
    .await
    .map_err(|e| format!("start service task join error: {e}"))?
}

#[tauri::command]
fn open_in_browser(
    app: AppHandle,
    state: State<'_, AppState>,
    path: Option<String>,
) -> Result<(), String> {
    let target = path.as_deref().unwrap_or(PANEL_PATH);
    let url = state.api.route_url(target);
    app.opener()
        .open_url(url, None::<&str>)
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn get_upgrade_status(state: State<'_, AppState>) -> Result<UpgradeStatusData, String> {
    let api = Arc::clone(&state.api);
    tauri::async_runtime::spawn_blocking(move || api.get_upgrade_status())
        .await
        .map_err(|e| format!("upgrade status task error: {e}"))?
}

#[tauri::command]
async fn trigger_service_upgrade_check(
    state: State<'_, AppState>,
) -> Result<UpgradeStatusData, String> {
    let api = Arc::clone(&state.api);
    tauri::async_runtime::spawn_blocking(move || api.trigger_upgrade_check())
        .await
        .map_err(|e| format!("upgrade check task error: {e}"))?
}

#[tauri::command]
async fn set_upgrade_config(
    state: State<'_, AppState>,
    patch: UpgradeConfigPatch,
) -> Result<UpgradeStatusData, String> {
    let api = Arc::clone(&state.api);
    tauri::async_runtime::spawn_blocking(move || api.set_upgrade_config(&patch))
        .await
        .map_err(|e| format!("upgrade config task error: {e}"))?
}

#[tauri::command]
fn get_desktop_update_status(state: State<'_, Arc<UpdaterState>>) -> DesktopUpdateSnapshot {
    state.snapshot()
}

#[tauri::command]
async fn check_desktop_update(app: AppHandle) -> Result<DesktopUpdateSnapshot, String> {
    updater::check_and_prepare(&app, None).await
}

#[tauri::command]
fn install_desktop_update(app: AppHandle) -> Result<(), String> {
    updater::install_prepared_and_restart(&app)
}

#[tauri::command]
async fn send_desktop_client_hello(
    state: State<'_, AppState>,
    updater_state: State<'_, Arc<UpdaterState>>,
) -> Result<UpgradeStatusData, String> {
    let api = Arc::clone(&state.api);
    let ustate = Arc::clone(&updater_state);
    tauri::async_runtime::spawn_blocking(move || updater::perform_client_hello(&api, &ustate))
        .await
        .map_err(|e| format!("client-hello task error: {e}"))?
}

#[tauri::command]
fn assistant_trusted_host_status() -> TrustedHostStatus {
    assistant_auth::trusted_host_status()
}

#[tauri::command]
async fn confirm_and_execute_assistant_operation(
    window: tauri::WebviewWindow,
    state: State<'_, AppState>,
    input: AssistantConfirmExecuteInput,
) -> Result<AssistantConfirmExecuteOutput, String> {
    let current_url = window
        .url()
        .map_err(|e| format!("无法校验当前窗口来源：{e}"))?;
    if !navigation::is_allowed_navigation(&current_url, state.api.base()) {
        return Err("当前窗口来源不在本机可信白名单内，拒绝执行确认".to_string());
    }
    let api = Arc::clone(&state.api);
    tauri::async_runtime::spawn_blocking(move || {
        assistant_auth::confirm_and_execute_interactive(&api, &input)
    })
    .await
    .map_err(|e| format!("assistant confirm task error: {e}"))?
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let api = Arc::new(LocalApiClient::from_env());
    let setup_api = Arc::clone(&api);
    let tray_lock = tray_lock::acquire_or_takeover();
    let updater_state = Arc::new(UpdaterState::new(env!("CARGO_PKG_VERSION")));

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            tray::focus_main_window(app);
        }))
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_autostart::init(
            MacosLauncher::LaunchAgent,
            None,
        ))
        .plugin(tauri_plugin_updater::Builder::new().build())
        .plugin(tauri_plugin_process::init())
        .manage(AppState {
            api,
            _tray_lock: tray_lock,
        })
        .manage(updater_state)
        .invoke_handler(tauri::generate_handler![
            tray::ui_mode_changed,
            probe_local_api,
            start_local_service,
            open_in_browser,
            get_upgrade_status,
            trigger_service_upgrade_check,
            set_upgrade_config,
            get_desktop_update_status,
            check_desktop_update,
            install_desktop_update,
            send_desktop_client_hello,
            assistant_trusted_host_status,
            confirm_and_execute_assistant_operation
        ])
        .setup(move |app| {
            #[cfg(target_os = "macos")]
            {
                use tauri::menu::{AboutMetadata, Menu, MenuItemKind, PredefinedMenuItem};
                let menu = Menu::default(app.handle())?;
                // Tauri's default macOS application submenu begins with About.
                if let Some(MenuItemKind::Submenu(application)) = menu.items()?.first() {
                    let metadata = AboutMetadata {
                        name: Some("MyNet Desktop".into()),
                        version: Some(format!("{} · {}", env!("CARGO_PKG_VERSION"), RELEASE_BUILD)),
                        ..Default::default()
                    };
                    let about = PredefinedMenuItem::about(app, None, Some(metadata))?;
                    application.remove_at(0)?;
                    application.prepend(&about)?;
                }
                app.set_menu(menu)?;
            }
            let nav_handle = app.handle().clone();
            let nav_api_base = setup_api.base().to_string();

            WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                .title("MyNet Desktop")
                .inner_size(1160.0, 740.0)
                .min_inner_size(840.0, 580.0)
                .center()
                .on_navigation(move |url| {
                    if navigation::is_allowed_navigation(url, &nav_api_base) {
                        true
                    } else {
                        let _ = nav_handle.opener().open_url(url.as_str(), None::<&str>);
                        false
                    }
                })
                .build()?;

            tray::setup_tray(app, setup_api)?;
            #[cfg(target_os = "macos")]
            if std::env::args().any(|a| a == "--xfer") {
                transfer::show(app.handle());
            } else {
                transfer::start();
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = window.hide();
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building MyNet Desktop")
        .run(|app_handle, event| {
            // Dock 重开时，即使其他窗口可见，也要恢复被关闭按钮隐藏的主窗口。
            #[cfg(target_os = "macos")]
            if let RunEvent::Reopen { .. } = event {
                tray::focus_main_window(app_handle);
            }
            #[cfg(target_os = "macos")]
            if matches!(event, RunEvent::Exit) { transfer::stop(); }
            if let RunEvent::ExitRequested { api, code, .. } = event {
                if code.is_none() {
                    api.prevent_exit();
                    let state = app_handle.state::<AppState>();
                    tray::request_clean_quit(app_handle, Arc::clone(&state.api), None);
                }
            }
        });
}
