use std::ffi::{OsString, c_void};
use std::fmt::Write as _;
use std::io;
use std::mem::size_of;
use std::os::windows::ffi::OsStringExt;
use std::os::windows::io::AsRawHandle;
use std::ptr;

use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_INSUFFICIENT_BUFFER, FALSE, GetLastError, HANDLE, HLOCAL,
    INVALID_HANDLE_VALUE, LocalFree,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
    ConvertStringSidToSidW, SDDL_REVISION_1,
};
use windows_sys::Win32::Security::{
    GetTokenInformation, PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER,
    TokenUser,
};
use windows_sys::Win32::System::Pipes::GetNamedPipeClientProcessId;
use windows_sys::Win32::System::RemoteDesktop::{WTSGetActiveConsoleSessionId, WTSQueryUserToken};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows_sys::core::PWSTR;

use crate::error::IpcError;

pub const SYSTEM_SID: &str = "S-1-5-18";
const NO_ACTIVE_CONSOLE_SESSION: u32 = 0xFFFF_FFFF;

// Reject broad well-known SIDs (Everyone, Anonymous, Authenticated Users, Builtin Users).
const DISALLOWED_CLIENT_SIDS: &[&str] = &["S-1-1-0", "S-1-5-7", "S-1-5-11", "S-1-5-32-545"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowsAclPolicy {
    pub allow_system: bool,
    pub allow_current_user: bool,
    pub allow_interactive_console: bool,
    pub additional_user_sids: Vec<String>,
}

impl WindowsAclPolicy {
    #[must_use]
    pub const fn current_user_and_system() -> Self {
        Self {
            allow_system: true,
            allow_current_user: true,
            allow_interactive_console: false,
            additional_user_sids: Vec::new(),
        }
    }

    #[must_use]
    pub fn with_additional_user_sid(mut self, sid: impl Into<String>) -> Self {
        self.additional_user_sids.push(sid.into());
        self
    }

    // In Windows Service mode (Session 0 LocalSystem), boot-time startup may occur before any user
    // logs in; grant INTERACTIVE (IU, S-1-5-4) least-privilege GRGW in the kernel DACL and enforce
    // dynamic active console user SID verification at accept() time.
    #[must_use]
    pub fn service_with_active_console_user() -> Self {
        let mut policy = Self {
            allow_system: true,
            allow_current_user: true,
            allow_interactive_console: true,
            additional_user_sids: Vec::new(),
        };
        if let Ok(console_sid) = active_console_user_sid() {
            policy = policy.with_additional_user_sid(console_sid);
        }
        policy
    }
}

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            // SAFETY: `self.0` is an exclusively owned valid Win32 handle obtained from OpenProcessToken.
            #[allow(unsafe_code)]
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

struct OwnedLocalMem(HLOCAL);

impl Drop for OwnedLocalMem {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was allocated by a Win32 API documented to require LocalFree.
            #[allow(unsafe_code)]
            unsafe {
                let _ = LocalFree(self.0);
            }
        }
    }
}

pub fn current_process_user_sid() -> Result<String, IpcError> {
    let mut raw_token: HANDLE = ptr::null_mut();
    // SAFETY: GetCurrentProcess returns a pseudo-handle valid for the calling process;
    // OpenProcessToken writes a real token handle into `raw_token` when non-zero is returned.
    #[allow(unsafe_code)]
    let opened = unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw mut raw_token) };
    if opened == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let token = OwnedHandle(raw_token);
    token_user_sid(token.0)
}

pub fn active_console_user_sid() -> Result<String, IpcError> {
    // SAFETY: WTSGetActiveConsoleSessionId has no preconditions and returns 0xFFFFFFFF when none exists.
    #[allow(unsafe_code)]
    let session_id = unsafe { WTSGetActiveConsoleSessionId() };
    if session_id == NO_ACTIVE_CONSOLE_SESSION {
        return Err(IpcError::InvalidAcl(
            "no active interactive console session available".to_string(),
        ));
    }

    let mut raw_token: HANDLE = ptr::null_mut();
    // SAFETY: WTSQueryUserToken writes an owned primary token handle on success.
    #[allow(unsafe_code)]
    let ok = unsafe { WTSQueryUserToken(session_id, &raw mut raw_token) };
    if ok == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let token = OwnedHandle(raw_token);
    token_user_sid(token.0)
}

