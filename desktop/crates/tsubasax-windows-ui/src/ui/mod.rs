pub mod components;
pub mod connections;
pub mod dashboard;
pub mod logs;
pub mod machines;
pub mod nodes;
pub mod rules;
pub mod settings;
pub mod setup_wizard;
pub mod shell;
pub mod theme;

use std::cell::Cell;
use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariant, ButtonVariants as _};
use gpui_kit::component::dialog::DialogButtonProps;
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::label::Label;
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{ActiveTheme as _, Sizable as _, Size, WindowExt as _, h_flex, v_flex};
use gpui_kit::{
    App, AppContext as _, Context, Entity, FocusHandle, Focusable as _, FontWeight,
    InteractiveElement as _, IntoElement, ParentElement as _, Render, SharedString,
    StatefulInteractiveElement as _, Styled as _, Subscription, Window, WindowVisibility, div, px,
};

use crate::connections_group::ConnectionOrderFreeze;
use crate::diagnostics::redact_text;
use crate::model::{GROUP_DEFAULT, SubscriptionCadence, SubscriptionSource, UiInboundMode};
use crate::platform_win::{self, TrayAction, WindowsTray};
use crate::presentation::{format_node_look_summary, is_valid_http_url};
use crate::qr::{DeepLinkPayload, parse_deep_link_url};
use crate::runtime::{AppController, PendingForceSwitch, RuntimeSnapshot, UiCommand};
use crate::service_probe::ServiceProbeStatus;
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, circular_flag, grouped_card, status_dot,
};
pub use crate::ui::theme::{apply_font_size, apply_theme_preference};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NavPage {
    Overview,
    Policies,
    Machines,
    Rules,
    Connections,
    Logs,
    Settings,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PolicySegment {
    Groups,
    Subscriptions,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleSegment {
    Custom,
    Rulesets,
    DnsDiag,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnectionScope {
    All,
    Proxied,
    Direct,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnectionViewMode {
    Detail,
    ByProcess,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnectionSortColumn {
    Process,
    Target,
    Outbound,
    Download,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogFilter {
    All,
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SettingsSection {
    General,
    ProxyNetwork,
    DnsRules,
    HelperRepair,
    AboutUpdate,
}

#[allow(clippy::struct_excessive_bools)]
pub struct TsubasaXAppView {
    pub controller: AppController,
    pub snapshot: RuntimeSnapshot,
    pub active_page: NavPage,
    pub sidebar_collapsed: bool,
    pub selected_node_group: Option<String>,
    pub log_filter: LogFilter,
    pub conn_search_input: Entity<InputState>,
    pub log_search_input: Entity<InputState>,
    pub policy_segment: PolicySegment,
    pub node_filter_input: Entity<InputState>,
    pub sort_nodes_by_latency: bool,
    pub rule_segment: RuleSegment,
    pub rule_search_input: Entity<InputState>,
    pub rule_try_domain_input: Entity<InputState>,
    pub rule_try_network_udp: bool,
    pub dns_decision_search_input: Entity<InputState>,
    pub settings_advanced_proto_open: bool,
    pub pending_deep_link: Option<String>,
    pub connection_scope: ConnectionScope,
    pub connection_view_mode: ConnectionViewMode,
    pub connection_sort: (ConnectionSortColumn, bool),
    pub connection_hover_freeze: ConnectionOrderFreeze,
    pub expanded_process_groups: BTreeSet<String>,
    pub selected_connection: Option<String>,
    pub inspector_open: bool,
    pub selected_machine: Option<(String, String)>,
    pub machine_inspector_open: bool,
    mesh_secret_shown: Option<String>,
    force_switch_dialog_shown: Option<(String, String)>,
    pub paused_logs: Option<Vec<crate::diagnostics::LogEntry>>,
    pub settings_section: SettingsSection,
    pub welcome_dismissed: bool,
    pub welcome_input: Entity<InputState>,
    pub dismissed_error_banner: Option<String>,
    focus_handle: FocusHandle,
    tray: Option<WindowsTray>,
    last_revision: u64,
    last_notice_seq: u64,
    last_uptime_sec: Option<u64>,
    allow_close: bool,
    window_minimized: bool,
    _subscriptions: Vec<Subscription>,
}

impl TsubasaXAppView {
    #[allow(clippy::too_many_lines)]
    pub fn new(
        controller: AppController,
        start_minimized: bool,
        initial_open_url: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let snapshot = controller.snapshot();
        let startup_reg = platform_win::is_launch_at_startup_enabled();
        if snapshot.config.settings.launch_at_startup != startup_reg {
            controller.send(UiCommand::UpdateSettings(Box::new(move |s| {
                s.launch_at_startup = startup_reg;
            })));
        }

        apply_theme_preference(snapshot.config.settings.theme, window, cx);
        apply_font_size(snapshot.config.settings.ui_font_size, cx);

        let conn_search_input =
            cx.new(|cx| InputState::new(window, cx).placeholder("搜索域名、进程或规则"));
        let log_search_input = cx.new(|cx| InputState::new(window, cx).placeholder("过滤关键字"));
        let node_filter_input = cx.new(|cx| InputState::new(window, cx).placeholder("筛选节点"));
        let rule_search_input = cx.new(|cx| InputState::new(window, cx).placeholder("搜索规则"));
        let rule_try_domain_input = cx.new(|cx| {
            InputState::new(window, cx).placeholder("输入域名或 IP，例如 openai.com 或 8.8.8.8")
        });
        let dns_decision_search_input =
            cx.new(|cx| InputState::new(window, cx).placeholder("过滤域名或规则"));
        let welcome_input =
            cx.new(|cx| InputState::new(window, cx).placeholder("https://… 或 tsubasa://…"));
        let focus_handle = cx.focus_handle();
        focus_handle.focus(window, cx);

        let tray = match WindowsTray::create(&snapshot) {
            Ok(tray) => Some(tray),
            Err(err) => {
                tracing::warn!(
                    event = "windows_tray_init_failed",
                    err = %err,
                    "failed to create system tray"
                );
                None
            }
        };

        let last_revision = snapshot.revision;
        let sub_conn = cx.subscribe(
            &conn_search_input,
            |_this, _input, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    cx.notify();
                }
            },
        );
        let sub_log = cx.subscribe(
            &log_search_input,
            |_this, _input, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    cx.notify();
                }
            },
        );
        let sub_node_filter = cx.subscribe(
            &node_filter_input,
            |_this, _input, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    cx.notify();
                }
            },
        );
        let sub_rule_search = cx.subscribe(
            &rule_search_input,
            |_this, _input, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    cx.notify();
                }
            },
        );
        let sub_rule_try = cx.subscribe_in(
            &rule_try_domain_input,
            window,
            |this, _input, event: &InputEvent, _window, cx| match event {
                InputEvent::Change => cx.notify(),
                InputEvent::PressEnter { .. } => this.submit_rule_try(cx),
                _ => {}
            },
        );
        let sub_dns_search = cx.subscribe(
            &dns_decision_search_input,
            |_this, _input, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    cx.notify();
                }
            },
        );
        let sub_welcome = cx.subscribe_in(
            &welcome_input,
            window,
            |this, _input, event: &InputEvent, window, cx| match event {
                InputEvent::Change => cx.notify(),
                InputEvent::PressEnter { .. } => this.submit_welcome_import(window, cx),
                _ => {}
            },
        );
        let entity_vis = cx.entity().downgrade();
        let sub_visibility = window.observe_window_visibility(move |visibility, window, cx| {
            if let Some(entity) = entity_vis.upgrade() {
                let visible = matches!(visibility, WindowVisibility::Visible);
                entity.update(cx, |this, cx| {
                    this.apply_window_visibility(visible, window, cx);
                });
            }
        });
        let entity_app = cx.entity().downgrade();
        let sub_appearance = window.observe_window_appearance(move |window, cx| {
            if let Some(entity) = entity_app.upgrade() {
                let pref = entity.read(cx).snapshot.config.settings.theme;
                apply_theme_preference(pref, window, cx);
            }
        });

        let sidebar_collapsed = snapshot.config.settings.sidebar_collapsed;
        let view = Self {
            controller,
            snapshot,
            active_page: NavPage::Overview,
            sidebar_collapsed,
            selected_node_group: None,
            log_filter: LogFilter::All,
            conn_search_input,
            log_search_input,
            policy_segment: PolicySegment::Groups,
            node_filter_input,
            sort_nodes_by_latency: false,
            rule_segment: RuleSegment::Custom,
            rule_search_input,
            rule_try_domain_input,
            rule_try_network_udp: false,
            dns_decision_search_input,
            settings_advanced_proto_open: false,
            pending_deep_link: initial_open_url,
            connection_scope: ConnectionScope::All,
            connection_view_mode: ConnectionViewMode::Detail,
            connection_sort: (ConnectionSortColumn::Download, false),
            connection_hover_freeze: ConnectionOrderFreeze::default(),
            expanded_process_groups: BTreeSet::new(),
            selected_connection: None,
            inspector_open: true,
            selected_machine: None,
            machine_inspector_open: true,
            mesh_secret_shown: None,
            force_switch_dialog_shown: None,
            paused_logs: None,
            settings_section: SettingsSection::General,
            welcome_dismissed: false,
            welcome_input,
            dismissed_error_banner: None,
            focus_handle,
            tray,
            last_revision,
            last_notice_seq: 0,
            last_uptime_sec: None,
            allow_close: false,
            window_minimized: start_minimized,
            _subscriptions: vec![
                sub_conn,
                sub_log,
                sub_node_filter,
                sub_rule_search,
                sub_rule_try,
                sub_dns_search,
                sub_welcome,
                sub_visibility,
                sub_appearance,
            ],
        };

        Self::install_window_close_guard(window, cx);
        Self::spawn_sync_pump(window, cx);
        view
    }

    fn install_window_close_guard(window: &mut Window, cx: &mut Context<Self>) {
        let entity_for_close = cx.entity().downgrade();
        window.on_window_should_close(cx, move |window, cx| {
            let Some(entity) = entity_for_close.upgrade() else {
                return true;
            };
            let (allow_close, close_to_tray, ctrl) = {
                let state = entity.read(cx);
                (
                    state.allow_close,
                    state.snapshot.config.settings.close_to_tray,
                    state.controller.clone(),
                )
            };
            if allow_close || !close_to_tray {
                ctrl.shutdown_blocking(Duration::from_secs(5));
                true
            } else {
                entity.update(cx, |this, _| {
                    this.window_minimized = true;
                    this.controller.set_ui_visible(false);
                });
                window.minimize_window();
                false
            }
        });
    }

    fn spawn_sync_pump(window: &mut Window, cx: &mut Context<Self>) {
        cx.spawn_in(window, async move |weak_this, cx| {
            let mut interval = Duration::from_millis(250);
            loop {
                cx.background_executor().timer(interval).await;
                let mut next_interval = Duration::from_millis(250);
                let keep_going = weak_this
                    .update_in(cx, |this, window, cx| {
                        this.tick_sync(window, cx);
                        if this.window_minimized {
                            next_interval = Duration::from_millis(500);
                        }
                    })
                    .is_ok();
                if !keep_going {
                    break;
                }
                interval = next_interval;
            }
        })
        .detach();
    }

    fn apply_window_visibility(
        &mut self,
        visible: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let was_minimized = self.window_minimized;
        self.window_minimized = !visible;
        if was_minimized == self.window_minimized {
            return;
        }
        self.controller.set_ui_visible(visible);
        if visible {
            self.snapshot = self.controller.snapshot();
            self.last_revision = self.snapshot.revision;
            self.flush_pending_notice(window, cx);
            cx.notify();
        }
    }

    fn flush_pending_notice(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.snapshot.notice_seq != self.last_notice_seq
            && let Some((ok, msg)) = self.snapshot.last_notice.clone()
        {
            self.last_notice_seq = self.snapshot.notice_seq;
            self.push_toast(ok, &msg, window, cx);
        }
    }

    fn tick_sync(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let mut needs_notify = false;
        let current_rev = self.controller.revision();

        if current_rev != self.last_revision {
            self.last_revision = current_rev;
            self.snapshot = self.controller.snapshot();
            if let Some(tray) = self.tray.as_mut() {
                tray.sync(&self.snapshot);
            }
            if let Some((old_name, new_name)) = self.snapshot.mesh_last_renamed.as_ref()
                && let Some((_, selected_name)) = self.selected_machine.as_mut()
                && selected_name == old_name
            {
                selected_name.clone_from(new_name);
            }
            if !self.window_minimized {
                self.flush_pending_notice(window, cx);
                if let Some((node_name, owner_key)) = self.snapshot.mesh_last_owner_key.clone() {
                    if self.mesh_secret_shown.as_deref() != Some(owner_key.as_str()) {
                        self.mesh_secret_shown = Some(owner_key.clone());
                        self.open_mesh_owner_key_dialog(node_name, owner_key, window, cx);
                    }
                } else if let Some(generated) = self.snapshot.mesh_last_generated_line.clone() {
                    if self.mesh_secret_shown.as_deref() != Some(generated.line.as_str()) {
                        self.mesh_secret_shown = Some(generated.line.clone());
                        self.open_mesh_share_line_dialog(
                            generated.title,
                            generated.line,
                            generated.is_server_invite,
                            window,
                            cx,
                        );
                    }
                } else {
                    self.mesh_secret_shown = None;
                }
                if let Some(pending) = self.snapshot.pending_force_switch.clone() {
                    let key = (pending.group.clone(), pending.target.clone());
                    if self.force_switch_dialog_shown.as_ref() != Some(&key) {
                        self.force_switch_dialog_shown = Some(key);
                        self.open_force_switch_dialog(&pending, window, cx);
                    }
                } else {
                    self.force_switch_dialog_shown = None;
                }
                needs_notify = true;
            }
        }

        for action in WindowsTray::poll_actions() {
            self.handle_tray_action(action, window, cx);
            needs_notify = true;
        }

        if let Some(url) = self.pending_deep_link.take() {
            self.apply_window_visibility(true, window, cx);
            window.activate_window();
            self.open_deep_link_confirmation_dialog(&url, window, cx);
            needs_notify = true;
        }
        for url in platform_win::poll_deep_links() {
            self.apply_window_visibility(true, window, cx);
            window.activate_window();
            self.open_deep_link_confirmation_dialog(&url, window, cx);
            needs_notify = true;
        }

        if !self.window_minimized && self.active_page == NavPage::Overview {
            let current_sec = self.snapshot.connected_since.map(|s| s.elapsed().as_secs());
            if current_sec != self.last_uptime_sec {
                self.last_uptime_sec = current_sec;
                needs_notify = true;
            }
        }

        if needs_notify && !self.window_minimized {
            cx.notify();
        }
    }

    fn open_force_switch_dialog(
        &self,
        pending: &PendingForceSwitch,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ctrl_ok = self.controller.clone();
        let ctrl_cancel = self.controller.clone();
        let group = pending.group.clone();
        let target = pending.target.clone();
        let prev_label = if pending.previous.is_empty() {
            "当前节点".to_string()
        } else {
            format!("「{}」", pending.previous)
        };
        let reason_line = if pending.reason.is_empty() {
            String::new()
        } else {
            format!("原因：{}", pending.reason)
        };
        let detail = format!(
            "目标节点「{target}」预检未通过，已保持{prev_label}连接不中断。{reason_line}\n是否跳过预检强制切换？"
        );
        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let c_ok = ctrl_ok.clone();
            let c_cancel = ctrl_cancel.clone();
            let g_ok = group.clone();
            let t_ok = target.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |_, _| {
                c_ok.send(UiCommand::SelectGroupMemberForce {
                    group: g_ok.clone(),
                    member: t_ok.clone(),
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(420.0))
                .title("目标节点暂不可达")
                .child(
                    div()
                        .text_size(theme::text_size(theme::TextRole::Body))
                        .text_color(pal.text_secondary)
                        .child(detail.clone()),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_cancel(move |_, _, _| {
                            c_cancel.send(UiCommand::DismissPendingForceSwitch);
                            true
                        })
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("保持当前", "强制切换", on_confirm))
        });
    }

    fn handle_tray_action(
        &mut self,
        action: TrayAction,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match action {
            TrayAction::ShowWindow => {
                self.apply_window_visibility(true, window, cx);
                window.activate_window();
            }
            TrayAction::ToggleProxy => {
                self.controller.send(UiCommand::ToggleProxy);
            }
            TrayAction::SetInboundMode(mode) => {
                if mode == UiInboundMode::Tun && !self.snapshot.helper_service_running {
                    self.apply_window_visibility(true, window, cx);
                    window.activate_window();
                }
                self.request_inbound_mode(mode, window, cx);
            }
            TrayAction::SetOutboundMode(mode) => {
                self.controller.send(UiCommand::SetOutboundMode(mode));
            }
            TrayAction::SelectDefaultNode(member) => {
                self.controller.send(UiCommand::SelectGroupMember {
                    group: GROUP_DEFAULT.to_string(),
                    member,
                });
            }
            TrayAction::RefreshSubscriptions => {
                self.controller.send(UiCommand::RefreshAllSubscriptions);
            }
            TrayAction::RepairNetwork => {
                self.controller.send(UiCommand::RepairNetwork);
            }
            TrayAction::Quit => {
                self.allow_close = true;
                self.controller.shutdown_blocking(Duration::from_secs(5));
                cx.quit();
            }
        }
    }

    pub fn push_toast(&self, ok: bool, msg: &str, window: &mut Window, cx: &mut App) {
        let note = if ok {
            Notification::success(msg.to_string())
        } else {
            Notification::error(msg.to_string())
        };
        window.push_notification(note, cx);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn confirm_action(
        &self,
        title: impl Into<String>,
        detail: impl Into<String>,
        confirm_label: &'static str,
        danger: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
        on_execute: impl Fn() + 'static,
    ) {
        let title_str = title.into();
        let detail_str = detail.into();
        let exec = Rc::new(on_execute);
        let variant = if danger {
            ButtonVariant::Danger
        } else {
            ButtonVariant::Primary
        };
        window.open_alert_dialog(cx, move |alert, _, _| {
            let exec_ok = Rc::clone(&exec);
            alert
                .confirm()
                .title(title_str.clone())
                .description(detail_str.clone())
                .cancel_text("取消")
                .ok_text(confirm_label)
                .ok_variant(variant)
                .on_ok(move |_, _, _| {
                    exec_ok();
                    true
                })
        });
    }

    pub fn prompt_export_diagnostics(&self, window: &mut Window, cx: &mut Context<Self>) {
        if self.snapshot.busy_message.is_some() {
            return;
        }
        let initial_dir = default_export_directory(&self.controller.paths().data_dir);
        let suggested_name = suggested_diagnostics_filename();
        let prompt = cx.prompt_for_new_path(&initial_dir, Some(&suggested_name));
        cx.spawn_in(window, async move |weak_this, cx| {
            let Ok(result) = prompt.await else {
                return;
            };
            let _ = weak_this.update_in(cx, |this, window, cx| match result {
                Ok(Some(selected)) => {
                    let out = ensure_zip_extension(selected);
                    this.controller.send(UiCommand::ExportDiagnostics(out));
                }
                Ok(None) => {}
                Err(err) => {
                    this.push_toast(false, &format!("打开保存对话框失败: {err}"), window, cx);
                }
            });
        })
        .detach();
    }

    pub fn request_inbound_mode(
        &mut self,
        mode: UiInboundMode,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if mode == UiInboundMode::Tun && !self.snapshot.helper_service_running {
            let ctrl = self.controller.clone();
            window.open_dialog(cx, move |dialog, _, _| {
                let ctrl_ok = ctrl.clone();
                let on_confirm: DialogConfirmFn = Rc::new(move |_, _| {
                    ctrl_ok.send(UiCommand::InstallHelperService {
                        switch_to_tun: true,
                    });
                    true
                });
                let on_key = Rc::clone(&on_confirm);
                dialog
                    .title("启用虚拟网卡需要管理员权限")
                    .child(
                        v_flex().gap_2().child(Label::new(
                            "将通过 Windows UAC 注册并启动 TsubasaXHelper 特权服务以接管 TUN 网卡与路由。",
                        )),
                    )
                    .button_props(
                        DialogButtonProps::default()
                            .show_cancel(true)
                            .on_ok(move |_, window, cx| on_key(window, cx)),
                    )
                    .footer(build_dialog_footer("取消", "授权并启用", on_confirm))
            });
            return;
        }
        self.controller.send(UiCommand::SetInboundMode(mode));
    }

    pub fn open_add_subscription_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.open_subscription_editor_dialog(None, window, cx);
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_subscription_editor_dialog(
        &mut self,
        existing: Option<SubscriptionSource>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let is_edit = existing.is_some();
        let initial_name = existing
            .as_ref()
            .map_or_else(String::new, |s| s.name.clone());
        let initial_url = existing
            .as_ref()
            .map_or_else(String::new, |s| s.url.clone());
        let initial_cadence = existing
            .as_ref()
            .map_or(SubscriptionCadence::Daily, |s| s.cadence);
        let initial_enabled = existing.as_ref().is_none_or(|s| s.enabled);

        let name_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("订阅名称")
                .default_value(initial_name)
        });
        let url_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("https://control.example.com/sub/<token>")
                .default_value(initial_url)
        });
        let cadence_state = cx.new(|_| initial_cadence);
        let enabled_state = cx.new(|_| initial_enabled);
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();
        let existing_rc = Rc::new(existing);
        let title = if is_edit {
            "编辑订阅"
        } else {
            "添加订阅"
        };
        let ok_label = if is_edit { "保存" } else { "添加并拉取" };

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                url_input.focus_handle(cx).focus(window, cx);
            }
            let cur_cadence = *cadence_state.read(cx);
            let cur_enabled = *enabled_state.read(cx);
            let cadence_idx = match cur_cadence {
                SubscriptionCadence::Manual => 0,
                SubscriptionCadence::Every6Hours => 1,
                SubscriptionCadence::Daily => 2,
                SubscriptionCadence::Weekly => 3,
            };
            let cadence_for_tab = cadence_state.clone();
            let enabled_for_sw = enabled_state.clone();

            let name_ok = name_input.clone();
            let url_ok = url_input.clone();
            let cadence_ok = cadence_state.clone();
            let enabled_ok = enabled_state.clone();
            let existing_ok = Rc::clone(&existing_rc);
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw_url = url_ok.read(cx).value().to_string();
                let trimmed_url = raw_url.trim();
                if !is_valid_http_url(trimmed_url) {
                    window.push_notification(
                        Notification::error("请输入有效的 http:// 或 https:// 订阅地址"),
                        cx,
                    );
                    return false;
                }
                let name_raw = name_ok.read(cx).value().to_string();
                let name = if name_raw.trim().is_empty() {
                    "新建订阅".to_string()
                } else {
                    name_raw.trim().to_string()
                };
                let cadence = *cadence_ok.read(cx);
                let enabled = *enabled_ok.read(cx);

                if let Some(prev) = existing_ok.as_ref().as_ref() {
                    let mut updated = prev.clone();
                    updated.name = name;
                    updated.url = trimmed_url.to_string();
                    updated.cadence = cadence;
                    updated.enabled = enabled;
                    ctrl_ok.send(UiCommand::UpdateSubscription(updated));
                    window.push_notification(Notification::success("订阅已保存"), cx);
                } else {
                    let mut source = SubscriptionSource::new(name, trimmed_url.to_string());
                    source.cadence = cadence;
                    source.enabled = enabled;
                    ctrl_ok.send(UiCommand::AddSubscription {
                        source,
                        refresh_now: enabled,
                    });
                }
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .w(px(460.0))
                .title(title)
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("名称").text_xs())
                                .child(Input::new(&name_input).small()),
                        )
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("订阅链接").text_xs())
                                .child(Input::new(&url_input).small()),
                        )
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("自动更新周期").text_xs())
                                .child(
                                    TabBar::new("sub-editor-cadence")
                                        .segmented()
                                        .small()
                                        .selected_index(cadence_idx)
                                        .on_click(move |idx: &usize, window, cx| {
                                            let next = match *idx {
                                                0 => SubscriptionCadence::Manual,
                                                1 => SubscriptionCadence::Every6Hours,
                                                3 => SubscriptionCadence::Weekly,
                                                _ => SubscriptionCadence::Daily,
                                            };
                                            cadence_for_tab.update(cx, |v, cx| {
                                                *v = next;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        })
                                        .child(Tab::new().label("手动"))
                                        .child(Tab::new().label("每 6 小时"))
                                        .child(Tab::new().label("每日"))
                                        .child(Tab::new().label("每周")),
                                ),
                        )
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .py_0p5()
                                .child(Label::new("启用此订阅").text_xs())
                                .child(
                                    Switch::new("sub-editor-enabled")
                                        .small()
                                        .checked(cur_enabled)
                                        .accessibility_label("启用此订阅")
                                        .on_change(move |checked: &bool, window, cx| {
                                            enabled_for_sw.update(cx, |v, cx| {
                                                *v = *checked;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        }),
                                ),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", ok_label, on_confirm))
        });
    }

    pub fn open_deep_link_confirmation_dialog(
        &self,
        raw_url: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match parse_deep_link_url(raw_url) {
            Ok(DeepLinkPayload::Node(node)) => {
                let title = format!("导入外部节点「{}」？", node.name);
                let mut detail = format!(
                    "服务器：{} · 传输：{}",
                    node.server,
                    node.transport.to_ascii_uppercase()
                );
                if node.obfs {
                    detail.push_str(" · 已启用混淆");
                }
                if let Some(look_summary) = format_node_look_summary(
                    &node.look,
                    &node.sni,
                    self.snapshot.config.settings.language,
                ) {
                    let _ = write!(detail, " · {look_summary}");
                }
                detail.push_str("\n确认将此通过外部链接传入的节点添加到本地配置？");
                let ctrl = self.controller.clone();
                let node_for_add = *node;
                self.confirm_action(
                    title,
                    detail,
                    "导入节点",
                    false,
                    window,
                    cx,
                    move || {
                        ctrl.send(UiCommand::AddNode(node_for_add.clone()));
                    },
                );
            }
            Ok(DeepLinkPayload::Subscription { url, name }) => {
                let title = format!("导入外部订阅「{name}」？");
                let detail = format!(
                    "订阅地址：{}\n确认添加该订阅并立即拉取节点列表？",
                    redact_text(&url)
                );
                let ctrl = self.controller.clone();
                self.confirm_action(
                    title,
                    detail,
                    "导入订阅",
                    false,
                    window,
                    cx,
                    move || {
                        let source = SubscriptionSource::new(name.clone(), url.clone());
                        ctrl.send(UiCommand::AddSubscription {
                            source,
                            refresh_now: true,
                        });
                    },
                );
            }
            Err(err) => {
                self.push_toast(
                    false,
                    &format!("外部链接无效：{}", redact_text(&err)),
                    window,
                    cx,
                );
            }
        }
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_service_status_sheet(&self, window: &mut Window, cx: &mut Context<Self>) {
        let entity = cx.entity().downgrade();
        let ctrl = self.controller.clone();
        // Trigger initial probe automatically if nothing has been tested yet.
        let untested = self
            .snapshot
            .service_probes
            .iter()
            .all(|p| matches!(p.status, ServiceProbeStatus::Untested));
        if untested && !self.snapshot.probing_services {
            self.controller.send(UiCommand::ProbeAllServices);
        }

        window.open_sheet(cx, move |sheet, _window, cx| {
            let (probes, probing) = entity.upgrade().map_or_else(
                || (Vec::new(), false),
                |e| {
                    let view = e.read(cx);
                    (
                        view.snapshot.service_probes.clone(),
                        view.snapshot.probing_services,
                    )
                },
            );
            let green = theme::connected_green(cx);
            let brand = theme::brand(cx);
            let warning = theme::warning_color(cx);
            let danger = cx.theme().danger;
            let row_hover = cx.theme().secondary;
            let ctrl_all = ctrl.clone();

            let top_action = h_flex()
                .w_full()
                .justify_between()
                .items_center()
                .pb_3()
                .child(
                    div()
                        .text_xs()
                        .text_color(cx.theme().muted_foreground)
                        .child("点击单项重新探测，或点击右上角全部测速"),
                )
                .child(if probing {
                    Spinner::new()
                        .with_size(Size::Small)
                        .color(brand)
                        .into_any_element()
                } else {
                    Button::new("sheet-probe-all")
                        .ghost()
                        .with_size(Size::Small)
                        .icon(LucideIcon::Zap)
                        .label("全部测速")
                        .on_click(move |_, _, _| {
                            ctrl_all.send(UiCommand::ProbeAllServices);
                        })
                        .into_any_element()
                });

            let total = probes.len();
            let mut list = grouped_card(cx);
            for (idx, item) in probes.into_iter().enumerate() {
                let (dot_color, val_color) = match item.status {
                    ServiceProbeStatus::Available { .. } => (green, cx.theme().foreground),
                    ServiceProbeStatus::OriginalsOnly { .. }
                    | ServiceProbeStatus::RegionUnsupported => (warning, warning),
                    ServiceProbeStatus::Blocked | ServiceProbeStatus::Failed => (danger, danger),
                    ServiceProbeStatus::Untested | ServiceProbeStatus::Checking => {
                        (cx.theme().muted_foreground, cx.theme().muted_foreground)
                    }
                };
                let row_flag = item
                    .region
                    .as_deref()
                    .and_then(|reg| circular_flag(reg, 14.0));
                let sub_text = match (item.region.as_deref(), item.exit_ip.as_deref()) {
                    (Some(reg), Some(ip)) => format!("{reg} · {ip}"),
                    (Some(reg), None) => reg.to_string(),
                    (None, Some(ip)) => ip.to_string(),
                    (None, None) => {
                        if item.id == "bilibili" {
                            "直连优先".to_string()
                        } else {
                            "按当前分流规则探测".to_string()
                        }
                    }
                };
                let status_el = if matches!(item.status, ServiceProbeStatus::Checking) {
                    Spinner::new()
                        .with_size(Size::XSmall)
                        .color(brand)
                        .into_any_element()
                } else {
                    div()
                        .font(theme::mono_font(cx))
                        .text_xs()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(val_color)
                        .child(item.status.display_text())
                        .into_any_element()
                };

                let ctrl_row = ctrl.clone();
                let svc_id = item.id.clone();
                let row_id = SharedString::from(format!("sheet-service-{}", item.id));
                let row_busy = probing || matches!(item.status, ServiceProbeStatus::Checking);
                let row_tip = if row_busy {
                    format!("正在检测 {}…", item.name)
                } else {
                    format!("{} · {sub_text}（点击重新探测）", item.name)
                };
                let mut row = h_flex()
                    .id(row_id)
                    .w_full()
                    .px_4()
                    .py_3()
                    .justify_between()
                    .items_center()
                    .gap_3()
                    .tooltip(move |window, cx| Tooltip::new(row_tip.clone()).build(window, cx))
                    .on_click(move |_, _, _| {
                        if !row_busy {
                            ctrl_row.send(UiCommand::ProbeSingleService(svc_id.clone()));
                        }
                    });
                if !row_busy {
                    row = row.hover(move |s| s.bg(row_hover));
                }
                row = row
                    .child(
                        h_flex()
                            .gap_3()
                            .items_center()
                            .min_w_0()
                            .child(
                                div()
                                    .relative()
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .flex_shrink_0()
                                    .size(px(34.0))
                                    .rounded(px(9.0))
                                    .bg(cx.theme().secondary)
                                    .font(theme::mono_font(cx))
                                    .text_xs()
                                    .font_weight(FontWeight::BOLD)
                                    .text_color(cx.theme().foreground)
                                    .child(item.badge)
                                    .child(
                                        div()
                                            .absolute()
                                            .right(px(-2.0))
                                            .bottom(px(-2.0))
                                            .child(status_dot(dot_color, 8.0, false)),
                                    ),
                            )
                            .child(
                                v_flex()
                                    .min_w_0()
                                    .gap_0p5()
                                    .child(
                                        div()
                                            .text_sm()
                                            .font_weight(FontWeight::MEDIUM)
                                            .text_color(cx.theme().foreground)
                                            .child(item.name),
                                    )
                                    .child(
                                        h_flex()
                                            .gap_1p5()
                                            .items_center()
                                            .min_w_0()
                                            .children(row_flag)
                                            .child(
                                                div()
                                                    .font(theme::mono_font(cx))
                                                    .text_xs()
                                                    .text_color(cx.theme().muted_foreground)
                                                    .truncate()
                                                    .child(sub_text),
                                            ),
                                    ),
                            ),
                    )
                    .child(status_el);

                if idx + 1 < total {
                    row = row.border_b_1().border_color(theme::hairline_color(cx));
                }
                list = list.child(row);
            }

            sheet
                .size(px(420.0))
                .overlay_closable(true)
                .title("服务状态")
                .child(v_flex().w_full().pb_4().child(top_action).child(list))
        });
    }
}

