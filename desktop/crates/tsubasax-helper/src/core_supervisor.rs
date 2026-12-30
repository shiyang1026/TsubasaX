use std::future::Future;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::pin::Pin;
use std::process::Stdio;
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio::process::{Child, Command};
use tokio::sync::oneshot;
use tsubasax_ipc::OutboundMode;
use tsubasax_logging::Secret;

use crate::config_render::outbound_mode_to_clash_str;
use crate::error::HelperError;
#[cfg(windows)]
use crate::platform::windows::job_object::WindowsJobObject;

const MAX_LOG_LINE_BYTES: usize = 8192;
const READY_POLL_FAST_ATTEMPTS: u32 = 15;
const READY_POLL_MEDIUM_ATTEMPTS: u32 = 10;
const READY_POLL_FAST_INTERVAL: Duration = Duration::from_millis(15);
const READY_POLL_MEDIUM_INTERVAL: Duration = Duration::from_millis(30);
const READY_POLL_SLOW_INTERVAL: Duration = Duration::from_millis(80);
const HTTP_RESPONSE_LIMIT: usize = 64 * 1024;
const CHECK_TIMEOUT: Duration = Duration::from_secs(15);
#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Progressive readiness poll interval: 15 ms for the first 15 probes, 30 ms for the next 10,
/// then 80 ms thereafter so fast core startups are observed without burning CPU on slow starts.
#[must_use]
pub const fn ready_poll_delay(attempt: u32) -> Duration {
    if attempt < READY_POLL_FAST_ATTEMPTS {
        READY_POLL_FAST_INTERVAL
    } else if attempt < READY_POLL_FAST_ATTEMPTS + READY_POLL_MEDIUM_ATTEMPTS {
        READY_POLL_MEDIUM_INTERVAL
    } else {
        READY_POLL_SLOW_INTERVAL
    }
}

type StopRequest = (Duration, oneshot::Sender<Result<(), HelperError>>);

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

#[derive(Debug, Clone)]
pub struct BackoffPolicy {
    pub initial_delay: Duration,
    pub max_delay: Duration,
    pub max_consecutive_crashes: u32,
    pub stability_window: Duration,
}

impl Default for BackoffPolicy {
    fn default() -> Self {
        Self {
            initial_delay: Duration::from_secs(1),
            max_delay: Duration::from_secs(8),
            max_consecutive_crashes: 3,
            stability_window: Duration::from_secs(60),
        }
    }
}

impl BackoffPolicy {
    #[must_use]
    pub fn delay_for_attempt(&self, attempt: u32) -> Duration {
        let shift = attempt.saturating_sub(1).min(16);
        let factor = 1u32.checked_shl(shift).unwrap_or(u32::MAX);
        self.initial_delay
            .saturating_mul(factor)
            .min(self.max_delay)
    }
}

#[derive(Debug, Clone)]
pub struct CoreLaunchSpec {
    pub binary_path: PathBuf,
    pub config_path: PathBuf,
    pub working_dir: PathBuf,
    pub temp_dir: PathBuf,
    pub control_api_addr: SocketAddr,
    pub control_api_token: Secret<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoreExitStatus {
    pub code: Option<i32>,
    pub detail: String,
}

pub trait ManagedCoreProcess: Send + Sync {
    fn pid(&self) -> Option<u32>;
    fn stop(&self, graceful_timeout: Duration) -> BoxFuture<'_, Result<(), HelperError>>;
}

pub struct SpawnedCore {
    pub process: Box<dyn ManagedCoreProcess>,
    pub exit_rx: oneshot::Receiver<CoreExitStatus>,
}

pub trait CoreSupervisorBackend: Send + Sync {
    fn check_config<'a>(
        &'a self,
        spec: &'a CoreLaunchSpec,
    ) -> BoxFuture<'a, Result<(), HelperError>>;
    fn spawn<'a>(
        &'a self,
        spec: &'a CoreLaunchSpec,
    ) -> BoxFuture<'a, Result<SpawnedCore, HelperError>>;
    fn wait_ready<'a>(
        &'a self,
        addr: SocketAddr,
        token: &'a Secret<String>,
        timeout: Duration,
    ) -> BoxFuture<'a, Result<(), HelperError>>;
    fn set_outbound_mode<'a>(
        &'a self,
        addr: SocketAddr,
        token: &'a Secret<String>,
        mode: OutboundMode,
    ) -> BoxFuture<'a, Result<(), HelperError>>;
}

