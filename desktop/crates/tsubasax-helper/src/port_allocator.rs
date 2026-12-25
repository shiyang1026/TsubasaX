use std::net::{IpAddr, SocketAddr, TcpListener, UdpSocket};
use std::sync::Arc;

use crate::error::HelperError;

const FALLBACK_WINDOW: u16 = 64;
const SAFE_FALLBACK_BASES: &[u16] = &[17890, 27890, 37890, 47890];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PortRange {
    pub start: u16,
    pub end: u16,
}

impl PortRange {
    #[must_use]
    pub const fn new(start: u16, end: u16) -> Self {
        if start <= end {
            Self { start, end }
        } else {
            Self {
                start: end,
                end: start,
            }
        }
    }

    #[must_use]
    pub const fn contains(&self, port: u16) -> bool {
        port >= self.start && port <= self.end
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PortAllocation {
    pub requested: u16,
    pub resolved: SocketAddr,
    pub fell_back: bool,
}

pub trait PortExclusionProvider: Send + Sync {
    fn excluded_tcp_ranges(&self) -> Vec<PortRange>;
    fn excluded_udp_ranges(&self) -> Vec<PortRange>;
}

pub trait PortProbe: Send + Sync {
    fn can_bind_tcp(&self, ip: IpAddr, port: u16) -> bool;
    fn can_bind_udp(&self, ip: IpAddr, port: u16) -> bool;
}

#[derive(Debug, Default)]
pub struct SystemPortProbe;

impl PortProbe for SystemPortProbe {
    fn can_bind_tcp(&self, ip: IpAddr, port: u16) -> bool {
        TcpListener::bind(SocketAddr::new(ip, port)).is_ok()
    }

    fn can_bind_udp(&self, ip: IpAddr, port: u16) -> bool {
        UdpSocket::bind(SocketAddr::new(ip, port)).is_ok()
    }
}

#[derive(Debug, Default)]
pub struct EmptyExclusionProvider;

impl PortExclusionProvider for EmptyExclusionProvider {
    fn excluded_tcp_ranges(&self) -> Vec<PortRange> {
        Vec::new()
    }

    fn excluded_udp_ranges(&self) -> Vec<PortRange> {
        Vec::new()
    }
}

// Parse `netsh interface ipv4/ipv6 show excludedportrange` output without depending on localized headers.
#[must_use]
pub fn parse_netsh_excluded_port_ranges(output: &str) -> Vec<PortRange> {
    let mut ranges = Vec::new();
    for line in output.lines() {
        let mut tokens = line.split_whitespace();
        let Some(first) = tokens.next() else {
            continue;
        };
        let Some(second) = tokens.next() else {
            continue;
        };
        let (Ok(start), Ok(end)) = (first.parse::<u16>(), second.parse::<u16>()) else {
            continue;
        };
        if start == 0 || start > end {
            continue;
        }
        match tokens.next() {
            None | Some("*") => {
                if tokens.next().is_none() {
                    ranges.push(PortRange { start, end });
                }
            }
            Some(_) => {}
        }
    }
    ranges
}

pub struct PortAllocator {
    exclusions: Arc<dyn PortExclusionProvider>,
    probe: Arc<dyn PortProbe>,
}

impl PortAllocator {
    #[must_use]
    pub fn new(exclusions: Arc<dyn PortExclusionProvider>, probe: Arc<dyn PortProbe>) -> Self {
        Self { exclusions, probe }
    }

    pub fn allocate_mixed_port(
        &self,
        ip: IpAddr,
        preferred: u16,
        avoid_ports: &[u16],
    ) -> Result<PortAllocation, HelperError> {
        self.allocate_port(ip, preferred, true, avoid_ports)
    }

    pub fn allocate_control_port(
        &self,
        ip: IpAddr,
        preferred: u16,
        avoid_ports: &[u16],
    ) -> Result<PortAllocation, HelperError> {
        self.allocate_port(ip, preferred, false, avoid_ports)
    }

    fn allocate_port(
        &self,
        ip: IpAddr,
        preferred: u16,
        require_udp: bool,
        avoid_ports: &[u16],
    ) -> Result<PortAllocation, HelperError> {
        let tcp_excluded = self.exclusions.excluded_tcp_ranges();
        let udp_excluded = if require_udp {
            self.exclusions.excluded_udp_ranges()
        } else {
            Vec::new()
        };

        let is_available = |port: u16| -> bool {
            if port == 0 || avoid_ports.contains(&port) {
                return false;
            }
            if tcp_excluded.iter().any(|range| range.contains(port)) {
                return false;
            }
            if require_udp && udp_excluded.iter().any(|range| range.contains(port)) {
                return false;
            }
            if !self.probe.can_bind_tcp(ip, port) {
                return false;
            }
            if require_udp && !self.probe.can_bind_udp(ip, port) {
                return false;
            }
            true
        };

        if preferred != 0 && is_available(preferred) {
            return Ok(PortAllocation {
                requested: preferred,
                resolved: SocketAddr::new(ip, preferred),
                fell_back: false,
            });
        }

        let start = if preferred == 0 { 17890 } else { preferred };
        for offset in 1..=FALLBACK_WINDOW {
            if let Some(candidate) = start.checked_add(offset) {
                if is_available(candidate) {
                    return Ok(log_fallback(preferred, ip, candidate, require_udp));
                }
            }
        }

        for &base in SAFE_FALLBACK_BASES {
            for offset in 0..FALLBACK_WINDOW {
                if let Some(candidate) = base.checked_add(offset) {
                    if is_available(candidate) {
                        return Ok(log_fallback(preferred, ip, candidate, require_udp));
                    }
                }
            }
        }

        if let Ok(listener) = TcpListener::bind(SocketAddr::new(ip, 0)) {
            if let Ok(addr) = listener.local_addr() {
                let candidate = addr.port();
                drop(listener);
                if is_available(candidate) {
                    return Ok(log_fallback(preferred, ip, candidate, require_udp));
                }
            }
        }

        Err(HelperError::PortUnavailable(format!(
            "no available local port found near {ip}:{preferred} after checking excluded ranges"
        )))
    }
}

fn log_fallback(preferred: u16, ip: IpAddr, candidate: u16, require_udp: bool) -> PortAllocation {
    tracing::warn!(
        event = "port_conflict_fallback",
        requested_port = preferred,
        resolved_port = candidate,
        bind_ip = %ip,
        require_udp = require_udp,
        "preferred local port was excluded or occupied; selected fallback port"
    );
    PortAllocation {
        requested: preferred,
        resolved: SocketAddr::new(ip, candidate),
        fell_back: preferred != 0 && candidate != preferred,
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;
    use std::net::Ipv4Addr;

    use super::*;

    struct StaticExclusions {
        tcp: Vec<PortRange>,
        udp: Vec<PortRange>,
    }

    impl PortExclusionProvider for StaticExclusions {
        fn excluded_tcp_ranges(&self) -> Vec<PortRange> {
            self.tcp.clone()
        }

        fn excluded_udp_ranges(&self) -> Vec<PortRange> {
            self.udp.clone()
        }
    }

    struct StaticProbe {
        blocked_tcp: HashSet<u16>,
        blocked_udp: HashSet<u16>,
    }

    impl PortProbe for StaticProbe {
        fn can_bind_tcp(&self, _ip: IpAddr, port: u16) -> bool {
            !self.blocked_tcp.contains(&port)
        }

        fn can_bind_udp(&self, _ip: IpAddr, port: u16) -> bool {
            !self.blocked_udp.contains(&port)
        }
    }

    #[test]
    fn netsh_parser_handles_english_and_localized_chinese_output() {
        let english = "\
Protocol tcp Port Exclusion Ranges

Start Port    End Port
----------    --------
      1026        1125
      7890        7900      *
     50000       50059      *

* - Administered port exclusions.
";
        let chinese = "\
协议 tcp 端口排除范围

开始端口      结束端口
----------    --------
      7890        7895
     12004       12103     *

* - 管理的端口排除。
";

        assert_eq!(
            parse_netsh_excluded_port_ranges(english),
            vec![
                PortRange::new(1026, 1125),
                PortRange::new(7890, 7900),
                PortRange::new(50000, 50059),
            ]
        );
        assert_eq!(
            parse_netsh_excluded_port_ranges(chinese),
            vec![PortRange::new(7890, 7895), PortRange::new(12004, 12103)]
        );
    }

    #[test]
    fn allocator_skips_excluded_ranges_occupied_ports_and_avoid_list() {
        let exclusions = Arc::new(StaticExclusions {
            tcp: vec![PortRange::new(7890, 7960), PortRange::new(9090, 9160)],
            udp: Vec::new(),
        });
        let probe = Arc::new(StaticProbe {
            blocked_tcp: HashSet::new(),
            blocked_udp: HashSet::new(),
        });
        let allocator = PortAllocator::new(exclusions, probe);
        let ip = IpAddr::V4(Ipv4Addr::LOCALHOST);

        let Ok(mixed) = allocator.allocate_mixed_port(ip, 7890, &[]) else {
            panic!("expected mixed fallback port");
        };
        assert_eq!(mixed.resolved.port(), 17890);

        let Ok(ctrl) = allocator.allocate_control_port(ip, 9090, &[mixed.resolved.port()]) else {
            panic!("expected control fallback port");
        };
        assert_ne!(ctrl.resolved.port(), mixed.resolved.port());
        assert_eq!(ctrl.resolved.port(), 17891);
    }

    #[test]
    fn allocator_detects_real_loopback_socket_collision() {
        let Ok(blocker) = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)) else {
            panic!("failed to bind blocker socket");
        };
        let Ok(blocked_addr) = blocker.local_addr() else {
            panic!("failed to read blocker address");
        };

        let allocator =
            PortAllocator::new(Arc::new(EmptyExclusionProvider), Arc::new(SystemPortProbe));
        let Ok(alloc) =
            allocator.allocate_control_port(blocked_addr.ip(), blocked_addr.port(), &[])
        else {
            panic!("failed to allocate fallback port around real socket");
        };
        assert_ne!(alloc.resolved.port(), blocked_addr.port());
        assert!(alloc.fell_back);
        drop(blocker);
    }
}
