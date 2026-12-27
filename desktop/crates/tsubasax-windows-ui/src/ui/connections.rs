use std::cmp::Ordering;
use std::collections::HashMap;
use std::time::Duration;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonCustomVariant, ButtonVariants as _};
use gpui_kit::component::input::Input;
use gpui_kit::component::menu::{ContextMenuExt as _, DropdownMenu as _, PopupMenu, PopupMenuItem};
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    Disableable as _, Icon, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    AnyElement, App, ClipboardItem, Context, FontWeight, InteractiveElement as _, IntoElement,
    ParentElement as _, SharedString, StatefulInteractiveElement as _, Styled as _, Window, div,
    prelude::FluentBuilder as _, px,
};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

use crate::connections_group::{ConnectionProcessGroup, aggregate_connections_by_process};
use crate::control_api::ActiveConnection;
use crate::i18n::{TextKey, t};
use crate::model::{GROUP_DEFAULT, GROUP_DIRECT_CN, OUTBOUND_DIRECT, RuleMatcherKind, UserRule};
use crate::presentation::{
    format_elapsed_short, format_si_bytes, format_si_rate, normalize_logical_node_tag,
};
use crate::runtime::{AppController, RuntimeSnapshot, UiCommand};
use crate::ui::components::{empty_state, grouped_card, status_dot};
use crate::ui::theme::{self, TextRole, text_size};
use crate::ui::{ConnectionScope, ConnectionSortColumn, ConnectionViewMode, TsubasaXAppView};

pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let scope_idx = match view.connection_scope {
        ConnectionScope::All => 0,
        ConnectionScope::Proxied => 1,
        ConnectionScope::Direct => 2,
    };
    let mode_idx = match view.connection_view_mode {
        ConnectionViewMode::Detail => 0,
        ConnectionViewMode::ByProcess => 1,
    };

    let inspector_btn = Button::new("conns-toggle-inspector")
        .with_size(Size::Small)
        .icon(LucideIcon::PanelRight)
        .tooltip("切换连接详情检查器")
        .accessibility_label("切换连接详情检查器")
        .on_click(cx.listener(|this, _, _, cx| {
            this.inspector_open = !this.inspector_open;
            cx.notify();
        }));
    let inspector_btn = if view.inspector_open {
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

    h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("conns-view-mode-tabs")
                .segmented()
                .small()
                .selected_index(mode_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    this.connection_view_mode = if *idx == 1 {
                        ConnectionViewMode::ByProcess
                    } else {
                        ConnectionViewMode::Detail
                    };
                    this.connection_hover_freeze.unfreeze();
                    cx.notify();
                }))
                .child(Tab::new().label(t(lang, TextKey::ConnectionsViewDetail)))
                .child(Tab::new().label(t(lang, TextKey::ConnectionsViewByApp))),
        )
        .child(
            TabBar::new("conns-scope-tabs")
                .segmented()
                .small()
                .selected_index(scope_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    this.connection_scope = match *idx {
                        1 => ConnectionScope::Proxied,
                        2 => ConnectionScope::Direct,
                        _ => ConnectionScope::All,
                    };
                    cx.notify();
                }))
                .child(Tab::new().label(t(lang, TextKey::ConnectionsScopeAll)))
                .child(Tab::new().label(t(lang, TextKey::ConnectionsScopeProxied)))
                .child(Tab::new().label(t(lang, TextKey::ConnectionsScopeDirect))),
        )
        .child(
            div()
                .w(px(172.0))
                .child(Input::new(&view.conn_search_input).small()),
        )
        .child(
            Button::new("conns-close-all")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::CircleX)
                .tooltip("断开全部活跃连接 (Ctrl+Shift+X)")
                .accessibility_label("断开全部活跃连接")
                .disabled(!view.snapshot.proxy_running || view.snapshot.connections.is_empty())
                .on_click(cx.listener(|this, _, window, cx| {
                    this.request_disconnect_all(window, cx);
                })),
        )
        .child(inspector_btn)
        .into_any_element()
}

