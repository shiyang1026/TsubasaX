use std::cell::Cell;
use std::rc::Rc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::checkbox::Checkbox;
use gpui_kit::component::dialog::DialogButtonProps;
use gpui_kit::component::input::{Input, InputState, Textarea, TextareaState};
use gpui_kit::component::label::Label;
use gpui_kit::component::menu::{ContextMenuExt as _, DropdownMenu as _, PopupMenuItem};
use gpui_kit::component::notification::Notification;
use gpui_kit::component::select::{Select, SelectState};
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    Disableable as _, Icon, IndexPath, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    Anchor, AnyElement, App, AppContext as _, Context, Focusable as _, FontWeight,
    InteractiveElement as _, IntoElement, MouseButton, ParentElement as _, SharedString,
    StatefulInteractiveElement as _, Styled as _, Window, div, prelude::FluentBuilder as _, px,
};
use url::Url;

use crate::diagnostics::redact_text;
use crate::model::{
    GROUP_AI, GROUP_AUTO, GROUP_DEFAULT, GROUP_DIRECT_CN, GROUP_FALLBACK, OUTBOUND_DIRECT,
    SubscriptionSource, TsubasaNode,
};
use crate::presentation::{
    is_valid_http_url, resolve_group_members, resolve_group_selection, resolve_member_chain,
    resolve_member_delay,
};
use crate::runtime::{RuntimeSnapshot, UiCommand};
use crate::tsubasa_uri::{
    TRANSPORT_AUTO, TRANSPORT_FAKETCP, TRANSPORT_FAKETCP_AUTO, TRANSPORT_TCP, TRANSPORT_UDP,
    normalize_tls_pin, parse_host_port_strict, parse_subscription_body,
};
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, circular_flag, empty_state, grouped_card, latency_display,
};
use crate::ui::theme::{self, TextRole, layout, text_size};
use crate::ui::{PolicySegment, TsubasaXAppView};

const MAX_POLICY_GROUP_CARDS: usize = 3;
const TRANSPORT_OPTIONS: [(&str, &str); 5] = [
    (TRANSPORT_UDP, "UDP"),
    (TRANSPORT_TCP, "TCP"),
    (TRANSPORT_AUTO, "AUTO"),
    (TRANSPORT_FAKETCP, "FAKETCP"),
    (TRANSPORT_FAKETCP_AUTO, "FAKETCP-AUTO"),
];

#[derive(Clone)]
struct PolicyGroupCardData {
    tag: String,
    now: String,
    all: Vec<String>,
    selectable: bool,
}

#[allow(clippy::too_many_lines)]
pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let snap = &view.snapshot;
    let seg_idx = match view.policy_segment {
        PolicySegment::Groups => 0,
        PolicySegment::Subscriptions => 1,
    };
    let weak = cx.entity().downgrade();

    h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("policy-segment-tabs")
                .segmented()
                .small()
                .selected_index(seg_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    let next = match *idx {
                        1 => PolicySegment::Subscriptions,
                        _ => PolicySegment::Groups,
                    };
                    if this.policy_segment != next {
                        this.policy_segment = next;
                        cx.notify();
                    }
                }))
                .child(Tab::new().label("策略组"))
                .child(Tab::new().label("订阅与节点")),
        )
        .child(
            h_flex()
                .gap_1()
                .items_center()
                .child(
                    Button::new("nodes-refresh-subs")
                        .ghost()
                        .small()
                        .icon(LucideIcon::RefreshCw)
                        .tooltip("刷新全部订阅 (Ctrl+R)")
                        .accessibility_label("刷新全部订阅")
                        .disabled(
                            snap.config.subscriptions.is_empty() || snap.busy_message.is_some(),
                        )
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.request_refresh_subscriptions(window, cx);
                        })),
                )
                .child(
                    Button::new("nodes-test-delays")
                        .ghost()
                        .small()
                        .icon(LucideIcon::Gauge)
                        .tooltip("全部节点测速 (Ctrl+Shift+T)")
                        .accessibility_label("全部节点测速")
                        .disabled(!snap.config.has_nodes() || !snap.testing_nodes.is_empty())
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.request_test_all_nodes(window, cx);
                        })),
                )
                .child(
                    Button::new("nodes-add-menu")
                        .ghost()
                        .small()
                        .icon(LucideIcon::Plus)
                        .dropdown_caret(true)
                        .tooltip("添加订阅或节点")
                        .accessibility_label("添加订阅或节点")
                        .dropdown_menu_with_anchor(Anchor::TopRight, move |menu, _, _| {
                            let w_sub = weak.clone();
                            let w_uri = weak.clone();
                            let w_clip = weak.clone();
                            let w_manual = weak.clone();
                            menu.item(
                                PopupMenuItem::new("添加订阅链接…")
                                    .icon(Icon::new(LucideIcon::Link))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_sub.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.open_add_subscription_dialog(window, cx);
                                            });
                                        }
                                    }),
                            )
                            .item(
                                PopupMenuItem::new("导入 tsubasa:// 链接…")
                                    .icon(Icon::new(LucideIcon::FileText))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_uri.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.open_bulk_import_dialog(window, cx);
                                            });
                                        }
                                    }),
                            )
                            .item(
                                PopupMenuItem::new("从剪贴板导入")
                                    .icon(Icon::new(LucideIcon::ClipboardPaste))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_clip.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.import_from_clipboard(window, cx);
                                            });
                                        }
                                    }),
                            )
                            .separator()
                            .item(
                                PopupMenuItem::new("手动新建节点…")
                                    .icon(Icon::new(LucideIcon::Server))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_manual.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.open_node_editor_dialog(None, window, cx);
                                            });
                                        }
                                    }),
                            )
                        }),
                ),
        )
        .into_any_element()
}

