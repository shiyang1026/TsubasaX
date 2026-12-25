use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::chart::AreaChart;
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    ActiveTheme as _, Disableable as _, Icon, Sizable as _, Size, h_flex, v_flex,
};
use gpui_kit::{
    Context, FontWeight, Hsla, InteractiveElement as _, IntoElement, ParentElement as _,
    SharedString, StatefulInteractiveElement as _, Styled as _, Window, div, img, px,
};

use crate::i18n::{
    TextKey, format_bytes, format_latency, format_percent, format_speed, format_uptime,
    split_speed, t,
};
use crate::model::{LatencyTier, UiInboundMode, UiOutboundMode, classify_latency};
use crate::runtime::{TrafficSample, UiCommand};
use crate::service_probe::ServiceProbeStatus;
use crate::ui::components::{
    bento_card, circular_flag, icon_badge, micro_pill, page_header, pill_bar_shell,
    pill_segment_el, status_dot,
};
use crate::ui::theme;
use crate::ui::{NavPage, TsubasaXAppView};

pub fn render_dashboard(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;
    let has_nodes = snap.config.has_nodes();

    let actions = h_flex()
        .gap_2()
        .items_center()
        .child(
            Button::new("dash-speedtest-btn")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::Zap)
                .tooltip("测试全部节点延迟")
                .accessibility_label("Test all node delays")
                .disabled(!has_nodes || !snap.testing_nodes.is_empty())
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller.send(UiCommand::TestAllDelays);
                })),
        )
        .child(
            Button::new("dash-import-btn")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::Plus)
                .tooltip("导入 tsubasa:// 节点链接")
                .accessibility_label("Import tsubasa link")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_import_uri_dialog(window, cx);
                })),
        )
        .into_any_element();

    let header = page_header(
        "dashboard-header",
        t(lang, TextKey::NavDashboard),
        Some(actions),
        cx,
    );

    let mut content = v_flex().w_full().gap_4().child(header);
    if !has_nodes {
        content = content.child(render_onboarding_strip(view, window, cx));
    }

    let hero = render_hero_card(view, cx);
    let speed_cards = render_sparkline_cards(view, cx);
    let outbound_bar = render_outbound_pill_bar(view, cx);
    let inbound_cards = render_inbound_cards(view, cx);
    let service_card = render_service_status_card(view, cx);
    let telemetry_row = render_telemetry_strip(view, cx);

    content
        .child(hero)
        .child(speed_cards)
        .child(outbound_bar)
        .child(inbound_cards)
        .child(service_card)
        .children(telemetry_row)
}

