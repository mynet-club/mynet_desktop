pub mod clipboard;
pub mod daemon;
pub mod local_api;
pub mod navigation;
pub mod tray;
pub mod tray_lock;

use local_api::{LocalApiClient, ProbePayload, PANEL_PATH};
use std::sync::Arc;
use tauri::{AppHandle, State, WebviewUrl, WebviewWindowBuilder, WindowEvent};
use tauri_plugin_autostart::MacosLauncher;
use tauri_plugin_opener::OpenerExt;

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

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let api = Arc::new(LocalApiClient::from_env());
    let setup_api = Arc::clone(&api);
    let tray_lock = tray_lock::acquire_or_takeover();

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            tray::focus_main_window(app);
        }))
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_autostart::init(
            MacosLauncher::LaunchAgent,
            None,
        ))
        .manage(AppState {
            api,
            _tray_lock: tray_lock,
        })
        .invoke_handler(tauri::generate_handler![
            probe_local_api,
            start_local_service,
            open_in_browser
        ])
        .setup(move |app| {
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
            Ok(())
        })
        .on_window_event(|window, event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = window.hide();
            }
        })
        .run(tauri::generate_context!())
        .expect("error while running MyNet Desktop");
}
