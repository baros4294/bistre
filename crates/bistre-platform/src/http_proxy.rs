//! Environment-variable HTTP/HTTPS proxy resolution without `url` or `idna`.
//!
//! Honors `HTTPS_PROXY`/`https_proxy`, `HTTP_PROXY`/`http_proxy`, and `NO_PROXY`/`no_proxy`
//! for the provider client while keeping OTA, loopback, and public-web clients proxy-free.

#[cfg(any(windows, test))]
use base64::Engine as _;

use bistre_protocol::url_parse::Url;

#[derive(Debug, Clone)]
pub(crate) struct ProxyTarget {
    #[cfg(any(target_os = "linux", test))]
    pub(crate) scheme: String,
    pub(crate) host: String,
    pub(crate) port: u16,
    #[cfg(any(windows, test))]
    pub(crate) basic_auth: Option<String>,
    #[cfg(any(target_os = "linux", test))]
    pub(crate) userpwd: Option<String>,
}

#[cfg(any(target_os = "linux", test))]
impl ProxyTarget {
    pub(crate) fn curl_url(&self) -> String {
        format!("{}://{}:{}", self.scheme, self.host, self.port)
    }
}

/// Resolves the proxy for `url` from `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` env vars.
pub(crate) fn resolve_env_proxy(url: &Url) -> Option<ProxyTarget> {
    let scheme = url.scheme();
    let target_host = url.host_str()?;
    let target_port =
        url.port_or_known_default()
            .unwrap_or(if scheme.eq_ignore_ascii_case("https") {
                443
            } else {
                80
            });
    if is_no_proxy_match(target_host, target_port) {
        return None;
    }
    let raw = if scheme.eq_ignore_ascii_case("https") {
        first_non_empty_env(&["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"])
    } else if scheme.eq_ignore_ascii_case("http") {
        first_non_empty_env(&["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"])
    } else {
        None
    }?;
    parse_proxy_url(&raw)
}

fn first_non_empty_env(names: &[&str]) -> Option<String> {
    for name in names {
        if let Ok(val) = std::env::var(name) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

pub(crate) fn parse_proxy_url(raw: &str) -> Option<ProxyTarget> {
    let candidate = if raw.contains("://") {
        raw.to_owned()
    } else {
        format!("http://{raw}")
    };
    let Ok(parsed) = Url::parse(&candidate) else {
        return None;
    };
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    #[cfg(any(target_os = "linux", test))]
    let scheme = parsed.scheme().to_owned();
    let host = parsed.host_str()?.to_owned();
    let port = parsed.port_or_known_default().unwrap_or(80);
    #[cfg(any(windows, test, target_os = "linux"))]
    let creds = (!parsed.username().is_empty() || parsed.password().is_some())
        .then(|| format!("{}:{}", parsed.username(), parsed.password().unwrap_or("")));
    #[cfg(any(windows, test))]
    let basic_auth = creds.as_ref().map(|c| {
        format!(
            "Basic {}",
            base64::engine::general_purpose::STANDARD.encode(c.as_bytes())
        )
    });
    Some(ProxyTarget {
        #[cfg(any(target_os = "linux", test))]
        scheme,
        host,
        port,
        #[cfg(any(windows, test))]
        basic_auth,
        #[cfg(any(target_os = "linux", test))]
        userpwd: creds,
    })
}

fn is_no_proxy_match(host: &str, port: u16) -> bool {
    let Some(raw) = first_non_empty_env(&["NO_PROXY", "no_proxy"]) else {
        return false;
    };
    matches_no_proxy_list(&raw, host, port)
}

pub(crate) fn matches_no_proxy_list(no_proxy: &str, host: &str, port: u16) -> bool {
    let clean_host = host.trim_matches(['[', ']']).to_ascii_lowercase();
    for entry in no_proxy.split(',') {
        let token = entry.trim().to_ascii_lowercase();
        if token.is_empty() {
            continue;
        }
        if token == "*" {
            return true;
        }
        let (pattern_host, pattern_port) = split_no_proxy_host_port(&token);
        if let Some(p) = pattern_port
            && p != port
        {
            continue;
        }
        let pat = pattern_host.trim_start_matches('.');
        if pat.is_empty() {
            continue;
        }
        if clean_host == pat || clean_host.ends_with(&format!(".{pat}")) {
            return true;
        }
    }
    false
}

fn split_no_proxy_host_port(token: &str) -> (&str, Option<u16>) {
    if let Some(rest) = token.strip_prefix('[')
        && let Some((host, after)) = rest.split_once(']')
    {
        let port = after
            .strip_prefix(':')
            .and_then(|p| match p.parse::<u16>() {
                Ok(v) => Some(v),
                Err(_) => None,
            });
        return (host, port);
    }
    if let Some((host, p)) = token.rsplit_once(':')
        && !host.contains(':')
        && let Ok(port) = p.parse::<u16>()
    {
        return (host, Some(port));
    }
    (token, None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_proxy_proxy_url_parsing_behave_as_expected() {
        assert!(matches_no_proxy_list(
            "localhost,.internal.corp:8443",
            "localhost",
            80
        ));
        assert!(matches_no_proxy_list(
            "localhost,.internal.corp:8443",
            "api.internal.corp",
            8443
        ));
        assert!(!matches_no_proxy_list(
            "localhost,.internal.corp:8443",
            "api.internal.corp",
            443
        ));
        assert!(matches_no_proxy_list("*", "example.com", 443));

        let target = parse_proxy_url("http://user:pass@proxy.local:8080");
        assert!(target.is_some());
        if let Some(p) = target {
            assert_eq!(p.host, "proxy.local");
            assert_eq!(p.port, 8080);
            assert_eq!(p.basic_auth.as_deref(), Some("Basic dXNlcjpwYXNz"));
            assert_eq!(p.userpwd.as_deref(), Some("user:pass"));
        }
    }

    #[test]
    fn proxy_url_preserves_scheme_ipv6_brackets() {
        let plain_v6 = parse_proxy_url("http://[::1]:8080");
        assert!(plain_v6.is_some());
        if let Some(p) = plain_v6 {
            assert_eq!(p.scheme, "http");
            assert_eq!(p.host, "[::1]");
            assert_eq!(p.port, 8080);
            assert_eq!(p.curl_url(), "http://[::1]:8080");
        }

        let tls_v6 = parse_proxy_url("https://[::1]:8443");
        assert!(tls_v6.is_some());
        if let Some(p) = tls_v6 {
            assert_eq!(p.scheme, "https");
            assert_eq!(p.host, "[::1]");
            assert_eq!(p.port, 8443);
            assert_eq!(p.curl_url(), "https://[::1]:8443");
        }

        let tls_default = parse_proxy_url("https://proxy.corp");
        assert!(tls_default.is_some());
        if let Some(p) = tls_default {
            assert_eq!(p.scheme, "https");
            assert_eq!(p.host, "proxy.corp");
            assert_eq!(p.port, 443);
            assert_eq!(p.curl_url(), "https://proxy.corp:443");
        }

        let bare_v6 = parse_proxy_url("[::1]:3128");
        assert!(bare_v6.is_some());
        if let Some(p) = bare_v6 {
            assert_eq!(p.scheme, "http");
            assert_eq!(p.host, "[::1]");
            assert_eq!(p.port, 3128);
            assert_eq!(p.curl_url(), "http://[::1]:3128");
        }
    }
}
