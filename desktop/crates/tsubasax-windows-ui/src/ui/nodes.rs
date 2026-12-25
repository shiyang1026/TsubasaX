use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    ActiveTheme as _, Disableable as _, Icon, Sizable as _, Size, h_flex, v_flex,
};
use gpui_kit::{
    Context, FontWeight, InteractiveElement as _, IntoElement, MouseButton, ParentElement as _,
    SharedString, StatefulInteractiveElement as _, Styled as _, Window, div, px,
};

use crate::i18n::{TextKey, format_latency, t};
use crate::model::{GROUP_DEFAULT, LatencyTier, classify_latency};
use crate::runtime::UiCommand;
use crate::ui::TsubasaXAppView;
use crate::ui::components::{
    circular_flag, compact_empty, grouped_card, micro_pill, page_header, section_label,
};
use crate::ui::theme;

const TAB_ALL_NODES: &str = "__all__";

#[allow(clippy::too_many_lines)]
pub fn render_nodes(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;

    let toolbar = h_flex()
        .gap_1p5()
        .items_center()
        .child(
            Button::new("nodes-add-sub")
                .primary()
                .with_size(Size::Small)
                .icon(LucideIcon::Link)
                .label("订阅")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_add_subscription_dialog(window, cx);
                })),
        )
        .child(
            Button::new("nodes-import-uri")
                .with_size(Size::Small)
                .icon(LucideIcon::Plus)
                .label("链接")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_import_uri_dialog(window, cx);
                })),
        )
        .child(
            Button::new("nodes-add-manual")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::Server)
                .tooltip("手动添加节点")
                .accessibility_label("Add node manually")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_manual_node_dialog(window, cx);
                })),
        )
        .child(
            Button::new("nodes-refresh-subs")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::RefreshCw)
                .tooltip("刷新全部订阅")
                .accessibility_label("Refresh all subscriptions")
                .disabled(snap.config.subscriptions.is_empty() || snap.busy_message.is_some())
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller.send(UiCommand::RefreshAllSubscriptions);
                })),
        )
        .child(
            Button::new("nodes-test-delays")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::Zap)
                .tooltip("并发测试全部节点延迟")
                .accessibility_label("Test all node delays")
                .disabled(!snap.config.has_nodes() || !snap.testing_nodes.is_empty())
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller.send(UiCommand::TestAllDelays);
                })),
        )
        .into_any_element();

    let header = page_header(
        "nodes-header",
        t(lang, TextKey::NavNodes),
        Some(toolbar),
        cx,
    );

    let mut page = v_flex().w_full().gap_4().child(header);

    if !snap.config.subscriptions.is_empty() {
        page = page.child(render_subscriptions_section(view, cx));
    }

    if !snap.config.has_nodes() && snap.groups.is_empty() {
        return page.child(
            grouped_card(cx).child(compact_empty(
                LucideIcon::Globe,
                "暂无节点",
                Some(
                    h_flex()
                        .gap_2()
                        .child(
                            Button::new("nodes-empty-sub")
                                .primary()
                                .with_size(Size::Small)
                                .icon(LucideIcon::Link)
                                .label("添加订阅")
                                .on_click(cx.listener(|this, _, window, cx| {
                                    this.open_add_subscription_dialog(window, cx);
                                })),
                        )
                        .child(
                            Button::new("nodes-empty-uri")
                                .with_size(Size::Small)
                                .icon(LucideIcon::Plus)
                                .label("导入链接")
                                .on_click(cx.listener(|this, _, window, cx| {
                                    this.open_import_uri_dialog(window, cx);
                                })),
                        )
                        .into_any_element(),
                ),
                cx,
            )),
        );
    }

    let active_tab = resolve_active_group_tab(view);
    let cols = if window.viewport_size().width < px(1120.0) {
        2
    } else {
        3
    };
    let group_pills = render_group_pills(view, &active_tab, cx);
    let node_grid = if active_tab == TAB_ALL_NODES {
        render_all_nodes_grid(view, cols, cx).into_any_element()
    } else {
        render_group_members_grid(view, &active_tab, cols, cx).into_any_element()
    };

    page.child(group_pills).child(node_grid)
}

