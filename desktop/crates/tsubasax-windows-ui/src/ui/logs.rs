use std::collections::HashMap;
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash as _, Hasher as _};

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonCustomVariant, ButtonVariants as _};
use gpui_kit::component::input::Input;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{ActiveTheme as _, Disableable as _, Sizable as _, Size, h_flex, v_flex};
use gpui_kit::{
    AnyElement, Context, FontWeight, InteractiveElement as _, IntoElement, ParentElement as _,
    SharedString, StatefulInteractiveElement as _, Styled as _, Window, div,
    prelude::FluentBuilder as _, px,
};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

use crate::diagnostics::{LogEntry, LogLevel};
use crate::i18n::{TextKey, t};
use crate::runtime::UiCommand;
use crate::ui::components::{empty_state, grouped_card, status_dot};
use crate::ui::theme::{self, TextRole, text_size};
use crate::ui::{LogFilter, TsubasaXAppView};

const MAX_VISIBLE_LOGS: usize = 300;

pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let level_idx = match view.log_filter {
        LogFilter::All => 0,
        LogFilter::Info => 1,
        LogFilter::Warning => 2,
        LogFilter::Error => 3,
    };

    let paused = view.paused_logs.is_some();
    let pause_tip = if paused {
        "继续接收日志"
    } else {
        "暂停滚动输出"
    };
    let pause_btn = Button::new("logs-pause-toggle")
        .with_size(Size::Small)
        .icon(if paused {
            LucideIcon::Play
        } else {
            LucideIcon::Pause
        })
        .tooltip(pause_tip)
        .accessibility_label(pause_tip)
        .on_click(cx.listener(|this, _, _, cx| {
            if this.paused_logs.is_some() {
                this.paused_logs = None;
            } else {
                this.paused_logs = Some(this.snapshot.logs.clone());
            }
            cx.notify();
        }));
    let pause_btn = if paused {
        pause_btn.custom(
            ButtonCustomVariant::new(cx)
                .color(pal.brand)
                .foreground(pal.brand)
                .hover(pal.selection)
                .active(pal.selection),
        )
    } else {
        pause_btn.ghost()
    };

    let no_logs =
        view.snapshot.logs.is_empty() && view.paused_logs.as_ref().is_none_or(Vec::is_empty);

    h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("logs-level-tabs")
                .segmented()
                .small()
                .selected_index(level_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    this.log_filter = match *idx {
                        1 => LogFilter::Info,
                        2 => LogFilter::Warning,
                        3 => LogFilter::Error,
                        _ => LogFilter::All,
                    };
                    cx.notify();
                }))
                .child(Tab::new().label(t(lang, TextKey::LogsFilterAll)))
                .child(Tab::new().label(t(lang, TextKey::LogsFilterInfo)))
                .child(Tab::new().label(t(lang, TextKey::LogsFilterWarning)))
                .child(Tab::new().label(t(lang, TextKey::LogsFilterError))),
        )
        .child(
            div()
                .w(px(152.0))
                .child(Input::new(&view.log_search_input).small()),
        )
        .child(pause_btn)
        .child(
            Button::new("logs-clear")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::Trash)
                .tooltip("清空当前视图日志")
                .accessibility_label("清空当前视图日志")
                .disabled(no_logs)
                .on_click(cx.listener(|this, _, _, cx| {
                    this.paused_logs = None;
                    this.snapshot.logs.clear();
                    this.controller.send(UiCommand::ClearLogs);
                    cx.notify();
                })),
        )
        .child(
            Button::new("logs-export")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::Upload)
                .label("诊断包")
                .tooltip("导出脱敏诊断包 (≤ 20 MiB)")
                .disabled(view.snapshot.busy_message.is_some())
                .on_click(cx.listener(|this, _, window, cx| {
                    this.prompt_export_diagnostics(window, cx);
                })),
        )
        .into_any_element()
}

