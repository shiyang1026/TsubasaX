use std::collections::{HashMap, HashSet};
use std::ffi::CStr;
use std::ptr;

use core_foundation::array::CFArray;
use core_foundation::base::{CFType, TCFType};
use core_foundation::dictionary::{CFDictionary, CFMutableDictionary};
use core_foundation::number::CFNumber;
use core_foundation::string::CFString;
use core_foundation_sys::base::{CFGetTypeID, kCFAllocatorDefault};
use core_foundation_sys::dictionary::CFDictionaryCreateMutableCopy;
use core_foundation_sys::string::CFStringRef;
use system_configuration::network_configuration::{
    SCNetworkInterface, SCNetworkService, SCNetworkSet,
};
use system_configuration::preferences::SCPreferences;
use system_configuration_sys::network_configuration::{
    SCNetworkServiceGetEnabled, SCNetworkServiceGetName, SCNetworkSetCopyCurrent,
    SCNetworkSetCopyServices,
};
use system_configuration_sys::preferences::{
    SCPreferencesApplyChanges, SCPreferencesCommitChanges, SCPreferencesCreate, SCPreferencesLock,
    SCPreferencesUnlock,
};
use system_configuration_sys::schema_definitions::{
    kSCPropNetProxiesExceptionsList, kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPPort,
    kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSPort,
    kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSPort,
    kSCPropNetProxiesSOCKSProxy,
};

use crate::error::HelperError;
use crate::platform::{
    MacServiceProxySnapshot, SystemProxyBackend, SystemProxySnapshot, UserContext,
};

const SC_PREFS_SESSION_NAME: &str = "tsubasax-helper";

#[allow(unsafe_code)]
mod ffi {
    use core::ffi::{c_char, c_int};

    use core_foundation_sys::base::Boolean;
    use core_foundation_sys::dictionary::CFDictionaryRef;
    use core_foundation_sys::string::CFStringRef;
    use system_configuration_sys::preferences::SCPreferencesRef;

    pub const K_SC_STATUS_ACCESS_ERROR: c_int = 1003;

    #[link(name = "SystemConfiguration", kind = "framework")]
    unsafe extern "C" {
        pub fn SCError() -> c_int;
        pub fn SCErrorString(status: c_int) -> *const c_char;
        pub fn SCPreferencesPathGetValue(
            prefs: SCPreferencesRef,
            path: CFStringRef,
        ) -> CFDictionaryRef;
        pub fn SCPreferencesPathSetValue(
            prefs: SCPreferencesRef,
            path: CFStringRef,
            value: CFDictionaryRef,
        ) -> Boolean;
    }
}

#[derive(Debug, Default)]
pub struct MacosSystemProxyBackend;

#[derive(Debug, Clone, PartialEq, Eq)]
struct NetworkServiceDescriptor {
    id: String,
    name: String,
    interface_type: Option<String>,
    bsd_name: Option<String>,
}

impl SystemProxyBackend for MacosSystemProxyBackend {
    fn capture(&self, _user: &UserContext) -> Result<SystemProxySnapshot, HelperError> {
        let session = ScPrefsSession::open()?;
        let targets = session.list_target_services();
        let captured_services = targets
            .into_iter()
            .map(|svc| {
                let dict = session.read_proxies_dict(&svc.id);
                parse_proxies_snapshot(svc.name, dict.as_ref())
            })
            .collect();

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
        let session = ScPrefsSession::open()?;
        let targets = session.list_target_services();
        if targets.is_empty() {
            return Err(HelperError::Network(
                "no active macOS network services found".to_string(),
            ));
        }

        let tx = session.lock_for_write()?;
        for svc in &targets {
            let existing = session.read_proxies_dict(&svc.id);
            let updated = build_applied_proxies_dict(existing.as_ref(), host, port, bypass_list)?;
            tx.set_proxies_dict(&svc.id, &updated)?;
        }
        tx.commit_and_apply()
    }

