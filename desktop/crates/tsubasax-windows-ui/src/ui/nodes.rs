use std::cell::Cell;
use std::collections::BTreeSet;
use std::rc::Rc;
use std::sync::Arc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::checkbox::Checkbox;
use gpui_kit::component::dialog::DialogButtonProps;
use gpui_kit::component::input::{Input, InputState, Textarea, TextareaState};
use gpui_kit::component::label::Label;
use gpui_kit::component::menu::{ContextMenuExt as _, DropdownMenu as _, PopupMenuItem};
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::select::{Select, SelectState};
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    Disableable as _, Icon, IndexPath, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    Anchor, AnyElement, App, AppContext as _, ClipboardEntry, ClipboardItem, Context,
    Focusable as _, FontWeight, Image as GpuiImage, ImageFormat as GpuiImageFormat,
    InteractiveElement as _, IntoElement, ParentElement as _, PathPromptOptions, SharedString,
    StatefulInteractiveElement as _, Styled as _, Window, div, img, prelude::FluentBuilder as _,
    px, relative,
};
use url::Url;

use crate::core_ssot::{
    format_uri_prefer_ssot, parse_subscription_prefer_ssot, split_also_list,
    validate_node_prefer_ssot,
};
use crate::diagnostics::redact_text;
use crate::i18n::{TextKey, format_bytes, t};
use crate::model::{
    CustomGroupConfig, CustomGroupType, GROUP_AI, GROUP_AUTO, GROUP_DEFAULT, GROUP_DIRECT_CN,
    GROUP_FALLBACK, OUTBOUND_DIRECT, ProtocolTuning, SubscriptionCadence, SubscriptionSource,
    SubscriptionUserInfo, TsubasaNode, is_reserved_tag,
};
use crate::presentation::{
    DelayRefreshTarget, format_node_summary_line, is_valid_http_url, resolve_delay_refresh_target,
    resolve_group_members, resolve_group_selection, resolve_member_chain, resolve_member_delay,
};
use crate::qr::{
    DeepLinkPayload, decode_qr_from_file, decode_qr_from_image_bytes, generate_qr_png,
    parse_deep_link_url,
};
use crate::runtime::{RuntimeSnapshot, UiCommand};
use crate::tsubasa_uri::{
    TRANSPORT_AUTO, TRANSPORT_FAKETCP, TRANSPORT_FAKETCP_AUTO, TRANSPORT_TCP, TRANSPORT_UDP,
    normalize_node_ip, normalize_tls_pin, parse_host_port_strict,
};
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, circular_flag, clickable_latency_badge, empty_state,
    grouped_card, mono_pill,
};
use crate::ui::theme::{self, TextRole, layout, text_size};
use crate::ui::{PolicySegment, TsubasaXAppView};
use crate::windivert::node_uses_faketcp;

const LOOK_OPTIONS: [(&str, &str); 3] =
    [("", "关闭"), ("quic", "QUIC (quic)"), ("tls", "TLS (tls)")];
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
    custom: Option<CustomGroupConfig>,
}

#[allow(clippy::too_many_lines)]
pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;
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
                .child(Tab::new().label(t(lang, TextKey::PoliciesTabGroups)))
                .child(Tab::new().label(t(lang, TextKey::PoliciesTabSubscriptions))),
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
                .when(view.policy_segment == PolicySegment::Subscriptions, |row| {
                    let is_testing_any = !snap.testing_nodes.is_empty();
                    row.child(
                        Button::new("nodes-test-delays")
                            .ghost()
                            .small()
                            .icon(LucideIcon::Zap)
                            .loading(is_testing_any)
                            .tooltip(if is_testing_any {
                                "正在测速…"
                            } else {
                                "延迟测试 (Ctrl+Shift+T)"
                            })
                            .accessibility_label("延迟测试")
                            .disabled(!snap.config.has_nodes() || is_testing_any)
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.request_test_all_nodes(window, cx);
                            })),
                    )
                })
                .child(
                    Button::new("nodes-add-menu")
                        .ghost()
                        .small()
                        .icon(LucideIcon::Plus)
                        .tooltip("添加订阅或节点")
                        .accessibility_label("添加订阅或节点")
                        .dropdown_menu_with_anchor(Anchor::TopRight, move |menu, _, _| {
                            let w_sub = weak.clone();
                            let w_uri = weak.clone();
                            let w_clip = weak.clone();
                            let w_qr_file = weak.clone();
                            let w_qr_clip = weak.clone();
                            let w_manual = weak.clone();
                            let w_group = weak.clone();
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
                            .item(
                                PopupMenuItem::new("从图片识别二维码…")
                                    .icon(Icon::new(LucideIcon::Image))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_qr_file.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.prompt_scan_qr_from_file(window, cx);
                                            });
                                        }
                                    }),
                            )
                            .item(
                                PopupMenuItem::new("从剪贴板识别二维码")
                                    .icon(Icon::new(LucideIcon::ScanQrCode))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_qr_clip.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.scan_qr_from_clipboard(window, cx);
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
                            .item(
                                PopupMenuItem::new("新建自定义策略组…")
                                    .icon(Icon::new(LucideIcon::Layers))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_group.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.open_custom_group_editor_dialog(
                                                    None, window, cx,
                                                );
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

    let cols: u16 = if groups.len() <= 3 {
        u16::try_from(groups.len().max(1)).unwrap_or(3)
    } else if window.viewport_size().width < px(960.0) {
        2
    } else {
        3
    };
    let mut cards_grid = div().w_full().grid().grid_cols(cols).gap(px(12.0));
    for group in &groups {
        cards_grid = cards_grid.child(render_policy_group_card(
            snap,
            group,
            group.tag == active_tag,
            cx,
        ));
    }

    let groups_header = h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_2()
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(theme::palette(cx).text_tertiary)
                .child(format!(
                    "内置策略组与 {} 个自定义策略组",
                    snap.config.custom_groups.len()
                )),
        )
        .child(
            Button::new("policy-new-custom-group")
                .outline()
                .xsmall()
                .icon(LucideIcon::Plus)
                .label("新建策略组")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_custom_group_editor_dialog(None, window, cx);
                })),
        );

    let grid_section = active_group.map_or_else(
        || div().into_any_element(),
        |group| render_selected_group_section(view, &group, window, cx).into_any_element(),
    );

    v_flex()
        .w_full()
        .gap(px(14.0))
        .child(groups_header)
        .child(cards_grid)
        .child(grid_section)
}

