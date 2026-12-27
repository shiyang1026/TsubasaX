use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::notification::Notification;
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::{Icon, Sizable as _, Size, TitleBar, WindowExt as _, h_flex, v_flex};
use gpui_kit::{
    AnyElement, App, ClipboardItem, Context, Div, Focusable as _, FontWeight,
    InteractiveElement as _, IntoElement, KeyBinding, MouseButton, ParentElement as _,
    SharedString, StatefulInteractiveElement as _, Styled as _, Window, actions, div, img,
    prelude::FluentBuilder as _, px,
};

use crate::i18n::{TextKey, t};
use crate::ipc_bridge::UiConnectionState;
use crate::model::{UiInboundMode, shell_proxy_command};
use crate::runtime::{RuntimeSnapshot, UiCommand};
use crate::ui::theme::{self, TextRole, layout, text_size};
use crate::ui::{NavPage, PolicySegment, RuleSegment, TsubasaXAppView};

pub const APP_KEY_CONTEXT: &str = "TsubasaXApp";
const GLOBAL_SHORTCUT_CONTEXT: &str = "TsubasaXApp && !Input";

actions!(
    tsubasax,
    [
        ShowOverview,
        ShowPolicies,
        ShowMachines,
        ShowRules,
        ShowConnections,
        ShowLogs,
        OpenSettings,
        ToggleSidebar,
        ToggleProxy,
        RefreshSubscriptions,
        TestAllNodes,
        CopyShellCommand,
        RepairNetwork,
        FocusSearch,
        DisconnectAllConnections,
    ]
);

// Ctrl+Alt chords are avoided because Windows maps AltGr to Ctrl+Alt on many layouts.
// Global navigation/command chords exclude `Input` so typing inside search bars or dialogs
// is never hijacked; `Ctrl+F` stays active in `TsubasaXApp` to refocus the page search field.
pub fn bind_keys(cx: &mut App) {
    let global = Some(GLOBAL_SHORTCUT_CONTEXT);
    let app = Some(APP_KEY_CONTEXT);
    cx.bind_keys([
        KeyBinding::new("ctrl-1", ShowOverview, global),
        KeyBinding::new("ctrl-2", ShowPolicies, global),
        KeyBinding::new("ctrl-3", ShowMachines, global),
        KeyBinding::new("ctrl-4", ShowRules, global),
        KeyBinding::new("ctrl-5", ShowConnections, global),
        KeyBinding::new("ctrl-6", ShowLogs, global),
        KeyBinding::new("ctrl-,", OpenSettings, global),
        KeyBinding::new("ctrl-b", ToggleSidebar, global),
        KeyBinding::new("ctrl-k", ToggleProxy, global),
        KeyBinding::new("ctrl-r", RefreshSubscriptions, global),
        KeyBinding::new("f5", RefreshSubscriptions, global),
        KeyBinding::new("ctrl-shift-t", TestAllNodes, global),
        KeyBinding::new("ctrl-shift-c", CopyShellCommand, global),
        KeyBinding::new("ctrl-shift-f", RepairNetwork, global),
        KeyBinding::new("ctrl-f", FocusSearch, app),
        KeyBinding::new("ctrl-shift-x", DisconnectAllConnections, global),
    ]);
}

