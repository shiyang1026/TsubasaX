use std::time::Duration;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::input::Input;
use gpui_kit::component::menu::{DropdownMenu as _, PopupMenuItem};
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    ActiveTheme as _, Disableable as _, Icon, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    Anchor, AnyElement, AppContext as _, Background, BoxShadow, ClipboardItem, Context, Div,
    Entity, FontWeight, Hsla, InteractiveElement as _, IntoElement, KeyDownEvent,
    ParentElement as _, SharedString, StatefulInteractiveElement as _, Styled as _, Window, div,
    img, linear_color_stop, linear_gradient, point, prelude::FluentBuilder as _, px, relative,
};
use url::Url;

use crate::control_api::{HopTelemetry, OutboundTelemetry, PathTelemetry};
use crate::core_ssot::parse_subscription_prefer_ssot;
use crate::diagnostics::redact_text;
use crate::i18n::{TextKey, t};
use crate::ipc_bridge::UiConnectionState;
use crate::model::{
    GROUP_AI, GROUP_DEFAULT, GROUP_DIRECT_CN, Language, LatencyTier, SubscriptionSource,
    UiInboundMode, UiOutboundMode, classify_latency,
};
use crate::presentation::{
    ChannelIndicator, LastSessionSummary, ScorecardGrade, classify_scorecard_points,
    count_look_cut_sites, display_outbound_tag, format_clock, format_look_cut_sites_list,
    format_look_cut_sites_pill, format_scorecard_grade_label, format_scorecard_timestamp,
    format_si_bytes, format_si_rate, is_valid_http_url, resolve_delay_refresh_target,
    resolve_group_members, resolve_group_selection, resolve_member_chain, resolve_member_delay,
    split_si_rate,
};
use crate::runtime::{RuntimeSnapshot, UiCommand};
use crate::service_probe::{ServiceProbeResult, ServiceProbeStatus};
use crate::ui::components::{
    capability_tag, card_header, clickable_latency_badge, grouped_card, metric, mono_pill,
    section_label, status_dot, surface_card,
};
use crate::ui::theme::{self, Palette, TextRole, layout, text_size};
use crate::ui::{NavPage, TsubasaXAppView};
use crate::windivert::{WinDivertStatus, config_uses_faketcp};

const OSCILLOSCOPE_SLOTS: usize = 60;
const OSCILLOSCOPE_HEIGHT: f32 = 98.0;
const OSCILLOSCOPE_MID_Y: f32 = 55.0;
const OSCILLOSCOPE_TOP_SPAN: f32 = OSCILLOSCOPE_MID_Y - 4.0;
const OSCILLOSCOPE_BOTTOM_SPAN: f32 = OSCILLOSCOPE_HEIGHT - OSCILLOSCOPE_MID_Y - 4.0;
const OSCILLOSCOPE_MIN_PEAK_BPS: f64 = 4096.0;

pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> Option<AnyElement> {
    if should_show_welcome(view) {
        return None;
    }
    let lang = view.snapshot.config.settings.language;
    let is_busy = view.snapshot.busy_message.is_some();
    let selected = match view.snapshot.config.settings.outbound_mode {
        UiOutboundMode::Rule => 0,
        UiOutboundMode::Global => 1,
        UiOutboundMode::Direct => 2,
    };

    Some(
        h_flex()
            .gap_2()
            .items_center()
            .child(
                TabBar::new("overview-outbound-mode")
                    .segmented()
                    .with_size(Size::Small)
                    .selected_index(selected)
                    .on_click(cx.listener(|this, idx: &usize, _, _| {
                        let mode = match *idx {
                            1 => UiOutboundMode::Global,
                            2 => UiOutboundMode::Direct,
                            _ => UiOutboundMode::Rule,
                        };
                        this.controller.send(UiCommand::SetOutboundMode(mode));
                    }))
                    .child(Tab::new().label(t(lang, TextKey::OutboundRule)))
                    .child(Tab::new().label(t(lang, TextKey::OutboundGlobal)))
                    .child(Tab::new().label(t(lang, TextKey::OutboundDirect))),
            )
            .child(
                Button::new("overview-refresh-subs")
                    .ghost()
                    .with_size(Size::Small)
                    .disabled(is_busy)
                    .icon(LucideIcon::RefreshCw)
                    .tooltip("刷新订阅 (Ctrl+R)")
                    .accessibility_label("刷新订阅")
                    .on_click(cx.listener(|this, _, window, cx| {
                        this.request_refresh_subscriptions(window, cx);
                    })),
            )
            .child(
                Button::new("overview-repair-network")
                    .ghost()
                    .with_size(Size::Small)
                    .icon(LucideIcon::Wrench)
                    .tooltip("修复网络 (Ctrl+Shift+F)")
                    .accessibility_label("修复网络")
                    .on_click(cx.listener(|this, _, _, _| {
                        this.controller.send(UiCommand::RepairNetwork);
                    })),
            )
            .into_any_element(),
    )
}

pub fn render_dashboard(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let snap = &view.snapshot;
    if should_show_welcome(view) {
        return render_welcome_card(view, cx).into_any_element();
    }

    let top_row = h_flex()
        .w_full()
        .items_stretch()
        .gap(layout::SECTION_GAP)
        .child(
            div()
                .flex_1()
                .min_w_0()
                .child(render_status_control_card(view, cx)),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .child(render_route_topology_card(view, cx)),
        );

    let activity_row = if !snap.proxy_running
        && let Some(summary) = snap.last_session.as_ref()
    {
        render_last_session_card(summary, cx).into_any_element()
    } else {
        render_activity_pulse_card(view, cx).into_any_element()
    };

    let bottom_row = h_flex()
        .w_full()
        .items_stretch()
        .gap(layout::SECTION_GAP)
        .child(
            div()
                .flex_1()
                .min_w_0()
                .child(render_quick_outbound_card(view, cx)),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .child(render_local_access_card(view, cx)),
        );

    let windivert_banner = (config_uses_faketcp(&snap.config)
        && !snap.windivert_status.is_ready_for_faketcp())
    .then(|| render_windivert_guidance_banner(&snap.windivert_status, cx));

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .children(windivert_banner)
        .child(top_row)
        .child(activity_row)
        .child(bottom_row)
        .child(render_service_status_card(view, cx))
        .into_any_element()
}

fn render_windivert_guidance_banner(status: &WinDivertStatus, cx: &gpui_kit::App) -> Div {
    let pal = theme::palette(cx);
    let reason = status
        .missing_reason()
        .unwrap_or_else(|| "FakeTCP 所需 WinDivert 环境未就绪".to_string());
    let guidance = status.guidance_summary();
    h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(10.0))
        .gap(px(10.0))
        .items_start()
        .rounded(px(8.0))
        .bg(pal.warning.opacity(0.08))
        .border_1()
        .border_color(pal.warning.opacity(0.32))
        .child(
            div()
                .pt(px(2.0))
                .text_color(pal.warning)
                .child(Icon::new(LucideIcon::TriangleAlert).with_size(Size::Small)),
        )
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap(px(3.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(format!("FakeTCP 驱动检测提示：{reason}")),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(guidance),
                ),
        )
}

fn should_show_welcome(view: &TsubasaXAppView) -> bool {
    !view.welcome_dismissed
        && !view.snapshot.config.can_start_core()
        && view.snapshot.config.subscriptions.is_empty()
}

impl TsubasaXAppView {
    fn paste_into_welcome_input(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) else {
            Self::notify_warning("剪贴板为空", window, cx);
            return;
        };
        let trimmed = text.trim().to_string();
        if trimmed.is_empty() {
            Self::notify_warning("剪贴板为空", window, cx);
            return;
        }
        self.welcome_input
            .update(cx, |input, cx| input.set_value(trimmed, window, cx));
        cx.notify();
    }

    pub(crate) fn submit_welcome_import(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.snapshot.busy_message.is_some() {
            return;
        }
        let raw = self.welcome_input.read(cx).value().to_string();
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::notify_warning("请输入订阅链接或 tsubasa:// 节点", window, cx);
            return;
        }

        if starts_with_http_scheme(trimmed) {
            if !is_valid_http_url(trimmed) {
                self.push_toast(false, "请输入有效的 http 或 https 订阅地址", window, cx);
                return;
            }
            let name = Url::parse(trimmed)
                .ok()
                .and_then(|u| u.host_str().map(ToString::to_string))
                .filter(|host| !host.is_empty())
                .unwrap_or_else(|| "新建订阅".to_string());
            let source = SubscriptionSource::new(name, trimmed.to_string());
            self.controller.send(UiCommand::AddSubscription {
                source,
                refresh_now: true,
            });
            self.welcome_input
                .update(cx, |input, cx| input.set_value(String::new(), window, cx));
            cx.notify();
            return;
        }

        match parse_subscription_prefer_ssot(trimmed.as_bytes()) {
            Ok(nodes) => {
                let count = nodes.len();
                self.controller.send(UiCommand::AddNodes(nodes));
                self.welcome_input
                    .update(cx, |input, cx| input.set_value(String::new(), window, cx));
                self.push_toast(true, &format!("已导入 {count} 个节点"), window, cx);
                cx.notify();
            }
            Err(err) => {
                self.push_toast(
                    false,
                    &format!("导入失败：{}", redact_text(&err)),
                    window,
                    cx,
                );
            }
        }
    }
}