#[allow(clippy::too_many_lines)]
fn render_policy_group_card(
    snap: &RuntimeSnapshot,
    group: &PolicyGroupCardData,
    selected: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let (chain_text, _) = resolve_member_chain(&group.now, &snap.groups);
    let reading = resolve_member_delay(&group.now, &group.tag, &snap.groups, &snap.node_delays);
    let refresh_target = resolve_delay_refresh_target(
        &group.now,
        &snap.groups,
        &snap.config.selected_members,
        &snap.config.nodes,
    );
    let delay_badge = clickable_latency_badge(
        SharedString::from(format!("policy-group-delay-{}", group.tag)),
        reading,
        refresh_target,
        snap,
        cx,
    );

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

    let custom_controls = group.custom.clone().map(|custom| {
        let custom_id = custom.id;
        let custom_tag = custom.tag.clone();
        let type_badge = custom_group_type_label(custom.group_type);
        let edit_custom = custom;
        h_flex()
            .w_full()
            .items_center()
            .justify_between()
            .gap_2()
            .pt(px(2.0))
            .child(mono_pill(type_badge, cx))
            .child(
                h_flex()
                    .items_center()
                    .gap_1()
                    .child(
                        Button::new(SharedString::from(format!("cg-edit-{custom_id}")))
                            .ghost()
                            .xsmall()
                            .icon(LucideIcon::Pencil)
                            .tooltip("编辑自定义策略组")
                            .accessibility_label("编辑自定义策略组")
                            .on_click(cx.listener(move |this, _, window, cx| {
                                this.open_custom_group_editor_dialog(
                                    Some(edit_custom.clone()),
                                    window,
                                    cx,
                                );
                            })),
                    )
                    .child(
                        Button::new(SharedString::from(format!("cg-del-{custom_id}")))
                            .ghost()
                            .xsmall()
                            .icon(Icon::new(LucideIcon::Trash).text_color(pal.danger))
                            .tooltip("删除自定义策略组")
                            .accessibility_label("删除自定义策略组")
                            .on_click(cx.listener(move |this, _, window, cx| {
                                let ctrl = this.controller.clone();
                                this.confirm_action(
                                    format!("删除策略组「{custom_tag}」？"),
                                    "删除后引用该策略组的自定义规则将被自动禁用。",
                                    "删除策略组",
                                    true,
                                    window,
                                    cx,
                                    move || ctrl.send(UiCommand::DeleteCustomGroup(custom_id)),
                                );
                            })),
                    ),
            )
    });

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
                .child(delay_badge),
        )
        .child(
            div()
                .w_full()
                .truncate()
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_secondary)
                .child(chain_text),
        )
        .children(custom_controls)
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

    let is_testing_any = !snap.testing_nodes.is_empty();
    let test_all_tip = if is_testing_any {
        "正在测速…"
    } else {
        "延迟测试 (Ctrl+Shift+T)"
    };
    let test_all_btn = Button::new("policy-test-all-delays")
        .outline()
        .small()
        .icon(LucideIcon::Zap)
        .loading(is_testing_any)
        .tooltip(test_all_tip)
        .accessibility_label("延迟测试")
        .disabled(!snap.config.has_nodes() || is_testing_any)
        .on_click(cx.listener(|this, _, window, cx| {
            this.request_test_all_nodes(window, cx);
        }));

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
                .child(sort_btn)
                .child(test_all_btn),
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
    let reading = resolve_member_delay(member, &group.tag, &snap.groups, &snap.node_delays);
    let refresh_target = resolve_delay_refresh_target(
        member,
        &snap.groups,
        &snap.config.selected_members,
        &snap.config.nodes,
    );
    let single_node_target = match &refresh_target {
        Some(DelayRefreshTarget::SingleNode(name)) => Some(name.clone()),
        _ => None,
    };
    let subtitle = member_subtitle(snap, member);
    let display_title = display_member_name(member);
    let delay_element = clickable_latency_badge(
        SharedString::from(format!("policy-delay-{}-{member}", group.tag)),
        reading,
        refresh_target,
        snap,
        cx,
    );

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

    if let Some(target_name) = single_node_target {
        let is_testing = snap.testing_nodes.contains(&target_name);
        let node_opt = snap
            .config
            .nodes
            .iter()
            .find(|n| n.name == target_name)
            .cloned();
        let weak = cx.entity().downgrade();
        tile.context_menu(move |menu, _, _| {
            let weak_test = weak.clone();
            let target = target_name.clone();
            let mut menu = menu.item(
                PopupMenuItem::new("延迟测试")
                    .icon(Icon::new(LucideIcon::Zap))
                    .disabled(is_testing)
                    .on_click(move |_, _, cx| {
                        if let Some(entity) = weak_test.upgrade() {
                            entity.update(cx, |this, _| {
                                this.controller
                                    .send(UiCommand::TestSingleNodeDelay(target.clone()));
                            });
                        }
                    }),
            );
            if let Some(node) = node_opt.clone() {
                let weak_copy = weak.clone();
                let node_copy = node.clone();
                let weak_qr = weak.clone();
                let node_qr = node;
                menu = menu
                    .separator()
                    .item(
                        PopupMenuItem::new("复制分享链接")
                            .icon(Icon::new(LucideIcon::Copy))
                            .on_click(move |_, window, cx| {
                                if let Some(entity) = weak_copy.upgrade() {
                                    entity.update(cx, |this, cx| {
                                        this.copy_node_share_uri(&node_copy, window, cx);
                                    });
                                }
                            }),
                    )
                    .item(
                        PopupMenuItem::new("分享二维码…")
                            .icon(Icon::new(LucideIcon::QrCode))
                            .on_click(move |_, window, cx| {
                                if let Some(entity) = weak_qr.upgrade() {
                                    entity.update(cx, |this, cx| {
                                        this.open_node_qr_dialog(&node_qr, window, cx);
                                    });
                                }
                            }),
                    );
            }
            menu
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
            let sub_for_edit = sub.clone();
            let count = snap
                .config
                .nodes
                .iter()
                .filter(|n| n.subscription_id == Some(sub.id))
                .count();
            let redacted_url = redact_text(&sub.url);
            let cadence_text = subscription_cadence_label(sub.cadence);
            let error_icon = sub.last_error.clone().map(|err_msg| {
                let err_id = SharedString::from(format!("sub-err-{sub_id}"));
                div()
                    .id(err_id)
                    .flex_shrink_0()
                    .text_color(pal.warning)
                    .tooltip(move |window, cx| Tooltip::new(err_msg.clone()).build(window, cx))
                    .child(Icon::new(LucideIcon::TriangleAlert).with_size(Size::XSmall))
            });
            let user_info_bar = sub
                .user_info
                .as_ref()
                .map(|info| render_subscription_userinfo_bar(info, cx));

            let row_id = SharedString::from(format!("sub-row-{sub_id}"));
            let edit_id = SharedString::from(format!("sub-edit-{sub_id}"));
            let refresh_id = SharedString::from(format!("sub-refresh-{sub_id}"));
            let del_id = SharedString::from(format!("sub-delete-{sub_id}"));
            let row = v_flex()
                .id(row_id)
                .w_full()
                .px(px(16.0))
                .py(px(11.0))
                .gap(px(8.0))
                .when(idx + 1 < total, |el| {
                    el.border_b_1().border_color(pal.separator)
                })
                .child(
                    h_flex()
                        .w_full()
                        .items_center()
                        .justify_between()
                        .gap_3()
                        .child(
                            v_flex()
                                .min_w_0()
                                .flex_1()
                                .gap(px(2.0))
                                .when(!sub.enabled, |el| el.opacity(0.6))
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
                                        .child(mono_pill(cadence_text, cx))
                                        .when(!sub.enabled, |el| el.child(mono_pill("已停用", cx)))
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
                                .gap_1p5()
                                .child(
                                    div()
                                        .font(theme::mono_font(cx))
                                        .text_size(text_size(TextRole::Label))
                                        .text_color(pal.text_secondary)
                                        .child(format!("{count} 节点")),
                                )
                                .child(
                                    Button::new(edit_id)
                                        .outline()
                                        .xsmall()
                                        .label("编辑")
                                        .on_click(cx.listener(move |this, _, window, cx| {
                                            this.open_subscription_editor_dialog(
                                                Some(sub_for_edit.clone()),
                                                window,
                                                cx,
                                            );
                                        })),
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
                                            this.controller
                                                .send(UiCommand::RefreshSubscription(sub_id));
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
                                                format!(
                                                    "将同时移除该订阅来源及其包含的 {count} 个节点。"
                                                ),
                                                "删除订阅",
                                                true,
                                                window,
                                                cx,
                                                move || {
                                                    ctrl.send(UiCommand::DeleteSubscription(
                                                        sub_id,
                                                    ));
                                                },
                                            );
                                        })),
                                ),
                        ),
                )
                .children(user_info_bar);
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
        let lang = snap.config.settings.language;
        let total = snap.config.nodes.len();
        for (idx, node) in snap.config.nodes.iter().enumerate() {
            let node_id = node.id;
            let node_name = node.name.clone();
            let node_for_copy = node.clone();
            let node_for_qr = node.clone();
            let node_for_edit = node.clone();
            let is_from_sub = node.subscription_id.is_some();
            let meta = format_node_summary_line(
                &node.transport,
                &node.server,
                &node.look,
                &node.sni,
                lang,
            );

            let row_id = SharedString::from(format!("all-node-row-{node_id}"));
            let check_id = SharedString::from(format!("node-toggle-{node_id}"));
            let copy_id = SharedString::from(format!("node-copy-uri-{node_id}"));
            let qr_id = SharedString::from(format!("node-qr-{node_id}"));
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
                        .gap_1p5()
                        .children(source_tag)
                        .child(
                            Button::new(copy_id)
                                .ghost()
                                .xsmall()
                                .icon(LucideIcon::Copy)
                                .tooltip("复制分享链接 (tsubasa://)")
                                .accessibility_label("复制分享链接")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.copy_node_share_uri(&node_for_copy, window, cx);
                                })),
                        )
                        .child(
                            Button::new(qr_id)
                                .ghost()
                                .xsmall()
                                .icon(LucideIcon::QrCode)
                                .tooltip("生成分享二维码…")
                                .accessibility_label("生成分享二维码")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.open_node_qr_dialog(&node_for_qr, window, cx);
                                })),
                        )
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
    pub fn copy_node_share_uri(
        &self,
        node: &TsubasaNode,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let uri = format_uri_prefer_ssot(node);
        if uri.is_empty() {
            self.push_toast(false, "生成分享链接失败", window, cx);
            return;
        }
        cx.write_to_clipboard(ClipboardItem::new_string(uri));
        self.push_toast(
            true,
            &format!("已复制节点「{}」分享链接", node.name),
            window,
            cx,
        );
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_node_qr_dialog(
        &self,
        node: &TsubasaNode,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let uri = format_uri_prefer_ssot(node);
        if uri.is_empty() {
            self.push_toast(false, "无法生成分享链接", window, cx);
            return;
        }
        let png_bytes = match generate_qr_png(&uri, 8) {
            Ok(bytes) => bytes,
            Err(err) => {
                self.push_toast(false, &format!("生成二维码失败：{err}"), window, cx);
                return;
            }
        };
        let qr_image = Arc::new(GpuiImage::from_bytes(
            GpuiImageFormat::Png,
            png_bytes.clone(),
        ));
        let node_name = node.name.clone();
        let node_server = node.server.clone();
        let data_dir = self.controller.paths().data_dir.clone();
        let png_arc = Arc::new(png_bytes);

        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let uri_copy = uri.clone();
            let png_save = Arc::clone(&png_arc);
            let name_for_file = node_name.clone();
            let fallback_dir = data_dir.clone();
            let qr_img = Arc::clone(&qr_image);

            let footer = h_flex()
                .w_full()
                .justify_between()
                .items_center()
                .gap_2()
                .child(
                    h_flex()
                        .gap_2()
                        .child(
                            Button::new("qr-copy-uri")
                                .outline()
                                .icon(LucideIcon::Copy)
                                .label("复制链接")
                                .on_click(move |_, window, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        uri_copy.clone(),
                                    ));
                                    window.push_notification(
                                        Notification::success("已复制 tsubasa:// 分享链接"),
                                        cx,
                                    );
                                }),
                        )
                        .child(
                            Button::new("qr-save-png")
                                .outline()
                                .icon(LucideIcon::Download)
                                .label("保存图片…")
                                .on_click(move |_, window, cx| {
                                    let initial_dir = std::env::var_os("USERPROFILE")
                                        .map(|p| std::path::PathBuf::from(p).join("Desktop"))
                                        .filter(|d| d.is_dir())
                                        .unwrap_or_else(|| fallback_dir.clone());
                                    let safe_name: String = name_for_file
                                        .chars()
                                        .map(|c| {
                                            if c.is_alphanumeric() || matches!(c, '-' | '_') {
                                                c
                                            } else {
                                                '_'
                                            }
                                        })
                                        .collect();
                                    let file_name = format!(
                                        "tsubasa-{}.png",
                                        if safe_name.is_empty() {
                                            "node"
                                        } else {
                                            safe_name.as_str()
                                        }
                                    );
                                    let prompt =
                                        cx.prompt_for_new_path(&initial_dir, Some(&file_name));
                                    let bytes_to_write = Arc::clone(&png_save);
                                    window
                                        .spawn(cx, async move |cx| {
                                            let Ok(Ok(Some(mut path))) = prompt.await else {
                                                return;
                                            };
                                            if path.extension().is_none() {
                                                path.set_extension("png");
                                            }
                                            let write_res =
                                                std::fs::write(&path, bytes_to_write.as_slice());
                                            let _ = cx.update(|window, cx| match write_res {
                                                Ok(()) => window.push_notification(
                                                    Notification::success(format!(
                                                        "二维码已保存至 {}",
                                                        path.display()
                                                    )),
                                                    cx,
                                                ),
                                                Err(err) => window.push_notification(
                                                    Notification::error(format!(
                                                        "保存二维码失败：{err}"
                                                    )),
                                                    cx,
                                                ),
                                            });
                                        })
                                        .detach();
                                }),
                        ),
                )
                .child(
                    Button::new("qr-close")
                        .primary()
                        .label("关闭")
                        .on_click(|_, window, cx| window.close_dialog(cx)),
                );

            dialog
                .w(px(360.0))
                .title(format!("分享节点「{node_name}」"))
                .child(
                    v_flex()
                        .w_full()
                        .items_center()
                        .gap_3()
                        .child(
                            div()
                                .p(px(12.0))
                                .rounded(px(12.0))
                                .bg(gpui_kit::white())
                                .border_1()
                                .border_color(pal.separator)
                                .child(img(qr_img).size(px(220.0))),
                        )
                        .child(
                            div()
                                .w_full()
                                .truncate()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_secondary)
                                .child(node_server.clone()),
                        ),
                )
                .footer(footer)
        });
    }

    pub fn prompt_scan_qr_from_file(&self, window: &mut Window, cx: &mut Context<Self>) {
        let prompt = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("选择包含二维码的图片（PNG / JPG / BMP / WebP）".into()),
        });
        cx.spawn_in(window, async move |weak_this, cx| {
            let Ok(result) = prompt.await else {
                return;
            };
            let _ = weak_this.update_in(cx, |this, window, cx| match result {
                Ok(Some(paths)) => {
                    let Some(first) = paths.into_iter().next() else {
                        return;
                    };
                    match decode_qr_from_file(&first) {
                        Ok(payloads) => this.handle_decoded_qr_payloads(&payloads, window, cx),
                        Err(err) => {
                            this.push_toast(false, &format!("识别二维码失败：{err}"), window, cx);
                        }
                    }
                }
                Ok(None) => {}
                Err(err) => {
                    this.push_toast(false, &format!("打开图片选择器失败：{err}"), window, cx);
                }
            });
        })
        .detach();
    }

    pub fn scan_qr_from_clipboard(&self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(item) = cx.read_from_clipboard() else {
            Self::notify_warning("剪贴板为空", window, cx);
            return;
        };
        for entry in item.entries() {
            if let ClipboardEntry::Image(img_entry) = entry {
                match decode_qr_from_image_bytes(img_entry.bytes()) {
                    Ok(payloads) => {
                        self.handle_decoded_qr_payloads(&payloads, window, cx);
                        return;
                    }
                    Err(err) => {
                        self.push_toast(
                            false,
                            &format!("剪贴板图片识别二维码失败：{err}"),
                            window,
                            cx,
                        );
                        return;
                    }
                }
            }
        }
        Self::notify_warning("剪贴板中未检测到图片", window, cx);
    }

    fn handle_decoded_qr_payloads(
        &self,
        payloads: &[String],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let mut imported_nodes = Vec::new();
        let mut imported_subs = 0usize;
        for raw in payloads {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Ok(deep) = parse_deep_link_url(trimmed) {
                match deep {
                    DeepLinkPayload::Node(node) => imported_nodes.push(*node),
                    DeepLinkPayload::Subscription { url, name } => {
                        let source = SubscriptionSource::new(name, url);
                        self.controller.send(UiCommand::AddSubscription {
                            source,
                            refresh_now: true,
                        });
                        imported_subs += 1;
                    }
                }
                continue;
            }
            if is_valid_http_url(trimmed) {
                let name = Url::parse(trimmed)
                    .ok()
                    .and_then(|u| u.host_str().map(ToString::to_string))
                    .filter(|h| !h.is_empty())
                    .unwrap_or_else(|| "二维码导入订阅".to_string());
                let source = SubscriptionSource::new(name, trimmed.to_string());
                self.controller.send(UiCommand::AddSubscription {
                    source,
                    refresh_now: true,
                });
                imported_subs += 1;
                continue;
            }
            if let Ok(nodes) = parse_subscription_prefer_ssot(trimmed.as_bytes()) {
                imported_nodes.extend(nodes);
            }
        }

        if !imported_nodes.is_empty() {
            let count = imported_nodes.len();
            self.controller.send(UiCommand::AddNodes(imported_nodes));
            self.push_toast(true, &format!("已从二维码导入 {count} 个节点"), window, cx);
        } else if imported_subs > 0 {
            self.push_toast(
                true,
                &format!("已从二维码导入 {imported_subs} 个订阅"),
                window,
                cx,
            );
        } else {
            self.push_toast(
                false,
                "二维码内容不是有效的 tsubasa:// 节点或订阅链接",
                window,
                cx,
            );
        }
    }

    pub fn import_from_clipboard(&self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(item) = cx.read_from_clipboard() else {
            Self::notify_warning("剪贴板为空", window, cx);
            return;
        };
        let raw = item.text().unwrap_or_default();
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            for entry in item.entries() {
                if let ClipboardEntry::Image(img_entry) = entry {
                    match decode_qr_from_image_bytes(img_entry.bytes()) {
                        Ok(payloads) => {
                            self.handle_decoded_qr_payloads(&payloads, window, cx);
                            return;
                        }
                        Err(err) => {
                            self.push_toast(
                                false,
                                &format!("剪贴板图片未识别到有效二维码：{err}"),
                                window,
                                cx,
                            );
                            return;
                        }
                    }
                }
            }
            Self::notify_warning("剪贴板为空", window, cx);
            return;
        }

        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("tsubasax://") {
            match parse_deep_link_url(trimmed) {
                Ok(DeepLinkPayload::Subscription { url, name }) => {
                    let source = SubscriptionSource::new(name, url);
                    self.controller.send(UiCommand::AddSubscription {
                        source,
                        refresh_now: true,
                    });
                    return;
                }
                Ok(DeepLinkPayload::Node(node)) => {
                    self.controller.send(UiCommand::AddNode(*node));
                    self.push_toast(true, "已导入 1 个节点", window, cx);
                    return;
                }
                Err(err) => {
                    self.push_toast(
                        false,
                        &format!("导入失败：{}", redact_text(&err)),
                        window,
                        cx,
                    );
                    return;
                }
            }
        }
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

        match parse_subscription_prefer_ssot(trimmed.as_bytes()) {
            Ok(nodes) => {
                let count = nodes.len();
                self.controller.send(UiCommand::AddNodes(nodes));
                self.push_toast(true, &format!("已导入 {count} 个节点"), window, cx);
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
                match parse_subscription_prefer_ssot(trimmed.as_bytes()) {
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
                            Notification::error(format!("导入失败：{}", redact_text(&err))),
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
    pub fn open_custom_group_editor_dialog(
        &mut self,
        existing: Option<CustomGroupConfig>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let is_edit = existing.is_some();
        let initial_tag = existing
            .as_ref()
            .map_or_else(String::new, |g| g.tag.clone());
        let initial_type = existing
            .as_ref()
            .map_or(CustomGroupType::Selector, |g| g.group_type);
        let initial_interrupt = existing
            .as_ref()
            .is_some_and(|g| g.interrupt_exist_connections);

        let mut candidates = Vec::new();
        let active_nodes: Vec<String> = self
            .snapshot
            .config
            .active_nodes()
            .into_iter()
            .map(|n| n.name.clone())
            .collect();
        if !active_nodes.is_empty() {
            candidates.push(GROUP_AUTO.to_string());
            candidates.push(GROUP_FALLBACK.to_string());
            candidates.extend(active_nodes);
        }
        candidates.push(OUTBOUND_DIRECT.to_string());

        let initial_selected: BTreeSet<String> = existing
            .as_ref()
            .map(|g| {
                g.outbounds
                    .iter()
                    .filter(|m| candidates.contains(m))
                    .cloned()
                    .collect()
            })
            .unwrap_or_default();

        let tag_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("策略组名称（例如 流媒体 / 日本专线）")
                .default_value(initial_tag)
        });
        let type_state = cx.new(|_| initial_type);
        let interrupt_state = cx.new(|_| initial_interrupt);
        let selected_state = cx.new(|_| initial_selected);
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();
        let existing_rc = Rc::new(existing);
        let candidates_rc = Rc::new(candidates);
        let title = if is_edit {
            "编辑自定义策略组"
        } else {
            "新建自定义策略组"
        };
        let ok_label = if is_edit { "保存" } else { "创建" };

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                tag_in.focus_handle(cx).focus(window, cx);
            }
            let pal = theme::palette(cx);
            let cur_type = *type_state.read(cx);
            let type_idx = match cur_type {
                CustomGroupType::Selector => 0,
                CustomGroupType::Urltest => 1,
                CustomGroupType::Fallback => 2,
                CustomGroupType::Loadbalance => 3,
            };
            let cur_interrupt = *interrupt_state.read(cx);
            let cur_selected = selected_state.read(cx).clone();

            let type_for_tab = type_state.clone();
            let int_for_sw = interrupt_state.clone();

            let mut member_list = v_flex().w_full().gap(px(4.0));
            for member in candidates_rc.as_ref() {
                let is_checked = cur_selected.contains(member);
                let m_name = member.clone();
                let sel_for_cb = selected_state.clone();
                let label_text = display_member_name(member);
                member_list = member_list.child(
                    h_flex()
                        .id(SharedString::from(format!("cg-member-{member}")))
                        .w_full()
                        .px(px(10.0))
                        .py(px(6.0))
                        .rounded(px(6.0))
                        .items_center()
                        .justify_between()
                        .bg(if is_checked {
                            pal.tile_selected
                        } else {
                            pal.inset_fill
                        })
                        .child(
                            Checkbox::new(SharedString::from(format!("cg-cb-{member}")))
                                .small()
                                .checked(is_checked)
                                .label(label_text)
                                .on_change(move |checked: &bool, window, cx| {
                                    sel_for_cb.update(cx, |set, cx| {
                                        if *checked {
                                            set.insert(m_name.clone());
                                        } else {
                                            set.remove(&m_name);
                                        }
                                        cx.notify();
                                    });
                                    window.refresh();
                                }),
                        ),
                );
            }

            let tag_ok = tag_in.clone();
            let type_ok = type_state.clone();
            let int_ok = interrupt_state.clone();
            let sel_ok = selected_state.clone();
            let existing_ok = Rc::clone(&existing_rc);
            let cand_ok = Rc::clone(&candidates_rc);
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let tag = tag_ok.read(cx).value().trim().to_string();
                if tag.is_empty() {
                    window.push_notification(Notification::error("策略组名称不能为空"), cx);
                    return false;
                }
                let cfg_snap = ctrl_ok.snapshot().config;
                let existing_id = existing_ok.as_ref().as_ref().map(|g| g.id);
                let conflicts = is_reserved_tag(&tag)
                    || cfg_snap.nodes.iter().any(|n| n.name == tag)
                    || cfg_snap
                        .custom_groups
                        .iter()
                        .any(|g| Some(g.id) != existing_id && g.tag == tag);
                if conflicts {
                    window.push_notification(
                        Notification::error("策略组名称与现有节点或策略组冲突"),
                        cx,
                    );
                    return false;
                }
                let sel_set = sel_ok.read(cx);
                let ordered: Vec<String> = cand_ok
                    .iter()
                    .filter(|m| sel_set.contains(*m))
                    .cloned()
                    .collect();
                if ordered.is_empty() {
                    window.push_notification(Notification::error("请至少选择一个有效成员"), cx);
                    return false;
                }
                let gtype = *type_ok.read(cx);
                let interrupt = *int_ok.read(cx);
                let group = CustomGroupConfig {
                    id: existing_id.unwrap_or_else(uuid::Uuid::new_v4),
                    tag,
                    group_type: gtype,
                    default_member: (gtype == CustomGroupType::Selector)
                        .then(|| ordered.first().cloned())
                        .flatten(),
                    url: None,
                    interval: (gtype != CustomGroupType::Selector).then(|| "5m".to_string()),
                    tolerance_ms: (gtype == CustomGroupType::Urltest).then_some(50),
                    strategy: (gtype == CustomGroupType::Loadbalance)
                        .then(|| "round-robin".to_string()),
                    outbounds: ordered,
                    interrupt_exist_connections: interrupt,
                };
                if existing_id.is_some() {
                    ctrl_ok.send(UiCommand::UpdateCustomGroup(group));
                    window.push_notification(Notification::success("自定义策略组已保存"), cx);
                } else {
                    ctrl_ok.send(UiCommand::AddCustomGroup(group));
                    window.push_notification(Notification::success("自定义策略组已创建"), cx);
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
                                .child(Label::new("策略组名称").text_xs())
                                .child(Input::new(&tag_in).small()),
                        )
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("策略类型").text_xs())
                                .child(
                                    TabBar::new("cg-editor-type")
                                        .segmented()
                                        .small()
                                        .selected_index(type_idx)
                                        .on_click(move |idx: &usize, window, cx| {
                                            let next = match *idx {
                                                1 => CustomGroupType::Urltest,
                                                2 => CustomGroupType::Fallback,
                                                3 => CustomGroupType::Loadbalance,
                                                _ => CustomGroupType::Selector,
                                            };
                                            type_for_tab.update(cx, |v, cx| {
                                                *v = next;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        })
                                        .child(Tab::new().label("手动选择"))
                                        .child(Tab::new().label("自动测速"))
                                        .child(Tab::new().label("故障转移"))
                                        .child(Tab::new().label("负载均衡")),
                                ),
                        )
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .child(Label::new("切换时断开旧连接").text_xs())
                                .child(
                                    Switch::new("cg-editor-interrupt")
                                        .small()
                                        .checked(cur_interrupt)
                                        .accessibility_label("切换时断开旧连接")
                                        .on_change(move |checked: &bool, window, cx| {
                                            int_for_sw.update(cx, |v, cx| {
                                                *v = *checked;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        }),
                                ),
                        )
                        .child(
                            v_flex()
                                .gap_1p5()
                                .child(
                                    Label::new(format!("包含成员（已选 {}）", cur_selected.len()))
                                        .text_xs(),
                                )
                                .child(
                                    div()
                                        .id("cg-member-list-scroll")
                                        .w_full()
                                        .max_h(px(210.0))
                                        .overflow_y_scrollbar()
                                        .child(member_list),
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

    #[allow(clippy::too_many_lines)]
    pub fn open_node_editor_dialog(
        &mut self,
        existing: Option<TsubasaNode>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let lang = self.snapshot.config.settings.language;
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
        let initial_obfs_prefix = existing
            .as_ref()
            .map(|n| n.obfs_prefix.trim().to_ascii_lowercase())
            .filter(|s| matches!(s.as_str(), "none" | "tls"))
            .unwrap_or_default();
        let initial_sni = existing
            .as_ref()
            .map_or_else(String::new, |n| n.sni.clone());
        let initial_pin = existing
            .as_ref()
            .map_or_else(String::new, |n| n.pin.clone());
        let initial_look = existing
            .as_ref()
            .map_or_else(String::new, |n| n.look.clone());
        let initial_hello = existing
            .as_ref()
            .map(|n| n.hello.trim().to_ascii_lowercase())
            .filter(|s| s == "browser")
            .unwrap_or_default();
        let initial_ip = existing.as_ref().map_or_else(String::new, |n| n.ip.clone());
        let initial_via = existing
            .as_ref()
            .map_or_else(String::new, |n| n.via.clone());
        let initial_also = existing
            .as_ref()
            .map_or_else(String::new, |n| n.also.join(", "));
        let initial_proto = existing
            .as_ref()
            .map_or_else(ProtocolTuning::default, |n| n.protocol.clone());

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
        let obfs_prefix_state = cx.new(|_| initial_obfs_prefix);
        let hello_state = cx.new(|_| initial_hello);
        let sni_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder(t(lang, TextKey::NodeEditorSniPlaceholder))
                .default_value(initial_sni)
        });
        let pin_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选 64 位十六进制")
                .default_value(initial_pin)
        });
        let look_idx = LOOK_OPTIONS
            .iter()
            .position(|(val, _)| val.eq_ignore_ascii_case(&initial_look))
            .unwrap_or(0);
        let look_labels: Vec<SharedString> = LOOK_OPTIONS
            .iter()
            .map(|(_, label)| SharedString::from(*label))
            .collect();
        let look_select =
            cx.new(|cx| SelectState::new(look_labels, Some(IndexPath::new(look_idx)), window, cx));
        let via_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选")
                .default_value(initial_via)
        });
        let ip_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选，如 10.9.0.5/24")
                .default_value(initial_ip)
        });

        // Collapsible advanced protocol parameters (#25), collapsed by default.
        let adv_open = cx.new(|_| false);
        let also_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 1.2.3.4, 5.6.7.8:8443（仅 udp/faketcp-auto）")
                .default_value(initial_also)
        });
        let paths_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("留空跟随全局")
                .default_value(
                    initial_proto
                        .paths
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let hop_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 30s")
                .default_value(initial_proto.hop.clone())
        });
        let max_rate_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 30M、1.5G 或 0（不限）")
                .default_value(initial_proto.max_rate.clone())
        });
        let conn_window_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("字节数，留空默认")
                .default_value(
                    initial_proto
                        .conn_window
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let mtu_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("留空默认")
                .default_value(
                    initial_proto
                        .mtu
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let fec_min_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("正整数")
                .default_value(
                    initial_proto
                        .fec_min_redundancy
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let fec_target_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 0.01")
                .default_value(
                    initial_proto
                        .fec_residual_target
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let fb_timeout_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 8s")
                .default_value(initial_proto.fallback_timeout.clone())
        });
        let autotune_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 30m（仅混淆模式生效）")
                .default_value(initial_proto.autotune.clone())
        });
        let fec_tri = cx.new(|_| initial_proto.fec);
        let harq_tri = cx.new(|_| initial_proto.harq);
        let no_tail_repair_tri = cx.new(|_| initial_proto.no_tail_repair);
        let uos_tri = cx.new(|_| initial_proto.udp_over_stream);
        let h3_tri = cx.new(|_| initial_proto.http3_downgrade);
        let rests_tri = cx.new(|_| initial_proto.rests);

        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();
        let windivert_status = self.snapshot.windivert_status.clone();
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
            let obfs_prefix_val = obfs_prefix_state.read(cx).clone();
            let obfs_prefix_idx = match obfs_prefix_val.as_str() {
                "none" => 1,
                "tls" => 2,
                _ => 0,
            };
            let current_transport_label = transport_select
                .read(cx)
                .selected_value()
                .map_or(TRANSPORT_AUTO, SharedString::as_ref);
            let current_transport = TRANSPORT_OPTIONS
                .iter()
                .find(|(_, label)| label.eq_ignore_ascii_case(current_transport_label))
                .map_or(TRANSPORT_AUTO, |(val, _)| *val);
            let warn_tls_on_udp =
                obfs_prefix_val == "tls" && current_transport != TRANSPORT_FAKETCP;
            let warn_faketcp_windivert =
                node_uses_faketcp(current_transport) && !windivert_status.is_ready_for_faketcp();
            let faketcp_warning_banner = warn_faketcp_windivert.then(|| {
                let reason = windivert_status
                    .missing_reason()
                    .unwrap_or_else(|| "WinDivert 驱动或特权服务未就绪".to_string());
                let guidance = windivert_status.guidance_summary();
                v_flex()
                    .w_full()
                    .px(px(10.0))
                    .py(px(8.0))
                    .gap(px(2.0))
                    .rounded(px(6.0))
                    .bg(pal.warning.opacity(0.08))
                    .border_1()
                    .border_color(pal.warning.opacity(0.30))
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(pal.warning)
                            .child(format!("FakeTCP 环境未就绪：{reason}")),
                    )
                    .child(
                        div()
                            .text_size(text_size(TextRole::Micro))
                            .text_color(pal.text_secondary)
                            .child(guidance),
                    )
            });
            let current_look_label = look_select
                .read(cx)
                .selected_value()
                .map_or("关闭", SharedString::as_ref);
            let current_look = LOOK_OPTIONS
                .iter()
                .find(|(_, label)| *label == current_look_label)
                .map_or("", |(val, _)| *val);
            let sni_look_hint = (!current_look.is_empty()).then(|| {
                div()
                    .text_size(text_size(TextRole::Caption))
                    .text_color(pal.text_secondary)
                    .child(t(lang, TextKey::NodeEditorSniLookHint))
            });
            let hello_val = hello_state.read(cx).clone();
            let hello_idx = usize::from(hello_val == "browser");
            let is_adv_open = *adv_open.read(cx);

            let obfs_toggle = obfs_state.clone();
            let obfs_prefix_tab = obfs_prefix_state.clone();
            let hello_tab = hello_state.clone();
            let adv_toggle = adv_open.clone();

            let n_ok = name_in.clone();
            let s_ok = server_in.clone();
            let p_ok = pwd_in.clone();
            let tr_ok = transport_select.clone();
            let obfs_ok = obfs_state.clone();
            let obfs_prefix_ok = obfs_prefix_state.clone();
            let sni_ok = sni_in.clone();
            let pin_ok = pin_in.clone();
            let look_ok = look_select.clone();
            let hello_ok = hello_state.clone();
            let ip_ok = ip_in.clone();
            let via_ok = via_in.clone();
            let also_ok = also_in.clone();
            let paths_ok = paths_in.clone();
            let hop_ok = hop_in.clone();
            let max_rate_ok = max_rate_in.clone();
            let conn_window_ok = conn_window_in.clone();
            let mtu_ok = mtu_in.clone();
            let fec_min_ok = fec_min_in.clone();
            let fec_target_ok = fec_target_in.clone();
            let fb_timeout_ok = fb_timeout_in.clone();
            let autotune_ok = autotune_in.clone();
            let fec_tri_ok = fec_tri.clone();
            let harq_tri_ok = harq_tri.clone();
            let no_tail_repair_ok = no_tail_repair_tri.clone();
            let uos_tri_ok = uos_tri.clone();
            let h3_tri_ok = h3_tri.clone();
            let rests_tri_ok = rests_tri.clone();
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
                let look_label = look_ok
                    .read(cx)
                    .selected_value()
                    .map_or("关闭", SharedString::as_ref);
                let look = LOOK_OPTIONS
                    .iter()
                    .find(|(_, label)| *label == look_label)
                    .map_or("", |(val, _)| *val);

                let protocol = match parse_protocol_tuning_fields(
                    &paths_ok.read(cx).value(),
                    &hop_ok.read(cx).value(),
                    *fec_tri_ok.read(cx),
                    &fec_min_ok.read(cx).value(),
                    &fec_target_ok.read(cx).value(),
                    *harq_tri_ok.read(cx),
                    *no_tail_repair_ok.read(cx),
                    &autotune_ok.read(cx).value(),
                    *uos_tri_ok.read(cx),
                    &max_rate_ok.read(cx).value(),
                    &conn_window_ok.read(cx).value(),
                    &mtu_ok.read(cx).value(),
                    *h3_tri_ok.read(cx),
                    *rests_tri_ok.read(cx),
                    &fb_timeout_ok.read(cx).value(),
                ) {
                    Ok(p) => p,
                    Err(err_msg) => {
                        window.push_notification(Notification::error(err_msg), cx);
                        return false;
                    }
                };

                let draft = NodeEditorDraft {
                    name: n_ok.read(cx).value().to_string(),
                    server: s_ok.read(cx).value().to_string(),
                    password: p_ok.read(cx).value().to_string(),
                    transport: transport.to_string(),
                    obfs: *obfs_ok.read(cx),
                    obfs_prefix: obfs_prefix_ok.read(cx).clone(),
                    sni: sni_ok.read(cx).value().to_string(),
                    pin: pin_ok.read(cx).value().to_string(),
                    look: look.to_string(),
                    hello: hello_ok.read(cx).clone(),
                    ip: ip_ok.read(cx).value().to_string(),
                    via: via_ok.read(cx).value().to_string(),
                    also: split_also_list(&also_ok.read(cx).value()),
                    protocol,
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

            let obfs_prefix_row = obfs_checked.then(|| {
                let helper_text = if warn_tls_on_udp {
                    "警告：在 UDP 路径手动指定 tls 前缀会暴露固定 TLS 记录头特征，建议改为自动。"
                } else {
                    "默认自动：UDP 无前缀，FakeTCP 自动附加 TLS 头。"
                };
                let helper_color = if warn_tls_on_udp {
                    pal.warning
                } else {
                    pal.text_secondary
                };
                v_flex()
                    .w_full()
                    .gap_1()
                    .py_0p5()
                    .child(
                        h_flex()
                            .w_full()
                            .items_center()
                            .justify_between()
                            .child(Label::new("混淆前缀（obfs_prefix）").text_xs())
                            .child(
                                TabBar::new("node-editor-obfs-prefix")
                                    .segmented()
                                    .small()
                                    .selected_index(obfs_prefix_idx)
                                    .on_click(move |idx: &usize, window, cx| {
                                        let next = match *idx {
                                            1 => "none",
                                            2 => "tls",
                                            _ => "",
                                        };
                                        obfs_prefix_tab.update(cx, |v, cx| {
                                            *v = next.to_string();
                                            cx.notify();
                                        });
                                        window.refresh();
                                    })
                                    .child(Tab::new().label("自动"))
                                    .child(Tab::new().label("无前缀 (none)"))
                                    .child(Tab::new().label("TLS (tls)")),
                            ),
                    )
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(helper_color)
                            .child(helper_text),
                    )
            });

            let hello_row = v_flex()
                .w_full()
                .gap_1()
                .py_0p5()
                .child(
                    h_flex()
                        .w_full()
                        .items_center()
                        .justify_between()
                        .child(Label::new("握手模拟（hello）").text_xs())
                        .child(
                            TabBar::new("node-editor-hello")
                                .segmented()
                                .small()
                                .selected_index(hello_idx)
                                .on_click(move |idx: &usize, window, cx| {
                                    let next = if *idx == 1 { "browser" } else { "" };
                                    hello_tab.update(cx, |v, cx| {
                                        *v = next.to_string();
                                        cx.notify();
                                    });
                                    window.refresh();
                                })
                                .child(Tab::new().label("默认"))
                                .child(Tab::new().label("浏览器 (browser)")),
                        ),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child("配合 look 伪装与 v313+ 服务端启用浏览器握手模拟，未启用 look 时自动忽略。"),
                );

            let adv_section = is_adv_open.then(|| {
                v_flex()
                    .gap_2()
                    .p(px(10.0))
                    .rounded(px(8.0))
                    .bg(pal.inset_fill)
                    .border_1()
                    .border_color(pal.separator)
                    .child(
                        v_flex()
                            .gap_1()
                            .child(Label::new("多入口附加地址（also）").text_xs())
                            .child(Input::new(&also_in).small()),
                    )
                    .child(
                        h_flex()
                            .w_full()
                            .gap_2()
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("多路径数（paths）").text_xs())
                                    .child(Input::new(&paths_in).small()),
                            )
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("端口轮换（hop）").text_xs())
                                    .child(Input::new(&hop_in).small()),
                            ),
                    )
                    .child(
                        h_flex()
                            .w_full()
                            .gap_2()
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("上行限速（max_rate）").text_xs())
                                    .child(Input::new(&max_rate_in).small()),
                            )
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("流控窗口（conn_window）").text_xs())
                                    .child(Input::new(&conn_window_in).small()),
                            ),
                    )
                    .child(
                        h_flex()
                            .w_full()
                            .gap_2()
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("MTU").text_xs())
                                    .child(Input::new(&mtu_in).small()),
                            )
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("回退超时（fallback_timeout）").text_xs())
                                    .child(Input::new(&fb_timeout_in).small()),
                            ),
                    )
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.text_secondary)
                            .child("传统 FEC / HARQ 参数（fec_max_gen、fec_min_redundancy、fec_residual_target、harq）仅适用于 <= v312 服务端；v313+ 自动启用流式内联 FEC。"),
                    )
                    .child(
                        h_flex()
                            .w_full()
                            .gap_2()
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("FEC 最小冗余").text_xs())
                                    .child(Input::new(&fec_min_in).small()),
                            )
                            .child(
                                v_flex()
                                    .flex_1()
                                    .min_w_0()
                                    .gap_1()
                                    .child(Label::new("FEC 残余目标").text_xs())
                                    .child(Input::new(&fec_target_in).small()),
                            ),
                    )
                    .child(tristate_bool_row(
                        "node-adv-fec",
                        "FEC 前向纠错",
                        &fec_tri,
                        cx,
                    ))
                    .child(tristate_bool_row(
                        "node-adv-harq",
                        "HARQ 重传",
                        &harq_tri,
                        cx,
                    ))
                    .child(tristate_bool_row(
                        "node-adv-no-tail-repair",
                        "禁用尾包修复（no_tail_repair）",
                        &no_tail_repair_tri,
                        cx,
                    ))
                    .child(
                        v_flex()
                            .gap_1()
                            .child(
                                Label::new("混淆前缀自动寻优（autotune，仅混淆模式生效）")
                                    .text_xs(),
                            )
                            .child(Input::new(&autotune_in).small()),
                    )
                    .child(
                        v_flex()
                            .w_full()
                            .gap_1()
                            .child(tristate_bool_row(
                                "node-adv-uos",
                                t(lang, TextKey::ProtocolUdpOverStreamLabel),
                                &uos_tri,
                                cx,
                            ))
                            .child(
                                div()
                                    .text_size(text_size(TextRole::Caption))
                                    .text_color(pal.text_secondary)
                                    .child(t(lang, TextKey::ProtocolUdpOverStreamHint)),
                            ),
                    )
                    .child(tristate_bool_row(
                        "node-adv-h3",
                        "HTTP/3 主动降级",
                        &h3_tri,
                        cx,
                    ))
                    .child(tristate_bool_row(
                        "node-adv-rests",
                        "QUIC 空闲静默（rests）",
                        &rests_tri,
                        cx,
                    ))
            });

            dialog
                .w(px(500.0))
                .title(title)
                .child(
                    div()
                        .id("node-editor-scroll")
                        .max_h(px(520.0))
                        .overflow_y_scrollbar()
                        .pr_1()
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
                                                        .child(
                                                            Select::new(&transport_select).small(),
                                                        ),
                                                ),
                                        )
                                        .children(faketcp_warning_banner),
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
                                                .child("伪装与混淆"),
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
                                                        .on_change(
                                                            move |checked: &bool, window, cx| {
                                                                obfs_toggle.update(cx, |v, cx| {
                                                                    *v = *checked;
                                                                    cx.notify();
                                                                });
                                                                window.refresh();
                                                            },
                                                        ),
                                                ),
                                        )
                                        .children(obfs_prefix_row)
                                        .child(
                                            v_flex()
                                                .gap_1()
                                                .child(Label::new("SNI").text_xs())
                                                .child(Input::new(&sni_in).small())
                                                .children(sni_look_hint),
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
                                                        .child(
                                                            Label::new("伪装模式（look）")
                                                                .text_xs(),
                                                        )
                                                        .child(Select::new(&look_select).small()),
                                                )
                                                .child(
                                                    v_flex()
                                                        .flex_1()
                                                        .min_w_0()
                                                        .gap_1()
                                                        .child(
                                                            Label::new("中继密钥（via）").text_xs(),
                                                        )
                                                        .child(Input::new(&via_in).small()),
                                                ),
                                        )
                                        .child(hello_row)
                                        .child(
                                            v_flex()
                                                .gap_1()
                                                .child(Label::new("隧道内网段（ip）").text_xs())
                                                .child(Input::new(&ip_in).small()),
                                        ),
                                )
                                .child(div().h(px(1.0)).w_full().bg(pal.separator))
                                .child(
                                    v_flex()
                                        .gap_2()
                                        .child(
                                            Button::new("node-editor-toggle-adv")
                                                .ghost()
                                                .small()
                                                .icon(if is_adv_open {
                                                    LucideIcon::ChevronDown
                                                } else {
                                                    LucideIcon::ChevronRight
                                                })
                                                .label("高级协议参数（可选覆写）")
                                                .on_click(move |_, window, cx| {
                                                    adv_toggle.update(cx, |v, cx| {
                                                        *v = !*v;
                                                        cx.notify();
                                                    });
                                                    window.refresh();
                                                }),
                                        )
                                        .children(adv_section),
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
    obfs_prefix: String,
    sni: String,
    pin: String,
    look: String,
    hello: String,
    ip: String,
    via: String,
    also: Vec<String>,
    protocol: ProtocolTuning,
}