    fn restore(&self, snapshot: &SystemProxySnapshot) -> Result<(), HelperError> {
        if snapshot.macos_services.is_empty() {
            return Ok(());
        }
        let session = ScPrefsSession::open()?;
        let all_enabled = session.list_all_enabled_services();
        let by_name: HashMap<&str, &NetworkServiceDescriptor> = all_enabled
            .iter()
            .map(|svc| (svc.name.as_str(), svc))
            .collect();

        let tx = session.lock_for_write()?;
        let mut touched = 0usize;
        for snap_svc in &snapshot.macos_services {
            let Some(target) = by_name.get(snap_svc.service_name.as_str()) else {
                tracing::debug!(
                    event = "macos_system_proxy_restore_service_missing",
                    service = %snap_svc.service_name,
                    "skipped restoring proxy for network service no longer present or enabled"
                );
                continue;
            };
            let existing = session.read_proxies_dict(&target.id);
            let restored = build_restored_proxies_dict(existing.as_ref(), snap_svc)?;
            tx.set_proxies_dict(&target.id, &restored)?;
            touched += 1;
        }
        if touched == 0 {
            return Ok(());
        }
        tx.commit_and_apply()
    }

    fn clear_blind(&self, _user: &UserContext) -> Result<(), HelperError> {
        let session = ScPrefsSession::open()?;
        let targets = session.list_target_services();
        if targets.is_empty() {
            return Ok(());
        }

        let tx = session.lock_for_write()?;
        for svc in &targets {
            let existing = session.read_proxies_dict(&svc.id);
            let cleared = build_cleared_proxies_dict(existing.as_ref())?;
            tx.set_proxies_dict(&svc.id, &cleared)?;
        }
        tx.commit_and_apply()
    }
}

pub fn list_active_network_services() -> Result<Vec<String>, HelperError> {
    let session = ScPrefsSession::open()?;
    Ok(session
        .list_target_services()
        .into_iter()
        .map(|svc| svc.name)
        .collect())
}

struct ScPrefsSession {
    prefs: SCPreferences,
}

impl ScPrefsSession {
    #[allow(unsafe_code)]
    fn open() -> Result<Self, HelperError> {
        let name = CFString::new(SC_PREFS_SESSION_NAME);
        // SAFETY: `name` is a valid CFString; null allocator uses the default allocator and null
        // prefsID opens the default SystemConfiguration preferences store. Non-null results follow
        // the CoreFoundation Create Rule and are released when `SCPreferences` drops.
        let raw =
            unsafe { SCPreferencesCreate(ptr::null(), name.as_concrete_TypeRef(), ptr::null()) };
        if raw.is_null() {
            return Err(last_sc_error("SCPreferencesCreate"));
        }
        // SAFETY: `raw` is a non-null owned SCPreferencesRef returned by SCPreferencesCreate.
        let prefs = unsafe { SCPreferences::wrap_under_create_rule(raw) };
        Ok(Self { prefs })
    }

    fn list_target_services(&self) -> Vec<NetworkServiceDescriptor> {
        let enabled = self.list_all_enabled_services();
        let filtered: Vec<NetworkServiceDescriptor> = enabled
            .iter()
            .filter(|svc| {
                is_proxy_target_service(
                    &svc.name,
                    svc.interface_type.as_deref(),
                    svc.bsd_name.as_deref(),
                )
            })
            .cloned()
            .collect();
        if !filtered.is_empty() {
            return filtered;
        }
        enabled
            .into_iter()
            .filter(|svc| {
                !is_excluded_virtual_service(
                    &svc.name,
                    svc.interface_type.as_deref(),
                    svc.bsd_name.as_deref(),
                )
            })
            .collect()
    }

    #[allow(unsafe_code)]
    fn list_all_enabled_services(&self) -> Vec<NetworkServiceDescriptor> {
        let (services, order) = self.current_set_services_and_order();
        let mut by_id: HashMap<String, NetworkServiceDescriptor> = HashMap::new();
        let mut insertion_order: Vec<String> = Vec::new();

        for service in services.iter() {
            // Avoid `system-configuration 0.8.0`'s inverted `SCNetworkService::enabled()` bug.
            // SAFETY: `service` is a valid borrowed SCNetworkServiceRef from `services`.
            let enabled = unsafe { SCNetworkServiceGetEnabled(service.as_concrete_TypeRef()) != 0 };
            if !enabled {
                continue;
            }
            let Some(id) = service.id().map(|s| s.to_string()) else {
                continue;
            };
            // SAFETY: `service` is valid; SCNetworkServiceGetName follows the Get Rule.
            let name_ptr = unsafe { SCNetworkServiceGetName(service.as_concrete_TypeRef()) };
            if name_ptr.is_null() {
                continue;
            }
            // SAFETY: `name_ptr` is a non-null CFStringRef owned by `service`.
            let name = unsafe { CFString::wrap_under_get_rule(name_ptr) }.to_string();
            if name.trim().is_empty() {
                continue;
            }

            let iface = service.network_interface();
            let interface_type = iface
                .as_ref()
                .and_then(SCNetworkInterface::interface_type_string)
                .map(|s| s.to_string());
            let bsd_name = iface
                .as_ref()
                .and_then(SCNetworkInterface::bsd_name)
                .map(|s| s.to_string());

            if !by_id.contains_key(&id) {
                insertion_order.push(id.clone());
                by_id.insert(
                    id.clone(),
                    NetworkServiceDescriptor {
                        id,
                        name,
                        interface_type,
                        bsd_name,
                    },
                );
            }
        }

        let mut ordered = Vec::with_capacity(by_id.len());
        let mut seen: HashSet<String> = HashSet::with_capacity(by_id.len());
        for id in order {
            if let Some(desc) = by_id.remove(&id) {
                seen.insert(id);
                ordered.push(desc);
            }
        }
        for id in insertion_order {
            if !seen.contains(&id)
                && let Some(desc) = by_id.remove(&id)
            {
                ordered.push(desc);
            }
        }
        ordered
    }

