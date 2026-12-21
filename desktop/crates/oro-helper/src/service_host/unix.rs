use tokio::sync::mpsc;

use crate::service_host::HostEvent;

pub fn spawn_unix_signal_bridge(events_tx: mpsc::UnboundedSender<HostEvent>) {
    tokio::spawn(async move {
        use tokio::signal::unix::{SignalKind, signal};

        if let Ok(mut sigterm) = signal(SignalKind::terminate()) {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = sigterm.recv() => {}
            }
        } else {
            let _ = tokio::signal::ctrl_c().await;
        }
        let _ = events_tx.send(HostEvent::Stop);
    });
}
