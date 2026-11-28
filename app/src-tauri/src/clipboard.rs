use std::io::Write;
use std::process::{Command, Stdio};

/// 将文本写入系统剪贴板（只写不读，对齐 mynet_tray/tray.go 纪律）。
pub fn copy_text(text: &str) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    {
        write_stdin("pbcopy", &[], text)
    }
    #[cfg(target_os = "windows")]
    {
        write_stdin("clip", &[], text)
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        let _ = text;
        Err("当前平台暂不支持剪贴板复制".to_string())
    }
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
fn write_stdin(program: &str, args: &[&str], text: &str) -> Result<(), String> {
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "复制到剪贴板失败".to_string())?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(text.as_bytes())
            .map_err(|_| "复制到剪贴板失败".to_string())?;
    }

    let status = child.wait().map_err(|_| "复制到剪贴板失败".to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err("复制到剪贴板失败".to_string())
    }
}
