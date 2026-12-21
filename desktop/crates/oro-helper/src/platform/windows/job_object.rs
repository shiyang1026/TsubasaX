use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::io::{AsRawHandle, BorrowedHandle};
use std::ptr;

use windows_sys::Win32::Foundation::{CloseHandle, FALSE, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject,
};

use crate::error::HelperError;

pub struct WindowsJobObject {
    handle: HANDLE,
}

// SAFETY: A Win32 Job Object kernel handle is thread-safe and can be sent across threads.
#[allow(unsafe_code)]
unsafe impl Send for WindowsJobObject {}
// SAFETY: Operations on the kernel handle are serialized by Windows kernel object locks.
#[allow(unsafe_code)]
unsafe impl Sync for WindowsJobObject {}

impl WindowsJobObject {
    pub fn create_kill_on_close() -> Result<Self, HelperError> {
        // SAFETY: Passing null SECURITY_ATTRIBUTES creates a non-inheritable anonymous job object.
        #[allow(unsafe_code)]
        let handle = unsafe { CreateJobObjectW(ptr::null(), ptr::null()) };
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return Err(HelperError::Core(format!(
                "CreateJobObjectW failed: {}",
                io::Error::last_os_error()
            )));
        }

        let job = Self { handle };
        // SAFETY: Zero-initialized POD Win32 struct with explicit LimitFlags.
        #[allow(unsafe_code)]
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { zeroed() };
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;

        let info_len = u32::try_from(size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>())
            .map_err(|_| HelperError::Core("job limit info size overflow".to_string()))?;

        // SAFETY: `job.handle` is a valid job object handle and `info` lives across the call.
        #[allow(unsafe_code)]
        let ok = unsafe {
            SetInformationJobObject(
                job.handle,
                JobObjectExtendedLimitInformation,
                (&raw const info).cast(),
                info_len,
            )
        };
        if ok == FALSE {
            return Err(HelperError::Core(format!(
                "SetInformationJobObject failed: {}",
                io::Error::last_os_error()
            )));
        }

        Ok(job)
    }

    pub fn assign_process(&self, process_handle: BorrowedHandle<'_>) -> Result<(), HelperError> {
        // SAFETY: `self.handle` is a valid job object and `process_handle` is a borrowed open process handle.
        #[allow(unsafe_code)]
        let ok = unsafe { AssignProcessToJobObject(self.handle, process_handle.as_raw_handle()) };
        if ok == FALSE {
            return Err(HelperError::Core(format!(
                "AssignProcessToJobObject failed: {}",
                io::Error::last_os_error()
            )));
        }
        Ok(())
    }

    pub fn terminate(&self, exit_code: u32) -> Result<(), HelperError> {
        // SAFETY: `self.handle` is a valid job object handle.
        #[allow(unsafe_code)]
        let ok = unsafe { TerminateJobObject(self.handle, exit_code) };
        if ok == FALSE {
            return Err(HelperError::Core(format!(
                "TerminateJobObject failed: {}",
                io::Error::last_os_error()
            )));
        }
        Ok(())
    }
}

impl Drop for WindowsJobObject {
    fn drop(&mut self) {
        if !self.handle.is_null() && self.handle != INVALID_HANDLE_VALUE {
            // SAFETY: `self.handle` is uniquely owned by `WindowsJobObject`.
            #[allow(unsafe_code)]
            unsafe {
                let _ = CloseHandle(self.handle);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::os::windows::io::AsHandle;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    use super::*;

    #[test]
    fn dropping_job_object_terminates_assigned_child_process() {
        let Ok(job) = WindowsJobObject::create_kill_on_close() else {
            panic!("failed to create kill-on-close job object");
        };

        let Ok(mut child) = Command::new("cmd.exe")
            .args(["/C", "ping -n 30 127.0.0.1 >NUL"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            panic!("failed to spawn helper test child");
        };

        assert!(job.assign_process(child.as_handle()).is_ok());
        drop(job);

        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match child.try_wait() {
                Ok(Some(_)) => break,
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(25));
                }
                Ok(None) => {
                    let _ = child.kill();
                    panic!("child process survived after Job Object drop");
                }
                Err(err) => panic!("try_wait failed: {err}"),
            }
        }
    }
}
