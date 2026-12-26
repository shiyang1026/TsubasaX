#![cfg_attr(
    all(target_os = "windows", not(debug_assertions)),
    windows_subsystem = "windows"
)]

use std::path::PathBuf;
use std::process::ExitCode;

use tsubasax_ipc::Endpoint;
use tsubasax_logging::FileRotationConfig;
use tsubasax_windows_ui::app::run_shell_with_options;
use tsubasax_windows_ui::model::ThemePreference;
use tsubasax_windows_ui::setup_engine::{InPlaceUpdateOptions, WizardMode};
use tsubasax_windows_ui::storage::AppPaths;

#[allow(clippy::struct_excessive_bools)]
struct CliArgs {
    endpoint: Endpoint,
    minimized: bool,
    wizard_mode: Option<WizardMode>,
    apply_update: bool,
    new_version: Option<String>,
    wait_pid: Option<u32>,
    open_url: Option<String>,
    payload_dir: Option<PathBuf>,
    install_dir: Option<PathBuf>,
    sandbox: bool,
    cleanup_self: bool,
    theme: ThemePreference,
    theme_raw: Option<String>,
    help: bool,
}

fn parse_args(args: impl Iterator<Item = String>) -> Result<CliArgs, String> {
    let mut cli = CliArgs {
        endpoint: Endpoint::default_local(),
        minimized: false,
        wizard_mode: None,
        apply_update: false,
        new_version: None,
        wait_pid: None,
        open_url: None,
        payload_dir: None,
        install_dir: None,
        sandbox: false,
        cleanup_self: false,
        theme: ThemePreference::System,
        theme_raw: None,
        help: false,
    };
    let mut iter = args;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                cli.help = true;
                return Ok(cli);
            }
            "--minimized" => cli.minimized = true,
            "--install-wizard" => cli.wizard_mode = Some(WizardMode::Install),
            "--uninstall-wizard" => cli.wizard_mode = Some(WizardMode::Uninstall),
            "--apply-update" => cli.apply_update = true,
            "--sandbox" => cli.sandbox = true,
            "--cleanup-self" => cli.cleanup_self = true,
            "--wait-pid" => {
                let Some(raw) = iter.next() else {
                    return Err("--wait-pid requires a numeric PID".to_string());
                };
                let pid = raw
                    .parse::<u32>()
                    .map_err(|_| format!("invalid --wait-pid value: {raw}"))?;
                cli.wait_pid = Some(pid);
            }
            "--new-version" => {
                let Some(raw) = iter.next() else {
                    return Err("--new-version requires a value".to_string());
                };
                cli.new_version = Some(raw);
            }
            "--open-url" => {
                let Some(raw) = iter.next() else {
                    return Err("--open-url requires a URL".to_string());
                };
                cli.open_url = Some(raw);
            }
            "--endpoint" => {
                let Some(raw) = iter.next() else {
                    return Err("--endpoint requires a value".to_string());
                };
                cli.endpoint = Endpoint::from_raw(&raw).map_err(|err| err.to_string())?;
            }
            "--payload-dir" => {
                let Some(raw) = iter.next() else {
                    return Err("--payload-dir requires a value".to_string());
                };
                cli.payload_dir = Some(PathBuf::from(raw));
            }
            "--install-dir" => {
                let Some(raw) = iter.next() else {
                    return Err("--install-dir requires a value".to_string());
                };
                cli.install_dir = Some(PathBuf::from(raw));
            }
            "--theme" => {
                let Some(raw) = iter.next() else {
                    return Err("--theme requires auto|light|dark".to_string());
                };
                cli.theme = match raw.to_ascii_lowercase().as_str() {
                    "auto" | "system" => ThemePreference::System,
                    "light" => ThemePreference::Light,
                    "dark" => ThemePreference::Dark,
                    _ => return Err("--theme must be auto, light, or dark".to_string()),
                };
                cli.theme_raw = Some(raw);
            }
            other if other.starts_with("tsubasa://") || other.starts_with("tsubasax://") => {
                cli.open_url = Some(other.to_string());
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(cli)
}