#[allow(clippy::too_many_lines)]
fn render_hero_card(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;
    let running = snap.proxy_running;
    let is_busy = snap.busy_message.is_some();
    let is_error = matches!(
        snap.helper_state,
        crate::ipc_bridge::UiConnectionState::Error(_)
    );

    let active_node = snap.default_group_now();
    let active_delay = snap.node_delays.get(&active_node).copied().flatten();
    let green = theme::connected_green(cx);
    let gold = theme::gold_accent(cx);

    let (status_fill, status_color, status_text) = if running {
        (green.opacity(0.18), green, "运行中")
    } else if is_error {
        (cx.theme().danger.opacity(0.18), cx.theme().danger, "异常")
    } else {
        (cx.theme().secondary, cx.theme().muted_foreground, "未连接")
    };

    let mut badge_row = h_flex().gap_2().items_center().child(
        h_flex()
            .px_2p5()
            .py_0p5()
            .gap_1p5()
            .rounded_full()
            .items_center()
            .bg(status_fill)
            .child(status_dot(status_color, 6.0, false))
            .child(
                div()
                    .text_xs()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(status_color)
                    .child(status_text),
            ),
    );

    if let Some(ms) = active_delay {
        let tier_color = match classify_latency(Some(ms)) {
            LatencyTier::Good => green,
            LatencyTier::Fair => gold,
            LatencyTier::Poor | LatencyTier::Timeout => cx.theme().danger,
        };
        badge_row = badge_row.child(micro_pill(
            format_latency(Some(ms), lang),
            tier_color.opacity(0.14),
            tier_color,
        ));
    }

    if let Some(tele) = snap.active_telemetry() {
        let proto = match tele.active_transport.as_str() {
            "udp" => "UDP-BBR",
            "faketcp" => "FakeTCP",
            "tcp" | "tcp-fallback" | "stream" => "TCP",
            _ => "tsubasa",
        };
        badge_row = badge_row.child(micro_pill(proto, gold.opacity(0.15), gold));
        if tele.secured {
            badge_row = badge_row.child(micro_pill(
                "ML-KEM",
                cx.theme().secondary,
                cx.theme().secondary_foreground,
            ));
        }
    }

    let primary_title = if snap.config.has_nodes() {
        active_node
    } else {
        "未配置节点".to_string()
    };
    let live_exit = snap.service_probes.iter().find(|p| {
        (p.id == "google" || p.id == "chatgpt") && (p.region.is_some() || p.exit_ip.is_some())
    });
    let hero_flag = circular_flag(&primary_title, 30.0).or_else(|| {
        live_exit
            .and_then(|p| p.region.as_deref())
            .and_then(|reg| circular_flag(reg, 30.0))
    });

    let uptime_value = snap
        .connected_since
        .map_or_else(|| "--:--:--".to_string(), |s| format_uptime(s.elapsed()));
    let helper_label = if snap.helper_service_running {
        "特权服务"
    } else {
        "用户态"
    };
    let exit_meta = live_exit.and_then(|p| match (p.exit_ip.as_deref(), p.region.as_deref()) {
        (Some(ip), Some(reg)) => Some(format!("{ip} ({reg})")),
        (Some(ip), None) => Some(ip.to_string()),
        (None, Some(reg)) => Some(reg.to_string()),
        (None, None) => None,
    });

    let mut meta_row = h_flex()
        .flex_wrap()
        .gap_6()
        .pt_2()
        .child(meta_kv("运行时长", uptime_value, true, cx))
        .child(meta_kv(
            "本地端口",
            format!("127.0.0.1:{}", snap.config.settings.mixed_port),
            true,
            cx,
        ))
        .child(meta_kv(
            "活跃连接",
            snap.connections.len().to_string(),
            true,
            cx,
        ))
        .child(meta_kv("运行模式", helper_label.to_string(), false, cx));
    if let Some(exit_value) = exit_meta {
        meta_row = meta_row.child(meta_kv("实测出口", exit_value, true, cx));
    }

    let power_ring_bg = if running {
        gold.opacity(0.20)
    } else if is_error {
        cx.theme().danger.opacity(0.18)
    } else {
        cx.theme().secondary
    };
    let power_fill = if running {
        gold
    } else {
        cx.theme().secondary_hover
    };
    let power_icon_color = if running {
        cx.theme().primary_foreground
    } else {
        cx.theme().foreground
    };

    let power_tip = if is_busy {
        "正在处理代理状态…"
    } else if running {
        "点击停止代理"
    } else {
        "点击启动代理"
    };
    let mut power_button = div()
        .id("dash-power-button")
        .flex()
        .items_center()
        .justify_center()
        .flex_shrink_0()
        .size(px(80.0))
        .rounded_full()
        .bg(power_ring_bg)
        .tooltip(move |window, cx| Tooltip::new(power_tip).build(window, cx))
        .on_click(cx.listener(move |this, _, _, _| {
            if is_busy {
                return;
            }
            if running {
                this.controller.send(UiCommand::StopProxy);
            } else {
                this.controller.send(UiCommand::StartProxy);
            }
        }));
    if !is_busy {
        power_button = power_button.hover(|s| s.opacity(0.92));
    }
    let power_button = power_button.child(
        div()
            .flex()
            .items_center()
            .justify_center()
            .size(px(62.0))
            .rounded_full()
            .bg(power_fill)
            .text_color(power_icon_color)
            .child(if is_busy {
                Spinner::new().with_size(Size::Medium).into_any_element()
            } else {
                Icon::new(LucideIcon::Power)
                    .with_size(Size::Large)
                    .into_any_element()
            }),
    );

    let mut card = h_flex()
        .id("dash-hero-bento")
        .w_full()
        .px_6()
        .py_5()
        .justify_between()
        .items_center()
        .gap_4()
        .rounded(px(16.0))
        .bg(theme::hero_glow_bg(running, is_error, cx))
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap_2()
                .child(badge_row)
                .child({
                    let node_jump_tip = format!("{primary_title}（点击切换节点）");
                    h_flex().gap_3().items_center().children(hero_flag).child(
                        div()
                            .id("dash-active-node-jump")
                            .text_2xl()
                            .font_weight(FontWeight::BOLD)
                            .text_color(cx.theme().foreground)
                            .truncate()
                            .hover(|s| s.opacity(0.85))
                            .tooltip(move |window, cx| {
                                Tooltip::new(node_jump_tip.clone()).build(window, cx)
                            })
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.active_page = NavPage::Nodes;
                                cx.notify();
                            }))
                            .child(primary_title),
                    )
                })
                .child(meta_row),
        )
        .child(power_button);

    if !cx.theme().mode.is_dark() {
        card = card.shadow_xs();
    }
    card
}

