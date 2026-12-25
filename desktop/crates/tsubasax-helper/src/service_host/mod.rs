#[cfg(unix)]
pub mod unix;
#[cfg(windows)]
pub mod windows;

pub const SERVICE_NAME: &str = "TsubasaXHelper";
pub const SERVICE_DISPLAY_NAME: &str = "TsubasaX Privileged Helper Service";
pub const SERVICE_DESCRIPTION: &str =
    "Manages tsubasax-core lifecycle, TUN/system proxy takeover, and crash-safe network recovery.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostEvent {
    Stop,
    Preshutdown,
    PowerSuspend,
    PowerResume,
    SessionChange,
}