    #[allow(unsafe_code)]
    fn current_set_services_and_order(&self) -> (CFArray<SCNetworkService>, Vec<String>) {
        // SAFETY: `self.prefs` is a valid SCPreferencesRef. Non-null results follow the Create Rule.
        let set_ptr = unsafe { SCNetworkSetCopyCurrent(self.prefs.as_concrete_TypeRef()) };
        if set_ptr.is_null() {
            return (SCNetworkService::get_services(&self.prefs), Vec::new());
        }
        // SAFETY: `set_ptr` is a non-null owned SCNetworkSetRef.
        let set = unsafe { SCNetworkSet::wrap_under_create_rule(set_ptr) };
        let order: Vec<String> = set.service_order().iter().map(|s| s.to_string()).collect();
        // SAFETY: `set` is valid; SCNetworkSetCopyServices follows the Create Rule.
        let arr_ptr = unsafe { SCNetworkSetCopyServices(set.as_concrete_TypeRef()) };
        if arr_ptr.is_null() {
            return (SCNetworkService::get_services(&self.prefs), order);
        }
        // SAFETY: `arr_ptr` is a non-null owned CFArrayRef of SCNetworkServiceRef.
        let services = unsafe { CFArray::<SCNetworkService>::wrap_under_create_rule(arr_ptr) };
        (services, order)
    }

    #[allow(unsafe_code)]
    fn read_proxies_dict(&self, service_id: &str) -> Option<CFDictionary<CFString, CFType>> {
        let path = CFString::new(&proxies_prefs_path(service_id));
        // SAFETY: `self.prefs` and `path` are valid; SCPreferencesPathGetValue follows the Get Rule.
        let raw = unsafe {
            ffi::SCPreferencesPathGetValue(
                self.prefs.as_concrete_TypeRef(),
                path.as_concrete_TypeRef(),
            )
        };
        if raw.is_null() {
            return None;
        }
        // SAFETY: `raw` is a non-null CFDictionaryRef valid for the lifetime of `self.prefs`.
        Some(unsafe { CFDictionary::<CFString, CFType>::wrap_under_get_rule(raw) })
    }

    #[allow(unsafe_code)]
    fn lock_for_write(&self) -> Result<ScPrefsWriteTransaction<'_>, HelperError> {
        // SAFETY: `self.prefs` is a valid SCPreferencesRef; wait=1 blocks briefly for peer lock release.
        let locked = unsafe { SCPreferencesLock(self.prefs.as_concrete_TypeRef(), 1) };
        if locked == 0 {
            return Err(last_sc_error("SCPreferencesLock"));
        }
        Ok(ScPrefsWriteTransaction {
            prefs: &self.prefs,
            unlocked: false,
        })
    }
}

struct ScPrefsWriteTransaction<'a> {
    prefs: &'a SCPreferences,
    unlocked: bool,
}