fn resolve_active_group_tab(view: &TsubasaXAppView) -> String {
    let snap = &view.snapshot;
    if let Some(selected) = view.selected_node_group.as_deref() {
        if selected == TAB_ALL_NODES {
            return TAB_ALL_NODES.to_string();
        }
        if snap.groups.iter().any(|g| g.tag == selected) {
            return selected.to_string();
        }
    }
    if snap.groups.iter().any(|g| g.tag == GROUP_DEFAULT) {
        GROUP_DEFAULT.to_string()
    } else if let Some(first) = snap.groups.first() {
        first.tag.clone()
    } else {
        TAB_ALL_NODES.to_string()
    }
}

fn render_group_pills(
    view: &TsubasaXAppView,
    active_tab: &str,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let mut tabs: Vec<(String, String)> = view
        .snapshot
        .groups
        .iter()
        .map(|g| (g.tag.clone(), g.tag.clone()))
        .collect();
    tabs.push((TAB_ALL_NODES.to_string(), "全部节点".to_string()));

    let mut row = h_flex().w_full().gap_2().flex_wrap().items_center();
    for (idx, (key, label)) in tabs.into_iter().enumerate() {
        let is_active = key == active_tab;
        let bg = if is_active {
            cx.theme().primary
        } else {
            cx.theme().group_box
        };
        let hover_bg = if is_active {
            cx.theme().primary_hover
        } else {
            cx.theme().secondary
        };
        let fg = if is_active {
            cx.theme().primary_foreground
        } else {
            cx.theme().muted_foreground
        };
        let target_key = key.clone();
        row = row.child(
            div()
                .id(("node-group-pill", idx))
                .px_4()
                .py_1p5()
                .rounded_full()
                .bg(bg)
                .text_sm()
                .font_weight(if is_active {
                    FontWeight::SEMIBOLD
                } else {
                    FontWeight::MEDIUM
                })
                .text_color(fg)
                .hover(move |s| s.bg(hover_bg))
                .on_click(cx.listener(move |this, _, _, cx| {
                    this.selected_node_group = Some(target_key.clone());
                    cx.notify();
                }))
                .child(label),
        );
    }
    row
}