pub fn render_connections(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let compact = window.viewport_size().width < px(1020.0);
    let filter = view
        .conn_search_input
        .read(cx)
        .value()
        .trim()
        .to_ascii_lowercase();

    let mut rows: Vec<&ActiveConnection> = view
        .snapshot
        .connections
        .iter()
        .filter(|conn| match view.connection_scope {
            ConnectionScope::All => true,
            ConnectionScope::Proxied => !is_direct_connection(conn),
            ConnectionScope::Direct => is_direct_connection(conn),
        })
        .filter(|conn| {
            filter.is_empty()
                || conn.display_target().to_ascii_lowercase().contains(&filter)
                || display_process_clean(conn)
                    .to_ascii_lowercase()
                    .contains(&filter)
                || conn.display_rule().to_ascii_lowercase().contains(&filter)
                || primary_outbound(conn)
                    .to_ascii_lowercase()
                    .contains(&filter)
                || display_chain_compact(conn)
                    .to_ascii_lowercase()
                    .contains(&filter)
        })
        .collect();

    let (sort_col, sort_asc) = view.connection_sort;
    rows.sort_by(|a, b| compare_connections(a, b, sort_col, sort_asc));

    let is_by_process = view.connection_view_mode == ConnectionViewMode::ByProcess;
    let (live_ids, live_group_keys, display_rows, display_groups) = if is_by_process {
        let live_groups = aggregate_connections_by_process(
            &rows,
            &view.snapshot.connection_prev_bytes,
            view.snapshot.connection_poll_elapsed_ms,
        );
        let group_keys: Vec<String> = live_groups.iter().map(|g| g.process_key.clone()).collect();
        let display_groups = view.connection_hover_freeze.apply_to_groups(live_groups);
        (Vec::new(), group_keys, rows, display_groups)
    } else {
        let ids: Vec<String> = rows.iter().map(|c| c.id.clone()).collect();
        let display_rows = view.connection_hover_freeze.apply_to_connections(&rows);
        (ids, Vec::new(), display_rows, Vec::new())
    };

    let selected_conn = view
        .selected_connection
        .as_deref()
        .and_then(|id| view.snapshot.connections.iter().find(|c| c.id == id));

    let table_pane = render_table_pane(
        view,
        &display_rows,
        &display_groups,
        live_ids,
        live_group_keys,
        &filter,
        compact,
        cx,
    );
    let inspector_pane = view
        .inspector_open
        .then(|| render_inspector_pane(view, selected_conn, compact, cx));

    grouped_card(cx).h_full().min_h_0().child(
        div()
            .flex()
            .flex_row()
            .w_full()
            .flex_1()
            .min_h_0()
            .child(table_pane)
            .children(inspector_pane),
    )
}

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
fn render_table_pane(
    view: &TsubasaXAppView,
    rows: &[&ActiveConnection],
    groups: &[ConnectionProcessGroup],
    live_ids: Vec<String>,
    live_group_keys: Vec<String>,
    filter: &str,
    compact: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let (sort_col, sort_asc) = view.connection_sort;
    let is_by_process = view.connection_view_mode == ConnectionViewMode::ByProcess;
    let is_frozen = view.connection_hover_freeze.is_frozen();
    let (w_app, w_out, w_dl) = if compact {
        (70.0, 96.0, 62.0)
    } else {
        (88.0, 132.0, 76.0)
    };

    let header = if is_by_process {
        h_flex()
            .w_full()
            .h(px(30.0))
            .flex_shrink_0()
            .px(px(14.0))
            .gap(px(8.0))
            .items_center()
            .border_b_1()
            .border_color(pal.separator)
            .text_size(text_size(TextRole::Caption))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(pal.text_secondary)
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(t(lang, TextKey::ConnectionsColAppCount)),
            )
            .child(
                div()
                    .w(px(w_out))
                    .flex_shrink_0()
                    .child(t(lang, TextKey::ConnectionsColPrimaryOutbound)),
            )
            .child(
                div()
                    .w(px(110.0))
                    .flex_shrink_0()
                    .text_right()
                    .child(t(lang, TextKey::ConnectionsColTrafficRate)),
            )
            .child(
                div()
                    .w(px(58.0))
                    .flex_shrink_0()
                    .text_right()
                    .child(t(lang, TextKey::ConnectionsColAction)),
            )
    } else {
        h_flex()
            .w_full()
            .h(px(30.0))
            .flex_shrink_0()
            .px(px(14.0))
            .gap(px(8.0))
            .items_center()
            .border_b_1()
            .border_color(pal.separator)
            .child(render_sort_header(
                "conn-sort-process",
                t(lang, TextKey::ConnectionsColApp),
                ConnectionSortColumn::Process,
                sort_col,
                sort_asc,
                false,
                Some(w_app),
                cx,
            ))
            .child(render_sort_header(
                "conn-sort-target",
                t(lang, TextKey::ConnectionsColTarget),
                ConnectionSortColumn::Target,
                sort_col,
                sort_asc,
                false,
                None,
                cx,
            ))
            .child(render_sort_header(
                "conn-sort-outbound",
                t(lang, TextKey::ConnectionsColOutbound),
                ConnectionSortColumn::Outbound,
                sort_col,
                sort_asc,
                false,
                Some(w_out),
                cx,
            ))
            .child(render_sort_header(
                "conn-sort-download",
                t(lang, TextKey::ConnectionsColDownload),
                ConnectionSortColumn::Download,
                sort_col,
                sort_asc,
                true,
                Some(w_dl),
                cx,
            ))
    };

    let freeze_banner = is_frozen.then(|| {
        h_flex()
            .w_full()
            .h(px(24.0))
            .flex_shrink_0()
            .px(px(14.0))
            .gap(px(6.0))
            .items_center()
            .bg(pal.subtle_fill)
            .border_b_1()
            .border_color(pal.separator)
            .child(
                div()
                    .text_size(text_size(TextRole::Micro))
                    .text_color(pal.text_secondary)
                    .child(t(lang, TextKey::ConnectionsSortPausedHint)),
            )
    });

    let body = if !view.snapshot.proxy_running {
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .items_center()
            .justify_center()
            .child(empty_state(
                LucideIcon::Waypoints,
                t(lang, TextKey::ConnectionsEmptyStoppedTitle),
                t(lang, TextKey::ConnectionsEmptyStoppedDesc),
                cx,
            ))
            .into_any_element()
    } else if rows.is_empty() {
        let detail = if filter.is_empty() && view.connection_scope == ConnectionScope::All {
            t(lang, TextKey::ConnectionsEmptyActiveDesc)
        } else {
            t(lang, TextKey::ConnectionsEmptyFilteredDesc)
        };
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .items_center()
            .justify_center()
            .child(empty_state(
                LucideIcon::Waypoints,
                t(lang, TextKey::ConnectionsEmptyActiveTitle),
                detail,
                cx,
            ))
            .into_any_element()
    } else {
        let mut list = v_flex().w_full();
        if is_by_process {
            let has_expanded = groups
                .iter()
                .any(|g| view.expanded_process_groups.contains(&g.process_key));
            let rows_by_id: HashMap<&str, &ActiveConnection> = if has_expanded {
                rows.iter().map(|&c| (c.id.as_str(), c)).collect()
            } else {
                HashMap::new()
            };
            for (idx, group) in groups.iter().enumerate() {
                let expanded = view.expanded_process_groups.contains(&group.process_key);
                list = list.child(render_process_group_row(
                    view,
                    group,
                    &rows_by_id,
                    expanded,
                    idx % 2 == 1,
                    (w_app, w_out, w_dl),
                    cx,
                ));
            }
        } else {
            for (row_idx, conn) in rows.iter().enumerate() {
                let selected = view.selected_connection.as_deref() == Some(conn.id.as_str());
                let odd = row_idx % 2 == 1;
                list = list.child(render_connection_row(
                    view,
                    conn,
                    selected,
                    odd,
                    (w_app, w_out, w_dl),
                    cx,
                ));
            }
        }
        div()
            .id("conns-table-scroll")
            .flex_1()
            .w_full()
            .min_h_0()
            .overflow_y_scrollbar()
            .on_hover(cx.listener(move |this, hovered: &bool, _, cx| {
                if *hovered {
                    if !this.connection_hover_freeze.is_frozen() {
                        this.connection_hover_freeze
                            .freeze(live_ids.clone(), live_group_keys.clone());
                        cx.notify();
                    }
                } else if this.connection_hover_freeze.is_frozen() {
                    this.connection_hover_freeze.unfreeze();
                    cx.notify();
                }
            }))
            .child(list)
            .into_any_element()
    };

    let (total_down, total_up) =
        if view.snapshot.download_total > 0 || view.snapshot.upload_total > 0 {
            (view.snapshot.download_total, view.snapshot.upload_total)
        } else {
            let down: u64 = view.snapshot.connections.iter().map(|c| c.download).sum();
            let up: u64 = view.snapshot.connections.iter().map(|c| c.upload).sum();
            (down, up)
        };

    let count_summary = if is_by_process {
        format!("{} 个应用 · {} 个活跃连接", groups.len(), rows.len())
    } else {
        format!("{} 个活跃连接", rows.len())
    };

    let footer = h_flex()
        .w_full()
        .h(px(30.0))
        .flex_shrink_0()
        .px(px(14.0))
        .justify_between()
        .items_center()
        .border_t_1()
        .border_color(pal.separator)
        .child(
            div()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(count_summary),
        )
        .child(
            div()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(format!(
                    "累计 ↓{}  ↑{}",
                    format_si_bytes(total_down),
                    format_si_bytes(total_up)
                )),
        );

    v_flex()
        .flex_1()
        .h_full()
        .min_w_0()
        .min_h_0()
        .child(header)
        .children(freeze_banner)
        .child(body)
        .child(footer)
}