fn meta_kv(
    title: &str,
    value: String,
    mono: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let mut val = div()
        .text_xs()
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(cx.theme().foreground)
        .child(value);
    if mono {
        val = val.font(theme::mono_font(cx));
    }
    v_flex()
        .gap_0p5()
        .child(
            div()
                .text_xs()
                .text_color(cx.theme().muted_foreground)
                .child(title.to_string()),
        )
        .child(val)
}

fn render_sparkline_cards(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let history: Vec<TrafficSample> = snap.traffic_history.iter().cloned().collect();
    let up_color = theme::up_chart_color(cx);
    let down_color = theme::down_chart_color(cx);

    let peak_up_kbps = history.iter().fold(0.0_f64, |acc, s| acc.max(s.up_kbps));
    let peak_down_kbps = history.iter().fold(0.0_f64, |acc, s| acc.max(s.down_kbps));

    let up_card = speed_sparkline_card(
        "dash-upload-card",
        "dash-upload-spark",
        LucideIcon::ArrowUp,
        "上传",
        up_color,
        snap.current_speed.up,
        snap.peak_up_bps,
        snap.upload_total,
        history.clone(),
        peak_up_kbps,
        true,
        cx,
    );
    let down_card = speed_sparkline_card(
        "dash-download-card",
        "dash-download-spark",
        LucideIcon::ArrowDown,
        "下载",
        down_color,
        snap.current_speed.down,
        snap.peak_down_bps,
        snap.download_total,
        history,
        peak_down_kbps,
        false,
        cx,
    );

    h_flex().w_full().gap_3().child(up_card).child(down_card)
}

