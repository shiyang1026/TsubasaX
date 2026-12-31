use std::cell::Cell;
use std::rc::Rc;
use std::sync::Arc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonCustomVariant, ButtonVariants as _};
use gpui_kit::component::dialog::{DialogButtonProps, DialogFooter};
use gpui_kit::component::input::{Input, InputState};
use gpui_kit::component::label::Label;
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::select::{Select, SelectState};
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::{
    Disableable as _, Icon, IndexPath, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    AnyElement, App, AppContext as _, ClipboardItem, Context, Div, Focusable as _, FontWeight,
    Image as GpuiImage, ImageFormat as GpuiImageFormat, InteractiveElement as _, IntoElement,
    ParentElement as _, SharedString, StatefulInteractiveElement as _, Styled as _, Window, div,
    img, px,
};

use crate::control_api::{GroupInfo, MeshNetworkView, MeshPeerNode, MeshServiceThing};
use crate::i18n::{TextKey, t};
use crate::model::{Language, UiInboundMode};
use crate::presentation::{
    MeshConnectivityDiagnostic, MeshPeerPresence, classify_mesh_peer_presence,
    default_windows_mesh_node_name, diagnose_mesh_connectivity, format_mesh_node_name_error,
    format_mesh_peer_presence_label, format_mesh_peer_secondary_line, format_mesh_peer_title,
    format_mesh_server_invite_guidance, format_mesh_service_http_url, normalize_mesh_node_name,
    validate_mesh_node_name,
};
use crate::qr::generate_qr_png;
use crate::runtime::UiCommand;
use crate::ui::TsubasaXAppView;
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, build_dialog_footer_with_cancel, grouped_card, status_dot,
};
use crate::ui::theme::{self, TextRole, layout, text_size};

pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let has_primary = view.snapshot.mesh_status.primary.is_some();
    let inspector_btn = Button::new("machines-toggle-inspector")
        .with_size(Size::Small)
        .icon(LucideIcon::PanelRight)
        .tooltip("切换设备详情面板")
        .accessibility_label("切换设备详情面板")
        .on_click(cx.listener(|this, _, _, cx| {
            this.machine_inspector_open = !this.machine_inspector_open;
            cx.notify();
        }));
    let inspector_btn = if view.machine_inspector_open {
        inspector_btn.custom(
            ButtonCustomVariant::new(cx)
                .color(pal.brand)
                .foreground(pal.brand)
                .hover(pal.selection)
                .active(pal.selection),
        )
    } else {
        inspector_btn.ghost()
    };

    let mut bar = h_flex().gap_2().items_center();
    if has_primary {
        bar = bar.child(
            Button::new("machines-invite-btn")
                .primary()
                .with_size(Size::Small)
                .icon(LucideIcon::Plus)
                .label(t(lang, TextKey::MeshAddDeviceButton))
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_mesh_invite_dialog(false, window, cx);
                })),
        );
    }
    bar.child(
        Button::new("machines-join-btn")
            .ghost()
            .with_size(Size::Small)
            .icon(LucideIcon::Link)
            .label(if has_primary {
                t(lang, TextKey::MeshAcceptShareButton)
            } else {
                t(lang, TextKey::MeshJoinSecondaryButton)
            })
            .on_click(cx.listener(|this, _, window, cx| {
                this.open_mesh_join_dialog(window, cx);
            })),
    )
    .child(
        Button::new("machines-refresh-btn")
            .ghost()
            .with_size(Size::Small)
            .icon(LucideIcon::RefreshCw)
            .tooltip("刷新设备状态")
            .accessibility_label("刷新设备状态")
            .on_click(cx.listener(|this, _, _, _| {
                this.controller.send(UiCommand::RefreshMeshStatus);
            })),
    )
    .child(inspector_btn)
    .into_any_element()
}

#[allow(clippy::too_many_lines)]
pub fn render_machines(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let mesh = &view.snapshot.mesh_status;
    let joined = mesh.primary.is_some() || !mesh.shares.is_empty();

    if !joined {
        if !view.snapshot.proxy_running
            && (view.snapshot.mesh_has_local_state || view.snapshot.config.mesh.enabled)
        {
            return render_core_stopped_mesh_state(lang, cx).into_any_element();
        }
        return render_unjoined_state(lang, cx).into_any_element();
    }

    let compact = window.viewport_size().width < px(1020.0);
    let show_inspector = view.machine_inspector_open && !compact;

    let mut left_col = v_flex().flex_1().min_w_0().gap(layout::SECTION_GAP);

    if view.snapshot.config.settings.inbound_mode != UiInboundMode::Tun {
        left_col = left_col.child(render_system_proxy_mesh_banner(lang, cx));
    }

    if let Some(primary) = &mesh.primary {
        let dht_active = view.snapshot.config.mesh.enable_dht || mesh.enable_dht;
        let diag = diagnose_mesh_connectivity(primary, dht_active);
        if diag != MeshConnectivityDiagnostic::Healthy {
            left_col = left_col.child(render_connectivity_diagnostic_banner(diag, lang, cx));
        }
        left_col = left_col.child(render_network_list_section(view, "我的设备", primary, cx));
    }

    if !mesh.shares.is_empty() {
        left_col = left_col.child(render_guest_shares_section(&mesh.shares, cx));
    }

    left_col = left_col
        .child(render_outbound_exits_section(view, cx))
        .child(render_inbound_and_discovery_section(view, cx));

    let left_scroll = div()
        .id("machines-main-scroll")
        .flex_1()
        .min_w_0()
        .h_full()
        .overflow_y_scrollbar()
        .child(left_col.pb(px(16.0)));

    let mut body = h_flex()
        .w_full()
        .h_full()
        .gap(layout::SECTION_GAP)
        .child(left_scroll);
    if show_inspector {
        let selected = resolve_selected_machine(view);
        body = body.child(
            div()
                .w(px(288.0))
                .h_full()
                .flex_shrink_0()
                .bg(pal.card)
                .rounded(layout::CARD_RADIUS)
                .border_1()
                .border_color(pal.separator)
                .child(render_machine_inspector(view, selected, cx)),
        );
    }

    body.into_any_element()
}

fn render_core_stopped_mesh_state(lang: Language, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    v_flex()
        .w_full()
        .h_full()
        .items_center()
        .justify_center()
        .gap(px(16.0))
        .px(px(24.0))
        .child(
            div()
                .size(px(44.0))
                .rounded(px(12.0))
                .bg(pal.subtle_fill)
                .flex()
                .items_center()
                .justify_center()
                .text_color(pal.brand)
                .child(Icon::new(LucideIcon::Power).size(px(22.0))),
        )
        .child(
            v_flex()
                .items_center()
                .gap(px(6.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Section))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child(t(lang, TextKey::MeshCoreStoppedTitle)),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshCoreStoppedDesc)),
                ),
        )
        .child(
            Button::new("mesh-core-stopped-start")
                .primary()
                .icon(LucideIcon::Play)
                .label(t(lang, TextKey::MeshCoreStoppedAction))
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller.send(UiCommand::StartProxy);
                })),
        )
}

fn render_system_proxy_mesh_banner(lang: Language, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(10.0))
        .items_center()
        .justify_between()
        .gap_3()
        .rounded(layout::CARD_RADIUS)
        .bg(pal.warning.opacity(0.08))
        .border_1()
        .border_color(pal.warning.opacity(0.30))
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.warning)
                        .child(t(lang, TextKey::MeshSystemProxyBannerTitle)),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshSystemProxyBannerDesc)),
                ),
        )
        .child(
            Button::new("mesh-switch-tun-banner")
                .outline()
                .xsmall()
                .label(t(lang, TextKey::MeshSystemProxyBannerSwitchTun))
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller
                        .send(UiCommand::SetInboundMode(UiInboundMode::Tun));
                })),
        )
}

