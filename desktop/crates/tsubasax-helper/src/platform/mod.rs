use std::path::PathBuf;
use std::sync::Arc;

use serde::{Deserialize, Serialize};

use crate::error::HelperError;
use crate::port_allocator::{EmptyExclusionProvider, PortExclusionProvider};

#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserContext {
    pub user_sid: Option<String>,
    pub uid: Option<u32>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MacServiceProxySnapshot {
    pub service_name: String,
    pub http_enabled: bool,
    pub http_server: String,
    pub http_port: u16,
    pub https_enabled: bool,
    pub https_server: String,
    pub https_port: u16,
    pub socks_enabled: bool,
    pub socks_server: String,
    pub socks_port: u16,
    pub bypass_domains: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SystemProxySnapshot {
    pub captured: bool,
    pub platform: String,
    pub user_sid: Option<String>,
    pub proxy_enable: Option<u32>,
    pub proxy_server: Option<String>,
    pub proxy_override: Option<String>,
    pub auto_config_url: Option<String>,
    pub auto_detect: Option<u32>,
    pub default_connection_settings: Option<Vec<u8>>,
    pub macos_services: Vec<MacServiceProxySnapshot>,
    pub linux_gnome_mode: Option<String>,
    pub linux_gnome_http_host: Option<String>,
    pub linux_gnome_http_port: Option<String>,
    pub linux_gnome_https_host: Option<String>,
    pub linux_gnome_https_port: Option<String>,
    pub linux_gnome_socks_host: Option<String>,
    pub linux_gnome_socks_port: Option<String>,
    pub linux_gnome_ignore_hosts: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MacServiceDnsSnapshot {
    pub service_name: String,
    pub dns_servers: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TunNetworkSnapshot {
    pub has_dns: bool,
    pub has_routes: bool,
    pub tun_interface_name: Option<String>,
    pub default_gateway: Option<String>,
    pub firewall_rule_names: Vec<String>,
    pub macos_dns_services: Vec<MacServiceDnsSnapshot>,
}

#[derive(Debug, Clone)]
pub struct TunPrepareSpec {
    pub core_binary: PathBuf,
    pub interface_name: String,
    pub mtu: u16,
    pub strict_route: bool,
    pub ipv6: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[allow(clippy::struct_excessive_bools)]
pub struct TunRollbackReport {
    pub restored_dns: bool,
    pub restored_routes: bool,
    pub removed_firewall: bool,
    pub removed_tun: bool,
    pub warnings: Vec<String>,
}

pub trait SystemProxyBackend: Send + Sync {
    fn capture(&self, user: &UserContext) -> Result<SystemProxySnapshot, HelperError>;
    fn apply(
        &self,
        listen_addr: &str,
        bypass_list: &[String],
        user: &UserContext,
    ) -> Result<(), HelperError>;
    fn restore(&self, snapshot: &SystemProxySnapshot) -> Result<(), HelperError>;
    fn clear_blind(&self, user: &UserContext) -> Result<(), HelperError>;
}

pub trait TunNetworkBackend: Send + Sync {
    fn capture(&self) -> Result<TunNetworkSnapshot, HelperError>;
    fn prepare(&self, spec: &TunPrepareSpec) -> Result<Vec<String>, HelperError>;
    fn rollback(
        &self,
        snapshot: Option<&TunNetworkSnapshot>,
        force: bool,
    ) -> Result<TunRollbackReport, HelperError>;
    fn normalize_interface_name(&self, requested: &str) -> String {
        requested.to_string()
    }
}

pub trait ProcessInspector: Send + Sync {
    fn is_process_alive(&self, pid: u32) -> bool;
    fn matches_binary_name(&self, pid: u32, expected_name: &str) -> bool;
    fn terminate_process(&self, pid: u32) -> Result<(), HelperError>;
}

pub struct PlatformBackends {
    pub system_proxy: Arc<dyn SystemProxyBackend>,
    pub tun_network: Arc<dyn TunNetworkBackend>,
    pub port_exclusions: Arc<dyn PortExclusionProvider>,
    pub process_inspector: Arc<dyn ProcessInspector>,
}

impl PlatformBackends {
    #[must_use]
    pub fn native() -> Self {
        #[cfg(windows)]
        {
            Self {
                system_proxy: Arc::new(windows::system_proxy::WindowsSystemProxyBackend),
                tun_network: Arc::new(windows::tun_network::WindowsTunNetworkBackend),
                port_exclusions: Arc::new(windows::port_exclusion::WindowsPortExclusionProvider),
                process_inspector: Arc::new(windows::process::WindowsProcessInspector),
            }
        }
        #[cfg(target_os = "macos")]
        {
            Self {
                system_proxy: Arc::new(macos::system_proxy::MacosSystemProxyBackend),
                tun_network: Arc::new(macos::tun_network::MacosTunNetworkBackend),
                port_exclusions: Arc::new(EmptyExclusionProvider),
                process_inspector: Arc::new(macos::process::MacosProcessInspector),
            }
        }
        #[cfg(target_os = "linux")]
        {
            Self {
                system_proxy: Arc::new(linux::system_proxy::LinuxSystemProxyBackend),
                tun_network: Arc::new(linux::tun_network::LinuxTunNetworkBackend),
                port_exclusions: Arc::new(EmptyExclusionProvider),
                process_inspector: Arc::new(linux::process::LinuxProcessInspector),
            }
        }
        #[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
        {
            compile_error!("tsubasax-helper supports Windows, macOS, and Linux desktop targets");
        }
    }
}

#[cfg(windows)]
#[allow(dead_code)]
fn _keep_empty_provider_imported() -> EmptyExclusionProvider {
    EmptyExclusionProvider
}