#[allow(clippy::too_many_arguments)]
pub fn parse_protocol_tuning_fields(
    paths_raw: &str,
    hop_raw: &str,
    fec: Option<bool>,
    fec_min_raw: &str,
    fec_target_raw: &str,
    harq: Option<bool>,
    no_tail_repair: Option<bool>,
    autotune_raw: &str,
    udp_over_stream: Option<bool>,
    max_rate_raw: &str,
    conn_window_raw: &str,
    mtu_raw: &str,
    http3_downgrade: Option<bool>,
    rests: Option<bool>,
    fallback_timeout_raw: &str,
) -> Result<ProtocolTuning, String> {
    let parse_pos_i32 = |raw: &str, name: &str| -> Result<Option<i32>, String> {
        let t = raw.trim();
        if t.is_empty() {
            return Ok(None);
        }
        let v = t
            .parse::<i32>()
            .map_err(|_| format!("{name} 必须为正整数"))?;
        if v <= 0 {
            return Err(format!("{name} 必须大于 0"));
        }
        Ok(Some(v))
    };
    let paths = parse_pos_i32(paths_raw, "多路径数 (paths)")?;
    let fec_min_redundancy = parse_pos_i32(fec_min_raw, "FEC 最小冗余")?;
    let mtu = parse_pos_i32(mtu_raw, "MTU")?;
    let fec_residual_target = {
        let t = fec_target_raw.trim();
        if t.is_empty() {
            None
        } else {
            let v = t
                .parse::<f64>()
                .map_err(|_| "FEC 残余目标必须为正小数（例如 0.01）".to_string())?;
            if !v.is_finite() || v <= 0.0 || v >= 1.0 {
                return Err("FEC 残余目标必须在 (0, 1) 区间内".to_string());
            }
            Some(v)
        }
    };
    let conn_window = {
        let t = conn_window_raw.trim();
        if t.is_empty() {
            None
        } else {
            let v = t
                .parse::<u64>()
                .map_err(|_| "流控窗口 (conn_window) 必须为正整数".to_string())?;
            if v == 0 {
                return Err("流控窗口 (conn_window) 必须大于 0".to_string());
            }
            Some(v)
        }
    };
    Ok(ProtocolTuning {
        paths,
        hop: hop_raw.trim().to_string(),
        fec,
        fec_min_redundancy,
        fec_residual_target,
        harq,
        no_tail_repair,
        autotune: autotune_raw.trim().to_string(),
        udp_over_stream,
        max_rate: max_rate_raw.trim().to_string(),
        conn_window,
        mtu,
        http3_downgrade,
        rests,
        fallback_timeout: fallback_timeout_raw.trim().to_string(),
    })
}

