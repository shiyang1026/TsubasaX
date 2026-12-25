pub mod components;
pub mod connections;
pub mod dashboard;
pub mod logs_settings;
pub mod nodes;
pub mod rules;
pub mod setup_wizard;
pub mod theme;

use std::cell::Cell;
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
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    ActiveTheme as _, Icon, Sizable as _, Size, TitleBar, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    App, AppContext as _, Context, Entity, Focusable as _, FontWeight, InteractiveElement as _,
    IntoElement, MouseButton, ParentElement as _, Render, SharedString,
    StatefulInteractiveElement as _, Styled as _, Subscription, Window, WindowVisibility, div, img,
    px,
};

use crate::diagnostics::LogLevel;
use crate::i18n::{TextKey, t};
use crate::model::{
    GROUP_AI, GROUP_DEFAULT, GROUP_DIRECT_CN, OUTBOUND_DIRECT, RuleMatcherKind, SubscriptionSource,
    TsubasaNode, UiInboundMode, UserRule, is_valid_ip_cidr,
};
use crate::platform_win::{self, TrayAction, WindowsTray};
use crate::runtime::{AppController, RuntimeSnapshot, UiCommand};
use crate::service_probe::ServiceProbeStatus;
use crate::tsubasa_uri::{parse_host_port_strict, parse_tsubasa_uri};
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, circular_flag, grouped_card, status_dot,
};
pub use crate::ui::theme::{apply_font_size, apply_theme_preference};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NavPage {
    Dashboard,
    Nodes,
    Rules,
    Connections,
    LogsSettings,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RequestsTab {
    Connections,
    Logs,
}

pub struct TsubasaXAppView {
    pub controller: AppController,
    pub snapshot: RuntimeSnapshot,
    pub active_page: NavPage,
    pub sidebar_collapsed: bool,
    pub selected_node_group: Option<String>,
    pub requests_tab: RequestsTab,
    pub log_filter_level: LogLevel,
    pub conn_search_input: Entity<InputState>,
    pub log_search_input: Entity<InputState>,
    tray: Option<WindowsTray>,
    last_revision: u64,
    last_notice_seq: u64,
    last_uptime_sec: Option<u64>,
    allow_close: bool,
    window_minimized: bool,
    _subscriptions: Vec<Subscription>,
}

impl TsubasaXAppView {
    pub fn new(
        controller: AppController,
        start_minimized: bool,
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
            cx.new(|cx| InputState::new(window, cx).placeholder("搜索域名 / 进程 / 规则…"));
        let log_search_input = cx.new(|cx| InputState::new(window, cx).placeholder("搜索日志…"));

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

        let view = Self {
            controller,
            snapshot,
            active_page: NavPage::Dashboard,
            sidebar_collapsed: false,
            selected_node_group: None,
            requests_tab: RequestsTab::Connections,
            log_filter_level: LogLevel::Info,
            conn_search_input,
            log_search_input,
            tray,
            last_revision,
            last_notice_seq: 0,
            last_uptime_sec: None,
            allow_close: false,
            window_minimized: start_minimized,
            _subscriptions: vec![sub_conn, sub_log, sub_visibility, sub_appearance],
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
            loop {
                cx.background_executor()
                    .timer(Duration::from_millis(250))
                    .await;
                let keep_going = weak_this
                    .update_in(cx, |this, window, cx| {
                        this.tick_sync(window, cx);
                    })
                    .is_ok();
                if !keep_going {
                    break;
                }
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
            if !self.window_minimized {
                self.flush_pending_notice(window, cx);
                needs_notify = true;
            }
        }

        for action in WindowsTray::poll_actions() {
            self.handle_tray_action(action, window, cx);
            needs_notify = true;
        }

        if !self.window_minimized && self.active_page == NavPage::Dashboard {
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
        let name_input = cx.new(|cx| InputState::new(window, cx).placeholder("订阅名称"));
        let url_input = cx.new(|cx| {
            InputState::new(window, cx).placeholder("https://control.example.com/sub/<token>")
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                url_input.focus_handle(cx).focus(window, cx);
            }
            let name_ok = name_input.clone();
            let url_ok = url_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw_url = url_ok.read(cx).value().to_string();
                let trimmed_url = raw_url.trim();
                if trimmed_url.is_empty()
                    || (!trimmed_url.starts_with("https://") && !trimmed_url.starts_with("http://"))
                {
                    window.push_notification(
                        Notification::error("请输入有效的 http:// 或 https:// 订阅地址"),
                        cx,
                    );
                    return false;
                }
                let name_raw = name_ok.read(cx).value().to_string();
                let name = if name_raw.trim().is_empty() {
                    "默认订阅".to_string()
                } else {
                    name_raw.trim().to_string()
                };
                let source = SubscriptionSource::new(name, trimmed_url.to_string());
                ctrl_ok.send(UiCommand::AddSubscription {
                    source,
                    refresh_now: true,
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("添加订阅")
                .child(
                    v_flex()
                        .gap_3()
                        .child(Label::new("名称").text_xs())
                        .child(Input::new(&name_input))
                        .child(Label::new("订阅链接").text_xs())
                        .child(Input::new(&url_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "添加并拉取", on_confirm))
        });
    }

    pub fn open_import_uri_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let uri_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("tsubasa://password@host:port?transport=auto&obfs=tls#HK-01")
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                uri_input.focus_handle(cx).focus(window, cx);
            }
            let uri_ok = uri_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = uri_ok.read(cx).value().to_string();
                match parse_tsubasa_uri(&raw) {
                    Ok(node) => {
                        ctrl_ok.send(UiCommand::AddNode(node));
                        window.push_notification(Notification::success("已导入节点"), cx);
                        true
                    }
                    Err(err) => {
                        window.push_notification(Notification::error(err.to_string()), cx);
                        false
                    }
                }
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("导入 tsubasa:// 链接")
                .child(Input::new(&uri_input))
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "导入", on_confirm))
        });
    }

    pub fn open_manual_node_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let name_in = cx.new(|cx| InputState::new(window, cx).placeholder("HK-01"));
        let server_in = cx.new(|cx| InputState::new(window, cx).placeholder("host:port"));
        let pwd_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("PSK / 密码")
                .masked(true)
        });
        let sni_in = cx.new(|cx| InputState::new(window, cx).placeholder("可选 SNI"));
        let pin_in = cx.new(|cx| InputState::new(window, cx).placeholder("可选 SHA-256 指纹"));
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                name_in.focus_handle(cx).focus(window, cx);
            }
            let n_ok = name_in.clone();
            let s_ok = server_in.clone();
            let p_ok = pwd_in.clone();
            let sni_ok = sni_in.clone();
            let pin_ok = pin_in.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let server_raw = s_ok.read(cx).value().to_string();
                let server = match parse_host_port_strict(&server_raw) {
                    Ok(s) => s,
                    Err(err) => {
                        window.push_notification(Notification::error(err.to_string()), cx);
                        return false;
                    }
                };
                let password = p_ok.read(cx).value().to_string();
                if password.trim().is_empty() {
                    window.push_notification(Notification::error("节点密码不能为空"), cx);
                    return false;
                }
                let pin_raw = pin_ok.read(cx).value().to_string();
                let pin = match crate::tsubasa_uri::normalize_tls_pin(&pin_raw) {
                    Ok(p) => p,
                    Err(err) => {
                        window.push_notification(Notification::error(err.to_string()), cx);
                        return false;
                    }
                };
                let name_raw = n_ok.read(cx).value().to_string();
                let name = if name_raw.trim().is_empty() {
                    server.clone()
                } else {
                    name_raw.trim().to_string()
                };
                let mut node = TsubasaNode::new(name, server, password);
                node.sni = sni_ok.read(cx).value().trim().to_string();
                node.pin = pin;
                node.transport = "auto".to_string();

                ctrl_ok.send(UiCommand::AddNode(node));
                window.push_notification(Notification::success("节点已添加"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("手动添加节点")
                .child(
                    v_flex()
                        .gap_2p5()
                        .child(Label::new("名称").text_xs())
                        .child(Input::new(&name_in))
                        .child(Label::new("服务器地址").text_xs())
                        .child(Input::new(&server_in))
                        .child(Label::new("密码").text_xs())
                        .child(Input::new(&pwd_in))
                        .child(Label::new("SNI").text_xs())
                        .child(Input::new(&sni_in))
                        .child(Label::new("TLS Pin").text_xs())
                        .child(Input::new(&pin_in)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "添加", on_confirm))
        });
    }

    pub fn open_add_rule_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let kind_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("DOMAIN-SUFFIX / DOMAIN / IP-CIDR / PROCESS-NAME")
                .default_value("DOMAIN-SUFFIX")
        });
        let pattern_in = cx.new(|cx| {
            InputState::new(window, cx).placeholder("openai.com / 10.0.0.0/8 / chrome.exe")
        });
        let outbound_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("默认出口 / AI 专线 / 国内直连 / direct / REJECT")
                .default_value(GROUP_DEFAULT)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                pattern_in.focus_handle(cx).focus(window, cx);
            }
            let k_ok = kind_in.clone();
            let p_ok = pattern_in.clone();
            let o_ok = outbound_in.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let cfg = ctrl_ok.snapshot().config;
                match validate_and_build_user_rule(
                    &k_ok.read(cx).value(),
                    &p_ok.read(cx).value(),
                    &o_ok.read(cx).value(),
                    &cfg,
                ) {
                    Ok(rule) => {
                        ctrl_ok.send(UiCommand::AddRule(rule));
                        window.push_notification(Notification::success("已添加规则"), cx);
                        true
                    }
                    Err(err_msg) => {
                        window.push_notification(Notification::error(err_msg), cx);
                        false
                    }
                }
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("添加分流规则")
                .child(
                    v_flex()
                        .gap_2p5()
                        .child(Label::new("类型").text_xs())
                        .child(Input::new(&kind_in))
                        .child(Label::new("匹配值").text_xs())
                        .child(Input::new(&pattern_in))
                        .child(
                            Label::new(format!(
                                "策略（{GROUP_DEFAULT} / {GROUP_AI} / {GROUP_DIRECT_CN} / {OUTBOUND_DIRECT} / REJECT）"
                            ))
                            .text_xs(),
                        )
                        .child(Input::new(&outbound_in)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "添加", on_confirm))
        });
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
            let gold = theme::gold_accent(cx);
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
                        .color(gold)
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
                    | ServiceProbeStatus::RegionUnsupported => (gold, gold),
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
                        .color(gold)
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

    #[allow(clippy::too_many_lines)]
    fn render_sidebar(&self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let lang = self.snapshot.config.settings.language;
        let collapsed = self.sidebar_collapsed;
        let active_page = self.active_page;
        let gold = theme::gold_accent(cx);
        let items = [
            (
                NavPage::Dashboard,
                LucideIcon::LayoutDashboard,
                t(lang, TextKey::NavDashboard),
            ),
            (
                NavPage::Nodes,
                LucideIcon::Globe,
                t(lang, TextKey::NavNodes),
            ),
            (
                NavPage::Rules,
                LucideIcon::Shield,
                t(lang, TextKey::NavRules),
            ),
            (
                NavPage::Connections,
                LucideIcon::ArrowUpDown,
                t(lang, TextKey::NavConnections),
            ),
            (
                NavPage::LogsSettings,
                LucideIcon::Settings,
                t(lang, TextKey::NavLogsSettings),
            ),
        ];

        let mut nav_col = v_flex().w_full().gap_1p5();
        for (idx, (page, icon, label)) in items.into_iter().enumerate() {
            let is_active = active_page == page;
            let row_bg = if is_active {
                cx.theme().sidebar_accent
            } else {
                cx.theme().transparent
            };
            let hover_bg = cx.theme().sidebar_accent;
            let fg = if is_active {
                cx.theme().foreground
            } else {
                cx.theme().muted_foreground
            };

            let mut item = h_flex()
                .id(("nav-rail-item", idx))
                .w_full()
                .h(px(40.0))
                .px_3()
                .gap_3()
                .rounded(px(10.0))
                .items_center()
                .bg(row_bg)
                .text_color(fg)
                .hover(move |s| s.bg(hover_bg))
                .on_click(cx.listener(move |this, _, _, cx| {
                    this.active_page = page;
                    cx.notify();
                }));

            if collapsed {
                item = item
                    .justify_center()
                    .px_0()
                    .tooltip(move |window, cx| Tooltip::new(label).build(window, cx));
            }

            item = item.child(
                div()
                    .text_color(if is_active { gold } else { fg })
                    .child(Icon::new(icon).with_size(Size::Small)),
            );

            if !collapsed {
                item = item.child(
                    div()
                        .text_sm()
                        .font_weight(if is_active {
                            FontWeight::SEMIBOLD
                        } else {
                            FontWeight::MEDIUM
                        })
                        .child(label),
                );
            }

            nav_col = nav_col.child(item);
        }

        let footer = if collapsed {
            div().into_any_element()
        } else {
            h_flex()
                .w_full()
                .px_3()
                .py_2()
                .justify_between()
                .items_center()
                .child(
                    h_flex()
                        .gap_2()
                        .items_center()
                        .child(status_dot(
                            if self.snapshot.proxy_running {
                                theme::connected_green(cx)
                            } else {
                                cx.theme().muted_foreground
                            },
                            6.0,
                            false,
                        ))
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_xs()
                                .text_color(cx.theme().muted_foreground)
                                .child(format!(":{}", self.snapshot.config.settings.mixed_port)),
                        ),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_xs()
                        .text_color(cx.theme().muted_foreground)
                        .child(format!("v{}", env!("CARGO_PKG_VERSION"))),
                )
                .into_any_element()
        };

        v_flex()
            .w(px(if collapsed { 64.0 } else { 200.0 }))
            .h_full()
            .flex_shrink_0()
            .px_2p5()
            .py_4()
            .justify_between()
            .bg(cx.theme().sidebar)
            .border_r_1()
            .border_color(cx.theme().sidebar_border)
            .child(nav_col)
            .child(footer)
    }
}

