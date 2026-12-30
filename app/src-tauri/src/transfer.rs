//! A separate, unprivileged client window. No main-window IPC capabilities.
use std::{
    process::{Child, Command},
    sync::Mutex,
    time::Duration,
};
use tauri::{AppHandle, Manager, Runtime, WebviewUrl, WebviewWindowBuilder};
use url::Url;
static HELPER: Mutex<Option<Child>> = Mutex::new(None);
const BASE: &str = "http://127.0.0.1:54194/api/v1/xfer/";

fn allowed(url: &Url) -> bool {
    url.scheme() == "http"
        && url.host_str() == Some("127.0.0.1")
        && url.port() == Some(54194)
        && url.username().is_empty()
        && url.password().is_none()
        && matches!(
            url.path(),
            "/api/v1/xfer/open" | "/api/v1/xfer/panel" | "/api/v1/xfer/download"
        )
}

fn ensure_listener() -> Result<(), String> {
    let client = reqwest::blocking::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_millis(900))
        .build()
        .map_err(|e| e.to_string())?;
    let ready = || {
        client
            .get(format!("{BASE}open"))
            .send()
            .map(|r| {
                r.status().as_u16() == 303
                    && r.headers().get("location").and_then(|v| v.to_str().ok())
                        == Some("/api/v1/xfer/panel")
            })
            .unwrap_or(false)
    };
    let mut child = HELPER.lock().map_err(|_| "transfer process lock")?;
    if ready() {
        return Ok(());
    }
    if let Some(p) = child.as_mut() {
        if p.try_wait().map_err(|e| e.to_string())?.is_some() {
            *child = None
        }
    }
    if child.is_none() {
        let bin = std::env::current_exe()
            .map_err(|e| e.to_string())?
            .with_file_name("mynet-xfer-panel");
        if !bin.is_file() || bin.is_symlink() {
            return Err("找不到客户端内置的快传组件".into());
        }
        *child = Some(Command::new(bin).spawn().map_err(|e| e.to_string())?);
    }
    for _ in 0..30 {
        std::thread::sleep(Duration::from_millis(120));
        if ready() {
            return Ok(());
        }
    }
    Err("快传服务未就绪".into())
}

// Only start the copy nested in the signed desktop bundle. A development
// install may instead run the separately signed menu bar application.
pub fn album_path() -> Option<std::path::PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let app = exe.parent()?.parent()?.join("Helpers/MyNet Album.app");
    (app.is_dir() && !app.is_symlink() && app.join("Contents/MacOS/MyNetAlbum").is_file())
        .then_some(app)
}

pub fn show_album(background: bool) {
    let Some(path) = album_path() else { return };
    std::thread::spawn(move || {
        let mut open = Command::new("/usr/bin/open");
        if background {
            open.arg("-g");
        }
        open.arg(path);
        if background {
            open.args(["--args", "--background"]);
        }
        let _ = open.status();
    });
}

pub fn start() {
    show_album(true);
    std::thread::spawn(|| {
        if let Err(e) = ensure_listener() {
            eprintln!("MyNet Xfer: {e}");
        }
    });
}

pub fn show<R: Runtime>(app: &AppHandle<R>) {
    if let Some(win) = app.get_webview_window("transfer") {
        let _ = win.show();
        let _ = win.set_focus();
        return;
    }
    let handle = app.clone();
    std::thread::spawn(move || {
        if let Err(e) = ensure_listener() {
            eprintln!("MyNet Xfer: {e}");
            return;
        }
        let url = Url::parse(&format!("{BASE}open")).unwrap();
        if let Err(e) = WebviewWindowBuilder::new(&handle, "transfer", WebviewUrl::External(url))
            .title("MyNet · 文件快传与相册备份")
            .inner_size(740.0, 840.0)
            .min_inner_size(400.0, 480.0)
            .on_navigation(allowed)
            .build()
        {
            eprintln!("MyNet Xfer: {e}")
        }
    });
}
pub fn stop() {
    if let Ok(mut guard) = HELPER.lock() {
        if let Some(mut p) = guard.take() {
            if let Ok(None) = p.try_wait() {
                let _ = Command::new("/bin/kill")
                    .args(["-TERM", &p.id().to_string()])
                    .status();
                let _ = p.wait();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn transfer_window_is_local_only() {
        assert!(allowed(&Url::parse(&format!("{BASE}panel")).unwrap()));
        for bad in [
            "http://127.0.0.1:54194/api/v1/relay",
            "http://127.0.0.1:8096/api/v1/xfer/open",
            "https://example.com/api/v1/xfer/panel",
        ] {
            assert!(!allowed(&Url::parse(bad).unwrap()))
        }
    }
}