#[allow(clippy::too_many_lines)]
fn render_group_members_grid(
    view: &TsubasaXAppView,
    group_tag: &str,
    cols: u16,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;
    let Some(group) = snap.groups.iter().find(|g| g.tag == group_tag) else {
        return div().into_any_element();
    };
    let selectable = group.group_type.eq_ignore_ascii_case("selector");
    let gold = theme::gold_accent(cx);
    let green = theme::connected_green(cx);

    let mut grid = div().w_full().grid().grid_cols(cols).gap_3();
    for (idx, member) in group.all.iter().enumerate() {
        let is_active = *member == group.now;
        let recorded_delay = snap.node_delays.get(member).copied();
        let delay_from_group = group.delays.get(member).copied().filter(|&d| d > 0);
        let proto = snap
            .config
            .nodes
            .iter()
            .find(|n| n.name == *member)
            .map_or_else(
                || {
                    if member.eq_ignore_ascii_case("direct") {
                        "Direct".to_string()
                    } else {
                        "Group".to_string()
                    }
                },
                |n| format!("tsubasa · {}", n.transport),
            );
        let is_testing = snap.testing_nodes.contains(member);
        let delay_target = member.clone();
        let delay_inner = if is_testing {
            Spinner::new()
                .with_size(Size::XSmall)
                .color(gold)
                .into_any_element()
        } else if let Some(ms) = recorded_delay.flatten().or(delay_from_group) {
            let color = match classify_latency(Some(ms)) {
                LatencyTier::Good => green,
                LatencyTier::Fair => gold,
                LatencyTier::Poor | LatencyTier::Timeout => cx.theme().danger,
            };
            div()
                .font(theme::mono_font(cx))
                .text_xs()
                .font_weight(FontWeight::MEDIUM)
                .text_color(color)
                .child(format_latency(Some(ms), lang))
                .into_any_element()
        } else if matches!(recorded_delay, Some(None)) {
            div()
                .font(theme::mono_font(cx))
                .text_xs()
                .font_weight(FontWeight::MEDIUM)
                .text_color(cx.theme().danger)
                .child(format_latency(None, lang))
                .into_any_element()
        } else {
            div()
                .text_color(gold.opacity(0.8))
                .child(Icon::new(LucideIcon::Zap).with_size(Size::XSmall))
                .into_any_element()
        };
        let delay_hover = cx.theme().secondary_hover;
        let delay_id = SharedString::from(format!("group-delay-{}-{idx}-{member}", group.tag));
        let delay_tip = if is_testing {
            "正在测速…"
        } else {
            "点击测试该节点延迟"
        };
        let mut delay_el = div()
            .id(delay_id)
            .px_1p5()
            .py_0p5()
            .rounded(px(6.0))
            .tooltip(move |window, cx| Tooltip::new(delay_tip).build(window, cx))
            .on_mouse_down(MouseButton::Left, |_, _, cx| {
                cx.stop_propagation();
            })
            .on_click(cx.listener(move |this, _, _, cx| {
                cx.stop_propagation();
                if !is_testing {
                    this.controller
                        .send(UiCommand::TestSingleNodeDelay(delay_target.clone()));
                }
            }));
        if !is_testing {
            delay_el = delay_el.hover(move |s| s.bg(delay_hover));
        }
        let delay_el = delay_el.child(delay_inner);

        let hover_bg = cx.theme().secondary;
        let card_id = SharedString::from(format!("node-card-{}-{idx}-{member}", group.tag));
        let mut card = v_flex()
            .id(card_id)
            .min_w_0()
            .p_4()
            .gap_3()
            .rounded(px(14.0))
            .bg(cx.theme().group_box)
            .border_1()
            .border_color(if is_active {
                gold.opacity(0.65)
            } else {
                cx.theme().transparent
            });

        if !cx.theme().mode.is_dark() {
            card = card.shadow_xs();
        }
        if selectable {
            card = card.hover(move |s| s.bg(hover_bg));
        }

        if selectable {
            let g_tag = group.tag.clone();
            let m_name = member.clone();
            card = card.on_click(cx.listener(move |this, _, _, _| {
                this.controller.send(UiCommand::SelectGroupMember {
                    group: g_tag.clone(),
                    member: m_name.clone(),
                });
            }));
        }

        let check_el = if is_active {
            div()
                .flex()
                .items_center()
                .justify_center()
                .flex_shrink_0()
                .size(px(22.0))
                .rounded_full()
                .bg(gold)
                .text_color(cx.theme().primary_foreground)
                .child(Icon::new(LucideIcon::Check).with_size(Size::XSmall))
                .into_any_element()
        } else {
            div().size(px(22.0)).into_any_element()
        };

        let member_flag = circular_flag(member, 20.0);
        card = card
            .child(
                h_flex()
                    .w_full()
                    .justify_between()
                    .items_center()
                    .gap_2()
                    .child(
                        h_flex()
                            .min_w_0()
                            .gap_2()
                            .items_center()
                            .children(member_flag)
                            .child(
                                div()
                                    .min_w_0()
                                    .text_sm()
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(cx.theme().foreground)
                                    .truncate()
                                    .child(member.clone()),
                            ),
                    )
                    .child(check_el),
            )
            .child(
                h_flex()
                    .w_full()
                    .justify_between()
                    .items_center()
                    .child(
                        div()
                            .text_xs()
                            .text_color(cx.theme().muted_foreground)
                            .truncate()
                            .child(proto),
                    )
                    .child(delay_el),
            );

        grid = grid.child(card);
    }

    grid.into_any_element()
}