fn starts_with_http_scheme(raw: &str) -> bool {
    raw.get(..7)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("http://"))
        || raw
            .get(..8)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("https://"))
}

fn render_welcome_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    let is_busy = view.snapshot.busy_message.is_some();
    let input_empty = view.welcome_input.read(cx).value().trim().is_empty();

    let header = v_flex()
        .w_full()
        .items_center()
        .gap(px(8.0))
        .child(
            img("brand/tsubasax-icon.png")
                .size(px(56.0))
                .rounded(px(13.0)),
        )
        .child(
            div()
                .text_size(text_size(TextRole::Metric))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_primary)
                .child("欢迎使用 TsubasaX"),
        )
        .child(
            div()
                .text_size(text_size(TextRole::CardTitle))
                .text_color(pal.text_secondary)
                .child("粘贴订阅链接或节点即可开始，默认系统代理零提权运行。"),
        );

    let input_row = h_flex()
        .w_full()
        .gap_2()
        .items_center()
        .child(
            div()
                .flex_1()
                .min_w_0()
                .child(Input::new(&view.welcome_input)),
        )
        .child(
            Button::new("welcome-paste-btn")
                .secondary()
                .with_size(Size::Small)
                .rounded(px(6.0))
                .icon(LucideIcon::ClipboardPaste)
                .label("粘贴")
                .disabled(is_busy)
                .on_click(cx.listener(|this, _, window, cx| {
                    this.paste_into_welcome_input(window, cx);
                })),
        );

    let card = v_flex()
        .id("dash-welcome-card")
        .w(px(468.0))
        .p(px(20.0))
        .gap(px(18.0))
        .rounded(px(16.0))
        .bg(pal.card)
        .border_1()
        .border_color(pal.separator)
        .shadow(vec![BoxShadow {
            color: pal.shadow,
            offset: point(px(0.0), px(12.0)),
            blur_radius: px(22.0),
            spread_radius: px(0.0),
            inset: false,
        }])
        // Enter is handled exclusively by `welcome_input`'s `InputEvent::PressEnter`
        // subscription in `ui/mod.rs` so one press never submits twice.
        .on_key_down(cx.listener(|this, event: &KeyDownEvent, _, cx| {
            if !event.keystroke.modifiers.modified() && event.keystroke.key.as_str() == "escape" {
                this.welcome_dismissed = true;
                cx.notify();
            }
        }))
        .child(header)
        .child(input_row)
        .child(render_welcome_footer(is_busy, input_empty, &pal, cx));

    v_flex()
        .w_full()
        .min_h(px(460.0))
        .flex_1()
        .items_center()
        .justify_center()
        .py_8()
        .child(card)
}

fn render_welcome_footer(
    is_busy: bool,
    input_empty: bool,
    pal: &Palette,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    h_flex()
        .w_full()
        .pt_2()
        .items_center()
        .justify_between()
        .gap_3()
        .child(
            div()
                .text_size(text_size(TextRole::Label))
                .text_color(pal.text_tertiary)
                .child("支持订阅链接、tsubasa:// 或 Base64"),
        )
        .child(
            h_flex()
                .gap_2()
                .items_center()
                .child(
                    Button::new("welcome-skip-btn")
                        .ghost()
                        .with_size(Size::Small)
                        .label("跳过")
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.welcome_dismissed = true;
                            cx.notify();
                        })),
                )
                .child(
                    Button::new("welcome-import-btn")
                        .primary()
                        .with_size(Size::Small)
                        .label("导入并开始")
                        .loading(is_busy)
                        .disabled(is_busy || input_empty)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.submit_welcome_import(window, cx);
                        })),
                ),
        )
}

fn render_status_control_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let snap = &view.snapshot;
    let running = snap.proxy_running;
    let is_transitioning = snap.busy_message.is_some();
    let can_start = snap.config.can_start_core();

    let top = h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_2()
        .child(render_status_summary(snap, cx))
        .child(render_power_button(
            running,
            is_transitioning,
            can_start,
            cx,
        ));

    surface_card(cx)
        .h_full()
        .justify_between()
        .gap(px(14.0))
        .child(top)
        .child(render_inbound_mode_row(
            snap.config.settings.inbound_mode,
            is_transitioning,
            cx,
        ))
}

fn render_status_summary(snap: &RuntimeSnapshot, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    let lang = snap.config.settings.language;
    let running = snap.proxy_running;
    let is_transitioning = snap.busy_message.is_some();
    let can_start = snap.config.can_start_core();
    let is_error = matches!(snap.helper_state, UiConnectionState::Error(_));
    let channel = snap
        .active_telemetry()
        .and_then(ChannelIndicator::from_telemetry)
        .or_else(|| (running && snap.is_active_anytls()).then_some(ChannelIndicator::TcpFallback));

    let headline = if running {
        format_clock(
            snap.connected_since
                .map_or(Duration::ZERO, |since| since.elapsed()),
        )
    } else if is_transitioning {
        t(lang, TextKey::StatusConnecting).to_string()
    } else if can_start {
        t(lang, TextKey::StatusReady).to_string()
    } else {
        t(lang, TextKey::StatusUnconfigured).to_string()
    };

    let channel_badge = running.then_some(channel).flatten().map(|indicator| {
        let tint = match indicator {
            ChannelIndicator::Quiesced | ChannelIndicator::Idle => pal.text_secondary,
            ChannelIndicator::FakeTcp => pal.brand,
            ChannelIndicator::Udp => pal.connected,
            ChannelIndicator::TcpFallback => pal.warning,
        };
        capability_tag(indicator.title(), tint, cx)
    });

    let active_count = snap.config.active_nodes().len();
    let subtitle = status_subtitle_text(
        snap,
        is_error,
        matches!(channel, Some(ChannelIndicator::TcpFallback)),
        active_count,
    );

    let status_glyph = render_status_glyph(snap, is_error, &pal);

    v_flex()
        .min_w_0()
        .gap(px(4.0))
        .child(
            h_flex()
                .items_center()
                .gap(px(7.0))
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Headline))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .truncate()
                        .child(headline),
                )
                .children(channel_badge),
        )
        .child(
            h_flex()
                .items_center()
                .gap(px(6.0))
                .min_w_0()
                .child(status_glyph)
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_secondary)
                        .truncate()
                        .child(subtitle),
                ),
        )
}

fn render_status_glyph(snap: &RuntimeSnapshot, is_error: bool, pal: &Palette) -> AnyElement {
    if snap.proxy_running {
        let color = if snap.link_health.is_degraded() {
            pal.warning
        } else {
            pal.connected
        };
        return div()
            .flex()
            .items_center()
            .text_color(color)
            .child(Icon::new(LucideIcon::CircleCheck).size(px(12.0)))
            .into_any_element();
    }
    let dot_color = if is_error {
        pal.danger
    } else if snap.busy_message.is_some() {
        pal.brand
    } else {
        pal.text_tertiary
    };
    div()
        .size(px(11.0))
        .flex()
        .items_center()
        .justify_center()
        .child(status_dot(dot_color, 7.0, false))
        .into_any_element()
}

fn status_subtitle_text(
    snap: &RuntimeSnapshot,
    is_error: bool,
    is_tcp_fallback: bool,
    active_count: usize,
) -> String {
    if snap.proxy_running {
        if snap.config.is_mesh_only_mode() {
            return "仅组网（直连上网）".to_string();
        }
        let state_label = if is_tcp_fallback {
            "兼容模式"
        } else if snap.link_health.is_degraded() {
            "网络波动"
        } else {
            "运行中"
        };
        format!("{state_label} · {active_count} 个可用节点")
    } else if is_error {
        format!("异常 · {active_count} 个可用节点")
    } else if snap.busy_message.is_some() {
        format!("连接中 · {active_count} 个可用节点")
    } else if snap.config.is_mesh_only_mode() {
        "仅组网（直连上网） · 已就绪".to_string()
    } else if active_count == 0 {
        "导入节点后即可连接".to_string()
    } else {
        format!("已就绪 · {active_count} 个可用节点")
    }
}

