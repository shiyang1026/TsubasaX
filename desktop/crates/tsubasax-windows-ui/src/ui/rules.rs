use std::cell::Cell;
use std::collections::BTreeSet;
use std::rc::Rc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::checkbox::Checkbox;
use gpui_kit::component::dialog::DialogButtonProps;
use gpui_kit::component::input::{Input, InputState};
use gpui_kit::component::label::Label;
use gpui_kit::component::menu::{ContextMenuExt as _, DropdownMenu as _, PopupMenuItem};
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::select::{Select, SelectEvent, SelectState};
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    Disableable as _, Icon, IndexPath, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    Anchor, AnyElement, AppContext as _, Context, Focusable as _, FontWeight,
    InteractiveElement as _, IntoElement, MouseButton, ParentElement as _, PathPromptOptions,
    SharedString, StatefulInteractiveElement as _, Styled as _, Window, div,
    prelude::FluentBuilder as _, px,
};

use crate::diagnostics::redact_text;
use crate::i18n::format_bytes;
use crate::i18n::{TextKey, t};
use crate::model::{
    AppConfig, CustomRuleSetConfig, CustomRuleSetFormat, GROUP_AI, GROUP_DEFAULT, GROUP_DIRECT_CN,
    OUTBOUND_DIRECT, RuleMatcherKind, RulesetCadence, UserRule, is_valid_custom_ruleset_tag,
    is_valid_ip_cidr,
};
use crate::presentation::is_valid_http_url;
use crate::runtime::UiCommand;
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, empty_state, grouped_card, mono_pill, section_label,
    status_dot, surface_card,
};
use crate::ui::theme::{self, TextRole, text_size};
use crate::ui::{RuleSegment, TsubasaXAppView};

const BUILTIN_RULESETS: [(&str, &str); 3] = [
    ("geosite-cn", "中国大陆常用域名直连"),
    ("geoip-cn", "中国大陆 IP 段直连"),
    ("geosite-ai", "海外 AI 服务专线分流"),
];

#[allow(clippy::too_many_lines)]
pub fn render_toolbar(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let snap = &view.snapshot;
    let lang = snap.config.settings.language;
    let seg_idx = match view.rule_segment {
        RuleSegment::Custom => 0,
        RuleSegment::Rulesets => 1,
        RuleSegment::DnsDiag => 2,
    };

    let trailing = match view.rule_segment {
        RuleSegment::Custom => {
            let weak = cx.entity().downgrade();
            h_flex()
                .gap_2()
                .items_center()
                .child(
                    div().w(px(160.0)).child(
                        Input::new(&view.rule_search_input)
                            .small()
                            .cleanable(true)
                            .prefix(Icon::new(LucideIcon::Search).with_size(Size::XSmall)),
                    ),
                )
                .child(
                    Button::new("rules-add-menu")
                        .primary()
                        .small()
                        .icon(LucideIcon::Plus)
                        .tooltip("添加自定义规则")
                        .accessibility_label("添加自定义规则")
                        .dropdown_menu_with_anchor(Anchor::TopRight, move |menu, _, _| {
                            let w_new = weak.clone();
                            let w_exe = weak.clone();
                            menu.item(
                                PopupMenuItem::new("新建分流规则…")
                                    .icon(Icon::new(LucideIcon::GitBranch))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_new.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.open_rule_editor_dialog(
                                                    None, None, window, cx,
                                                );
                                            });
                                        }
                                    }),
                            )
                            .item(
                                PopupMenuItem::new("选取本地 .exe 程序…")
                                    .icon(Icon::new(LucideIcon::AppWindow))
                                    .on_click(move |_, window, cx| {
                                        if let Some(entity) = w_exe.upgrade() {
                                            entity.update(cx, |this, cx| {
                                                this.prompt_pick_exe_for_rule(window, cx);
                                            });
                                        }
                                    }),
                            )
                        }),
                )
                .into_any_element()
        }
        RuleSegment::Rulesets => {
            let cadence_idx = match snap.config.settings.ruleset_cadence {
                RulesetCadence::Manual => 0,
                RulesetCadence::Daily => 1,
                RulesetCadence::Weekly => 2,
            };
            h_flex()
                .gap_2()
                .items_center()
                .child(
                    TabBar::new("rules-cadence-tabs")
                        .segmented()
                        .small()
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
                    Button::new("rules-add-custom-ruleset")
                        .outline()
                        .small()
                        .icon(LucideIcon::Plus)
                        .label("添加规则集")
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.open_custom_ruleset_editor_dialog(None, window, cx);
                        })),
                )
                .child(
                    Button::new("rules-update-all")
                        .ghost()
                        .small()
                        .icon(LucideIcon::RefreshCw)
                        .label("同步全部")
                        .tooltip("同步全部内置与自定义规则集")
                        .accessibility_label("同步全部规则集")
                        .disabled(snap.busy_message.is_some())
                        .on_click(cx.listener(|this, _, _, _| {
                            if this.snapshot.config.custom_rule_sets.is_empty()
                                && this.snapshot.proxy_running
                            {
                                this.controller.send(UiCommand::UpdateRulesets(None));
                            } else {
                                this.controller.send(UiCommand::SyncCustomRulesets(None));
                            }
                        })),
                )
                .into_any_element()
        }
        RuleSegment::DnsDiag => h_flex()
            .gap_2()
            .items_center()
            .child(
                div().w(px(160.0)).child(
                    Input::new(&view.dns_decision_search_input)
                        .small()
                        .cleanable(true)
                        .prefix(Icon::new(LucideIcon::Search).with_size(Size::XSmall)),
                ),
            )
            .child(
                Button::new("dns-diag-refresh")
                    .ghost()
                    .small()
                    .icon(LucideIcon::RefreshCw)
                    .label("刷新")
                    .disabled(!snap.proxy_running)
                    .on_click(cx.listener(|this, _, _, cx| {
                        let q = this
                            .dns_decision_search_input
                            .read(cx)
                            .value()
                            .trim()
                            .to_string();
                        this.controller.send(UiCommand::RefreshDnsDecisions {
                            query: (!q.is_empty()).then_some(q),
                        });
                    })),
            )
            .child(
                Button::new("dns-diag-clear")
                    .ghost()
                    .small()
                    .icon(LucideIcon::Trash)
                    .label("清空")
                    .disabled(snap.dns_decisions.decisions.is_empty())
                    .on_click(cx.listener(|this, _, _, _| {
                        this.controller.send(UiCommand::ClearDnsDecisions);
                    })),
            )
            .into_any_element(),
    };

    h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("rules-segment-tabs")
                .segmented()
                .small()
                .selected_index(seg_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    let next = match *idx {
                        1 => RuleSegment::Rulesets,
                        2 => RuleSegment::DnsDiag,
                        _ => RuleSegment::Custom,
                    };
                    if this.rule_segment != next {
                        this.rule_segment = next;
                        if next == RuleSegment::DnsDiag && this.snapshot.proxy_running {
                            this.controller
                                .send(UiCommand::RefreshDnsDecisions { query: None });
                        }
                        cx.notify();
                    }
                }))
                .child(Tab::new().label(t(lang, TextKey::RulesTabCustom)))
                .child(Tab::new().label(t(lang, TextKey::RulesTabRuleSets)))
                .child(Tab::new().label(t(lang, TextKey::RulesTabDnsLog))),
        )
        .child(trailing)
        .into_any_element()
}