#[derive(Debug, Default)]
pub struct ProcessCoreBackend;

impl CoreSupervisorBackend for ProcessCoreBackend {
    fn check_config<'a>(
        &'a self,
        spec: &'a CoreLaunchSpec,
    ) -> BoxFuture<'a, Result<(), HelperError>> {
        Box::pin(async move {
            let mut cmd = build_sanitized_core_command(spec, "check");
            cmd.stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true);

            let output = tokio::time::timeout(CHECK_TIMEOUT, cmd.output())
                .await
                .map_err(|_| {
                    HelperError::Timeout("tsubasax-core config validation timed out".to_string())
                })?
                .map_err(|err| {
                    HelperError::Core(format!("failed to invoke tsubasax-core check: {err}"))
                })?;

            if !output.status.success() {
                let stderr = String::from_utf8_lossy(&output.stderr);
                return Err(HelperError::Config(format!(
                    "tsubasax-core check rejected configuration (status {:?}): {}",
                    output.status.code(),
                    stderr.trim()
                )));
            }
            Ok(())
        })
    }

    fn spawn<'a>(
        &'a self,
        spec: &'a CoreLaunchSpec,
    ) -> BoxFuture<'a, Result<SpawnedCore, HelperError>> {
        Box::pin(async move {
            let mut cmd = build_sanitized_core_command(spec, "run");
            cmd.stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true);

            #[cfg(unix)]
            {
                cmd.process_group(0);
            }

            let mut child = cmd.spawn().map_err(|err| {
                HelperError::Core(format!("failed to spawn tsubasax-core: {err}"))
            })?;
            let pid = child.id();

            #[cfg(windows)]
            let job = {
                use std::os::windows::io::BorrowedHandle;

                let job = WindowsJobObject::create_kill_on_close()?;
                if let Some(raw_handle) = child.raw_handle() {
                    // SAFETY: `child` holds an open valid process handle for the duration of this borrow.
                    #[allow(unsafe_code)]
                    let borrowed = unsafe { BorrowedHandle::borrow_raw(raw_handle) };
                    if let Err(err) = job.assign_process(borrowed) {
                        let _ = child.start_kill();
                        return Err(err);
                    }
                }
                std::sync::Arc::new(job)
            };

            if let Some(stdout) = child.stdout.take() {
                tokio::spawn(collect_core_stream(stdout, "stdout"));
            }
            if let Some(stderr) = child.stderr.take() {
                tokio::spawn(collect_core_stream(stderr, "stderr"));
            }

            let (stop_tx, stop_rx) = oneshot::channel::<StopRequest>();
            let (exit_tx, exit_rx) = oneshot::channel::<CoreExitStatus>();

            #[cfg(windows)]
            let job_for_task = std::sync::Arc::clone(&job);
            tokio::spawn(async move {
                supervise_os_child(
                    child,
                    pid,
                    #[cfg(windows)]
                    job_for_task,
                    stop_rx,
                    exit_tx,
                )
                .await;
            });

            Ok(SpawnedCore {
                process: Box::new(OsManagedCore {
                    pid,
                    stop_tx: tokio::sync::Mutex::new(Some(stop_tx)),
                    #[cfg(windows)]
                    _job: job,
                }),
                exit_rx,
            })
        })
    }

    fn wait_ready<'a>(
        &'a self,
        addr: SocketAddr,
        token: &'a Secret<String>,
        timeout: Duration,
    ) -> BoxFuture<'a, Result<(), HelperError>> {
        Box::pin(async move {
            let deadline = tokio::time::Instant::now() + timeout;
            let mut attempt: u32 = 0;
            loop {
                if probe_control_api_version(addr, token).await.is_ok() {
                    return Ok(());
                }
                let now = tokio::time::Instant::now();
                if now >= deadline {
                    return Err(HelperError::Timeout(format!(
                        "tsubasax-core control api at {addr} did not become ready within {}ms",
                        timeout.as_millis()
                    )));
                }
                let remaining = deadline.saturating_duration_since(now);
                let delay = ready_poll_delay(attempt).min(remaining);
                attempt = attempt.saturating_add(1);
                tokio::time::sleep(delay).await;
            }
        })
    }

    fn set_outbound_mode<'a>(
        &'a self,
        addr: SocketAddr,
        token: &'a Secret<String>,
        mode: OutboundMode,
    ) -> BoxFuture<'a, Result<(), HelperError>> {
        Box::pin(async move {
            let body = serde_json::json!({
                "mode": outbound_mode_to_clash_str(mode),
            })
            .to_string();
            send_control_api_request(addr, "PATCH", "/configs", token, Some(&body)).await
        })
    }
}

