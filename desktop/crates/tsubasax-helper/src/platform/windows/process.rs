use std::ffi::OsString;
use std::io;
use std::os::windows::ffi::OsStringExt;
use std::path::Path;

use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_INVALID_PARAMETER, FALSE, GetLastError, HANDLE, INVALID_HANDLE_VALUE,
    STILL_ACTIVE,
};
use windows_sys::Win32::System::Threading::{
    GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_TERMINATE,
    QueryFullProcessImageNameW, TerminateProcess,
};

use crate::error::HelperError;
use crate::platform::ProcessInspector;

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            // SAFETY: Handle is uniquely owned by `OwnedHandle`.
            #[allow(unsafe_code)]
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

#[derive(Debug, Default)]
pub struct WindowsProcessInspector;

impl ProcessInspector for WindowsProcessInspector {
    fn is_process_alive(&self, pid: u32) -> bool {
        let Some(handle) = open_query_handle(pid) else {
            return false;
        };
        let mut exit_code: u32 = 0;
        // SAFETY: `handle.0` is an open process handle with PROCESS_QUERY_LIMITED_INFORMATION.
        #[allow(unsafe_code)]
        let ok = unsafe { GetExitCodeProcess(handle.0, &raw mut exit_code) };
        let still_active = u32::from_ne_bytes(STILL_ACTIVE.to_ne_bytes());
        ok != FALSE && exit_code == still_active
    }

    fn matches_binary_name(&self, pid: u32, expected_name: &str) -> bool {
        let Some(handle) = open_query_handle(pid) else {
            return false;
        };
        let mut buf = vec![0u16; 1024];
        let mut len = u32::try_from(buf.len()).unwrap_or(1024);
        // SAFETY: `buf` is a writable UTF-16 buffer of length `len`.
        #[allow(unsafe_code)]
        let ok = unsafe { QueryFullProcessImageNameW(handle.0, 0, buf.as_mut_ptr(), &raw mut len) };
        if ok == FALSE {
            return false;
        }
        let slice = &buf[..usize::try_from(len).unwrap_or(0)];
        let image = OsString::from_wide(slice);
        Path::new(&image)
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name.eq_ignore_ascii_case(expected_name))
    }

    fn terminate_process(&self, pid: u32) -> Result<(), HelperError> {
        // SAFETY: Opening process for termination; null indicates error or already exited.
        #[allow(unsafe_code)]
        let raw = unsafe { OpenProcess(PROCESS_TERMINATE, FALSE, pid) };
        if raw.is_null() {
            // SAFETY: Reading thread-local Win32 error code immediately after failed OpenProcess.
            #[allow(unsafe_code)]
            let err_code = unsafe { GetLastError() };
            if err_code == ERROR_INVALID_PARAMETER {
                return Ok(());
            }
            return Err(HelperError::Core(format!(
                "OpenProcess(PROCESS_TERMINATE, {pid}) failed with Win32 error {err_code}"
            )));
        }
        let handle = OwnedHandle(raw);
        // SAFETY: `handle.0` was opened with PROCESS_TERMINATE.
        #[allow(unsafe_code)]
        let ok = unsafe { TerminateProcess(handle.0, 1) };
        if ok == FALSE {
            return Err(HelperError::Core(format!(
                "TerminateProcess({pid}) failed: {}",
                io::Error::last_os_error()
            )));
        }
        Ok(())
    }
}

fn open_query_handle(pid: u32) -> Option<OwnedHandle> {
    if pid == 0 {
        return None;
    }
    // SAFETY: OpenProcess returns null on error or an owned handle on success.
    #[allow(unsafe_code)]
    let raw = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) };
    if raw.is_null() {
        None
    } else {
        Some(OwnedHandle(raw))
    }
}