#[allow(clippy::too_many_lines)]
fn render_process_group_row(
    view: &TsubasaXAppView,
    group: &ConnectionProcessGroup,
    rows_by_id: &HashMap<&str, &ActiveConnection>,
    expanded: bool,
    odd: bool,
    (w_app, w_out, w_dl): (f32, f32, f32),
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let key_toggle = group.process_key.clone();
    let proc_close = group.display_name.clone();
    let ids_close = group.connection_ids.clone();
    let row_id = SharedString::from(format!("conn-group-{}", group.process_key));
    let close_id = SharedString::from(format!("conn-group-close-{}", group.process_key));

    let speed_line = if group.download_bps > 0 || group.upload_bps > 0 {
        format!(
            "↓{} ↑{}",
            format_si_rate(group.download_bps),
            format_si_rate(group.upload_bps)
        )
    } else {
        format!(
            "↓{} ↑{}",
            format_si_bytes(group.download_bytes),
            format_si_bytes(group.upload_bytes)
        )
    };

    let summary_row = h_flex()
        .id(row_id)
        .w_full()
        .min_h(px(40.0))
        .px(px(14.0))
        .py(px(6.0))
        .gap(px(8.0))
        .items_center()
        .when(odd, |s| s.bg(pal.zebra))
        .hover(move |s| s.bg(pal.subtle_fill))
        .border_b_1()
        .border_color(pal.separator)
        .on_click(cx.listener(move |this, _, _, cx| {
            if !this.expanded_process_groups.remove(&key_toggle) {
                this.expanded_process_groups.insert(key_toggle.clone());
            }
            cx.notify();
        }))
        .child(
            h_flex()
                .flex_1()
                .min_w_0()
                .gap(px(6.0))
                .items_center()
                .child(
                    div().text_color(pal.text_tertiary).child(
                        Icon::new(if expanded {
                            LucideIcon::ChevronDown
                        } else {
                            LucideIcon::ChevronRight
                        })
                        .with_size(Size::XSmall),
                    ),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .truncate()
                        .child(group.display_name.clone()),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .flex_shrink_0()
                        .child(format!("{} 条连接", group.connection_count)),
                ),
        )
        .child(
            v_flex()
                .w(px(w_out))
                .flex_shrink_0()
                .min_w_0()
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .truncate()
                        .child(group.primary_outbound.clone()),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Micro))
                        .text_color(pal.text_tertiary)
                        .truncate()
                        .child(group.primary_rule.clone()),
                ),
        )
        .child(
            v_flex()
                .w(px(110.0))
                .flex_shrink_0()
                .items_end()
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .child(format_si_bytes(group.total_bytes)),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Micro))
                        .text_color(pal.text_tertiary)
                        .child(speed_line),
                ),
        )
        .child(
            div()
                .w(px(58.0))
                .flex_shrink_0()
                .flex()
                .justify_end()
                .child(
                    Button::new(close_id)
                        .ghost()
                        .xsmall()
                        .label(t(lang, TextKey::ActionDisconnect))
                        .tooltip("断开该应用全部活跃连接")
                        .on_click(cx.listener(move |this, _, _, _| {
                            this.controller.send(UiCommand::DisconnectConnectionsBatch {
                                process_name: proc_close.clone(),
                                ids: ids_close.clone(),
                            });
                        })),
                ),
        );

    let mut container = v_flex().w_full().child(summary_row);
    if expanded {
        let mut children_box = v_flex()
            .w_full()
            .pl(px(18.0))
            .border_b_1()
            .border_color(pal.separator);
        for (child_idx, cid) in group.connection_ids.iter().enumerate() {
            if let Some(&conn) = rows_by_id.get(cid.as_str()) {
                let selected = view.selected_connection.as_deref() == Some(conn.id.as_str());
                children_box = children_box.child(render_connection_row(
                    view,
                    conn,
                    selected,
                    child_idx % 2 == 1,
                    (w_app, w_out, w_dl),
                    cx,
                ));
            }
        }
        container = container.child(children_box);
    }
    container
}