fn render_inbound_mode_row(
    current_inbound: UiInboundMode,
    is_transitioning: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let inbound_index = usize::from(current_inbound == UiInboundMode::Tun);
    h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_2()
        .pt(px(4.0))
        .child(
            div()
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_secondary)
                .child("入站模式"),
        )
        .child(
            TabBar::new("dash-inbound-mode")
                .segmented()
                .with_size(Size::Small)
                .selected_index(inbound_index)
                .on_click(cx.listener(move |this, idx: &usize, window, cx| {
                    if is_transitioning {
                        return;
                    }
                    let next = if *idx == 1 {
                        UiInboundMode::Tun
                    } else {
                        UiInboundMode::SystemProxy
                    };
                    if next != current_inbound {
                        this.request_inbound_mode(next, window, cx);
                    }
                }))
                .child(Tab::new().label("系统代理").disabled(is_transitioning))
                .child(Tab::new().label("TUN 接管").disabled(is_transitioning)),
        )
}

fn render_power_button(
    running: bool,
    is_transitioning: bool,
    can_start: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let dark = cx.theme().mode.is_dark();
    let white = cx.theme().primary_foreground;
    let disabled = is_transitioning || (!running && !can_start);

    let (fill, icon_color, glow) = if running {
        if dark {
            (white, pal.brand_fill, Some(pal.brand.opacity(0.34)))
        } else {
            (pal.connected, white, Some(pal.connected.opacity(0.26)))
        }
    } else if can_start {
        (pal.brand_fill, white, Some(pal.brand.opacity(0.26)))
    } else {
        (pal.subtle_fill, pal.text_tertiary, None)
    };

    let tooltip = if running {
        "停止代理 (Ctrl+K)"
    } else {
        "启动代理 (Ctrl+K)"
    };
    let mut btn = div()
        .id("dash-power-button")
        .flex()
        .items_center()
        .justify_center()
        .flex_shrink_0()
        .size(px(44.0))
        .rounded_full()
        .bg(fill)
        .text_color(icon_color)
        .tooltip(move |window, cx| Tooltip::new(tooltip).build(window, cx))
        .on_click(cx.listener(move |this, _, window, cx| {
            if !disabled {
                this.request_toggle_proxy(window, cx);
            }
        }));

    if let Some(glow_color) = glow {
        btn = btn.shadow(vec![BoxShadow {
            color: glow_color,
            offset: point(px(0.0), px(2.0)),
            blur_radius: px(10.0),
            spread_radius: px(0.0),
            inset: false,
        }]);
    }
    if !disabled {
        btn = btn.hover(|s| s.opacity(0.92));
    }

    btn.child(if is_transitioning {
        Spinner::new()
            .with_size(Size::Small)
            .color(icon_color)
            .into_any_element()
    } else {
        Icon::new(LucideIcon::Power)
            .size(px(18.0))
            .into_any_element()
    })
    .into_any_element()
}

#[allow(clippy::too_many_lines)]
fn render_route_topology_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let running = snap.proxy_running;
    let is_testing = !snap.testing_nodes.is_empty();
    let outbound_mode = snap.config.settings.outbound_mode;
    let tele = snap.active_telemetry();
    let center_tint = topology_center_tint(running, snap.link_health.is_degraded(), tele, &pal);

    let speed_test_btn = render_topology_speed_btn(running, is_testing, &pal, cx);
    let details_btn = Button::new("dash-topology-telemetry-sheet")
        .ghost()
        .small()
        .disabled(!running && tele.is_none())
        .tooltip("查看协议深度遥测（多路径、中继、带宽、FEC/HARQ、回退）")
        .accessibility_label("查看协议深度遥测")
        .on_click(cx.listener(|this, _, window, cx| {
            this.open_telemetry_detail_sheet(window, cx);
        }))
        .child(
            h_flex()
                .items_center()
                .gap(px(2.0))
                .text_color(if running || tele.is_some() {
                    pal.brand
                } else {
                    pal.text_tertiary
                })
                .child(
                    div()
                        .text_size(text_size(TextRole::Label))
                        .font_weight(FontWeight::MEDIUM)
                        .child("遥测"),
                )
                .child(Icon::new(LucideIcon::ChevronRight).size(px(12.0))),
        );
    let header_actions = h_flex()
        .items_center()
        .gap_1()
        .child(speed_test_btn)
        .child(details_btn)
        .into_any_element();

    let lang = snap.config.settings.language;
    let telemetry_pills = running
        .then_some(tele)
        .flatten()
        .map(|t| render_topology_telemetry_pills(t, lang, &pal, cx));

    let left_summary = topology_left_summary(
        running,
        outbound_mode,
        snap.is_active_anytls(),
        snap.display_loss_rate,
        tele,
    );
    let right_summary = if running {
        if tele.is_some_and(|t| t.fallback_active) || snap.is_active_anytls() {
            "AnyTLS 承载"
        } else if snap.link_health.is_degraded() {
            "链路波动"
        } else if outbound_mode == UiOutboundMode::Direct {
            "全局直连"
        } else {
            "直连延迟正常"
        }
    } else {
        "等待启动"
    };

    let footer = h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_2()
        .pt(px(4.0))
        .font(theme::mono_font(cx))
        .text_size(text_size(TextRole::Label))
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_color(if snap.link_health.has_elevated_loss() {
                    pal.warning
                } else {
                    pal.text_secondary
                })
                .child(left_summary),
        )
        .child(
            div()
                .flex_shrink_0()
                .text_color(pal.text_tertiary)
                .child(right_summary),
        );

    surface_card(cx)
        .h_full()
        .justify_between()
        .gap(px(10.0))
        .child(card_header("链路拓扑", Some(header_actions), cx))
        .child(
            v_flex()
                .w_full()
                .gap(px(8.0))
                .child(render_topology_line(
                    running,
                    snap.link_health.is_degraded(),
                    center_tint,
                    &pal,
                ))
                .child(render_topology_labels(snap, center_tint, tele, cx))
                .children(telemetry_pills),
        )
        .child(footer)
}

fn render_topology_telemetry_pills(
    tele: &OutboundTelemetry,
    lang: Language,
    pal: &Palette,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let mut row = h_flex().w_full().items_center().flex_wrap().gap(px(5.0));

    if !tele.paths.is_empty() {
        let active_paths = tele.paths.iter().filter(|p| p.active && !p.dead).count();
        let tint = if active_paths > 0 {
            pal.connected
        } else {
            pal.warning
        };
        row = row.child(capability_tag(
            format!("多路径 {active_paths}/{}", tele.paths.len()),
            tint,
            cx,
        ));
    }

    let relay_hops = tele.hops.iter().filter(|h| h.hop > 0).count();
    if relay_hops > 0 {
        row = row.child(capability_tag(
            format!("中继 {relay_hops} 跳"),
            pal.brand,
            cx,
        ));
    }

    if tele.fec_enabled {
        let label = match (tele.harq_enabled, tele.fec_delivered > 0) {
            (true, true) => format!("HARQ {:.1}%", tele.fec_repair_rate * 100.0),
            (true, false) => "HARQ".to_string(),
            (false, true) => format!("FEC {:.1}%", tele.fec_repair_rate * 100.0),
            (false, false) => "FEC".to_string(),
        };
        row = row.child(capability_tag(label, pal.connected, cx));
    }

    if tele.fallback_active || tele.fallback_count > 0 {
        let text = if tele.fallback_active {
            format!("AnyTLS 回退中 ({})", tele.fallback_count)
        } else {
            format!("回退 {} 次", tele.fallback_count)
        };
        row = row.child(capability_tag(text, pal.warning, cx));
    }

    if tele.window_hi > 0 || tele.max_wire > 0 {
        let win_label = if tele.window_hi > 0 && tele.max_wire > 0 {
            format!(
                "窗口 {}-{} / {}B",
                tele.window_lo, tele.window_hi, tele.max_wire
            )
        } else if tele.max_wire > 0 {
            format!("max_wire {}B", tele.max_wire)
        } else {
            format!("窗口 {}-{}", tele.window_lo, tele.window_hi)
        };
        row = row.child(capability_tag(win_label, pal.text_secondary, cx));
    }

    let cut_site_count = count_look_cut_sites(&tele.look_cut_sites);
    if cut_site_count > 0 {
        row = row.child(capability_tag(
            format_look_cut_sites_pill(cut_site_count, lang),
            pal.warning,
            cx,
        ));
    }

    row
}