#[allow(clippy::too_many_arguments)]
fn speed_sparkline_card(
    card_id: &'static str,
    chart_id: &'static str,
    icon: LucideIcon,
    label: &'static str,
    accent: Hsla,
    current_bps: u64,
    peak_bps: u64,
    total_bytes: u64,
    samples: Vec<TrafficSample>,
    series_peak_kbps: f64,
    is_upload: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let (num, unit) = split_speed(current_bps);
    let y_max = if series_peak_kbps <= 4.0 {
        8.0
    } else {
        (series_peak_kbps * 1.2).ceil()
    };

    let chart = AreaChart::new(samples)
        .id(chart_id)
        .appear(false)
        .x_axis(false)
        .y_axis(false)
        .grid(false)
        .y_domain(0.0, y_max)
        .tooltip_value(|_, _, v| SharedString::from(format_chart_kbps(v)))
        .x(|s: &TrafficSample| SharedString::from(s.label.clone()))
        .y(move |s: &TrafficSample| if is_upload { s.up_kbps } else { s.down_kbps })
        .stroke(accent)
        .fill(theme::sparkline_fill(accent))
        .linear()
        .name(label);

    let mut card = v_flex()
        .id(card_id)
        .flex_1()
        .min_w_0()
        .rounded(px(16.0))
        .bg(cx.theme().group_box)
        .overflow_hidden()
        .child(
            v_flex()
                .w_full()
                .px_5()
                .pt_4()
                .gap_1p5()
                .child(
                    h_flex()
                        .w_full()
                        .justify_between()
                        .items_center()
                        .child(
                            h_flex()
                                .gap_1p5()
                                .items_center()
                                .child(
                                    div()
                                        .text_color(accent)
                                        .child(Icon::new(icon).with_size(Size::XSmall)),
                                )
                                .child(
                                    div()
                                        .text_xs()
                                        .font_weight(FontWeight::MEDIUM)
                                        .text_color(cx.theme().muted_foreground)
                                        .child(label),
                                ),
                        )
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_xs()
                                .text_color(cx.theme().muted_foreground)
                                .child(format!("峰值 {}", format_speed(peak_bps))),
                        ),
                )
                .child(
                    h_flex()
                        .items_baseline()
                        .gap_1p5()
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_2xl()
                                .font_weight(FontWeight::BOLD)
                                .text_color(cx.theme().foreground)
                                .child(num),
                        )
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_xs()
                                .text_color(cx.theme().muted_foreground)
                                .child(unit),
                        ),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_xs()
                        .text_color(cx.theme().muted_foreground)
                        .child(format!("累计 {}", format_bytes(total_bytes))),
                ),
        )
        .child(div().w_full().h(px(64.0)).pt_1().child(chart));

    if !cx.theme().mode.is_dark() {
        card = card.shadow_xs();
    }
    card
}

fn format_chart_kbps(kbps: f64) -> String {
    if kbps <= 0.05 {
        "0 B/s".to_string()
    } else if kbps >= 1024.0 {
        format!("{:.1} MiB/s", kbps / 1024.0)
    } else {
        format!("{kbps:.0} KiB/s")
    }
}

fn render_outbound_pill_bar(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let lang = view.snapshot.config.settings.language;
    let current = view.snapshot.config.settings.outbound_mode;

    pill_bar_shell(cx)
        .child(
            h_flex()
                .pl_3()
                .pr_2()
                .gap_1p5()
                .items_center()
                .child(
                    div()
                        .text_color(cx.theme().muted_foreground)
                        .child(Icon::new(LucideIcon::Shuffle).with_size(Size::Small)),
                )
                .child(
                    div()
                        .text_xs()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(cx.theme().muted_foreground)
                        .child("出站"),
                ),
        )
        .child(
            pill_segment_el(
                "dash-out-rule",
                Some(LucideIcon::Shield),
                t(lang, TextKey::OutboundRule),
                current == UiOutboundMode::Rule,
                cx,
            )
            .on_click(cx.listener(|this, _, _, _| {
                this.controller
                    .send(UiCommand::SetOutboundMode(UiOutboundMode::Rule));
            })),
        )
        .child(
            pill_segment_el(
                "dash-out-global",
                Some(LucideIcon::Globe),
                t(lang, TextKey::OutboundGlobal),
                current == UiOutboundMode::Global,
                cx,
            )
            .on_click(cx.listener(|this, _, _, _| {
                this.controller
                    .send(UiCommand::SetOutboundMode(UiOutboundMode::Global));
            })),
        )
        .child(
            pill_segment_el(
                "dash-out-direct",
                Some(LucideIcon::Radio),
                t(lang, TextKey::OutboundDirect),
                current == UiOutboundMode::Direct,
                cx,
            )
            .on_click(cx.listener(|this, _, _, _| {
                this.controller
                    .send(UiCommand::SetOutboundMode(UiOutboundMode::Direct));
            })),
        )
}

