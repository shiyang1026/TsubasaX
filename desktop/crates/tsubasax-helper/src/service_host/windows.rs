use std::ffi::OsString;
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use tokio::sync::{mpsc, oneshot};
use windows_service::service::{
    PowerEventParam, ServiceAccess, ServiceAction, ServiceActionType, ServiceControl,
    ServiceControlAccept, ServiceErrorControl, ServiceExitCode, ServiceFailureActions,
    ServiceFailureResetPeriod, ServiceInfo, ServiceStartType, ServiceState, ServiceStatus,
    ServiceType,
};
use windows_service::service_control_handler::{self, ServiceControlHandlerResult};
use windows_service::service_manager::{ServiceManager, ServiceManagerAccess};
use windows_service::{define_windows_service, service_dispatcher};

use crate::error::HelperError;
use crate::service_host::{HostEvent, SERVICE_DESCRIPTION, SERVICE_DISPLAY_NAME, SERVICE_NAME};

type ServiceRunner = Box<
    dyn FnOnce(mpsc::UnboundedReceiver<HostEvent>, oneshot::Sender<()>) -> Result<(), HelperError>
        + Send,
>;

static PENDING_RUNNER: OnceLock<Mutex<Option<ServiceRunner>>> = OnceLock::new();

define_windows_service!(ffi_service_main, service_main);

pub fn run_as_windows_service<F>(runner: F) -> Result<(), HelperError>
where
    F: FnOnce(mpsc::UnboundedReceiver<HostEvent>, oneshot::Sender<()>) -> Result<(), HelperError>
        + Send
        + 'static,
{
    let slot = PENDING_RUNNER.get_or_init(|| Mutex::new(None));
    {
        let mut guard = slot.lock().map_err(|_| {
            HelperError::ServiceHost("windows service runner mutex poisoned".to_string())
        })?;
        *guard = Some(Box::new(runner));
    }

    service_dispatcher::start(SERVICE_NAME, ffi_service_main).map_err(|err| {
        HelperError::ServiceHost(format!("windows service dispatcher failed: {err}"))
    })
}

fn service_main(_arguments: Vec<OsString>) {
    if let Err(err) = execute_service_main() {
        tracing::error!(
            event = "windows_service_fatal",
            err = %err,
            "windows service exited with error"
        );
    }
}

fn handle_service_control(
    control: ServiceControl,
    events_tx: &mpsc::UnboundedSender<HostEvent>,
    status_slot: &OnceLock<service_control_handler::ServiceStatusHandle>,
) -> ServiceControlHandlerResult {
    match control {
        ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
        ServiceControl::Stop | ServiceControl::Shutdown => {
            if let Some(&handle) = status_slot.get() {
                let _ = set_status(
                    handle,
                    ServiceState::StopPending,
                    ServiceControlAccept::empty(),
                    Duration::from_secs(15),
                    0,
                );
            }
            let _ = events_tx.send(HostEvent::Stop);
            ServiceControlHandlerResult::NoError
        }
        ServiceControl::Preshutdown => {
            if let Some(&handle) = status_slot.get() {
                let _ = set_status(
                    handle,
                    ServiceState::StopPending,
                    ServiceControlAccept::empty(),
                    Duration::from_secs(20),
                    0,
                );
            }
            let _ = events_tx.send(HostEvent::Preshutdown);
            ServiceControlHandlerResult::NoError
        }
        ServiceControl::PowerEvent(param) => {
            match param {
                PowerEventParam::Suspend => {
                    let _ = events_tx.send(HostEvent::PowerSuspend);
                }
                PowerEventParam::ResumeAutomatic
                | PowerEventParam::ResumeSuspend
                | PowerEventParam::ResumeCritical => {
                    let _ = events_tx.send(HostEvent::PowerResume);
                }
                _ => {}
            }
            ServiceControlHandlerResult::NoError
        }
        ServiceControl::SessionChange(_) => {
            let _ = events_tx.send(HostEvent::SessionChange);
            ServiceControlHandlerResult::NoError
        }
        _ => ServiceControlHandlerResult::NotImplemented,
    }
}

