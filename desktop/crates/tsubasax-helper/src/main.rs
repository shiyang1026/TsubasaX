use std::path::PathBuf;
use std::process::ExitCode;
use std::str::FromStr;
use std::time::Duration;

use tokio::sync::mpsc;
use tsubasax_helper::{
    HelperConfig, HelperRuntime, HostEvent, PathPolicy, RuntimeConfig, UiCrashPolicy,
    default_core_binary_path, default_state_dir, run_server_with_host_events,
};
use tsubasax_ipc::Endpoint;
use tsubasax_logging::LogFormat;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RunMode {
    Foreground,
    Service,
    #[cfg(windows)]
    InstallService,
    #[cfg(windows)]
    UninstallService,
    Help,
}

#[derive(Debug)]
struct CliOptions {
    endpoint: Endpoint,
    endpoint_explicit: bool,
    core_binary: PathBuf,
    state_dir: PathBuf,
    allowed_roots: Vec<PathBuf>,
    ui_crash_policy: UiCrashPolicy,
    mode: RunMode,
    #[cfg(windows)]
    additional_user_sids: Vec<String>,
    #[cfg(unix)]
    additional_allowed_uids: Vec<u32>,
    #[cfg(target_os = "macos")]
    macos_peer_requirement: Option<String>,
    #[cfg(target_os = "macos")]
    macos_core_requirement: Option<String>,
    #[cfg(target_os = "macos")]
    macos_allowed_bundle_dir: Option<PathBuf>,
    log_format: LogFormat,
    log_filter: String,
}

#[allow(clippy::too_many_lines)]
fn parse_args(args: impl Iterator<Item = String>) -> Result<CliOptions, String> {
    let mut endpoint = Endpoint::default_local();
    let mut endpoint_explicit = false;
    let mut core_binary = default_core_binary_path();
    let mut state_dir = default_state_dir();
    let mut allowed_roots = Vec::new();
    let mut ui_crash_policy = UiCrashPolicy::default();
    let mut mode = RunMode::Foreground;
    #[cfg(windows)]
    let mut additional_user_sids = Vec::new();
    #[cfg(unix)]
    let mut additional_allowed_uids = Vec::new();
    #[cfg(target_os = "macos")]
    let mut macos_peer_requirement = None;
    #[cfg(target_os = "macos")]
    let mut macos_core_requirement = None;
    #[cfg(target_os = "macos")]
    let mut macos_allowed_bundle_dir = None;
    let mut log_format = LogFormat::Auto;
    let mut log_filter = std::env::var("RUST_LOG").unwrap_or_else(|_| "info".to_string());

    let mut iter = args;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                mode = RunMode::Help;
                break;
            }
            "--endpoint" => {
                let raw = next_value(&mut iter, "--endpoint")?;
                endpoint = Endpoint::from_raw(&raw).map_err(|err| err.to_string())?;
                endpoint_explicit = true;
            }
            "--core-binary" => {
                let raw = next_value(&mut iter, "--core-binary")?;
                core_binary = PathBuf::from(raw);
            }
            "--state-dir" => {
                let raw = next_value(&mut iter, "--state-dir")?;
                state_dir = PathBuf::from(raw);
            }
            "--allowed-root" => {
                let raw = next_value(&mut iter, "--allowed-root")?;
                allowed_roots.push(PathBuf::from(raw));
            }
            "--ui-crash-policy" => {
                let raw = next_value(&mut iter, "--ui-crash-policy")?;
                ui_crash_policy = parse_ui_crash_policy(&raw)?;
            }
            "--service" => {
                mode = RunMode::Service;
            }
            #[cfg(windows)]
            "--install-service" => {
                mode = RunMode::InstallService;
            }
            #[cfg(windows)]
            "--uninstall-service" => {
                mode = RunMode::UninstallService;
            }
            #[cfg(windows)]
            "--allow-user-sid" => {
                additional_user_sids.push(next_value(&mut iter, "--allow-user-sid")?);
            }
            #[cfg(unix)]
            "--allow-uid" => {
                let raw = next_value(&mut iter, "--allow-uid")?;
                let uid = raw
                    .parse::<u32>()
                    .map_err(|_| format!("invalid --allow-uid value: {raw}"))?;
                additional_allowed_uids.push(uid);
            }
            #[cfg(target_os = "macos")]
            "--macos-peer-requirement" => {
                let raw = next_value(&mut iter, "--macos-peer-requirement")?;
                if !raw.trim().is_empty() {
                    macos_peer_requirement = Some(raw);
                }
            }
            #[cfg(target_os = "macos")]
            "--macos-core-requirement" => {
                let raw = next_value(&mut iter, "--macos-core-requirement")?;
                if !raw.trim().is_empty() {
                    macos_core_requirement = Some(raw);
                }
            }
            #[cfg(target_os = "macos")]
            "--macos-allowed-bundle-dir" => {
                let raw = next_value(&mut iter, "--macos-allowed-bundle-dir")?;
                let trimmed = raw.trim();
                let candidate = PathBuf::from(trimmed);
                if trimmed.is_empty()
                    || !candidate.is_absolute()
                    || !tsubasax_helper::is_macos_app_bundle_macos_dir(&candidate)
                {
                    return Err(format!(
                        "invalid --macos-allowed-bundle-dir '{raw}': must be an absolute *.app/Contents/MacOS path"
                    ));
                }
                macos_allowed_bundle_dir = Some(candidate);
            }
            "--log-format" => {
                let raw = next_value(&mut iter, "--log-format")?;
                log_format = LogFormat::from_str(&raw).map_err(|err| err.to_string())?;
            }
            "--log-level" => {
                log_filter = next_value(&mut iter, "--log-level")?;
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }

    Ok(CliOptions {
        endpoint,
        endpoint_explicit,
        core_binary,
        state_dir,
        allowed_roots,
        ui_crash_policy,
        mode,
        #[cfg(windows)]
        additional_user_sids,
        #[cfg(unix)]
        additional_allowed_uids,
        #[cfg(target_os = "macos")]
        macos_peer_requirement,
        #[cfg(target_os = "macos")]
        macos_core_requirement,
        #[cfg(target_os = "macos")]
        macos_allowed_bundle_dir,
        log_format,
        log_filter,
    })
}

