use std::process::Command;

use crate::error::HelperError;
use crate::platform::macos::system_proxy::list_active_network_services;
use crate::platform::{
    MacServiceDnsSnapshot, TunNetworkBackend, TunNetworkSnapshot, TunPrepareSpec, TunRollbackReport,
};

const DEFAULT_TUN_GATEWAY_V4: &str = "172.19.0.1";
const DEFAULT_TUN_GATEWAY_V6: &str = "fdfe:dcba:9876::1";

#[derive(Debug, Default)]
pub struct MacosTunNetworkBackend;

impl TunNetworkBackend for MacosTunNetworkBackend {
    fn capture(&self) -> Result<TunNetworkSnapshot, HelperError> {
        let services = list_active_network_services().unwrap_or_default();
        let (dns_services, default_gateway) = std::thread::scope(|scope| {
            let gw_handle = scope.spawn(query_default_gateway);
            let handles: Vec<_> = services
                .into_iter()
                .map(|service| {
                    scope.spawn(move || {
                        let servers = query_dns_servers(&service);
                        MacServiceDnsSnapshot {
                            service_name: service,
                            dns_servers: servers,
                        }
                    })
                })
                .collect();
            let dns_services = handles
                .into_iter()
                .filter_map(|handle| handle.join().ok())
                .collect();
            let default_gateway = gw_handle.join().ok().flatten();
            (dns_services, default_gateway)
        });
        Ok(TunNetworkSnapshot {
            has_dns: true,
            has_routes: true,
            tun_interface_name: None,
            default_gateway,
            firewall_rule_names: Vec::new(),
            macos_dns_services: dns_services,
        })
    }

    fn prepare(&self, spec: &TunPrepareSpec) -> Result<Vec<String>, HelperError> {
        tracing::info!(
            event = "macos_tun_prepared",
            interface = %self.normalize_interface_name(&spec.interface_name),
            mtu = spec.mtu,
            strict_route = spec.strict_route,
            ipv6 = spec.ipv6,
            "prepared macOS utun takeover environment"
        );
        Ok(Vec::new())
    }

    fn rollback(
        &self,
        snapshot: Option<&TunNetworkSnapshot>,
        force: bool,
    ) -> Result<TunRollbackReport, HelperError> {
        let mut report = TunRollbackReport::default();

        if let Some(snap) = snapshot {
            for svc in &snap.macos_dns_services {
                let mut args: Vec<&str> = vec!["-setdnsservers", &svc.service_name];
                if svc.dns_servers.is_empty() {
                    args.push("Empty");
                } else {
                    for server in &svc.dns_servers {
                        args.push(server.as_str());
                    }
                }
                if let Err(err) = run_cmd("networksetup", &args) {
                    report.warnings.push(format!(
                        "failed to restore macOS DNS for '{}': {err}",
                        svc.service_name
                    ));
                } else {
                    report.restored_dns = true;
                }
            }
        } else if force {
            for service in list_active_network_services().unwrap_or_default() {
                if let Err(err) = run_cmd("networksetup", &["-setdnsservers", &service, "Empty"]) {
                    report
                        .warnings
                        .push(format!("failed to clear macOS DNS for '{service}': {err}"));
                } else {
                    report.restored_dns = true;
                }
            }
        }

        if force
            || snapshot
                .and_then(|s| s.tun_interface_name.as_deref())
                .is_some()
        {
            for prefix in ["0.0.0.0/1", "128.0.0.0/1"] {
                let _ = Command::new("route")
                    .args(["-n", "delete", "-net", prefix, DEFAULT_TUN_GATEWAY_V4])
                    .output();
            }
            for prefix in ["::/1", "8000::/1"] {
                let _ = Command::new("route")
                    .args([
                        "-n",
                        "delete",
                        "-inet6",
                        "-net",
                        prefix,
                        DEFAULT_TUN_GATEWAY_V6,
                    ])
                    .output();
            }
            if let Some(iface) = snapshot.and_then(|s| s.tun_interface_name.as_deref()) {
                if !iface.is_empty() {
                    for prefix in ["0.0.0.0/1", "128.0.0.0/1"] {
                        let _ = Command::new("route")
                            .args(["-n", "delete", "-net", prefix, "-interface", iface])
                            .output();
                    }
                }
            }
            report.restored_routes = true;
            report.removed_tun = true;
        }

        match Command::new("dscacheutil").arg("-flushcache").output() {
            Ok(out) if out.status.success() => {
                report.restored_dns = true;
            }
            Ok(out) => {
                report.warnings.push(format!(
                    "dscacheutil -flushcache exited with {:?}",
                    out.status.code()
                ));
            }
            Err(err) => {
                report
                    .warnings
                    .push(format!("failed to invoke dscacheutil: {err}"));
            }
        }
        Ok(report)
    }

    // sing-tun on macOS requires either empty (auto-allocate) or strictly `utun<N>`.
    fn normalize_interface_name(&self, requested: &str) -> String {
        if let Some(suffix) = requested.strip_prefix("utun") {
            if !suffix.is_empty() && suffix.chars().all(|ch| ch.is_ascii_digit()) {
                return requested.to_string();
            }
        }
        String::new()
    }
}

fn query_dns_servers(service: &str) -> Vec<String> {
    let Ok(output) = Command::new("networksetup")
        .args(["-getdnsservers", service])
        .output()
    else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&output.stdout);
    if text.contains("There aren't any DNS Servers") {
        return Vec::new();
    }
    text.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(ToString::to_string)
        .collect()
}

fn query_default_gateway() -> Option<String> {
    let output = Command::new("route")
        .args(["-n", "get", "default"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        if let Some(val) = line.trim().strip_prefix("gateway:") {
            return Some(val.trim().to_string());
        }
    }
    None
}

fn run_cmd(bin: &str, args: &[&str]) -> Result<(), HelperError> {
    let output = Command::new(bin)
        .args(args)
        .output()
        .map_err(|err| HelperError::Network(format!("failed to invoke {bin}: {err}")))?;
    if !output.status.success() {
        return Err(HelperError::Network(format!(
            "{bin} {args:?} failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    Ok(())
}