struct OsManagedCore {
    pid: Option<u32>,
    stop_tx: tokio::sync::Mutex<Option<oneshot::Sender<StopRequest>>>,
    #[cfg(windows)]
    _job: std::sync::Arc<WindowsJobObject>,
}

impl ManagedCoreProcess for OsManagedCore {
    fn pid(&self) -> Option<u32> {
        self.pid
    }

    fn stop(&self, graceful_timeout: Duration) -> BoxFuture<'_, Result<(), HelperError>> {
        Box::pin(async move {
            let sender = self.stop_tx.lock().await.take();
            let Some(tx) = sender else {
                return Ok(());
            };
            let (done_tx, done_rx) = oneshot::channel();
            if tx.send((graceful_timeout, done_tx)).is_err() {
                return Ok(());
            }
            done_rx.await.unwrap_or(Ok(()))
        })
    }
}

async fn supervise_os_child(
    mut child: Child,
    pid: Option<u32>,
    #[cfg(windows)] job: std::sync::Arc<WindowsJobObject>,
    mut stop_rx: oneshot::Receiver<StopRequest>,
    exit_tx: oneshot::Sender<CoreExitStatus>,
) {
    tokio::select! {
        wait_res = child.wait() => {
            let status = match wait_res {
                Ok(status) => CoreExitStatus {
                    code: status.code(),
                    detail: status.to_string(),
                },
                Err(err) => CoreExitStatus {
                    code: None,
                    detail: format!("wait failed: {err}"),
                },
            };
            let _ = exit_tx.send(status);
        }
        stop_req = &mut stop_rx => {
            if let Ok((graceful_timeout, done_tx)) = stop_req {
                let result = terminate_child_gracefully(
                    &mut child,
                    pid,
                    #[cfg(windows)]
                    &job,
                    graceful_timeout,
                )
                .await;
                let _ = done_tx.send(result);
            }
        }
    }
}

