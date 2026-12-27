pub mod app;
pub mod connections_group;
pub mod control_api;
pub mod core_ssot;
pub mod diagnostics;
pub mod i18n;
pub mod ipc_bridge;
pub mod model;
pub mod presentation;
pub mod profile_gen;
pub mod qr;
pub mod region_flag;
pub mod runtime;
pub mod service_probe;
pub mod setup_engine;
pub mod storage;
pub mod tsubasa_uri;
pub mod updater;
pub mod windivert;

#[cfg(target_os = "windows")]
pub mod platform_win;
#[cfg(target_os = "windows")]
pub mod ui;

pub use app::{TsubasaXShellView, run_shell};
pub use ipc_bridge::{HelperBridge, UiConnectionState, format_status_summary};