impl ScPrefsWriteTransaction<'_> {
    #[allow(unsafe_code)]
    fn set_proxies_dict(
        &self,
        service_id: &str,
        dict: &CFMutableDictionary<CFString, CFType>,
    ) -> Result<(), HelperError> {
        let path = CFString::new(&proxies_prefs_path(service_id));
        // SAFETY: `self.prefs`, `path`, and `dict` are valid CoreFoundation references while the
        // write lock is held.
        let ok = unsafe {
            ffi::SCPreferencesPathSetValue(
                self.prefs.as_concrete_TypeRef(),
                path.as_concrete_TypeRef(),
                dict.as_concrete_TypeRef().cast(),
            )
        };
        if ok == 0 {
            return Err(last_sc_error("SCPreferencesPathSetValue"));
        }
        Ok(())
    }

    #[allow(unsafe_code)]
    fn commit_and_apply(mut self) -> Result<(), HelperError> {
        // SAFETY: `self.prefs` is locked by this transaction.
        let committed = unsafe { SCPreferencesCommitChanges(self.prefs.as_concrete_TypeRef()) };
        if committed == 0 {
            return Err(last_sc_error("SCPreferencesCommitChanges"));
        }
        // SAFETY: `self.prefs` has committed changes and remains locked until unlock.
        let applied = unsafe { SCPreferencesApplyChanges(self.prefs.as_concrete_TypeRef()) };
        if applied == 0 {
            return Err(last_sc_error("SCPreferencesApplyChanges"));
        }
        // SAFETY: Unlock releases the acquired preferences lock explicitly before dropping.
        let _ = unsafe { SCPreferencesUnlock(self.prefs.as_concrete_TypeRef()) };
        self.unlocked = true;
        Ok(())
    }
}

impl Drop for ScPrefsWriteTransaction<'_> {
    #[allow(unsafe_code)]
    fn drop(&mut self) {
        if !self.unlocked {
            // SAFETY: Ensures the SCPreferences lock is always released on early return or error.
            let _ = unsafe { SCPreferencesUnlock(self.prefs.as_concrete_TypeRef()) };
            self.unlocked = true;
        }
    }
}

fn proxies_prefs_path(service_id: &str) -> String {
    format!("/NetworkServices/{service_id}/Proxies")
}

#[allow(unsafe_code)]
fn last_sc_error(op: &str) -> HelperError {
    // SAFETY: SCError and SCErrorString return thread-local status and a static C string pointer.
    let code = unsafe { ffi::SCError() };
    // SAFETY: SCErrorString returns a valid NUL-terminated static string for any SCError code.
    let desc = unsafe {
        let ptr = ffi::SCErrorString(code);
        if ptr.is_null() {
            "unknown SystemConfiguration error".to_string()
        } else {
            CStr::from_ptr(ptr).to_string_lossy().into_owned()
        }
    };
    if code == ffi::K_SC_STATUS_ACCESS_ERROR {
        return HelperError::Unauthorized(format!(
            "{op} requires administrator privileges (SCError {code}: {desc})"
        ));
    }
    HelperError::Network(format!("{op} failed (SCError {code}: {desc})"))
}

fn is_excluded_virtual_service(
    service_name: &str,
    interface_type: Option<&str>,
    bsd_name: Option<&str>,
) -> bool {
    let lower_name = service_name.trim().to_ascii_lowercase();
    if lower_name.is_empty()
        || lower_name.contains("thunderbolt bridge")
        || lower_name.contains("iphone usb")
        || lower_name.contains("ipad usb")
        || lower_name.contains("bluetooth")
        || lower_name.contains("tailscale")
        || lower_name.contains("wireguard")
        || lower_name.contains("shadowrocket")
        || lower_name.contains("clash")
        || lower_name.contains("sing-box")
        || lower_name.contains("vpn")
        || lower_name.contains("loopback")
    {
        return true;
    }

    if let Some(kind) = interface_type {
        let lower_kind = kind.trim().to_ascii_lowercase();
        if matches!(
            lower_kind.as_str(),
            "bridge"
                | "ipsec"
                | "l2tp"
                | "ppp"
                | "pptp"
                | "modem"
                | "serial"
                | "bluetooth"
                | "irda"
                | "firewire"
                | "6to4"
                | "wwan"
                | "vpn"
                | "tunnel"
        ) {
            return true;
        }
    }

    if let Some(bsd) = bsd_name {
        let lower_bsd = bsd.trim().to_ascii_lowercase();
        if lower_bsd.is_empty()
            || [
                "utun", "ipsec", "bridge", "lo", "awdl", "llw", "anpi", "ap", "gif", "stf", "ppp",
                "vmnet", "vmenet", "feth",
            ]
            .iter()
            .any(|prefix| lower_bsd.starts_with(prefix))
        {
            return true;
        }
    }

    false
}

