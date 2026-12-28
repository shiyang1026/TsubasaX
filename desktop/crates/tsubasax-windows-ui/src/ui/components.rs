use std::rc::Rc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::dialog::DialogFooter;
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    ActiveTheme as _, Icon, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    AnyElement, App, Context, Div, FontWeight, Hsla, InteractiveElement as _, IntoElement as _,
    MouseButton, ParentElement as _, SharedString, StatefulInteractiveElement as _, Styled as _,
    Window, div, img, px,
};

use crate::presentation::{DelayReading, DelayRefreshTarget};
use crate::region_flag::{flag_asset_path, infer_country_code};
use crate::runtime::{RuntimeSnapshot, UiCommand};
use crate::ui::{TsubasaXAppView, theme};

/// Crisp circular vector country/region flag rendered from bundled MIT `circle-flags` SVGs.
#[must_use]
pub fn circular_flag(label_or_code: &str, size_px: f32) -> Option<AnyElement> {
    let code = infer_country_code(label_or_code)?;
    let path = flag_asset_path(code)?;
    Some(
        img(SharedString::from(path))
            .flex_shrink_0()
            .size(px(size_px))
            .rounded_full()
            .into_any_element(),
    )
}

pub type DialogConfirmFn = Rc<dyn Fn(&mut Window, &mut App) -> bool>;
pub type DialogCancelFn = Rc<dyn Fn(&mut Window, &mut App)>;

/// Card surface used by every page section, mirroring `MacCard` (padding 16).
#[must_use]
pub fn surface_card(cx: &App) -> Div {
    let pal = theme::palette(cx);
    v_flex()
        .w_full()
        .p(px(16.0))
        .rounded(theme::layout::CARD_RADIUS)
        .bg(pal.card)
        .border_1()
        .border_color(pal.separator)
        .shadow(theme::card_shadow(cx))
}

/// Zero-padding card for tables and row lists; rows are clipped to the rounded boundary.
#[must_use]
pub fn grouped_card(cx: &App) -> Div {
    surface_card(cx).p_0().overflow_hidden()
}

/// Card heading (`12.5` medium, secondary text) with an optional trailing element.
#[must_use]
pub fn card_header(title: impl Into<SharedString>, trailing: Option<AnyElement>, cx: &App) -> Div {
    let pal = theme::palette(cx);
    h_flex()
        .w_full()
        .justify_between()
        .items_center()
        .gap_2()
        .child(
            div()
                .text_size(theme::text_size(theme::TextRole::CardTitle))
                .font_weight(FontWeight::MEDIUM)
                .text_color(pal.text_secondary)
                .child(title.into()),
        )
        .children(trailing)
}

/// Labelled metric: caption label above a semibold monospaced value.
#[must_use]
pub fn metric(label: impl Into<SharedString>, value: impl Into<SharedString>, cx: &App) -> Div {
    let pal = theme::palette(cx);
    v_flex()
        .gap(px(2.0))
        .child(
            div()
                .text_size(theme::text_size(theme::TextRole::Caption))
                .text_color(pal.text_secondary)
                .child(label.into()),
        )
        .child(
            div()
                .font(theme::mono_font(cx))
                .text_size(theme::text_size(theme::TextRole::Value))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_primary)
                .child(value.into()),
        )
}

/// Short tinted tag such as the channel indicator next to the session clock.
#[must_use]
pub fn capability_tag(text: impl Into<SharedString>, tint: Hsla, cx: &App) -> Div {
    let alpha = if cx.theme().mode.is_dark() {
        0.18
    } else {
        0.11
    };
    div()
        .px(px(5.0))
        .py(px(1.0))
        .rounded(px(5.0))
        .bg(tint.opacity(alpha))
        .text_size(theme::text_size(theme::TextRole::Micro))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(tint)
        .child(text.into())
}

/// Latency label and tint following the macOS tiers: direct, timeout, measured or unknown.
#[must_use]
pub fn latency_display(reading: DelayReading, cx: &App) -> (String, Hsla) {
    let pal = theme::palette(cx);
    match reading {
        DelayReading::Direct => ("直连".to_string(), pal.text_secondary),
        DelayReading::Unknown => ("—".to_string(), pal.text_tertiary),
        DelayReading::Timeout => ("超时".to_string(), pal.danger),
        DelayReading::Measured(ms) => {
            let tint = match crate::model::classify_latency(Some(ms)) {
                crate::model::LatencyTier::Good => pal.connected,
                crate::model::LatencyTier::Fair => pal.warning,
                crate::model::LatencyTier::Poor | crate::model::LatencyTier::Timeout => pal.danger,
            };
            (format!("{ms} ms"), tint)
        }
    }
}