#[allow(clippy::too_many_arguments)]
fn render_sort_header(
    id: &'static str,
    label: &'static str,
    column: ConnectionSortColumn,
    active_col: ConnectionSortColumn,
    ascending: bool,
    align_right: bool,
    width_px: Option<f32>,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let is_active = column == active_col;
    let tip = format!("按{label}排序");

    let mut cell = h_flex()
        .id(id)
        .h_full()
        .gap(px(3.0))
        .items_center()
        .when(align_right, gpui_kit::Styled::justify_end)
        .text_size(text_size(TextRole::Caption))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(if is_active {
            pal.text_primary
        } else {
            pal.text_secondary
        })
        .hover(move |s| s.text_color(pal.text_primary))
        .tooltip(move |window, cx| Tooltip::new(tip.clone()).build(window, cx))
        .on_click(cx.listener(move |this, _, _, cx| {
            let (cur_col, cur_asc) = this.connection_sort;
            if cur_col == column {
                this.connection_sort = (column, !cur_asc);
            } else {
                let default_asc = column != ConnectionSortColumn::Download;
                this.connection_sort = (column, default_asc);
            }
            cx.notify();
        }));

    if let Some(w) = width_px {
        cell = cell.w(px(w)).flex_shrink_0();
    } else {
        cell = cell.flex_1().min_w_0();
    }

    cell.child(label).when(is_active, |this| {
        this.child(
            div().text_color(pal.brand).child(
                Icon::new(if ascending {
                    LucideIcon::ChevronUp
                } else {
                    LucideIcon::ChevronDown
                })
                .with_size(Size::XSmall),
            ),
        )
    })
}

#[allow(clippy::too_many_lines)]
fn render_connection_row(
    view: &TsubasaXAppView,
    conn: &ActiveConnection,
    selected: bool,
    odd: bool,
    (w_app, w_out, w_dl): (f32, f32, f32),
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let proc_name = display_process_clean(conn);
    let initial = process_initial(proc_name);
    let target = conn.display_target();
    let target_tip = target.clone();
    let udp = is_udp(conn);
    let direct = is_direct_connection(conn);
    let chain = display_chain_compact(conn);
    let download_text = format_si_bytes(conn.download);

    let conn_id_click = conn.id.clone();
    let row_id = SharedString::from(format!("conn-row-{}", conn.id));

    let hover_bg = if selected {
        pal.selection
    } else {
        pal.subtle_fill
    };

    let ctrl_menu = view.controller.clone();
    let conn_id_menu = conn.id.clone();

    let row = h_flex()
        .id(row_id)
        .w_full()
        .h(px(34.0))
        .px(px(14.0))
        .gap(px(8.0))
        .items_center()
        .when(selected, |s| s.bg(pal.selection))
        .when(!selected && odd, |s| s.bg(pal.zebra))
        .hover(move |s| s.bg(hover_bg))
        .tooltip(move |window, cx| Tooltip::new(target_tip.clone()).build(window, cx))
        .on_click(cx.listener(move |this, _, _, cx| {
            this.selected_connection = Some(conn_id_click.clone());
            cx.notify();
        }))
        .child(
            h_flex()
                .w(px(w_app))
                .flex_shrink_0()
                .gap(px(6.0))
                .items_center()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .flex_shrink_0()
                        .size(px(19.0))
                        .rounded(px(4.5))
                        .bg(pal.subtle_fill)
                        .text_size(text_size(TextRole::Micro))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_secondary)
                        .child(initial),
                )
                .child(
                    div()
                        .min_w_0()
                        .flex_1()
                        .truncate()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child(proc_name.to_string()),
                ),
        )
        .child(
            h_flex()
                .flex_1()
                .min_w_0()
                .gap(px(5.0))
                .items_center()
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Body))
                        .text_color(pal.text_primary)
                        .child(target),
                )
                .when(udp, |this| {
                    this.child(
                        div()
                            .flex_shrink_0()
                            .px(px(4.0))
                            .py(px(1.0))
                            .rounded(px(4.0))
                            .bg(pal.subtle_fill)
                            .text_size(px(9.5))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(pal.text_tertiary)
                            .child("UDP"),
                    )
                }),
        )
        .child(
            h_flex()
                .w(px(w_out))
                .flex_shrink_0()
                .gap(px(5.0))
                .items_center()
                .child(div().flex_shrink_0().child(status_dot(
                    if direct { pal.text_tertiary } else { pal.brand },
                    5.5,
                    false,
                )))
                .child(
                    div()
                        .min_w_0()
                        .flex_1()
                        .truncate()
                        .text_size(text_size(TextRole::Label))
                        .text_color(if direct {
                            pal.text_secondary
                        } else {
                            pal.text_primary
                        })
                        .child(chain),
                ),
        )
        .child(
            div()
                .w(px(w_dl))
                .flex_shrink_0()
                .flex()
                .justify_end()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Label))
                .text_color(pal.text_secondary)
                .child(download_text),
        );

    row.context_menu(move |menu, _, _| {
        let snap = ctrl_menu.snapshot();
        if let Some(conn) = snap.connections.iter().find(|c| c.id == conn_id_menu) {
            build_connection_context_menu(menu, conn, &ctrl_menu)
        } else {
            menu
        }
    })
}