fn render_topology_speed_btn(
    running: bool,
    is_testing: bool,
    pal: &Palette,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let color = if running {
        pal.brand
    } else {
        pal.text_tertiary
    };
    Button::new("dash-topology-speedtest")
        .ghost()
        .small()
        .disabled(!running || is_testing)
        .tooltip("全部节点测速 (Ctrl+Shift+T)")
        .accessibility_label("全部节点测速")
        .on_click(cx.listener(|this, _, window, cx| {
            this.request_test_all_nodes(window, cx);
        }))
        .child(
            h_flex()
                .items_center()
                .gap(px(4.0))
                .text_color(color)
                .child(if is_testing {
                    Spinner::new()
                        .with_size(Size::XSmall)
                        .color(color)
                        .into_any_element()
                } else {
                    Icon::new(LucideIcon::Gauge)
                        .size(px(12.0))
                        .into_any_element()
                })
                .child(
                    div()
                        .text_size(text_size(TextRole::Label))
                        .font_weight(FontWeight::MEDIUM)
                        .child("测速"),
                ),
        )
        .into_any_element()
}

fn render_topology_line(running: bool, is_degraded: bool, center_tint: Hsla, pal: &Palette) -> Div {
    let left_line_color = if running {
        if is_degraded {
            pal.warning
        } else {
            pal.download
        }
    } else {
        pal.separator
    };
    let right_line_color = if running { pal.brand } else { pal.separator };

    h_flex()
        .w_full()
        .items_center()
        .pt(px(4.0))
        .child(
            div()
                .flex_shrink_0()
                .size(px(8.0))
                .rounded_full()
                .bg(if running {
                    pal.text_primary
                } else {
                    pal.text_tertiary
                }),
        )
        .child(div().flex_1().h(px(2.0)).bg(left_line_color))
        .child(
            div()
                .flex_shrink_0()
                .size(px(18.0))
                .rounded_full()
                .flex()
                .items_center()
                .justify_center()
                .when(running, |this| this.bg(center_tint.opacity(0.22)))
                .child(
                    div()
                        .size(px(10.0))
                        .rounded_full()
                        .bg(pal.card)
                        .border_2()
                        .border_color(center_tint),
                ),
        )
        .child(div().flex_1().h(px(2.0)).bg(right_line_color))
        .child(
            div()
                .flex_shrink_0()
                .size(px(8.0))
                .rounded_full()
                .bg(pal.card)
                .border_2()
                .border_color(if running {
                    pal.brand
                } else {
                    pal.text_tertiary
                }),
        )
}

fn render_topology_labels(
    snap: &RuntimeSnapshot,
    center_tint: Hsla,
    tele: Option<&OutboundTelemetry>,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let running = snap.proxy_running;
    let outbound_label = resolve_group_selection(GROUP_DEFAULT, &snap.groups, &snap.config);
    let (mid_chain, _) = resolve_member_chain(&outbound_label, &snap.groups);
    let rtt_text = running
        .then_some(tele)
        .flatten()
        .map(|t| t.rtt_ms)
        .filter(|rtt| *rtt > 0.0)
        .map(|rtt| format!("· {rtt:.0} ms"));

    h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap(px(6.0))
        .font(theme::mono_font(cx))
        .text_size(text_size(TextRole::Label))
        .child(
            div()
                .flex_shrink_0()
                .text_color(pal.text_secondary)
                .child("本机"),
        )
        .child(
            h_flex()
                .min_w_0()
                .items_center()
                .gap(px(4.0))
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(if running {
                            pal.text_primary
                        } else {
                            pal.text_secondary
                        })
                        .child(mid_chain),
                )
                .children(rtt_text.map(|rtt| {
                    div()
                        .flex_shrink_0()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(center_tint)
                        .child(rtt)
                })),
        )
        .child(
            div()
                .flex_shrink_0()
                .text_color(pal.text_secondary)
                .child("互联网"),
        )
}

#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn topology_center_tint(
    running: bool,
    is_degraded: bool,
    tele: Option<&OutboundTelemetry>,
    pal: &Palette,
) -> Hsla {
    if !running {
        return pal.text_tertiary;
    }
    if is_degraded {
        return pal.warning;
    }
    if let Some(rtt) = tele.map(|t| t.rtt_ms).filter(|r| *r > 0.0) {
        let rtt_ms = rtt.round().clamp(1.0, f64::from(u16::MAX)) as u16;
        return match classify_latency(Some(rtt_ms)) {
            LatencyTier::Good => pal.connected,
            LatencyTier::Fair => pal.warning,
            LatencyTier::Poor | LatencyTier::Timeout => pal.danger,
        };
    }
    pal.connected
}

fn topology_left_summary(
    running: bool,
    outbound_mode: UiOutboundMode,
    is_anytls: bool,
    display_loss_rate: f64,
    tele: Option<&OutboundTelemetry>,
) -> String {
    if !running {
        return "未连接".to_string();
    }
    let Some(tele) = tele else {
        return if outbound_mode == UiOutboundMode::Direct {
            "直连模式".to_string()
        } else if is_anytls {
            "AnyTLS · 已加密".to_string()
        } else {
            "链路已就绪".to_string()
        };
    };
    let proto = match tele.active_transport.to_ascii_lowercase().as_str() {
        "anytls" => "AnyTLS",
        "tcp" | "tcp_tls" | "tcp-fallback" | "stream" => "TCP",
        "faketcp" => "FakeTCP",
        _ => "UDP · BBR",
    };
    let loss_pct = display_loss_rate.max(0.0) * 100.0;
    let enc = if tele.secured {
        "已加密"
    } else {
        "握手中"
    };
    format!("{proto} · 丢包 {loss_pct:.1}% · {enc}")
}

fn render_last_session_card(
    summary: &LastSessionSummary,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let ended_at = div()
        .font(theme::mono_font(cx))
        .text_size(text_size(TextRole::Caption))
        .text_color(pal.text_tertiary)
        .child(summary.ended_at_local.clone())
        .into_any_element();

    let metrics = h_flex()
        .w_full()
        .gap(px(28.0))
        .flex_wrap()
        .child(metric("会话时长", format_clock(summary.duration), cx))
        .child(metric(
            "总下载",
            format_si_bytes(summary.download_bytes),
            cx,
        ))
        .child(metric("总上传", format_si_bytes(summary.upload_bytes), cx))
        .child(metric("峰值连接", summary.peak_connections.to_string(), cx));

    surface_card(cx)
        .gap(px(12.0))
        .child(card_header("上次会话", Some(ended_at), cx))
        .child(metrics)
}

fn render_activity_pulse_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);

    let (down_bps, up_bps) = collect_oscilloscope_series(snap);
    let peak_down_bps = f64_to_u64_saturating(down_bps.iter().copied().fold(0.0_f64, f64::max));
    let peak_up_bps = f64_to_u64_saturating(up_bps.iter().copied().fold(0.0_f64, f64::max));

    let rates = h_flex()
        .items_baseline()
        .gap(px(18.0))
        .child(render_inline_rate(
            "下载",
            LucideIcon::ArrowDown,
            snap.current_speed.down,
            pal.download,
            cx,
        ))
        .child(render_inline_rate(
            "上传",
            LucideIcon::ArrowUp,
            snap.current_speed.up,
            pal.upload,
            cx,
        ));

    let header = h_flex()
        .w_full()
        .items_baseline()
        .justify_between()
        .gap_4()
        .child(
            div()
                .text_size(text_size(TextRole::CardTitle))
                .font_weight(FontWeight::MEDIUM)
                .text_color(pal.text_secondary)
                .child("实时活动"),
        )
        .child(rates);

    let peak_caption = activity_peak_caption(snap.proxy_running, peak_down_bps, peak_up_bps);
    let axis_row = h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .font(theme::mono_font(cx))
        .text_size(text_size(TextRole::Micro))
        .text_color(pal.text_tertiary)
        .child("-60s")
        .child(peak_caption)
        .child("现在");

    surface_card(cx)
        .gap(px(12.0))
        .child(header)
        .child(render_oscilloscope_graph(&down_bps, &up_bps, cx))
        .child(axis_row)
        .child(render_activity_metrics_row(snap, cx))
}

fn activity_peak_caption(running: bool, peak_down_bps: u64, peak_up_bps: u64) -> String {
    if peak_down_bps == 0 && peak_up_bps == 0 {
        if running {
            "实时吞吐监测中".to_string()
        } else {
            "启动后显示近 60 秒双向脉动".to_string()
        }
    } else {
        format!(
            "峰值 ↓{}  ↑{}",
            format_si_rate(peak_down_bps),
            format_si_rate(peak_up_bps),
        )
    }
}