fn validate_and_build_user_rule(
    kind_raw: &str,
    pattern_raw: &str,
    outbound_raw: &str,
    cfg: &crate::model::AppConfig,
) -> Result<UserRule, String> {
    let kind = match kind_raw.trim().to_ascii_uppercase().as_str() {
        "DOMAIN" => RuleMatcherKind::Domain,
        "DOMAIN-SUFFIX" => RuleMatcherKind::DomainSuffix,
        "DOMAIN-KEYWORD" => RuleMatcherKind::DomainKeyword,
        "DOMAIN-REGEX" => RuleMatcherKind::DomainRegex,
        "IP-CIDR" => RuleMatcherKind::IpCidr,
        "PROCESS-NAME" => RuleMatcherKind::ProcessName,
        _ => {
            return Err(
                "不支持的规则类型，请填写 DOMAIN-SUFFIX / DOMAIN / IP-CIDR / PROCESS-NAME 等"
                    .to_string(),
            );
        }
    };
    let pattern = pattern_raw.trim().to_string();
    if pattern.is_empty() {
        return Err("规则匹配值不能为空".to_string());
    }
    if kind == RuleMatcherKind::IpCidr && !is_valid_ip_cidr(&pattern) {
        return Err("IP-CIDR 格式无效，例如 10.0.0.0/8 或 2001:db8::/32".to_string());
    }
    let outbound_trimmed = outbound_raw.trim();
    let reject = outbound_trimmed.eq_ignore_ascii_case("REJECT");
    let outbound = if reject {
        "REJECT".to_string()
    } else if outbound_trimmed.is_empty() {
        GROUP_DEFAULT.to_string()
    } else if outbound_trimmed.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        OUTBOUND_DIRECT.to_string()
    } else {
        outbound_trimmed.to_string()
    };
    if !reject && !cfg.is_valid_rule_outbound(&outbound) {
        return Err(format!(
            "未知目标策略：{outbound}（请填写 {GROUP_DEFAULT} / {GROUP_AI} / {GROUP_DIRECT_CN} / {OUTBOUND_DIRECT} / REJECT 或已存在的节点名）"
        ));
    }
    Ok(UserRule::new(kind, pattern, outbound, reject))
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
        let busy_label =
            self.snapshot.busy_message.clone().or_else(|| {
                (!self.snapshot.testing_nodes.is_empty()).then(|| "正在测速…".to_string())
            });
        let busy_pill = busy_label.map(|msg| {
            h_flex()
                .ml_3()
                .px_2p5()
                .py_0p5()
                .gap_1p5()
                .rounded_full()
                .items_center()
                .bg(cx.theme().secondary)
                .child(
                    Spinner::new()
                        .with_size(Size::XSmall)
                        .color(theme::gold_accent(cx)),
                )
                .child(
                    div()
                        .text_xs()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(cx.theme().muted_foreground)
                        .child(msg),
                )
        });

        let title_bar = TitleBar::new().child(
            h_flex()
                .h_full()
                .items_center()
                .gap_2()
                .pl_1()
                .child(
                    // TitleBar marks its drag bar as WindowControlArea::Drag; on Windows,
                    // WM_NCLBUTTONDOWN(HTCAPTION) enters the OS move loop unless MouseDown
                    // stops propagation after the child Button captures the press.
                    div()
                        .on_mouse_down(MouseButton::Left, |_, _, cx| {
                            cx.stop_propagation();
                        })
                        .on_mouse_up(MouseButton::Left, |_, _, cx| {
                            cx.stop_propagation();
                        })
                        .child(
                            Button::new("sidebar-collapse-btn")
                                .ghost()
                                .with_size(Size::XSmall)
                                .icon(LucideIcon::PanelLeft)
                                .tooltip(if self.sidebar_collapsed {
                                    "展开侧边栏"
                                } else {
                                    "折叠侧边栏"
                                })
                                .accessibility_label("Toggle sidebar")
                                .on_click(cx.listener(|this, _, _, cx| {
                                    this.sidebar_collapsed = !this.sidebar_collapsed;
                                    cx.notify();
                                })),
                        ),
                )
                .child(img("brand/tsubasax-icon.png").size(px(18.0)))
                .child(
                    div()
                        .text_xs()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(cx.theme().muted_foreground)
                        .child("TsubasaX"),
                )
                .children(busy_pill),
        );

        let sidebar = self.render_sidebar(cx);
        let page_content = match self.active_page {
            NavPage::Dashboard => dashboard::render_dashboard(self, window, cx).into_any_element(),
            NavPage::Nodes => nodes::render_nodes(self, window, cx).into_any_element(),
            NavPage::Rules => rules::render_rules(self, window, cx).into_any_element(),
            NavPage::Connections => {
                connections::render_connections(self, window, cx).into_any_element()
            }
            NavPage::LogsSettings => {
                logs_settings::render_logs_settings(self, window, cx).into_any_element()
            }
        };

        v_flex()
            .size_full()
            .bg(cx.theme().background)
            .text_color(cx.theme().foreground)
            .font(theme::ui_font(cx))
            .child(title_bar)
            .child(
                h_flex().flex_1().min_h_0().w_full().child(sidebar).child(
                    div()
                        .id("tsubasax-main-scroll")
                        .flex_1()
                        .h_full()
                        .min_w_0()
                        .min_h_0()
                        .overflow_y_scrollbar()
                        .px_7()
                        .py_5()
                        .child(page_content),
                ),
            )
    }
}