/// Returns whether a macOS network service is a physical internet-facing candidate for system
/// proxy configuration, filtering out virtual bridges, mobile USB tethers, and VPN tunnels.
#[must_use]
fn is_proxy_target_service(
    service_name: &str,
    interface_type: Option<&str>,
    bsd_name: Option<&str>,
) -> bool {
    if is_excluded_virtual_service(service_name, interface_type, bsd_name) {
        return false;
    }
    let Some(bsd) = bsd_name.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    match interface_type.map(str::trim) {
        Some("Ethernet" | "IEEE80211" | "Bond" | "VLAN") => true,
        None | Some("") => bsd.starts_with("en"),
        _ => false,
    }
}

#[allow(unsafe_code)]
fn schema_key(key_ref: CFStringRef) -> CFString {
    // SAFETY: SystemConfiguration schema constants are immutable global CFStringRefs.
    unsafe { CFString::wrap_under_get_rule(key_ref) }
}

#[allow(unsafe_code)]
fn clone_or_new_mutable_proxies_dict(
    existing: Option<&CFDictionary<CFString, CFType>>,
) -> Result<CFMutableDictionary<CFString, CFType>, HelperError> {
    if let Some(dict) = existing {
        // Use CFDictionaryCreateMutableCopy with wrap_under_create_rule directly instead of
        // `core_foundation 0.10.1`'s `copy_with_capacity`, which erroneously uses get_rule.
        // SAFETY: `dict` is a valid CFDictionaryRef; CreateMutableCopy returns an owned +1 object.
        let copy_ref = unsafe {
            CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, dict.as_concrete_TypeRef())
        };
        if copy_ref.is_null() {
            return Err(HelperError::Network(
                "CFDictionaryCreateMutableCopy returned null".to_string(),
            ));
        }
        // SAFETY: `copy_ref` is a non-null owned CFMutableDictionaryRef following the Create Rule.
        return Ok(unsafe {
            CFMutableDictionary::<CFString, CFType>::wrap_under_create_rule(copy_ref)
        });
    }
    Ok(CFMutableDictionary::new())
}

#[allow(unsafe_code)]
fn build_applied_proxies_dict(
    existing: Option<&CFDictionary<CFString, CFType>>,
    host: &str,
    port: u16,
    bypass_list: &[String],
) -> Result<CFMutableDictionary<CFString, CFType>, HelperError> {
    let mut dict = clone_or_new_mutable_proxies_dict(existing)?;
    let port_num = CFNumber::from(i32::from(port));
    let enabled_num = CFNumber::from(1i32);
    let host_str = CFString::new(host);

    // SAFETY: Global kSCPropNetProxies* symbols are valid static CFStringRefs.
    unsafe {
        dict.set(
            schema_key(kSCPropNetProxiesHTTPEnable),
            enabled_num.as_CFType(),
        );
        dict.set(schema_key(kSCPropNetProxiesHTTPProxy), host_str.as_CFType());
        dict.set(schema_key(kSCPropNetProxiesHTTPPort), port_num.as_CFType());

        dict.set(
            schema_key(kSCPropNetProxiesHTTPSEnable),
            enabled_num.as_CFType(),
        );
        dict.set(
            schema_key(kSCPropNetProxiesHTTPSProxy),
            host_str.as_CFType(),
        );
        dict.set(schema_key(kSCPropNetProxiesHTTPSPort), port_num.as_CFType());

        dict.set(
            schema_key(kSCPropNetProxiesSOCKSEnable),
            enabled_num.as_CFType(),
        );
        dict.set(
            schema_key(kSCPropNetProxiesSOCKSProxy),
            host_str.as_CFType(),
        );
        dict.set(schema_key(kSCPropNetProxiesSOCKSPort), port_num.as_CFType());
    }
    set_bypass_domains(&mut dict, bypass_list);
    Ok(dict)
}

#[allow(unsafe_code)]
fn build_restored_proxies_dict(
    existing: Option<&CFDictionary<CFString, CFType>>,
    snap: &MacServiceProxySnapshot,
) -> Result<CFMutableDictionary<CFString, CFType>, HelperError> {
    let mut dict = clone_or_new_mutable_proxies_dict(existing)?;
    // SAFETY: Global kSCPropNetProxies* symbols are valid static CFStringRefs.
    unsafe {
        apply_restored_endpoint(
            &mut dict,
            kSCPropNetProxiesHTTPEnable,
            kSCPropNetProxiesHTTPProxy,
            kSCPropNetProxiesHTTPPort,
            snap.http_enabled,
            &snap.http_server,
            snap.http_port,
        );
        apply_restored_endpoint(
            &mut dict,
            kSCPropNetProxiesHTTPSEnable,
            kSCPropNetProxiesHTTPSProxy,
            kSCPropNetProxiesHTTPSPort,
            snap.https_enabled,
            &snap.https_server,
            snap.https_port,
        );
        apply_restored_endpoint(
            &mut dict,
            kSCPropNetProxiesSOCKSEnable,
            kSCPropNetProxiesSOCKSProxy,
            kSCPropNetProxiesSOCKSPort,
            snap.socks_enabled,
            &snap.socks_server,
            snap.socks_port,
        );
    }
    set_bypass_domains(&mut dict, &snap.bypass_domains);
    Ok(dict)
}