fn render_connectivity_diagnostic_banner(
    diag: MeshConnectivityDiagnostic,
    lang: Language,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let (title, desc, action_label, btn_id) = match diag {
        MeshConnectivityDiagnostic::NeedsDht => (
            t(lang, TextKey::MeshDiagNeedsDhtTitle),
            t(lang, TextKey::MeshDiagNeedsDhtDesc),
            t(lang, TextKey::MeshDiagNeedsDhtAction),
            "mesh-diag-enable-dht",
        ),
        MeshConnectivityDiagnostic::SuggestPublicAnchor | MeshConnectivityDiagnostic::Healthy => (
            t(lang, TextKey::MeshDiagSuggestAnchorTitle),
            t(lang, TextKey::MeshDiagSuggestAnchorDesc),
            t(lang, TextKey::MeshDiagSuggestAnchorAction),
            "mesh-diag-add-server",
        ),
    };
    let tint = match diag {
        MeshConnectivityDiagnostic::NeedsDht => pal.warning,
        MeshConnectivityDiagnostic::SuggestPublicAnchor | MeshConnectivityDiagnostic::Healthy => {
            pal.brand
        }
    };
    let action_btn = Button::new(btn_id)
        .outline()
        .xsmall()
        .label(action_label)
        .on_click(cx.listener(move |this, _, window, cx| match diag {
            MeshConnectivityDiagnostic::NeedsDht => {
                this.controller.send(UiCommand::SetMeshConfig {
                    enabled: None,
                    enable_dht: Some(true),
                    expose_local_ports: None,
                    transport: None,
                });
            }
            MeshConnectivityDiagnostic::SuggestPublicAnchor => {
                this.open_mesh_invite_dialog(true, window, cx);
            }
            MeshConnectivityDiagnostic::Healthy => {}
        }));

    h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(10.0))
        .items_center()
        .justify_between()
        .gap_3()
        .rounded(layout::CARD_RADIUS)
        .bg(tint.opacity(0.08))
        .border_1()
        .border_color(tint.opacity(0.30))
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(tint)
                        .child(title),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(desc),
                ),
        )
        .child(action_btn)
}

fn render_unjoined_state(lang: Language, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    v_flex()
        .w_full()
        .h_full()
        .items_center()
        .justify_center()
        .gap(px(16.0))
        .px(px(24.0))
        .child(
            div()
                .size(px(44.0))
                .rounded(px(12.0))
                .bg(pal.subtle_fill)
                .flex()
                .items_center()
                .justify_center()
                .text_color(pal.brand)
                .child(Icon::new(LucideIcon::Server).size(px(22.0))),
        )
        .child(
            v_flex()
                .items_center()
                .gap(px(6.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Section))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .child("我的设备网络"),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_secondary)
                        .child("创建私有网络互访家中设备，或粘贴邀请码加入已有网络。"),
                ),
        )
        .child(
            v_flex()
                .w(px(380.0))
                .gap(px(6.0))
                .px(px(14.0))
                .py(px(12.0))
                .rounded(layout::CARD_RADIUS)
                .bg(pal.card)
                .border_1()
                .border_color(pal.separator)
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshOnboardingStep1)),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshOnboardingStep2)),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshOnboardingStep3)),
                ),
        )
        .child(
            h_flex()
                .gap(px(10.0))
                .items_center()
                .child(
                    Button::new("mesh-empty-create")
                        .primary()
                        .icon(LucideIcon::Plus)
                        .label(t(lang, TextKey::MeshCreatePrimaryButton))
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.open_mesh_create_dialog(window, cx);
                        })),
                )
                .child(
                    Button::new("mesh-empty-join")
                        .outline()
                        .icon(LucideIcon::Link)
                        .label(t(lang, TextKey::MeshJoinSecondaryButton))
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.open_mesh_join_dialog(window, cx);
                        })),
                ),
        )
}

#[allow(clippy::too_many_lines)]
fn render_network_list_section(
    view: &TsubasaXAppView,
    title: &str,
    network: &MeshNetworkView,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let provider_on =
        view.snapshot.config.mesh.expose_local_ports || view.snapshot.mesh_status.provider_mode;
    let mut rows = v_flex().w_full();
    let active_nodes: Vec<&MeshPeerNode> = network.active_nodes().collect();
    let resolved_selected = resolve_selected_machine(view);

    if active_nodes.is_empty() {
        rows = rows.child(
            div()
                .w_full()
                .px(px(14.0))
                .py(px(12.0))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_secondary)
                .child("当前网络暂无活跃设备"),
        );
    }

    for (idx, node) in active_nodes.iter().copied().enumerate() {
        let is_self = node.id == network.self_id;
        let selection_key = if node.has_synced_name() {
            node.name.clone()
        } else {
            node.id.clone()
        };
        let selected = resolved_selected
            .as_ref()
            .is_some_and(|sel| sel.network.id == network.id && sel.node.id == node.id);
        let presence = classify_mesh_peer_presence(network, node);
        let dot_color = peer_presence_color(&presence, &pal);
        let path_text = format_mesh_peer_presence_label(&presence, lang);
        let title_text = format_mesh_peer_title(node, lang);
        let secondary = format_mesh_peer_secondary_line(network, node, lang);

        let net_id_click = network.id.clone();
        let selection_key_click = selection_key;
        let node_name_click = node.name.clone();
        let should_fetch_things = node.has_synced_name() && (!is_self || provider_on);
        let row_id = SharedString::from(format!("mesh-node-{}-{}", network.id, node.id));
        let hover_bg = pal.subtle_fill;
        let selected_bg = pal.selection;

        let mut row = h_flex()
            .id(row_id)
            .w_full()
            .px(px(14.0))
            .py(px(10.0))
            .items_center()
            .justify_between()
            .gap_3()
            .on_click(cx.listener(move |this, _, _, cx| {
                this.selected_machine = Some((net_id_click.clone(), selection_key_click.clone()));
                this.machine_inspector_open = true;
                if should_fetch_things {
                    this.controller.send(UiCommand::MeshFetchNodeThings {
                        node_name: node_name_click.clone(),
                        network: Some(net_id_click.clone()),
                    });
                }
                cx.notify();
            }));

        if selected {
            row = row.bg(selected_bg);
        } else {
            row = row.hover(move |s| s.bg(hover_bg));
        }
        if idx + 1 < active_nodes.len() {
            row = row.border_b_1().border_color(pal.separator);
        }

        row = row
            .child(
                v_flex()
                    .flex_1()
                    .min_w_0()
                    .gap(px(2.0))
                    .child(
                        h_flex()
                            .items_center()
                            .gap(px(8.0))
                            .min_w_0()
                            .child(status_dot(dot_color, 7.0, false))
                            .child(
                                div()
                                    .font(theme::mono_font(cx))
                                    .text_size(text_size(TextRole::Body))
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(pal.text_primary)
                                    .truncate()
                                    .child(title_text),
                            ),
                    )
                    .child(
                        div()
                            .pl(px(15.0))
                            .font(theme::mono_font(cx))
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.text_secondary)
                            .truncate()
                            .child(secondary),
                    ),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .font(theme::mono_font(cx))
                    .text_size(text_size(TextRole::Caption))
                    .text_color(if is_self {
                        pal.brand
                    } else if matches!(presence, MeshPeerPresence::AwaitingHandshake) {
                        pal.warning
                    } else {
                        pal.text_secondary
                    })
                    .child(path_text),
            );

        rows = rows.child(row);
    }

    let header = h_flex().w_full().items_center().justify_between().child(
        div()
            .text_size(text_size(TextRole::Caption))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(pal.text_secondary)
            .child(format!("{title}（{} 台）", active_nodes.len())),
    );

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(header)
        .child(grouped_card(cx).child(rows))
}

