use std::process::ExitCode;

use oro_ipc::Endpoint;
use oro_windows_ui::run_shell;

fn parse_endpoint(args: impl Iterator<Item = String>) -> Result<Option<Endpoint>, String> {
    let mut endpoint = Endpoint::default_local();
    let mut iter = args;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "-h" | "--help" => return Ok(None),
            "--endpoint" => {
                let Some(raw) = iter.next() else {
                    return Err("--endpoint requires a value".to_string());
                };
                endpoint = Endpoint::from_raw(&raw).map_err(|err| err.to_string())?;
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(Some(endpoint))
}

fn main() -> ExitCode {
    let endpoint = match parse_endpoint(std::env::args().skip(1)) {
        Ok(Some(endpoint)) => endpoint,
        Ok(None) => {
            println!("Usage: oro-windows-ui [--endpoint <path|pipe>]");
            return ExitCode::SUCCESS;
        }
        Err(err) => {
            eprintln!("argument error: {err}");
            return ExitCode::from(2);
        }
    };

    let log_cfg = oro_logging::Config {
        component: "oro-windows-ui".to_string(),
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
        endpoint = %endpoint,
        "starting oro-windows-ui gpui-kit shell"
    );
    run_shell(&endpoint);
    ExitCode::SUCCESS
}