/// Lifecycle summary shown under the brand name, mirroring `MacSidebarCard` copy.
#[must_use]
pub fn lifecycle_summary(snap: &RuntimeSnapshot) -> (String, LifecycleTone) {
    let lang = snap.config.settings.language;
    if matches!(snap.helper_state, UiConnectionState::Error(_)) {
        return (
            t(lang, TextKey::StatusError).to_string(),
            LifecycleTone::Danger,
        );
    }
    if snap.proxy_running {
        if snap.config.is_mesh_only_mode() {
            return (
                t(lang, TextKey::StatusMeshOnly).to_string(),
                LifecycleTone::Connected,
            );
        }
        let inbound = match snap.config.settings.inbound_mode {
            UiInboundMode::SystemProxy => t(lang, TextKey::InboundSystemProxy),
            UiInboundMode::Tun => t(lang, TextKey::InboundTun),
        };
        return (
            format!("{} · {inbound}", t(lang, TextKey::StatusConnected)),
            LifecycleTone::Connected,
        );
    }
    if snap.busy_message.is_some() {
        return (
            t(lang, TextKey::StatusConnecting).to_string(),
            LifecycleTone::Transitioning,
        );
    }
    (
        t(lang, TextKey::StatusDisconnected).to_string(),
        LifecycleTone::Idle,
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LifecycleTone {
    Connected,
    Transitioning,
    Danger,
    Idle,
}

fn tone_color(tone: LifecycleTone, cx: &App) -> gpui_kit::Hsla {
    let pal = theme::palette(cx);
    match tone {
        LifecycleTone::Connected => pal.connected,
        LifecycleTone::Transitioning => pal.brand,
        LifecycleTone::Danger => pal.danger,
        LifecycleTone::Idle => pal.text_tertiary,
    }
}

/// Wraps an interactive control placed in the title bar drag region. Stopping `MouseDown`
/// prevents Windows caption hit-testing from swallowing clicks or opening the system menu on
/// right-click, while leaving `MouseUp` untouched so text selection inside search inputs completes.
#[must_use]
pub fn title_bar_control(child: impl IntoElement) -> Div {
    div()
        .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
        .on_mouse_down(MouseButton::Right, |_, _, cx| cx.stop_propagation())
        .child(child)
}

#[derive(Clone, Copy)]
struct NavItem {
    page: NavPage,
    icon: LucideIcon,
    label: &'static str,
    id: &'static str,
}

impl TsubasaXAppView {
    pub(crate) fn set_page(&mut self, page: NavPage, cx: &mut Context<Self>) {
        if self.active_page != page {
            self.active_page = page;
            cx.notify();
        }
    }

    pub(crate) fn toggle_sidebar(&mut self, cx: &mut Context<Self>) {
        self.sidebar_collapsed = !self.sidebar_collapsed;
        let collapsed = self.sidebar_collapsed;
        self.controller
            .send(UiCommand::UpdateSettings(Box::new(move |s| {
                s.sidebar_collapsed = collapsed;
            })));
        cx.notify();
    }

    pub(crate) fn notify_info(msg: impl Into<SharedString>, window: &mut Window, cx: &mut App) {
        window.push_notification(Notification::info(msg.into()), cx);
    }

    pub(crate) fn notify_warning(msg: impl Into<SharedString>, window: &mut Window, cx: &mut App) {
        window.push_notification(Notification::warning(msg.into()), cx);
    }

    pub(crate) fn copy_shell_command(&self, window: &mut Window, cx: &mut App) {
        let settings = &self.snapshot.config.settings;
        let format = settings.shell_export_format;
        let command = shell_proxy_command(format, &format!("127.0.0.1:{}", settings.mixed_port));
        cx.write_to_clipboard(ClipboardItem::new_string(command));
        window.push_notification(
            Notification::success(format!("已复制终端代理环境变量命令（{}）", format.label())),
            cx,
        );
    }

    pub(crate) fn request_toggle_proxy(&self, window: &mut Window, cx: &mut App) {
        if self.snapshot.busy_message.is_some() {
            return;
        }
        if !self.snapshot.proxy_running && !self.snapshot.config.can_start_core() {
            Self::notify_warning("请先导入至少一个节点或启用设备组网", window, cx);
            return;
        }
        self.controller.send(UiCommand::ToggleProxy);
    }

    pub(crate) fn request_refresh_subscriptions(&self, window: &mut Window, cx: &mut App) {
        if self.snapshot.config.subscriptions.is_empty() {
            Self::notify_info("暂无可刷新的订阅源", window, cx);
            return;
        }
        if self.snapshot.busy_message.is_none() {
            self.controller.send(UiCommand::RefreshAllSubscriptions);
        }
    }

    pub(crate) fn request_test_all_nodes(&self, window: &mut Window, cx: &mut App) {
        if !self.snapshot.config.has_nodes() {
            Self::notify_warning("请先导入至少一个节点", window, cx);
            return;
        }
        if self.snapshot.testing_nodes.is_empty() {
            self.controller.send(UiCommand::TestAllDelays);
        }
    }

    pub(crate) fn request_disconnect_all(&self, window: &mut Window, cx: &mut Context<Self>) {
        let count = self.snapshot.connections.len();
        if count == 0 {
            return;
        }
        let ctrl = self.controller.clone();
        self.confirm_action(
            format!("断开全部 {count} 条活跃连接？"),
            "正在传输中的下载或长连接将被立即中断。",
            "断开全部",
            true,
            window,
            cx,
            move || ctrl.send(UiCommand::DisconnectAllConnections),
        );
    }

    fn has_modal_overlay(window: &mut Window, cx: &mut App) -> bool {
        window.has_active_dialog(cx) || window.has_active_sheet(cx)
    }

    fn can_dispatch_global_shortcut(window: &mut Window, cx: &mut App) -> bool {
        !Self::has_modal_overlay(window, cx) && !window.has_focused_input(cx)
    }

    fn focus_page_search(&self, window: &mut Window, cx: &mut Context<Self>) {
        if Self::has_modal_overlay(window, cx) {
            return;
        }
        let target = match self.active_page {
            NavPage::Connections => Some(&self.conn_search_input),
            NavPage::Logs => Some(&self.log_search_input),
            NavPage::Rules if self.rule_segment == RuleSegment::Custom => {
                Some(&self.rule_search_input)
            }
            NavPage::Policies if self.policy_segment == PolicySegment::Groups => {
                Some(&self.node_filter_input)
            }
            NavPage::Overview
            | NavPage::Policies
            | NavPage::Machines
            | NavPage::Rules
            | NavPage::Settings => None,
        };
        if let Some(input) = target {
            input.focus_handle(cx).focus(window, cx);
        }
    }

    pub(crate) fn root_key_handlers(&self, root: Div, cx: &mut Context<Self>) -> Div {
        root.key_context(APP_KEY_CONTEXT)
            .track_focus(&self.focus_handle)
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _, window, cx| {
                    if !this.focus_handle.contains_focused(window, cx) {
                        this.focus_handle.focus(window, cx);
                    }
                }),
            )
            .on_action(cx.listener(|this, _: &ShowOverview, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Overview, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ShowPolicies, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Policies, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ShowMachines, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Machines, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ShowRules, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Rules, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ShowConnections, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Connections, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ShowLogs, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Logs, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &OpenSettings, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.set_page(NavPage::Settings, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ToggleSidebar, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.toggle_sidebar(cx);
                }
            }))
            .on_action(cx.listener(|this, _: &ToggleProxy, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.request_toggle_proxy(window, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &RefreshSubscriptions, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.request_refresh_subscriptions(window, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &TestAllNodes, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.request_test_all_nodes(window, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &CopyShellCommand, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.copy_shell_command(window, cx);
                }
            }))
            .on_action(cx.listener(|this, _: &RepairNetwork, window, cx| {
                if Self::can_dispatch_global_shortcut(window, cx) {
                    this.controller.send(UiCommand::RepairNetwork);
                }
            }))
            .on_action(cx.listener(|this, _: &FocusSearch, window, cx| {
                this.focus_page_search(window, cx);
            }))
            .on_action(
                cx.listener(|this, _: &DisconnectAllConnections, window, cx| {
                    if Self::can_dispatch_global_shortcut(window, cx)
                        && this.active_page == NavPage::Connections
                    {
                        this.request_disconnect_all(window, cx);
                    }
                }),
            )
    }

    pub(crate) fn render_title_bar(
        &self,
        toolbar: Option<AnyElement>,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let pal = theme::palette(cx);
        let busy_label =
            self.snapshot.busy_message.clone().or_else(|| {
                (!self.snapshot.testing_nodes.is_empty()).then(|| "正在测速…".to_string())
            });
        let busy_pill = busy_label.map(|msg| {
            h_flex()
                .ml_2()
                .px_2p5()
                .py_0p5()
                .gap_1p5()
                .rounded_full()
                .items_center()
                .bg(pal.subtle_fill)
                .child(Spinner::new().with_size(Size::XSmall).color(pal.brand))
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_secondary)
                        .child(msg),
                )
        });

        let toggle_tip = if self.sidebar_collapsed {
            "显示侧边栏 (Ctrl+B)"
        } else {
            "隐藏侧边栏 (Ctrl+B)"
        };
        let mut leading =
            h_flex()
                .h_full()
                .min_w_0()
                .items_center()
                .gap_2()
                .child(title_bar_control(
                    Button::new("sidebar-toggle-btn")
                        .ghost()
                        .with_size(Size::Small)
                        .icon(LucideIcon::PanelLeft)
                        .tooltip(toggle_tip)
                        .accessibility_label(toggle_tip)
                        .on_click(cx.listener(|this, _, _, cx| this.toggle_sidebar(cx))),
                ));
        if self.sidebar_collapsed {
            leading = leading
                .child(
                    img("brand/tsubasax-icon.png")
                        .size(px(18.0))
                        .flex_shrink_0(),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Nav))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child("TsubasaX"),
                );
        }
        let leading = leading.children(busy_pill);

        let trailing = h_flex()
            .h_full()
            .min_w_0()
            .flex_shrink(1.0)
            .items_center()
            .pr_2()
            .children(toolbar.map(title_bar_control));

        TitleBar::new()
            .h(layout::TITLE_BAR_HEIGHT)
            .child(leading)
            .child(trailing)
    }

    #[allow(clippy::too_many_lines)]
    pub(crate) fn render_sidebar(&self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let lang = self.snapshot.config.settings.language;
        let pal = theme::palette(cx);
        let (summary, tone) = lifecycle_summary(&self.snapshot);
        let dot = tone_color(tone, cx);

        let brand = h_flex()
            .px(px(14.0))
            .pt(px(14.0))
            .pb(px(14.0))
            .gap(px(9.0))
            .items_center()
            .child(
                img("brand/tsubasax-icon.png")
                    .size(px(26.0))
                    .rounded(px(6.0))
                    .flex_shrink_0(),
            )
            .child(
                v_flex()
                    .min_w_0()
                    .gap(px(1.0))
                    .child(
                        div()
                            .text_size(text_size(TextRole::Nav))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(pal.text_primary)
                            .child("TsubasaX"),
                    )
                    .child(
                        h_flex()
                            .gap(px(5.0))
                            .items_center()
                            .min_w_0()
                            .child(div().size(px(6.0)).rounded_full().bg(dot).flex_shrink_0())
                            .child(
                                div()
                                    .min_w_0()
                                    .truncate()
                                    .text_size(text_size(TextRole::Micro))
                                    .text_color(pal.text_secondary)
                                    .child(summary),
                            ),
                    ),
            );

        let items = [
            NavItem {
                page: NavPage::Overview,
                icon: LucideIcon::Gauge,
                label: t(lang, TextKey::NavOverview),
                id: "nav-overview",
            },
            NavItem {
                page: NavPage::Policies,
                icon: LucideIcon::Layers,
                label: t(lang, TextKey::NavPolicies),
                id: "nav-policies",
            },
            NavItem {
                page: NavPage::Machines,
                icon: LucideIcon::Server,
                label: t(lang, TextKey::NavMachines),
                id: "nav-machines",
            },
            NavItem {
                page: NavPage::Rules,
                icon: LucideIcon::GitBranch,
                label: t(lang, TextKey::NavRules),
                id: "nav-rules",
            },
            NavItem {
                page: NavPage::Connections,
                icon: LucideIcon::Waypoints,
                label: t(lang, TextKey::NavConnections),
                id: "nav-connections",
            },
            NavItem {
                page: NavPage::Logs,
                icon: LucideIcon::ScrollText,
                label: t(lang, TextKey::NavLogs),
                id: "nav-logs",
            },
        ];

        let connection_count = self
            .snapshot
            .proxy_running
            .then_some(self.snapshot.connections.len())
            .filter(|count| *count > 0);

        let mut nav = v_flex().w_full().px(px(8.0)).gap(px(3.0));
        for item in items {
            let trailing = (item.page == NavPage::Connections)
                .then_some(connection_count)
                .flatten()
                .map(|count| {
                    div()
                        .px(px(6.0))
                        .py(px(1.5))
                        .rounded_full()
                        .bg(pal.subtle_fill)
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Micro))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_secondary)
                        .child(count.to_string())
                        .into_any_element()
                });
            nav = nav.child(self.nav_row(item, trailing, cx));
        }

        let settings_hint = div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.text_tertiary)
            .child("Ctrl+,")
            .into_any_element();
        let settings_row = self.nav_row(
            NavItem {
                page: NavPage::Settings,
                icon: LucideIcon::Settings,
                label: t(lang, TextKey::NavSettings),
                id: "nav-settings",
            },
            Some(settings_hint),
            cx,
        );

        let card = v_flex()
            .w(layout::SIDEBAR_WIDTH)
            .h_full()
            .bg(pal.sidebar)
            .rounded(px(15.0))
            .border_1()
            .border_color(pal.separator)
            .shadow(theme::sidebar_shadow(cx))
            .child(brand)
            .child(nav)
            .child(div().flex_1())
            .child(div().w_full().px(px(8.0)).pb(px(8.0)).child(settings_row));

        div()
            .h_full()
            .flex_shrink_0()
            .pl(layout::SIDEBAR_INSET)
            .pb(layout::SIDEBAR_INSET)
            .pt(px(2.0))
            .child(card)
    }

    fn nav_row(
        &self,
        item: NavItem,
        trailing: Option<AnyElement>,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let pal = theme::palette(cx);
        let active = self.active_page == item.page;
        let page = item.page;
        let hover_bg = if active {
            pal.selection
        } else {
            pal.subtle_fill
        };
        h_flex()
            .id(item.id)
            .w_full()
            .h(layout::NAV_ROW_HEIGHT)
            .px(px(10.0))
            .gap(px(9.0))
            .items_center()
            .rounded(layout::NAV_RADIUS)
            .when(active, |s| s.bg(pal.selection))
            .hover(move |s| s.bg(hover_bg))
            .on_click(cx.listener(move |this, _, _, cx| this.set_page(page, cx)))
            .child(
                div()
                    .w(px(18.0))
                    .flex()
                    .justify_center()
                    .text_color(if active {
                        pal.brand
                    } else {
                        pal.text_secondary
                    })
                    .child(Icon::new(item.icon).with_size(Size::Small)),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .text_size(text_size(TextRole::Nav))
                    .font_weight(if active {
                        FontWeight::SEMIBOLD
                    } else {
                        FontWeight::NORMAL
                    })
                    .text_color(pal.text_primary)
                    .child(item.label),
            )
            .children(trailing)
    }

    pub(crate) fn render_action_banner(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        let UiConnectionState::Error(err_msg) = &self.snapshot.helper_state else {
            return None;
        };
        if self.dismissed_error_banner.as_deref() == Some(err_msg.as_str()) {
            return None;
        }
        let pal = theme::palette(cx);
        let dismiss_key = err_msg.clone();
        let detail = err_msg.clone();

        Some(
            div()
                .id("action-banner-overlay")
                .absolute()
                .right(px(20.0))
                .bottom(px(20.0))
                .max_w(px(380.0))
                .p(px(13.0))
                .rounded(px(16.0))
                .bg(pal.card)
                .border_1()
                .border_color(pal.separator)
                .shadow(theme::sidebar_shadow(cx))
                .child(
                    h_flex()
                        .gap(px(10.0))
                        .items_start()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .flex_shrink_0()
                                .size(px(30.0))
                                .rounded_full()
                                .bg(pal.danger.opacity(0.14))
                                .text_color(pal.danger)
                                .child(Icon::new(LucideIcon::CircleX).with_size(Size::Small)),
                        )
                        .child(
                            v_flex()
                                .flex_1()
                                .min_w_0()
                                .gap(px(4.0))
                                .child(
                                    div()
                                        .text_size(text_size(TextRole::Nav))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(pal.text_primary)
                                        .child("后台服务连接异常"),
                                )
                                .child(
                                    div()
                                        .text_size(text_size(TextRole::Label))
                                        .text_color(pal.text_secondary)
                                        .line_clamp(2)
                                        .child(detail),
                                )
                                .child(
                                    h_flex().pt(px(4.0)).gap_2().child(
                                        Button::new("action-banner-repair")
                                            .with_size(Size::XSmall)
                                            .label("修复网络")
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                this.dismissed_error_banner = None;
                                                this.controller.send(UiCommand::RepairNetwork);
                                                cx.notify();
                                            })),
                                    ),
                                ),
                        )
                        .child(
                            Button::new("action-banner-dismiss")
                                .ghost()
                                .with_size(Size::XSmall)
                                .icon(LucideIcon::X)
                                .tooltip("关闭提示")
                                .accessibility_label("关闭提示")
                                .on_click(cx.listener(move |this, _, _, cx| {
                                    this.dismissed_error_banner = Some(dismiss_key.clone());
                                    cx.notify();
                                })),
                        ),
                )
                .into_any_element(),
        )
    }
}