fn next_value(iter: &mut impl Iterator<Item = String>, flag: &str) -> Result<String, String> {
    iter.next()
        .ok_or_else(|| format!("{flag} requires a value"))
}

fn parse_ui_crash_policy(raw: &str) -> Result<UiCrashPolicy, String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed == "keep" || trimmed == "keep-alive" {
        return Ok(UiCrashPolicy::KeepCoreAlive);
    }
    if let Some(secs_raw) = trimmed.strip_prefix("rollback:") {
        let secs = secs_raw
            .parse::<u64>()
            .map_err(|_| format!("invalid --ui-crash-policy duration: {raw}"))?;
        return Ok(UiCrashPolicy::RollbackAfterGrace(Duration::from_secs(secs)));
    }
    if trimmed == "rollback" {
        return Ok(UiCrashPolicy::default());
    }
    Err(format!(
        "unsupported --ui-crash-policy '{raw}'; expected 'rollback', 'rollback:<secs>', or 'keep'"
    ))
}

#[cfg(windows)]
fn format_ui_crash_policy(policy: UiCrashPolicy) -> String {
    match policy {
        UiCrashPolicy::KeepCoreAlive => "keep".to_string(),
        UiCrashPolicy::RollbackAfterGrace(dur) => format!("rollback:{}", dur.as_secs()),
    }
}

fn build_configs(cli: &CliOptions) -> (HelperConfig, RuntimeConfig) {
    let is_service = cli.mode == RunMode::Service;
    let endpoint = {
        #[cfg(target_os = "macos")]
        {
            if is_service && !cli.endpoint_explicit {
                Endpoint::default_macos_daemon()
            } else {
                cli.endpoint.clone()
            }
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = cli.endpoint_explicit;
            cli.endpoint.clone()
        }
    };
    let helper_cfg = HelperConfig {
        endpoint,
        service_mode: is_service,
        #[cfg(windows)]
        additional_user_sids: cli.additional_user_sids.clone(),
        #[cfg(unix)]
        additional_allowed_uids: cli.additional_allowed_uids.clone(),
        #[cfg(target_os = "macos")]
        macos_peer_requirement: cli.macos_peer_requirement.clone(),
        #[cfg(target_os = "macos")]
        macos_allowed_bundle_dir: cli.macos_allowed_bundle_dir.clone(),
        ..HelperConfig::default()
    };

    let mut allowed_roots = cli.allowed_roots.clone();
    if is_service && allowed_roots.is_empty() {
        // Privileged service mode must never leave path roots unconstrained.
        allowed_roots.push(cli.state_dir.clone());
    }
    let path_policy = if is_service {
        let policy = PathPolicy::strict_with_allowed_roots(allowed_roots);
        #[cfg(target_os = "macos")]
        {
            policy.with_macos_peer_app_dirs(true)
        }
        #[cfg(not(target_os = "macos"))]
        {
            policy
        }
    } else {
        PathPolicy::with_allowed_roots(allowed_roots)
    };

    let runtime_cfg = RuntimeConfig {
        core_binary_path: cli.core_binary.clone(),
        state_dir: cli.state_dir.clone(),
        path_policy,
        ui_crash_policy: cli.ui_crash_policy,
        ..RuntimeConfig::default()
    };
    (helper_cfg, runtime_cfg)
}