async fn terminate_child_gracefully(
    child: &mut Child,
    pid: Option<u32>,
    #[cfg(windows)] job: &WindowsJobObject,
    graceful_timeout: Duration,
) -> Result<(), HelperError> {
    #[cfg(unix)]
    if let Some(raw_pid) = pid {
        if let Ok(pgid) = i32::try_from(raw_pid) {
            if let Some(pid_obj) = rustix::process::Pid::from_raw(pgid) {
                let _ = rustix::process::kill_process_group(pid_obj, rustix::process::Signal::TERM);
            }
        }
    }

    #[cfg(windows)]
    {
        let _ = pid;
        // On Windows Session 0 services without an attached console, TerminateJobObject
        // guarantees deterministic teardown of tsubasax-core and all descendant processes;
        // WinTun dynamic WFP sessions and helper rollback handle cleanup.
        let _ = job.terminate(0);
    }

    if tokio::time::timeout(graceful_timeout, child.wait())
        .await
        .is_ok()
    {
        return Ok(());
    }

    #[cfg(unix)]
    if let Some(raw_pid) = pid {
        if let Ok(pgid) = i32::try_from(raw_pid) {
            if let Some(pid_obj) = rustix::process::Pid::from_raw(pgid) {
                let _ = rustix::process::kill_process_group(pid_obj, rustix::process::Signal::KILL);
            }
        }
    }

    let _ = child.kill().await;
    let _ = child.wait().await;
    Ok(())
}

fn build_sanitized_core_command(spec: &CoreLaunchSpec, subcommand: &str) -> Command {
    let mut cmd = Command::new(&spec.binary_path);
    cmd.arg(subcommand)
        .arg("-c")
        .arg(&spec.config_path)
        .arg("-D")
        .arg(&spec.working_dir)
        .arg("-T")
        .arg(&spec.temp_dir)
        .arg("-log-format")
        .arg("json")
        .current_dir(&spec.working_dir)
        .env_clear();

    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
        for key in ["PATH", "SYSTEMROOT", "WINDIR", "COMSPEC"] {
            if let Some(val) = std::env::var_os(key) {
                cmd.env(key, val);
            }
        }
        cmd.env("TEMP", &spec.temp_dir);
        cmd.env("TMP", &spec.temp_dir);
    }
    #[cfg(not(windows))]
    {
        for key in ["PATH", "HOME", "XDG_RUNTIME_DIR", "TZ"] {
            if let Some(val) = std::env::var_os(key) {
                cmd.env(key, val);
            }
        }
        cmd.env("TMPDIR", &spec.temp_dir);
    }
    cmd
}

#[must_use]
pub fn truncate_utf8_prefix(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

async fn collect_core_stream<R: AsyncRead + Unpin>(reader: R, stream_name: &'static str) {
    let mut lines = BufReader::new(reader).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let trimmed = truncate_utf8_prefix(line.as_str(), MAX_LOG_LINE_BYTES);
        if trimmed.trim().is_empty() {
            continue;
        }
        forward_core_log_line(stream_name, trimmed);
    }
}

fn forward_core_log_line(stream_name: &'static str, raw_line: &str) {
    if let Ok(parsed) = serde_json::from_str::<serde_json::Value>(raw_line) {
        if let Some(obj) = parsed.as_object() {
            let level = obj
                .get("level")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("INFO");
            let msg = obj
                .get("msg")
                .and_then(serde_json::Value::as_str)
                .unwrap_or(raw_line);
            let event = obj
                .get("event")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("core_log");
            match level.to_ascii_uppercase().as_str() {
                "ERROR" => tracing::error!(
                    component = "tsubasax-core",
                    stream = stream_name,
                    event = event,
                    "{msg}"
                ),
                "WARN" | "WARNING" => tracing::warn!(
                    component = "tsubasax-core",
                    stream = stream_name,
                    event = event,
                    "{msg}"
                ),
                "DEBUG" => tracing::debug!(
                    component = "tsubasax-core",
                    stream = stream_name,
                    event = event,
                    "{msg}"
                ),
                _ => tracing::info!(
                    component = "tsubasax-core",
                    stream = stream_name,
                    event = event,
                    "{msg}"
                ),
            }
            return;
        }
    }

    tracing::info!(
        component = "tsubasax-core",
        stream = stream_name,
        event = "core_output",
        "{raw_line}"
    );
}

pub async fn probe_control_api_version(
    addr: SocketAddr,
    token: &Secret<String>,
) -> Result<(), HelperError> {
    send_control_api_request(addr, "GET", "/version", token, None).await
}