#[allow(unsafe_code)]
fn build_cleared_proxies_dict(
    existing: Option<&CFDictionary<CFString, CFType>>,
) -> Result<CFMutableDictionary<CFString, CFType>, HelperError> {
    let mut dict = clone_or_new_mutable_proxies_dict(existing)?;
    let disabled = CFNumber::from(0i32);
    // SAFETY: Global kSCPropNetProxies* symbols are valid static CFStringRefs.
    unsafe {
        dict.set(
            schema_key(kSCPropNetProxiesHTTPEnable),
            disabled.as_CFType(),
        );
        dict.remove(schema_key(kSCPropNetProxiesHTTPProxy));
        dict.remove(schema_key(kSCPropNetProxiesHTTPPort));

        dict.set(
            schema_key(kSCPropNetProxiesHTTPSEnable),
            disabled.as_CFType(),
        );
        dict.remove(schema_key(kSCPropNetProxiesHTTPSProxy));
        dict.remove(schema_key(kSCPropNetProxiesHTTPSPort));

        dict.set(
            schema_key(kSCPropNetProxiesSOCKSEnable),
            disabled.as_CFType(),
        );
        dict.remove(schema_key(kSCPropNetProxiesSOCKSProxy));
        dict.remove(schema_key(kSCPropNetProxiesSOCKSPort));
    }
    Ok(dict)
}

#[allow(unsafe_code)]
unsafe fn apply_restored_endpoint(
    dict: &mut CFMutableDictionary<CFString, CFType>,
    enable_key: CFStringRef,
    host_key: CFStringRef,
    port_key: CFStringRef,
    enabled: bool,
    server: &str,
    port: u16,
) {
    let trimmed = server.trim();
    if enabled && !trimmed.is_empty() && port > 0 {
        dict.set(schema_key(enable_key), CFNumber::from(1i32).as_CFType());
        dict.set(schema_key(host_key), CFString::new(trimmed).as_CFType());
        dict.set(
            schema_key(port_key),
            CFNumber::from(i32::from(port)).as_CFType(),
        );
    } else {
        dict.set(schema_key(enable_key), CFNumber::from(0i32).as_CFType());
        if trimmed.is_empty() {
            dict.remove(schema_key(host_key));
        } else {
            dict.set(schema_key(host_key), CFString::new(trimmed).as_CFType());
        }
        if port == 0 {
            dict.remove(schema_key(port_key));
        } else {
            dict.set(
                schema_key(port_key),
                CFNumber::from(i32::from(port)).as_CFType(),
            );
        }
    }
}

#[allow(unsafe_code)]
fn set_bypass_domains(dict: &mut CFMutableDictionary<CFString, CFType>, domains: &[String]) {
    let cleaned: Vec<CFString> = domains
        .iter()
        .map(|d| d.trim())
        .filter(|d| !d.is_empty())
        .map(CFString::new)
        .collect();
    // SAFETY: Global kSCPropNetProxiesExceptionsList is a valid static CFStringRef.
    let key = unsafe { schema_key(kSCPropNetProxiesExceptionsList) };
    if cleaned.is_empty() {
        dict.remove(key);
    } else {
        let arr = CFArray::from_CFTypes(&cleaned);
        dict.set(key, arr.as_CFType());
    }
}

#[allow(unsafe_code)]
fn parse_proxies_snapshot(
    service_name: String,
    dict: Option<&CFDictionary<CFString, CFType>>,
) -> MacServiceProxySnapshot {
    let Some(dict) = dict else {
        return MacServiceProxySnapshot {
            service_name,
            ..MacServiceProxySnapshot::default()
        };
    };

    // SAFETY: Global kSCPropNetProxies* symbols are valid static CFStringRefs.
    unsafe {
        MacServiceProxySnapshot {
            service_name,
            http_enabled: read_dict_bool(dict, kSCPropNetProxiesHTTPEnable),
            http_server: read_dict_string(dict, kSCPropNetProxiesHTTPProxy),
            http_port: read_dict_port(dict, kSCPropNetProxiesHTTPPort),
            https_enabled: read_dict_bool(dict, kSCPropNetProxiesHTTPSEnable),
            https_server: read_dict_string(dict, kSCPropNetProxiesHTTPSProxy),
            https_port: read_dict_port(dict, kSCPropNetProxiesHTTPSPort),
            socks_enabled: read_dict_bool(dict, kSCPropNetProxiesSOCKSEnable),
            socks_server: read_dict_string(dict, kSCPropNetProxiesSOCKSProxy),
            socks_port: read_dict_port(dict, kSCPropNetProxiesSOCKSPort),
            bypass_domains: read_dict_string_array(dict, kSCPropNetProxiesExceptionsList),
        }
    }
}

