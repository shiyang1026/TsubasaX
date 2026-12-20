#[cfg(target_os = "windows")]
use gpui_kit::assets::Assets;
#[cfg(target_os = "windows")]
use gpui_kit::component::button::{Button, ButtonVariants};
#[cfg(target_os = "windows")]
use gpui_kit::component::label::Label;
#[cfg(target_os = "windows")]
use gpui_kit::component::{IconName, StyledExt};
#[cfg(target_os = "windows")]
use gpui_kit::{
    AppContext, Context, IntoElement, ParentElement, Render, Styled, TaskExt, Window,
    WindowOptions, application, div, init, open_window,
};
use oro_ipc::Endpoint;

use crate::ipc_bridge::{HelperBridge, UiConnectionState, format_status_summary};

pub struct OroShellView {
    bridge: HelperBridge,
    connection_state: UiConnectionState,
}

impl OroShellView {
    #[must_use]
    pub fn new(endpoint: Endpoint) -> Self {
        Self {
            bridge: HelperBridge::new(endpoint),
            connection_state: UiConnectionState::Disconnected,
        }
    }

    #[must_use]
    pub fn status_line(&self) -> String {
        format_status_summary(&self.connection_state)
    }

    #[must_use]
    pub fn endpoint_display(&self) -> String {
        self.bridge.endpoint().to_string()
    }
}

#[cfg(target_os = "windows")]
impl Render for OroShellView {
    fn render(&mut self, _window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        let endpoint = self.endpoint_display();
        let status = self.status_line();

        div()
            .v_flex()
            .gap_2()
            .size_full()
            .items_center()
            .justify_center()
            .child(Label::new("Oro Proxy Desktop Shell"))
            .child(Label::new(format!("IPC Endpoint: {endpoint}")))
            .child(Label::new(status))
            .child(
                Button::new("refresh-helper-status")
                    .primary()
                    .icon(IconName::Check)
                    .label("Check Helper")
                    .on_click(move |_, _, _| {
                        tracing::info!(
                            event = "shell_check_helper_clicked",
                            endpoint = %endpoint,
                            "shell status check triggered"
                        );
                    }),
            )
    }
}

#[cfg(target_os = "windows")]
pub fn run_shell(endpoint: &Endpoint) {
    let endpoint = endpoint.clone();
    application().with_assets(Assets).run(move |cx| {
        init(cx);
        let initial_endpoint = endpoint.clone();
        open_window(WindowOptions::default(), cx, move |_, cx| {
            cx.new(|_| OroShellView::new(initial_endpoint))
        })
        .detach_and_log_err(cx);
    });
}

#[cfg(not(target_os = "windows"))]
pub fn run_shell(endpoint: &Endpoint) {
    tracing::warn!(
        event = "ui_shell_unsupported_platform",
        endpoint = %endpoint,
        platform = std::env::consts::OS,
        "gpui-kit desktop shell is enabled on Windows builds only"
    );
}