pub fn render_nodes(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    match view.policy_segment {
        PolicySegment::Groups => render_policy_groups_tab(view, window, cx).into_any_element(),
        PolicySegment::Subscriptions => {
            render_subscriptions_and_nodes_tab(view, cx).into_any_element()
        }
    }
}

#[allow(clippy::too_many_lines)]
fn render_policy_groups_tab(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let groups = resolve_policy_groups(snap);
    let active_tag = resolve_active_group_tag(view, &groups);
    let active_group = groups
        .iter()
        .find(|g| g.tag == active_tag)
        .cloned()
        .or_else(|| groups.first().cloned());

    let mut cards_row = h_flex().w_full().gap(px(12.0));
    for group in &groups {
        cards_row = cards_row.child(render_policy_group_card(
            snap,
            group,
            group.tag == active_tag,
            cx,
        ));
    }

    let grid_section = active_group.map_or_else(
        || div().into_any_element(),
        |group| render_selected_group_section(view, &group, window, cx).into_any_element(),
    );

    v_flex()
        .w_full()
        .gap(px(18.0))
        .child(cards_row)
        .child(grid_section)
}

fn render_policy_group_card(
    snap: &RuntimeSnapshot,
    group: &PolicyGroupCardData,
    selected: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let (chain_text, _) = resolve_member_chain(&group.now, &snap.groups);
    let reading = resolve_member_delay(&group.now, &group.tag, &snap.groups, &snap.node_delays);
    let (delay_text, delay_color) = latency_display(reading, cx);

    let bg = if selected {
        pal.tile_selected
    } else {
        pal.card
    };
    let hover_bg = if selected {
        pal.tile_selected
    } else {
        pal.subtle_fill
    };
    let border_color = if selected { pal.brand } else { pal.separator };
    let target_tag = group.tag.clone();
    let card_id = SharedString::from(format!("policy-group-card-{}", group.tag));

    v_flex()
        .id(card_id)
        .flex_1()
        .min_w_0()
        .p(px(13.0))
        .gap(px(6.0))
        .rounded(layout::TILE_RADIUS)
        .bg(bg)
        .border(if selected { px(1.5) } else { px(1.0) })
        .border_color(border_color)
        .hover(move |s| s.bg(hover_bg))
        .on_click(cx.listener(move |this, _, _, cx| {
            if this.selected_node_group.as_deref() != Some(target_tag.as_str()) {
                this.selected_node_group = Some(target_tag.clone());
                cx.notify();
            }
        }))
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(text_size(TextRole::Section))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(group.tag.clone()),
                )
                .child(
                    div()
                        .flex_shrink_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(delay_color)
                        .child(delay_text),
                ),
        )
        .child(
            div()
                .w_full()
                .truncate()
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_secondary)
                .child(chain_text),
        )
}

#[allow(clippy::too_many_lines)]
fn render_selected_group_section(
    view: &TsubasaXAppView,
    group: &PolicyGroupCardData,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let filter_raw = view.node_filter_input.read(cx).value().to_string();
    let filter = filter_raw.trim().to_ascii_lowercase();

    let mut members: Vec<String> = group
        .all
        .iter()
        .filter(|member| {
            if filter.is_empty() {
                return true;
            }
            let display = display_member_name(member);
            member.to_ascii_lowercase().contains(&filter)
                || display.to_ascii_lowercase().contains(&filter)
        })
        .cloned()
        .collect();

    if view.sort_nodes_by_latency {
        members.sort_by(|a, b| {
            let key_a = latency_sort_key(snap, group, a);
            let key_b = latency_sort_key(snap, group, b);
            key_a.cmp(&key_b)
        });
    }

    let sort_active = view.sort_nodes_by_latency;
    let sort_tip = if sort_active {
        "恢复默认顺序"
    } else {
        "按延迟排序"
    };
    let mut sort_btn = Button::new("policy-sort-latency")
        .small()
        .icon(LucideIcon::ArrowUpDown)
        .label("延迟")
        .tooltip(sort_tip)
        .accessibility_label(sort_tip)
        .on_click(cx.listener(|this, _, _, cx| {
            this.sort_nodes_by_latency = !this.sort_nodes_by_latency;
            cx.notify();
        }));
    sort_btn = if sort_active {
        sort_btn
            .outline()
            .bg(pal.brand.opacity(0.10))
            .border_color(pal.brand.opacity(0.45))
            .text_color(pal.brand)
    } else {
        sort_btn.outline()
    };

    let header = h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_3()
        .child(
            h_flex()
                .items_baseline()
                .gap_2()
                .child(
                    div()
                        .text_size(text_size(TextRole::Section))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(group.tag.clone()),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_tertiary)
                        .child(format!("{} 项", members.len())),
                ),
        )
        .child(
            h_flex()
                .items_center()
                .gap_2()
                .child(
                    div().w(px(150.0)).child(
                        Input::new(&view.node_filter_input)
                            .small()
                            .cleanable(true)
                            .prefix(Icon::new(LucideIcon::Search).with_size(Size::XSmall)),
                    ),
                )
                .child(sort_btn),
        );

    let body = if group.all.is_empty() {
        grouped_card(cx)
            .min_h(px(200.0))
            .justify_center()
            .child(empty_state(
                LucideIcon::WifiOff,
                "暂无可用节点",
                "点击右上角 + 导入订阅或手动添加节点",
                cx,
            ))
            .into_any_element()
    } else if members.is_empty() {
        grouped_card(cx)
            .min_h(px(200.0))
            .justify_center()
            .child(empty_state(
                LucideIcon::WifiOff,
                "无匹配节点",
                "请调整筛选关键字",
                cx,
            ))
            .into_any_element()
    } else {
        let cols = if window.viewport_size().width < px(960.0) {
            2
        } else {
            3
        };
        let mut grid = div().w_full().grid().grid_cols(cols).gap(px(10.0));
        for member in &members {
            grid = grid.child(render_node_tile(snap, group, member, cx));
        }
        grid.into_any_element()
    };

    v_flex().w_full().gap(px(12.0)).child(header).child(body)
}

