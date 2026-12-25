use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::input::Input;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{ActiveTheme as _, Disableable as _, Sizable as _, Size, h_flex, v_flex};
use gpui_kit::{
    Context, FontWeight, InteractiveElement as _, IntoElement, ParentElement as _, SharedString,
    StatefulInteractiveElement as _, Styled as _, Window, div, px,
};

use crate::diagnostics::LogLevel;
use crate::i18n::{TextKey, format_bytes, t};
use crate::runtime::UiCommand;
use crate::ui::components::{
    compact_empty, grouped_card, micro_pill, page_header, pill_bar_shell, pill_segment_el,
    status_dot,
};
use crate::ui::theme;
use crate::ui::{RequestsTab, TsubasaXAppView};

#[allow(clippy::too_many_lines)]
pub fn render_connections(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let lang = view.snapshot.config.settings.language;
    let is_logs = view.requests_tab == RequestsTab::Logs;

    let toolbar = if is_logs {
        h_flex()
            .gap_2()
            .items_center()
            .child(div().w(px(220.0)).child(Input::new(&view.log_search_input)))
            .child(
                Button::new("req-logs-export")
                    .ghost()
                    .with_size(Size::Small)
                    .icon(LucideIcon::Download)
                    .tooltip("导出脱敏诊断包…")
                    .accessibility_label("Export diagnostics bundle")
                    .disabled(view.snapshot.busy_message.is_some())
                    .on_click(cx.listener(|this, _, window, cx| {
                        this.prompt_export_diagnostics(window, cx);
                    })),
            )
            .child(
                Button::new("req-logs-clear")
                    .ghost()
                    .with_size(Size::Small)
                    .icon(LucideIcon::Trash)
                    .tooltip("清空日志")
                    .accessibility_label("Clear logs")
                    .disabled(view.snapshot.logs.is_empty())
                    .on_click(cx.listener(|this, _, window, cx| {
                        let ctrl = this.controller.clone();
                        this.confirm_action(
                            "清空全部运行日志？",
                            "仅清理内存中的实时日志视图，不影响已落盘的历史日志文件。",
                            "清空日志",
                            true,
                            window,
                            cx,
                            move || ctrl.send(UiCommand::ClearLogs),
                        );
                    })),
            )
            .into_any_element()
    } else {
        h_flex()
            .gap_2()
            .items_center()
            .child(
                div()
                    .w(px(220.0))
                    .child(Input::new(&view.conn_search_input)),
            )
            .child(
                Button::new("req-conns-close-all")
                    .ghost()
                    .with_size(Size::Small)
                    .icon(LucideIcon::Trash)
                    .tooltip("断开全部连接")
                    .accessibility_label("Disconnect all connections")
                    .disabled(view.snapshot.connections.is_empty())
                    .on_click(cx.listener(|this, _, window, cx| {
                        let count = this.snapshot.connections.len();
                        let ctrl = this.controller.clone();
                        this.confirm_action(
                            format!("断开全部 {count} 条活跃连接？"),
                            "正在传输中的下载或长连接将被立即中断。",
                            "断开全部",
                            true,
                            window,
                            cx,
                            move || ctrl.send(UiCommand::DisconnectAllConnections),
                        );
                    })),
            )
            .into_any_element()
    };

    let header = page_header(
        "requests-header",
        t(lang, TextKey::NavConnections),
        Some(toolbar),
        cx,
    );

    let switcher = pill_bar_shell(cx)
        .child(
            pill_segment_el(
                "req-tab-conns",
                None,
                format!("连接 ({})", view.snapshot.connections.len()),
                !is_logs,
                cx,
            )
            .on_click(cx.listener(|this, _, _, cx| {
                this.requests_tab = RequestsTab::Connections;
                cx.notify();
            })),
        )
        .child(
            pill_segment_el(
                "req-tab-logs",
                None,
                format!("日志 ({})", view.snapshot.logs.len()),
                is_logs,
                cx,
            )
            .on_click(cx.listener(|this, _, _, cx| {
                this.requests_tab = RequestsTab::Logs;
                cx.notify();
            })),
        );

    let body = if is_logs {
        render_logs_panel(view, cx).into_any_element()
    } else {
        render_connections_list(view, cx).into_any_element()
    };

    v_flex()
        .w_full()
        .gap_4()
        .child(header)
        .child(switcher)
        .child(body)
}