#[allow(clippy::too_many_lines)]
fn render_inbound_cards(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let inbound = view.snapshot.config.settings.inbound_mode;
    let is_busy = view.snapshot.busy_message.is_some();
    let is_sys = inbound == UiInboundMode::SystemProxy;
    let is_tun = inbound == UiInboundMode::Tun;
    let gold = theme::gold_accent(cx);
    let hover_bg = cx.theme().secondary;

    let mut sys_card = bento_card(cx)
        .id("dash-inbound-sys-card")
        .flex_1()
        .py_3p5()
        .px_4()
        .border_1()
        .border_color(if is_sys {
            gold.opacity(0.55)
        } else {
            cx.theme().transparent
        })
        .tooltip(|window, cx| {
            Tooltip::new("配置 Windows 系统 HTTP/SOCKS 代理，无需管理员权限").build(window, cx)
        })
        .on_click(cx.listener(move |this, _, window, cx| {
            if !is_busy && !is_sys {
                this.request_inbound_mode(UiInboundMode::SystemProxy, window, cx);
            }
        }));
    if !is_busy && !is_sys {
        sys_card = sys_card.hover(move |s| s.bg(hover_bg));
    }
    let sys_card = sys_card.child(
        h_flex()
            .w_full()
            .justify_between()
            .items_center()
            .child(
                h_flex()
                    .gap_3()
                    .items_center()
                    .child(icon_badge(
                        LucideIcon::Network,
                        if is_sys {
                            gold.opacity(0.18)
                        } else {
                            cx.theme().secondary
                        },
                        if is_sys {
                            gold
                        } else {
                            cx.theme().muted_foreground
                        },
                        36.0,
                    ))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(cx.theme().foreground)
                            .child("系统代理"),
                    ),
            )
            .child(if is_sys {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(22.0))
                    .rounded_full()
                    .bg(gold)
                    .text_color(cx.theme().primary_foreground)
                    .child(Icon::new(LucideIcon::Check).with_size(Size::XSmall))
            } else {
                div()
                    .size(px(22.0))
                    .rounded_full()
                    .border_1()
                    .border_color(cx.theme().input)
            }),
    );

    let mut tun_card = bento_card(cx)
        .id("dash-inbound-tun-card")
        .flex_1()
        .py_3p5()
        .px_4()
        .border_1()
        .border_color(if is_tun {
            gold.opacity(0.55)
        } else {
            cx.theme().transparent
        })
        .tooltip(|window, cx| {
            Tooltip::new("通过虚拟网卡接管全局 TCP/UDP 流量（首次开启需注册特权服务）")
                .build(window, cx)
        })
        .on_click(cx.listener(move |this, _, window, cx| {
            if !is_busy && !is_tun {
                this.request_inbound_mode(UiInboundMode::Tun, window, cx);
            }
        }));
    if !is_busy && !is_tun {
        tun_card = tun_card.hover(move |s| s.bg(hover_bg));
    }
    let tun_card = tun_card.child(
        h_flex()
            .w_full()
            .justify_between()
            .items_center()
            .child(
                h_flex()
                    .gap_3()
                    .items_center()
                    .child(icon_badge(
                        LucideIcon::ShieldCheck,
                        if is_tun {
                            gold.opacity(0.18)
                        } else {
                            cx.theme().secondary
                        },
                        if is_tun {
                            gold
                        } else {
                            cx.theme().muted_foreground
                        },
                        36.0,
                    ))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(cx.theme().foreground)
                            .child("虚拟网卡"),
                    ),
            )
            .child(if is_tun {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(22.0))
                    .rounded_full()
                    .bg(gold)
                    .text_color(cx.theme().primary_foreground)
                    .child(Icon::new(LucideIcon::Check).with_size(Size::XSmall))
            } else {
                div()
                    .size(px(22.0))
                    .rounded_full()
                    .border_1()
                    .border_color(cx.theme().input)
            }),
    );

    h_flex().w_full().gap_3().child(sys_card).child(tun_card)
}