pub fn render_rules(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    match view.rule_segment {
        RuleSegment::Custom => render_custom_rules_tab(view, cx).into_any_element(),
        RuleSegment::Rulesets => render_rulesets_tab(view, cx).into_any_element(),
        RuleSegment::DnsDiag => render_dns_diag_tab(view, cx).into_any_element(),
    }
}

#[allow(clippy::too_many_lines)]
fn render_custom_rules_tab(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let total = snap.config.user_rules.len();
    let enabled_count = snap.config.user_rules.iter().filter(|r| r.enabled).count();
    let query = view
        .rule_search_input
        .read(cx)
        .value()
        .trim()
        .to_ascii_lowercase();

    let filtered: Vec<(usize, &UserRule)> = snap
        .config
        .user_rules
        .iter()
        .enumerate()
        .filter(|(_, rule)| {
            if query.is_empty() {
                return true;
            }
            let kind_zh = rule_kind_zh(rule.kind);
            let action_text = if rule.reject {
                "拦截 reject"
            } else if rule.outbound == OUTBOUND_DIRECT {
                "直连 direct"
            } else {
                rule.outbound.as_str()
            };
            rule.pattern.to_ascii_lowercase().contains(&query)
                || rule.note.to_ascii_lowercase().contains(&query)
                || rule.outbound.to_ascii_lowercase().contains(&query)
                || kind_zh.to_ascii_lowercase().contains(&query)
                || rule.kind.label().to_ascii_lowercase().contains(&query)
                || action_text.to_ascii_lowercase().contains(&query)
        })
        .collect();

    let table_header = h_flex()
        .w_full()
        .h(px(30.0))
        .px(px(16.0))
        .gap(px(12.0))
        .items_center()
        .border_b_1()
        .border_color(pal.separator)
        .text_size(text_size(TextRole::Caption))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(pal.text_secondary)
        .child(div().w(px(22.0)).flex_shrink_0())
        .child(
            div()
                .w(px(24.0))
                .flex_shrink_0()
                .flex()
                .justify_end()
                .child("#"),
        )
        .child(div().w(px(74.0)).flex_shrink_0().child("类型"))
        .child(div().flex_1().min_w_0().child("匹配条件"))
        .child(div().w(px(96.0)).flex_shrink_0().child("备注"))
        .child(div().w(px(92.0)).flex_shrink_0().child("出口动作"))
        .child(
            div()
                .w(px(88.0))
                .flex_shrink_0()
                .flex()
                .justify_end()
                .child("操作"),
        );

    let is_filtered = !query.is_empty();
    let body = if filtered.is_empty() {
        let title = if total == 0 {
            "暂无自定义规则"
        } else {
            "无匹配规则"
        };
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .items_center()
            .justify_center()
            .child(empty_state(
                LucideIcon::GitBranch,
                title,
                "点击右上角 + 添加域名、网段或应用程序分流规则",
                cx,
            ))
            .into_any_element()
    } else {
        let mut rows = v_flex().w_full();
        for (display_idx, (orig_idx, rule)) in filtered.into_iter().enumerate() {
            rows = rows.child(render_rule_row(
                rule,
                orig_idx,
                total,
                display_idx % 2 == 1,
                is_filtered,
                cx,
            ));
        }
        div()
            .id("rules-table-scroll")
            .flex_1()
            .min_h_0()
            .overflow_y_scrollbar()
            .child(rows)
            .into_any_element()
    };

    let card = grouped_card(cx)
        .h_full()
        .min_h_0()
        .child(table_header)
        .child(body);

    let (ready_count, total_size) = builtin_rulesets_summary(snap);
    let footer = h_flex()
        .w_full()
        .h(px(32.0))
        .px(px(16.0))
        .items_center()
        .justify_between()
        .gap_3()
        .border_t_1()
        .border_color(pal.separator)
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(format!(
                    "{total} 条规则 · {enabled_count} 条生效 · 按序号自上而下匹配"
                )),
        )
        .child(
            Button::new("rules-footer-rulesets")
                .ghost()
                .xsmall()
                .label(format!(
                    "内置规则集 {ready_count}/3 已就绪（{}）",
                    format_bytes(total_size)
                ))
                .on_click(cx.listener(|this, _, _, cx| {
                    this.rule_segment = RuleSegment::Rulesets;
                    cx.notify();
                })),
        );

    card.child(footer)
}