fn render_guest_shares_section(
    shares: &[MeshNetworkView],
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let mut list = v_flex().w_full();
    for (idx, share) in shares.iter().enumerate() {
        let share_id = share.id.clone();
        let peer_names: Vec<String> = share
            .active_nodes()
            .filter(|n| n.id != share.self_id)
            .map(|n| format!("{}.internal", n.name))
            .collect();
        let summary = if peer_names.is_empty() {
            "等待对端上线".to_string()
        } else {
            peer_names.join("、")
        };
        let mut row = h_flex()
            .w_full()
            .px(px(14.0))
            .py(px(10.0))
            .items_center()
            .justify_between()
            .gap_3()
            .child(
                v_flex()
                    .flex_1()
                    .min_w_0()
                    .gap(px(2.0))
                    .child(
                        div()
                            .font(theme::mono_font(cx))
                            .text_size(text_size(TextRole::Body))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(pal.text_primary)
                            .truncate()
                            .child(summary),
                    )
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.text_secondary)
                            .child("外部临时分享"),
                    ),
            )
            .child(
                Button::new(SharedString::from(format!("mesh-leave-share-{}", share.id)))
                    .ghost()
                    .xsmall()
                    .label("移除")
                    .on_click(cx.listener(move |this, _, _, _| {
                        this.controller.send(UiCommand::MeshLeave {
                            id: Some(share_id.clone()),
                        });
                    })),
            );
        if idx + 1 < shares.len() {
            row = row.border_b_1().border_color(pal.separator);
        }
        list = list.child(row);
    }

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_secondary)
                .child(format!("已接收的临时分享（{}）", shares.len())),
        )
        .child(grouped_card(cx).child(list))
}

fn render_outbound_exits_section(view: &TsubasaXAppView, cx: &mut Context<TsubasaXAppView>) -> Div {
    let pal = theme::palette(cx);
    let exits = &view.snapshot.config.mesh.exits;
    let mut content = v_flex().w_full();

    if exits.is_empty() {
        content = content.child(
            div()
                .px(px(14.0))
                .py(px(12.0))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_secondary)
                .child("暂未将组网设备加入代理出口。可在右侧设备详情中一键添加，随后在策略组中选择使用。"),
        );
    } else {
        for (idx, exit) in exits.iter().enumerate() {
            let tag_remove = exit.tag.clone();
            let route_desc = if exit.via_node.trim().is_empty() {
                format!("直连 -> {}.internal", exit.exit_node)
            } else {
                format!("经 {} 中转 -> {}.internal", exit.via_node, exit.exit_node)
            };
            let mut row = h_flex()
                .w_full()
                .px(px(14.0))
                .py(px(10.0))
                .items_center()
                .justify_between()
                .gap_3()
                .child(
                    v_flex()
                        .flex_1()
                        .min_w_0()
                        .gap(px(2.0))
                        .child(
                            div()
                                .text_size(text_size(TextRole::Body))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(pal.text_primary)
                                .truncate()
                                .child(exit.tag.clone()),
                        )
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_secondary)
                                .truncate()
                                .child(route_desc),
                        ),
                )
                .child(
                    Button::new(SharedString::from(format!("mesh-remove-exit-{idx}")))
                        .ghost()
                        .xsmall()
                        .icon(LucideIcon::Trash)
                        .tooltip("移除此出口")
                        .on_click(cx.listener(move |this, _, _, _| {
                            this.controller.send(UiCommand::RemoveMeshExit {
                                tag: tag_remove.clone(),
                            });
                        })),
                );
            if idx + 1 < exits.len() {
                row = row.border_b_1().border_color(pal.separator);
            }
            content = content.child(row);
        }
    }

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_secondary)
                .child(t(
                    view.snapshot.config.settings.language,
                    TextKey::MeshExitsHeader,
                )),
        )
        .child(grouped_card(cx).child(content))
}

#[allow(clippy::too_many_lines)]
fn render_inbound_and_discovery_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let expose_local = view.snapshot.config.mesh.expose_local_ports;
    let enable_dht = view.snapshot.config.mesh.enable_dht;
    let allow_remote_manage = view.snapshot.config.mesh.allow_remote_manage;

    let provider_row = h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(11.0))
        .items_center()
        .justify_between()
        .gap_3()
        .border_b_1()
        .border_color(pal.separator)
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child("本机服务共享"),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child("允许同网设备入站访问本机非回环监听端口（需开启 TUN 接管）"),
                ),
        )
        .child(
            Switch::new("mesh-provider-switch")
                .small()
                .checked(expose_local)
                .accessibility_label("本机服务共享")
                .on_change(cx.listener(|this, checked: &bool, _, _| {
                    this.controller.send(UiCommand::SetMeshConfig {
                        enabled: None,
                        enable_dht: None,
                        expose_local_ports: Some(*checked),
                        transport: None,
                    });
                })),
        );

    let discovery_row = h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(11.0))
        .items_center()
        .justify_between()
        .gap_3()
        .border_b_1()
        .border_color(pal.separator)
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child("无服务器穿透"),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child("无公网固定节点时自动辅助发现设备；存在可达公网节点时保持静默"),
                ),
        )
        .child(
            Switch::new("mesh-discovery-switch")
                .small()
                .checked(enable_dht)
                .accessibility_label("无服务器穿透")
                .on_change(cx.listener(|this, checked: &bool, _, _| {
                    this.controller.send(UiCommand::SetMeshConfig {
                        enabled: None,
                        enable_dht: Some(*checked),
                        expose_local_ports: None,
                        transport: None,
                    });
                })),
        );

    let remote_manage_row = h_flex()
        .w_full()
        .px(px(14.0))
        .py(px(11.0))
        .items_center()
        .justify_between()
        .gap_3()
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child(t(lang, TextKey::MeshAllowRemoteManage)),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshAllowRemoteManageHint)),
                ),
        )
        .child(
            Switch::new("mesh-remote-manage-switch")
                .small()
                .checked(allow_remote_manage)
                .accessibility_label(t(lang, TextKey::MeshAllowRemoteManage))
                .on_change(cx.listener(|this, checked: &bool, _, _| {
                    this.controller
                        .send(UiCommand::SetMeshAllowRemoteManage(*checked));
                })),
        );

    let mut card_rows = v_flex()
        .w_full()
        .child(provider_row)
        .child(discovery_row)
        .child(remote_manage_row);

    if view.snapshot.mesh_status.primary.is_some() {
        let leave_row = h_flex()
            .w_full()
            .px(px(14.0))
            .py(px(11.0))
            .border_t_1()
            .border_color(pal.separator)
            .items_center()
            .justify_between()
            .gap_3()
            .child(
                v_flex()
                    .flex_1()
                    .min_w_0()
                    .gap(px(2.0))
                    .child(
                        div()
                            .text_size(text_size(TextRole::Body))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(pal.danger)
                            .child("退出当前网络"),
                    )
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.text_secondary)
                            .child("断开组网会话并清除本机关联的网络状态，可随时重新创建或加入"),
                    ),
            )
            .child(
                Button::new("mesh-settings-leave-primary")
                    .danger()
                    .small()
                    .label("退出当前网络")
                    .on_click(cx.listener(|this, _, window, cx| {
                        let ctrl = this.controller.clone();
                        this.confirm_action(
                            "退出当前设备网络？",
                            "退出后本机将停止组网会话并移除本地网络状态，如需重新加入需使用新邀请码。",
                            "退出网络",
                            true,
                            window,
                            cx,
                            move || {
                                ctrl.send(UiCommand::MeshLeave { id: None });
                            },
                        );
                    })),
            );
        card_rows = card_rows.child(leave_row);
    }

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_secondary)
                .child(t(lang, TextKey::MeshInboundDiscoveryHeader)),
        )
        .child(grouped_card(cx).child(card_rows))
}

struct SelectedMachine<'a> {
    network: &'a MeshNetworkView,
    node: &'a MeshPeerNode,
    is_self: bool,
}

fn resolve_selected_machine(view: &TsubasaXAppView) -> Option<SelectedMachine<'_>> {
    let mesh = &view.snapshot.mesh_status;
    if let Some((net_id, key)) = &view.selected_machine {
        if let Some(primary) = &mesh.primary
            && &primary.id == net_id
            && let Some(node) = primary
                .active_nodes()
                .find(|n| &n.name == key || &n.id == key)
        {
            return Some(SelectedMachine {
                network: primary,
                node,
                is_self: node.id == primary.self_id,
            });
        }
        for share in &mesh.shares {
            if &share.id == net_id
                && let Some(node) = share
                    .active_nodes()
                    .find(|n| &n.name == key || &n.id == key)
            {
                return Some(SelectedMachine {
                    network: share,
                    node,
                    is_self: node.id == share.self_id,
                });
            }
        }
    }
    mesh.primary.as_ref().and_then(|primary| {
        primary.active_nodes().next().map(|node| SelectedMachine {
            network: primary,
            node,
            is_self: node.id == primary.self_id,
        })
    })
}