#[allow(clippy::too_many_lines)]
fn render_service_status_card(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let green = theme::connected_green(cx);
    let gold = theme::gold_accent(cx);
    let danger = cx.theme().danger;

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

    let summary_pill = if any_checking {
        micro_pill("检测中", gold.opacity(0.16), gold)
    } else if tested_count == 0 {
        micro_pill(
            "点击测速",
            cx.theme().secondary,
            cx.theme().muted_foreground,
        )
    } else if issue_count > 0 {
        micro_pill(format!("{issue_count} 项异常"), gold.opacity(0.20), gold)
    } else if tested_count < total_services {
        micro_pill(
            format!("{tested_count}/{total_services} 正常"),
            green.opacity(0.16),
            green,
        )
    } else {
        micro_pill("全部正常", green.opacity(0.16), green)
    };

    let header = h_flex()
        .w_full()
        .justify_between()
        .items_center()
        .gap_3()
        .child(
            h_flex()
                .gap_2p5()
                .items_center()
                .child(
                    div()
                        .text_color(cx.theme().muted_foreground)
                        .child(Icon::new(LucideIcon::Activity).with_size(Size::Small)),
                )
                .child(
                    div()
                        .text_sm()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(cx.theme().foreground)
                        .child("服务状态"),
                )
                .child(summary_pill),
        )
        .child(
            h_flex()
                .gap_1()
                .items_center()
                .child(if snap.probing_services {
                    div()
                        .px_2()
                        .child(Spinner::new().with_size(Size::XSmall).color(gold))
                        .into_any_element()
                } else {
                    Button::new("dash-probe-all-services")
                        .ghost()
                        .with_size(Size::XSmall)
                        .icon(LucideIcon::Zap)
                        .tooltip("检测全部常用服务连通性与解锁状态")
                        .accessibility_label("Probe all services")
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
                        .accessibility_label("Open service status drawer")
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.open_service_status_sheet(window, cx);
                        })),
                ),
        );

    let mut grid = div().w_full().grid().grid_cols(2).gap_2p5();
    let tile_hover = cx.theme().secondary_hover;
    for item in snap.service_probes.iter().filter(|p| p.pinned_on_dashboard) {
        let (dot_color, text_color) = match item.status {
            ServiceProbeStatus::Available { .. } => (green, cx.theme().foreground),
            ServiceProbeStatus::OriginalsOnly { .. } | ServiceProbeStatus::RegionUnsupported => {
                (gold, gold)
            }
            ServiceProbeStatus::Blocked | ServiceProbeStatus::Failed => (danger, danger),
            ServiceProbeStatus::Untested | ServiceProbeStatus::Checking => {
                (cx.theme().muted_foreground, cx.theme().muted_foreground)
            }
        };
        let service_id = item.id.clone();
        let tile_id = SharedString::from(format!("dash-service-{}", item.id));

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
                .text_color(text_color)
                .child(item.status.display_text())
                .into_any_element()
        };

        let tile_busy =
            snap.probing_services || matches!(item.status, ServiceProbeStatus::Checking);
        let tile_tip = if tile_busy {
            format!("正在检测 {}…", item.name)
        } else {
            match (item.region.as_deref(), item.exit_ip.as_deref()) {
                (Some(reg), Some(ip)) => format!("{} · {reg} ({ip})（点击重新检测）", item.name),
                (Some(reg), None) => format!("{} · {reg}（点击重新检测）", item.name),
                _ => format!("点击检测 {}", item.name),
            }
        };
        let mut tile = h_flex()
            .id(tile_id)
            .w_full()
            .px_3()
            .py_2p5()
            .gap_3()
            .rounded(px(12.0))
            .items_center()
            .justify_between()
            .bg(cx.theme().secondary)
            .tooltip(move |window, cx| Tooltip::new(tile_tip.clone()).build(window, cx))
            .on_click(cx.listener(move |this, _, _, _| {
                if !tile_busy {
                    this.controller
                        .send(UiCommand::ProbeSingleService(service_id.clone()));
                }
            }));
        if !tile_busy {
            tile = tile.hover(move |s| s.bg(tile_hover));
        }
        grid = grid.child(
            tile.child(
                h_flex()
                    .gap_2p5()
                    .items_center()
                    .min_w_0()
                    .child(
                        div()
                            .relative()
                            .flex()
                            .items_center()
                            .justify_center()
                            .flex_shrink_0()
                            .size(px(30.0))
                            .rounded(px(8.0))
                            .bg(cx.theme().group_box)
                            .font(theme::mono_font(cx))
                            .text_xs()
                            .font_weight(FontWeight::BOLD)
                            .text_color(cx.theme().foreground)
                            .child(item.badge.clone())
                            .child(
                                div()
                                    .absolute()
                                    .right(px(-2.0))
                                    .bottom(px(-2.0))
                                    .child(status_dot(dot_color, 7.0, false)),
                            ),
                    )
                    .child(
                        div()
                            .text_xs()
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(cx.theme().muted_foreground)
                            .truncate()
                            .child(item.name.clone()),
                    ),
            )
            .child(status_el),
        );
    }

    bento_card(cx)
        .id("dash-service-status-card")
        .gap_3()
        .py_4()
        .child(header)
        .child(grid)
}

