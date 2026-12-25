use std::ffi::OsString;
use std::io;
use std::os::windows::ffi::OsStringExt;
use std::ptr;

use tsubasax_ipc::transport::{SYSTEM_SID, active_console_user_sid, current_process_user_sid};
use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_FILE_NOT_FOUND, ERROR_SUCCESS, FALSE, HANDLE, INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Networking::WinInet::{
    INTERNET_OPTION_REFRESH, INTERNET_OPTION_SETTINGS_CHANGED, InternetSetOptionW,
};
use windows_sys::Win32::Security::{ImpersonateLoggedOnUser, RevertToSelf};
use windows_sys::Win32::System::Registry::{
    HKEY, HKEY_CURRENT_USER, HKEY_USERS, KEY_READ, KEY_WRITE, REG_BINARY, REG_DWORD,
    REG_OPTION_NON_VOLATILE, REG_SZ, REG_VALUE_TYPE, RegCloseKey, RegCreateKeyExW, RegDeleteValueW,
    RegOpenKeyExW, RegQueryValueExW, RegSetValueExW,
};
use windows_sys::Win32::System::RemoteDesktop::{WTSGetActiveConsoleSessionId, WTSQueryUserToken};

use crate::error::HelperError;
use crate::platform::{SystemProxyBackend, SystemProxySnapshot, UserContext};

const INTERNET_SETTINGS_SUBKEY: &str =
    r"Software\Microsoft\Windows\CurrentVersion\Internet Settings";
const CONNECTIONS_SUBKEY: &str =
    r"Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections";
const NO_ACTIVE_CONSOLE_SESSION: u32 = 0xFFFF_FFFF;

struct OwnedRegKey(HKEY);