fn run_foreground(
    helper_cfg: HelperConfig,
    runtime_cfg: RuntimeConfig,
    #[cfg(target_os = "macos")] macos_core_requirement: Option<String>,
) -> ExitCode {
    let Ok(rt) = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    else {
        eprintln!("failed to build tokio runtime");
        return ExitCode::FAILURE;
    };

    rt.block_on(async move {
        let (events_tx, events_rx) = mpsc::unbounded_channel::<HostEvent>();
        #[cfg(unix)]
        tsubasax_helper::service_host::unix::spawn_unix_signal_bridge(events_tx);
        #[cfg(windows)]
        tokio::spawn(async move {
            let _ = tokio::signal::ctrl_c().await;
            let _ = events_tx.send(HostEvent::Stop);
        });

        #[cfg(target_os = "macos")]
        let runtime = if let Some(req) = macos_core_requirement {
            HelperRuntime::new_with_binary_verifier(
                runtime_cfg,
                std::sync::Arc::new(tsubasax_helper::MacosCodeSignBinaryVerifier::new(req)),
            )
        } else {
            HelperRuntime::new(runtime_cfg)
        };
        #[cfg(not(target_os = "macos"))]
        let runtime = HelperRuntime::new(runtime_cfg);
        match run_server_with_host_events(helper_cfg, runtime, events_rx, None).await {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                tracing::error!(
                    event = "helper_fatal_error",
                    err = %err,
                    "tsubasax-helper terminated with error"
                );
                ExitCode::FAILURE
            }
        }
    })
}

#[cfg(windows)]
fn run_windows_install_service(cli: &CliOptions) -> ExitCode {
    let Ok(exe) = std::env::current_exe() else {
        eprintln!("failed to resolve current tsubasax-helper executable path");
        return ExitCode::FAILURE;
    };
    let mut args = vec![
        std::ffi::OsString::from("--endpoint"),
        std::ffi::OsString::from(cli.endpoint.to_string()),
        std::ffi::OsString::from("--state-dir"),
        cli.state_dir.as_os_str().to_os_string(),
        std::ffi::OsString::from("--core-binary"),
        cli.core_binary.as_os_str().to_os_string(),
        std::ffi::OsString::from("--ui-crash-policy"),
        std::ffi::OsString::from(format_ui_crash_policy(cli.ui_crash_policy)),
        std::ffi::OsString::from("--log-level"),
        std::ffi::OsString::from(&cli.log_filter),
    ];
    for root in &cli.allowed_roots {
        args.push(std::ffi::OsString::from("--allowed-root"));
        args.push(root.as_os_str().to_os_string());
    }
    for sid in &cli.additional_user_sids {
        args.push(std::ffi::OsString::from("--allow-user-sid"));
        args.push(std::ffi::OsString::from(sid));
    }
    match tsubasax_helper::service_host::windows::install_service(&exe, &args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("install service failed: {err}");
            ExitCode::FAILURE
        }
    }
}