fn render_telemetry_strip(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> Option<gpui_kit::AnyElement> {
    let tele = view.snapshot.active_telemetry()?;

    let fec_text = if tele.fec_enabled {
        format_percent(tele.fec_repair_rate)
    } else {
        "关".to_string()
    };

    Some(
        bento_card(cx)
            .id("dash-telemetry-bento")
            .py_3p5()
            .px_5()
            .child(
                h_flex()
                    .w_full()
                    .justify_between()
                    .items_center()
                    .gap_4()
                    .flex_wrap()
                    .child(meta_kv(
                        "RTT / 最小",
                        format!("{:.0} / {:.0} ms", tele.rtt_ms, tele.min_rtt_ms),
                        true,
                        cx,
                    ))
                    .child(meta_kv("丢包率", format_percent(tele.loss_rate), true, cx))
                    .child(meta_kv("FEC 修复", fec_text, true, cx))
                    .child(meta_kv(
                        "估算带宽",
                        format!("{:.1} Mbps", tele.btlbw_mbps),
                        true,
                        cx,
                    ))
                    .child(meta_kv(
                        "流 / 回退",
                        format!("{} / {}", tele.open_streams, tele.fallback_count),
                        true,
                        cx,
                    )),
            )
            .into_any_element(),
    )
}

fn render_onboarding_strip(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let lang = view.snapshot.config.settings.language;
    bento_card(cx).id("dash-onboarding-strip").py_4().child(
        h_flex()
            .w_full()
            .justify_between()
            .items_center()
            .gap_4()
            .flex_wrap()
            .child(
                h_flex()
                    .gap_3()
                    .items_center()
                    .child(img("brand/tsubasax-icon.png").size(px(36.0)).rounded_lg())
                    .child(
                        div()
                            .text_base()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(cx.theme().foreground)
                            .child("导入节点开始使用"),
                    ),
            )
            .child(
                h_flex()
                    .gap_2()
                    .child(
                        Button::new("onboard-add-sub")
                            .primary()
                            .with_size(Size::Small)
                            .icon(LucideIcon::Link)
                            .label(t(lang, TextKey::ActionAddSubscription))
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.open_add_subscription_dialog(window, cx);
                            })),
                    )
                    .child(
                        Button::new("onboard-import-uri")
                            .with_size(Size::Small)
                            .icon(LucideIcon::Plus)
                            .label("tsubasa://")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.open_import_uri_dialog(window, cx);
                            })),
                    )
                    .child(
                        Button::new("onboard-add-manual")
                            .ghost()
                            .with_size(Size::Small)
                            .icon(LucideIcon::Server)
                            .label("手动")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.open_manual_node_dialog(window, cx);
                            })),
                    ),
            ),
    )
}