#[allow(clippy::too_many_lines)]
fn render_node_tile(
    snap: &RuntimeSnapshot,
    group: &PolicyGroupCardData,
    member: &str,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let is_active = member == group.now;
    let is_real_node = snap.config.nodes.iter().any(|n| n.name == member);
    let is_testing = snap.testing_nodes.contains(member);
    let reading = resolve_member_delay(member, &group.tag, &snap.groups, &snap.node_delays);
    let (delay_text, delay_color) = latency_display(reading, cx);
    let subtitle = member_subtitle(snap, member);
    let display_title = display_member_name(member);

    let delay_inner = if is_testing {
        Spinner::new()
            .with_size(Size::XSmall)
            .color(pal.brand)
            .into_any_element()
    } else {
        div()
            .font(theme::mono_font(cx))
            .text_size(text_size(TextRole::Label))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(delay_color)
            .child(delay_text)
            .into_any_element()
    };

    let delay_element = if is_real_node {
        let test_target = member.to_string();
        let delay_id = SharedString::from(format!("policy-delay-{}-{member}", group.tag));
        let hover_fill = pal.subtle_fill;
        let tip = if is_testing {
            "正在测速…"
        } else {
            "测试此节点延迟"
        };
        div()
            .id(delay_id)
            .px_1p5()
            .py_0p5()
            .rounded(px(6.0))
            .tooltip(move |window, cx| Tooltip::new(tip).build(window, cx))
            .when(!is_testing, |el| el.hover(move |s| s.bg(hover_fill)))
            .on_mouse_down(MouseButton::Left, |_, _, cx| {
                cx.stop_propagation();
            })
            .on_click(cx.listener(move |this, _, _, cx| {
                cx.stop_propagation();
                if !is_testing {
                    this.controller
                        .send(UiCommand::TestSingleNodeDelay(test_target.clone()));
                }
            }))
            .child(delay_inner)
            .into_any_element()
    } else {
        div().px_1().child(delay_inner).into_any_element()
    };

    let tile_id = SharedString::from(format!("policy-tile-{}-{member}", group.tag));
    let bg = if is_active {
        pal.tile_selected
    } else {
        pal.card
    };
    let hover_bg = if is_active {
        pal.tile_selected
    } else {
        pal.subtle_fill
    };
    let border_color = if is_active { pal.brand } else { pal.separator };

    let mut tile = v_flex()
        .id(tile_id)
        .min_w_0()
        .p(px(13.0))
        .gap(px(8.0))
        .rounded(layout::TILE_RADIUS)
        .bg(bg)
        .border(if is_active { px(1.5) } else { px(1.0) })
        .border_color(border_color)
        .shadow(theme::card_shadow(cx));

    if group.selectable {
        let g_tag = group.tag.clone();
        let m_name = member.to_string();
        tile = tile
            .hover(move |s| s.bg(hover_bg))
            .on_click(cx.listener(move |this, _, _, _| {
                this.controller.send(UiCommand::SelectGroupMember {
                    group: g_tag.clone(),
                    member: m_name.clone(),
                });
            }));
    }

    let flag = circular_flag(member, 18.0);
    let check_icon = is_active.then(|| {
        div()
            .flex_shrink_0()
            .text_color(pal.brand)
            .child(Icon::new(LucideIcon::CircleCheck).with_size(Size::Small))
    });

    tile = tile
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .child(
                    h_flex()
                        .min_w_0()
                        .flex_1()
                        .items_center()
                        .gap_2()
                        .children(flag)
                        .child(
                            div()
                                .min_w_0()
                                .truncate()
                                .text_size(text_size(TextRole::Nav))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(pal.text_primary)
                                .child(display_title),
                        ),
                )
                .children(check_icon),
        )
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .child(
                    div()
                        .min_w_0()
                        .flex_1()
                        .truncate()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(subtitle),
                )
                .child(delay_element),
        );

    if is_real_node {
        let weak = cx.entity().downgrade();
        let member_for_menu = member.to_string();
        tile.context_menu(move |menu, _, _| {
            let weak_test = weak.clone();
            let target = member_for_menu.clone();
            menu.item(
                PopupMenuItem::new("测试此节点延迟")
                    .icon(Icon::new(LucideIcon::Gauge))
                    .disabled(is_testing)
                    .on_click(move |_, _, cx| {
                        if let Some(entity) = weak_test.upgrade() {
                            entity.update(cx, |this, _| {
                                this.controller
                                    .send(UiCommand::TestSingleNodeDelay(target.clone()));
                            });
                        }
                    }),
            )
        })
        .into_any_element()
    } else {
        tile.into_any_element()
    }
}

