use std::process::Command;

use crate::error::HelperError;
use crate::platform::{
    MacServiceProxySnapshot, SystemProxyBackend, SystemProxySnapshot, UserContext,
};

#[derive(Debug, Default)]
pub struct MacosSystemProxyBackend;

impl SystemProxyBackend for MacosSystemProxyBackend {
    fn capture(&self, _user: &UserContext) -> Result<SystemProxySnapshot, HelperError> {
        let services = list_active_network_services()?;
        // Query all macOS network services concurrently; each read-only `networksetup`
        // subprocess otherwise adds ~100 ms sequentially per interface.
        let captured_services: Vec<MacServiceProxySnapshot> = std::thread::scope(|scope| {
            let handles: Vec<_> = services
                .into_iter()
                .map(|service| {
                    scope.spawn(move || {
                        let (web_enabled, web_server, web_port) =
                            query_proxy_state(&service, "-getwebproxy");
                        let (secure_enabled, secure_server, secure_port) =
                            query_proxy_state(&service, "-getsecurewebproxy");
                        let (socks_enabled, socks_server, socks_port) =
                            query_proxy_state(&service, "-getsocksfirewallproxy");
                        let bypass_domains = query_bypass_domains(&service);
                        MacServiceProxySnapshot {
                            service_name: service,
                            http_enabled: web_enabled,
                            http_server: web_server,
                            http_port: web_port,
                            https_enabled: secure_enabled,
                            https_server: secure_server,
                            https_port: secure_port,
                            socks_enabled,
                            socks_server,
                            socks_port,
                            bypass_domains,
                        }
                    })
                })
                .collect();
            handles
                .into_iter()
                .filter_map(|handle| handle.join().ok())
                .collect()
        });

        Ok(SystemProxySnapshot {
            captured: true,
            platform: "macos".to_string(),
            macos_services: captured_services,
            ..SystemProxySnapshot::default()
        })
    }

    fn apply(
        &self,
        listen_addr: &str,
        bypass_list: &[String],
        _user: &UserContext,
    ) -> Result<(), HelperError> {
        let (host, port) = split_host_port(listen_addr)?;
        let services = list_active_network_services()?;
        if services.is_empty() {
            return Err(HelperError::Network(
                "no active macOS network services found".to_string(),
            ));
        }

        let mut applied_count = 0usize;
        let mut first_non_perm_err: Option<HelperError> = None;
        for service in &services {
            match apply_to_service(service, host, &port, bypass_list) {
                Ok(()) => applied_count += 1,
                Err(err @ HelperError::Unauthorized(_)) => return Err(err),
                Err(err) => {
                    tracing::warn!(
                        event = "macos_system_proxy_service_skipped",
                        service = %service,
                        err = %err,
                        "skipped network service that rejected system proxy configuration"
                    );
                    if first_non_perm_err.is_none() {
                        first_non_perm_err = Some(err);
                    }
                }
            }
        }
        if applied_count == 0 {
            return first_non_perm_err.map_or(Ok(()), Err);
        }
        Ok(())
    }

    fn restore(&self, snapshot: &SystemProxySnapshot) -> Result<(), HelperError> {
        let mut restored_count = 0usize;
        let mut first_non_perm_err: Option<HelperError> = None;
        for svc in &snapshot.macos_services {
            match restore_service(svc) {
                Ok(()) => restored_count += 1,
                Err(err @ HelperError::Unauthorized(_)) => return Err(err),
                Err(err) => {
                    tracing::warn!(
                        event = "macos_system_proxy_restore_service_skipped",
                        service = %svc.service_name,
                        err = %err,
                        "skipped network service that rejected system proxy restore"
                    );
                    if first_non_perm_err.is_none() {
                        first_non_perm_err = Some(err);
                    }
                }
            }
        }
        if restored_count == 0 && !snapshot.macos_services.is_empty() {
            return first_non_perm_err.map_or(Ok(()), Err);
        }
        Ok(())
    }

    fn clear_blind(&self, _user: &UserContext) -> Result<(), HelperError> {
        let services = list_active_network_services()?;
        let mut cleared_count = 0usize;
        let mut first_non_perm_err: Option<HelperError> = None;
        for service in &services {
            match clear_service(service) {
                Ok(()) => cleared_count += 1,
                Err(err @ HelperError::Unauthorized(_)) => return Err(err),
                Err(err) => {
                    tracing::warn!(
                        event = "macos_system_proxy_clear_service_skipped",
                        service = %service,
                        err = %err,
                        "skipped network service that rejected blind system proxy clear"
                    );
                    if first_non_perm_err.is_none() {
                        first_non_perm_err = Some(err);
                    }
                }
            }
        }
        if cleared_count == 0 && !services.is_empty() {
            return first_non_perm_err.map_or(Ok(()), Err);
        }
        Ok(())
    }
}