#[allow(clippy::too_many_lines)]
fn render_rule_row(
    rule: &UserRule,
    orig_idx: usize,
    total: usize,
    is_zebra: bool,
    is_filtered: bool,
    cx: &mut Context<TsubasaXAppView>,
) -> AnyElement {
    let pal = theme::palette(cx);
    let rule_id = rule.id;
    let can_move_up = orig_idx > 0 && !is_filtered;
    let can_move_down = orig_idx + 1 < total && !is_filtered;

    let (action_dot, action_text_color, action_label) = if rule.reject {
        (pal.danger, pal.danger, "拦截".to_string())
    } else if rule.outbound == OUTBOUND_DIRECT || rule.outbound == GROUP_DIRECT_CN {
        let label = if rule.outbound == OUTBOUND_DIRECT {
            "直连".to_string()
        } else {
            rule.outbound.clone()
        };
        (pal.text_tertiary, pal.text_secondary, label)
    } else {
        (pal.brand, pal.text_primary, rule.outbound.clone())
    };

    let row_id = SharedString::from(format!("rule-row-{rule_id}"));
    let check_id = SharedString::from(format!("rule-enable-{rule_id}"));
    let pattern_id = SharedString::from(format!("rule-pattern-{rule_id}"));
    let up_id = SharedString::from(format!("rule-up-{rule_id}"));
    let down_id = SharedString::from(format!("rule-down-{rule_id}"));
    let edit_id = SharedString::from(format!("rule-edit-{rule_id}"));
    let del_id = SharedString::from(format!("rule-del-{rule_id}"));

    let pattern_tip = rule.pattern.clone();
    let note_text = if rule.note.trim().is_empty() {
        "—".to_string()
    } else {
        rule.note.clone()
    };
    let is_process = rule.kind == RuleMatcherKind::ProcessName;
    let rule_for_edit = rule.clone();
    let rule_for_menu = rule.clone();
    let hover_bg = pal.subtle_fill;

    let row = h_flex()
        .id(row_id)
        .w_full()
        .h(px(36.0))
        .px(px(16.0))
        .gap(px(12.0))
        .items_center()
        .when(is_zebra, |el| el.bg(pal.zebra))
        .hover(move |s| s.bg(hover_bg))
        .child(
            div()
                .w(px(22.0))
                .flex_shrink_0()
                .flex()
                .items_center()
                .on_mouse_down(MouseButton::Left, |_, _, cx| {
                    cx.stop_propagation();
                })
                .child(
                    Checkbox::new(check_id)
                        .small()
                        .checked(rule.enabled)
                        .accessibility_label(format!("启用规则 {}", rule.pattern))
                        .on_change(cx.listener(move |this, checked: &bool, _, _| {
                            this.controller.send(UiCommand::ToggleRule {
                                id: rule_id,
                                enabled: *checked,
                            });
                        })),
                ),
        )
        .child(
            div()
                .w(px(24.0))
                .flex_shrink_0()
                .flex()
                .justify_end()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Label))
                .text_color(pal.text_tertiary)
                .when(!rule.enabled, |el| el.opacity(0.62))
                .child((orig_idx + 1).to_string()),
        )
        .child(
            div()
                .w(px(74.0))
                .flex_shrink_0()
                .truncate()
                .text_size(text_size(TextRole::Body))
                .font_weight(if is_process {
                    FontWeight::MEDIUM
                } else {
                    FontWeight::NORMAL
                })
                .text_color(if is_process {
                    pal.text_primary
                } else {
                    pal.text_secondary
                })
                .when(!rule.enabled, |el| el.opacity(0.62))
                .child(rule_kind_zh(rule.kind)),
        )
        .child(
            div()
                .id(pattern_id)
                .flex_1()
                .min_w_0()
                .truncate()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::CardTitle))
                .font_weight(FontWeight::MEDIUM)
                .text_color(if rule.enabled {
                    pal.text_primary
                } else {
                    pal.text_tertiary
                })
                .when(!rule.enabled, |el| el.opacity(0.62))
                .tooltip(move |window, cx| Tooltip::new(pattern_tip.clone()).build(window, cx))
                .child(rule.pattern.clone()),
        )
        .child(
            div()
                .w(px(96.0))
                .flex_shrink_0()
                .truncate()
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_tertiary)
                .when(!rule.enabled, |el| el.opacity(0.62))
                .child(note_text),
        )
        .child(
            h_flex()
                .w(px(92.0))
                .flex_shrink_0()
                .min_w_0()
                .items_center()
                .gap(px(6.0))
                .when(!rule.enabled, |el| el.opacity(0.62))
                .child(status_dot(action_dot, 6.0, false).flex_shrink_0())
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(text_size(TextRole::Body))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(action_text_color)
                        .child(action_label),
                ),
        )
        .child(
            h_flex()
                .w(px(88.0))
                .flex_shrink_0()
                .justify_end()
                .items_center()
                .gap(px(2.0))
                .on_mouse_down(MouseButton::Left, |_, _, cx| {
                    cx.stop_propagation();
                })
                .child(
                    Button::new(up_id)
                        .ghost()
                        .xsmall()
                        .icon(LucideIcon::ChevronUp)
                        .tooltip(if is_filtered {
                            "清空搜索后可调整规则顺序"
                        } else {
                            "上移优先级"
                        })
                        .accessibility_label("上移优先级")
                        .disabled(!can_move_up)
                        .on_click(cx.listener(move |this, _, _, _| {
                            this.controller.send(UiCommand::MoveRule {
                                id: rule_id,
                                offset: -1,
                            });
                        })),
                )
                .child(
                    Button::new(down_id)
                        .ghost()
                        .xsmall()
                        .icon(LucideIcon::ChevronDown)
                        .tooltip(if is_filtered {
                            "清空搜索后可调整规则顺序"
                        } else {
                            "下移优先级"
                        })
                        .accessibility_label("下移优先级")
                        .disabled(!can_move_down)
                        .on_click(cx.listener(move |this, _, _, _| {
                            this.controller.send(UiCommand::MoveRule {
                                id: rule_id,
                                offset: 1,
                            });
                        })),
                )
                .child(
                    Button::new(edit_id)
                        .ghost()
                        .xsmall()
                        .icon(LucideIcon::Pencil)
                        .tooltip("编辑规则…")
                        .accessibility_label("编辑规则")
                        .on_click(cx.listener(move |this, _, window, cx| {
                            this.open_rule_editor_dialog(
                                Some(rule_for_edit.clone()),
                                None,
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
                        .tooltip("删除")
                        .accessibility_label("删除规则")
                        .on_click(cx.listener(move |this, _, _, _| {
                            this.controller.send(UiCommand::DeleteRule(rule_id));
                        })),
                ),
        );

    let weak = cx.entity().downgrade();
    row.context_menu(move |menu, _, _| {
        let w_edit = weak.clone();
        let w_up = weak.clone();
        let w_down = weak.clone();
        let w_del = weak.clone();
        let edit_target = rule_for_menu.clone();
        menu.item(
            PopupMenuItem::new("编辑规则…")
                .icon(Icon::new(LucideIcon::Pencil))
                .on_click(move |_, window, cx| {
                    if let Some(entity) = w_edit.upgrade() {
                        entity.update(cx, |this, cx| {
                            this.open_rule_editor_dialog(
                                Some(edit_target.clone()),
                                None,
                                window,
                                cx,
                            );
                        });
                    }
                }),
        )
        .item(
            PopupMenuItem::new("上移优先级")
                .icon(Icon::new(LucideIcon::ChevronUp))
                .disabled(!can_move_up)
                .on_click(move |_, _, cx| {
                    if let Some(entity) = w_up.upgrade() {
                        entity.update(cx, |this, _| {
                            this.controller.send(UiCommand::MoveRule {
                                id: rule_id,
                                offset: -1,
                            });
                        });
                    }
                }),
        )
        .item(
            PopupMenuItem::new("下移优先级")
                .icon(Icon::new(LucideIcon::ChevronDown))
                .disabled(!can_move_down)
                .on_click(move |_, _, cx| {
                    if let Some(entity) = w_down.upgrade() {
                        entity.update(cx, |this, _| {
                            this.controller.send(UiCommand::MoveRule {
                                id: rule_id,
                                offset: 1,
                            });
                        });
                    }
                }),
        )
        .separator()
        .item(
            PopupMenuItem::new("删除")
                .icon(Icon::new(LucideIcon::Trash))
                .danger()
                .on_click(move |_, _, cx| {
                    if let Some(entity) = w_del.upgrade() {
                        entity.update(cx, |this, _| {
                            this.controller.send(UiCommand::DeleteRule(rule_id));
                        });
                    }
                }),
        )
    })
    .into_any_element()
}

#[allow(clippy::too_many_lines)]
fn render_rulesets_tab(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let mut card = grouped_card(cx);
    let total = BUILTIN_RULESETS.len();

    for (idx, (tag, desc)) in BUILTIN_RULESETS.iter().enumerate() {
        let record = snap.rulesets.rulesets.iter().find(|r| r.tag == *tag);
        let has_error = record.is_some_and(|r| !r.last_error.is_empty());
        let is_ready = record.is_some_and(|r| r.size > 0 || !r.sha256.is_empty());
        let dot_color = if has_error {
            pal.danger
        } else if is_ready {
            pal.connected
        } else {
            pal.text_tertiary
        };

        let error_badge = record.filter(|r| !r.last_error.is_empty()).map(|r| {
            let err_msg = r.last_error.clone();
            let err_id = SharedString::from(format!("ruleset-err-{tag}"));
            div()
                .id(err_id)
                .flex_shrink_0()
                .text_color(pal.danger)
                .tooltip(move |window, cx| Tooltip::new(err_msg.clone()).build(window, cx))
                .child(Icon::new(LucideIcon::TriangleAlert).with_size(Size::XSmall))
        });

        let status_meta = if let Some(rec) = record.filter(|_| is_ready) {
            let size_text = format_bytes(u64::try_from(rec.size).unwrap_or(0));
            let time_text = if rec.updated_at.trim().is_empty() {
                "已就绪".to_string()
            } else {
                format_ruleset_updated_at(&rec.updated_at)
            };
            h_flex()
                .items_center()
                .gap_2()
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(size_text),
                )
                .child(
                    div()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .child(time_text),
                )
                .into_any_element()
        } else {
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child("核心启动后自动加载")
                .into_any_element()
        };

        let row_id = SharedString::from(format!("ruleset-row-{tag}"));
        let btn_id = SharedString::from(format!("ruleset-update-{tag}"));
        let target_tag = (*tag).to_string();

        let row = h_flex()
            .id(row_id)
            .w_full()
            .px(px(16.0))
            .py(px(13.0))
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
                    .child(status_dot(dot_color, 7.0, false).flex_shrink_0())
                    .child(
                        v_flex()
                            .min_w_0()
                            .gap(px(2.0))
                            .child(
                                h_flex()
                                    .items_center()
                                    .gap_1p5()
                                    .child(
                                        div()
                                            .font(theme::mono_font(cx))
                                            .text_size(text_size(TextRole::CardTitle))
                                            .font_weight(FontWeight::SEMIBOLD)
                                            .text_color(pal.text_primary)
                                            .child(*tag),
                                    )
                                    .children(error_badge),
                            )
                            .child(
                                div()
                                    .text_size(text_size(TextRole::Label))
                                    .text_color(pal.text_secondary)
                                    .child(*desc),
                            ),
                    ),
            )
            .child(
                h_flex()
                    .flex_shrink_0()
                    .items_center()
                    .gap_3()
                    .child(status_meta)
                    .child(
                        Button::new(btn_id)
                            .outline()
                            .xsmall()
                            .label("更新")
                            .disabled(!snap.proxy_running || snap.busy_message.is_some())
                            .on_click(cx.listener(move |this, _, _, _| {
                                this.controller
                                    .send(UiCommand::UpdateRulesets(Some(target_tag.clone())));
                            })),
                    ),
            );

        card = card.child(row);
    }

    let custom_sets = &snap.config.custom_rule_sets;
    let mut custom_card = grouped_card(cx);
    if custom_sets.is_empty() {
        custom_card = custom_card.child(
            div()
                .w_full()
                .px(px(16.0))
                .py(px(18.0))
                .text_size(text_size(TextRole::Body))
                .text_color(pal.text_tertiary)
                .child(
                    "暂无自定义远程规则集，点击右上角「添加规则集」导入 sing-box .srs 或 JSON source 规则集。",
                ),
        );
    } else {
        let total_custom = custom_sets.len();
        for (idx, rs) in custom_sets.iter().enumerate() {
            let rs_id = rs.id;
            let rs_tag = rs.tag.clone();
            let rs_tag_sync = rs.tag.clone();
            let rs_tag_del = rs.tag.clone();
            let rs_for_edit = rs.clone();
            let record = snap.rulesets.rulesets.iter().find(|r| r.tag == rs.tag);
            let live_err = snap
                .custom_ruleset_errors
                .get(&rs.tag)
                .cloned()
                .or_else(|| {
                    record
                        .filter(|r| !r.last_error.is_empty())
                        .map(|r| r.last_error.clone())
                });
            let is_ready = record.is_some_and(|r| r.size > 0 || !r.sha256.is_empty());
            let dot_color = if live_err.is_some() {
                pal.danger
            } else if !rs.enabled {
                pal.text_tertiary
            } else if is_ready {
                pal.connected
            } else {
                pal.warning
            };
            let format_label = match rs.format {
                CustomRuleSetFormat::Auto => "自动",
                CustomRuleSetFormat::Binary => "SRS",
                CustomRuleSetFormat::Source => "JSON",
            };
            let action_label = if rs.reject {
                "拦截".to_string()
            } else if rs.outbound == OUTBOUND_DIRECT {
                "直连".to_string()
            } else {
                rs.outbound.clone()
            };
            let status_text = if let Some(err) = live_err.as_ref() {
                format!("失败：{err}")
            } else if let Some(rec) = record.filter(|_| is_ready) {
                let sz = format_bytes(u64::try_from(rec.size).unwrap_or(0));
                if rec.updated_at.trim().is_empty() {
                    format!("已缓存 · {sz}")
                } else {
                    format!("{sz} · {}", format_ruleset_updated_at(&rec.updated_at))
                }
            } else {
                "尚未同步（点击刷新下载编译）".to_string()
            };

            let row = h_flex()
                .id(SharedString::from(format!("custom-ruleset-row-{rs_id}")))
                .w_full()
                .px(px(16.0))
                .py(px(12.0))
                .items_center()
                .justify_between()
                .gap_3()
                .when(idx + 1 < total_custom, |el| {
                    el.border_b_1().border_color(pal.separator)
                })
                .child(
                    h_flex()
                        .min_w_0()
                        .flex_1()
                        .items_center()
                        .gap_3()
                        .child(status_dot(dot_color, 7.0, false).flex_shrink_0())
                        .child(
                            v_flex()
                                .min_w_0()
                                .flex_1()
                                .gap(px(2.0))
                                .when(!rs.enabled, |el| el.opacity(0.6))
                                .child(
                                    h_flex()
                                        .items_center()
                                        .gap_1p5()
                                        .child(
                                            div()
                                                .font(theme::mono_font(cx))
                                                .text_size(text_size(TextRole::CardTitle))
                                                .font_weight(FontWeight::SEMIBOLD)
                                                .text_color(pal.text_primary)
                                                .child(rs_tag),
                                        )
                                        .child(mono_pill(format_label, cx))
                                        .child(mono_pill(action_label, cx)),
                                )
                                .child(
                                    div()
                                        .w_full()
                                        .truncate()
                                        .font(theme::mono_font(cx))
                                        .text_size(text_size(TextRole::Caption))
                                        .text_color(pal.text_tertiary)
                                        .child(redact_text(&rs.url)),
                                )
                                .child(
                                    div()
                                        .w_full()
                                        .truncate()
                                        .text_size(text_size(TextRole::Caption))
                                        .text_color(if live_err.is_some() {
                                            pal.danger
                                        } else {
                                            pal.text_secondary
                                        })
                                        .child(status_text),
                                ),
                        ),
                )
                .child(
                    h_flex()
                        .flex_shrink_0()
                        .items_center()
                        .gap_1p5()
                        .child(
                            Button::new(SharedString::from(format!("custom-rs-sync-{rs_id}")))
                                .outline()
                                .xsmall()
                                .icon(LucideIcon::RefreshCw)
                                .tooltip("立即同步此规则集")
                                .accessibility_label("同步规则集")
                                .disabled(snap.busy_message.is_some())
                                .on_click(cx.listener(move |this, _, _, _| {
                                    this.controller.send(UiCommand::SyncCustomRulesets(Some(
                                        rs_tag_sync.clone(),
                                    )));
                                })),
                        )
                        .child(
                            Button::new(SharedString::from(format!("custom-rs-edit-{rs_id}")))
                                .ghost()
                                .xsmall()
                                .icon(LucideIcon::Pencil)
                                .tooltip("编辑规则集")
                                .accessibility_label("编辑规则集")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.open_custom_ruleset_editor_dialog(
                                        Some(rs_for_edit.clone()),
                                        window,
                                        cx,
                                    );
                                })),
                        )
                        .child(
                            Button::new(SharedString::from(format!("custom-rs-del-{rs_id}")))
                                .ghost()
                                .xsmall()
                                .icon(Icon::new(LucideIcon::Trash).text_color(pal.danger))
                                .tooltip("删除规则集")
                                .accessibility_label("删除规则集")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    let ctrl = this.controller.clone();
                                    this.confirm_action(
                                        format!("删除自定义规则集「{rs_tag_del}」？"),
                                        "将移除该规则集配置及本地缓存的 .srs/.json 文件。",
                                        "删除规则集",
                                        true,
                                        window,
                                        cx,
                                        move || {
                                            ctrl.send(UiCommand::DeleteCustomRuleSet(rs_id));
                                        },
                                    );
                                })),
                        ),
                );
            custom_card = custom_card.child(row);
        }
    }

    div()
        .id("rulesets-tab-scroll")
        .flex_1()
        .min_h_0()
        .overflow_y_scrollbar()
        .child(
            v_flex()
                .w_full()
                .gap(px(16.0))
                .child(
                    v_flex()
                        .w_full()
                        .gap(px(6.0))
                        .child(section_label("内置规则集", cx))
                        .child(card),
                )
                .child(
                    v_flex()
                        .w_full()
                        .gap(px(6.0))
                        .child(section_label(
                            "自定义远程规则集（支持 sing-box .srs / JSON source）",
                            cx,
                        ))
                        .child(custom_card),
                ),
        )
}