pub async fn send_control_api_request(
    addr: SocketAddr,
    method: &str,
    path: &str,
    token: &Secret<String>,
    body: Option<&str>,
) -> Result<(), HelperError> {
    let mut stream = tokio::time::timeout(Duration::from_secs(2), TcpStream::connect(addr))
        .await
        .map_err(|_| HelperError::Timeout(format!("timed out connecting to control api {addr}")))?
        .map_err(|err| HelperError::Core(format!("control api connect failed: {err}")))?;

    let payload = body.unwrap_or("");
    let request = if payload.is_empty() {
        format!(
            "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: Bearer {}\r\nConnection: close\r\n\r\n",
            token.expose()
        )
    } else {
        format!(
            "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
            token.expose(),
            payload.len()
        )
    };

    tokio::time::timeout(Duration::from_secs(2), stream.write_all(request.as_bytes()))
        .await
        .map_err(|_| HelperError::Timeout("timed out writing control api request".to_string()))?
        .map_err(|err| HelperError::Core(format!("control api write failed: {err}")))?;

    let mut response = Vec::with_capacity(512);
    let mut limited = stream.take(HTTP_RESPONSE_LIMIT as u64);
    tokio::time::timeout(Duration::from_secs(2), limited.read_to_end(&mut response))
        .await
        .map_err(|_| HelperError::Timeout("timed out reading control api response".to_string()))?
        .map_err(|err| HelperError::Core(format!("control api read failed: {err}")))?;

    let status_line = String::from_utf8_lossy(&response)
        .lines()
        .next()
        .unwrap_or_default()
        .to_string();
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|raw| raw.parse::<u16>().ok())
        .unwrap_or(0);
    if !(200..300).contains(&status_code) {
        return Err(HelperError::Core(format!(
            "control api {method} {path} returned unexpected status '{status_line}'"
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_policy_grows_exponentially_and_caps_at_max() {
        let policy = BackoffPolicy {
            initial_delay: Duration::from_secs(1),
            max_delay: Duration::from_secs(8),
            max_consecutive_crashes: 3,
            stability_window: Duration::from_secs(60),
        };
        assert_eq!(policy.delay_for_attempt(1), Duration::from_secs(1));
        assert_eq!(policy.delay_for_attempt(2), Duration::from_secs(2));
        assert_eq!(policy.delay_for_attempt(3), Duration::from_secs(4));
        assert_eq!(policy.delay_for_attempt(4), Duration::from_secs(8));
        assert_eq!(policy.delay_for_attempt(10), Duration::from_secs(8));
    }

    #[test]
    fn truncate_utf8_prefix_never_panics_on_multibyte_boundaries() {
        let sample = "代理节点名称".repeat(2000);
        let truncated = truncate_utf8_prefix(&sample, MAX_LOG_LINE_BYTES);
        assert!(truncated.len() <= MAX_LOG_LINE_BYTES);
        assert!(truncated.len() >= MAX_LOG_LINE_BYTES - 3);
        assert!(sample.starts_with(truncated));
    }

    #[test]
    fn ready_poll_delay_uses_progressive_fast_backoff() {
        for attempt in 0..READY_POLL_FAST_ATTEMPTS {
            assert_eq!(ready_poll_delay(attempt), Duration::from_millis(15));
        }
        for attempt in
            READY_POLL_FAST_ATTEMPTS..(READY_POLL_FAST_ATTEMPTS + READY_POLL_MEDIUM_ATTEMPTS)
        {
            assert_eq!(ready_poll_delay(attempt), Duration::from_millis(30));
        }
        assert_eq!(
            ready_poll_delay(READY_POLL_FAST_ATTEMPTS + READY_POLL_MEDIUM_ATTEMPTS),
            Duration::from_millis(80)
        );
        assert_eq!(ready_poll_delay(100), Duration::from_millis(80));
    }
}