impl Drop for OwnedRegKey {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` is an open HKEY uniquely owned by `OwnedRegKey`.
            #[allow(unsafe_code)]
            unsafe {
                let _ = RegCloseKey(self.0);
            }
        }
    }
}

struct OwnedToken(HANDLE);

impl Drop for OwnedToken {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            // SAFETY: `self.0` is an owned Win32 token handle from WTSQueryUserToken.
            #[allow(unsafe_code)]
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

struct ImpersonationGuard;

impl Drop for ImpersonationGuard {
    fn drop(&mut self) {
        // SAFETY: Always paired with a successful ImpersonateLoggedOnUser on the same OS thread.
        #[allow(unsafe_code)]
        unsafe {
            let _ = RevertToSelf();
        }
    }
}

#[derive(Debug, Default)]
pub struct WindowsSystemProxyBackend;

impl SystemProxyBackend for WindowsSystemProxyBackend {
    fn capture(&self, user: &UserContext) -> Result<SystemProxySnapshot, HelperError> {
        let target_sid = resolve_target_user_sid(user);
        let (root_hive, base_path, conn_path) = resolve_registry_paths(target_sid.as_deref());

        let key = open_reg_key(root_hive, &base_path, KEY_READ)?;
        let proxy_enable = read_reg_dword(key.0, "ProxyEnable")?;
        let proxy_server = read_reg_sz(key.0, "ProxyServer")?;
        let proxy_override = read_reg_sz(key.0, "ProxyOverride")?;
        let auto_config_url = read_reg_sz(key.0, "AutoConfigURL")?;
        let auto_detect = read_reg_dword(key.0, "AutoDetect")?;

        let default_connection_settings = match open_reg_key(root_hive, &conn_path, KEY_READ) {
            Ok(conn_key) => read_reg_binary(conn_key.0, "DefaultConnectionSettings")?,
            Err(_) => None,
        };

        Ok(SystemProxySnapshot {
            captured: true,
            platform: "windows".to_string(),
            user_sid: target_sid,
            proxy_enable,
            proxy_server,
            proxy_override,
            auto_config_url,
            auto_detect,
            default_connection_settings,
            ..SystemProxySnapshot::default()
        })
    }

    fn apply(
        &self,
        listen_addr: &str,
        bypass_list: &[String],
        user: &UserContext,
    ) -> Result<(), HelperError> {
        let target_sid = resolve_target_user_sid(user);
        let (root_hive, base_path, _) = resolve_registry_paths(target_sid.as_deref());

        let key = create_or_open_reg_key(root_hive, &base_path, KEY_WRITE)?;
        write_reg_dword(key.0, "ProxyEnable", 1)?;
        write_reg_sz(key.0, "ProxyServer", listen_addr)?;
        let override_str = format_windows_bypass_list(bypass_list);
        write_reg_sz(key.0, "ProxyOverride", &override_str)?;
        // Clear conflicting PAC AutoConfigURL while active (original value is preserved in snapshot).
        delete_reg_value_if_present(key.0, "AutoConfigURL")?;
        notify_wininet_proxy_changed_for_target(target_sid.as_deref());
        Ok(())
    }

    fn restore(&self, snapshot: &SystemProxySnapshot) -> Result<(), HelperError> {
        let (root_hive, base_path, conn_path) =
            resolve_registry_paths(snapshot.user_sid.as_deref());
        let key = create_or_open_reg_key(root_hive, &base_path, KEY_WRITE)?;

        restore_optional_dword(key.0, "ProxyEnable", snapshot.proxy_enable)?;
        restore_optional_sz(key.0, "ProxyServer", snapshot.proxy_server.as_deref())?;
        restore_optional_sz(key.0, "ProxyOverride", snapshot.proxy_override.as_deref())?;
        restore_optional_sz(key.0, "AutoConfigURL", snapshot.auto_config_url.as_deref())?;
        restore_optional_dword(key.0, "AutoDetect", snapshot.auto_detect)?;

        if let Some(blob) = &snapshot.default_connection_settings {
            if let Ok(conn_key) = create_or_open_reg_key(root_hive, &conn_path, KEY_WRITE) {
                write_reg_binary(conn_key.0, "DefaultConnectionSettings", blob)?;
            }
        }

        notify_wininet_proxy_changed_for_target(snapshot.user_sid.as_deref());
        Ok(())
    }

    fn clear_blind(&self, user: &UserContext) -> Result<(), HelperError> {
        let target_sid = resolve_target_user_sid(user);
        let (root_hive, base_path, _) = resolve_registry_paths(target_sid.as_deref());
        let key = create_or_open_reg_key(root_hive, &base_path, KEY_WRITE)?;
        write_reg_dword(key.0, "ProxyEnable", 0)?;
        delete_reg_value_if_present(key.0, "ProxyServer")?;
        delete_reg_value_if_present(key.0, "ProxyOverride")?;
        delete_reg_value_if_present(key.0, "AutoConfigURL")?;
        notify_wininet_proxy_changed_for_target(target_sid.as_deref());
        Ok(())
    }
}

#[must_use]
pub fn format_windows_bypass_list(entries: &[String]) -> String {
    let mut normalized: Vec<String> = entries
        .iter()
        .map(|entry| entry.trim())
        .filter(|entry| !entry.is_empty())
        .map(ToString::to_string)
        .collect();
    if !normalized
        .iter()
        .any(|entry| entry.eq_ignore_ascii_case("<local>"))
    {
        normalized.push("<local>".to_string());
    }
    normalized.join(";")
}

fn resolve_target_user_sid(user: &UserContext) -> Option<String> {
    if let Some(sid) = &user.user_sid {
        if !sid.eq_ignore_ascii_case(SYSTEM_SID) {
            return Some(sid.clone());
        }
    }
    active_console_user_sid()
        .ok()
        .filter(|sid| !sid.eq_ignore_ascii_case(SYSTEM_SID))
}

fn resolve_registry_paths(user_sid: Option<&str>) -> (HKEY, String, String) {
    match user_sid {
        Some(sid) if !sid.eq_ignore_ascii_case(SYSTEM_SID) => (
            HKEY_USERS,
            format!(r"{sid}\{INTERNET_SETTINGS_SUBKEY}"),
            format!(r"{sid}\{CONNECTIONS_SUBKEY}"),
        ),
        _ => (
            HKEY_CURRENT_USER,
            INTERNET_SETTINGS_SUBKEY.to_string(),
            CONNECTIONS_SUBKEY.to_string(),
        ),
    }
}

fn to_wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain(std::iter::once(0)).collect()
}

fn open_reg_key(root: HKEY, subkey: &str, access: u32) -> Result<OwnedRegKey, HelperError> {
    let wide = to_wide(subkey);
    let mut handle: HKEY = ptr::null_mut();
    // SAFETY: `wide` is NUL-terminated UTF-16; `handle` receives an owned HKEY on ERROR_SUCCESS.
    #[allow(unsafe_code)]
    let status = unsafe { RegOpenKeyExW(root, wide.as_ptr(), 0, access, &raw mut handle) };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegOpenKeyExW('{subkey}') failed with Win32 error {status}"
        )));
    }
    Ok(OwnedRegKey(handle))
}

fn create_or_open_reg_key(
    root: HKEY,
    subkey: &str,
    access: u32,
) -> Result<OwnedRegKey, HelperError> {
    let wide = to_wide(subkey);
    let mut handle: HKEY = ptr::null_mut();
    // SAFETY: `wide` is NUL-terminated UTF-16; `handle` receives an owned HKEY on ERROR_SUCCESS.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegCreateKeyExW(
            root,
            wide.as_ptr(),
            0,
            ptr::null(),
            REG_OPTION_NON_VOLATILE,
            access,
            ptr::null(),
            &raw mut handle,
            ptr::null_mut(),
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegCreateKeyExW('{subkey}') failed with Win32 error {status}"
        )));
    }
    Ok(OwnedRegKey(handle))
}

fn read_reg_dword(key: HKEY, name: &str) -> Result<Option<u32>, HelperError> {
    let wide = to_wide(name);
    let mut val_type: REG_VALUE_TYPE = 0;
    let mut value: u32 = 0;
    let mut size: u32 = 4;
    // SAFETY: `value` is a 4-byte writable buffer for REG_DWORD.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide.as_ptr(),
            ptr::null(),
            &raw mut val_type,
            (&raw mut value).cast::<u8>(),
            &raw mut size,
        )
    };
    if status == ERROR_FILE_NOT_FOUND {
        return Ok(None);
    }
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegQueryValueExW('{name}') failed with Win32 error {status}"
        )));
    }
    if val_type != REG_DWORD {
        return Ok(None);
    }
    Ok(Some(value))
}

fn read_reg_sz(key: HKEY, name: &str) -> Result<Option<String>, HelperError> {
    let wide = to_wide(name);
    let mut val_type: REG_VALUE_TYPE = 0;
    let mut byte_len: u32 = 0;
    // SAFETY: Probing value byte length with null output pointer is documented Win32 usage.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide.as_ptr(),
            ptr::null(),
            &raw mut val_type,
            ptr::null_mut(),
            &raw mut byte_len,
        )
    };
    if status == ERROR_FILE_NOT_FOUND {
        return Ok(None);
    }
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegQueryValueExW('{name}') probe failed with Win32 error {status}"
        )));
    }
    if val_type != REG_SZ || byte_len == 0 {
        return Ok(None);
    }
    let u16_len = (byte_len as usize).div_ceil(2);
    let mut buf = vec![0u16; u16_len];
    let mut read_len = byte_len;
    // SAFETY: `buf` has at least `read_len` bytes writable.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide.as_ptr(),
            ptr::null(),
            &raw mut val_type,
            buf.as_mut_ptr().cast::<u8>(),
            &raw mut read_len,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegQueryValueExW('{name}') read failed with Win32 error {status}"
        )));
    }
    let units = (read_len as usize) / 2;
    let slice = &buf[..units.min(buf.len())];
    let trimmed_end = slice
        .iter()
        .position(|&unit| unit == 0)
        .unwrap_or(slice.len());
    Ok(Some(
        OsString::from_wide(&slice[..trimmed_end])
            .to_string_lossy()
            .into_owned(),
    ))
}

fn read_reg_binary(key: HKEY, name: &str) -> Result<Option<Vec<u8>>, HelperError> {
    let wide = to_wide(name);
    let mut val_type: REG_VALUE_TYPE = 0;
    let mut byte_len: u32 = 0;
    // SAFETY: Probing value length with null output buffer.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide.as_ptr(),
            ptr::null(),
            &raw mut val_type,
            ptr::null_mut(),
            &raw mut byte_len,
        )
    };
    if status == ERROR_FILE_NOT_FOUND {
        return Ok(None);
    }
    if status != ERROR_SUCCESS || val_type != REG_BINARY {
        return Ok(None);
    }
    let mut buf = vec![0u8; byte_len as usize];
    let mut read_len = byte_len;
    // SAFETY: `buf` has `read_len` writable bytes.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide.as_ptr(),
            ptr::null(),
            &raw mut val_type,
            buf.as_mut_ptr(),
            &raw mut read_len,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegQueryValueExW('{name}') binary read failed with Win32 error {status}"
        )));
    }
    buf.truncate(read_len as usize);
    Ok(Some(buf))
}

fn write_reg_dword(key: HKEY, name: &str, value: u32) -> Result<(), HelperError> {
    let wide = to_wide(name);
    let bytes = value.to_ne_bytes();
    // SAFETY: `bytes` is a 4-byte REG_DWORD payload live for the call duration.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegSetValueExW(
            key,
            wide.as_ptr(),
            0,
            REG_DWORD,
            bytes.as_ptr(),
            u32::try_from(bytes.len()).unwrap_or(4),
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegSetValueExW('{name}') failed with Win32 error {status}"
        )));
    }
    Ok(())
}

fn write_reg_sz(key: HKEY, name: &str, value: &str) -> Result<(), HelperError> {
    let wide_name = to_wide(name);
    let wide_val = to_wide(value);
    let byte_len = u32::try_from(wide_val.len().saturating_mul(2))
        .map_err(|_| HelperError::Network(format!("registry string '{name}' size overflow")))?;
    // SAFETY: `wide_val` is NUL-terminated UTF-16 live for the call duration.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegSetValueExW(
            key,
            wide_name.as_ptr(),
            0,
            REG_SZ,
            wide_val.as_ptr().cast::<u8>(),
            byte_len,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegSetValueExW('{name}') failed with Win32 error {status}"
        )));
    }
    Ok(())
}

fn write_reg_binary(key: HKEY, name: &str, value: &[u8]) -> Result<(), HelperError> {
    let wide_name = to_wide(name);
    let byte_len = u32::try_from(value.len())
        .map_err(|_| HelperError::Network(format!("registry binary '{name}' size overflow")))?;
    // SAFETY: `value` slice is valid for `byte_len` bytes.
    #[allow(unsafe_code)]
    let status = unsafe {
        RegSetValueExW(
            key,
            wide_name.as_ptr(),
            0,
            REG_BINARY,
            value.as_ptr(),
            byte_len,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(HelperError::Network(format!(
            "RegSetValueExW('{name}') binary write failed with Win32 error {status}"
        )));
    }
    Ok(())
}

fn delete_reg_value_if_present(key: HKEY, name: &str) -> Result<(), HelperError> {
    let wide = to_wide(name);
    // SAFETY: `wide` is NUL-terminated UTF-16.
    #[allow(unsafe_code)]
    let status = unsafe { RegDeleteValueW(key, wide.as_ptr()) };
    if status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND {
        return Ok(());
    }
    Err(HelperError::Network(format!(
        "RegDeleteValueW('{name}') failed with Win32 error {status}"
    )))
}

fn restore_optional_dword(key: HKEY, name: &str, value: Option<u32>) -> Result<(), HelperError> {
    match value {
        Some(val) => write_reg_dword(key, name, val),
        None => delete_reg_value_if_present(key, name),
    }
}

fn restore_optional_sz(key: HKEY, name: &str, value: Option<&str>) -> Result<(), HelperError> {
    match value {
        Some(val) => write_reg_sz(key, name, val),
        None => delete_reg_value_if_present(key, name),
    }
}

// When running in Session 0 as LocalSystem, temporarily impersonate the active console user
// on this synchronous thread so WinINet updates that user's DefaultConnectionSettings cache.
fn notify_wininet_proxy_changed_for_target(target_sid: Option<&str>) {
    let running_as_system =
        current_process_user_sid().is_ok_and(|sid| sid.eq_ignore_ascii_case(SYSTEM_SID));
    let _impersonation = if running_as_system && target_sid.is_some() {
        impersonate_active_console_user()
    } else {
        None
    };
    notify_wininet_proxy_changed();
}

fn impersonate_active_console_user() -> Option<ImpersonationGuard> {
    // SAFETY: WTSGetActiveConsoleSessionId has no preconditions.
    #[allow(unsafe_code)]
    let session_id = unsafe { WTSGetActiveConsoleSessionId() };
    if session_id == NO_ACTIVE_CONSOLE_SESSION {
        return None;
    }

    let mut raw_token: HANDLE = ptr::null_mut();
    // SAFETY: WTSQueryUserToken writes an owned token handle on success.
    #[allow(unsafe_code)]
    let ok = unsafe { WTSQueryUserToken(session_id, &raw mut raw_token) };
    if ok == FALSE {
        return None;
    }
    let token = OwnedToken(raw_token);
    // SAFETY: `token.0` is a valid primary user token; ImpersonationGuard guarantees RevertToSelf.
    #[allow(unsafe_code)]
    let imp = unsafe { ImpersonateLoggedOnUser(token.0) };
    if imp == FALSE {
        return None;
    }
    Some(ImpersonationGuard)
}

fn notify_wininet_proxy_changed() {
    // SAFETY: Passing null handle with SETTINGS_CHANGED and REFRESH is documented WinINet global notification.
    #[allow(unsafe_code)]
    let changed_ok = unsafe {
        InternetSetOptionW(
            ptr::null(),
            INTERNET_OPTION_SETTINGS_CHANGED,
            ptr::null(),
            0,
        )
    };
    if changed_ok == FALSE {
        tracing::warn!(
            event = "wininet_settings_changed_failed",
            err = %io::Error::last_os_error(),
            "InternetSetOptionW(SETTINGS_CHANGED) failed"
        );
    }
    // SAFETY: Documented WinINet cache refresh call.
    #[allow(unsafe_code)]
    let refresh_ok =
        unsafe { InternetSetOptionW(ptr::null(), INTERNET_OPTION_REFRESH, ptr::null(), 0) };
    if refresh_ok == FALSE {
        tracing::warn!(
            event = "wininet_refresh_failed",
            err = %io::Error::last_os_error(),
            "InternetSetOptionW(REFRESH) failed"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bypass_formatter_appends_local_token_once() {
        assert_eq!(
            format_windows_bypass_list(&["localhost".to_string(), "127.*".to_string()]),
            "localhost;127.*;<local>"
        );
        assert_eq!(
            format_windows_bypass_list(&["localhost".to_string(), "<LOCAL>".to_string()]),
            "localhost;<LOCAL>"
        );
    }
}