#[allow(clippy::too_many_lines)]
fn render_inspector_pane(
    view: &TsubasaXAppView,
    selected: Option<&ActiveConnection>,
    compact: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let inspector_width = if compact { 224.0 } else { 262.0 };

    let Some(conn) = selected else {
        return v_flex()
            .w(px(inspector_width))
            .h_full()
            .min_h_0()
            .flex_shrink_0()
            .border_l_1()
            .border_color(pal.separator)
            .bg(pal.window_bg)
            .p(px(16.0))
            .items_center()
            .justify_center()
            .gap(px(6.0))
            .child(
                div()
                    .text_color(pal.text_tertiary)
                    .child(Icon::new(LucideIcon::MousePointerClick).with_size(Size::Medium)),
            )
            .child(
                div()
                    .text_size(text_size(TextRole::Nav))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(pal.text_secondary)
                    .child("未选择连接"),
            )
            .child(
                div()
                    .text_size(text_size(TextRole::Label))
                    .text_color(pal.text_tertiary)
                    .child("点选左侧连接行查看路由链路与详情"),
            )
            .into_any_element();
    };

    let proc_name = display_process_clean(conn);
    let initial = process_initial(proc_name);
    let host_only = display_host_only(conn).to_string();
    let host_tip = host_only.clone();
    let network = if conn.metadata.network.is_empty() {
        "TCP".to_string()
    } else {
        conn.metadata.network.to_ascii_uppercase()
    };
    let dport = if conn.metadata.destination_port.is_empty() {
        "—"
    } else {
        conn.metadata.destination_port.as_str()
    };
    let elapsed = format_connection_age(&conn.start);

    let header = h_flex()
        .w_full()
        .gap(px(10.0))
        .items_center()
        .child(
            div()
                .flex()
                .items_center()
                .justify_center()
                .flex_shrink_0()
                .size(px(34.0))
                .rounded(px(8.0))
                .bg(pal.subtle_fill)
                .text_size(text_size(TextRole::Section))
                .font_weight(FontWeight::BOLD)
                .text_color(pal.text_primary)
                .child(initial),
        )
        .child(
            v_flex()
                .min_w_0()
                .flex_1()
                .gap(px(3.0))
                .child(
                    div()
                        .id(SharedString::from(format!("conn-insp-host-{}", conn.id)))
                        .min_w_0()
                        .truncate()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Nav))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(pal.text_primary)
                        .tooltip(move |window, cx| Tooltip::new(host_tip.clone()).build(window, cx))
                        .child(host_only.clone()),
                )
                .child(
                    h_flex()
                        .gap(px(5.0))
                        .items_center()
                        .child(status_dot(pal.connected, 6.0, false))
                        .child(
                            div()
                                .min_w_0()
                                .truncate()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_secondary)
                                .child(format!("{network} :{dport} · {elapsed}")),
                        ),
                ),
        );

    let metrics = h_flex()
        .w_full()
        .gap(px(8.0))
        .child(inspector_metric_box(
            LucideIcon::ArrowDown,
            "下载",
            format_si_bytes(conn.download),
            pal.download,
            cx,
        ))
        .child(inspector_metric_box(
            LucideIcon::ArrowUp,
            "上传",
            format_si_bytes(conn.upload),
            pal.upload,
            cx,
        ));

    let (rule_title, rule_subtitle) = format_rule_timeline(conn);
    let direct = is_direct_connection(conn);
    let leaf_outbound = conn.chains.first().map_or_else(
        || "直连".to_string(),
        |first| {
            if first.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
                "Direct".to_string()
            } else {
                first.clone()
            }
        },
    );
    let outbound_group = conn
        .chains
        .get(1)
        .filter(|s| !s.is_empty())
        .map_or("出站节点", String::as_str);
    let outbound_subtitle = if direct {
        "直连出口".to_string()
    } else if let Some(ms) = lookup_node_delay(&view.snapshot, &leaf_outbound) {
        format!("{outbound_group} · {ms} ms")
    } else {
        outbound_group.to_string()
    };

    let timeline = v_flex()
        .w_full()
        .gap(px(6.0))
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_tertiary)
                .child("路由决策"),
        )
        .child(
            v_flex()
                .w_full()
                .p(px(11.0))
                .rounded(px(10.0))
                .bg(pal.inset_fill)
                .child(timeline_step(
                    pal.text_secondary,
                    proc_name.to_string(),
                    "本机进程".to_string(),
                    true,
                    cx,
                ))
                .child(timeline_step(
                    pal.brand,
                    rule_title,
                    rule_subtitle,
                    true,
                    cx,
                ))
                .child(timeline_step(
                    if direct {
                        pal.text_tertiary
                    } else {
                        pal.connected
                    },
                    leaf_outbound,
                    outbound_subtitle,
                    false,
                    cx,
                )),
        );

    let source_val = match (
        conn.metadata.source_ip.is_empty(),
        conn.metadata.source_port.is_empty(),
    ) {
        (true, true) => "—".to_string(),
        (false, true) => conn.metadata.source_ip.clone(),
        (true, false) => format!(":{}", conn.metadata.source_port),
        (false, false) => format!("{}:{}", conn.metadata.source_ip, conn.metadata.source_port),
    };
    let dest_ip = if conn.metadata.destination_ip.is_empty() {
        "—".to_string()
    } else {
        conn.metadata.destination_ip.clone()
    };
    let inbound_val = if conn.metadata.conn_type.is_empty() {
        "—".to_string()
    } else {
        conn.metadata.conn_type.clone()
    };

    let mut metadata = v_flex()
        .w_full()
        .gap(px(6.0))
        .child(inspector_kv_row("来源", source_val, true, cx))
        .child(inspector_kv_row("目标 IP", dest_ip, true, cx))
        .child(inspector_kv_row("入站", inbound_val, true, cx));
    if !conn.metadata.process_path.is_empty() {
        metadata = metadata.child(inspector_kv_row(
            "路径",
            conn.metadata.process_path.clone(),
            false,
            cx,
        ));
    }

    let ctrl_rule = view.controller.clone();
    let conn_for_rule = conn.clone();
    let rule_btn_id = SharedString::from(format!("conn-insp-rule-{}", conn.id));
    let create_rule_btn = Button::new(rule_btn_id)
        .outline()
        .with_size(Size::Small)
        .w_full()
        .icon(LucideIcon::GitBranch)
        .label("创建规则")
        .dropdown_caret(true)
        .dropdown_menu(move |menu, _, _| build_quick_rule_menu(menu, &conn_for_rule, &ctrl_rule));

    let copy_host_val = host_only;
    let copy_btn = Button::new(SharedString::from(format!("conn-insp-copy-{}", conn.id)))
        .outline()
        .with_size(Size::Small)
        .icon(LucideIcon::Copy)
        .tooltip("复制目标主机")
        .accessibility_label("复制目标主机")
        .on_click(move |_, window, cx| {
            cx.write_to_clipboard(ClipboardItem::new_string(copy_host_val.clone()));
            window.push_notification(Notification::success("已复制目标主机"), cx);
        });

    let disconnect_id = conn.id.clone();
    let ctrl_close = view.controller.clone();
    let disconnect_btn = Button::new(SharedString::from(format!("conn-insp-close-{}", conn.id)))
        .danger()
        .with_size(Size::Small)
        .w_full()
        .icon(LucideIcon::CircleX)
        .label("断开")
        .on_click(move |_, _, _| {
            ctrl_close.send(UiCommand::DisconnectConnection(disconnect_id.clone()));
        });

    let actions = v_flex()
        .w_full()
        .gap(px(8.0))
        .child(
            h_flex()
                .w_full()
                .gap(px(6.0))
                .items_center()
                .child(div().flex_1().min_w_0().child(create_rule_btn))
                .child(copy_btn),
        )
        .child(disconnect_btn);

    v_flex()
        .w(px(inspector_width))
        .h_full()
        .min_h_0()
        .flex_shrink_0()
        .border_l_1()
        .border_color(pal.separator)
        .bg(pal.window_bg)
        .child(
            div()
                .id("conn-inspector-scroll")
                .flex_1()
                .min_h_0()
                .overflow_y_scrollbar()
                .p(px(16.0))
                .child(
                    v_flex()
                        .w_full()
                        .gap(px(14.0))
                        .child(header)
                        .child(metrics)
                        .child(timeline)
                        .child(metadata),
                ),
        )
        .child(
            div()
                .w_full()
                .flex_shrink_0()
                .p(px(12.0))
                .border_t_1()
                .border_color(pal.separator)
                .child(actions),
        )
        .into_any_element()
}

