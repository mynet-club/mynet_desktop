use crate::local_api::LocalApiClient;
#[cfg(target_os = "macos")]
use std::path::Path;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

const WAIT_STEP: Duration = Duration::from_millis(300);
const WAIT_ROUNDS: usize = 15; // 最多等待 4.5 秒让 mynetd 完成端口绑定

static STARTING: AtomicBool = AtomicBool::new(false);

fn wait_until_up(api: &LocalApiClient, rounds: usize) -> bool {
    for _ in 0..rounds {
        if api.probe_payload().ready {
            return true;
        }
        thread::sleep(WAIT_STEP);
    }
    api.probe_payload().ready
}

/// 尝试通过系统服务管理器拉起本机 mynetd（对齐 mynet_tray ensureDaemon，例外部署 E12）。
///
/// - 若本机服务已在线，直接返回 `Ok(false)`；
/// - 若已有拉起动作在途，仅等待就绪不重复弹授权框；
/// - 拉起后轮询 8096 最多 4.5s，就绪返回 `Ok(true)`。
pub fn ensure_mynetd_running(api: &LocalApiClient) -> Result<bool, String> {
    let probe = api.probe_payload();
    if probe.kind != "service_down" {
        return if probe.ready {
            Ok(false)
        } else {
            Err(probe.summary)
        };
    }

    if STARTING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Ok(wait_until_up(api, WAIT_ROUNDS));
    }

    struct ResetGuard;
    impl Drop for ResetGuard {
        fn drop(&mut self) {
            STARTING.store(false, Ordering::SeqCst);
        }
    }
    let _guard = ResetGuard;

    start_platform_service(api)?;

    if wait_until_up(api, WAIT_ROUNDS) {
        Ok(true)
    } else {
        Err("已尝试拉起 mynetd，但 8096 端口尚未就绪，请稍后重试或检查系统服务日志。".to_string())
    }
}

#[cfg(target_os = "macos")]
fn start_platform_service(api: &LocalApiClient) -> Result<(), String> {
    const PLIST: &str = "/Library/LaunchDaemons/club.mynet.mynetd.plist";

    // 1. 先尝试无提权 kickstart（plist 已加载时可直接拉起）
    let _ = Command::new("launchctl")
        .args(["kickstart", "system/club.mynet.mynetd"])
        .status();
    if wait_until_up(api, 4) {
        return Ok(());
    }

    if !Path::new(PLIST).exists() {
        return Err(
            "未检测到系统服务描述文件（/Library/LaunchDaemons/club.mynet.mynetd.plist），请先安装 MyNet Agent 安装包。"
                .to_string(),
        );
    }

    // 2. 尝试直接 bootstrap（若当前权限足够）
    let ok_boot = Command::new("launchctl")
        .args(["bootstrap", "system", PLIST])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if ok_boot && wait_until_up(api, 4) {
        return Ok(());
    }

    // 3. 普通用户从启动台打开时需 macOS 系统授权弹窗启动系统级 LaunchDaemon
    let script = format!(
        r#"do shell script "launchctl bootstrap system {PLIST} 2>/dev/null || true; launchctl kickstart -k system/club.mynet.mynetd" with administrator privileges"#
    );
    let status = Command::new("osascript")
        .args(["-e", &script])
        .status()
        .map_err(|e| format!("无法调用系统授权启动 mynetd：{e}"))?;

    if !status.success() {
        return Err("未完成管理员授权，mynetd 服务尚未启动。".to_string());
    }
    Ok(())
}

#[cfg(target_os = "windows")]
fn start_platform_service(api: &LocalApiClient) -> Result<(), String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x08000000;
    let ok = Command::new("sc.exe")
        .creation_flags(CREATE_NO_WINDOW)
        .args(["start", "mynetd", "desktop-resume"])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if ok && wait_until_up(api, 5) {
        return Ok(());
    }

    // 普通用户启动时通过 UAC 提权执行 sc.exe start mynetd
    let status = Command::new("powershell")
        .creation_flags(CREATE_NO_WINDOW)
        .args([
            "-NoProfile",
            "-Command",
            "$ErrorActionPreference = 'Stop'; $p = Start-Process sc.exe -ArgumentList 'start mynetd desktop-resume' -Verb RunAs -WindowStyle Hidden -Wait -PassThru; exit $p.ExitCode",
        ])
        .status()
        .map_err(|e| format!("无法调用系统服务管理器启动 mynetd：{e}"))?;

    if !status.success() && !api.probe_payload().ready {
        return Err("未能启动 Windows 服务 mynetd，请确认已安装并同意管理员授权。".to_string());
    }
    Ok(())
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn start_platform_service(_api: &LocalApiClient) -> Result<(), String> {
    let ok = Command::new("systemctl")
        .args(["start", "mynetd", "desktop-resume"])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if ok {
        return Ok(());
    }
    let _ = Command::new("/etc/init.d/mynetd").arg("start").status();
    Ok(())
}