#[allow(clippy::too_many_lines)]
fn render_subscriptions_and_nodes_tab(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);

    let subs_header = section_header_row(
        "订阅源",
        snap.config.subscriptions.len(),
        Button::new("subs-add-btn")
            .outline()
            .small()
            .icon(LucideIcon::Plus)
            .label("添加订阅")
            .on_click(cx.listener(|this, _, window, cx| {
                this.open_add_subscription_dialog(window, cx);
            }))
            .into_any_element(),
        cx,
    );

    let mut subs_card = grouped_card(cx).rounded(layout::TILE_RADIUS);
    if snap.config.subscriptions.is_empty() {
        subs_card = subs_card.child(
            div()
                .w_full()
                .px(px(16.0))
                .py(px(18.0))
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_tertiary)
                .child("尚未添加订阅源，可点击「添加订阅」或右上角 + 导入。"),
        );
    } else {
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
            let redacted_url = redact_text(&sub.url);
            let error_icon = sub.last_error.clone().map(|err_msg| {
                let err_id = SharedString::from(format!("sub-err-{sub_id}"));
                div()
                    .id(err_id)
                    .flex_shrink_0()
                    .text_color(pal.warning)
                    .tooltip(move |window, cx| Tooltip::new(err_msg.clone()).build(window, cx))
                    .child(Icon::new(LucideIcon::TriangleAlert).with_size(Size::XSmall))
            });

            let row_id = SharedString::from(format!("sub-row-{sub_id}"));
            let refresh_id = SharedString::from(format!("sub-refresh-{sub_id}"));
            let del_id = SharedString::from(format!("sub-delete-{sub_id}"));
            let row = h_flex()
                .id(row_id)
                .w_full()
                .px(px(16.0))
                .py(px(11.0))
                .items_center()
                .justify_between()
                .gap_3()
                .when(idx + 1 < total, |el| {
                    el.border_b_1().border_color(pal.separator)
                })
                .child(
                    v_flex()
                        .min_w_0()
                        .flex_1()
                        .gap(px(2.0))
                        .child(
                            h_flex()
                                .min_w_0()
                                .items_center()
                                .gap_1p5()
                                .child(
                                    div()
                                        .min_w_0()
                                        .truncate()
                                        .text_size(text_size(TextRole::Nav))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(pal.text_primary)
                                        .child(sub.name.clone()),
                                )
                                .children(error_icon),
                        )
                        .child(
                            div()
                                .w_full()
                                .truncate()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_tertiary)
                                .child(redacted_url),
                        ),
                )
                .child(
                    h_flex()
                        .flex_shrink_0()
                        .items_center()
                        .gap_2()
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Label))
                                .text_color(pal.text_secondary)
                                .child(format!("{count} 节点")),
                        )
                        .child(
                            Button::new(refresh_id)
                                .ghost()
                                .xsmall()
                                .icon(LucideIcon::RefreshCw)
                                .tooltip("刷新订阅")
                                .accessibility_label("刷新订阅")
                                .disabled(snap.busy_message.is_some())
                                .on_click(cx.listener(move |this, _, _, _| {
                                    this.controller.send(UiCommand::RefreshSubscription(sub_id));
                                })),
                        )
                        .child(
                            Button::new(del_id)
                                .ghost()
                                .xsmall()
                                .icon(Icon::new(LucideIcon::Trash).text_color(pal.danger))
                                .tooltip("删除订阅及其节点")
                                .accessibility_label("删除订阅及其节点")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    let ctrl = this.controller.clone();
                                    this.confirm_action(
                                        format!("删除订阅「{sub_name}」？"),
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
            subs_card = subs_card.child(row);
        }
    }

    let nodes_header = section_header_row(
        "全部节点",
        snap.config.nodes.len(),
        Button::new("nodes-new-btn")
            .outline()
            .small()
            .icon(LucideIcon::Plus)
            .label("新建节点")
            .on_click(cx.listener(|this, _, window, cx| {
                this.open_node_editor_dialog(None, window, cx);
            }))
            .into_any_element(),
        cx,
    );

    let mut nodes_card = grouped_card(cx).rounded(layout::TILE_RADIUS);
    if snap.config.nodes.is_empty() {
        nodes_card = nodes_card.child(
            div()
                .w_full()
                .px(px(16.0))
                .py(px(18.0))
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_tertiary)
                .child("暂无节点记录。"),
        );
    } else {
        let total = snap.config.nodes.len();
        for (idx, node) in snap.config.nodes.iter().enumerate() {
            let node_id = node.id;
            let node_name = node.name.clone();
            let node_for_edit = node.clone();
            let is_from_sub = node.subscription_id.is_some();
            let meta = format!("{} · {}", node.transport.to_ascii_uppercase(), node.server);

            let row_id = SharedString::from(format!("all-node-row-{node_id}"));
            let check_id = SharedString::from(format!("node-toggle-{node_id}"));
            let edit_id = SharedString::from(format!("node-edit-{node_id}"));
            let del_id = SharedString::from(format!("node-delete-{node_id}"));

            let source_tag = is_from_sub.then(|| {
                div()
                    .px(px(6.0))
                    .py(px(1.0))
                    .rounded(px(5.0))
                    .bg(pal.subtle_fill)
                    .text_size(text_size(TextRole::Micro))
                    .text_color(pal.text_tertiary)
                    .child("订阅")
            });

            let row = h_flex()
                .id(row_id)
                .w_full()
                .px(px(16.0))
                .py(px(10.0))
                .items_center()
                .justify_between()
                .gap_3()
                .when(idx + 1 < total, |el| {
                    el.border_b_1().border_color(pal.separator)
                })
                .child(
                    h_flex()
                        .min_w_0()
                        .flex_1()
                        .items_center()
                        .gap_3()
                        .child(
                            Checkbox::new(check_id)
                                .small()
                                .checked(node.enabled)
                                .accessibility_label(format!("启用节点 {}", node.name))
                                .on_change(cx.listener(move |this, checked: &bool, _, _| {
                                    this.controller.send(UiCommand::ToggleNode {
                                        id: node_id,
                                        enabled: *checked,
                                    });
                                })),
                        )
                        .child(
                            v_flex()
                                .min_w_0()
                                .flex_1()
                                .gap(px(2.0))
                                .when(!node.enabled, |el| el.opacity(0.6))
                                .child(
                                    div()
                                        .min_w_0()
                                        .truncate()
                                        .text_size(text_size(TextRole::Nav))
                                        .font_weight(FontWeight::MEDIUM)
                                        .text_color(pal.text_primary)
                                        .child(node.name.clone()),
                                )
                                .child(
                                    div()
                                        .min_w_0()
                                        .truncate()
                                        .font(theme::mono_font(cx))
                                        .text_size(text_size(TextRole::Caption))
                                        .text_color(pal.text_tertiary)
                                        .child(meta),
                                ),
                        ),
                )
                .child(
                    h_flex()
                        .flex_shrink_0()
                        .items_center()
                        .gap_2()
                        .children(source_tag)
                        .child(
                            Button::new(edit_id)
                                .outline()
                                .xsmall()
                                .label("编辑")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.open_node_editor_dialog(
                                        Some(node_for_edit.clone()),
                                        window,
                                        cx,
                                    );
                                })),
                        )
                        .child(
                            Button::new(del_id)
                                .ghost()
                                .xsmall()
                                .icon(Icon::new(LucideIcon::Trash).text_color(pal.danger))
                                .tooltip("删除节点")
                                .accessibility_label("删除节点")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    let ctrl = this.controller.clone();
                                    this.confirm_action(
                                        format!("删除节点「{node_name}」？"),
                                        "删除后该节点将从本地配置与代理列表中移除。",
                                        "删除节点",
                                        true,
                                        window,
                                        cx,
                                        move || ctrl.send(UiCommand::DeleteNode(node_id)),
                                    );
                                })),
                        ),
                );
            nodes_card = nodes_card.child(row);
        }
    }

    v_flex()
        .w_full()
        .gap(px(18.0))
        .child(
            v_flex()
                .w_full()
                .gap(px(10.0))
                .child(subs_header)
                .child(subs_card),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(10.0))
                .child(nodes_header)
                .child(nodes_card),
        )
}