fn inspector_metric_box(
    icon: LucideIcon,
    label: &'static str,
    value: String,
    accent: gpui_kit::Hsla,
    cx: &App,
) -> impl IntoElement {
    let pal = theme::palette(cx);
    v_flex()
        .flex_1()
        .min_w_0()
        .px(px(10.0))
        .py(px(8.0))
        .gap(px(3.0))
        .rounded(px(9.0))
        .bg(pal.inset_fill)
        .child(
            h_flex()
                .gap(px(3.0))
                .items_center()
                .text_color(accent)
                .child(Icon::new(icon).with_size(Size::XSmall))
                .child(
                    div()
                        .text_size(text_size(TextRole::Micro))
                        .font_weight(FontWeight::MEDIUM)
                        .child(label),
                ),
        )
        .child(
            div()
                .min_w_0()
                .truncate()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Section))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_primary)
                .child(value),
        )
}

fn timeline_step(
    dot_color: gpui_kit::Hsla,
    title: String,
    subtitle: String,
    show_connector: bool,
    cx: &App,
) -> impl IntoElement {
    let pal = theme::palette(cx);
    h_flex()
        .w_full()
        .items_start()
        .gap(px(9.0))
        .child(
            v_flex()
                .w(px(10.0))
                .flex_shrink_0()
                .items_center()
                .pt(px(4.0))
                .child(status_dot(dot_color, 7.0, false))
                .when(show_connector, |this| {
                    this.child(div().mt(px(3.0)).w(px(1.2)).h(px(22.0)).bg(pal.separator))
                }),
        )
        .child(
            v_flex()
                .flex_1()
                .min_w_0()
                .pb(if show_connector { px(6.0) } else { px(0.0) })
                .gap(px(1.0))
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child(title),
                )
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(text_size(TextRole::Micro))
                        .text_color(pal.text_tertiary)
                        .child(subtitle),
                ),
        )
}

