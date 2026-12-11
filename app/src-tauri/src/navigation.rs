use std::net::Ipv4Addr;
use url::Url;

/// 判断导航目标 URL 是否允许在 Tauri WebView 内打开。
///
/// 仅放行：
/// - `tauri://...`
/// - `http://tauri.localhost/...` 与 `https://tauri.localhost/...`
/// - 本机 API 同源地址（默认回环 8096，兼容 MYNET_LOCAL_API 覆盖与 localhost 回环别名）
/// - `about:blank`
///
/// 其余外链一律返回 `false`，由调用方转交系统默认浏览器打开。
pub fn is_allowed_navigation(url: &Url, api_base: &str) -> bool {
    if url.as_str() == "about:blank" {
        return true;
    }

    match url.scheme() {
        "tauri" => true,
        "https" => matches!(url.host_str(), Some("tauri.localhost")),
        "http" => {
            if matches!(url.host_str(), Some("tauri.localhost")) {
                return true;
            }
            matches_api_base(url, api_base)
        }
        _ => false,
    }
}

fn matches_api_base(url: &Url, api_base: &str) -> bool {
    let Ok(expected) = Url::parse(&format!("http://{api_base}")) else {
        return false;
    };
    let (Some(got_host), Some(exp_host)) = (url.host_str(), expected.host_str()) else {
        return false;
    };
    let got_port = url.port_or_known_default();
    let exp_port = expected.port_or_known_default();
    if got_port != exp_port {
        return false;
    }

    if got_host.eq_ignore_ascii_case(exp_host) {
        return true;
    }

    is_loopback_alias(got_host) && is_loopback_alias(exp_host)
}

fn is_loopback_alias(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    host.parse::<Ipv4Addr>()
        .map(|ip| ip.is_loopback())
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allows_tauri_and_local_api_urls() {
        let host = Ipv4Addr::LOCALHOST;
        let base = format!("{host}:8096");
        let urls = [
            "tauri://localhost/index.html".to_string(),
            "http://tauri.localhost/index.html".to_string(),
            "https://tauri.localhost/".to_string(),
            format!("http://{host}:8096/gui/"),
            format!("http://{host}:8096/gui/lite"),
            format!("http://{host}:8096/gui/diagnostics"),
            format!("http://{host}:8096/gui/acceleration"),
            "http://localhost:8096/gui/".to_string(),
            "about:blank".to_string(),
        ];
        for u in urls {
            let parsed = Url::parse(&u).unwrap();
            assert!(is_allowed_navigation(&parsed, &base), "should allow {u}");
        }
    }

    #[test]
    fn blocks_external_and_wrong_port_urls() {
        let host = Ipv4Addr::LOCALHOST;
        let base = format!("{host}:8096");
        let urls = [
            "https://mynet.club/".to_string(),
            "https://example.com/docs".to_string(),
            format!("http://{host}:9999/gui/"),
            format!("https://{host}:8096/gui/"),
            format!("http://{host}.example.com:8096/"),
            "http://tauri.localhost.example.com/".to_string(),
            "ftp://example.com/resource".to_string(),
        ];
        for u in urls {
            let parsed = Url::parse(&u).unwrap();
            assert!(!is_allowed_navigation(&parsed, &base), "should block {u}");
        }
    }

    #[test]
    fn respects_custom_api_base_override() {
        let host = Ipv4Addr::LOCALHOST;
        let base = format!("{host}:18096");
        assert!(is_allowed_navigation(
            &Url::parse(&format!("http://{host}:18096/gui/")).unwrap(),
            &base
        ));
        assert!(!is_allowed_navigation(
            &Url::parse(&format!("http://{host}:8096/gui/")).unwrap(),
            &base
        ));
    }
}