#[allow(clippy::too_many_lines)]
fn render_all_nodes_grid(
    view: &TsubasaXAppView,
    cols: u16,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;
    let current = snap.default_group_now();
    let gold = theme::gold_accent(cx);
    let green = theme::connected_green(cx);

    let mut grid = div().w_full().grid().grid_cols(cols).gap_3();
    for node in &snap.config.nodes {
        let is_active = node.name == current;
        let recorded_delay = snap.node_delays.get(&node.name).copied();
        let node_id = node.id;
        let node_name = node.name.clone();
        let del_node_name = node.name.clone();

        let is_testing = snap.testing_nodes.contains(&node.name);
        let delay_target = node.name.clone();
        let delay_inner = if is_testing {
            Spinner::new()
                .with_size(Size::XSmall)
                .color(gold)
                .into_any_element()
        } else if let Some(ms) = recorded_delay.flatten() {
            let color = match classify_latency(Some(ms)) {
                LatencyTier::Good => green,
                LatencyTier::Fair => gold,
                LatencyTier::Poor | LatencyTier::Timeout => cx.theme().danger,
            };
            div()
                .font(theme::mono_font(cx))
                .text_xs()
                .font_weight(FontWeight::MEDIUM)
                .text_color(color)
                .child(format_latency(Some(ms), lang))
                .into_any_element()
        } else if matches!(recorded_delay, Some(None)) {
            div()
                .font(theme::mono_font(cx))
                .text_xs()
                .font_weight(FontWeight::MEDIUM)
                .text_color(cx.theme().danger)
                .child(format_latency(None, lang))
                .into_any_element()
        } else {
            div()
                .text_color(gold.opacity(0.8))
                .child(Icon::new(LucideIcon::Zap).with_size(Size::XSmall))
                .into_any_element()
        };
        let delay_hover = cx.theme().secondary_hover;
        let delay_id = SharedString::from(format!("all-node-delay-{node_id}"));
        let delay_tip = if is_testing {
            "正在测速…"
        } else {
            "点击测试该节点延迟"
        };
        let mut delay_el = div()
            .id(delay_id)
            .px_1p5()
            .py_0p5()
            .rounded(px(6.0))
            .tooltip(move |window, cx| Tooltip::new(delay_tip).build(window, cx))
            .on_mouse_down(MouseButton::Left, |_, _, cx| {
                cx.stop_propagation();
            })
            .on_click(cx.listener(move |this, _, _, cx| {
                cx.stop_propagation();
                if !is_testing {
                    this.controller
                        .send(UiCommand::TestSingleNodeDelay(delay_target.clone()));
                }
            }));
        if !is_testing {
            delay_el = delay_el.hover(move |s| s.bg(delay_hover));
        }
        let delay_el = delay_el.child(delay_inner);

        let mut tags = format!("tsubasa · {}", node.transport);
        if node.obfs {
            tags.push_str(" · obfs");
        }
        if !node.pin.is_empty() {
            tags.push_str(" · pin");
        }

        let hover_bg = cx.theme().secondary;
        let card_id = SharedString::from(format!("all-node-card-{node_id}"));
        let del_btn_id = SharedString::from(format!("node-del-{node_id}"));
        let mut card = v_flex()
            .id(card_id)
            .min_w_0()
            .p_4()
            .gap_3()
            .rounded(px(14.0))
            .bg(cx.theme().group_box)
            .border_1()
            .border_color(if is_active {
                gold.opacity(0.65)
            } else {
                cx.theme().transparent
            })
            .hover(move |s| s.bg(hover_bg))
            .on_click(cx.listener(move |this, _, _, _| {
                this.controller.send(UiCommand::SelectGroupMember {
                    group: GROUP_DEFAULT.to_string(),
                    member: node_name.clone(),
                });
            }));

        if !cx.theme().mode.is_dark() {
            card = card.shadow_xs();
        }

        let node_flag = circular_flag(&node.name, 20.0);
        card = card
            .child(
                h_flex()
                    .w_full()
                    .justify_between()
                    .items_center()
                    .gap_2()
                    .child(
                        h_flex()
                            .min_w_0()
                            .gap_2()
                            .items_center()
                            .children(node_flag)
                            .child(
                                div()
                                    .min_w_0()
                                    .text_sm()
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(cx.theme().foreground)
                                    .truncate()
                                    .child(node.name.clone()),
                            ),
                    )
                    .child(
                        div()
                            .on_mouse_down(MouseButton::Left, |_, _, cx| {
                                cx.stop_propagation();
                            })
                            .child(
                                Button::new(del_btn_id)
                                    .ghost()
                                    .with_size(Size::XSmall)
                                    .icon(LucideIcon::Trash)
                                    .tooltip("删除节点")
                                    .accessibility_label("Delete node")
                                    .on_click(cx.listener(move |this, _, window, cx| {
                                        cx.stop_propagation();
                                        let ctrl = this.controller.clone();
                                        this.confirm_action(
                                            format!("删除节点 \"{del_node_name}\"？"),
                                            "删除后该节点将从本地配置与代理列表中移除。",
                                            "删除节点",
                                            true,
                                            window,
                                            cx,
                                            move || ctrl.send(UiCommand::DeleteNode(node_id)),
                                        );
                                    })),
                            ),
                    ),
            )
            .child(
                h_flex()
                    .w_full()
                    .justify_between()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .text_xs()
                            .text_color(cx.theme().muted_foreground)
                            .truncate()
                            .child(tags),
                    )
                    .child(delay_el),
            );

        grid = grid.child(card);
    }

    grid
}

