#![cfg_attr(
    all(target_os = "windows", not(debug_assertions)),
    windows_subsystem = "windows"
)]

use std::path::PathBuf;
use std::process::ExitCode;

use oro_ipc::Endpoint;
use oro_logging::FileRotationConfig;
use oro_windows_ui::app::run_shell_with_options;
use oro_windows_ui::model::ThemePreference;
use oro_windows_ui::setup_engine::WizardMode;
use oro_windows_ui::storage::AppPaths;

#[allow(clippy::struct_excessive_bools)]
struct CliArgs {
    endpoint: Endpoint,
    minimized: bool,
    wizard_mode: Option<WizardMode>,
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
            "--sandbox" => cli.sandbox = true,
            "--cleanup-self" => cli.cleanup_self = true,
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
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(cli)
}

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
            "Usage: oro-windows-ui [--endpoint <path|pipe>] [--minimized] [--install-wizard | --uninstall-wizard] [--payload-dir <dir>] [--install-dir <dir>] [--sandbox] [--theme auto|light|dark]"
        );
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
                    .or_else(oro_windows_ui::setup_engine::read_registered_install_location)
                    .or_else(|| Some(oro_windows_ui::setup_engine::default_per_user_install_dir()))
                && matches!(
                    oro_windows_ui::setup_engine::relaunch_uninstaller_from_temp_if_needed(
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
            oro_windows_ui::app::run_setup_wizard(
                oro_windows_ui::ui::setup_wizard::SetupWizardLaunchConfig {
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
            file_prefix: "oro-windows-ui.log".to_string(),
        })
    });

    let log_cfg = oro_logging::Config {
        component: "oro-windows-ui".to_string(),
        file_rotation,
        ..oro_logging::Config::default()
    };
    let _log_guard = match oro_logging::init(&log_cfg) {
        Ok(guard) => guard,
        Err(err) => {
            eprintln!("failed to initialize oro-logging: {err}");
            return ExitCode::FAILURE;
        }
    };

    tracing::info!(
        event = "ui_shell_starting",
        endpoint = %cli.endpoint,
        minimized = cli.minimized,
        "starting oro-windows-ui gpui-kit shell"
    );
    run_shell_with_options(&cli.endpoint, cli.minimized);
    ExitCode::SUCCESS
}