pub fn list_active_network_services() -> Result<Vec<String>, HelperError> {
    let output = Command::new("networksetup")
        .arg("-listallnetworkservices")
        .output()
        .map_err(|err| HelperError::Network(format!("failed to execute networksetup: {err}")))?;
    if !output.status.success() {
        return Err(HelperError::Network(format!(
            "networksetup -listallnetworkservices failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let services = text
        .lines()
        .skip(1)
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('*'))
        .map(ToString::to_string)
        .collect();
    Ok(services)
}

fn query_proxy_state(service: &str, flag: &str) -> (bool, String, u16) {
    let Ok(output) = Command::new("networksetup").args([flag, service]).output() else {
        return (false, String::new(), 0);
    };
    if !output.status.success() {
        return (false, String::new(), 0);
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let mut enabled = false;
    let mut server = String::new();
    let mut port = 0u16;
    for line in text.lines() {
        if let Some(val) = line.strip_prefix("Enabled:") {
            enabled = val.trim().eq_ignore_ascii_case("yes");
        } else if let Some(val) = line.strip_prefix("Server:") {
            server = val.trim().to_string();
        } else if let Some(val) = line.strip_prefix("Port:") {
            port = val.trim().parse::<u16>().unwrap_or(0);
        }
    }
    (enabled, server, port)
}

fn query_bypass_domains(service: &str) -> Vec<String> {
    let Ok(output) = Command::new("networksetup")
        .args(["-getproxybypassdomains", service])
        .output()
    else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&output.stdout);
    if text.contains("There aren't any bypass domains") {
        return Vec::new();
    }
    text.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(ToString::to_string)
        .collect()
}

fn apply_to_service(
    service: &str,
    host: &str,
    port: &str,
    bypass_list: &[String],
) -> Result<(), HelperError> {
    // macOS `networksetup -set*proxy` already enables each proxy on commit, avoiding
    // three redundant `SCPreferencesCommitChanges` round-trips per interface.
    run_networksetup(&["-setwebproxy", service, host, port])?;
    run_networksetup(&["-setsecurewebproxy", service, host, port])?;
    run_networksetup(&["-setsocksfirewallproxy", service, host, port])?;

    let mut bypass_args: Vec<&str> = vec!["-setproxybypassdomains", service];
    if bypass_list.is_empty() {
        bypass_args.push("Empty");
    } else {
        for domain in bypass_list {
            bypass_args.push(domain.as_str());
        }
    }
    run_networksetup(&bypass_args)
}

fn restore_service(svc: &MacServiceProxySnapshot) -> Result<(), HelperError> {
    if svc.http_enabled && !svc.http_server.is_empty() && svc.http_port > 0 {
        let port = svc.http_port.to_string();
        run_networksetup(&["-setwebproxy", &svc.service_name, &svc.http_server, &port])?;
    } else {
        run_networksetup(&["-setwebproxystate", &svc.service_name, "off"])?;
    }
    if svc.https_enabled && !svc.https_server.is_empty() && svc.https_port > 0 {
        let port = svc.https_port.to_string();
        run_networksetup(&[
            "-setsecurewebproxy",
            &svc.service_name,
            &svc.https_server,
            &port,
        ])?;
    } else {
        run_networksetup(&["-setsecurewebproxystate", &svc.service_name, "off"])?;
    }
    if svc.socks_enabled && !svc.socks_server.is_empty() && svc.socks_port > 0 {
        let port = svc.socks_port.to_string();
        run_networksetup(&[
            "-setsocksfirewallproxy",
            &svc.service_name,
            &svc.socks_server,
            &port,
        ])?;
    } else {
        run_networksetup(&["-setsocksfirewallproxystate", &svc.service_name, "off"])?;
    }
    let mut bypass_args: Vec<&str> = vec!["-setproxybypassdomains", &svc.service_name];
    if svc.bypass_domains.is_empty() {
        bypass_args.push("Empty");
    } else {
        for domain in &svc.bypass_domains {
            bypass_args.push(domain.as_str());
        }
    }
    run_networksetup(&bypass_args)
}

fn clear_service(service: &str) -> Result<(), HelperError> {
    for flag in [
        "-setwebproxystate",
        "-setsecurewebproxystate",
        "-setsocksfirewallproxystate",
    ] {
        run_networksetup(&[flag, service, "off"])?;
    }
    Ok(())
}

fn run_networksetup(args: &[&str]) -> Result<(), HelperError> {
    let output = Command::new("networksetup")
        .args(args)
        .output()
        .map_err(|err| HelperError::Network(format!("networksetup invocation failed: {err}")))?;
    if !output.status.success() {
        // networksetup prints `** Error: Command requires admin privileges.` to stdout on macOS 15+.
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        let detail = match (stderr.trim(), stdout.trim()) {
            ("", out) => out.to_string(),
            (err, "") => err.to_string(),
            (err, out) => format!("{err}; {out}"),
        };
        let lower = detail.to_ascii_lowercase();
        if lower.contains("requires admin privileges")
            || lower.contains("not authorized")
            || lower.contains("permission denied")
        {
            return Err(HelperError::Unauthorized(format!(
                "networksetup {args:?} requires administrator privileges: {detail}"
            )));
        }
        return Err(HelperError::Network(format!(
            "networksetup {args:?} failed: {detail}"
        )));
    }
    Ok(())
}

fn split_host_port(addr: &str) -> Result<(&str, String), HelperError> {
    let (host, port_raw) = addr.rsplit_once(':').ok_or_else(|| {
        HelperError::InvalidInput(format!("listen_addr '{addr}' must be in host:port format"))
    })?;
    let port: u16 = port_raw
        .parse()
        .map_err(|_| HelperError::InvalidInput(format!("invalid port in listen_addr '{addr}'")))?;
    Ok((host.trim_matches(['[', ']']), port.to_string()))
}
