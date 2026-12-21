use std::process::Command;

use rustix::process::{Pid, Signal, kill_process, test_kill_process};

use crate::error::HelperError;
use crate::platform::ProcessInspector;

#[derive(Debug, Default)]
pub struct MacosProcessInspector;

impl ProcessInspector for MacosProcessInspector {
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
        let Ok(output) = Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "comm="])
            .output()
        else {
            return false;
        };
        if !output.status.success() {
            return false;
        }
        let comm = String::from_utf8_lossy(&output.stdout);
        let trimmed = comm.trim();
        std::path::Path::new(trimmed)
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name == expected_name)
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