fn section_header_row(
    title: &'static str,
    count: usize,
    action: AnyElement,
    cx: &App,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_2()
        .child(
            h_flex()
                .items_baseline()
                .gap_2()
                .child(
                    div()
                        .text_size(text_size(TextRole::Section))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(title),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_tertiary)
                        .child(format!("{count} 项")),
                ),
        )
        .child(action)
}

impl TsubasaXAppView {
    pub fn import_from_clipboard(&self, window: &mut Window, cx: &mut Context<Self>) {
        let raw = cx
            .read_from_clipboard()
            .and_then(|item| item.text())
            .unwrap_or_default();
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::notify_warning("剪贴板为空", window, cx);
            return;
        }

        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("http://") || lower.starts_with("https://") {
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
            return;
        }

        match parse_subscription_body(trimmed.as_bytes()) {
            Ok(nodes) => {
                let count = nodes.len();
                self.controller.send(UiCommand::AddNodes(nodes));
                self.push_toast(true, &format!("已导入 {count} 个节点"), window, cx);
            }
            Err(err) => {
                self.push_toast(false, &format!("导入失败：{err}"), window, cx);
            }
        }
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_bulk_import_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let text_state = cx.new(|cx| {
            TextareaState::new(window, cx)
                .placeholder("tsubasa://password@host:port?transport=auto&obfs=tls#HK-01")
                .soft_wrap(true)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                text_state.focus_handle(cx).focus(window, cx);
            }
            let pal = theme::palette(cx);
            let state_paste = text_state.clone();
            let state_ok = text_state.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = state_ok.read(cx).value().to_string();
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    window.push_notification(Notification::error("请输入至少一条链接"), cx);
                    return false;
                }
                match parse_subscription_body(trimmed.as_bytes()) {
                    Ok(nodes) => {
                        let count = nodes.len();
                        ctrl_ok.send(UiCommand::AddNodes(nodes));
                        window.push_notification(
                            Notification::success(format!("已导入 {count} 个节点")),
                            cx,
                        );
                        true
                    }
                    Err(err) => {
                        window.push_notification(
                            Notification::error(format!("导入失败：{err}")),
                            cx,
                        );
                        false
                    }
                }
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .w(px(480.0))
                .title("导入 tsubasa:// 节点链接")
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .gap_2()
                                .child(
                                    div()
                                        .flex_1()
                                        .min_w_0()
                                        .text_size(text_size(TextRole::Body))
                                        .text_color(pal.text_secondary)
                                        .child(
                                            "支持单条或多行 tsubasa:// 链接，或 Base64 编码的订阅文本。",
                                        ),
                                )
                                .child(
                                    Button::new("bulk-import-paste")
                                        .outline()
                                        .xsmall()
                                        .icon(LucideIcon::ClipboardPaste)
                                        .label("粘贴剪贴板")
                                        .on_click(move |_, window, cx| {
                                            let clip = cx
                                                .read_from_clipboard()
                                                .and_then(|item| item.text())
                                                .unwrap_or_default();
                                            if clip.trim().is_empty() {
                                                window.push_notification(
                                                    Notification::warning("剪贴板为空"),
                                                    cx,
                                                );
                                                return;
                                            }
                                            state_paste.update(cx, |s, cx| {
                                                s.set_value(clip, window, cx);
                                            });
                                        }),
                                ),
                        )
                        .child(
                            Textarea::new(&text_state)
                                .h(px(150.0))
                                .font(theme::mono_font(cx)),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "导入", on_confirm))
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_node_editor_dialog(
        &mut self,
        existing: Option<TsubasaNode>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let is_edit = existing.is_some();
        let initial_name = existing
            .as_ref()
            .map_or_else(String::new, |n| n.name.clone());
        let initial_server = existing
            .as_ref()
            .map_or_else(String::new, |n| n.server.clone());
        let initial_transport = existing
            .as_ref()
            .map_or_else(|| TRANSPORT_AUTO.to_string(), |n| n.transport.clone());
        let initial_obfs = existing.as_ref().is_some_and(|n| n.obfs);
        let initial_sni = existing
            .as_ref()
            .map_or_else(String::new, |n| n.sni.clone());
        let initial_pin = existing
            .as_ref()
            .map_or_else(String::new, |n| n.pin.clone());
        let initial_look = existing
            .as_ref()
            .map_or_else(String::new, |n| n.look.clone());
        let initial_via = existing
            .as_ref()
            .map_or_else(String::new, |n| n.via.clone());

        let name_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("Tokyo-01")
                .default_value(initial_name)
        });
        let server_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("example.com:443")
                .default_value(initial_server)
        });
        let pwd_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder(if is_edit {
                    "留空保持不变"
                } else {
                    "必填"
                })
                .masked(true)
        });
        let transport_idx = TRANSPORT_OPTIONS
            .iter()
            .position(|(val, _)| val.eq_ignore_ascii_case(&initial_transport))
            .unwrap_or(2);
        let transport_labels: Vec<SharedString> = TRANSPORT_OPTIONS
            .iter()
            .map(|(_, label)| SharedString::from(*label))
            .collect();
        let transport_select = cx.new(|cx| {
            SelectState::new(
                transport_labels,
                Some(IndexPath::new(transport_idx)),
                window,
                cx,
            )
        });
        let obfs_state = cx.new(|_| initial_obfs);
        let sni_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选")
                .default_value(initial_sni)
        });
        let pin_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选 64 位十六进制")
                .default_value(initial_pin)
        });
        let look_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选（quic / tls）")
                .default_value(initial_look)
        });
        let via_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选")
                .default_value(initial_via)
        });

        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();
        let existing_rc = Rc::new(existing);
        let title = if is_edit {
            "编辑节点"
        } else {
            "新建节点"
        };

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                name_in.focus_handle(cx).focus(window, cx);
            }
            let pal = theme::palette(cx);
            let obfs_checked = *obfs_state.read(cx);
            let obfs_toggle = obfs_state.clone();

            let n_ok = name_in.clone();
            let s_ok = server_in.clone();
            let p_ok = pwd_in.clone();
            let tr_ok = transport_select.clone();
            let obfs_ok = obfs_state.clone();
            let sni_ok = sni_in.clone();
            let pin_ok = pin_in.clone();
            let look_ok = look_in.clone();
            let via_ok = via_in.clone();
            let existing_ok = Rc::clone(&existing_rc);
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let transport_label = tr_ok
                    .read(cx)
                    .selected_value()
                    .map_or(TRANSPORT_AUTO, SharedString::as_ref);
                let transport = TRANSPORT_OPTIONS
                    .iter()
                    .find(|(_, label)| label.eq_ignore_ascii_case(transport_label))
                    .map_or(TRANSPORT_AUTO, |(val, _)| *val);

                let draft = NodeEditorDraft {
                    name: n_ok.read(cx).value().to_string(),
                    server: s_ok.read(cx).value().to_string(),
                    password: p_ok.read(cx).value().to_string(),
                    transport: transport.to_string(),
                    obfs: *obfs_ok.read(cx),
                    sni: sni_ok.read(cx).value().to_string(),
                    pin: pin_ok.read(cx).value().to_string(),
                    look: look_ok.read(cx).value().to_string(),
                    via: via_ok.read(cx).value().to_string(),
                };
                match validate_and_build_node(&draft, existing_ok.as_ref().as_ref()) {
                    Ok((node, editing)) => {
                        if editing {
                            ctrl_ok.send(UiCommand::UpdateNode(node));
                        } else {
                            ctrl_ok.send(UiCommand::AddNode(node));
                        }
                        window.push_notification(Notification::success("节点已保存"), cx);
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
                .w(px(480.0))
                .title(title)
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            v_flex()
                                .gap_2()
                                .child(
                                    div()
                                        .text_size(text_size(TextRole::Caption))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(pal.text_secondary)
                                        .child("基础配置"),
                                )
                                .child(
                                    h_flex()
                                        .w_full()
                                        .gap_2p5()
                                        .child(
                                            v_flex()
                                                .flex_1()
                                                .min_w_0()
                                                .gap_1()
                                                .child(Label::new("节点名称").text_xs())
                                                .child(Input::new(&name_in).small()),
                                        )
                                        .child(
                                            v_flex()
                                                .flex_1()
                                                .min_w_0()
                                                .gap_1()
                                                .child(Label::new("服务器地址").text_xs())
                                                .child(Input::new(&server_in).small()),
                                        ),
                                )
                                .child(
                                    h_flex()
                                        .w_full()
                                        .gap_2p5()
                                        .child(
                                            v_flex()
                                                .flex_1()
                                                .min_w_0()
                                                .gap_1()
                                                .child(Label::new("密码").text_xs())
                                                .child(Input::new(&pwd_in).small()),
                                        )
                                        .child(
                                            v_flex()
                                                .w(px(160.0))
                                                .flex_shrink_0()
                                                .gap_1()
                                                .child(Label::new("传输方式").text_xs())
                                                .child(Select::new(&transport_select).small()),
                                        ),
                                ),
                        )
                        .child(div().h(px(1.0)).w_full().bg(pal.separator))
                        .child(
                            v_flex()
                                .gap_2()
                                .child(
                                    div()
                                        .text_size(text_size(TextRole::Caption))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(pal.text_secondary)
                                        .child("高级选项"),
                                )
                                .child(
                                    h_flex()
                                        .w_full()
                                        .items_center()
                                        .justify_between()
                                        .py_0p5()
                                        .child(Label::new("启用混淆（Obfs）").text_xs())
                                        .child(
                                            Switch::new("node-editor-obfs")
                                                .small()
                                                .checked(obfs_checked)
                                                .accessibility_label("启用混淆")
                                                .on_change(move |checked: &bool, window, cx| {
                                                    obfs_toggle.update(cx, |v, cx| {
                                                        *v = *checked;
                                                        cx.notify();
                                                    });
                                                    window.refresh();
                                                }),
                                        ),
                                )
                                .child(
                                    v_flex()
                                        .gap_1()
                                        .child(Label::new("SNI").text_xs())
                                        .child(Input::new(&sni_in).small()),
                                )
                                .child(
                                    v_flex()
                                        .gap_1()
                                        .child(Label::new("TLS Pin（SHA-256）").text_xs())
                                        .child(Input::new(&pin_in).small()),
                                )
                                .child(
                                    h_flex()
                                        .w_full()
                                        .gap_2p5()
                                        .child(
                                            v_flex()
                                                .flex_1()
                                                .min_w_0()
                                                .gap_1()
                                                .child(Label::new("伪装模式（look）").text_xs())
                                                .child(Input::new(&look_in).small()),
                                        )
                                        .child(
                                            v_flex()
                                                .flex_1()
                                                .min_w_0()
                                                .gap_1()
                                                .child(Label::new("中继密钥（via）").text_xs())
                                                .child(Input::new(&via_in).small()),
                                        ),
                                ),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }
}