#[allow(clippy::too_many_lines)]
fn render_machine_inspector(
    view: &TsubasaXAppView,
    selected: Option<SelectedMachine<'_>>,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let Some(sel) = selected else {
        return v_flex()
            .w_full()
            .h_full()
            .items_center()
            .justify_center()
            .p_4()
            .child(
                div()
                    .text_size(text_size(TextRole::Caption))
                    .text_color(pal.text_tertiary)
                    .child("选择一台设备查看详情"),
            )
            .into_any_element();
    };

    let node = sel.node;
    let has_synced_name = node.has_synced_name();
    let title_text = format_mesh_peer_title(node, lang);
    let fqdn_copy = has_synced_name.then(|| format!("{}.internal", node.name.trim()));
    let inside_ip_copy = (!node.inside.trim().is_empty()).then(|| node.inside.trim().to_string());
    let presence = classify_mesh_peer_presence(sel.network, node);
    let link_summary = format_mesh_peer_presence_label(&presence, lang);
    let role_summary = human_role_summary(node, sel.is_self);
    let behind_summary = if node.behind.is_empty() {
        "无".to_string()
    } else {
        node.behind.join(", ")
    };

    let is_exit_eligible = !sel.is_self
        && sel
            .network
            .exits
            .iter()
            .any(|e| e.name == node.name || e.id == node.id);

    let provider_on =
        view.snapshot.config.mesh.expose_local_ports || view.snapshot.mesh_status.provider_mode;
    let can_query_things = has_synced_name && (!sel.is_self || provider_on);
    let node_name_things = node.name.clone();
    let net_id_things = sel.network.id.clone();
    let things: Vec<MeshServiceThing> = if has_synced_name {
        view.snapshot
            .mesh_things
            .get(&node.name)
            .cloned()
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    let things_loading = has_synced_name
        && view
            .snapshot
            .mesh_things_loading
            .as_deref()
            .is_some_and(|n| n == node.name);

    let mut things_box = v_flex().w_full().gap(px(4.0));
    if sel.is_self && !provider_on {
        things_box = things_box.child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(t(lang, TextKey::MeshLocalServicesDisabledHint)),
        );
    } else if things_loading {
        things_box = things_box.child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child("正在查询服务端口…"),
        );
    } else if things.is_empty() {
        things_box = things_box.child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child("暂无可见服务端口"),
        );
    } else {
        for (idx, item) in things.iter().enumerate() {
            let addr_copy = format_mesh_service_http_url(&node.name, item.port);
            let desc = format_thing_label(item);
            things_box = things_box.child(
                h_flex()
                    .w_full()
                    .items_center()
                    .justify_between()
                    .gap_2()
                    .py(px(3.0))
                    .child(
                        v_flex()
                            .flex_1()
                            .min_w_0()
                            .child(
                                div()
                                    .font(theme::mono_font(cx))
                                    .text_size(text_size(TextRole::Caption))
                                    .text_color(pal.text_primary)
                                    .truncate()
                                    .child(format!(":{}", item.port)),
                            )
                            .child(
                                div()
                                    .text_size(text_size(TextRole::Micro))
                                    .text_color(pal.text_secondary)
                                    .truncate()
                                    .child(desc),
                            ),
                    )
                    .child(
                        Button::new(SharedString::from(format!("mesh-thing-copy-{idx}")))
                            .ghost()
                            .xsmall()
                            .icon(LucideIcon::Copy)
                            .tooltip("复制服务地址")
                            .on_click(move |_, window, cx| {
                                cx.write_to_clipboard(ClipboardItem::new_string(addr_copy.clone()));
                                window.push_notification(
                                    Notification::success(format!("已复制 {addr_copy}")),
                                    cx,
                                );
                            }),
                    ),
            );
        }
    }
    if sel.is_self {
        things_box = things_box.child(
            div()
                .text_size(text_size(TextRole::Micro))
                .text_color(pal.text_tertiary)
                .child(t(lang, TextKey::MeshLocalServicesLoopbackNote)),
        );
    }

    let node_for_exit = node.name.clone();
    let relay_peers = eligible_relay_peers(sel.network, node);
    let node_for_share = node.name.clone();
    let node_for_change = node.clone();
    let node_for_revoke = node.name.clone();

    let mut actions = v_flex().w_full().gap(px(6.0));
    if is_exit_eligible {
        actions = actions.child(
            Button::new("mesh-insp-add-exit")
                .primary()
                .small()
                .w_full()
                .icon(LucideIcon::Globe)
                .label("添加为代理出口")
                .on_click(cx.listener(move |this, _, window, cx| {
                    if relay_peers.is_empty() {
                        this.controller.send(UiCommand::AddMeshExit {
                            tag: format!("组网出口 · {node_for_exit}"),
                            exit_node: node_for_exit.clone(),
                            via_node: String::new(),
                        });
                    } else {
                        this.open_mesh_add_exit_dialog(
                            &node_for_exit,
                            relay_peers.clone(),
                            window,
                            cx,
                        );
                    }
                })),
        );
    }
    if !sel.network.is_share {
        actions = actions
            .child(
                Button::new("mesh-insp-share")
                    .outline()
                    .small()
                    .w_full()
                    .icon(LucideIcon::QrCode)
                    .label("24 小时临时分享")
                    .on_click(cx.listener(move |this, _, window, cx| {
                        this.open_mesh_share_dialog(&node_for_share, window, cx);
                    })),
            )
            .child(
                Button::new("mesh-insp-change")
                    .ghost()
                    .small()
                    .w_full()
                    .icon(LucideIcon::Pencil)
                    .label("编辑名称、权限与子网")
                    .on_click(cx.listener(move |this, _, window, cx| {
                        this.open_mesh_change_dialog(&node_for_change, window, cx);
                    })),
            );
    }
    if sel.is_self {
        let leave_id = sel.network.is_share.then(|| sel.network.id.clone());
        actions = actions.child(
            Button::new("mesh-insp-leave")
                .danger()
                .small()
                .w_full()
                .label("退出当前网络")
                .on_click(cx.listener(move |this, _, window, cx| {
                    let ctrl = this.controller.clone();
                    let target = leave_id.clone();
                    this.confirm_action(
                        "退出当前设备网络？",
                        "退出后本机将停止组网会话并移除本地网络状态，如需重新加入需使用新邀请码。",
                        "退出网络",
                        true,
                        window,
                        cx,
                        move || {
                            ctrl.send(UiCommand::MeshLeave { id: target.clone() });
                        },
                    );
                })),
        );
    } else if !sel.network.is_share {
        actions = actions.child(
            Button::new("mesh-insp-revoke")
                .danger()
                .small()
                .w_full()
                .icon(LucideIcon::Trash)
                .label("吊销此设备")
                .on_click(cx.listener(move |this, _, window, cx| {
                    this.open_mesh_revoke_dialog(&node_for_revoke, window, cx);
                })),
        );
    }

    div()
        .id("mesh-inspector-scroll")
        .w_full()
        .h_full()
        .overflow_y_scrollbar()
        .p(px(14.0))
        .child(
            v_flex()
                .w_full()
                .gap(px(12.0))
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
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Section))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(pal.text_primary)
                                .truncate()
                                .child(title_text),
                        )
                        .children(fqdn_copy.map(|fqdn_val| {
                            Button::new("mesh-insp-copy-fqdn")
                                .ghost()
                                .xsmall()
                                .icon(LucideIcon::Copy)
                                .tooltip("复制 .internal 地址")
                                .on_click(move |_, window, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        fqdn_val.clone(),
                                    ));
                                    window.push_notification(
                                        Notification::success(format!("已复制 {fqdn_val}")),
                                        cx,
                                    );
                                })
                        })),
                )
                .child(div().h(px(1.0)).w_full().bg(pal.separator))
                .child(
                    v_flex()
                        .w_full()
                        .gap(px(8.0))
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .gap_2()
                                .child(div().flex_1().min_w_0().child(inspector_kv_row(
                                    "内网地址",
                                    if node.inside.is_empty() {
                                        t(lang, TextKey::MeshPeerAwaitingInsideIp)
                                    } else {
                                        &node.inside
                                    },
                                    true,
                                    cx,
                                )))
                                .children(inside_ip_copy.map(|ip_val| {
                                    Button::new("mesh-insp-copy-inside-ip")
                                        .ghost()
                                        .xsmall()
                                        .icon(LucideIcon::Copy)
                                        .tooltip(t(lang, TextKey::MeshCopyInsideIpTooltip))
                                        .on_click(move |_, window, cx| {
                                            cx.write_to_clipboard(ClipboardItem::new_string(
                                                ip_val.clone(),
                                            ));
                                            window.push_notification(
                                                Notification::success(format!("已复制 {ip_val}")),
                                                cx,
                                            );
                                        })
                                })),
                        )
                        .child(inspector_kv_row("路径状态", &link_summary, false, cx))
                        .child(inspector_kv_row("角色能力", &role_summary, false, cx))
                        .child(inspector_kv_row("后方子网", &behind_summary, true, cx)),
                )
                .child(div().h(px(1.0)).w_full().bg(pal.separator))
                .child(
                    v_flex()
                        .w_full()
                        .gap(px(6.0))
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .child(
                                    div()
                                        .text_size(text_size(TextRole::Caption))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(pal.text_secondary)
                                        .child(if sel.is_self {
                                            t(lang, TextKey::MeshLocalServicesTitle)
                                        } else {
                                            "远端服务清单"
                                        }),
                                )
                                .child(
                                    Button::new("mesh-insp-refresh-things")
                                        .ghost()
                                        .xsmall()
                                        .icon(LucideIcon::RefreshCw)
                                        .disabled(!can_query_things || things_loading)
                                        .on_click(cx.listener(move |this, _, _, _| {
                                            this.controller.send(UiCommand::MeshFetchNodeThings {
                                                node_name: node_name_things.clone(),
                                                network: Some(net_id_things.clone()),
                                            });
                                        })),
                                ),
                        )
                        .child(things_box),
                )
                .child(div().h(px(1.0)).w_full().bg(pal.separator))
                .children(
                    (!sel.is_self && !node.guest).then(|| {
                        render_remote_manage_inspector_section(view, sel.network, node, cx)
                    }),
                )
                .child(div().h(px(1.0)).w_full().bg(pal.separator))
                .child(actions),
        )
        .into_any_element()
}

