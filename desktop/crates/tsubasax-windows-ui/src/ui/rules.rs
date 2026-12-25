use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{ActiveTheme as _, Disableable as _, Sizable as _, Size, h_flex, v_flex};
use gpui_kit::{
    Context, FontWeight, InteractiveElement as _, IntoElement, ParentElement as _, SharedString,
    StatefulInteractiveElement as _, Styled as _, Window, div,
};

use crate::i18n::{TextKey, format_bytes, t};
use crate::model::{OUTBOUND_DIRECT, RulesetCadence};
use crate::runtime::UiCommand;
use crate::ui::TsubasaXAppView;
use crate::ui::components::{
    compact_empty, grouped_card, micro_pill, mono_pill, page_header, section_label, status_dot,
};
use crate::ui::theme;

#[allow(clippy::too_many_lines)]
pub fn render_rules(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;

    let cadence_idx = match snap.config.settings.ruleset_cadence {
        RulesetCadence::Manual => 0,
        RulesetCadence::Daily => 1,
        RulesetCadence::Weekly => 2,
    };

    let actions = h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("rules-cadence-tabs")
                .segmented()
                .with_size(Size::Small)
                .selected_index(cadence_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    let cadence = match *idx {
                        1 => RulesetCadence::Daily,
                        2 => RulesetCadence::Weekly,
                        _ => RulesetCadence::Manual,
                    };
                    this.snapshot.config.settings.ruleset_cadence = cadence;
                    cx.notify();
                    this.controller
                        .send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.ruleset_cadence = cadence;
                        })));
                }))
                .child(Tab::new().label("手动"))
                .child(Tab::new().label("每日"))
                .child(Tab::new().label("每周")),
        )
        .child(
            Button::new("rules-update-all")
                .ghost()
                .with_size(Size::Small)
                .icon(LucideIcon::RefreshCw)
                .tooltip("更新全部规则集")
                .accessibility_label("Update all rulesets")
                .disabled(!snap.proxy_running || snap.busy_message.is_some())
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller.send(UiCommand::UpdateRulesets(None));
                })),
        )
        .child(
            Button::new("rules-add-user")
                .primary()
                .with_size(Size::Small)
                .icon(LucideIcon::Plus)
                .label("添加")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_add_rule_dialog(window, cx);
                })),
        )
        .into_any_element();

    let header = page_header(
        "rules-header",
        t(lang, TextKey::NavRules),
        Some(actions),
        cx,
    );

    let user_rules_section = render_user_rules(view, cx);
    let rulesets_section = render_rulesets(view, cx);

    v_flex()
        .w_full()
        .gap_5()
        .child(header)
        .child(user_rules_section)
        .child(rulesets_section)
}

#[allow(clippy::too_many_lines)]
fn render_user_rules(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let total = snap.config.user_rules.len();
    let gold = theme::gold_accent(cx);
    let green = theme::connected_green(cx);

    let mut card = grouped_card(cx);
    if total == 0 {
        card = card.child(compact_empty(
            LucideIcon::Shield,
            "暂无自定义规则",
            None,
            cx,
        ));
    } else {
        for (idx, rule) in snap.config.user_rules.iter().enumerate() {
            let rule_id = rule.id;
            let rule_pattern = rule.pattern.clone();
            let (out_fill, out_text, out_label) = if rule.reject {
                (
                    cx.theme().danger.opacity(0.16),
                    cx.theme().danger,
                    "REJECT".to_string(),
                )
            } else if rule.outbound == OUTBOUND_DIRECT {
                (green.opacity(0.16), green, "DIRECT".to_string())
            } else {
                (gold.opacity(0.16), gold, rule.outbound.clone())
            };

            let row_id = SharedString::from(format!("user-rule-row-{rule_id}"));
            let toggle_id = SharedString::from(format!("rule-toggle-{rule_id}"));
            let del_id = SharedString::from(format!("rule-del-{rule_id}"));
            let pattern_tip = rule.pattern.clone();
            let mut row = h_flex()
                .id(row_id)
                .w_full()
                .px_5()
                .py_3()
                .justify_between()
                .items_center()
                .gap_3()
                .tooltip(move |window, cx| Tooltip::new(pattern_tip.clone()).build(window, cx))
                .child(
                    h_flex()
                        .min_w_0()
                        .gap_2p5()
                        .items_center()
                        .child(mono_pill(rule.kind.label(), cx))
                        .child(
                            div()
                                .min_w_0()
                                .font(theme::mono_font(cx))
                                .text_sm()
                                .text_color(cx.theme().foreground)
                                .truncate()
                                .child(rule.pattern.clone()),
                        ),
                )
                .child(
                    h_flex()
                        .gap_2p5()
                        .items_center()
                        .flex_shrink_0()
                        .child(micro_pill(out_label, out_fill, out_text))
                        .child(
                            Switch::new(toggle_id)
                                .checked(rule.enabled)
                                .accessibility_label("Toggle rule")
                                .on_change(cx.listener(move |this, checked: &bool, _, _| {
                                    this.controller.send(UiCommand::ToggleRule {
                                        id: rule_id,
                                        enabled: *checked,
                                    });
                                })),
                        )
                        .child(
                            Button::new(del_id)
                                .ghost()
                                .with_size(Size::XSmall)
                                .icon(LucideIcon::Trash)
                                .tooltip("删除规则")
                                .accessibility_label("Delete rule")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    let ctrl = this.controller.clone();
                                    this.confirm_action(
                                        format!("删除规则 \"{rule_pattern}\"？"),
                                        "删除后该自定义分流规则将立即失效。",
                                        "删除规则",
                                        true,
                                        window,
                                        cx,
                                        move || ctrl.send(UiCommand::DeleteRule(rule_id)),
                                    );
                                })),
                        ),
                );

            if idx + 1 < total {
                row = row.border_b_1().border_color(theme::hairline_color(cx));
            }
            card = card.child(row);
        }
    }

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label(format!("自定义规则 · {total}"), cx))
        .child(card)
}