pub fn process_user_sid(pid: u32) -> Result<String, IpcError> {
    // SAFETY: OpenProcess returns null on error or an exclusively owned process handle on success.
    #[allow(unsafe_code)]
    let raw_proc = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) };
    if raw_proc.is_null() {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let proc_handle = OwnedHandle(raw_proc);

    let mut raw_token: HANDLE = ptr::null_mut();
    // SAFETY: `proc_handle.0` is a valid process handle opened with PROCESS_QUERY_LIMITED_INFORMATION.
    #[allow(unsafe_code)]
    let opened = unsafe { OpenProcessToken(proc_handle.0, TOKEN_QUERY, &raw mut raw_token) };
    if opened == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let token = OwnedHandle(raw_token);
    token_user_sid(token.0)
}

fn token_user_sid(token: HANDLE) -> Result<String, IpcError> {
    let mut needed: u32 = 0;
    // SAFETY: Querying required buffer length with null buffer and zero length is documented Win32 usage.
    #[allow(unsafe_code)]
    let probe =
        unsafe { GetTokenInformation(token, TokenUser, ptr::null_mut(), 0, &raw mut needed) };
    if probe == FALSE {
        // SAFETY: Reading thread-local Win32 error code immediately after failed Win32 call.
        #[allow(unsafe_code)]
        let err_code = unsafe { GetLastError() };
        if err_code != ERROR_INSUFFICIENT_BUFFER {
            return Err(IpcError::Io(io::Error::last_os_error()));
        }
    }
    if (needed as usize) < size_of::<TOKEN_USER>() {
        return Err(IpcError::InvalidAcl(
            "TokenUser buffer length returned by GetTokenInformation is smaller than TOKEN_USER"
                .to_string(),
        ));
    }

    // Align the buffer to pointer size so casting to TOKEN_USER satisfies Rust alignment invariants.
    let word_count = (needed as usize).div_ceil(size_of::<usize>());
    let mut aligned_buf = vec![0usize; word_count];
    let byte_len = aligned_buf
        .len()
        .checked_mul(size_of::<usize>())
        .and_then(|bytes| u32::try_from(bytes).ok())
        .ok_or_else(|| IpcError::InvalidAcl("TokenUser buffer size overflow".to_string()))?;

    // SAFETY: `aligned_buf` is writable, pointer-aligned, and has at least `needed` bytes.
    #[allow(unsafe_code)]
    let ok = unsafe {
        GetTokenInformation(
            token,
            TokenUser,
            aligned_buf.as_mut_ptr().cast::<c_void>(),
            byte_len,
            &raw mut needed,
        )
    };
    if ok == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    if (needed as usize) < size_of::<TOKEN_USER>() {
        return Err(IpcError::InvalidAcl(
            "GetTokenInformation wrote fewer bytes than TOKEN_USER".to_string(),
        ));
    }

    // SAFETY: GetTokenInformation succeeded with at least size_of::<TOKEN_USER>() bytes in pointer-aligned `aligned_buf`.
    #[allow(unsafe_code)]
    let sid: PSID = unsafe { (*aligned_buf.as_ptr().cast::<TOKEN_USER>()).User.Sid };
    if sid.is_null() {
        return Err(IpcError::InvalidAcl(
            "process token has null user SID".to_string(),
        ));
    }

    let mut sid_wide: PWSTR = ptr::null_mut();
    // SAFETY: `sid` points inside `aligned_buf` which remains alive; Win32 allocates `sid_wide` via LocalAlloc.
    #[allow(unsafe_code)]
    let converted = unsafe { ConvertSidToStringSidW(sid, &raw mut sid_wide) };
    if converted == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let _sid_guard = OwnedLocalMem(sid_wide.cast::<c_void>());
    wide_ptr_to_string(sid_wide)
}

pub fn validate_sid_string(sid: &str) -> Result<(), IpcError> {
    if !sid.starts_with("S-1-")
        || sid
            .chars()
            .any(|ch| ch.is_whitespace() || ch.is_control() || matches!(ch, '(' | ')' | ';' | ':'))
    {
        return Err(IpcError::InvalidAcl(format!(
            "invalid numeric SID syntax: {sid}"
        )));
    }
    if DISALLOWED_CLIENT_SIDS
        .iter()
        .any(|blocked| sid.eq_ignore_ascii_case(blocked))
    {
        return Err(IpcError::InvalidAcl(format!(
            "disallowed broad Windows SID: {sid}"
        )));
    }
    let wide: Vec<u16> = sid.encode_utf16().chain(std::iter::once(0)).collect();
    let mut psid: PSID = ptr::null_mut();
    // SAFETY: `wide` is NUL-terminated UTF-16; on success Win32 allocates `psid` to be freed with LocalFree.
    #[allow(unsafe_code)]
    let ok = unsafe { ConvertStringSidToSidW(wide.as_ptr(), &raw mut psid) };
    if ok == FALSE {
        return Err(IpcError::InvalidAcl(format!(
            "unrecognized Windows SID: {sid}"
        )));
    }
    let _guard = OwnedLocalMem(psid);
    Ok(())
}