fn inspector_kv_row(label: &'static str, value: String, mono: bool, cx: &App) -> impl IntoElement {
    let pal = theme::palette(cx);
    let tip = value.clone();
    h_flex()
        .id(SharedString::from(format!("conn-insp-kv-{label}")))
        .w_full()
        .justify_between()
        .items_center()
        .gap(px(8.0))
        .tooltip(move |window, cx| Tooltip::new(tip.clone()).build(window, cx))
        .child(
            div()
                .flex_shrink_0()
                .text_size(text_size(TextRole::Label))
                .text_color(pal.text_tertiary)
                .child(label),
        )
        .child(
            div()
                .min_w_0()
                .truncate()
                .when(mono, |s| s.font(theme::mono_font(cx)))
                .text_size(text_size(TextRole::Label))
                .text_color(pal.text_secondary)
                .child(value),
        )
}

fn build_quick_rule_menu(
    mut menu: PopupMenu,
    conn: &ActiveConnection,
    ctrl: &AppController,
) -> PopupMenu {
    if !conn.metadata.host.is_empty() {
        let host = conn.metadata.host.clone();
        menu = add_rule_menu_item(
            menu,
            "域名走代理",
            RuleMatcherKind::Domain,
            host.clone(),
            GROUP_DEFAULT,
            ctrl,
        );
        menu = add_rule_menu_item(
            menu,
            "域名走直连",
            RuleMatcherKind::Domain,
            host,
            OUTBOUND_DIRECT,
            ctrl,
        );
    } else if !conn.metadata.destination_ip.is_empty() {
        let cidr = ip_to_host_cidr(&conn.metadata.destination_ip);
        menu = add_rule_menu_item(
            menu,
            "IP 走代理",
            RuleMatcherKind::IpCidr,
            cidr.clone(),
            GROUP_DEFAULT,
            ctrl,
        );
        menu = add_rule_menu_item(
            menu,
            "IP 走直连",
            RuleMatcherKind::IpCidr,
            cidr,
            OUTBOUND_DIRECT,
            ctrl,
        );
    }

    let proc_name = display_process_clean(conn);
    if proc_name != "—" {
        menu = add_rule_menu_item(
            menu,
            "进程走代理",
            RuleMatcherKind::ProcessName,
            proc_name.to_string(),
            GROUP_DEFAULT,
            ctrl,
        );
    }
    menu
}

fn build_connection_context_menu(
    mut menu: PopupMenu,
    conn: &ActiveConnection,
    ctrl: &AppController,
) -> PopupMenu {
    if !conn.metadata.host.is_empty() {
        let host = conn.metadata.host.clone();
        menu = add_rule_menu_item(
            menu,
            format!("为「{host}」创建代理规则"),
            RuleMatcherKind::Domain,
            host.clone(),
            GROUP_DEFAULT,
            ctrl,
        );
        menu = add_rule_menu_item(
            menu,
            format!("为「{host}」创建直连规则"),
            RuleMatcherKind::Domain,
            host,
            OUTBOUND_DIRECT,
            ctrl,
        );
    } else if !conn.metadata.destination_ip.is_empty() {
        let ip = conn.metadata.destination_ip.clone();
        let cidr = ip_to_host_cidr(&ip);
        menu = add_rule_menu_item(
            menu,
            format!("为「{ip}」创建代理规则"),
            RuleMatcherKind::IpCidr,
            cidr.clone(),
            GROUP_DEFAULT,
            ctrl,
        );
        menu = add_rule_menu_item(
            menu,
            format!("为「{ip}」创建直连规则"),
            RuleMatcherKind::IpCidr,
            cidr,
            OUTBOUND_DIRECT,
            ctrl,
        );
    }

    let proc_name = display_process_clean(conn);
    if proc_name != "—" {
        menu = add_rule_menu_item(
            menu,
            format!("为进程「{proc_name}」创建代理规则"),
            RuleMatcherKind::ProcessName,
            proc_name.to_string(),
            GROUP_DEFAULT,
            ctrl,
        );
    }

    let host_copy = display_host_only(conn).to_string();
    let conn_id = conn.id.clone();
    let ctrl_close = ctrl.clone();

    menu.separator()
        .item(
            PopupMenuItem::new("复制目标主机")
                .icon(LucideIcon::Copy)
                .on_click(move |_, window, cx| {
                    cx.write_to_clipboard(ClipboardItem::new_string(host_copy.clone()));
                    window.push_notification(Notification::success("已复制目标主机"), cx);
                }),
        )
        .item(
            PopupMenuItem::new("断开此连接")
                .icon(LucideIcon::CircleX)
                .danger()
                .on_click(move |_, _, _| {
                    ctrl_close.send(UiCommand::DisconnectConnection(conn_id.clone()));
                }),
        )
}