fn render_rulesets(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let total = snap.rulesets.rulesets.len();
    let green = theme::connected_green(cx);

    let mut card = grouped_card(cx);
    if total == 0 {
        card = card.child(compact_empty(
            LucideIcon::HardDrive,
            "启动代理后自动加载规则集",
            None,
            cx,
        ));
    } else {
        for (idx, rs) in snap.rulesets.rulesets.iter().enumerate() {
            let rs_tag = rs.tag.clone();
            let has_error = !rs.last_error.is_empty();
            let dot_color = if has_error {
                cx.theme().danger
            } else if rs.size > 0 || !rs.sha256.is_empty() {
                green
            } else {
                cx.theme().muted_foreground
            };
            let rs_row_id = SharedString::from(format!("ruleset-row-{idx}-{rs_tag}"));
            let rs_btn_id = SharedString::from(format!("rs-update-{idx}-{rs_tag}"));
            let rs_tip = if has_error {
                format!("更新失败：{}", rs.last_error)
            } else {
                format!(
                    "{rs_tag} · {}",
                    format_bytes(u64::try_from(rs.size).unwrap_or(0))
                )
            };

            let mut left_group = h_flex()
                .gap_3()
                .items_center()
                .child(status_dot(dot_color, 7.0, false))
                .child(
                    div()
                        .text_sm()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(cx.theme().foreground)
                        .child(rs.tag.clone()),
                );
            if has_error {
                left_group = left_group.child(micro_pill(
                    "更新失败",
                    cx.theme().danger.opacity(0.16),
                    cx.theme().danger,
                ));
            }

            let mut row = h_flex()
                .id(rs_row_id)
                .w_full()
                .px_5()
                .py_3()
                .justify_between()
                .items_center()
                .gap_3()
                .tooltip(move |window, cx| Tooltip::new(rs_tip.clone()).build(window, cx))
                .child(left_group)
                .child(
                    h_flex()
                        .gap_2p5()
                        .items_center()
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_xs()
                                .text_color(cx.theme().muted_foreground)
                                .child(format_bytes(u64::try_from(rs.size).unwrap_or(0))),
                        )
                        .child(
                            Button::new(rs_btn_id)
                                .ghost()
                                .with_size(Size::XSmall)
                                .icon(LucideIcon::RefreshCw)
                                .tooltip("更新此规则集")
                                .accessibility_label("Update ruleset")
                                .disabled(!snap.proxy_running || snap.busy_message.is_some())
                                .on_click(cx.listener(move |this, _, _, _| {
                                    this.controller
                                        .send(UiCommand::UpdateRulesets(Some(rs_tag.clone())));
                                })),
                        ),
                );

            if idx + 1 < total {
                row = row.border_b_1().border_color(theme::hairline_color(cx));
            }
            card = card.child(row);
        }
    }

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label(format!("社区规则集 · {total}"), cx))
        .child(card)
}