/// Interactive latency badge that refreshes either a single node or all active nodes on click
/// while stopping click propagation so parent cards do not change selection.
pub fn clickable_latency_badge(
    id: impl Into<SharedString>,
    reading: DelayReading,
    target: Option<DelayRefreshTarget>,
    snap: &RuntimeSnapshot,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let is_testing = target
        .as_ref()
        .is_some_and(|t| t.is_testing(&snap.testing_nodes));
    let (delay_text, delay_color) = latency_display(reading, cx);

    let delay_inner = if is_testing {
        Spinner::new()
            .with_size(Size::XSmall)
            .color(pal.brand)
            .into_any_element()
    } else {
        div()
            .font(theme::mono_font(cx))
            .text_size(theme::text_size(theme::TextRole::Label))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(delay_color)
            .child(delay_text)
            .into_any_element()
    };

    if let Some(refresh_target) = target {
        let hover_fill = pal.subtle_fill;
        let tip = if is_testing {
            "正在测速…"
        } else {
            match &refresh_target {
                DelayRefreshTarget::SingleNode(_) => "点击刷新此节点延迟",
                DelayRefreshTarget::AllNodes => "点击刷新全部节点延迟",
            }
        };
        div()
            .id(id.into())
            .flex_shrink_0()
            .px_1p5()
            .py_0p5()
            .rounded(px(6.0))
            .tooltip(move |window, cx| Tooltip::new(tip).build(window, cx))
            // Keep `.hover(...)` registered during `is_testing` so GPUI updates hover_state
            // when the pointer leaves before the probe finishes.
            .hover(move |s| if is_testing { s } else { s.bg(hover_fill) })
            .on_mouse_down(MouseButton::Left, |_, _, cx| {
                cx.stop_propagation();
            })
            .on_click(cx.listener(move |this, _, window, cx| {
                cx.stop_propagation();
                if is_testing {
                    return;
                }
                match &refresh_target {
                    DelayRefreshTarget::SingleNode(name) => {
                        this.controller
                            .send(UiCommand::TestSingleNodeDelay(name.clone()));
                    }
                    DelayRefreshTarget::AllNodes => {
                        this.request_test_all_nodes(window, cx);
                    }
                }
            }))
            .child(delay_inner)
            .into_any_element()
    } else {
        div()
            .flex_shrink_0()
            .px_1p5()
            .py_0p5()
            .child(delay_inner)
            .into_any_element()
    }
}

/// Centered empty state: tertiary icon, short title, and one line of guidance.
#[must_use]
pub fn empty_state(
    icon: LucideIcon,
    title: impl Into<SharedString>,
    detail: impl Into<SharedString>,
    cx: &App,
) -> Div {
    let pal = theme::palette(cx);
    v_flex()
        .w_full()
        .py_10()
        .gap(px(6.0))
        .items_center()
        .justify_center()
        .child(
            div()
                .text_color(pal.text_tertiary)
                .child(Icon::new(icon).with_size(Size::Large)),
        )
        .child(
            div()
                .text_size(theme::text_size(theme::TextRole::Nav))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(pal.text_secondary)
                .child(title.into()),
        )
        .child(
            div()
                .text_size(theme::text_size(theme::TextRole::Label))
                .text_color(pal.text_tertiary)
                .child(detail.into()),
        )
}

/// Quiet section heading positioned above a grouped card.
#[must_use]
pub fn section_label(title: impl Into<SharedString>, cx: &App) -> Div {
    div()
        .px_1()
        .text_xs()
        .font_weight(FontWeight::MEDIUM)
        .text_color(cx.theme().muted_foreground)
        .child(title.into())
}

/// Crisp status indicator dot with optional soft outer halo.
#[must_use]
pub fn status_dot(color: Hsla, size_px: f32, halo: bool) -> Div {
    if halo {
        div()
            .flex()
            .items_center()
            .justify_center()
            .size(px(size_px + 8.0))
            .rounded_full()
            .bg(color.opacity(0.22))
            .child(div().size(px(size_px)).rounded_full().bg(color))
    } else {
        div().size(px(size_px)).rounded_full().bg(color)
    }
}

/// Monospace metadata pill (for ports, protocols, latency) with zero border noise.
#[must_use]
pub fn mono_pill(text: impl Into<SharedString>, cx: &App) -> Div {
    div()
        .px_2()
        .py_0p5()
        .rounded(px(6.0))
        .bg(cx.theme().secondary)
        .font(theme::mono_font(cx))
        .text_xs()
        .text_color(cx.theme().muted_foreground)
        .child(text.into())
}

/// Standard modal dialog footer with Cancel & Primary/Danger Confirm actions.
pub fn build_dialog_footer(
    cancel_label: &'static str,
    ok_label: &'static str,
    on_confirm: DialogConfirmFn,
) -> DialogFooter {
    build_dialog_footer_styled(cancel_label, ok_label, false, on_confirm)
}

/// Modal dialog footer supporting destructive danger emphasis for confirmation dialogs.
pub fn build_dialog_footer_styled(
    cancel_label: &'static str,
    ok_label: &'static str,
    danger: bool,
    on_confirm: DialogConfirmFn,
) -> DialogFooter {
    build_dialog_footer_with_cancel(cancel_label, ok_label, danger, None, on_confirm)
}

/// Modal dialog footer allowing custom cleanup when the cancel/close button is clicked.
pub fn build_dialog_footer_with_cancel(
    cancel_label: &'static str,
    ok_label: &'static str,
    danger: bool,
    on_cancel: Option<DialogCancelFn>,
    on_confirm: DialogConfirmFn,
) -> DialogFooter {
    let confirm_btn = Button::new("dialog-ok")
        .label(ok_label)
        .on_click(move |_, window, cx| {
            if on_confirm(window, cx) {
                window.close_dialog(cx);
            }
        });
    let confirm_btn = if danger {
        confirm_btn.danger()
    } else {
        confirm_btn.primary()
    };
    DialogFooter::new()
        .child(
            Button::new("dialog-cancel")
                .label(cancel_label)
                .on_click(move |_, window, cx| {
                    if let Some(cancel) = on_cancel.as_ref() {
                        cancel(window, cx);
                    }
                    window.close_dialog(cx);
                }),
        )
        .child(confirm_btn)
}
