use std::path::Path;
use std::process::Command;

use crate::error::HelperError;
use crate::platform::{TunNetworkBackend, TunNetworkSnapshot, TunPrepareSpec, TunRollbackReport};

#[derive(Debug, Default)]
pub struct LinuxTunNetworkBackend;

impl TunNetworkBackend for LinuxTunNetworkBackend {
    fn capture(&self) -> Result<TunNetworkSnapshot, HelperError> {
        let default_gateway = query_default_gateway();
        Ok(TunNetworkSnapshot {
            has_dns: true,
            has_routes: true,
            tun_interface_name: None,
            default_gateway,
            firewall_rule_names: Vec::new(),
            macos_dns_services: Vec::new(),
        })
    }

    fn prepare(&self, spec: &TunPrepareSpec) -> Result<Vec<String>, HelperError> {
        if !Path::new("/dev/net/tun").exists() {
            return Err(HelperError::Network(
                "/dev/net/tun device is unavailable on this Linux host".to_string(),
            ));
        }
        tracing::info!(
            event = "linux_tun_prepared",
            interface = %spec.interface_name,
            mtu = spec.mtu,
            strict_route = spec.strict_route,
            ipv6 = spec.ipv6,
            "verified Linux /dev/net/tun readiness"
        );
        Ok(Vec::new())
    }

    fn rollback(
        &self,
        snapshot: Option<&TunNetworkSnapshot>,
        force: bool,
    ) -> Result<TunRollbackReport, HelperError> {
        let mut report = TunRollbackReport::default();

        if let Some(iface) = snapshot.and_then(|s| s.tun_interface_name.as_deref()) {
            let _ = Command::new("resolvectl").args(["revert", iface]).output();
            match Command::new("ip").args(["link", "del", iface]).output() {
                Ok(out) if out.status.success() => {
                    report.removed_tun = true;
                    report.restored_routes = true;
                }
                Ok(out) => {
                    let stderr = String::from_utf8_lossy(&out.stderr);
                    if stderr.contains("Cannot find device") {
                        report.removed_tun = true;
                        report.restored_routes = true;
                    } else {
                        report
                            .warnings
                            .push(format!("ip link del '{iface}' failed: {}", stderr.trim()));
                    }
                }
                Err(err) => {
                    report
                        .warnings
                        .push(format!("failed to invoke ip link del '{iface}': {err}"));
                }
            }
        } else if force {
            report.removed_tun = true;
            report.restored_routes = true;
        }

        if let Ok(out) = Command::new("resolvectl").arg("flush-caches").output() {
            if out.status.success() {
                report.restored_dns = true;
            }
        }
        Ok(report)
    }
}

fn query_default_gateway() -> Option<String> {
    let output = Command::new("ip")
        .args(["route", "show", "default"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let tokens: Vec<&str> = text.split_whitespace().collect();
    for pair in tokens.windows(2) {
        if pair[0] == "via" {
            return Some(pair[1].to_string());
        }
    }
    None
}