#[allow(clippy::too_many_lines)]
fn render_dns_diag_tab(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let pal = theme::palette(cx);
    let net_idx = usize::from(view.rule_try_network_udp);

    let try_bar = h_flex()
        .w_full()
        .items_center()
        .gap_2()
        .child(
            div().flex_1().min_w_0().child(
                Input::new(&view.rule_try_domain_input)
                    .small()
                    .cleanable(true)
                    .prefix(Icon::new(LucideIcon::Globe).with_size(Size::XSmall)),
            ),
        )
        .child(
            TabBar::new("rule-try-network")
                .segmented()
                .small()
                .selected_index(net_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    this.rule_try_network_udp = *idx == 1;
                    cx.notify();
                }))
                .child(Tab::new().label("TCP"))
                .child(Tab::new().label("UDP")),
        )
        .child(
            Button::new("rule-try-run")
                .primary()
                .small()
                .label("试算")
                .disabled(!snap.proxy_running)
                .on_click(cx.listener(|this, _, _, cx| {
                    this.submit_rule_try(cx);
                })),
        );

    let try_result_view = match snap.rule_try_result.as_ref() {
        None => div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.text_tertiary)
            .child(if snap.proxy_running {
                "输入域名或 IP 并点击「试算」，即可在内存中模拟当前路由与 DNS 规则命中结果。"
            } else {
                "请先启动代理核心，再进行域名规则试算与 DNS 决策查看。"
            })
            .into_any_element(),
        Some(Err(err)) => div()
            .text_size(text_size(TextRole::Body))
            .text_color(pal.danger)
            .child(err.clone())
            .into_any_element(),
        Some(Ok(res)) => {
            let target_domain = res.domain.clone();
            let chain_text = if res.chain.is_empty() {
                if res.action.eq_ignore_ascii_case("reject") {
                    "REJECT（拦截）".to_string()
                } else {
                    "—".to_string()
                }
            } else {
                res.chain.join(" › ")
            };
            let rule_badge = if res.matched {
                format!("命中规则 #{} · {}", res.rule_index, res.rule)
            } else {
                format!("兜底规则 · {}", res.rule)
            };
            let dns_summary = if res.dns_server.is_empty() {
                "—".to_string()
            } else if res.dns_rule.is_empty() {
                res.dns_server.clone()
            } else {
                format!("{}（{}）", res.dns_server, res.dns_rule)
            };
            v_flex()
                .w_full()
                .p(px(12.0))
                .gap(px(8.0))
                .rounded(px(10.0))
                .bg(pal.inset_fill)
                .border_1()
                .border_color(pal.separator)
                .child(
                    h_flex()
                        .w_full()
                        .items_center()
                        .justify_between()
                        .gap_2()
                        .child(
                            h_flex()
                                .items_center()
                                .gap_2()
                                .min_w_0()
                                .child(mono_pill(res.mode.clone(), cx))
                                .child(
                                    div()
                                        .min_w_0()
                                        .truncate()
                                        .font(theme::mono_font(cx))
                                        .text_size(text_size(TextRole::Body))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(pal.text_primary)
                                        .child(rule_badge),
                                ),
                        )
                        .when(!target_domain.is_empty(), |row| {
                            row.child(
                                Button::new("rule-try-create-override")
                                    .outline()
                                    .xsmall()
                                    .icon(LucideIcon::Plus)
                                    .label("建覆写规则…")
                                    .on_click(cx.listener(move |this, _, window, cx| {
                                        this.open_rule_editor_for_domain(
                                            target_domain.clone(),
                                            window,
                                            cx,
                                        );
                                    })),
                            )
                        }),
                )
                .child(
                    h_flex()
                        .w_full()
                        .items_center()
                        .justify_between()
                        .gap_3()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .child(
                            div()
                                .min_w_0()
                                .truncate()
                                .text_color(pal.text_secondary)
                                .child(format!("出站链路：{chain_text}")),
                        )
                        .child(
                            div()
                                .flex_shrink_0()
                                .text_color(pal.text_tertiary)
                                .child(format!("DNS：{dns_summary}")),
                        ),
                )
                .into_any_element()
        }
    };

    let try_card = surface_card(cx)
        .gap(px(10.0))
        .child(section_label("域名规则试算", cx))
        .child(try_bar)
        .child(try_result_view);

    let filter = view
        .dns_decision_search_input
        .read(cx)
        .value()
        .trim()
        .to_ascii_lowercase();
    let decisions: Vec<_> = snap
        .dns_decisions
        .decisions
        .iter()
        .filter(|d| {
            if filter.is_empty() {
                return true;
            }
            d.domain.to_ascii_lowercase().contains(&filter)
                || d.server.to_ascii_lowercase().contains(&filter)
                || d.matched_rule.to_ascii_lowercase().contains(&filter)
                || d.outbound.to_ascii_lowercase().contains(&filter)
                || d.resolved_outbound.to_ascii_lowercase().contains(&filter)
        })
        .collect();

    let dns_header = h_flex()
        .w_full()
        .h(px(30.0))
        .px(px(14.0))
        .gap(px(10.0))
        .items_center()
        .border_b_1()
        .border_color(pal.separator)
        .text_size(text_size(TextRole::Caption))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(pal.text_secondary)
        .child(div().w(px(62.0)).flex_shrink_0().child("时间"))
        .child(div().flex_1().min_w_0().child("域名"))
        .child(div().w(px(44.0)).flex_shrink_0().child("类型"))
        .child(div().w(px(96.0)).flex_shrink_0().child("解析器"))
        .child(div().w(px(130.0)).flex_shrink_0().child("结果"))
        .child(div().w(px(120.0)).flex_shrink_0().child("命中 / 出口"))
        .child(
            div()
                .w(px(68.0))
                .flex_shrink_0()
                .flex()
                .justify_end()
                .child("操作"),
        );

    let dns_body = if decisions.is_empty() {
        div()
            .flex_1()
            .min_h(px(160.0))
            .flex()
            .items_center()
            .justify_center()
            .child(empty_state(
                LucideIcon::Globe,
                if snap.proxy_running {
                    "暂无近期 DNS 决策记录"
                } else {
                    "代理未运行"
                },
                "点击右上角「刷新」拉取核心近期 DNS 解析与分流决策",
                cx,
            ))
            .into_any_element()
    } else {
        let mut rows = v_flex().w_full();
        for (idx, item) in decisions.iter().enumerate() {
            let domain = item.domain.clone();
            let time_short = item
                .timestamp
                .split_once('T')
                .map_or(item.timestamp.as_str(), |(_, rest)| {
                    rest.get(..8).unwrap_or(rest)
                })
                .to_string();
            let answers = if item.answers.is_empty() {
                item.rcode.clone()
            } else {
                item.answers.join(", ")
            };
            let outbound_text = if !item.resolved_outbound.is_empty() {
                item.resolved_outbound.clone()
            } else if !item.outbound.is_empty() {
                item.outbound.clone()
            } else if !item.action.is_empty() {
                item.action.clone()
            } else {
                "—".to_string()
            };
            let server_color = if item.is_fakeip {
                pal.brand
            } else {
                pal.text_secondary
            };

            let row = h_flex()
                .id(SharedString::from(format!("dns-dec-row-{}", item.id)))
                .w_full()
                .h(px(34.0))
                .px(px(14.0))
                .gap(px(10.0))
                .items_center()
                .when(idx % 2 == 1, |el| el.bg(pal.inset_fill))
                .border_b_1()
                .border_color(pal.separator)
                .child(
                    div()
                        .w(px(62.0))
                        .flex_shrink_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .child(time_short),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Label))
                        .text_color(pal.text_primary)
                        .child(item.domain.clone()),
                )
                .child(
                    div()
                        .w(px(44.0))
                        .flex_shrink_0()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .child(item.query_type.clone()),
                )
                .child(
                    div()
                        .w(px(96.0))
                        .flex_shrink_0()
                        .truncate()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(server_color)
                        .child(item.server.clone()),
                )
                .child(
                    div()
                        .w(px(130.0))
                        .flex_shrink_0()
                        .truncate()
                        .font(theme::mono_font(cx))
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(answers),
                )
                .child(
                    div()
                        .w(px(120.0))
                        .flex_shrink_0()
                        .truncate()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_primary)
                        .child(outbound_text),
                )
                .child(
                    div()
                        .w(px(68.0))
                        .flex_shrink_0()
                        .flex()
                        .justify_end()
                        .child(
                            Button::new(SharedString::from(format!("dns-dec-rule-{}", item.id)))
                                .ghost()
                                .xsmall()
                                .label("建规则")
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.open_rule_editor_for_domain(domain.clone(), window, cx);
                                })),
                        ),
                );
            rows = rows.child(row);
        }
        div()
            .id("dns-decisions-scroll")
            .flex_1()
            .min_h_0()
            .overflow_y_scrollbar()
            .child(rows)
            .into_any_element()
    };

    let dns_card = grouped_card(cx)
        .flex_1()
        .min_h_0()
        .child(dns_header)
        .child(dns_body)
        .child(
            h_flex()
                .w_full()
                .h(px(30.0))
                .px(px(14.0))
                .items_center()
                .justify_between()
                .border_t_1()
                .border_color(pal.separator)
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(format!(
                    "共 {} / {} 条记录（按时间倒序）",
                    decisions.len(),
                    snap.dns_decisions.capacity
                )),
        );

    v_flex()
        .w_full()
        .h_full()
        .min_h_0()
        .gap(px(14.0))
        .child(try_card)
        .child(dns_card)
}