#[allow(clippy::too_many_lines)]
pub fn render_logs(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let pal = theme::palette(cx);
    let filter = view.log_filter;
    let keyword = view
        .log_search_input
        .read(cx)
        .value()
        .trim()
        .to_ascii_lowercase();

    let source_logs = view.paused_logs.as_deref().unwrap_or(&view.snapshot.logs);

    let filtered: Vec<&LogEntry> = source_logs
        .iter()
        .rev()
        .filter(|e| match filter {
            LogFilter::All => true,
            LogFilter::Info => matches!(e.level, LogLevel::Info | LogLevel::Debug),
            LogFilter::Warning => e.level == LogLevel::Warning,
            LogFilter::Error => e.level == LogLevel::Error,
        })
        .filter(|e| {
            keyword.is_empty()
                || e.message.to_ascii_lowercase().contains(&keyword)
                || e.source.to_ascii_lowercase().contains(&keyword)
                || e.level.as_str().to_ascii_lowercase().contains(&keyword)
        })
        .take(MAX_VISIBLE_LOGS)
        .collect();

    let body = if filtered.is_empty() {
        let (title, detail) = if source_logs.is_empty() {
            let hint = if view.snapshot.proxy_running {
                "实时日志将在有事件产生时自动显示"
            } else {
                "启动代理或触发操作后在此查看脱敏日志"
            };
            ("暂无日志输出", hint)
        } else {
            ("无匹配日志", "请调整级别筛选或搜索关键字")
        };
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .items_center()
            .justify_center()
            .child(empty_state(LucideIcon::ScrollText, title, detail, cx))
            .into_any_element()
    } else {
        let mut seen_hashes: HashMap<u64, usize> = HashMap::with_capacity(filtered.len());
        let mut list = v_flex().w_full().px(px(8.0)).py(px(10.0)).gap(px(2.0));

        for entry in filtered {
            let hash = hash_log_entry(entry);
            let dup = seen_hashes.entry(hash).or_insert(0);
            let occurrence = *dup;
            *dup += 1;
            let row_id = SharedString::from(format!("log-row-{hash:016x}-{occurrence}"));

            let accent = match entry.level {
                LogLevel::Error => pal.danger,
                LogLevel::Warning => pal.warning,
                LogLevel::Info => pal.brand,
                LogLevel::Debug => pal.text_tertiary,
            };
            let emphasized = matches!(entry.level, LogLevel::Warning | LogLevel::Error);
            let time_short = format_log_time(&entry.timestamp);
            let full_line = format!(
                "{} [{}] {} {}",
                entry.timestamp,
                entry.level.as_str(),
                entry.source,
                entry.message
            );

            let row = h_flex()
                .id(row_id)
                .w_full()
                .h(px(27.0))
                .px(px(10.0))
                .gap(px(8.0))
                .items_center()
                .rounded(px(5.0))
                .when(emphasized, |s| s.bg(accent.opacity(0.09)))
                .hover(move |s| {
                    if emphasized {
                        s.bg(accent.opacity(0.14))
                    } else {
                        s.bg(pal.subtle_fill)
                    }
                })
                .tooltip(move |window, cx| Tooltip::new(full_line.clone()).build(window, cx))
                .child(if emphasized {
                    div()
                        .w(px(2.5))
                        .h(px(14.0))
                        .rounded_full()
                        .bg(accent)
                        .flex_shrink_0()
                } else {
                    div().w(px(2.5)).flex_shrink_0()
                })
                .child(
                    div()
                        .w(px(86.0))
                        .flex_shrink_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .text_color(pal.text_tertiary)
                        .truncate()
                        .child(time_short),
                )
                .child(
                    div()
                        .w(px(44.0))
                        .flex_shrink_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(accent)
                        .child(entry.level.as_str()),
                )
                .child(
                    div()
                        .w(px(88.0))
                        .flex_shrink_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .text_color(pal.text_secondary)
                        .truncate()
                        .child(entry.source.clone()),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .text_color(pal.text_primary)
                        .truncate()
                        .child(entry.message.clone()),
                );

            list = list.child(row);
        }

        div()
            .id("logs-list-scroll")
            .flex_1()
            .min_h_0()
            .overflow_y_scrollbar()
            .child(list)
            .into_any_element()
    };

    let paused = view.paused_logs.is_some();
    let running = view.snapshot.proxy_running;
    let status_dot_color = if paused {
        pal.warning
    } else if running {
        pal.connected
    } else {
        pal.text_tertiary
    };
    let status_label = if paused {
        "已暂停输出"
    } else if running {
        "实时流式接入"
    } else {
        "离线记录"
    };
    let log_mib = bytes_to_mib(view.snapshot.log_dir_bytes);
    let log_dir = view.controller.paths().log_dir.clone();

    let reveal_btn = Button::new("logs-reveal-dir")
        .custom(
            ButtonCustomVariant::new(cx)
                .color(cx.theme().transparent)
                .foreground(pal.brand)
                .hover(pal.subtle_fill)
                .active(pal.selection),
        )
        .with_size(Size::XSmall)
        .label("在资源管理器中显示 ›")
        .on_click(move |_, _, cx| {
            cx.reveal_path(&log_dir);
        });

    let footer = h_flex()
        .w_full()
        .h(px(34.0))
        .px(px(14.0))
        .justify_between()
        .items_center()
        .border_t_1()
        .border_color(pal.separator)
        .child(
            h_flex()
                .gap(px(6.0))
                .items_center()
                .child(status_dot(status_dot_color, 6.0, false))
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .child(format!(
                            "{status_label} · 滚动日志 {log_mib:.1} / 50 MiB（保留 7 天）"
                        )),
                ),
        )
        .child(reveal_btn);

    grouped_card(cx)
        .h_full()
        .min_h_0()
        .child(body)
        .child(footer)
}

fn hash_log_entry(entry: &LogEntry) -> u64 {
    let mut hasher = DefaultHasher::new();
    entry.timestamp.hash(&mut hasher);
    entry.level.as_str().hash(&mut hasher);
    entry.source.hash(&mut hasher);
    entry.message.hash(&mut hasher);
    hasher.finish()
}

fn format_log_time(rfc3339: &str) -> String {
    let Ok(parsed) = OffsetDateTime::parse(rfc3339, &Rfc3339) else {
        return rfc3339.chars().take(12).collect();
    };
    format!(
        "{:02}:{:02}:{:02}.{:03}",
        parsed.hour(),
        parsed.minute(),
        parsed.second(),
        parsed.millisecond(),
    )
}

#[allow(clippy::cast_precision_loss)]
fn bytes_to_mib(bytes: u64) -> f64 {
    bytes as f64 / (1024.0 * 1024.0)
}