pub fn build_sddl(policy: &WindowsAclPolicy) -> Result<String, IpcError> {
    let (sddl, _) = build_sddl_and_allowed_sids(policy)?;
    Ok(sddl)
}

pub fn build_sddl_and_allowed_sids(
    policy: &WindowsAclPolicy,
) -> Result<(String, Vec<String>), IpcError> {
    let mut aces: Vec<(&'static str, String)> = Vec::new();
    let mut seen_sids: Vec<String> = Vec::new();

    if policy.allow_system {
        aces.push(("GA", "SY".to_string()));
        seen_sids.push(SYSTEM_SID.to_string());
    }
    if policy.allow_current_user {
        let current = current_process_user_sid()?;
        if !seen_sids.iter().any(|s| s.eq_ignore_ascii_case(&current)) {
            aces.push(("GA", current.clone()));
            seen_sids.push(current);
        }
    }
    if policy.allow_interactive_console {
        // IU (Interactive Users) excludes network, anonymous, and batch logons while allowing
        // newly logged-in desktop users after Session 0 boot; accept() still checks exact active user SID.
        aces.push(("GRGW", "IU".to_string()));
    }
    for extra in &policy.additional_user_sids {
        validate_sid_string(extra)?;
        if seen_sids.iter().any(|s| s.eq_ignore_ascii_case(extra)) {
            continue;
        }
        // Grant external client SIDs read/write only so they cannot create pipe instances or modify DACLs.
        aces.push(("GRGW", extra.clone()));
        seen_sids.push(extra.clone());
    }
    if aces.is_empty() {
        return Err(IpcError::InvalidAcl(
            "Windows Named Pipe ACL must allow at least one trustee".to_string(),
        ));
    }

    // D:P marks a protected DACL so inherited permissions from parent containers cannot weaken access.
    let mut sddl = String::from("D:P");
    for (rights, trustee) in &aces {
        let _ = write!(sddl, "(A;;{rights};;;{trustee})");
    }
    Ok((sddl, seen_sids))
}

pub fn create_secure_pipe_server(
    pipe_name: &str,
    sddl: &str,
    first_instance: bool,
) -> Result<NamedPipeServer, IpcError> {
    let wide_sddl: Vec<u16> = sddl.encode_utf16().chain(std::iter::once(0)).collect();
    let mut sd_ptr: PSECURITY_DESCRIPTOR = ptr::null_mut();

    // SAFETY: `wide_sddl` is NUL-terminated UTF-16; Win32 allocates `sd_ptr` via LocalAlloc.
    #[allow(unsafe_code)]
    let ok = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            wide_sddl.as_ptr(),
            SDDL_REVISION_1,
            &raw mut sd_ptr,
            ptr::null_mut(),
        )
    };
    if ok == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let _sd_guard = OwnedLocalMem(sd_ptr);

    let sa_len = u32::try_from(size_of::<SECURITY_ATTRIBUTES>())
        .map_err(|_| IpcError::InvalidAcl("SECURITY_ATTRIBUTES size overflow".to_string()))?;
    let mut sa = SECURITY_ATTRIBUTES {
        nLength: sa_len,
        lpSecurityDescriptor: sd_ptr,
        bInheritHandle: FALSE,
    };

    let mut options = ServerOptions::new();
    options
        .first_pipe_instance(first_instance)
        .reject_remote_clients(true);

    // SAFETY: `sa` and its pointed-to `sd_ptr` remain valid for the synchronous duration of CreateNamedPipeW.
    #[allow(unsafe_code)]
    let server = unsafe {
        options
            .create_with_security_attributes_raw(pipe_name, ptr::from_mut(&mut sa).cast::<c_void>())
    }?;
    Ok(server)
}