struct NodeEditorDraft {
    name: String,
    server: String,
    password: String,
    transport: String,
    obfs: bool,
    sni: String,
    pin: String,
    look: String,
    via: String,
}

#[allow(clippy::too_many_lines)]
fn validate_and_build_node(
    draft: &NodeEditorDraft,
    existing: Option<&TsubasaNode>,
) -> Result<(TsubasaNode, bool), String> {
    let server = parse_host_port_strict(&draft.server).map_err(|err| err.to_string())?;
    let password_input = draft.password.clone();
    if existing.is_none() && password_input.trim().is_empty() {
        return Err("新建节点必须填写密码".to_string());
    }
    let pin = normalize_tls_pin(&draft.pin).map_err(|err| err.to_string())?;
    let sni = draft.sni.trim().to_string();
    let look = draft.look.trim().to_ascii_lowercase();
    let via = draft.via.trim().to_string();
    let transport = draft.transport.as_str();

    if !via.is_empty() && matches!(transport, TRANSPORT_TCP | TRANSPORT_AUTO) {
        return Err(format!("中继参数 via 与传输模式 {transport} 不兼容"));
    }
    match look.as_str() {
        "" => {}
        "quic" => {
            if sni.is_empty() {
                return Err("look=quic 需要配置 SNI".to_string());
            }
            if !matches!(
                transport,
                TRANSPORT_UDP | TRANSPORT_AUTO | TRANSPORT_FAKETCP_AUTO
            ) {
                return Err(format!("look=quic 与传输模式 {transport} 不兼容"));
            }
            if draft.obfs {
                return Err("look=quic 不能与混淆同时启用".to_string());
            }
            if !pin.is_empty() {
                return Err("look=quic 不能与 TLS Pin 同时启用".to_string());
            }
        }
        "tls" => {
            if sni.is_empty() {
                return Err("look=tls 需要配置 SNI".to_string());
            }
            if !matches!(transport, TRANSPORT_TCP | TRANSPORT_FAKETCP) {
                return Err(format!("look=tls 与传输模式 {transport} 不兼容"));
            }
            if draft.obfs {
                return Err("look=tls 不能与混淆同时启用".to_string());
            }
            if !pin.is_empty() {
                return Err("look=tls 不能与 TLS Pin 同时启用".to_string());
            }
        }
        other => {
            return Err(format!(
                "不支持的伪装模式 look={other}（仅支持 quic 或 tls）"
            ));
        }
    }

    let name = if draft.name.trim().is_empty() {
        server.clone()
    } else {
        draft.name.trim().to_string()
    };

    if let Some(prev) = existing {
        let mut updated = prev.clone();
        updated.name = name;
        updated.server = server;
        if !password_input.trim().is_empty() {
            updated.password = password_input;
        }
        updated.transport.clone_from(&draft.transport);
        updated.obfs = draft.obfs;
        updated.obfs_prefix = if draft.obfs {
            if prev.obfs_prefix.is_empty() {
                "tls".to_string()
            } else {
                prev.obfs_prefix.clone()
            }
        } else {
            String::new()
        };
        updated.sni = sni;
        updated.pin = pin;
        updated.look = look;
        updated.via = via;
        Ok((updated, true))
    } else {
        let mut node = TsubasaNode::new(name, server, password_input);
        node.transport.clone_from(&draft.transport);
        node.obfs = draft.obfs;
        node.obfs_prefix = if draft.obfs {
            "tls".to_string()
        } else {
            String::new()
        };
        node.sni = sni;
        node.pin = pin;
        node.look = look;
        node.via = via;
        Ok((node, false))
    }
}