fn render_activity_metrics_row(snap: &RuntimeSnapshot, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    let view_conns_btn = Button::new("dash-view-all-connections")
        .ghost()
        .small()
        .on_click(cx.listener(|this, _, _, cx| {
            this.set_page(NavPage::Connections, cx);
        }))
        .child(
            h_flex()
                .items_center()
                .gap(px(2.0))
                .text_color(pal.brand)
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .child("查看全部连接"),
                )
                .child(Icon::new(LucideIcon::ChevronRight).size(px(12.0))),
        );

    h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_4()
        .pt(px(4.0))
        .child(
            h_flex()
                .items_center()
                .gap(px(28.0))
                .flex_wrap()
                .child(metric(
                    "本次总下载",
                    format_si_bytes(snap.download_total),
                    cx,
                ))
                .child(metric("本次总上传", format_si_bytes(snap.upload_total), cx))
                .child(metric("活跃连接", snap.connections.len().to_string(), cx)),
        )
        .child(view_conns_btn)
}

fn render_inline_rate(
    label: &'static str,
    icon: LucideIcon,
    bytes_per_sec: u64,
    color: Hsla,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let (num, unit) = split_si_rate(bytes_per_sec);
    h_flex()
        .items_end()
        .gap(px(5.0))
        .child(
            h_flex()
                .items_center()
                .pb(px(3.0))
                .gap(px(2.0))
                .text_color(color)
                .child(Icon::new(icon).size(px(10.0)))
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .font_weight(FontWeight::MEDIUM)
                        .child(label),
                ),
        )
        .child(
            div()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Metric))
                .line_height(px(22.0))
                .font_weight(FontWeight::BOLD)
                .text_color(pal.text_primary)
                .child(num),
        )
        .child(
            div()
                .pb(px(2.0))
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Micro))
                .font_weight(FontWeight::BOLD)
                .text_color(pal.text_secondary)
                .child(unit),
        )
}

#[allow(clippy::cast_precision_loss)]
fn collect_oscilloscope_series(
    snap: &RuntimeSnapshot,
) -> ([f64; OSCILLOSCOPE_SLOTS], [f64; OSCILLOSCOPE_SLOTS]) {
    let mut down = [0.0_f64; OSCILLOSCOPE_SLOTS];
    let mut up = [0.0_f64; OSCILLOSCOPE_SLOTS];
    let skip = snap
        .traffic_history
        .len()
        .saturating_sub(OSCILLOSCOPE_SLOTS);
    let start = OSCILLOSCOPE_SLOTS.saturating_sub(snap.traffic_history.len());

    for (offset, sample) in snap.traffic_history.iter().skip(skip).enumerate() {
        if let (Some(d), Some(u)) = (down.get_mut(start + offset), up.get_mut(start + offset)) {
            *d = sample.down_bps as f64;
            *u = sample.up_bps as f64;
        }
    }
    (down, up)
}

fn render_oscilloscope_graph(
    down_bps: &[f64; OSCILLOSCOPE_SLOTS],
    up_bps: &[f64; OSCILLOSCOPE_SLOTS],
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let max_down = down_bps
        .iter()
        .copied()
        .fold(OSCILLOSCOPE_MIN_PEAK_BPS, f64::max);
    let max_up = up_bps
        .iter()
        .copied()
        .fold(OSCILLOSCOPE_MIN_PEAK_BPS, f64::max);

    let mut columns = h_flex().size_full().items_stretch();
    for (idx, (&down_val, &up_val)) in down_bps.iter().zip(up_bps.iter()).enumerate() {
        let is_newest = idx + 1 == OSCILLOSCOPE_SLOTS;
        let down_ratio = (down_val / max_down).clamp(0.0, 1.0);
        let up_ratio = (up_val / max_up).clamp(0.0, 1.0);
        columns = columns.child(render_oscilloscope_slot(
            down_ratio, up_ratio, is_newest, &pal,
        ));
    }

    div()
        .relative()
        .w_full()
        .h(px(OSCILLOSCOPE_HEIGHT))
        .child(
            div()
                .absolute()
                .left_0()
                .right_0()
                .top(px(OSCILLOSCOPE_MID_Y))
                .h(px(1.0))
                .bg(pal.separator),
        )
        .child(columns)
}

#[allow(clippy::cast_possible_truncation)]
fn render_oscilloscope_slot(down_ratio: f64, up_ratio: f64, is_newest: bool, pal: &Palette) -> Div {
    let down_height = (down_ratio as f32 * OSCILLOSCOPE_TOP_SPAN).max(2.2);
    let up_height = (up_ratio as f32 * OSCILLOSCOPE_BOTTOM_SPAN).max(2.0);

    let down_bg: Background = if is_newest && down_ratio > 0.01 {
        pal.download.into()
    } else if down_ratio > 0.03 {
        linear_gradient(
            180.0,
            linear_color_stop(pal.download, 0.0),
            linear_color_stop(pal.download.opacity(0.42), 1.0),
        )
    } else {
        pal.download.opacity(0.22).into()
    };

    let up_bg: Background = if is_newest && up_ratio > 0.01 {
        pal.upload.into()
    } else if up_ratio > 0.03 {
        linear_gradient(
            180.0,
            linear_color_stop(pal.upload.opacity(0.50), 0.0),
            linear_color_stop(pal.upload, 1.0),
        )
    } else {
        pal.upload.opacity(0.20).into()
    };

    v_flex()
        .flex_1()
        .h_full()
        .items_center()
        .child(
            v_flex()
                .w_full()
                .h(px(OSCILLOSCOPE_MID_Y))
                .pb(px(1.5))
                .justify_end()
                .items_center()
                .child(
                    div()
                        .w(relative(0.54))
                        .min_w(px(2.0))
                        .h(px(down_height))
                        .rounded(px(1.4))
                        .bg(down_bg),
                ),
        )
        .child(
            v_flex()
                .w_full()
                .h(px(OSCILLOSCOPE_HEIGHT - OSCILLOSCOPE_MID_Y))
                .pt(px(1.5))
                .justify_start()
                .items_center()
                .child(
                    div()
                        .w(relative(0.54))
                        .min_w(px(2.0))
                        .h(px(up_height))
                        .rounded(px(1.4))
                        .bg(up_bg),
                ),
        )
}

fn render_quick_outbound_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    let all_policies_btn = Button::new("dash-all-policies")
        .ghost()
        .xsmall()
        .on_click(cx.listener(|this, _, _, cx| {
            this.set_page(NavPage::Policies, cx);
        }))
        .child(
            div()
                .text_size(text_size(TextRole::Label))
                .text_color(pal.brand)
                .child("全部策略 ›"),
        )
        .into_any_element();

    surface_card(cx)
        .h_full()
        .gap(px(10.0))
        .child(card_header("快捷出口", Some(all_policies_btn), cx))
        .child(render_quick_outbound_row(view, GROUP_DEFAULT, cx))
        .child(render_quick_outbound_row(view, GROUP_AI, cx))
        .child(render_quick_outbound_row(view, GROUP_DIRECT_CN, cx))
}

fn render_quick_outbound_row(
    view: &TsubasaXAppView,
    group_tag: &'static str,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let members = resolve_group_members(group_tag, &snap.groups, &snap.config);
    let selected = resolve_group_selection(group_tag, &snap.groups, &snap.config);
    let (chain_label, _) = resolve_member_chain(&selected, &snap.groups);
    let reading = resolve_member_delay(&selected, group_tag, &snap.groups, &snap.node_delays);
    let refresh_target = resolve_delay_refresh_target(
        &selected,
        &snap.groups,
        &snap.config.selected_members,
        &snap.config.nodes,
    );
    let delay_badge = clickable_latency_badge(
        SharedString::from(format!("dash-quick-delay-{group_tag}")),
        reading,
        refresh_target,
        snap,
        cx,
    );
    let dropdown = build_group_dropdown(view, group_tag, chain_label, selected, members, &pal);

    h_flex()
        .w_full()
        .min_h(px(24.0))
        .items_center()
        .justify_between()
        .gap_2()
        .child(
            div()
                .flex_shrink_0()
                .text_size(text_size(TextRole::CardTitle))
                .font_weight(FontWeight::MEDIUM)
                .text_color(pal.text_primary)
                .child(group_tag),
        )
        .child(div().flex_1().min_w(px(8.0)))
        .child(dropdown)
        .child(
            h_flex()
                .min_w(px(62.0))
                .flex_shrink_0()
                .justify_end()
                .child(delay_badge),
        )
}