fn render_remote_manage_inspector_section(
    view: &TsubasaXAppView,
    network: &MeshNetworkView,
    node: &MeshPeerNode,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let node_name = node.name.clone();
    let net_id = network.id.clone();
    let loading = view.snapshot.mesh_remote_loading.as_deref() == Some(node.name.as_str());
    let remote = view.snapshot.mesh_remote.get(&node.name);

    let body: Div = if loading {
        div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.text_tertiary)
            .child("正在拉取远端状态…")
    } else if let Some(snap) = remote {
        render_remote_snapshot_body(snap, lang, &node_name, &net_id, cx)
    } else {
        div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.text_tertiary)
            .child("点击右侧按钮按需查看远端运行状态与出口策略")
    };

    let n_refresh = node_name;
    let net_refresh = net_id;
    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_secondary)
                        .child(t(lang, TextKey::MeshRemoteSectionTitle)),
                )
                .child(
                    Button::new("mesh-insp-refresh-remote")
                        .ghost()
                        .xsmall()
                        .icon(LucideIcon::RefreshCw)
                        .tooltip(t(lang, TextKey::MeshRemoteRefresh))
                        .disabled(loading)
                        .on_click(cx.listener(move |this, _, _, _| {
                            this.controller.send(UiCommand::MeshFetchRemoteState {
                                node_name: n_refresh.clone(),
                                network: Some(net_refresh.clone()),
                            });
                        })),
                ),
        )
        .child(body)
}

fn render_remote_snapshot_body(
    snap: &crate::runtime::MeshRemoteNodeSnapshot,
    lang: crate::model::Language,
    node_name: &str,
    net_id: &str,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    if snap.forbidden {
        return div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.warning)
            .child(t(lang, TextKey::MeshRemoteDenied));
    }
    if let Some(err) = &snap.error {
        return div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.danger)
            .child(err.clone());
    }

    let mut box_el = v_flex().w_full().gap(px(4.0));
    if let Some(st) = &snap.status {
        let mode_text = if st.mode.is_empty() { "-" } else { &st.mode };
        let fallback_sel = snap
            .groups
            .first()
            .or_else(|| st.groups.first())
            .map(|g| g.now.as_str())
            .filter(|s| !s.is_empty());
        let sel_text = if st.selected_default.is_empty() {
            fallback_sel.unwrap_or("-")
        } else {
            st.selected_default.as_str()
        };
        box_el = box_el
            .child(inspector_kv_row(
                t(lang, TextKey::MeshRemoteModeLabel),
                mode_text,
                false,
                cx,
            ))
            .child(inspector_kv_row(
                t(lang, TextKey::MeshRemoteDefaultExitLabel),
                sel_text,
                false,
                cx,
            ))
            .child(inspector_kv_row(
                t(lang, TextKey::MeshRemoteActiveConnsLabel),
                &snap.active_connections.to_string(),
                true,
                cx,
            ));
        if !st.version.is_empty() {
            box_el = box_el.child(inspector_kv_row(
                t(lang, TextKey::MeshRemoteVersionLabel),
                &st.version,
                true,
                cx,
            ));
        }
    } else if let Some(srv) = &snap.server_summary {
        box_el = box_el
            .child(inspector_kv_row(
                t(lang, TextKey::MeshRemoteServerUsersLabel),
                &srv.users_count.to_string(),
                true,
                cx,
            ))
            .child(inspector_kv_row(
                t(lang, TextKey::MeshRemoteServerFlowsLabel),
                &srv.flows_count.to_string(),
                true,
                cx,
            ));
    }

    render_remote_group_rows(box_el, &snap.groups, node_name, net_id, cx)
}

fn render_remote_group_rows(
    mut box_el: Div,
    groups: &[GroupInfo],
    node_name: &str,
    net_id: &str,
    cx: &mut Context<TsubasaXAppView>,
) -> Div {
    let pal = theme::palette(cx);
    for (idx, group) in groups.iter().take(4).enumerate() {
        if group.all.is_empty() {
            continue;
        }
        let g_clone = group.clone();
        let n_click = node_name.to_string();
        let net_click = net_id.to_string();
        let current = if group.now.is_empty() {
            "-"
        } else {
            &group.now
        };
        box_el = box_el.child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .gap_2()
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .truncate()
                        .child(format!("{} · {current}", group.tag)),
                )
                .child(
                    Button::new(SharedString::from(format!("mesh-remote-sw-{idx}")))
                        .ghost()
                        .xsmall()
                        .label("切换")
                        .on_click(cx.listener(move |this, _, window, cx| {
                            this.open_mesh_remote_switch_dialog(
                                n_click.clone(),
                                net_click.clone(),
                                &g_clone,
                                window,
                                cx,
                            );
                        })),
                ),
        );
    }
    box_el
}

fn inspector_kv_row(label: &str, value: &str, mono: bool, cx: &App) -> Div {
    let pal = theme::palette(cx);
    let mut val_el = div()
        .text_size(text_size(TextRole::Caption))
        .text_color(pal.text_primary)
        .child(value.to_string());
    if mono {
        val_el = val_el.font(theme::mono_font(cx));
    }
    v_flex()
        .w_full()
        .gap(px(2.0))
        .child(
            div()
                .text_size(text_size(TextRole::Micro))
                .text_color(pal.text_tertiary)
                .child(label.to_string()),
        )
        .child(val_el)
}