#[allow(clippy::too_many_lines)]
fn render_connections_list(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let filter = view
        .conn_search_input
        .read(cx)
        .value()
        .trim()
        .to_ascii_lowercase();

    let rows: Vec<_> = view
        .snapshot
        .connections
        .iter()
        .filter(|c| {
            filter.is_empty()
                || c.display_target().to_ascii_lowercase().contains(&filter)
                || c.display_process().to_ascii_lowercase().contains(&filter)
                || c.display_rule().to_ascii_lowercase().contains(&filter)
                || c.display_chain().to_ascii_lowercase().contains(&filter)
        })
        .take(150)
        .collect();

    if rows.is_empty() {
        return grouped_card(cx).child(compact_empty(
            LucideIcon::Activity,
            "暂无活跃连接",
            None,
            cx,
        ));
    }

    let green = theme::connected_green(cx);
    let gold = theme::gold_accent(cx);
    let total = rows.len();
    let mut card = grouped_card(cx);

    for (idx, conn) in rows.into_iter().enumerate() {
        let proc_name = conn.display_process();
        let initial = proc_name
            .chars()
            .next()
            .unwrap_or('?')
            .to_ascii_uppercase()
            .to_string();
        let chain = conn.display_chain();
        let is_direct = chain.to_ascii_lowercase().contains("direct");
        let (chain_fill, chain_text) = if is_direct {
            (cx.theme().secondary, cx.theme().muted_foreground)
        } else {
            (gold.opacity(0.16), gold)
        };
        let conn_id = conn.id.clone();
        let row_id = SharedString::from(format!("conn-row-{idx}-{conn_id}"));
        let close_btn_id = SharedString::from(format!("conn-close-{idx}-{conn_id}"));
        let target_full = conn.display_target();
        let target_tip = target_full.clone();

        let mut row = h_flex()
            .id(row_id)
            .w_full()
            .px_4()
            .py_3()
            .justify_between()
            .items_center()
            .gap_3()
            .tooltip(move |window, cx| Tooltip::new(target_tip.clone()).build(window, cx))
            .child(
                h_flex()
                    .min_w_0()
                    .gap_3()
                    .items_center()
                    .child(
                        div()
                            .relative()
                            .flex()
                            .items_center()
                            .justify_center()
                            .flex_shrink_0()
                            .size(px(36.0))
                            .rounded(px(10.0))
                            .bg(cx.theme().secondary)
                            .text_sm()
                            .font_weight(FontWeight::BOLD)
                            .text_color(cx.theme().foreground)
                            .child(initial)
                            .child(
                                div()
                                    .absolute()
                                    .right(px(-2.0))
                                    .bottom(px(-2.0))
                                    .child(status_dot(green, 8.0, false)),
                            ),
                    )
                    .child(
                        v_flex()
                            .min_w_0()
                            .gap_1()
                            .child(
                                div()
                                    .text_sm()
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(cx.theme().foreground)
                                    .truncate()
                                    .child(conn.display_target()),
                            )
                            .child(
                                h_flex()
                                    .gap_1p5()
                                    .items_center()
                                    .flex_wrap()
                                    .child(micro_pill(chain, chain_fill, chain_text))
                                    .child(micro_pill(
                                        proc_name.to_string(),
                                        cx.theme().secondary,
                                        cx.theme().muted_foreground,
                                    ))
                                    .child(micro_pill(
                                        conn.display_rule(),
                                        cx.theme().secondary,
                                        cx.theme().muted_foreground,
                                    )),
                            ),
                    ),
            )
            .child(
                h_flex()
                    .gap_2p5()
                    .items_center()
                    .flex_shrink_0()
                    .child(
                        v_flex()
                            .items_end()
                            .gap_0p5()
                            .child(
                                div()
                                    .font(theme::mono_font(cx))
                                    .text_xs()
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(cx.theme().foreground)
                                    .child(format!("↓ {}", format_bytes(conn.download))),
                            )
                            .child(
                                div()
                                    .font(theme::mono_font(cx))
                                    .text_xs()
                                    .text_color(cx.theme().muted_foreground)
                                    .child(format!("↑ {}", format_bytes(conn.upload))),
                            ),
                    )
                    .child(
                        Button::new(close_btn_id)
                            .ghost()
                            .with_size(Size::XSmall)
                            .icon(LucideIcon::X)
                            .tooltip("断开连接")
                            .accessibility_label("Close connection")
                            .on_click(cx.listener(move |this, _, _, _| {
                                this.controller
                                    .send(UiCommand::DisconnectConnection(conn_id.clone()));
                            })),
                    ),
            );

        if idx + 1 < total {
            row = row.border_b_1().border_color(theme::hairline_color(cx));
        }
        card = card.child(row);
    }

    card
}