pub fn client_process_id(server: &NamedPipeServer) -> Result<u32, IpcError> {
    let mut pid: u32 = 0;
    let handle: HANDLE = server.as_raw_handle();
    // SAFETY: `server` holds an open connected Named Pipe server handle for the duration of this call.
    #[allow(unsafe_code)]
    let ok = unsafe { GetNamedPipeClientProcessId(handle, &raw mut pid) };
    if ok == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    Ok(pid)
}

fn wide_ptr_to_string(ptr: PWSTR) -> Result<String, IpcError> {
    if ptr.is_null() {
        return Err(IpcError::InvalidAcl(
            "Win32 returned null wide string".to_string(),
        ));
    }
    // SAFETY: Win32 ConvertSidToStringSidW / ConvertSecurityDescriptorToStringSecurityDescriptorW
    // guarantees a NUL-terminated UTF-16 buffer valid until LocalFree.
    #[allow(unsafe_code)]
    let slice = unsafe {
        let mut len = 0usize;
        while *ptr.add(len) != 0 {
            len += 1;
        }
        std::slice::from_raw_parts(ptr, len)
    };
    OsString::from_wide(slice)
        .into_string()
        .map_err(|_| IpcError::InvalidAcl("Win32 wide string is not valid UTF-16".to_string()))
}

#[cfg(test)]
pub(crate) fn read_pipe_dacl_sddl(pipe_name: &str) -> Result<String, IpcError> {
    use windows_sys::Win32::Security::Authorization::{
        ConvertSecurityDescriptorToStringSecurityDescriptorW, GetNamedSecurityInfoW, SE_FILE_OBJECT,
    };
    use windows_sys::Win32::Security::DACL_SECURITY_INFORMATION;

    let wide_name: Vec<u16> = pipe_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut sd_ptr: PSECURITY_DESCRIPTOR = ptr::null_mut();

    // SAFETY: `wide_name` is NUL-terminated UTF-16; Win32 allocates `sd_ptr` via LocalAlloc on status 0.
    #[allow(unsafe_code)]
    let status = unsafe {
        GetNamedSecurityInfoW(
            wide_name.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            &raw mut sd_ptr,
        )
    };
    if status != 0 {
        return Err(IpcError::InvalidAcl(format!(
            "GetNamedSecurityInfoW failed with Win32 error {status}"
        )));
    }
    let _sd_guard = OwnedLocalMem(sd_ptr);

    let mut text_ptr: PWSTR = ptr::null_mut();
    // SAFETY: `sd_ptr` is a valid security descriptor owned for this scope; Win32 allocates `text_ptr` via LocalAlloc.
    #[allow(unsafe_code)]
    let ok = unsafe {
        ConvertSecurityDescriptorToStringSecurityDescriptorW(
            sd_ptr,
            SDDL_REVISION_1,
            DACL_SECURITY_INFORMATION,
            &raw mut text_ptr,
            ptr::null_mut(),
        )
    };
    if ok == FALSE {
        return Err(IpcError::Io(io::Error::last_os_error()));
    }
    let _text_guard = OwnedLocalMem(text_ptr.cast::<c_void>());
    wide_ptr_to_string(text_ptr)
}