fn peer_presence_color(presence: &MeshPeerPresence, pal: &theme::Palette) -> gpui_kit::Hsla {
    match presence {
        MeshPeerPresence::SelfNode | MeshPeerPresence::Online { via: None, .. } => pal.connected,
        MeshPeerPresence::AwaitingHandshake | MeshPeerPresence::Online { via: Some(_), .. } => {
            pal.warning
        }
        MeshPeerPresence::Offline => pal.text_tertiary,
    }
}

fn human_role_summary(node: &MeshPeerNode, is_self: bool) -> String {
    if node.guest {
        return "临时访客".to_string();
    }
    let mut parts = Vec::new();
    if is_self {
        parts.push("本机");
    }
    if node.can.contains("admit") {
        parts.push("可邀请管理");
    }
    if node.can.contains("exit") {
        parts.push("可作出口");
    }
    if node.can.contains("relay") {
        parts.push("可辅助中转");
    }
    if parts.is_empty() {
        "常规成员".to_string()
    } else {
        parts.join("、")
    }
}

fn eligible_relay_peers(network: &MeshNetworkView, target: &MeshPeerNode) -> Vec<String> {
    network
        .active_nodes()
        .filter(|n| {
            n.id != network.self_id
                && n.id != target.id
                && !n.name.is_empty()
                && n.name != target.name
                && !n.guest
                && n.can_has_token("relay")
        })
        .map(|n| n.name.clone())
        .collect()
}

fn format_thing_label(item: &MeshServiceThing) -> String {
    if !item.title.is_empty() {
        item.title.clone()
    } else if !item.program.is_empty() && !item.speaks.is_empty() {
        format!("{} ({})", item.program, item.speaks)
    } else if !item.program.is_empty() {
        item.program.clone()
    } else if !item.speaks.is_empty() {
        item.speaks.clone()
    } else {
        "监听服务".to_string()
    }
}