fn default_export_directory(fallback: &Path) -> PathBuf {
    if let Some(profile) = std::env::var_os("USERPROFILE") {
        let base = PathBuf::from(profile);
        for candidate in ["Desktop", "Downloads"] {
            let dir = base.join(candidate);
            if dir.is_dir() {
                return dir;
            }
        }
        if base.is_dir() {
            return base;
        }
    }
    fallback.to_path_buf()
}

fn suggested_diagnostics_filename() -> String {
    let now = time::OffsetDateTime::now_utc();
    format!(
        "tsubasax-diagnostics-{:04}{:02}{:02}-{:02}{:02}{:02}Z.zip",
        now.year(),
        u8::from(now.month()),
        now.day(),
        now.hour(),
        now.minute(),
        now.second(),
    )
}

fn ensure_zip_extension(path: PathBuf) -> PathBuf {
    if path
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("zip"))
    {
        return path;
    }
    let mut os = path.into_os_string();
    os.push(".zip");
    PathBuf::from(os)
}

impl Render for TsubasaXAppView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let (toolbar, page_content, page_owns_scroll) = match self.active_page {
            NavPage::Overview => (
                dashboard::render_toolbar(self, window, cx),
                dashboard::render_dashboard(self, window, cx).into_any_element(),
                false,
            ),
            NavPage::Policies => (
                Some(nodes::render_toolbar(self, window, cx)),
                nodes::render_nodes(self, window, cx).into_any_element(),
                false,
            ),
            NavPage::Machines => (
                Some(machines::render_toolbar(self, window, cx)),
                machines::render_machines(self, window, cx).into_any_element(),
                true,
            ),
            NavPage::Rules => (
                Some(rules::render_toolbar(self, window, cx)),
                rules::render_rules(self, window, cx).into_any_element(),
                true,
            ),
            NavPage::Connections => (
                Some(connections::render_toolbar(self, window, cx)),
                connections::render_connections(self, window, cx).into_any_element(),
                true,
            ),
            NavPage::Logs => (
                Some(logs::render_toolbar(self, window, cx)),
                logs::render_logs(self, window, cx).into_any_element(),
                true,
            ),
            NavPage::Settings => (
                None,
                settings::render_settings(self, window, cx).into_any_element(),
                true,
            ),
        };

        let pal = theme::palette(cx);
        let title_bar = self.render_title_bar(toolbar, cx);
        let sidebar = (!self.sidebar_collapsed).then(|| self.render_sidebar(cx));
        let content = if page_owns_scroll {
            div()
                .id("tsubasax-main-viewport")
                .flex()
                .flex_col()
                .flex_1()
                .h_full()
                .min_w_0()
                .min_h_0()
                .px(theme::layout::PAGE_PADDING_X)
                .pt(px(2.0))
                .pb(theme::layout::PAGE_PADDING_BOTTOM)
                .child(page_content)
                .into_any_element()
        } else {
            div()
                .id("tsubasax-main-scroll")
                .flex_1()
                .h_full()
                .min_w_0()
                .min_h_0()
                .overflow_y_scrollbar()
                .px(theme::layout::PAGE_PADDING_X)
                .pt(px(2.0))
                .pb(theme::layout::PAGE_PADDING_BOTTOM)
                .child(page_content)
                .into_any_element()
        };

        let root = v_flex()
            .relative()
            .size_full()
            .bg(pal.canvas)
            .text_color(pal.text_primary)
            .font(theme::ui_font(cx));
        let banner = self.render_action_banner(cx);
        self.root_key_handlers(root, cx)
            .child(title_bar)
            .child(
                h_flex()
                    .flex_1()
                    .min_h_0()
                    .w_full()
                    .children(sidebar)
                    .child(content),
            )
            .children(banner)
    }
}