impl TsubasaXAppView {
    pub fn submit_rule_try(&self, cx: &mut Context<Self>) {
        let raw = self
            .rule_try_domain_input
            .read(cx)
            .value()
            .trim()
            .to_string();
        if raw.is_empty() {
            return;
        }
        let (domain, ip) = if raw.parse::<std::net::IpAddr>().is_ok() {
            (String::new(), raw)
        } else {
            (raw, String::new())
        };
        let network = if self.rule_try_network_udp {
            "udp"
        } else {
            "tcp"
        };
        self.controller.send(UiCommand::TryDomainRule {
            domain,
            ip,
            port: 443,
            network: network.to_string(),
            process: String::new(),
        });
    }

    pub fn open_rule_editor_for_domain(
        &mut self,
        domain: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.open_rule_editor_with_prefill(
            None,
            Some((
                RuleMatcherKind::DomainSuffix,
                domain,
                "由 DNS/试算创建".to_string(),
            )),
            window,
            cx,
        );
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_custom_ruleset_editor_dialog(
        &mut self,
        existing: Option<CustomRuleSetConfig>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let is_edit = existing.is_some();
        let initial_tag = existing
            .as_ref()
            .map_or_else(String::new, |r| r.tag.clone());
        let initial_url = existing
            .as_ref()
            .map_or_else(String::new, |r| r.url.clone());
        let initial_format = existing
            .as_ref()
            .map_or(CustomRuleSetFormat::Auto, |r| r.format);
        let initial_reject = existing.as_ref().is_some_and(|r| r.reject);
        let initial_enabled = existing.as_ref().is_none_or(|r| r.enabled);
        let initial_outbound = existing
            .as_ref()
            .filter(|r| !r.reject && !r.outbound.trim().is_empty())
            .map_or_else(|| GROUP_DEFAULT.to_string(), |r| r.outbound.clone());

        let tag_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("例如 custom-ads")
                .default_value(initial_tag)
        });
        let url_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("https://example.com/rules.srs 或 .json")
                .default_value(initial_url)
        });
        let format_state = cx.new(|_| initial_format);
        let reject_state = cx.new(|_| initial_reject);
        let enabled_state = cx.new(|_| initial_enabled);

        let outbound_options = collect_outbound_options(&self.snapshot.config, &initial_outbound);
        let outbound_idx = outbound_options
            .iter()
            .position(|tag| tag.as_ref() == initial_outbound)
            .unwrap_or(0);
        let outbound_select = cx.new(|cx| {
            SelectState::new(
                outbound_options,
                Some(IndexPath::new(outbound_idx)),
                window,
                cx,
            )
        });

        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();
        let existing_rc = Rc::new(existing);
        let title = if is_edit {
            "编辑自定义规则集"
        } else {
            "添加自定义远程规则集"
        };

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                tag_in.focus_handle(cx).focus(window, cx);
            }
            let cur_format = *format_state.read(cx);
            let format_idx = match cur_format {
                CustomRuleSetFormat::Auto => 0,
                CustomRuleSetFormat::Binary => 1,
                CustomRuleSetFormat::Source => 2,
            };
            let reject_checked = *reject_state.read(cx);
            let enabled_checked = *enabled_state.read(cx);

            let fmt_for_tab = format_state.clone();
            let rej_for_sw = reject_state.clone();
            let en_for_sw = enabled_state.clone();

            let tag_ok = tag_in.clone();
            let url_ok = url_in.clone();
            let fmt_ok = format_state.clone();
            let rej_ok = reject_state.clone();
            let en_ok = enabled_state.clone();
            let out_ok = outbound_select.clone();
            let existing_ok = Rc::clone(&existing_rc);
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let tag = tag_ok.read(cx).value().trim().to_string();
                if !is_valid_custom_ruleset_tag(&tag) {
                    window.push_notification(
                        Notification::error(
                            "规则集标识仅允许字母、数字、._-，不可与内置规则集重名",
                        ),
                        cx,
                    );
                    return false;
                }
                let url = url_ok.read(cx).value().trim().to_string();
                if !is_valid_http_url(&url) {
                    window.push_notification(
                        Notification::error("请输入有效的 http:// 或 https:// 规则集 URL"),
                        cx,
                    );
                    return false;
                }
                let existing_id = existing_ok.as_ref().as_ref().map(|r| r.id);
                let cfg_snap = ctrl_ok.snapshot().config;
                if cfg_snap
                    .custom_rule_sets
                    .iter()
                    .any(|r| Some(r.id) != existing_id && r.tag == tag)
                {
                    window.push_notification(
                        Notification::error(format!("规则集标识「{tag}」已存在")),
                        cx,
                    );
                    return false;
                }
                let reject = *rej_ok.read(cx);
                let outbound = if reject {
                    String::new()
                } else {
                    out_ok
                        .read(cx)
                        .selected_value()
                        .map_or_else(|| GROUP_DEFAULT.to_string(), ToString::to_string)
                };
                if !reject && !cfg_snap.is_valid_rule_outbound(&outbound) {
                    window.push_notification(
                        Notification::error(format!("出站策略「{outbound}」不可用")),
                        cx,
                    );
                    return false;
                }
                let format = *fmt_ok.read(cx);
                let enabled = *en_ok.read(cx);

                if let Some(prev) = existing_ok.as_ref().as_ref() {
                    let mut updated = prev.clone();
                    updated.tag = tag;
                    updated.url = url;
                    updated.format = format;
                    updated.outbound = outbound;
                    updated.reject = reject;
                    updated.enabled = enabled;
                    ctrl_ok.send(UiCommand::UpdateCustomRuleSet(updated));
                } else {
                    let mut rs = CustomRuleSetConfig::new(tag, url, format, outbound, reject);
                    rs.enabled = enabled;
                    ctrl_ok.send(UiCommand::AddCustomRuleSet(rs));
                }
                true
            });
            let on_key = Rc::clone(&on_confirm);

            let outbound_row = (!reject_checked).then(|| {
                v_flex()
                    .gap_1()
                    .child(Label::new("命中出站策略").text_xs())
                    .child(Select::new(&outbound_select).small())
            });

            dialog
                .w(px(460.0))
                .title(title)
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("规则集标识（Tag）").text_xs())
                                .child(Input::new(&tag_in).small()),
                        )
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("远程地址（.srs 或 sing-box JSON）").text_xs())
                                .child(Input::new(&url_in).small()),
                        )
                        .child(
                            v_flex().gap_1().child(Label::new("格式").text_xs()).child(
                                TabBar::new("custom-rs-format")
                                    .segmented()
                                    .small()
                                    .selected_index(format_idx)
                                    .on_click(move |idx: &usize, window, cx| {
                                        let next = match *idx {
                                            1 => CustomRuleSetFormat::Binary,
                                            2 => CustomRuleSetFormat::Source,
                                            _ => CustomRuleSetFormat::Auto,
                                        };
                                        fmt_for_tab.update(cx, |v, cx| {
                                            *v = next;
                                            cx.notify();
                                        });
                                        window.refresh();
                                    })
                                    .child(Tab::new().label("自动识别"))
                                    .child(Tab::new().label("二进制 (.srs)"))
                                    .child(Tab::new().label("JSON 源码")),
                            ),
                        )
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .child(Label::new("拒绝拦截（Reject）").text_xs())
                                .child(
                                    Switch::new("custom-rs-reject")
                                        .small()
                                        .checked(reject_checked)
                                        .accessibility_label("拒绝拦截")
                                        .on_change(move |checked: &bool, window, cx| {
                                            rej_for_sw.update(cx, |v, cx| {
                                                *v = *checked;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        }),
                                ),
                        )
                        .children(outbound_row)
                        .child(
                            h_flex()
                                .w_full()
                                .items_center()
                                .justify_between()
                                .child(Label::new("启用此规则集").text_xs())
                                .child(
                                    Switch::new("custom-rs-enabled")
                                        .small()
                                        .checked(enabled_checked)
                                        .accessibility_label("启用此规则集")
                                        .on_change(move |checked: &bool, window, cx| {
                                            en_for_sw.update(cx, |v, cx| {
                                                *v = *checked;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        }),
                                ),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存并同步", on_confirm))
        });
    }

    pub fn prompt_pick_exe_for_rule(&self, window: &mut Window, cx: &mut Context<Self>) {
        let prompt = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("选择应用程序以创建进程分流规则".into()),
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
                    let Some(name) = first
                        .file_name()
                        .and_then(|s| s.to_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToString::to_string)
                    else {
                        this.push_toast(false, "未能识别所选程序文件名", window, cx);
                        return;
                    };
                    this.open_rule_editor_dialog(None, Some(name), window, cx);
                }
                Ok(None) => {}
                Err(err) => {
                    this.push_toast(false, &format!("打开文件选择器失败：{err}"), window, cx);
                }
            });
        })
        .detach();
    }

    pub fn open_rule_editor_dialog(
        &mut self,
        existing: Option<UserRule>,
        prefill_process: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let prefill = prefill_process
            .map(|proc_name| (RuleMatcherKind::ProcessName, proc_name, String::new()));
        self.open_rule_editor_with_prefill(existing, prefill, window, cx);
    }

    #[allow(clippy::too_many_lines)]
    fn open_rule_editor_with_prefill(
        &mut self,
        existing: Option<UserRule>,
        prefill: Option<(RuleMatcherKind, String, String)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let is_edit = existing.is_some();
        let (prefill_kind, prefill_pattern, prefill_note) = match prefill {
            Some((k, p, n)) => (Some(k), Some(p), Some(n)),
            None => (None, None, None),
        };
        let initial_kind = existing
            .as_ref()
            .map(|r| r.kind)
            .or(prefill_kind)
            .unwrap_or(RuleMatcherKind::DomainSuffix);
        let initial_pattern = existing
            .as_ref()
            .map(|r| r.pattern.clone())
            .or(prefill_pattern)
            .unwrap_or_default();
        let initial_note = existing
            .as_ref()
            .map(|r| r.note.clone())
            .or(prefill_note)
            .unwrap_or_default();
        let initial_reject = existing.as_ref().is_some_and(|r| r.reject);
        let initial_outbound = existing
            .as_ref()
            .filter(|r| !r.reject && !r.outbound.trim().is_empty())
            .map_or_else(|| GROUP_DEFAULT.to_string(), |r| r.outbound.clone());

        let all_kinds = RuleMatcherKind::all();
        let kind_labels: Vec<SharedString> = all_kinds
            .iter()
            .map(|k| SharedString::from(rule_kind_zh(*k)))
            .collect();
        let kind_idx = all_kinds
            .iter()
            .position(|k| *k == initial_kind)
            .unwrap_or(0);
        let kind_select =
            cx.new(|cx| SelectState::new(kind_labels, Some(IndexPath::new(kind_idx)), window, cx));

        let pattern_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder(rule_kind_placeholder(initial_kind))
                .default_value(initial_pattern)
        });
        let note_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("可选")
                .default_value(initial_note)
        });

        let pattern_for_sub = pattern_in.clone();
        window
            .subscribe(
                &kind_select,
                cx,
                move |_, event: &SelectEvent<Vec<SharedString>>, window, cx| {
                    if let SelectEvent::Confirm(Some(label)) = event {
                        let kind = rule_kind_from_zh(label.as_ref());
                        pattern_for_sub.update(cx, |input, cx| {
                            input.set_placeholder(rule_kind_placeholder(kind), window, cx);
                        });
                    }
                },
            )
            .detach();

        let outbound_options = collect_outbound_options(&self.snapshot.config, &initial_outbound);
        let outbound_idx = outbound_options
            .iter()
            .position(|tag| tag.as_ref() == initial_outbound)
            .unwrap_or(0);
        let outbound_select = cx.new(|cx| {
            SelectState::new(
                outbound_options,
                Some(IndexPath::new(outbound_idx)),
                window,
                cx,
            )
        });

        let reject_state = cx.new(|_| initial_reject);
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();
        let existing_rc = Rc::new(existing);
        let title = if is_edit {
            "编辑分流规则"
        } else {
            "新建分流规则"
        };

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                pattern_in.focus_handle(cx).focus(window, cx);
            }
            let pal = theme::palette(cx);
            let reject_checked = *reject_state.read(cx);
            let reject_toggle = reject_state.clone();

            let k_ok = kind_select.clone();
            let p_ok = pattern_in.clone();
            let n_ok = note_in.clone();
            let r_ok = reject_state.clone();
            let o_ok = outbound_select.clone();
            let existing_ok = Rc::clone(&existing_rc);
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let kind_label = k_ok
                    .read(cx)
                    .selected_value()
                    .map_or("域名后缀", SharedString::as_ref);
                let kind = rule_kind_from_zh(kind_label);
                let pattern = p_ok.read(cx).value().trim().to_string();
                if pattern.is_empty() {
                    window.push_notification(Notification::error("匹配值不能为空"), cx);
                    return false;
                }
                if kind == RuleMatcherKind::IpCidr && !is_valid_ip_cidr(&pattern) {
                    window.push_notification(
                        Notification::error("IP 网段格式无效，例如 10.0.0.0/8 或 2001:db8::/32"),
                        cx,
                    );
                    return false;
                }
                let note = n_ok.read(cx).value().trim().to_string();
                let reject = *r_ok.read(cx);
                let outbound = if reject {
                    "REJECT".to_string()
                } else {
                    o_ok.read(cx)
                        .selected_value()
                        .map_or_else(|| GROUP_DEFAULT.to_string(), ToString::to_string)
                };
                if !reject && !ctrl_ok.snapshot().config.is_valid_rule_outbound(&outbound) {
                    window.push_notification(
                        Notification::error(format!("出站策略「{outbound}」不可用，请重新选择")),
                        cx,
                    );
                    return false;
                }

                if let Some(prev) = existing_ok.as_ref().as_ref() {
                    let mut updated = prev.clone();
                    updated.kind = kind;
                    updated.pattern = pattern;
                    updated.outbound = outbound;
                    updated.reject = reject;
                    updated.note = note;
                    ctrl_ok.send(UiCommand::UpdateRule(updated));
                    window.push_notification(Notification::success("规则已保存"), cx);
                } else {
                    let mut rule = UserRule::new(kind, pattern, outbound, reject);
                    rule.note = note;
                    ctrl_ok.send(UiCommand::AddRule(rule));
                    window.push_notification(Notification::success("规则已添加"), cx);
                }
                true
            });
            let on_key = Rc::clone(&on_confirm);

            let outbound_row = (!reject_checked).then(|| {
                v_flex()
                    .gap_1()
                    .child(Label::new("出站策略").text_xs())
                    .child(Select::new(&outbound_select).small())
            });

            dialog
                .w(px(460.0))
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
                                        .child("匹配条件"),
                                )
                                .child(
                                    v_flex()
                                        .gap_1()
                                        .child(Label::new("类型").text_xs())
                                        .child(Select::new(&kind_select).small()),
                                )
                                .child(
                                    v_flex()
                                        .gap_1()
                                        .child(Label::new("匹配值").text_xs())
                                        .child(Input::new(&pattern_in).small()),
                                )
                                .child(
                                    v_flex()
                                        .gap_1()
                                        .child(Label::new("备注").text_xs())
                                        .child(Input::new(&note_in).small()),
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
                                        .child("命中动作"),
                                )
                                .child(
                                    h_flex()
                                        .w_full()
                                        .items_center()
                                        .justify_between()
                                        .py_0p5()
                                        .child(Label::new("拒绝拦截（Reject）").text_xs())
                                        .child(
                                            Switch::new("rule-editor-reject")
                                                .small()
                                                .checked(reject_checked)
                                                .accessibility_label("拒绝拦截")
                                                .on_change(move |checked: &bool, window, cx| {
                                                    reject_toggle.update(cx, |v, cx| {
                                                        *v = *checked;
                                                        cx.notify();
                                                    });
                                                    window.refresh();
                                                }),
                                        ),
                                )
                                .children(outbound_row),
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