fn execute_service_main() -> Result<(), HelperError> {
    let (events_tx, events_rx) = mpsc::unbounded_channel::<HostEvent>();
    let status_slot: std::sync::Arc<OnceLock<service_control_handler::ServiceStatusHandle>> =
        std::sync::Arc::new(OnceLock::new());
    let status_for_handler = std::sync::Arc::clone(&status_slot);

    let event_handler = move |control: ServiceControl| -> ServiceControlHandlerResult {
        handle_service_control(control, &events_tx, &status_for_handler)
    };

    let status_handle =
        service_control_handler::register(SERVICE_NAME, event_handler).map_err(|err| {
            HelperError::ServiceHost(format!("failed to register SCM control handler: {err}"))
        })?;
    let _ = status_slot.set(status_handle);

    set_status(
        status_handle,
        ServiceState::StartPending,
        ServiceControlAccept::empty(),
        Duration::from_secs(15),
        0,
    )?;

    let runner = PENDING_RUNNER
        .get()
        .and_then(|slot| slot.lock().ok().and_then(|mut guard| guard.take()))
        .ok_or_else(|| {
            HelperError::ServiceHost("windows service runner was not initialized".to_string())
        })?;

    let (ready_tx, ready_rx) = oneshot::channel::<()>();
    std::thread::spawn(move || {
        if ready_rx.blocking_recv().is_ok() {
            let _ = set_status(
                status_handle,
                ServiceState::Running,
                ServiceControlAccept::STOP
                    | ServiceControlAccept::PRESHUTDOWN
                    | ServiceControlAccept::SHUTDOWN
                    | ServiceControlAccept::POWER_EVENT
                    | ServiceControlAccept::SESSION_CHANGE,
                Duration::ZERO,
                0,
            );
        }
    });

    let run_result = runner(events_rx, ready_tx);

    let _ = set_status(
        status_handle,
        ServiceState::StopPending,
        ServiceControlAccept::empty(),
        Duration::from_secs(15),
        0,
    );

    let exit_code = u32::from(run_result.is_err());
    let _ = set_status(
        status_handle,
        ServiceState::Stopped,
        ServiceControlAccept::empty(),
        Duration::ZERO,
        exit_code,
    );

    run_result
}

fn set_status(
    handle: service_control_handler::ServiceStatusHandle,
    state: ServiceState,
    controls_accepted: ServiceControlAccept,
    wait_hint: Duration,
    exit_code: u32,
) -> Result<(), HelperError> {
    handle
        .set_service_status(ServiceStatus {
            service_type: ServiceType::OWN_PROCESS,
            current_state: state,
            controls_accepted,
            exit_code: ServiceExitCode::Win32(exit_code),
            checkpoint: 0,
            wait_hint,
            process_id: None,
        })
        .map_err(|err| HelperError::ServiceHost(format!("set_service_status failed: {err}")))
}