impl TsubasaXAppView {
    pub fn open_mesh_add_exit_dialog(
        &self,
        exit_node: &str,
        relay_peers: Vec<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let exit_owned = exit_node.to_string();
        let mut route_entries: Vec<(String, String)> = Vec::with_capacity(relay_peers.len() + 1);
        route_entries.push(("直连（默认）".to_string(), String::new()));
        for peer in relay_peers {
            route_entries.push((format!("经 {peer} 中转"), peer));
        }
        let route_labels: Vec<SharedString> = route_entries
            .iter()
            .map(|(label, _)| SharedString::from(label.clone()))
            .collect();
        let route_select =
            cx.new(|cx| SelectState::new(route_labels, Some(IndexPath::new(0)), window, cx));
        let ctrl = self.controller.clone();
        let route_entries_rc = Rc::new(route_entries);

        window.open_dialog(cx, move |dialog, _window, _cx| {
            let sel_ok = route_select.clone();
            let entries_ok = Rc::clone(&route_entries_rc);
            let exit_ok = exit_owned.clone();
            let ctrl_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |_, cx| {
                let selected_label = sel_ok
                    .read(cx)
                    .selected_value()
                    .map_or("直连（默认）", SharedString::as_ref);
                let via_node = entries_ok
                    .iter()
                    .find(|(label, _)| label == selected_label)
                    .map_or_else(String::new, |(_, via)| via.clone());
                let tag = if via_node.is_empty() {
                    format!("组网出口 · {exit_ok}")
                } else {
                    format!("组网出口 · {via_node}>{exit_ok}")
                };
                ctrl_ok.send(UiCommand::AddMeshExit {
                    tag,
                    exit_node: exit_ok.clone(),
                    via_node,
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(420.0))
                .title(format!("添加出口「{exit_owned}.internal」"))
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("出口路径").text_xs())
                        .child(Select::new(&route_select).small()),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "添加出口", on_confirm))
        });
    }

    pub fn open_mesh_create_dialog(&self, window: &mut Window, cx: &mut Context<Self>) {
        let lang = self.snapshot.config.settings.language;
        let default_name = default_windows_mesh_node_name();
        let name_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("例如 home-pc")
                .default_value(default_name)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                name_in.focus_handle(cx).focus(window, cx);
            }
            let pal = theme::palette(cx);
            let current_raw = name_in.read(cx).value().to_string();
            let current_trimmed = current_raw.trim();
            let validation_hint = validate_mesh_node_name(current_trimmed).err().map(|err| {
                render_mesh_name_validation_notice(
                    "mesh-create-apply-suggestion",
                    current_trimmed,
                    err,
                    &name_in,
                    lang,
                    &pal,
                )
            });

            let n_ok = name_in.clone();
            let ctrl_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let name = n_ok.read(cx).value().trim().to_string();
                if let Err(err) = validate_mesh_node_name(&name) {
                    let msg = format_mesh_node_name_error(&name, err, lang);
                    window.push_notification(Notification::error(msg), cx);
                    return false;
                }
                ctrl_ok.send(UiCommand::MeshCreate { name });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(440.0))
                .title("创建私有设备网络")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("本机名称（将作为 <名称>.internal 访问）").text_xs())
                        .child(Input::new(&name_in).small())
                        .child(
                            div()
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_secondary)
                                .child(t(lang, TextKey::MeshNodeNameRuleHint)),
                        )
                        .children(validation_hint),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "创建", on_confirm))
        });
    }

    pub fn open_mesh_join_dialog(&self, window: &mut Window, cx: &mut Context<Self>) {
        let lang = self.snapshot.config.settings.language;
        let default_name = default_windows_mesh_node_name();
        let line_in = cx.new(|cx| {
            InputState::new(window, cx).placeholder("粘贴 tsubasa-join:... 或 tsubasa-share:...")
        });
        let name_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("例如 home-pc")
                .default_value(default_name)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                line_in.focus_handle(cx).focus(window, cx);
            }
            let pal = theme::palette(cx);
            let current_raw = name_in.read(cx).value().to_string();
            let current_trimmed = current_raw.trim();
            let validation_hint = (!current_trimmed.is_empty())
                .then(|| validate_mesh_node_name(current_trimmed).err())
                .flatten()
                .map(|err| {
                    render_mesh_name_validation_notice(
                        "mesh-join-apply-suggestion",
                        current_trimmed,
                        err,
                        &name_in,
                        lang,
                        &pal,
                    )
                });

            let l_ok = line_in.clone();
            let n_ok = name_in.clone();
            let ctrl_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let line = l_ok.read(cx).value().trim().to_string();
                if line.is_empty() {
                    window.push_notification(Notification::error("请粘贴邀请码或分享链接"), cx);
                    return false;
                }
                let raw_name = n_ok.read(cx).value().trim().to_string();
                let name = if raw_name.is_empty() {
                    default_windows_mesh_node_name()
                } else {
                    if let Err(err) = validate_mesh_node_name(&raw_name) {
                        let msg = format_mesh_node_name_error(&raw_name, err, lang);
                        window.push_notification(Notification::error(msg), cx);
                        return false;
                    }
                    raw_name
                };
                ctrl_ok.send(UiCommand::MeshJoin { line, name });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(460.0))
                .title("加入网络或接收临时分享")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("邀请码或临时分享链接").text_xs())
                        .child(Input::new(&line_in).small())
                        .child(Label::new("本机名称（留空自动使用默认设备名）").text_xs())
                        .child(Input::new(&name_in).small())
                        .child(
                            div()
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_secondary)
                                .child(t(lang, TextKey::MeshNodeNameRuleHint)),
                        )
                        .children(validation_hint),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "加入", on_confirm))
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_mesh_invite_dialog(
        &self,
        default_server_role: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let lang = self.snapshot.config.settings.language;
        let can_manage = self
            .snapshot
            .mesh_status
            .primary
            .as_ref()
            .is_some_and(MeshNetworkView::effective_can_manage);
        let initial_role = if default_server_role { "server" } else { "own" };
        let role_state = cx.new(|_| initial_role.to_string());
        let adv_open = cx.new(|_| !can_manage);
        let owner_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("若本机非管理员，请粘贴所有者根密钥（可选）")
                .masked(true)
        });
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, _window, cx| {
            let role_val = role_state.read(cx).clone();
            let role_idx = usize::from(role_val == "server");
            let show_owner_input = *adv_open.read(cx);
            let role_tab = role_state.clone();
            let adv_toggle = adv_open.clone();
            let r_ok = role_state.clone();
            let o_ok = owner_in.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |_, cx| {
                ctrl_ok.send(UiCommand::MeshInvite {
                    role: r_ok.read(cx).clone(),
                    owner_key: o_ok.read(cx).value().trim().to_string(),
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);

            let owner_section = if can_manage {
                let mut container = v_flex().gap_1().child(
                    Button::new("mesh-invite-toggle-adv")
                        .ghost()
                        .xsmall()
                        .icon(if show_owner_input {
                            LucideIcon::ChevronDown
                        } else {
                            LucideIcon::ChevronRight
                        })
                        .label(t(lang, TextKey::MeshInviteAdvancedToggle))
                        .on_click(move |_, window, cx| {
                            adv_toggle.update(cx, |open, cx| {
                                *open = !*open;
                                cx.notify();
                            });
                            window.refresh();
                        }),
                );
                if show_owner_input {
                    container = container.child(Input::new(&owner_in).small());
                }
                container
            } else {
                v_flex()
                    .gap_1()
                    .child(Label::new("所有者根密钥（本机非管理员时必填）").text_xs())
                    .child(Input::new(&owner_in).small())
            };

            dialog
                .w(px(440.0))
                .title(t(lang, TextKey::MeshAddDeviceButton))
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .child(Label::new("设备角色").text_xs())
                                .child(
                                    TabBar::new("mesh-invite-role")
                                        .segmented()
                                        .small()
                                        .selected_index(role_idx)
                                        .on_click(move |idx: &usize, window, cx| {
                                            let next = if *idx == 1 { "server" } else { "own" };
                                            role_tab.update(cx, |v, cx| {
                                                *v = next.to_string();
                                                cx.notify();
                                            });
                                            window.refresh();
                                        })
                                        .child(Tab::new().label("个人设备"))
                                        .child(Tab::new().label("服务器节点（VPS / 中转）")),
                                ),
                        )
                        .child(owner_section),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "生成邀请码", on_confirm))
        });
    }

    pub fn open_mesh_share_dialog(
        &self,
        node_name: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let default_target = format!("{node_name}:*");
        let target_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("例如 nas:8096 或 tokyo:*（多个用逗号分隔）")
                .default_value(default_target)
        });
        let owner_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("所有者根密钥（可选）")
                .masked(true)
        });
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, _window, _cx| {
            let t_ok = target_in.clone();
            let o_ok = owner_in.clone();
            let ctrl_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let targets: Vec<String> = t_ok
                    .read(cx)
                    .value()
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .collect();
                if targets.is_empty() {
                    window.push_notification(Notification::error("请输入至少一个分享目标"), cx);
                    return false;
                }
                ctrl_ok.send(UiCommand::MeshShare {
                    targets,
                    owner_key: o_ok.read(cx).value().trim().to_string(),
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(450.0))
                .title("生成 24 小时临时分享")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("分享目标（设备名:端口 或 设备名:* 作为出口）").text_xs())
                        .child(Input::new(&target_in).small())
                        .child(Label::new("所有者根密钥（按需填写）").text_xs())
                        .child(Input::new(&owner_in).small()),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "生成分享链接", on_confirm))
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_mesh_change_dialog(
        &self,
        node: &MeshPeerNode,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let lang = self.snapshot.config.settings.language;
        let who = node.name.clone();
        let name_in = cx.new(|cx| InputState::new(window, cx).default_value(node.name.clone()));
        let behind_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("逗号分隔网段，例如 192.168.1.0/24")
                .default_value(node.behind.join(", "))
        });
        let can_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("留空保持不变，或输入 own / server")
                .default_value(String::new())
        });
        let owner_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("所有者根密钥（可选）")
                .masked(true)
        });
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let current_raw = name_in.read(cx).value().to_string();
            let current_trimmed = current_raw.trim();
            let validation_hint = (!current_trimmed.is_empty())
                .then(|| validate_mesh_node_name(current_trimmed).err())
                .flatten()
                .map(|err| {
                    render_mesh_name_validation_notice(
                        "mesh-change-apply-suggestion",
                        current_trimmed,
                        err,
                        &name_in,
                        lang,
                        &pal,
                    )
                });

            let who_ok = who.clone();
            let n_ok = name_in.clone();
            let b_ok = behind_in.clone();
            let c_ok = can_in.clone();
            let o_ok = owner_in.clone();
            let ctrl_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let name = n_ok.read(cx).value().trim().to_string();
                if !name.is_empty()
                    && let Err(err) = validate_mesh_node_name(&name)
                {
                    let msg = format_mesh_node_name_error(&name, err, lang);
                    window.push_notification(Notification::error(msg), cx);
                    return false;
                }
                let behind: Vec<String> = b_ok
                    .read(cx)
                    .value()
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .collect();
                ctrl_ok.send(UiCommand::MeshChange {
                    who: who_ok.clone(),
                    name,
                    can: c_ok.read(cx).value().trim().to_string(),
                    behind,
                    owner_key: o_ok.read(cx).value().trim().to_string(),
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(450.0))
                .title(format!("编辑设备「{who}」"))
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("设备名称").text_xs())
                        .child(Input::new(&name_in).small())
                        .child(
                            div()
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_secondary)
                                .child(t(lang, TextKey::MeshNodeNameRuleHint)),
                        )
                        .children(validation_hint)
                        .child(Label::new("后方子网（逗号分隔 CIDR）").text_xs())
                        .child(Input::new(&behind_in).small())
                        .child(Label::new("角色预设（留空保持不变）").text_xs())
                        .child(Input::new(&can_in).small())
                        .child(Label::new("所有者根密钥（按需填写）").text_xs())
                        .child(Input::new(&owner_in).small()),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    pub fn open_mesh_revoke_dialog(&self, who: &str, window: &mut Window, cx: &mut Context<Self>) {
        let who_owned = who.to_string();
        let owner_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("所有者根密钥（若本机非管理员则必填）")
                .masked(true)
        });
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, _window, _cx| {
            let who_ok = who_owned.clone();
            let o_ok = owner_in.clone();
            let ctrl_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |_, cx| {
                ctrl_ok.send(UiCommand::MeshRevoke {
                    who: who_ok.clone(),
                    owner_key: o_ok.read(cx).value().trim().to_string(),
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(440.0))
                .title(format!("吊销设备「{who_owned}」？"))
                .child(
                    v_flex()
                        .gap_2()
                        .child(
                            Label::new("吊销后将立即切断该设备的全部活跃连接，且无法撤销。")
                                .text_xs(),
                        )
                        .child(Input::new(&owner_in).small()),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "确认吊销", on_confirm))
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_mesh_owner_key_dialog(
        &self,
        node_name: String,
        owner_key: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let lang = self.snapshot.config.settings.language;
        let key_copy = owner_key.clone();
        let ctrl_clear = self.controller.clone();
        let entity = cx.entity().downgrade();
        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let k_copy = key_copy.clone();
            let c_ok = ctrl_clear.clone();
            let c_cancel_key = ctrl_clear.clone();
            let c_cancel_btn = ctrl_clear.clone();
            let c_add_btn = ctrl_clear.clone();
            let entity_add = entity.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |_, _| {
                c_ok.send(UiCommand::ClearMeshOneTimeSecret);
                true
            });
            let on_key = Rc::clone(&on_confirm);
            let footer = DialogFooter::new()
                .child(Button::new("dialog-cancel").label("完成").on_click(
                    move |_, window, cx| {
                        c_cancel_btn.send(UiCommand::ClearMeshOneTimeSecret);
                        window.close_dialog(cx);
                    },
                ))
                .child(
                    Button::new("mesh-owner-key-add-device")
                        .primary()
                        .icon(LucideIcon::Plus)
                        .label(t(lang, TextKey::MeshOwnerKeySaveAndAddDevice))
                        .on_click(move |_, window, cx| {
                            c_add_btn.send(UiCommand::ClearMeshOneTimeSecret);
                            window.close_dialog(cx);
                            if let Some(view) = entity_add.upgrade() {
                                view.update(cx, |this, cx| {
                                    this.open_mesh_invite_dialog(false, window, cx);
                                });
                            }
                        }),
                );
            dialog
                .w(px(500.0))
                .title("请立即离线保存所有者根密钥")
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            div()
                                .text_size(text_size(TextRole::Body))
                                .text_color(pal.text_secondary)
                                .child(format!(
                                    "网络已创建（本机：{node_name}.internal）。此根密钥仅显示一次且永不写入本地磁盘，请妥善离线备份。"
                                )),
                        )
                        .child(
                            div()
                                .w_full()
                                .p(px(10.0))
                                .rounded(px(8.0))
                                .bg(pal.inset_fill)
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_primary)
                                .child(owner_key.clone()),
                        )
                        .child(
                            Button::new("mesh-copy-owner-key")
                                .outline()
                                .small()
                                .icon(LucideIcon::Copy)
                                .label("复制所有者根密钥")
                                .on_click(move |_, window, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        k_copy.clone(),
                                    ));
                                    window.push_notification(
                                        Notification::success("已复制所有者根密钥"),
                                        cx,
                                    );
                                }),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_cancel(move |_, _, _| {
                            c_cancel_key.send(UiCommand::ClearMeshOneTimeSecret);
                            true
                        })
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(footer)
        });
    }

    pub fn open_mesh_remote_switch_dialog(
        &self,
        node_name: String,
        network: String,
        group: &GroupInfo,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let initial_idx = group.all.iter().position(|m| m == &group.now).unwrap_or(0);
        let labels: Vec<SharedString> = group
            .all
            .iter()
            .map(|m| SharedString::from(m.clone()))
            .collect();
        let target_select =
            cx.new(|cx| SelectState::new(labels, Some(IndexPath::new(initial_idx)), window, cx));
        let ctrl = self.controller.clone();
        let group_tag = group.tag.clone();

        window.open_dialog(cx, move |dialog, _window, _cx| {
            let sel_ok = target_select.clone();
            let ctrl_ok = ctrl.clone();
            let node_ok = node_name.clone();
            let net_ok = network.clone();
            let group_ok = group_tag.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |_, cx| {
                let Some(target) = sel_ok.read(cx).selected_value().map(ToString::to_string) else {
                    return false;
                };
                ctrl_ok.send(UiCommand::MeshRemoteSwitchOutbound {
                    node_name: node_ok.clone(),
                    network: Some(net_ok.clone()),
                    group: group_ok.clone(),
                    target,
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(420.0))
                .title(format!("远端切换「{node_name}」· {group_tag}"))
                .child(
                    v_flex()
                        .gap_2()
                        .child(
                            Label::new(
                                "切换带 60 秒失联自动回滚保护，如切换后无法连通将自动恢复原出口。",
                            )
                            .text_xs(),
                        )
                        .child(Select::new(&target_select).small()),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "确认切换", on_confirm))
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_mesh_share_line_dialog(
        &self,
        title: String,
        line: String,
        is_server_invite: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let lang = self.snapshot.config.settings.language;
        let qr_image = generate_qr_png(&line, 8)
            .ok()
            .map(|bytes| Arc::new(GpuiImage::from_bytes(GpuiImageFormat::Png, bytes)));
        let line_copy = line.clone();
        let server_guidance =
            is_server_invite.then(|| format_mesh_server_invite_guidance(&line, lang));
        let ctrl_clear = self.controller.clone();

        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let l_copy = line_copy.clone();
            let c_ok = ctrl_clear.clone();
            let c_cancel_key = ctrl_clear.clone();
            let c_cancel_btn = ctrl_clear.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |_, _| {
                c_ok.send(UiCommand::ClearMeshOneTimeSecret);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            let mut body = v_flex().w_full().items_center().gap_3();
            if let Some(image) = qr_image.clone() {
                body = body.child(
                    div()
                        .p(px(10.0))
                        .rounded(px(10.0))
                        .bg(gpui_kit::white())
                        .child(img(image).size(px(196.0))),
                );
            }
            body = body
                .child(
                    div()
                        .w_full()
                        .p(px(10.0))
                        .rounded(px(8.0))
                        .bg(pal.inset_fill)
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .child(line.clone()),
                )
                .child(
                    Button::new("mesh-copy-share-line")
                        .outline()
                        .small()
                        .icon(LucideIcon::Copy)
                        .label("复制链接")
                        .on_click(move |_, window, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(l_copy.clone()));
                            window.push_notification(Notification::success("已复制分享链接"), cx);
                        }),
                );

            if let Some(guidance) = server_guidance.clone() {
                let g_copy = guidance.clone();
                body = body.child(
                    v_flex()
                        .w_full()
                        .gap_2()
                        .p(px(10.0))
                        .rounded(px(8.0))
                        .bg(pal.subtle_fill)
                        .border_1()
                        .border_color(pal.separator)
                        .child(
                            div()
                                .text_size(text_size(TextRole::Caption))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(pal.text_primary)
                                .child(t(lang, TextKey::MeshServerGuidanceTitle)),
                        )
                        .child(
                            div()
                                .w_full()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Micro))
                                .text_color(pal.text_secondary)
                                .child(guidance),
                        )
                        .child(
                            Button::new("mesh-copy-server-guidance")
                                .outline()
                                .xsmall()
                                .icon(LucideIcon::Copy)
                                .label(t(lang, TextKey::MeshServerGuidanceCopy))
                                .on_click(move |_, window, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        g_copy.clone(),
                                    ));
                                    window.push_notification(
                                        Notification::success("已复制服务器接入指引"),
                                        cx,
                                    );
                                }),
                        ),
                );
            }

            dialog
                .w(px(480.0))
                .title(title.clone())
                .child(body)
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_cancel(move |_, _, _| {
                            c_cancel_key.send(UiCommand::ClearMeshOneTimeSecret);
                            true
                        })
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer_with_cancel(
                    "关闭",
                    "完成",
                    false,
                    Some(Rc::new(move |_, _| {
                        c_cancel_btn.send(UiCommand::ClearMeshOneTimeSecret);
                    })),
                    on_confirm,
                ))
        });
    }
}