const fn rule_kind_zh(kind: RuleMatcherKind) -> &'static str {
    match kind {
        RuleMatcherKind::ProcessName => "应用进程",
        RuleMatcherKind::DomainSuffix => "域名后缀",
        RuleMatcherKind::Domain => "完整域名",
        RuleMatcherKind::DomainKeyword => "关键词",
        RuleMatcherKind::DomainRegex => "正则",
        RuleMatcherKind::IpCidr => "IP 网段",
    }
}

fn rule_kind_from_zh(label: &str) -> RuleMatcherKind {
    match label {
        "应用进程" => RuleMatcherKind::ProcessName,
        "完整域名" => RuleMatcherKind::Domain,
        "关键词" => RuleMatcherKind::DomainKeyword,
        "正则" => RuleMatcherKind::DomainRegex,
        "IP 网段" => RuleMatcherKind::IpCidr,
        _ => RuleMatcherKind::DomainSuffix,
    }
}

const fn rule_kind_placeholder(kind: RuleMatcherKind) -> &'static str {
    match kind {
        RuleMatcherKind::DomainSuffix => "example.com",
        RuleMatcherKind::Domain => "api.example.com",
        RuleMatcherKind::DomainKeyword => "openai",
        RuleMatcherKind::DomainRegex => r"^.*\.example\.com$",
        RuleMatcherKind::IpCidr => "10.0.0.0/8",
        RuleMatcherKind::ProcessName => "chrome.exe",
    }
}