fn resolve_policy_groups(snap: &RuntimeSnapshot) -> Vec<PolicyGroupCardData> {
    let selectors: Vec<PolicyGroupCardData> = snap
        .groups
        .iter()
        .filter(|g| g.group_type.eq_ignore_ascii_case("selector"))
        .take(MAX_POLICY_GROUP_CARDS)
        .map(|g| PolicyGroupCardData {
            tag: g.tag.clone(),
            now: resolve_group_selection(&g.tag, &snap.groups, &snap.config),
            all: resolve_group_members(&g.tag, &snap.groups, &snap.config),
            selectable: true,
        })
        .collect();

    if !selectors.is_empty() {
        return selectors;
    }

    [GROUP_DEFAULT, GROUP_AI, GROUP_DIRECT_CN]
        .into_iter()
        .map(|tag| PolicyGroupCardData {
            tag: tag.to_string(),
            now: resolve_group_selection(tag, &snap.groups, &snap.config),
            all: resolve_group_members(tag, &snap.groups, &snap.config),
            selectable: true,
        })
        .collect()
}

fn resolve_active_group_tag(view: &TsubasaXAppView, groups: &[PolicyGroupCardData]) -> String {
    if let Some(selected) = view.selected_node_group.as_deref()
        && groups.iter().any(|g| g.tag == selected)
    {
        return selected.to_string();
    }
    if groups.iter().any(|g| g.tag == GROUP_DEFAULT) {
        return GROUP_DEFAULT.to_string();
    }
    groups
        .first()
        .map_or_else(|| GROUP_DEFAULT.to_string(), |g| g.tag.clone())
}