fn build_group_dropdown(
    view: &TsubasaXAppView,
    group_tag: &'static str,
    chain_label: String,
    selected: String,
    members: Vec<String>,
    pal: &Palette,
) -> AnyElement {
    let ctrl = view.controller.clone();
    Button::new(SharedString::from(format!("dash-quick-group-{group_tag}")))
        .secondary()
        .xsmall()
        .h(px(24.0))
        .px(px(8.0))
        .rounded(px(6.0))
        .accessibility_label(format!("{group_tag}：{chain_label}"))
        .child(
            h_flex()
                .items_center()
                .gap(px(5.0))
                .max_w(px(196.0))
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_secondary)
                        .child(chain_label),
                )
                .child(
                    div()
                        .flex_shrink_0()
                        .text_color(pal.text_tertiary)
                        .child(Icon::new(LucideIcon::ChevronsUpDown).size(px(11.0))),
                ),
        )
        .dropdown_menu_with_anchor(Anchor::TopRight, move |mut menu, _, _| {
            menu = menu
                .min_w(px(176.0))
                .max_h(px(320.0))
                .scrollable(members.len() > 12);
            for member in &members {
                let is_selected = member == &selected;
                let ctrl_item = ctrl.clone();
                let member_owned = member.clone();
                menu = menu.item(
                    PopupMenuItem::new(display_outbound_tag(member))
                        .checked(is_selected)
                        .on_click(move |_, _, _| {
                            ctrl_item.send(UiCommand::SelectGroupMember {
                                group: group_tag.to_string(),
                                member: member_owned.clone(),
                            });
                        }),
                );
            }
            menu
        })
        .into_any_element()
}

fn render_local_access_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let allow_lan = snap.config.settings.allow_lan;
    let bind_host = if allow_lan { "0.0.0.0" } else { "127.0.0.1" };
    let listen_addr = format!("{bind_host}:{}", snap.config.settings.mixed_port);
    let addr_for_copy = format!("127.0.0.1:{}", snap.config.settings.mixed_port);
    let shell_label = snap.config.settings.shell_export_format.label();
    let mode_label = if snap.helper_service_running {
        "系统特权服务"
    } else {
        "用户态零提权"
    };

    let scope_badge = div()
        .text_size(text_size(TextRole::Caption))
        .text_color(if allow_lan {
            pal.brand
        } else {
            pal.text_tertiary
        })
        .child(if allow_lan { "局域网" } else { "仅本机" })
        .into_any_element();

    let mixed_port_btn = Button::new("dash-copy-mixed-addr")
        .ghost()
        .xsmall()
        .tooltip("复制本地监听地址")
        .accessibility_label("复制本地监听地址")
        .on_click(cx.listener(move |this, _, window, cx| {
            cx.write_to_clipboard(ClipboardItem::new_string(addr_for_copy.clone()));
            this.push_toast(true, "已复制本地监听地址", window, cx);
        }))
        .child(
            h_flex()
                .items_center()
                .gap(px(6.0))
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::CardTitle))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(listen_addr),
                )
                .child(
                    div()
                        .text_color(pal.text_tertiary)
                        .child(Icon::new(LucideIcon::Copy).size(px(12.0))),
                ),
        )
        .into_any_element();

    let shell_cmd_btn = Button::new("dash-copy-shell-cmd")
        .secondary()
        .xsmall()
        .h(px(24.0))
        .px(px(9.0))
        .rounded(px(6.0))
        .tooltip("复制代理环境变量 (Ctrl+Shift+C)")
        .accessibility_label("复制终端代理命令")
        .on_click(cx.listener(|this, _, window, cx| {
            this.copy_shell_command(window, cx);
        }))
        .child(
            h_flex()
                .items_center()
                .gap(px(5.0))
                .text_color(pal.text_primary)
                .child(Icon::new(LucideIcon::Terminal).size(px(11.0)))
                .child(
                    div()
                        .text_size(text_size(TextRole::Label))
                        .font_weight(FontWeight::MEDIUM)
                        .child(format!("复制命令（{shell_label}）")),
                ),
        )
        .into_any_element();

    let mode_text = div()
        .text_size(text_size(TextRole::Body))
        .text_color(pal.text_secondary)
        .child(mode_label)
        .into_any_element();

    surface_card(cx)
        .h_full()
        .gap(px(10.0))
        .child(card_header("本地接入", Some(scope_badge), cx))
        .child(local_access_row(
            "混合端口（HTTP / SOCKS5）",
            mixed_port_btn,
            &pal,
        ))
        .child(local_access_row("终端代理命令", shell_cmd_btn, &pal))
        .child(local_access_row("后台模式", mode_text, &pal))
}

fn local_access_row(title: &'static str, trailing: AnyElement, pal: &Palette) -> Div {
    h_flex()
        .w_full()
        .min_h(px(24.0))
        .items_center()
        .justify_between()
        .gap_2()
        .child(
            div()
                .text_size(text_size(TextRole::CardTitle))
                .text_color(pal.text_secondary)
                .child(title),
        )
        .child(trailing)
}

fn render_service_status_card(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let snap = &view.snapshot;
    let header = render_service_status_header(snap, cx);
    let mut grid = div().w_full().grid().grid_cols(2).gap_2p5();
    for item in snap.service_probes.iter().filter(|p| p.pinned_on_dashboard) {
        grid = grid.child(render_service_probe_tile(item, snap.probing_services, cx));
    }

    surface_card(cx).gap(px(12.0)).child(header).child(grid)
}

fn render_service_status_header(snap: &RuntimeSnapshot, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    let summary_tag = service_summary_tag(snap, &pal, cx);
    let total_services = snap.service_probes.len();

    h_flex()
        .w_full()
        .justify_between()
        .items_center()
        .gap_3()
        .child(
            h_flex()
                .gap_2()
                .items_center()
                .child(
                    div()
                        .text_color(pal.text_secondary)
                        .child(Icon::new(LucideIcon::Activity).size(px(14.0))),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::CardTitle))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_secondary)
                        .child("服务状态"),
                )
                .child(summary_tag),
        )
        .child(
            h_flex()
                .gap_1()
                .items_center()
                .child(if snap.probing_services {
                    div()
                        .px_2()
                        .child(Spinner::new().with_size(Size::XSmall).color(pal.brand))
                        .into_any_element()
                } else {
                    Button::new("dash-probe-all-services")
                        .ghost()
                        .with_size(Size::XSmall)
                        .icon(LucideIcon::Zap)
                        .tooltip("检测全部常用服务连通性与解锁状态")
                        .accessibility_label("检测全部服务")
                        .on_click(cx.listener(|this, _, _, _| {
                            this.controller.send(UiCommand::ProbeAllServices);
                        }))
                        .into_any_element()
                })
                .child(
                    Button::new("dash-open-services-sheet")
                        .ghost()
                        .with_size(Size::XSmall)
                        .icon(LucideIcon::ChevronRight)
                        .tooltip(format!("展开全部 {total_services} 项服务详情"))
                        .accessibility_label("展开全部服务详情")
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.open_service_status_sheet(window, cx);
                        })),
                ),
        )
}

fn service_summary_tag(
    snap: &RuntimeSnapshot,
    pal: &Palette,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let total_services = snap.service_probes.len();
    let any_checking = snap.probing_services
        || snap
            .service_probes
            .iter()
            .any(|p| matches!(p.status, ServiceProbeStatus::Checking));
    let tested_count = snap
        .service_probes
        .iter()
        .filter(|p| {
            !matches!(
                p.status,
                ServiceProbeStatus::Untested | ServiceProbeStatus::Checking
            )
        })
        .count();
    let issue_count = snap
        .service_probes
        .iter()
        .filter(|p| p.status.is_issue())
        .count();

    if any_checking {
        capability_tag("检测中", pal.brand, cx)
    } else if tested_count == 0 {
        capability_tag("点击测速", pal.text_tertiary, cx)
    } else if issue_count > 0 {
        capability_tag(format!("{issue_count} 项异常"), pal.warning, cx)
    } else if tested_count < total_services {
        capability_tag(
            format!("{tested_count}/{total_services} 正常"),
            pal.connected,
            cx,
        )
    } else {
        capability_tag("全部正常", pal.connected, cx)
    }
}

fn render_service_badge(
    badge: String,
    dot_color: Hsla,
    pal: &Palette,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    div()
        .relative()
        .flex()
        .items_center()
        .justify_center()
        .flex_shrink_0()
        .size(px(28.0))
        .rounded(px(7.0))
        .bg(pal.card)
        .border_1()
        .border_color(pal.separator)
        .font(theme::mono_font(cx))
        .text_size(text_size(TextRole::Caption))
        .font_weight(FontWeight::BOLD)
        .text_color(pal.text_primary)
        .child(badge)
        .child(
            div()
                .absolute()
                .right(px(-2.0))
                .bottom(px(-2.0))
                .child(status_dot(dot_color, 7.0, false)),
        )
}