fn read_dict_bool(dict: &CFDictionary<CFString, CFType>, key: CFStringRef) -> bool {
    dict.find(schema_key(key))
        .and_then(|val| val.downcast::<CFNumber>())
        .and_then(|num| num.to_i32())
        .is_some_and(|v| v != 0)
}

fn read_dict_string(dict: &CFDictionary<CFString, CFType>, key: CFStringRef) -> String {
    dict.find(schema_key(key))
        .and_then(|val| val.downcast::<CFString>())
        .map(|s| s.to_string())
        .unwrap_or_default()
}

fn read_dict_port(dict: &CFDictionary<CFString, CFType>, key: CFStringRef) -> u16 {
    dict.find(schema_key(key))
        .and_then(|val| val.downcast::<CFNumber>())
        .and_then(|num| num.to_i32())
        .and_then(|v| u16::try_from(v).ok())
        .unwrap_or(0)
}

#[allow(unsafe_code)]
fn read_dict_string_array(dict: &CFDictionary<CFString, CFType>, key: CFStringRef) -> Vec<String> {
    let Some(arr) = dict
        .find(schema_key(key))
        .and_then(|val| val.downcast::<CFArray>())
    else {
        return Vec::new();
    };
    let string_type_id = CFString::type_id();
    let mut out = Vec::with_capacity(usize::try_from(arr.len()).unwrap_or(0));
    for ptr in arr.get_all_values() {
        if ptr.is_null() {
            continue;
        }
        // SAFETY: Non-null elements of a CFArray are valid CFTypeRefs; verify type ID before wrap.
        let type_id = unsafe { CFGetTypeID(ptr) };
        if type_id == string_type_id {
            // SAFETY: Type ID matches CFString; follow Get Rule via wrap_under_get_rule.
            let s = unsafe { CFString::wrap_under_get_rule(ptr.cast()) }.to_string();
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    out
}

fn split_host_port(addr: &str) -> Result<(&str, u16), HelperError> {
    let (host, port_raw) = addr.rsplit_once(':').ok_or_else(|| {
        HelperError::InvalidInput(format!("listen_addr '{addr}' must be in host:port format"))
    })?;
    let port: u16 = port_raw
        .parse()
        .map_err(|_| HelperError::InvalidInput(format!("invalid port in listen_addr '{addr}'")))?;
    if port == 0 {
        return Err(HelperError::InvalidInput(format!(
            "port in listen_addr '{addr}' must be greater than 0"
        )));
    }
    Ok((host.trim_matches(['[', ']']), port))
}

#[cfg(test)]
mod tests {
    use std::time::Instant;

    use super::*;

    #[test]
    fn target_service_filter_keeps_physical_and_excludes_virtual_interfaces() {
        assert!(is_proxy_target_service(
            "Wi-Fi",
            Some("IEEE80211"),
            Some("en0")
        ));
        assert!(is_proxy_target_service(
            "AX88179A",
            Some("Ethernet"),
            Some("en5")
        ));
        assert!(is_proxy_target_service(
            "USB 10/100/1000 LAN",
            Some("Ethernet"),
            Some("en7")
        ));

        assert!(!is_proxy_target_service(
            "Thunderbolt Bridge",
            Some("Bridge"),
            Some("bridge0")
        ));
        assert!(!is_proxy_target_service(
            "iPhone USB",
            Some("Ethernet"),
            Some("en8")
        ));
        assert!(!is_proxy_target_service(
            "Tailscale",
            Some("IPSec"),
            Some("utun4")
        ));
        assert!(!is_proxy_target_service("Shadowrocket", None, None));
        assert!(!is_proxy_target_service(
            "Corporate VPN",
            Some("L2TP"),
            Some("ppp0")
        ));
        assert!(!is_proxy_target_service(
            "Bluetooth PAN",
            Some("Bluetooth"),
            Some("en9")
        ));
    }

    #[test]
    fn proxies_dict_apply_restore_clear_roundtrip_and_zero_leak_retain_count() {
        let mut base = CFMutableDictionary::<CFString, CFType>::new();
        let preserve_key = CFString::new("ExcludeSimpleHostnames");
        base.set(preserve_key.clone(), CFNumber::from(1i32).as_CFType());
        let base_imm = base.to_immutable();

        let Ok(applied) = build_applied_proxies_dict(
            Some(&base_imm),
            "127.0.0.1",
            7890,
            &["localhost".to_string(), "*.local".to_string()],
        ) else {
            panic!("build_applied_proxies_dict failed");
        };
        assert_eq!(applied.retain_count(), 1);
        let applied_imm = applied.to_immutable();
        assert!(applied_imm.find(&preserve_key).is_some());

        let parsed = parse_proxies_snapshot("Wi-Fi".to_string(), Some(&applied_imm));
        assert!(parsed.http_enabled);
        assert_eq!(parsed.http_server, "127.0.0.1");
        assert_eq!(parsed.http_port, 7890);
        assert!(parsed.https_enabled);
        assert_eq!(parsed.https_server, "127.0.0.1");
        assert_eq!(parsed.https_port, 7890);
        assert!(parsed.socks_enabled);
        assert_eq!(parsed.socks_server, "127.0.0.1");
        assert_eq!(parsed.socks_port, 7890);
        assert_eq!(
            parsed.bypass_domains,
            vec!["localhost".to_string(), "*.local".to_string()]
        );

        let restore_snap = MacServiceProxySnapshot {
            service_name: "Wi-Fi".to_string(),
            http_enabled: true,
            http_server: "10.0.0.2".to_string(),
            http_port: 8080,
            https_enabled: false,
            https_server: String::new(),
            https_port: 0,
            socks_enabled: false,
            socks_server: String::new(),
            socks_port: 0,
            bypass_domains: vec!["127.0.0.1".to_string()],
        };
        let Ok(restored) = build_restored_proxies_dict(Some(&applied_imm), &restore_snap) else {
            panic!("build_restored_proxies_dict failed");
        };
        assert_eq!(restored.retain_count(), 1);
        let restored_imm = restored.to_immutable();
        assert!(restored_imm.find(&preserve_key).is_some());
        let parsed_restored = parse_proxies_snapshot("Wi-Fi".to_string(), Some(&restored_imm));
        assert_eq!(parsed_restored, restore_snap);

        let Ok(cleared) = build_cleared_proxies_dict(Some(&applied_imm)) else {
            panic!("build_cleared_proxies_dict failed");
        };
        assert_eq!(cleared.retain_count(), 1);
        let cleared_imm = cleared.to_immutable();
        let parsed_cleared = parse_proxies_snapshot("Wi-Fi".to_string(), Some(&cleared_imm));
        assert!(!parsed_cleared.http_enabled);
        assert!(!parsed_cleared.https_enabled);
        assert!(!parsed_cleared.socks_enabled);
        assert_eq!(parsed_cleared.http_port, 0);
        assert_eq!(parsed_cleared.http_server, "");
    }

    #[test]
    fn native_scpreferences_capture_is_fast_and_enforces_privilege_boundary() {
        let backend = MacosSystemProxyBackend;
        let started = Instant::now();
        let Ok(snapshot) = backend.capture(&UserContext::default()) else {
            panic!("SCPreferences capture should succeed for read-only access");
        };
        let elapsed = started.elapsed();
        assert!(snapshot.captured);
        assert_eq!(snapshot.platform, "macos");
        assert!(
            elapsed.as_millis() < 500,
            "native SCPreferences capture should complete well under 500ms, took {elapsed:?}"
        );

        // When running unprivileged (normal developer/CI user), attempting to lock SCPreferences
        // must surface HelperError::Unauthorized rather than silently swallowing or falling back.
        if !rustix::process::geteuid().is_root() {
            let Ok(session) = ScPrefsSession::open() else {
                panic!("ScPrefsSession::open failed");
            };
            let lock_res = session.lock_for_write();
            assert!(
                matches!(lock_res, Err(HelperError::Unauthorized(_))),
                "expected HelperError::Unauthorized for unprivileged SCPreferencesLock, got {}",
                match lock_res {
                    Ok(_) => "Ok(lock)".to_string(),
                    Err(err) => err.to_string(),
                }
            );
        }
    }
}
