use std::rc::Rc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::dialog::DialogFooter;
use gpui_kit::component::{
    ActiveTheme as _, Icon, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    AnyElement, App, Div, ElementId, FontWeight, Hsla, InteractiveElement as _, IntoElement as _,
    ParentElement as _, SharedString, Styled as _, Window, div, img, px,
};

use crate::region_flag::{flag_asset_path, infer_country_code};
use crate::ui::theme;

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

/// Borderless elevated Bento surface (`rounded 16px`).
/// Uses neutral surface brightness steps in dark mode and clean shadow in light mode.
#[must_use]
pub fn bento_card(cx: &App) -> Div {
    let card = v_flex()
        .w_full()
        .p_5()
        .rounded(px(16.0))
        .bg(cx.theme().group_box);
    if cx.theme().mode.is_dark() {
        card
    } else {
        card.shadow_xs()
    }
}

/// Borderless grouped list container for linear rows separated by subtle hairlines.
#[must_use]
pub fn grouped_card(cx: &App) -> Div {
    let card = v_flex()
        .w_full()
        .rounded(px(16.0))
        .bg(cx.theme().group_box)
        .overflow_hidden();
    if cx.theme().mode.is_dark() {
        card
    } else {
        card.shadow_xs()
    }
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

/// Minimal page header with bold title and optional right-aligned compact actions.
#[must_use]
pub fn page_header(
    id: impl Into<ElementId>,
    title: impl Into<SharedString>,
    actions: Option<AnyElement>,
    cx: &App,
) -> gpui_kit::Stateful<Div> {
    h_flex()
        .id(id)
        .w_full()
        .justify_between()
        .items_center()
        .gap_3()
        .pb_1()
        .child(
            div()
                .text_2xl()
                .font_weight(FontWeight::BOLD)
                .text_color(cx.theme().foreground)
                .child(title.into()),
        )
        .children(actions)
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

/// Rounded icon badge (used for toggle cards, process icons, and action highlights).
#[must_use]
pub fn icon_badge(icon: LucideIcon, bg: Hsla, fg: Hsla, box_px: f32) -> Div {
    div()
        .flex()
        .items_center()
        .justify_center()
        .flex_shrink_0()
        .size(px(box_px))
        .rounded(px(box_px * 0.32))
        .bg(bg)
        .text_color(fg)
        .child(Icon::new(icon).with_size(Size::Small))
}

/// Compact borderless pill for status, protocol, latency, or rule tags.
#[must_use]
pub fn micro_pill(text: impl Into<SharedString>, bg: Hsla, fg: Hsla) -> Div {
    div()
        .px_2()
        .py_0p5()
        .rounded_full()
        .bg(bg)
        .text_xs()
        .font_weight(FontWeight::MEDIUM)
        .text_color(fg)
        .child(text.into())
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

/// Clean grouped setting/list row: leading icon + concise label + trailing control.
#[must_use]
pub fn list_row(
    id: impl Into<ElementId>,
    icon: LucideIcon,
    label: impl Into<SharedString>,
    trailing: AnyElement,
    show_divider: bool,
    cx: &App,
) -> gpui_kit::Stateful<Div> {
    let mut row = h_flex()
        .id(id)
        .w_full()
        .min_h(px(52.0))
        .px_5()
        .py_2p5()
        .justify_between()
        .items_center()
        .gap_4()
        .child(
            h_flex()
                .gap_3()
                .items_center()
                .child(
                    div()
                        .text_color(cx.theme().muted_foreground)
                        .child(Icon::new(icon).with_size(Size::Small)),
                )
                .child(
                    div()
                        .text_sm()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(cx.theme().foreground)
                        .child(label.into()),
                ),
        )
        .child(trailing);

    if show_divider {
        row = row.border_b_1().border_color(theme::hairline_color(cx));
    }
    row
}

/// Minimal empty state using icon + short title + optional action buttons (no prose paragraphs).
#[must_use]
pub fn compact_empty(
    icon: LucideIcon,
    title: impl Into<SharedString>,
    actions: Option<AnyElement>,
    cx: &App,
) -> Div {
    v_flex()
        .w_full()
        .py_10()
        .items_center()
        .justify_center()
        .gap_3()
        .child(
            div()
                .flex()
                .items_center()
                .justify_center()
                .size(px(44.0))
                .rounded_full()
                .bg(cx.theme().secondary)
                .text_color(cx.theme().muted_foreground)
                .child(Icon::new(icon).with_size(Size::Medium)),
        )
        .child(
            div()
                .text_sm()
                .font_weight(FontWeight::MEDIUM)
                .text_color(cx.theme().muted_foreground)
                .child(title.into()),
        )
        .children(actions)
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
                .on_click(|_, window, cx| {
                    window.close_dialog(cx);
                }),
        )
        .child(confirm_btn)
}

/// Full-width pill segmented bar with active accent capsule.
#[must_use]
pub fn pill_bar_shell(cx: &App) -> Div {
    let bar = h_flex()
        .w_full()
        .p_1p5()
        .gap_1p5()
        .rounded_full()
        .bg(cx.theme().group_box)
        .items_center();
    if cx.theme().mode.is_dark() {
        bar
    } else {
        bar.shadow_xs()
    }
}

/// One segment inside a `pill_bar_shell`.
#[must_use]
pub fn pill_segment_el(
    id: impl Into<ElementId>,
    icon: Option<LucideIcon>,
    label: impl Into<SharedString>,
    active: bool,
    cx: &App,
) -> gpui_kit::Stateful<Div> {
    let bg = if active {
        cx.theme().primary
    } else {
        cx.theme().transparent
    };
    let hover_bg = if active {
        cx.theme().primary_hover
    } else {
        cx.theme().secondary
    };
    let fg = if active {
        cx.theme().primary_foreground
    } else {
        cx.theme().muted_foreground
    };

    h_flex()
        .id(id)
        .flex_1()
        .h(px(36.0))
        .px_3()
        .gap_2()
        .rounded_full()
        .items_center()
        .justify_center()
        .bg(bg)
        .text_color(fg)
        .hover(move |s| s.bg(hover_bg))
        .children(icon.map(|ic| Icon::new(ic).with_size(Size::Small).into_any_element()))
        .child(
            div()
                .text_sm()
                .font_weight(if active {
                    FontWeight::SEMIBOLD
                } else {
                    FontWeight::MEDIUM
                })
                .child(label.into()),
        )
}