pub fn install_service(executable_path: &Path, extra_args: &[OsString]) -> Result<(), HelperError> {
    let manager = ServiceManager::local_computer(
        None::<&str>,
        ServiceManagerAccess::CONNECT | ServiceManagerAccess::CREATE_SERVICE,
    )
    .map_err(|err| HelperError::ServiceHost(format!("failed to open Windows SCM: {err}")))?;

    let mut launch_arguments = vec![OsString::from("--service")];
    launch_arguments.extend(extra_args.iter().cloned());

    let info = ServiceInfo {
        name: OsString::from(SERVICE_NAME),
        display_name: OsString::from(SERVICE_DISPLAY_NAME),
        service_type: ServiceType::OWN_PROCESS,
        start_type: ServiceStartType::AutoStart,
        error_control: ServiceErrorControl::Normal,
        executable_path: executable_path.to_path_buf(),
        launch_arguments,
        dependencies: Vec::new(),
        account_name: None,
        account_password: None,
    };

    let access = ServiceAccess::CHANGE_CONFIG
        | ServiceAccess::START
        | ServiceAccess::STOP
        | ServiceAccess::QUERY_STATUS;

    // Idempotent install: update existing service config on upgrade, otherwise create fresh.
    let service = if let Ok(existing) = manager.open_service(SERVICE_NAME, access) {
        if let Ok(status) = existing.query_status() {
            if status.current_state != ServiceState::Stopped {
                let _ = existing.stop();
                let _ = wait_for_service_state(
                    &existing,
                    ServiceState::Stopped,
                    Duration::from_secs(15),
                );
            }
        }
        existing
            .change_config(&info)
            .map_err(|err| HelperError::ServiceHost(format!("change_config failed: {err}")))?;
        existing
    } else {
        manager
            .create_service(&info, access)
            .map_err(|err| HelperError::ServiceHost(format!("create_service failed: {err}")))?
    };

    if let Err(err) = service.set_description(SERVICE_DESCRIPTION) {
        tracing::warn!(
            event = "windows_service_set_description_failed",
            err = %err,
            "failed to set Windows service description"
        );
    }
    service
        .update_failure_actions(ServiceFailureActions {
            reset_period: ServiceFailureResetPeriod::After(Duration::from_secs(300)),
            reboot_msg: None,
            command: None,
            actions: Some(vec![
                ServiceAction {
                    action_type: ServiceActionType::Restart,
                    delay: Duration::from_secs(3),
                },
                ServiceAction {
                    action_type: ServiceActionType::Restart,
                    delay: Duration::from_secs(10),
                },
                ServiceAction {
                    action_type: ServiceActionType::None,
                    delay: Duration::ZERO,
                },
            ]),
        })
        .map_err(|err| HelperError::ServiceHost(format!("update_failure_actions failed: {err}")))?;

    let needs_start = service
        .query_status()
        .map_or(true, |st| st.current_state != ServiceState::Running);
    if needs_start {
        service
            .start(&[] as &[&str])
            .map_err(|err| HelperError::ServiceHost(format!("start service failed: {err}")))?;
        wait_for_service_state(&service, ServiceState::Running, Duration::from_secs(15))?;
    }

    tracing::info!(
        event = "windows_service_installed",
        service = SERVICE_NAME,
        executable = %executable_path.display(),
        "installed and started tsubasax-helper Windows service"
    );
    Ok(())
}

pub fn uninstall_service() -> Result<(), HelperError> {
    let manager = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)
        .map_err(|err| HelperError::ServiceHost(format!("failed to open Windows SCM: {err}")))?;
    let service = manager
        .open_service(
            SERVICE_NAME,
            ServiceAccess::STOP | ServiceAccess::DELETE | ServiceAccess::QUERY_STATUS,
        )
        .map_err(|err| HelperError::ServiceHost(format!("open_service failed: {err}")))?;

    if let Ok(status) = service.query_status() {
        if status.current_state != ServiceState::Stopped {
            let _ = service.stop();
            // Wait for the service to finish stopping core and rolling back network before deletion.
            let _ =
                wait_for_service_state(&service, ServiceState::Stopped, Duration::from_secs(15));
        }
    }

    service
        .delete()
        .map_err(|err| HelperError::ServiceHost(format!("delete service failed: {err}")))?;

    tracing::info!(
        event = "windows_service_uninstalled",
        service = SERVICE_NAME,
        "uninstalled tsubasax-helper Windows service"
    );
    Ok(())
}

fn wait_for_service_state(
    service: &windows_service::service::Service,
    target: ServiceState,
    timeout: Duration,
) -> Result<(), HelperError> {
    let deadline = std::time::Instant::now() + timeout;
    loop {
        let status = service
            .query_status()
            .map_err(|err| HelperError::ServiceHost(format!("query_status failed: {err}")))?;
        if status.current_state == target {
            return Ok(());
        }
        if std::time::Instant::now() >= deadline {
            return Err(HelperError::ServiceHost(format!(
                "timed out waiting for service {SERVICE_NAME} to reach {target:?} (current: {:?})",
                status.current_state
            )));
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}