#[allow(clippy::too_many_lines)]
fn render_logs_panel(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let min_level = view.log_filter_level;
    let keyword = view
        .log_search_input
        .read(cx)
        .value()
        .trim()
        .to_ascii_lowercase();

    let level_idx = match min_level {
        LogLevel::Debug => 0,
        LogLevel::Info => 1,
        LogLevel::Warning => 2,
        LogLevel::Error => 3,
    };

    let filtered: Vec<_> = view
        .snapshot
        .logs
        .iter()
        .rev()
        .filter(|e| e.level >= min_level)
        .filter(|e| {
            keyword.is_empty()
                || e.message.to_ascii_lowercase().contains(&keyword)
                || e.source.to_ascii_lowercase().contains(&keyword)
        })
        .take(200)
        .collect();

    let filter_bar = h_flex().w_full().items_center().child(
        TabBar::new("req-log-levels")
            .segmented()
            .with_size(Size::Small)
            .selected_index(level_idx)
            .on_click(cx.listener(|this, idx: &usize, _, cx| {
                this.log_filter_level = match *idx {
                    0 => LogLevel::Debug,
                    2 => LogLevel::Warning,
                    3 => LogLevel::Error,
                    _ => LogLevel::Info,
                };
                cx.notify();
            }))
            .child(Tab::new().label("DEBUG"))
            .child(Tab::new().label("INFO"))
            .child(Tab::new().label("WARN"))
            .child(Tab::new().label("ERROR")),
    );

    let mut card = grouped_card(cx);
    if filtered.is_empty() {
        card = card.child(compact_empty(LucideIcon::Terminal, "暂无日志", None, cx));
    } else {
        let total = filtered.len();
        let gold = theme::gold_accent(cx);
        for (idx, entry) in filtered.into_iter().enumerate() {
            let (level_fill, level_text) = match entry.level {
                LogLevel::Error => (cx.theme().danger.opacity(0.18), cx.theme().danger),
                LogLevel::Warning => (gold.opacity(0.18), gold),
                LogLevel::Info => (cx.theme().info.opacity(0.16), cx.theme().info),
                LogLevel::Debug => (cx.theme().secondary, cx.theme().muted_foreground),
            };
            let log_tip = format!(
                "{} [{}] {} {}",
                entry.timestamp,
                entry.level.as_str(),
                entry.source,
                entry.message
            );
            let mut row = h_flex()
                .id(("log-row", idx))
                .w_full()
                .px_4()
                .py_2()
                .gap_2p5()
                .items_center()
                .tooltip(move |window, cx| Tooltip::new(log_tip.clone()).build(window, cx))
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_xs()
                        .text_color(cx.theme().muted_foreground)
                        .flex_shrink_0()
                        .child(entry.timestamp.clone()),
                )
                .child(micro_pill(entry.level.as_str(), level_fill, level_text))
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_xs()
                        .text_color(cx.theme().muted_foreground)
                        .flex_shrink_0()
                        .child(entry.source.clone()),
                )
                .child(
                    div()
                        .min_w_0()
                        .font(theme::mono_font(cx))
                        .text_xs()
                        .text_color(cx.theme().foreground)
                        .truncate()
                        .child(entry.message.clone()),
                );
            if idx + 1 < total {
                row = row.border_b_1().border_color(theme::hairline_color(cx));
            }
            card = card.child(row);
        }
    }

    v_flex().w_full().gap_3().child(filter_bar).child(card)
}
