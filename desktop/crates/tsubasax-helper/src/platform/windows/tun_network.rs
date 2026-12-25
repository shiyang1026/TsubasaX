use std::path::Path;
use std::process::Command;

use crate::error::HelperError;
use crate::platform::{TunNetworkBackend, TunNetworkSnapshot, TunPrepareSpec, TunRollbackReport};

pub const FIREWALL_RULE_IN: &str = "TsubasaX-Helper-Core-In";
pub const FIREWALL_RULE_OUT: &str = "TsubasaX-Helper-Core-Out";
const DEFAULT_TUN_GATEWAY_V4: &str = "172.19.0.1";
const DEFAULT_TUN_GATEWAY_V6: &str = "fdfe:dcba:9876::1";

#[derive(Debug, Default)]
pub struct WindowsTunNetworkBackend;

impl TunNetworkBackend for WindowsTunNetworkBackend {
    fn capture(&self) -> Result<TunNetworkSnapshot, HelperError> {
        let default_gateway = query_default_ipv4_gateway();
        Ok(TunNetworkSnapshot {
            has_dns: true,
            has_routes: true,
            tun_interface_name: None,
            default_gateway,
            firewall_rule_names: vec![FIREWALL_RULE_IN.to_string(), FIREWALL_RULE_OUT.to_string()],
            macos_dns_services: Vec::new(),
        })
    }

    fn prepare(&self, spec: &TunPrepareSpec) -> Result<Vec<String>, HelperError> {
        // netsh advfirewall rejects Rust's \\?\ verbatim prefix from fs::canonicalize.
        let program = strip_verbatim_prefix(&spec.core_binary);
        let mut installed_rules = Vec::new();
        for (rule_name, dir) in [(FIREWALL_RULE_IN, "in"), (FIREWALL_RULE_OUT, "out")] {
            let _ = remove_firewall_rule(rule_name);
            add_firewall_allow_rule(rule_name, dir, &program)?;
            installed_rules.push(rule_name.to_string());
        }
        tracing::info!(
            event = "windows_tun_prepared",
            interface = %spec.interface_name,
            mtu = spec.mtu,
            strict_route = spec.strict_route,
            ipv6 = spec.ipv6,
            "configured windows firewall allow rules for tsubasax-core TUN mode"
        );
        Ok(installed_rules)
    }

    fn rollback(
        &self,
        snapshot: Option<&TunNetworkSnapshot>,
        force: bool,
    ) -> Result<TunRollbackReport, HelperError> {
        let mut report = TunRollbackReport::default();

        let rules: Vec<String> = snapshot
            .filter(|snap| !snap.firewall_rule_names.is_empty())
            .map_or_else(
                || vec![FIREWALL_RULE_IN.to_string(), FIREWALL_RULE_OUT.to_string()],
                |snap| snap.firewall_rule_names.clone(),
            );
        let mut firewall_ok = true;
        for rule in &rules {
            if let Err(err) = remove_firewall_rule(rule) {
                firewall_ok = false;
                report
                    .warnings
                    .push(format!("failed to delete firewall rule '{rule}': {err}"));
            }
        }
        report.removed_firewall = firewall_ok;

        if force
            || snapshot
                .and_then(|s| s.tun_interface_name.as_deref())
                .is_some()
        {
            cleanup_stale_tun_routes();
            report.restored_routes = true;
            report.removed_tun = true;
        }

        if let Err(err) = flush_windows_dns_cache() {
            report
                .warnings
                .push(format!("failed to flush Windows DNS resolver cache: {err}"));
        } else {
            report.restored_dns = true;
        }

        Ok(report)
    }
}

#[must_use]
pub fn strip_verbatim_prefix(path: &Path) -> String {
    let raw = path.to_string_lossy();
    if let Some(unc) = raw.strip_prefix(r"\\?\UNC\") {
        return format!(r"\\{unc}");
    }
    if let Some(stripped) = raw.strip_prefix(r"\\?\") {
        return stripped.to_string();
    }
    raw.into_owned()
}

fn add_firewall_allow_rule(name: &str, direction: &str, program: &str) -> Result<(), HelperError> {
    let output = Command::new("netsh")
        .args([
            "advfirewall",
            "firewall",
            "add",
            "rule",
            &format!("name={name}"),
            &format!("dir={direction}"),
            "action=allow",
            &format!("program={program}"),
            "profile=any",
            "enable=yes",
        ])
        .output()
        .map_err(|err| {
            HelperError::Network(format!("failed to invoke netsh advfirewall: {err}"))
        })?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        return Err(HelperError::Network(format!(
            "netsh advfirewall add rule '{name}' failed: {} {}",
            stdout.trim(),
            stderr.trim()
        )));
    }
    Ok(())
}

fn remove_firewall_rule(name: &str) -> Result<(), HelperError> {
    let output = Command::new("netsh")
        .args([
            "advfirewall",
            "firewall",
            "delete",
            "rule",
            &format!("name={name}"),
        ])
        .output()
        .map_err(|err| {
            HelperError::Network(format!("failed to invoke netsh delete rule: {err}"))
        })?;
    if output.status.success() {
        return Ok(());
    }
    let combined = format!(
        "{} {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let lower = combined.to_ascii_lowercase();
    if lower.contains("requires elevation")
        || lower.contains("access is denied")
        || combined.contains("需要提升")
        || combined.contains("拒绝访问")
    {
        return Err(HelperError::Network(format!(
            "insufficient privileges deleting firewall rule '{name}': {}",
            combined.trim()
        )));
    }
    Ok(())
}

fn cleanup_stale_tun_routes() {
    for prefix in ["0.0.0.0/1", "128.0.0.0/1"] {
        let _ = Command::new("route")
            .args(["delete", prefix, DEFAULT_TUN_GATEWAY_V4])
            .output();
    }
    for prefix in ["::/1", "8000::/1"] {
        let _ = Command::new("route")
            .args(["-6", "delete", prefix, DEFAULT_TUN_GATEWAY_V6])
            .output();
    }
}

fn flush_windows_dns_cache() -> Result<(), HelperError> {
    let output = Command::new("ipconfig")
        .arg("/flushdns")
        .output()
        .map_err(|err| HelperError::Network(format!("failed to run ipconfig /flushdns: {err}")))?;
    if !output.status.success() {
        return Err(HelperError::Network(format!(
            "ipconfig /flushdns exited with status {:?}",
            output.status.code()
        )));
    }
    Ok(())
}

fn query_default_ipv4_gateway() -> Option<String> {
    let output = Command::new("route")
        .args(["print", "-4", "0.0.0.0"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() >= 3 && cols[0] == "0.0.0.0" && cols[1] == "0.0.0.0" {
            return Some(cols[2].to_string());
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_verbatim_prefix_normalizes_drive_and_unc_paths() {
        assert_eq!(
            strip_verbatim_prefix(Path::new(
                r"\\?\C:\Program Files\TsubasaX\tsubasax-core.exe"
            )),
            r"C:\Program Files\TsubasaX\tsubasax-core.exe"
        );
        assert_eq!(
            strip_verbatim_prefix(Path::new(r"\\?\UNC\server\share\tsubasax-core.exe")),
            r"\\server\share\tsubasax-core.exe"
        );
        assert_eq!(
            strip_verbatim_prefix(Path::new(r"C:\Tools\tsubasax-core.exe")),
            r"C:\Tools\tsubasax-core.exe"
        );
    }
}
