use std::process::ExitCode;
use std::str::FromStr;
use std::sync::Arc;

use oro_helper::{HelperConfig, HelperRuntime, run_server};
use oro_ipc::Endpoint;
use oro_logging::LogFormat;
use tokio::sync::watch;

struct CliOptions {
    endpoint: Endpoint,
    log_format: LogFormat,
    log_filter: String,
    show_help: bool,
}

fn parse_args(args: impl Iterator<Item = String>) -> Result<CliOptions, String> {
    let mut endpoint = Endpoint::default_local();
    let mut log_format = LogFormat::Auto;
    let mut log_filter = std::env::var("RUST_LOG").unwrap_or_else(|_| "info".to_string());
    let mut show_help = false;

    let mut iter = args;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                show_help = true;
                break;
            }
            "--endpoint" => {
                let Some(raw) = iter.next() else {
                    return Err("--endpoint requires a value".to_string());
                };
                endpoint = Endpoint::from_raw(&raw).map_err(|err| err.to_string())?;
            }
            "--log-format" => {
                let Some(raw) = iter.next() else {
                    return Err("--log-format requires a value".to_string());
                };
                log_format = LogFormat::from_str(&raw).map_err(|err| err.to_string())?;
            }
            "--log-level" => {
                let Some(raw) = iter.next() else {
                    return Err("--log-level requires a value".to_string());
                };
                log_filter = raw;
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }

    Ok(CliOptions {
        endpoint,
        log_format,
        log_filter,
        show_help,
    })
}

async fn wait_for_termination_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};

        if let Ok(mut sigterm) = signal(SignalKind::terminate()) {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = sigterm.recv() => {}
            }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}

#[tokio::main]
async fn main() -> ExitCode {
    let cli = match parse_args(std::env::args().skip(1)) {
        Ok(cli) => cli,
        Err(err) => {
            eprintln!("argument error: {err}");
            return ExitCode::from(2);
        }
    };

    if cli.show_help {
        println!(
            "Usage: oro-helper [--endpoint <path|pipe>] [--log-format auto|json|pretty] [--log-level <filter>]"
        );
        return ExitCode::SUCCESS;
    }

    let log_cfg = oro_logging::Config {
        component: "oro-helper".to_string(),
        format: cli.log_format,
        filter: cli.log_filter,
        ..oro_logging::Config::default()
    };
    let _log_guard = match oro_logging::init(&log_cfg) {
        Ok(guard) => guard,
        Err(err) => {
            eprintln!("failed to initialize oro-logging: {err}");
            return ExitCode::FAILURE;
        }
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        wait_for_termination_signal().await;
        let _ = shutdown_tx.send(true);
    });

    let config = HelperConfig {
        endpoint: cli.endpoint,
        ..HelperConfig::default()
    };
    let runtime = Arc::new(HelperRuntime::new());

    match run_server(config, runtime, shutdown_rx).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            tracing::error!(
                event = "helper_fatal_error",
                err = %err,
                "oro-helper terminated with error"
            );
            ExitCode::FAILURE
        }
    }
}
