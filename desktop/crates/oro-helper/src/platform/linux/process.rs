use std::fs;
use std::path::Path;

use rustix::process::{Pid, Signal, kill_process, test_kill_process};

use crate::error::HelperError;
use crate::platform::ProcessInspector;

#[derive(Debug, Default)]
pub struct LinuxProcessInspector;

impl ProcessInspector for LinuxProcessInspector {
    fn is_process_alive(&self, pid: u32) -> bool {
        let Ok(raw_pid) = i32::try_from(pid) else {
            return false;
        };
        let Some(pid_obj) = Pid::from_raw(raw_pid) else {
            return false;
        };
        match test_kill_process(pid_obj) {
            Ok(()) => true,
            Err(err) => err == rustix::io::Errno::PERM,
        }
    }

    fn matches_binary_name(&self, pid: u32, expected_name: &str) -> bool {
        let exe_link = format!("/proc/{pid}/exe");
        if let Ok(target) = fs::read_link(&exe_link) {
            if let Some(name) = target.file_name().and_then(|n| n.to_str()) {
                return name == expected_name
                    || name.strip_suffix(" (deleted)") == Some(expected_name);
            }
        }
        let comm_path = format!("/proc/{pid}/comm");
        fs::read_to_string(comm_path)
            .ok()
            .is_some_and(|comm| Path::new(comm.trim()) == Path::new(expected_name))
    }

    fn terminate_process(&self, pid: u32) -> Result<(), HelperError> {
        let Ok(raw_pid) = i32::try_from(pid) else {
            return Ok(());
        };
        let Some(pid_obj) = Pid::from_raw(raw_pid) else {
            return Ok(());
        };
        match kill_process(pid_obj, Signal::TERM) {
            Ok(()) => Ok(()),
            Err(rustix::io::Errno::SRCH) => Ok(()),
            Err(err) => Err(HelperError::Core(format!(
                "failed to terminate pid {pid}: {err}"
            ))),
        }
    }
}
