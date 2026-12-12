//! Shared single-tray lock (`tray.lock`) for mutual exclusion between
//! `MyNet Desktop` (Tauri) and `MyNet Lite` (`mynet_tray`).
//!
//! Uses the exact same lock file path as `mynet_agent/cmd/mynet_tray/singleinstance.go`
//! (`<UserConfigDir>/MyNet/tray.lock`) and OS kernel advisory/mandatory file locks
//! (`flock` on Unix, `LockFileEx` on Windows), so locks are automatically released
//! by the OS kernel if either process exits or crashes.

use std::fs::{self, File, OpenOptions};
use std::path::PathBuf;
use std::process::Command;
use std::thread;
use std::time::Duration;

pub struct TrayLock {
    _file: File,
}

fn lock_file_path() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let home = std::env::var_os("HOME")?;
        let mut p = PathBuf::from(home);
        p.push("Library");
        p.push("Application Support");
        p.push("MyNet");
        p.push("tray.lock");
        Some(p)
    }
    #[cfg(target_os = "windows")]
    {
        let appdata = std::env::var_os("APPDATA")?;
        let mut p = PathBuf::from(appdata);
        p.push("MyNet");
        p.push("tray.lock");
        Some(p)
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let base = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .or_else(|| {
                std::env::var_os("HOME").map(|h| {
                    let mut p = PathBuf::from(h);
                    p.push(".config");
                    p
                })
            })?;
        Some(base.join("MyNet").join("tray.lock"))
    }
}

#[cfg(unix)]
fn try_lock_file(file: &File) -> bool {
    use std::os::fd::AsRawFd;
    const LOCK_EX: i32 = 2;
    const LOCK_NB: i32 = 4;
    extern "C" {
        fn flock(fd: i32, operation: i32) -> i32;
    }
    unsafe { flock(file.as_raw_fd(), LOCK_EX | LOCK_NB) == 0 }
}

#[cfg(windows)]
fn try_lock_file(file: &File) -> bool {
    use std::os::windows::io::AsRawHandle;
    const LOCKFILE_FAIL_IMMEDIATELY: u32 = 0x0000_0001;
    const LOCKFILE_EXCLUSIVE_LOCK: u32 = 0x0000_0002;
    #[repr(C)]
    struct Overlapped {
        internal: usize,
        internal_high: usize,
        offset: u32,
        offset_high: u32,
        h_event: *mut core::ffi::c_void,
    }
    extern "system" {
        fn LockFileEx(
            h_file: *mut core::ffi::c_void,
            dw_flags: u32,
            dw_reserved: u32,
            n_number_of_bytes_to_lock_low: u32,
            n_number_of_bytes_to_lock_high: u32,
            lp_overlapped: *mut Overlapped,
        ) -> i32;
    }
    let mut ov = Overlapped {
        internal: 0,
        internal_high: 0,
        offset: 0,
        offset_high: 0,
        h_event: std::ptr::null_mut(),
    };
    unsafe {
        LockFileEx(
            file.as_raw_handle(),
            LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
            0,
            1,
            0,
            &mut ov,
        ) != 0
    }
}

#[cfg(unix)]
fn stop_lite_tray() {
    // Gracefully terminate the current user's Lite tray so Desktop takes over the
    // single tray icon.
    //
    // Lite 有两条进程名，必须都杀：`mynet_tray`（/opt/mynet/bin 直跑）与
    // `MyNet`（macOS 安装器的 MyNet.app 里把 mynet_tray 复制成 MacOS/MyNet，
    // pkg 安装后的界面入口就是这一份）。只按 mynet_tray 匹配时，MyNet.app
    // 起的托盘会一直握着 tray.lock —— Desktop 拿不到锁却照样建自己的图标，
    // 于是菜单栏出现两个。
    let uid = unsafe {
        extern "C" {
            fn getuid() -> u32;
        }
        getuid()
    };
    let _ = Command::new("pkill")
        .args(["-TERM", "-u", &uid.to_string(), "-x", "mynet_tray"])
        .status();
    // MyNet.app 里的那份用可执行路径匹配（-f），避免误杀其它恰好叫 MyNet 的进程。
    let _ = Command::new("pkill")
        .args([
            "-TERM",
            "-u",
            &uid.to_string(),
            "-f",
            "/Applications/MyNet.app/Contents/MacOS/MyNet",
        ])
        .status();
}

#[cfg(windows)]
fn stop_lite_tray() {
    // Stop `mynet_tray.exe` in the current user session so Desktop takes over the single tray icon.
    let _ = Command::new("powershell")
        .args([
            "-NoProfile",
            "-WindowStyle",
            "Hidden",
            "-Command",
            "Get-Process -Name mynet_tray -ErrorAction SilentlyContinue | Stop-Process -Force",
        ])
        .status();
}

/// Acquires the shared `tray.lock` for `MyNet Desktop`.
/// If `MyNet Lite` (`mynet_tray` / `MyNet.app`) currently holds it, stops that
/// process and retries.
pub fn acquire_or_takeover() -> Option<TrayLock> {
    let path = lock_file_path()?;
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }

    let open_and_try = || -> Option<TrayLock> {
        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&path)
            .ok()?;
        if try_lock_file(&file) {
            Some(TrayLock { _file: file })
        } else {
            None
        }
    };

    if let Some(lock) = open_and_try() {
        return Some(lock);
    }

    // Lock is held (likely by Lite tray). Ask Lite to exit and take over.
    stop_lite_tray();
    for _ in 0..10 {
        thread::sleep(Duration::from_millis(150));
        if let Some(lock) = open_and_try() {
            return Some(lock);
        }
    }
    eprintln!(
        "[mynet-desktop] tray.lock 仍被其它托盘实例占用（{}）：本实例仍会创建自己的托盘图标，若菜单栏出现双图标，请退出 Lite 后重启 Desktop",
        path.display()
    );
    None
}