fn run_apply_update_cli(cli: &CliArgs) -> ExitCode {
    let Some(payload_dir) = cli.payload_dir.clone() else {
        eprintln!("--apply-update requires --payload-dir");
        return ExitCode::from(2);
    };
    let Some(target_dir) = cli.install_dir.clone() else {
        eprintln!("--apply-update requires --install-dir");
        return ExitCode::from(2);
    };
    let opts = InPlaceUpdateOptions {
        payload_dir,
        target_dir,
        new_version: cli.new_version.clone(),
        wait_pid: cli.wait_pid,
        relaunch: !cli.sandbox,
        sandbox_mode: cli.sandbox,
    };
    let result = tsubasax_windows_ui::setup_engine::run_in_place_update(&opts, |_| {});
    #[cfg(target_os = "windows")]
    if cli.cleanup_self {
        tsubasax_windows_ui::setup_engine::schedule_temp_self_delete();
    }
    match result {
        Ok(_) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("{}", err.format_report());
            ExitCode::FAILURE
        }
    }
}

#[allow(clippy::too_many_lines)]
fn main() -> ExitCode {
    let cli = match parse_args(std::env::args().skip(1)) {
        Ok(cli) => cli,
        Err(err) => {
            eprintln!("argument error: {err}");
            return ExitCode::from(2);
        }
    };

    if cli.help {
        println!(
            "Usage: tsubasax-windows-ui [--endpoint <path|pipe>] [--minimized] [--open-url <tsubasa://|tsubasax://>] [--apply-update --payload-dir <dir> --install-dir <dir> [--wait-pid <pid>]] [--install-wizard | --uninstall-wizard] [--sandbox] [--theme auto|light|dark]"
        );
        return ExitCode::SUCCESS;
    }

    if cli.apply_update {
        return run_apply_update_cli(&cli);
    }

    #[cfg(target_os = "windows")]
    if let Some(ref url) = cli.open_url
        && tsubasax_windows_ui::platform_win::try_forward_deep_link(url)
    {
        return ExitCode::SUCCESS;
    }

    if let Some(mode) = cli.wizard_mode {
        #[cfg(target_os = "windows")]
        {
            if mode == WizardMode::Uninstall
                && !cli.cleanup_self
                && let Some(dir) = cli
                    .install_dir
                    .clone()
                    .or_else(tsubasax_windows_ui::setup_engine::read_registered_install_location)
                    .or_else(|| {
                        Some(tsubasax_windows_ui::setup_engine::default_per_user_install_dir())
                    })
                && matches!(
                    tsubasax_windows_ui::setup_engine::relaunch_uninstaller_from_temp_if_needed(
                        &dir,
                        cli.sandbox,
                        cli.theme_raw.as_deref(),
                    ),
                    Ok(true)
                )
            {
                return ExitCode::SUCCESS;
            }
            let _ = cli.theme_raw;
            tsubasax_windows_ui::app::run_setup_wizard(
                tsubasax_windows_ui::ui::setup_wizard::SetupWizardLaunchConfig {
                    mode,
                    payload_dir: cli.payload_dir,
                    install_dir: cli.install_dir,
                    sandbox_mode: cli.sandbox,
                    cleanup_self: cli.cleanup_self,
                    theme: cli.theme,
                },
            );
            return ExitCode::SUCCESS;
        }
        #[cfg(not(target_os = "windows"))]
        {
            let _ = (
                mode,
                cli.payload_dir,
                cli.install_dir,
                cli.sandbox,
                cli.cleanup_self,
                cli.theme,
                cli.theme_raw,
            );
            eprintln!("setup/uninstall wizard is only available on Windows");
            return ExitCode::FAILURE;
        }
    }

    let file_rotation = AppPaths::resolve_default().ok().and_then(|paths| {
        paths.ensure_dirs().ok()?;
        Some(FileRotationConfig {
            directory: paths.log_dir,
            file_prefix: "tsubasax-windows-ui.log".to_string(),
        })
    });

    let log_cfg = tsubasax_logging::Config {
        component: "tsubasax-windows-ui".to_string(),
        file_rotation,
        ..tsubasax_logging::Config::default()
    };
    let _log_guard = match tsubasax_logging::init(&log_cfg) {
        Ok(guard) => guard,
        Err(err) => {
            eprintln!("failed to initialize tsubasax-logging: {err}");
            return ExitCode::FAILURE;
        }
    };

    tracing::info!(
        event = "ui_shell_starting",
        endpoint = %cli.endpoint,
        minimized = cli.minimized,
        has_open_url = cli.open_url.is_some(),
        "starting tsubasax-windows-ui gpui-kit shell"
    );
    run_shell_with_options(&cli.endpoint, cli.minimized, cli.open_url);
    ExitCode::SUCCESS
}
