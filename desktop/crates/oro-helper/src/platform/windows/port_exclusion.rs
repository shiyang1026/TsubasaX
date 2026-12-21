use std::process::Command;

use crate::port_allocator::{PortExclusionProvider, PortRange, parse_netsh_excluded_port_ranges};

#[derive(Debug, Default)]
pub struct WindowsPortExclusionProvider;

impl PortExclusionProvider for WindowsPortExclusionProvider {
    fn excluded_tcp_ranges(&self) -> Vec<PortRange> {
        query_protocol_exclusions("tcp")
    }

    fn excluded_udp_ranges(&self) -> Vec<PortRange> {
        query_protocol_exclusions("udp")
    }
}

fn query_protocol_exclusions(protocol: &str) -> Vec<PortRange> {
    let mut ranges = Vec::new();
    for family in ["ipv4", "ipv6"] {
        match Command::new("netsh")
            .args([
                "interface",
                family,
                "show",
                "excludedportrange",
                &format!("protocol={protocol}"),
            ])
            .output()
        {
            Ok(output) if output.status.success() => {
                let text = String::from_utf8_lossy(&output.stdout);
                ranges.extend(parse_netsh_excluded_port_ranges(&text));
            }
            Ok(output) => {
                tracing::debug!(
                    event = "netsh_excluded_ports_nonzero",
                    family = family,
                    protocol = protocol,
                    code = ?output.status.code(),
                    "netsh excludedportrange query returned non-zero status"
                );
            }
            Err(err) => {
                tracing::warn!(
                    event = "netsh_excluded_ports_failed",
                    family = family,
                    protocol = protocol,
                    err = %err,
                    "failed to execute netsh excludedportrange query"
                );
            }
        }
    }
    ranges
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_port_exclusion_provider_queries_host_without_panicking() {
        let provider = WindowsPortExclusionProvider;
        let tcp = provider.excluded_tcp_ranges();
        let udp = provider.excluded_udp_ranges();
        for range in tcp.iter().chain(udp.iter()) {
            assert!(range.start > 0 && range.start <= range.end);
        }
    }
}