fn main() -> ExitCode {
    let cli = match parse_args(std::env::args().skip(1)) {
        Ok(cli) => cli,
        Err(err) => {
            eprintln!("argument error: {err}");
            return ExitCode::from(2);
        }
    };

    if cli.mode == RunMode::Help {
        #[cfg(target_os = "macos")]
        println!(
            "Usage: tsubasax-helper [--endpoint <path|pipe>] [--core-binary <path>] [--state-dir <dir>] [--allowed-root <dir>] [--ui-crash-policy rollback[:secs]|keep] [--service] [--macos-peer-requirement <req>] [--macos-core-requirement <req>] [--macos-allowed-bundle-dir <*.app/Contents/MacOS>] [--log-format auto|json|pretty] [--log-level <filter>]"
        );
        #[cfg(not(target_os = "macos"))]
        println!(
            "Usage: tsubasax-helper [--endpoint <path|pipe>] [--core-binary <path>] [--state-dir <dir>] [--allowed-root <dir>] [--ui-crash-policy rollback[:secs]|keep] [--service] [--log-format auto|json|pretty] [--log-level <filter>]"
        );
        return ExitCode::SUCCESS;
    }

    let log_cfg = tsubasax_logging::Config {
        component: "tsubasax-helper".to_string(),
        format: if cli.mode == RunMode::Service {
            LogFormat::Json
        } else {
            cli.log_format
        },
        filter: cli.log_filter.clone(),
        ..tsubasax_logging::Config::default()
    };
    let _log_guard = match tsubasax_logging::init(&log_cfg) {
        Ok(guard) => guard,
        Err(err) => {
            eprintln!("failed to initialize tsubasax-logging: {err}");
            return ExitCode::FAILURE;
        }
    };

    #[cfg(windows)]
    if cli.mode == RunMode::InstallService {
        return run_windows_install_service(&cli);
    }

    #[cfg(windows)]
    if cli.mode == RunMode::UninstallService {
        return match tsubasax_helper::service_host::windows::uninstall_service() {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("uninstall service failed: {err}");
                ExitCode::FAILURE
            }
        };
    }

    let (helper_cfg, runtime_cfg) = build_configs(&cli);

    #[cfg(windows)]
    if cli.mode == RunMode::Service {
        let result = tsubasax_helper::service_host::windows::run_as_windows_service(
            move |events_rx, ready_tx| {
                let rt = tokio::runtime::Builder::new_multi_thread()
                    .enable_all()
                    .build()
                    .map_err(|err| {
                        tsubasax_helper::HelperError::ServiceHost(format!(
                            "failed to build service tokio runtime: {err}"
                        ))
                    })?;
                rt.block_on(async move {
                    let runtime = HelperRuntime::new(runtime_cfg);
                    run_server_with_host_events(helper_cfg, runtime, events_rx, Some(ready_tx))
                        .await
                        .map_err(|err| tsubasax_helper::HelperError::ServiceHost(err.to_string()))
                })
            },
        );
        return match result {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                tracing::error!(
                    event = "windows_service_dispatch_failed",
                    err = %err,
                    "failed to run tsubasax-helper as Windows service"
                );
                ExitCode::FAILURE
            }
        };
    }

    #[cfg(target_os = "macos")]
    {
        run_foreground(helper_cfg, runtime_cfg, cli.macos_core_requirement)
    }
    #[cfg(not(target_os = "macos"))]
    {
        run_foreground(helper_cfg, runtime_cfg)
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    fn to_args<'a>(raw: &'a [&'a str]) -> impl Iterator<Item = String> + 'a {
        raw.iter().map(|s| (*s).to_string())
    }

    #[test]
    fn parse_args_accepts_valid_macos_allowed_bundle_dir_and_wires_config() {
        let Ok(cli) = parse_args(to_args(&[
            "--service",
            "--endpoint",
            "/var/run/tsubasax/tsubasax-helper.sock",
            "--core-binary",
            "/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.core",
            "--state-dir",
            "/Library/Application Support/TsubasaX/state",
            "--macos-allowed-bundle-dir",
            "/Applications/TsubasaX.app/Contents/MacOS",
        ])) else {
            panic!("expected valid --macos-allowed-bundle-dir CLI args to parse");
        };
        assert_eq!(
            cli.macos_allowed_bundle_dir,
            Some(PathBuf::from("/Applications/TsubasaX.app/Contents/MacOS"))
        );
        let (helper_cfg, runtime_cfg) = build_configs(&cli);
        assert!(helper_cfg.service_mode);
        assert_eq!(
            helper_cfg.macos_allowed_bundle_dir,
            Some(PathBuf::from("/Applications/TsubasaX.app/Contents/MacOS"))
        );
        assert_eq!(
            runtime_cfg.core_binary_path,
            PathBuf::from("/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.core")
        );

        let Ok(trailing) = parse_args(to_args(&[
            "--macos-allowed-bundle-dir",
            "/Applications/TsubasaX.app/Contents/MacOS/",
        ])) else {
            panic!("expected trailing slash bundle dir to parse");
        };
        assert_eq!(
            trailing.macos_allowed_bundle_dir,
            Some(PathBuf::from("/Applications/TsubasaX.app/Contents/MacOS/"))
        );
    }

    #[test]
    fn parse_args_rejects_invalid_macos_allowed_bundle_dir_fail_closed() {
        for bad in [
            "",
            "   ",
            "TsubasaX.app/Contents/MacOS",
            "/Library/PrivilegedHelperTools",
            "/Applications/TsubasaX.app/Contents",
            "/Applications/TsubasaX/Contents/MacOS",
            "/tmp/evil",
        ] {
            let res = parse_args(to_args(&["--macos-allowed-bundle-dir", bad]));
            assert!(
                res.is_err(),
                "expected invalid --macos-allowed-bundle-dir '{bad}' to be rejected"
            );
        }
        assert!(parse_args(to_args(&["--macos-allowed-bundle-dir"])).is_err());
    }
}