fn display_member_name(member: &str) -> String {
    if member.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        "直连".to_string()
    } else {
        member.to_string()
    }
}

fn latency_sort_key(
    snap: &RuntimeSnapshot,
    group: &PolicyGroupCardData,
    member: &str,
) -> (u8, u16, String) {
    let reading = resolve_member_delay(member, &group.tag, &snap.groups, &snap.node_delays);
    let (tier, ms) = reading.sort_key();
    (tier, ms, member.to_ascii_lowercase())
}

fn member_subtitle(snap: &RuntimeSnapshot, member: &str) -> String {
    if let Some(node) = snap.config.nodes.iter().find(|n| n.name == member) {
        return format!(
            "{} · {}",
            node.transport.to_ascii_uppercase(),
            extract_host(&node.server)
        );
    }
    if member == GROUP_AUTO {
        let now = snap
            .groups
            .iter()
            .find(|g| g.tag == GROUP_AUTO)
            .map(|g| g.now.as_str())
            .filter(|s| !s.is_empty());
        return now.map_or_else(
            || "自动选择最低延迟".to_string(),
            |resolved| format!("最低延迟 · {}", display_member_name(resolved)),
        );
    }
    if member == GROUP_FALLBACK {
        return "按序自动切换".to_string();
    }
    if member.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        return "Direct".to_string();
    }
    if let Some(group) = snap.groups.iter().find(|g| g.tag == member) {
        if group.now.is_empty() {
            return "策略出口".to_string();
        }
        return format!("策略组 · {}", display_member_name(&group.now));
    }
    "策略出口".to_string()
}

fn extract_host(server: &str) -> &str {
    let trimmed = server.trim();
    if let Some(rest) = trimmed.strip_prefix('[')
        && let Some((host, _)) = rest.split_once(']')
    {
        return host;
    }
    trimmed.rsplit_once(':').map_or(trimmed, |(host, _)| host)
}