fn render_subscriptions_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let mut card = grouped_card(cx);
    let total = snap.config.subscriptions.len();

    for (idx, sub) in snap.config.subscriptions.iter().enumerate() {
        let sub_id = sub.id;
        let sub_name = sub.name.clone();
        let count = snap
            .config
            .nodes
            .iter()
            .filter(|n| n.subscription_id == Some(sub.id))
            .count();

        let row_id = SharedString::from(format!("sub-row-{sub_id}"));
        let sync_id = SharedString::from(format!("sub-sync-{sub_id}"));
        let del_id = SharedString::from(format!("sub-del-{sub_id}"));
        let mut row = h_flex()
            .id(row_id)
            .w_full()
            .px_4()
            .py_3()
            .justify_between()
            .items_center()
            .gap_3()
            .child(
                h_flex()
                    .min_w_0()
                    .gap_2p5()
                    .items_center()
                    .child(
                        div()
                            .text_color(theme::gold_accent(cx))
                            .child(Icon::new(LucideIcon::Link).with_size(Size::Small)),
                    )
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(cx.theme().foreground)
                            .truncate()
                            .child(sub.name.clone()),
                    )
                    .child(micro_pill(
                        format!("{count}"),
                        cx.theme().secondary,
                        cx.theme().muted_foreground,
                    )),
            )
            .child(
                h_flex()
                    .gap_1()
                    .items_center()
                    .child(
                        Button::new(sync_id)
                            .ghost()
                            .with_size(Size::XSmall)
                            .icon(LucideIcon::RefreshCw)
                            .tooltip("刷新此订阅")
                            .accessibility_label("Refresh subscription")
                            .disabled(snap.busy_message.is_some())
                            .on_click(cx.listener(move |this, _, _, _| {
                                this.controller.send(UiCommand::RefreshSubscription(sub_id));
                            })),
                    )
                    .child(
                        Button::new(del_id)
                            .ghost()
                            .with_size(Size::XSmall)
                            .icon(LucideIcon::Trash)
                            .tooltip("删除订阅")
                            .accessibility_label("Delete subscription")
                            .on_click(cx.listener(move |this, _, window, cx| {
                                let ctrl = this.controller.clone();
                                this.confirm_action(
                                    format!("删除订阅 \"{sub_name}\"？"),
                                    format!("将同时移除该订阅来源及其包含的 {count} 个节点。"),
                                    "删除订阅",
                                    true,
                                    window,
                                    cx,
                                    move || ctrl.send(UiCommand::DeleteSubscription(sub_id)),
                                );
                            })),
                    ),
            );

        if idx + 1 < total {
            row = row.border_b_1().border_color(theme::hairline_color(cx));
        }
        card = card.child(row);
    }

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label("订阅", cx))
        .child(card)
}