#[cfg(test)]
pub(crate) fn sids_equal(a: &str, b: &str) -> bool {
    use windows_sys::Win32::Security::EqualSid;

    let parse = |raw: &str| -> Option<OwnedLocalMem> {
        let wide: Vec<u16> = raw.encode_utf16().chain(std::iter::once(0)).collect();
        let mut psid: PSID = ptr::null_mut();
        // SAFETY: `wide` is NUL-terminated UTF-16; `psid` is freed by OwnedLocalMem on drop.
        #[allow(unsafe_code)]
        let ok = unsafe { ConvertStringSidToSidW(wide.as_ptr(), &raw mut psid) };
        if ok == FALSE {
            None
        } else {
            Some(OwnedLocalMem(psid))
        }
    };
    let (Some(sid_a), Some(sid_b)) = (parse(a), parse(b)) else {
        return false;
    };
    // SAFETY: Both `sid_a.0` and `sid_b.0` are valid SIDs allocated by ConvertStringSidToSidW.
    #[allow(unsafe_code)]
    unsafe {
        EqualSid(sid_a.0, sid_b.0) != FALSE
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU64, Ordering};

    use super::*;
    use crate::transport::{Endpoint, ServerConfig, WindowsIpcListener};

    static PIPE_SEQ: AtomicU64 = AtomicU64::new(1);

    fn unique_pipe_name(label: &str) -> String {
        let seq = PIPE_SEQ.fetch_add(1, Ordering::Relaxed);
        format!(
            r"\\.\pipe\tsubasax-ipc-test-{label}-{}-{seq}",
            std::process::id()
        )
    }

    fn parse_allow_trustees(dacl_sddl: &str) -> Vec<&str> {
        let mut trustees = Vec::new();
        let mut rest = dacl_sddl;
        while let Some(start) = rest.find('(') {
            let after = &rest[start + 1..];
            let Some(end) = after.find(')') else {
                break;
            };
            let ace = &after[..end];
            if let Some(trustee) = ace
                .strip_prefix("A;")
                .and_then(|body| body.rsplit(';').next())
            {
                trustees.push(trustee);
            }
            rest = &after[end + 1..];
        }
        trustees
    }

    fn is_protected_dacl(dacl_sddl: &str) -> bool {
        let Some(after_d) = dacl_sddl.strip_prefix("D:") else {
            return false;
        };
        let Some(first_ace) = after_d.find('(') else {
            return false;
        };
        after_d[..first_ace].contains('P')
    }

    #[test]
    fn build_sddl_rejects_empty_aliases_broad_sids_and_injections() {
        let empty = WindowsAclPolicy {
            allow_system: false,
            allow_current_user: false,
            allow_interactive_console: false,
            additional_user_sids: Vec::new(),
        };
        assert!(matches!(build_sddl(&empty), Err(IpcError::InvalidAcl(_))));

        for bad_sid in [
            "S-1-5-18)(A;;GA;;;WD",
            "WD",
            "AU",
            "SY",
            "S-1-1-0",
            "S-1-5-7",
            "S-1-5-11",
            "S-1-5-32-545",
            "not-a-valid-sid",
        ] {
            let policy =
                WindowsAclPolicy::current_user_and_system().with_additional_user_sid(bad_sid);
            assert!(
                matches!(build_sddl(&policy), Err(IpcError::InvalidAcl(_))),
                "expected SID rejection for {bad_sid}"
            );
        }
    }

    #[test]
    fn build_sddl_grants_least_privilege_grgw_to_additional_user_sids() {
        let extra_sid = "S-1-5-21-3623811015-3361044348-30300820-1013";
        let policy =
            WindowsAclPolicy::current_user_and_system().with_additional_user_sid(extra_sid);
        let Ok(sddl) = build_sddl(&policy) else {
            panic!("failed to build SDDL with valid additional SID");
        };
        assert!(sddl.contains("(A;;GA;;;SY)"), "missing SY GA ACE in {sddl}");
        assert!(
            sddl.contains(&format!("(A;;GRGW;;;{extra_sid})")),
            "expected GRGW least-privilege ACE for additional client SID in {sddl}"
        );
    }

    #[tokio::test]
    async fn named_pipe_dacl_grants_only_system_and_current_user_and_blocks_squatting() {
        let pipe_name = unique_pipe_name("dacl");
        let cfg = ServerConfig::new(Endpoint::named_pipe(&pipe_name));
        let Ok(listener) = WindowsIpcListener::bind(&cfg) else {
            panic!("failed to bind secure windows named pipe");
        };

        let Ok(dacl) = read_pipe_dacl_sddl(&pipe_name) else {
            panic!("failed to query pipe DACL via GetNamedSecurityInfoW");
        };
        assert!(
            is_protected_dacl(&dacl),
            "expected protected DACL, got {dacl}"
        );

        let Ok(current_sid) = current_process_user_sid() else {
            panic!("failed to resolve current process user SID");
        };
        let trustees = parse_allow_trustees(&dacl);
        assert!(
            !trustees.is_empty(),
            "expected at least one allow ACE in {dacl}"
        );

        let mut saw_system = false;
        let mut saw_current_user = false;
        for trustee in &trustees {
            let is_sys = sids_equal(trustee, SYSTEM_SID);
            let is_cur = sids_equal(trustee, &current_sid);
            assert!(
                is_sys || is_cur,
                "unexpected trustee {trustee} in DACL {dacl}"
            );
            saw_system |= is_sys;
            saw_current_user |= is_cur;
        }
        assert!(saw_system, "SYSTEM trustee missing from DACL {dacl}");
        assert!(
            saw_current_user,
            "current user {current_sid} missing from DACL {dacl}"
        );

        let squat = WindowsIpcListener::bind(&cfg);
        assert!(
            squat.is_err(),
            "duplicate bind on active pipe name must fail"
        );
        drop(listener);
    }
}