fn add_rule_menu_item(
    menu: PopupMenu,
    label: impl Into<SharedString>,
    kind: RuleMatcherKind,
    pattern: String,
    outbound: &'static str,
    ctrl: &AppController,
) -> PopupMenu {
    let ctrl_clone = ctrl.clone();
    menu.item(
        PopupMenuItem::new(label)
            .icon(LucideIcon::GitBranch)
            .on_click(move |_, window, cx| {
                ctrl_clone.send(UiCommand::AddRule(UserRule::new(
                    kind,
                    pattern.clone(),
                    outbound.to_string(),
                    false,
                )));
                window.push_notification(Notification::success("规则已添加"), cx);
            }),
    )
}

fn ip_to_host_cidr(ip: &str) -> String {
    if ip.contains(':') {
        format!("{ip}/128")
    } else {
        format!("{ip}/32")
    }
}

fn primary_outbound(conn: &ActiveConnection) -> &str {
    conn.chains
        .first()
        .map(|s| normalize_logical_node_tag(s))
        .filter(|s| !s.is_empty())
        .unwrap_or(OUTBOUND_DIRECT)
}

fn is_direct_connection(conn: &ActiveConnection) -> bool {
    let primary = primary_outbound(conn);
    primary.eq_ignore_ascii_case(OUTBOUND_DIRECT) || primary == GROUP_DIRECT_CN
}

fn display_chain_compact(conn: &ActiveConnection) -> String {
    if is_direct_connection(conn) {
        return conn.chains.last().map_or_else(
            || "直连".to_string(),
            |last| {
                if last.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
                    "Direct".to_string()
                } else {
                    last.clone()
                }
            },
        );
    }
    let primary = primary_outbound(conn);
    if let Some(parent) = conn
        .chains
        .iter()
        .skip(1)
        .map(|s| normalize_logical_node_tag(s))
        .find(|s| !s.is_empty() && *s != primary)
    {
        return format!("{parent} › {primary}");
    }
    if primary.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        "Direct".to_string()
    } else {
        primary.to_string()
    }
}

fn display_host_only(conn: &ActiveConnection) -> &str {
    if !conn.metadata.host.is_empty() {
        &conn.metadata.host
    } else if !conn.metadata.destination_ip.is_empty() {
        &conn.metadata.destination_ip
    } else {
        "—"
    }
}

fn display_process_clean(conn: &ActiveConnection) -> &str {
    let raw = conn.display_process();
    if raw.is_empty() || raw == "-" {
        "—"
    } else {
        raw
    }
}

fn process_initial(name: &str) -> String {
    name.chars()
        .find(|c| c.is_alphanumeric())
        .unwrap_or('?')
        .to_ascii_uppercase()
        .to_string()
}

fn is_udp(conn: &ActiveConnection) -> bool {
    conn.metadata.network.eq_ignore_ascii_case("udp")
}

fn format_connection_age(start_rfc3339: &str) -> String {
    let Ok(started) = OffsetDateTime::parse(start_rfc3339, &Rfc3339) else {
        return "00:00".to_string();
    };
    let elapsed_secs = (OffsetDateTime::now_utc() - started).whole_seconds().max(0);
    let secs = u64::try_from(elapsed_secs).unwrap_or(0);
    format_elapsed_short(Duration::from_secs(secs))
}

fn format_rule_timeline(conn: &ActiveConnection) -> (String, String) {
    let rule_trimmed = conn.rule.trim();
    let rule_lower = rule_trimmed.to_ascii_lowercase();
    if rule_lower.is_empty() || rule_lower == "final" || rule_lower == "match" {
        return ("默认回落".to_string(), "兜底策略".to_string());
    }
    if rule_lower == "rule_set" || rule_lower == "rule-set" {
        let title = if conn.rule_payload.is_empty() {
            "规则集".to_string()
        } else {
            conn.rule_payload.clone()
        };
        return (title, "命中规则集".to_string());
    }
    let title = if conn.rule_payload.is_empty() {
        rule_trimmed.to_string()
    } else {
        conn.rule_payload.clone()
    };
    (title, format!("命中规则 · {rule_trimmed}"))
}

fn lookup_node_delay(snap: &RuntimeSnapshot, tag: &str) -> Option<u16> {
    let logical = normalize_logical_node_tag(tag);
    if let Some(Some(ms)) = snap
        .node_delays
        .get(logical)
        .or_else(|| snap.node_delays.get(tag))
        && *ms > 0
    {
        return Some(*ms);
    }
    for group in &snap.groups {
        if let Some(ms) = group.delays.get(logical).or_else(|| group.delays.get(tag))
            && *ms > 0
        {
            return Some(*ms);
        }
    }
    None
}

fn compare_connections(
    a: &ActiveConnection,
    b: &ActiveConnection,
    column: ConnectionSortColumn,
    ascending: bool,
) -> Ordering {
    let ord = match column {
        ConnectionSortColumn::Process => display_process_clean(a)
            .to_ascii_lowercase()
            .cmp(&display_process_clean(b).to_ascii_lowercase()),
        ConnectionSortColumn::Target => a
            .display_target()
            .to_ascii_lowercase()
            .cmp(&b.display_target().to_ascii_lowercase()),
        ConnectionSortColumn::Outbound => primary_outbound(a)
            .to_ascii_lowercase()
            .cmp(&primary_outbound(b).to_ascii_lowercase()),
        ConnectionSortColumn::Download => a.download.cmp(&b.download),
    };
    let ord = if ascending { ord } else { ord.reverse() };
    ord.then_with(|| a.id.cmp(&b.id))
}