fn render_mesh_name_validation_notice(
    apply_btn_id: &'static str,
    raw: &str,
    err: crate::presentation::MeshNodeNameError,
    input: &gpui_kit::Entity<InputState>,
    lang: Language,
    pal: &theme::Palette,
) -> Div {
    let message = format_mesh_node_name_error(raw, err, lang);
    let suggestion = normalize_mesh_node_name(raw, "windows");
    let show_apply = !suggestion.is_empty() && suggestion != raw;
    let input_apply = input.clone();
    let suggestion_apply = suggestion.clone();

    let mut box_el = v_flex()
        .w_full()
        .gap(px(4.0))
        .px(px(10.0))
        .py(px(6.0))
        .rounded(px(6.0))
        .bg(pal.danger.opacity(0.08))
        .border_1()
        .border_color(pal.danger.opacity(0.28))
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.danger)
                .child(message),
        );
    if show_apply {
        box_el = box_el.child(
            h_flex().w_full().justify_start().child(
                Button::new(apply_btn_id)
                    .outline()
                    .xsmall()
                    .label(format!(
                        "{}: {suggestion}",
                        t(lang, TextKey::MeshNodeNameApplySuggestion)
                    ))
                    .on_click(move |_, window, cx| {
                        let next = suggestion_apply.clone();
                        input_apply.update(cx, |state, cx| {
                            state.set_value(next, window, cx);
                        });
                    }),
            ),
        );
    }
    box_el
}