fn tristate_bool_row(
    id: &'static str,
    label: &'static str,
    state: &gpui_kit::Entity<Option<bool>>,
    cx: &App,
) -> impl IntoElement + use<> {
    let idx = match *state.read(cx) {
        None => 0,
        Some(true) => 1,
        Some(false) => 2,
    };
    let st = state.clone();
    h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_2()
        .child(Label::new(label).text_xs())
        .child(
            TabBar::new(id)
                .segmented()
                .xsmall()
                .selected_index(idx)
                .on_click(move |i: &usize, window, cx| {
                    let next = match *i {
                        1 => Some(true),
                        2 => Some(false),
                        _ => None,
                    };
                    st.update(cx, |v, cx| {
                        *v = next;
                        cx.notify();
                    });
                    window.refresh();
                })
                .child(Tab::new().label("默认"))
                .child(Tab::new().label("开启"))
                .child(Tab::new().label("关闭")),
        )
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
    let ip = normalize_node_ip(&draft.ip).map_err(|err| err.to_string())?;
    let sni = draft.sni.trim().to_string();
    let look = draft.look.trim().to_ascii_lowercase();
    let via = draft.via.trim().to_string();
    let transport = draft.transport.as_str();

    if !via.is_empty() && matches!(transport, TRANSPORT_TCP | TRANSPORT_AUTO) {
        return Err(format!("中继参数 via 与传输模式 {transport} 不兼容"));
    }
    if !draft.also.is_empty() {
        if !matches!(transport, TRANSPORT_UDP | TRANSPORT_FAKETCP_AUTO) {
            return Err("多入口 also 仅支持 udp 或 faketcp-auto 传输模式".to_string());
        }
        if !via.is_empty() {
            return Err("多入口 also 不能与中继 via 同时启用".to_string());
        }
    }
    if draft.protocol.rests == Some(true) && (look != "quic" || !via.is_empty()) {
        return Err("rests=true 仅在 look=quic 且未启用 via 时有效".to_string());
    }
    match look.as_str() {
        "" => {}
        "quic" => {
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
            if transport != TRANSPORT_FAKETCP {
                return Err(format!("look=tls 仅兼容 faketcp 传输，不支持 {transport}"));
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
    let effective_obfs_prefix = if draft.obfs {
        match draft.obfs_prefix.trim().to_ascii_lowercase().as_str() {
            "none" => "none".to_string(),
            "tls" => "tls".to_string(),
            _ => String::new(),
        }
    } else {
        String::new()
    };
    let effective_hello = match draft.hello.trim().to_ascii_lowercase().as_str() {
        "browser" if !look.is_empty() => "browser".to_string(),
        "" | "browser" => String::new(),
        other => {
            return Err(format!(
                "不支持的握手模式 hello={other}（仅支持留空或 browser）"
            ));
        }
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
        updated.obfs_prefix = effective_obfs_prefix;
        updated.sni = sni;
        updated.pin = pin;
        updated.look = look;
        updated.hello = effective_hello;
        updated.ip = ip;
        updated.via = via;
        updated.also.clone_from(&draft.also);
        updated.protocol = draft.protocol.clone();
        let validated = validate_node_prefer_ssot(&updated)?;
        Ok((validated, true))
    } else {
        let mut node = TsubasaNode::new(name, server, password_input);
        node.transport.clone_from(&draft.transport);
        node.obfs = draft.obfs;
        node.obfs_prefix = effective_obfs_prefix;
        node.sni = sni;
        node.pin = pin;
        node.look = look;
        node.hello = effective_hello;
        node.ip = ip;
        node.via = via;
        node.also.clone_from(&draft.also);
        node.protocol = draft.protocol.clone();
        let validated = validate_node_prefer_ssot(&node)?;
        Ok((validated, false))
    }
}

fn resolve_policy_groups(snap: &RuntimeSnapshot) -> Vec<PolicyGroupCardData> {
    let mut cards = Vec::new();
    let mut seen = BTreeSet::new();

    for builtin in [GROUP_DEFAULT, GROUP_AI, GROUP_DIRECT_CN] {
        seen.insert(builtin.to_string());
        cards.push(PolicyGroupCardData {
            tag: builtin.to_string(),
            now: resolve_group_selection(builtin, &snap.groups, &snap.config),
            all: resolve_group_members(builtin, &snap.groups, &snap.config),
            selectable: true,
            custom: None,
        });
    }

    for custom in &snap.config.custom_groups {
        if !seen.insert(custom.tag.clone()) {
            continue;
        }
        cards.push(PolicyGroupCardData {
            tag: custom.tag.clone(),
            now: resolve_group_selection(&custom.tag, &snap.groups, &snap.config),
            all: resolve_group_members(&custom.tag, &snap.groups, &snap.config),
            selectable: custom.group_type == CustomGroupType::Selector,
            custom: Some(custom.clone()),
        });
    }

    cards
}

const fn custom_group_type_label(t: CustomGroupType) -> &'static str {
    match t {
        CustomGroupType::Selector => "手动选择",
        CustomGroupType::Urltest => "自动测速",
        CustomGroupType::Fallback => "故障转移",
        CustomGroupType::Loadbalance => "负载均衡",
    }
}

const fn subscription_cadence_label(c: SubscriptionCadence) -> &'static str {
    match c {
        SubscriptionCadence::Manual => "手动",
        SubscriptionCadence::Every6Hours => "每 6 小时",
        SubscriptionCadence::Daily => "每日",
        SubscriptionCadence::Weekly => "每周",
    }
}

fn render_subscription_userinfo_bar(
    info: &SubscriptionUserInfo,
    cx: &App,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let used = info.used();
    let ratio = info.usage_ratio();
    let traffic_text = if info.total > 0 {
        format!(
            "已用 {} / 总计 {}",
            format_bytes(used),
            format_bytes(info.total)
        )
    } else {
        format!("已用 {}", format_bytes(used))
    };
    let (expire_text, is_expired) = format_subscription_expire(info.expire);
    let bar_color = match ratio {
        Some(r) if r >= 0.95 => pal.danger,
        Some(r) if r >= 0.80 => pal.warning,
        _ => pal.brand,
    };

    #[allow(clippy::cast_possible_truncation)]
    let bar = ratio.map(|r| {
        let pct = (r.clamp(0.0, 1.0) as f32).max(0.01);
        div()
            .w_full()
            .h(px(4.0))
            .rounded_full()
            .bg(pal.subtle_fill)
            .overflow_hidden()
            .child(div().h_full().w(relative(pct)).rounded_full().bg(bar_color))
    });

    v_flex().w_full().gap(px(4.0)).children(bar).child(
        h_flex()
            .w_full()
            .items_center()
            .justify_between()
            .gap_2()
            .font(theme::mono_font(cx))
            .text_size(text_size(TextRole::Micro))
            .child(div().text_color(pal.text_secondary).child(traffic_text))
            .child(
                div()
                    .text_color(if is_expired {
                        pal.danger
                    } else {
                        pal.text_tertiary
                    })
                    .child(expire_text),
            ),
    )
}

fn format_subscription_expire(expire: Option<i64>) -> (String, bool) {
    let Some(ts) = expire else {
        return ("永久有效".to_string(), false);
    };
    let Ok(dt) = time::OffsetDateTime::from_unix_timestamp(ts) else {
        return ("到期未知".to_string(), false);
    };
    let now = time::OffsetDateTime::now_utc();
    let date_str = format!(
        "{:04}-{:02}-{:02}",
        dt.year(),
        u8::from(dt.month()),
        dt.day()
    );
    let delta_secs = ts - now.unix_timestamp();
    if delta_secs <= 0 {
        (format!("已过期（{date_str}）"), true)
    } else {
        let days = (delta_secs + 86_399) / 86_400;
        (format!("剩余 {days} 天（{date_str}）"), false)
    }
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
        return format_node_summary_line(
            &node.transport,
            extract_host(&node.server),
            &node.look,
            &node.sni,
            snap.config.settings.language,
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