fn render_service_probe_tile(
    item: &ServiceProbeResult,
    probing_all: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let (dot_color, text_color) = match item.status {
        ServiceProbeStatus::Available { .. } => (pal.connected, pal.text_primary),
        ServiceProbeStatus::OriginalsOnly { .. } | ServiceProbeStatus::RegionUnsupported => {
            (pal.warning, pal.warning)
        }
        ServiceProbeStatus::Blocked | ServiceProbeStatus::Failed => (pal.danger, pal.danger),
        ServiceProbeStatus::Untested | ServiceProbeStatus::Checking => {
            (pal.text_tertiary, pal.text_tertiary)
        }
    };
    let service_id = item.id.clone();
    let tile_id = SharedString::from(format!("dash-service-{}", item.id));
    let tile_busy = probing_all || matches!(item.status, ServiceProbeStatus::Checking);
    let tile_tip = if tile_busy {
        format!("正在检测 {}…", item.name)
    } else {
        match (item.region.as_deref(), item.exit_ip.as_deref()) {
            (Some(reg), Some(ip)) => format!("{} · {reg} ({ip})（点击重新检测）", item.name),
            (Some(reg), None) => format!("{} · {reg}（点击重新检测）", item.name),
            _ => format!("点击检测 {}", item.name),
        }
    };

    let status_el = if matches!(item.status, ServiceProbeStatus::Checking) {
        Spinner::new()
            .with_size(Size::XSmall)
            .color(pal.brand)
            .into_any_element()
    } else {
        div()
            .font(theme::mono_font(cx))
            .text_size(text_size(TextRole::Label))
            .font_weight(FontWeight::MEDIUM)
            .text_color(text_color)
            .child(item.status.display_text())
            .into_any_element()
    };

    let hover_bg = pal.subtle_fill;
    let mut tile = h_flex()
        .id(tile_id)
        .w_full()
        .px_3()
        .py_2()
        .gap_2p5()
        .rounded(layout::TILE_RADIUS)
        .items_center()
        .justify_between()
        .bg(pal.inset_fill)
        .border_1()
        .border_color(pal.separator)
        .tooltip(move |window, cx| Tooltip::new(tile_tip.clone()).build(window, cx))
        .on_click(cx.listener(move |this, _, _, _| {
            if !tile_busy {
                this.controller
                    .send(UiCommand::ProbeSingleService(service_id.clone()));
            }
        }));
    if !tile_busy {
        tile = tile.hover(move |s| s.bg(hover_bg));
    }

    tile.child(
        h_flex()
            .gap_2p5()
            .items_center()
            .min_w_0()
            .child(render_service_badge(
                item.badge.clone(),
                dot_color,
                &pal,
                cx,
            ))
            .child(
                div()
                    .text_size(text_size(TextRole::Body))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(pal.text_primary)
                    .truncate()
                    .child(item.name.clone()),
            ),
    )
    .child(status_el)
    .into_any_element()
}

#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn f64_to_u64_saturating(value: f64) -> u64 {
    if value.is_finite() && value > 0.0 {
        value.round() as u64
    } else {
        0
    }
}

impl TsubasaXAppView {
    #[allow(clippy::too_many_lines)]
    pub fn open_telemetry_detail_sheet(&self, window: &mut Window, cx: &mut Context<Self>) {
        let entity = cx.entity().downgrade();
        let scorecard_open = cx.new(|_| false);
        window.open_sheet(cx, move |sheet, _window, cx| {
            let pal = theme::palette(cx);
            let (lang, tele) = entity.upgrade().map_or((Language::ZhCn, None), |e| {
                let snap = &e.read(cx).snapshot;
                (
                    snap.config.settings.language,
                    snap.active_telemetry().cloned(),
                )
            });

            let content = match tele {
                None => v_flex()
                    .w_full()
                    .py_8()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .text_size(text_size(TextRole::CardTitle))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(pal.text_secondary)
                            .child("暂无活跃协议遥测"),
                    )
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.text_tertiary)
                            .child("启动代理并产生流量后，将在此实时展示多路径、中继与纠错指标。"),
                    )
                    .into_any_element(),
                Some(t) => render_telemetry_sheet_body(&t, &scorecard_open, lang, &pal, cx)
                    .into_any_element(),
            };

            sheet
                .size(px(460.0))
                .overlay_closable(true)
                .title("Tsubasa 协议遥测详情")
                .child(
                    div()
                        .id("telemetry-sheet-scroll")
                        .w_full()
                        .pb_4()
                        .overflow_y_scrollbar()
                        .child(content),
                )
        });
    }
}

#[allow(clippy::too_many_lines)]
fn render_telemetry_sheet_body(
    tele: &OutboundTelemetry,
    scorecard_open: &Entity<bool>,
    lang: Language,
    pal: &Palette,
    cx: &gpui_kit::App,
) -> Div {
    let channel_text = if tele.channel_mode.is_empty() {
        "-".to_string()
    } else {
        tele.channel_mode.clone()
    };
    let transport_text = if tele.active_transport.is_empty() {
        tele.transport.clone()
    } else {
        format!("{} (配置: {})", tele.active_transport, tele.transport)
    };
    let rtt_text = if tele.rtt_ms > 0.0 || tele.min_rtt_ms > 0.0 {
        format!("{:.1} ms（最小 {:.1} ms）", tele.rtt_ms, tele.min_rtt_ms)
    } else {
        "—".to_string()
    };
    let bw_text = if tele.btlbw_mbps > 0.0 {
        format!("{:.2} Mbps", tele.btlbw_mbps)
    } else {
        "—".to_string()
    };
    let window_text = if tele.window_lo > 0 || tele.window_hi > 0 {
        format!("{} – {} B", tele.window_lo, tele.window_hi)
    } else {
        "—".to_string()
    };
    let max_wire_text = if tele.max_wire > 0 {
        format!("{} B", tele.max_wire)
    } else {
        "—".to_string()
    };

    let overview_card = grouped_card(cx)
        .child(telemetry_kv_row(
            "活跃节点",
            tele.tag.clone(),
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row(
            "传输 / 通道",
            format!("{transport_text} · {channel_text}"),
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row("RTT 往返延迟", rtt_text, pal, true, cx))
        .child(telemetry_kv_row("上行带宽估算", bw_text, pal, true, cx))
        .child(telemetry_kv_row(
            "总体丢包率",
            format!("{:.2}%", tele.loss_rate.max(0.0) * 100.0),
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row("丢包尺寸窗口", window_text, pal, true, cx))
        .child(telemetry_kv_row(
            "最大封装 (max_wire)",
            max_wire_text,
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row(
            "活跃流 / 连接",
            format!(
                "{} 流 · {} 连接",
                tele.open_streams, tele.active_connections
            ),
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row(
            "HTTP/3 降级次数",
            tele.http3_downgrade_count.to_string(),
            pal,
            false,
            cx,
        ));

    let fec_mode = if tele.fec_enabled && tele.harq_enabled {
        "FEC + HARQ 已启用"
    } else if tele.fec_enabled {
        "FEC 已启用（HARQ 关闭）"
    } else {
        "未启用"
    };
    let fallback_status = if tele.fallback_active {
        "已回退至 AnyTLS 备链"
    } else {
        "主通道运行中"
    };
    let cut_sites_text = format_look_cut_sites_list(&tele.look_cut_sites);
    let mut recovery_card = grouped_card(cx)
        .child(telemetry_kv_row(
            "纠错模式",
            fec_mode.to_string(),
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row(
            "FEC / HARQ 恢复率",
            if tele.fec_delivered > 0 {
                format!(
                    "{:.2}%（恢复 {} / 交付 {}）",
                    tele.fec_repair_rate.max(0.0) * 100.0,
                    tele.fec_recovered,
                    tele.fec_delivered
                )
            } else if tele.streams_available {
                "就绪（流层自纠错，包层无样本）".to_string()
            } else {
                "就绪（暂无包层样本）".to_string()
            },
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row(
            "AnyTLS 回退状态",
            fallback_status.to_string(),
            pal,
            true,
            cx,
        ))
        .child(telemetry_kv_row(
            "累计回退次数",
            format!(
                "{} 次（静默 {} 次）",
                tele.fallback_count, tele.quiesce_count
            ),
            pal,
            cut_sites_text.is_some(),
            cx,
        ));
    if let Some(sites_text) = cut_sites_text {
        let cut_count = count_look_cut_sites(&tele.look_cut_sites);
        recovery_card = recovery_card.child(
            v_flex()
                .w_full()
                .px(px(14.0))
                .py(px(8.0))
                .gap(px(4.0))
                .child(
                    h_flex()
                        .w_full()
                        .items_center()
                        .justify_between()
                        .gap_3()
                        .child(
                            div()
                                .text_size(text_size(TextRole::Body))
                                .text_color(pal.text_secondary)
                                .child(t(lang, TextKey::TelemetryLookCutSitesLabel)),
                        )
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Label))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(pal.warning)
                                .child(cut_count.to_string()),
                        ),
                )
                .child(
                    div()
                        .w_full()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .child(sites_text),
                ),
        );
    }

    let scorecard_section = render_scorecard_section(tele, scorecard_open, lang, pal, cx);
    let mut body = v_flex()
        .w_full()
        .gap(px(14.0))
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("链路核心指标", cx))
                .child(overview_card),
        )
        .child(scorecard_section)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("纠错与回退", cx))
                .child(recovery_card),
        );

    if !tele.paths.is_empty() {
        let mut paths_card = grouped_card(cx);
        let total = tele.paths.len();
        for (idx, path) in tele.paths.iter().enumerate() {
            paths_card =
                paths_card.child(render_path_telemetry_row(path, idx + 1 < total, pal, cx));
        }
        body = body.child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("多路径逐路状态", cx))
                .child(paths_card),
        );
    }

    if tele.hops.iter().any(|h| h.hop > 0) {
        let mut hops_card = grouped_card(cx);
        let total = tele.hops.len();
        for (idx, hop) in tele.hops.iter().enumerate() {
            hops_card = hops_card.child(render_hop_telemetry_row(hop, idx + 1 < total, pal, cx));
        }
        body = body.child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("中继链逐跳指标", cx))
                .child(hops_card),
        );
    }

    body
}