fn collect_outbound_options(config: &AppConfig, current_outbound: &str) -> Vec<SharedString> {
    let mut seen = BTreeSet::new();
    let mut options = Vec::new();
    let mut push_unique = |tag: &str| {
        if !tag.is_empty() && seen.insert(tag.to_string()) {
            options.push(SharedString::from(tag.to_string()));
        }
    };

    push_unique(GROUP_DEFAULT);
    push_unique(GROUP_AI);
    push_unique(GROUP_DIRECT_CN);
    push_unique(OUTBOUND_DIRECT);
    for group in &config.custom_groups {
        push_unique(&group.tag);
    }
    for node in config.active_nodes() {
        push_unique(&node.name);
    }
    if !current_outbound.eq_ignore_ascii_case("REJECT") {
        push_unique(current_outbound);
    }
    options
}

fn builtin_rulesets_summary(snap: &crate::runtime::RuntimeSnapshot) -> (usize, u64) {
    let mut ready = 0usize;
    let mut total_size = 0u64;
    for (tag, _) in BUILTIN_RULESETS {
        if let Some(rec) = snap.rulesets.rulesets.iter().find(|r| r.tag == tag)
            && (rec.size > 0 || !rec.sha256.is_empty())
        {
            ready += 1;
            total_size = total_size.saturating_add(u64::try_from(rec.size).unwrap_or(0));
        }
    }
    (ready, total_size)
}

fn format_ruleset_updated_at(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some((date, rest)) = trimmed.split_once('T') {
        let time_short = rest.get(..5).unwrap_or(rest);
        let date_short = date.get(5..).unwrap_or(date);
        return format!("{date_short} {time_short}");
    }
    trimmed.to_string()
}
