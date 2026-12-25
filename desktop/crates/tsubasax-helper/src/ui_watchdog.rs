use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use tokio::sync::{Mutex, Notify};

use crate::platform::ProcessInspector;

pub const DEFAULT_UI_CRASH_GRACE: Duration = Duration::from_secs(5);
const LIVENESS_POLL_CAP: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UiCrashPolicy {
    RollbackAfterGrace(Duration),
    KeepCoreAlive,
}

impl Default for UiCrashPolicy {
    fn default() -> Self {
        Self::RollbackAfterGrace(DEFAULT_UI_CRASH_GRACE)
    }
}

struct WatchdogState {
    // Keyed by unique IPC connection_id so repeated Handshake frames on one connection never leak counts.
    active_connections: HashMap<u64, u32>,
    generation: u64,
    rollback_armed: bool,
}

pub struct UiWatchdog {
    policy: UiCrashPolicy,
    inspector: Arc<dyn ProcessInspector>,
    state: Mutex<WatchdogState>,
    cancel_watch: Notify,
}

impl UiWatchdog {
    #[must_use]
    pub fn new(policy: UiCrashPolicy, inspector: Arc<dyn ProcessInspector>) -> Self {
        Self {
            policy,
            inspector,
            state: Mutex::new(WatchdogState {
                active_connections: HashMap::new(),
                generation: 0,
                rollback_armed: false,
            }),
            cancel_watch: Notify::new(),
        }
    }

    pub async fn register_handshake(
        &self,
        connection_id: u64,
        peer_pid: Option<u32>,
        client_name: &str,
    ) {
        let Some(pid) = peer_pid else {
            return;
        };
        if client_name.eq_ignore_ascii_case("headless") || client_name.ends_with("-probe") {
            return;
        }
        let mut state = self.state.lock().await;
        state.active_connections.insert(connection_id, pid);
        state.generation = state.generation.saturating_add(1);
        state.rollback_armed = true;
        drop(state);
        self.cancel_watch.notify_waiters();
    }

    pub async fn disarm(&self) {
        let mut state = self.state.lock().await;
        state.rollback_armed = false;
        state.generation = state.generation.saturating_add(1);
        drop(state);
        self.cancel_watch.notify_waiters();
    }

    pub async fn on_peer_disconnected<F, Fut>(
        self: &Arc<Self>,
        connection_id: u64,
        on_confirmed_crash: F,
    ) where
        F: FnOnce(u32) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        let UiCrashPolicy::RollbackAfterGrace(grace) = self.policy else {
            return;
        };

        let (pid, generation) = {
            let mut state = self.state.lock().await;
            let Some(pid) = state.active_connections.remove(&connection_id) else {
                return;
            };
            if !state.active_connections.is_empty() || !state.rollback_armed {
                return;
            }
            state.generation = state.generation.saturating_add(1);
            (pid, state.generation)
        };

        let watchdog = Arc::clone(self);
        let poll_interval = grace.min(LIVENESS_POLL_CAP).max(Duration::from_millis(20));
        tokio::spawn(async move {
            tokio::select! {
                () = watchdog.cancel_watch.notified() => return,
                () = tokio::time::sleep(grace) => {}
            }

            loop {
                let decision = {
                    let mut state = watchdog.state.lock().await;
                    if state.generation != generation
                        || !state.active_connections.is_empty()
                        || !state.rollback_armed
                    {
                        WatchDecision::Cancel
                    } else if watchdog.inspector.is_process_alive(pid) {
                        WatchDecision::KeepPolling
                    } else {
                        state.rollback_armed = false;
                        WatchDecision::TriggerRollback
                    }
                };

                match decision {
                    WatchDecision::Cancel => return,
                    WatchDecision::TriggerRollback => {
                        tracing::warn!(
                            event = "ui_crash_detected",
                            peer_pid = pid,
                            grace_ms = grace.as_millis(),
                            "last ui peer exited abnormally without clean stop; triggering automatic network rollback"
                        );
                        on_confirmed_crash(pid).await;
                        return;
                    }
                    WatchDecision::KeepPolling => {
                        tokio::select! {
                            () = watchdog.cancel_watch.notified() => return,
                            () = tokio::time::sleep(poll_interval) => {}
                        }
                    }
                }
            }
        });
    }
}

enum WatchDecision {
    Cancel,
    KeepPolling,
    TriggerRollback,
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, Ordering};

    use crate::error::HelperError;

    use super::*;

    struct FakeInspector {
        alive: AtomicBool,
    }

    impl ProcessInspector for FakeInspector {
        fn is_process_alive(&self, _pid: u32) -> bool {
            self.alive.load(Ordering::SeqCst)
        }

        fn matches_binary_name(&self, _pid: u32, _expected_name: &str) -> bool {
            false
        }

        fn terminate_process(&self, _pid: u32) -> Result<(), HelperError> {
            Ok(())
        }
    }

    #[tokio::test]
    async fn ui_watchdog_deduplicates_repeated_handshakes_and_triggers_on_delayed_death() {
        let inspector = Arc::new(FakeInspector {
            alive: AtomicBool::new(true),
        });
        let watchdog = Arc::new(UiWatchdog::new(
            UiCrashPolicy::RollbackAfterGrace(Duration::from_millis(40)),
            Arc::clone(&inspector) as Arc<dyn ProcessInspector>,
        ));
        let triggered = Arc::new(AtomicBool::new(false));
        let triggered_cb = Arc::clone(&triggered);

        // Two handshakes on the same connection_id must not leak session refcount.
        watchdog
            .register_handshake(1, Some(4242), "tsubasax-windows-ui")
            .await;
        watchdog
            .register_handshake(1, Some(4242), "tsubasax-windows-ui")
            .await;
        watchdog
            .on_peer_disconnected(1, move |_| async move {
                triggered_cb.store(true, Ordering::SeqCst);
            })
            .await;

        tokio::time::sleep(Duration::from_millis(70)).await;
        assert!(
            !triggered.load(Ordering::SeqCst),
            "must not rollback while UI process is still alive"
        );

        inspector.alive.store(false, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(
            triggered.load(Ordering::SeqCst),
            "must trigger rollback once disconnected UI process actually dies"
        );
    }

    #[tokio::test]
    async fn ui_watchdog_cancels_rollback_when_peer_reconnects_within_grace() {
        let inspector = Arc::new(FakeInspector {
            alive: AtomicBool::new(false),
        });
        let watchdog = Arc::new(UiWatchdog::new(
            UiCrashPolicy::RollbackAfterGrace(Duration::from_millis(80)),
            inspector,
        ));
        let triggered = Arc::new(AtomicBool::new(false));
        let triggered_cb = Arc::clone(&triggered);

        watchdog
            .register_handshake(1, Some(4242), "tsubasax-windows-ui")
            .await;
        watchdog
            .on_peer_disconnected(1, move |_| async move {
                triggered_cb.store(true, Ordering::SeqCst);
            })
            .await;

        tokio::time::sleep(Duration::from_millis(20)).await;
        watchdog
            .register_handshake(2, Some(4243), "tsubasax-windows-ui")
            .await;

        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(!triggered.load(Ordering::SeqCst));
    }
}