fn scorecard_grade_color(grade: ScorecardGrade, pal: &Palette) -> Hsla {
    match grade {
        ScorecardGrade::Excellent => pal.connected,
        ScorecardGrade::Good => pal.brand,
        ScorecardGrade::Fair => pal.warning,
        ScorecardGrade::Poor => pal.danger,
    }
}

fn render_scorecard_score_row(
    tele: &OutboundTelemetry,
    lang: Language,
    divider: bool,
    pal: &Palette,
    cx: &gpui_kit::App,
) -> Div {
    let score_value = if tele.score_available {
        let grade = classify_scorecard_points(tele.score_points);
        let tint = scorecard_grade_color(grade, pal);
        let grade_label = format_scorecard_grade_label(grade, lang);
        h_flex()
            .items_center()
            .gap(px(6.0))
            .child(capability_tag(grade_label, tint, cx))
            .child(
                div()
                    .font(theme::mono_font(cx))
                    .text_size(text_size(TextRole::Label))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(tint)
                    .child(format!("{}/100", tele.score_points)),
            )
            .into_any_element()
    } else {
        div()
            .font(theme::mono_font(cx))
            .text_size(text_size(TextRole::Label))
            .font_weight(FontWeight::MEDIUM)
            .text_color(pal.text_tertiary)
            .child("暂未生成")
            .into_any_element()
    };

    let mut score_row = h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(8.0))
        .items_center()
        .justify_between()
        .gap_3()
        .child(
            div()
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_secondary)
                .child("链路评分"),
        )
        .child(score_value);
    if divider {
        score_row = score_row.border_b_1().border_color(pal.separator);
    }
    score_row
}

fn render_scorecard_section(
    tele: &OutboundTelemetry,
    scorecard_open: &Entity<bool>,
    lang: Language,
    pal: &Palette,
    cx: &gpui_kit::App,
) -> Div {
    let has_raw = !tele.scorecard.trim().is_empty();
    let has_updated_at = !tele.scorecard_updated_at.trim().is_empty();
    let expanded = *scorecard_open.read(cx);
    let toggle_state = scorecard_open.clone();

    let mut card = grouped_card(cx).child(render_scorecard_score_row(
        tele,
        lang,
        has_raw || has_updated_at,
        pal,
        cx,
    ));

    if has_updated_at {
        card = card.child(telemetry_kv_row(
            "评分更新时间",
            format_scorecard_timestamp(&tele.scorecard_updated_at),
            pal,
            has_raw,
            cx,
        ));
    }

    if has_raw {
        card = card.child(
            h_flex()
                .w_full()
                .px(px(14.0))
                .py(px(8.0))
                .items_center()
                .justify_between()
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_secondary)
                        .child("评分卡原文"),
                )
                .child(
                    Button::new("telemetry-toggle-scorecard")
                        .ghost()
                        .xsmall()
                        .icon(if expanded {
                            LucideIcon::ChevronUp
                        } else {
                            LucideIcon::ChevronDown
                        })
                        .label(if expanded { "收起" } else { "展开" })
                        .on_click(move |_, window, cx| {
                            toggle_state.update(cx, |open, cx| {
                                *open = !*open;
                                cx.notify();
                            });
                            window.refresh();
                        }),
                ),
        );
        if expanded {
            card = card.child(
                div().w_full().px(px(14.0)).pb(px(10.0)).child(
                    div()
                        .w_full()
                        .p(px(10.0))
                        .rounded(px(6.0))
                        .bg(pal.inset_fill)
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .child(tele.scorecard.clone()),
                ),
            );
        }
    }

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(section_label("周期链路评分卡", cx))
        .child(card)
}

fn telemetry_kv_row(
    label: &'static str,
    value: String,
    pal: &Palette,
    divider: bool,
    cx: &gpui_kit::App,
) -> Div {
    let mut row = h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(8.0))
        .items_center()
        .justify_between()
        .gap_3()
        .child(
            div()
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_secondary)
                .child(label),
        )
        .child(
            div()
                .min_w_0()
                .truncate()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Label))
                .font_weight(FontWeight::MEDIUM)
                .text_color(pal.text_primary)
                .child(value),
        );
    if divider {
        row = row.border_b_1().border_color(pal.separator);
    }
    row
}

fn render_path_telemetry_row(
    path: &PathTelemetry,
    divider: bool,
    pal: &Palette,
    cx: &gpui_kit::App,
) -> Div {
    let (state_label, state_color) = if path.dead {
        ("断连", pal.danger)
    } else if path.active {
        ("活跃", pal.connected)
    } else {
        ("备选", pal.text_tertiary)
    };
    let loss_out = if path.known {
        format!("{:.1}%", path.loss_rate.max(0.0) * 100.0)
    } else {
        "—".to_string()
    };
    let loss_in = if path.in_known {
        format!("{:.1}%", path.loss_in_rate.max(0.0) * 100.0)
    } else {
        "—".to_string()
    };
    let rtt = if path.rtt_ms > 0.0 {
        format!("{:.1} ms", path.rtt_ms)
    } else {
        "—".to_string()
    };

    let mut row = v_flex()
        .w_full()
        .px(px(14.0))
        .py(px(9.0))
        .gap(px(4.0))
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .child(
                    h_flex()
                        .items_center()
                        .gap_2()
                        .child(status_dot(state_color, 7.0, false))
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::CardTitle))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(pal.text_primary)
                                .child(format!("路径 #{}", path.id)),
                        )
                        .child(mono_pill(state_label, cx))
                        .when(path.pressed, |r| {
                            r.child(
                                div()
                                    .px_1p5()
                                    .py(px(1.0))
                                    .rounded(px(5.0))
                                    .bg(pal.warning.opacity(0.14))
                                    .text_size(text_size(TextRole::Micro))
                                    .text_color(pal.warning)
                                    .child("带宽受压"),
                            )
                        }),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(rtt),
                ),
        )
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(format!("丢包 ↑{loss_out}  ↓{loss_in}"))
                .child(format!("发 {} / 收 {}", path.sent, path.received)),
        );
    if divider {
        row = row.border_b_1().border_color(pal.separator);
    }
    row
}

fn render_hop_telemetry_row(
    hop: &HopTelemetry,
    divider: bool,
    pal: &Palette,
    cx: &gpui_kit::App,
) -> Div {
    let mut row = v_flex()
        .w_full()
        .px(px(14.0))
        .py(px(9.0))
        .gap(px(4.0))
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::CardTitle))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child(if hop.hop == 0 {
                            "首跳（本机 → 入口）".to_string()
                        } else {
                            format!("中继第 {} 跳", hop.hop)
                        }),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .text_color(pal.text_primary)
                        .child(format!(
                            "MinRTT {:.1} ms · {:.2} Mbps",
                            hop.min_rtt_ms, hop.btlbw_mbps
                        )),
                ),
        )
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(format!("丢包 {:.2}%", hop.loss_rate.max(0.0) * 100.0))
                .child(format!("窗口 {}–{} B", hop.window_lo, hop.window_hi)),
        );
    if divider {
        row = row.border_b_1().border_color(pal.separator);
    }
    row
}
