use std::cell::Cell;
use std::net::IpAddr;
use std::rc::Rc;
use std::sync::Arc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::checkbox::Checkbox;
use gpui_kit::component::clipboard::Clipboard;
use gpui_kit::component::dialog::{DialogButtonProps, DialogFooter};
use gpui_kit::component::input::{Input, InputState, Textarea, TextareaState};
use gpui_kit::component::label::Label;
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::spinner::Spinner;
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    Disableable as _, Icon, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    AnyElement, App, AppContext as _, ClipboardItem, Context, ElementId, Focusable as _,
    FontWeight, Image as GpuiImage, ImageFormat as GpuiImageFormat, InteractiveElement as _,
    IntoElement, ParentElement as _, PathPromptOptions, SharedString,
    StatefulInteractiveElement as _, Styled as _, Window, div, img, prelude::FluentBuilder as _,
    px, relative,
};

use crate::core_ssot::{
    BackupExportMode, BackupImportMode, ValidateBackupResponse, export_backup_prefer_ssot,
    validate_backup_prefer_ssot,
};
use crate::i18n::{TextKey, format_bytes, t};
use crate::ipc_bridge::UiConnectionState;
use crate::model::{
    AppSettings, DEFAULT_LOG_RETENTION_BYTES, DEFAULT_RULESET_CACHE_BUDGET_BYTES, DEFAULT_URL_TEST,
    DirectDnsProtocol, LanDeviceKey, Language, MAX_UI_FONT_SIZE, MIN_UI_FONT_SIZE, ProtocolTuning,
    RemoteDnsProtocol, RulesetCadence, ShellExportFormat, ThemePreference, clamp_ui_font_size,
};
use crate::platform_win;
use crate::presentation::is_valid_http_url;
use crate::qr::generate_qr_png;
use crate::runtime::{UiCommand, UpdateUiState};
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, grouped_card, mono_pill, section_label, status_dot,
    surface_card,
};
use crate::ui::nodes::parse_protocol_tuning_fields;
use crate::ui::theme::{self, TextRole, layout, text_size};
use crate::ui::{SettingsSection, TsubasaXAppView};

const MIN_MIXED_PORT: u16 = 1024;
const MIN_TUN_MTU: u32 = 576;
const MAX_TUN_MTU: u32 = 9000;
const DEFAULT_DIRECT_DNS: &str = "223.5.5.5";

#[derive(Clone, Copy)]
struct SectionNavItem {
    section: SettingsSection,
    icon: LucideIcon,
    label_key: TextKey,
    id: &'static str,
}

const SECTION_NAV_ITEMS: [SectionNavItem; 5] = [
    SectionNavItem {
        section: SettingsSection::General,
        icon: LucideIcon::SlidersHorizontal,
        label_key: TextKey::SettingsSectionGeneral,
        id: "settings-nav-general",
    },
    SectionNavItem {
        section: SettingsSection::ProxyNetwork,
        icon: LucideIcon::Network,
        label_key: TextKey::SettingsSectionProxyNetwork,
        id: "settings-nav-proxy-network",
    },
    SectionNavItem {
        section: SettingsSection::DnsRules,
        icon: LucideIcon::Globe,
        label_key: TextKey::SettingsSectionDnsRules,
        id: "settings-nav-dns-rules",
    },
    SectionNavItem {
        section: SettingsSection::HelperRepair,
        icon: LucideIcon::ShieldCheck,
        label_key: TextKey::SettingsSectionHelperRepair,
        id: "settings-nav-helper-repair",
    },
    SectionNavItem {
        section: SettingsSection::AboutUpdate,
        icon: LucideIcon::Info,
        label_key: TextKey::SettingsSectionAboutUpdate,
        id: "settings-nav-about-update",
    },
];

pub fn render_settings(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let nav_card = render_section_nav(view, cx);
    let content = match view.settings_section {
        SettingsSection::General => render_general_section(view, cx).into_any_element(),
        SettingsSection::ProxyNetwork => render_proxy_network_section(view, cx).into_any_element(),
        SettingsSection::DnsRules => render_dns_rules_section(view, cx).into_any_element(),
        SettingsSection::HelperRepair => render_helper_repair_section(view, cx).into_any_element(),
        SettingsSection::AboutUpdate => render_about_update_section(view, cx).into_any_element(),
    };

    h_flex()
        .w_full()
        .h_full()
        .min_h_0()
        .items_start()
        .gap(layout::SECTION_GAP)
        .child(nav_card)
        .child(
            div()
                .id("settings-section-scroll")
                .flex_1()
                .h_full()
                .min_w_0()
                .min_h_0()
                .overflow_y_scrollbar()
                .child(content),
        )
}

fn render_section_nav(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let mut nav = v_flex().w_full().p(px(6.0)).gap(px(3.0));

    for item in SECTION_NAV_ITEMS {
        let active = view.settings_section == item.section;
        let section = item.section;
        let hover_bg = if active {
            pal.selection
        } else {
            pal.subtle_fill
        };

        nav = nav.child(
            h_flex()
                .id(item.id)
                .w_full()
                .h(layout::NAV_ROW_HEIGHT)
                .px(px(10.0))
                .gap(px(8.0))
                .items_center()
                .rounded(layout::NAV_RADIUS)
                .when(active, |s| s.bg(pal.selection))
                .hover(move |s| s.bg(hover_bg))
                .on_click(cx.listener(move |this, _, _, cx| {
                    if this.settings_section != section {
                        this.settings_section = section;
                        cx.notify();
                    }
                }))
                .child(
                    div()
                        .w(px(16.0))
                        .flex()
                        .justify_center()
                        .text_color(if active {
                            pal.brand
                        } else {
                            pal.text_secondary
                        })
                        .child(Icon::new(item.icon).with_size(Size::Small)),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .text_size(text_size(TextRole::CardTitle))
                        .font_weight(if active {
                            FontWeight::SEMIBOLD
                        } else {
                            FontWeight::NORMAL
                        })
                        .text_color(pal.text_primary)
                        .child(t(lang, item.label_key)),
                ),
        );
    }

    grouped_card(cx).w(px(180.0)).flex_shrink_0().child(nav)
}

#[allow(clippy::too_many_lines)]
fn render_general_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let settings = &view.snapshot.config.settings;
    let theme_idx = match settings.theme {
        ThemePreference::System => 0,
        ThemePreference::Light => 1,
        ThemePreference::Dark => 2,
    };
    let font_size = clamp_ui_font_size(settings.ui_font_size);
    let shell_idx = match settings.shell_export_format {
        ShellExportFormat::PowerShell => 0,
        ShellExportFormat::Cmd => 1,
        ShellExportFormat::Bash => 2,
    };

    let theme_control = TabBar::new("set-theme-tabs")
        .segmented()
        .small()
        .selected_index(theme_idx)
        .on_click(cx.listener(|this, idx: &usize, window, cx| {
            let pref = match *idx {
                1 => ThemePreference::Light,
                2 => ThemePreference::Dark,
                _ => ThemePreference::System,
            };
            this.snapshot.config.settings.theme = pref;
            theme::apply_theme_preference(pref, window, cx);
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.theme = pref;
                })));
        }))
        .child(Tab::new().label(t(settings.language, TextKey::SettingsThemeSystem)))
        .child(Tab::new().label(t(settings.language, TextKey::SettingsThemeLight)))
        .child(Tab::new().label(t(settings.language, TextKey::SettingsThemeDark)))
        .into_any_element();

    let font_control = h_flex()
        .gap_2()
        .items_center()
        .child(
            Button::new("set-font-dec")
                .outline()
                .with_size(Size::XSmall)
                .icon(LucideIcon::Minus)
                .tooltip("减小字号")
                .accessibility_label("减小字号")
                .disabled(font_size <= MIN_UI_FONT_SIZE)
                .on_click(cx.listener(|this, _, _, cx| {
                    let current = clamp_ui_font_size(this.snapshot.config.settings.ui_font_size);
                    let next = clamp_ui_font_size(current.saturating_sub(1));
                    this.snapshot.config.settings.ui_font_size = next;
                    theme::apply_font_size(next, cx);
                    cx.notify();
                    this.controller
                        .send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.ui_font_size = next;
                        })));
                })),
        )
        .child(
            div()
                .w(px(44.0))
                .flex()
                .justify_center()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::CardTitle))
                .font_weight(FontWeight::MEDIUM)
                .text_color(theme::palette(cx).text_primary)
                .child(format!("{font_size} px")),
        )
        .child(
            Button::new("set-font-inc")
                .outline()
                .with_size(Size::XSmall)
                .icon(LucideIcon::Plus)
                .tooltip("增大字号")
                .accessibility_label("增大字号")
                .disabled(font_size >= MAX_UI_FONT_SIZE)
                .on_click(cx.listener(|this, _, _, cx| {
                    let current = clamp_ui_font_size(this.snapshot.config.settings.ui_font_size);
                    let next = clamp_ui_font_size(current.saturating_add(1));
                    this.snapshot.config.settings.ui_font_size = next;
                    theme::apply_font_size(next, cx);
                    cx.notify();
                    this.controller
                        .send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.ui_font_size = next;
                        })));
                })),
        )
        .into_any_element();

    let autostart_switch = Switch::new("set-autostart")
        .checked(settings.launch_at_startup)
        .accessibility_label("开机自动启动")
        .on_change(cx.listener(|this, checked: &bool, window, cx| {
            let enabled = *checked;
            let silent = this.snapshot.config.settings.silent_start;
            match platform_win::set_launch_at_startup(enabled, silent) {
                Ok(()) => {
                    this.snapshot.config.settings.launch_at_startup = enabled;
                    cx.notify();
                    this.controller
                        .send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.launch_at_startup = enabled;
                        })));
                }
                Err(err) => this.push_toast(false, &err, window, cx),
            }
        }))
        .into_any_element();

    let silent_switch = Switch::new("set-silent-start")
        .checked(settings.silent_start)
        .accessibility_label("静默启动")
        .on_change(cx.listener(|this, checked: &bool, window, cx| {
            let silent = *checked;
            if this.snapshot.config.settings.launch_at_startup
                && let Err(err) = platform_win::set_launch_at_startup(true, silent)
            {
                this.push_toast(false, &err, window, cx);
                return;
            }
            this.snapshot.config.settings.silent_start = silent;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.silent_start = silent;
                })));
        }))
        .into_any_element();

    let tray_switch = Switch::new("set-close-tray")
        .checked(settings.close_to_tray)
        .accessibility_label("关闭主窗口时最小化到托盘")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let val = *checked;
            this.snapshot.config.settings.close_to_tray = val;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.close_to_tray = val;
                })));
        }))
        .into_any_element();

    let shell_control = TabBar::new("set-shell-format-tabs")
        .segmented()
        .small()
        .selected_index(shell_idx)
        .on_click(cx.listener(|this, idx: &usize, _, cx| {
            let fmt = match *idx {
                1 => ShellExportFormat::Cmd,
                2 => ShellExportFormat::Bash,
                _ => ShellExportFormat::PowerShell,
            };
            this.snapshot.config.settings.shell_export_format = fmt;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.shell_export_format = fmt;
                })));
        }))
        .child(Tab::new().label(ShellExportFormat::PowerShell.label()))
        .child(Tab::new().label(ShellExportFormat::Cmd.label()))
        .child(Tab::new().label(ShellExportFormat::Bash.label()))
        .into_any_element();

    let lang = settings.language;
    let lang_idx = match lang {
        Language::ZhCn => 0,
        Language::En => 1,
        Language::Ja => 2,
    };
    let language_control = TabBar::new("set-language")
        .segmented()
        .small()
        .selected_index(lang_idx)
        .on_click(cx.listener(|this, idx: &usize, _, cx| {
            let next = match *idx {
                1 => Language::En,
                2 => Language::Ja,
                _ => Language::ZhCn,
            };
            this.snapshot.config.settings.language = next;
            cx.notify();
            this.controller.send(UiCommand::SetLanguage(next));
        }))
        .child(Tab::new().label(Language::ZhCn.label()))
        .child(Tab::new().label(Language::En.label()))
        .child(Tab::new().label(Language::Ja.label()))
        .into_any_element();

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label(
                    t(lang, TextKey::SettingsAppearanceHeader),
                    cx,
                ))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-theme",
                            t(lang, TextKey::SettingsThemeTitle),
                            None,
                            theme_control,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-language",
                            t(lang, TextKey::SettingsLanguageTitle),
                            Some(t(lang, TextKey::SettingsLanguageSubtitle)),
                            language_control,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-font-size",
                            t(lang, TextKey::SettingsFontSizeTitle),
                            Some("支持 12–20 px 比例缩放"),
                            font_control,
                            false,
                            cx,
                        )),
                ),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label(t(lang, TextKey::SettingsStartupHeader), cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-autostart",
                            "开机自动启动",
                            Some("登录 Windows 时自动运行 TsubasaX"),
                            autostart_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-silent",
                            "静默启动",
                            Some("开机自启时最小化至系统托盘"),
                            silent_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-tray",
                            "关闭主窗口时最小化到托盘",
                            Some("保持代理在后台持续运行"),
                            tray_switch,
                            false,
                            cx,
                        )),
                ),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("终端集成", cx))
                .child(grouped_card(cx).child(setting_row(
                    "set-row-shell-format",
                    "终端代理命令格式",
                    Some("用于概览页与快捷键 Ctrl+Shift+C 复制代理环境变量"),
                    shell_control,
                    false,
                    cx,
                ))),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("配置备份与迁移", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-export-backup",
                            "导出配置备份",
                            Some("跨平台通用 JSON（可选脱敏导出或含凭据导出）"),
                            Button::new("set-export-backup")
                                .outline()
                                .with_size(Size::Small)
                                .icon(LucideIcon::Upload)
                                .label("导出配置…")
                                .on_click(cx.listener(|this, _, window, cx| {
                                    this.open_export_backup_dialog(window, cx);
                                }))
                                .into_any_element(),
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-import-backup",
                            "导入配置备份",
                            Some("导入前预览条目并校验格式，支持合并或覆盖"),
                            Button::new("set-import-backup")
                                .outline()
                                .with_size(Size::Small)
                                .icon(LucideIcon::Download)
                                .label("导入配置…")
                                .on_click(cx.listener(|this, _, window, cx| {
                                    this.prompt_import_backup_file(window, cx);
                                }))
                                .into_any_element(),
                            false,
                            cx,
                        )),
                ),
        )
}

#[allow(clippy::too_many_lines)]
fn render_proxy_network_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let settings = &view.snapshot.config.settings;
    let proxy_addr = format!("127.0.0.1:{}", settings.mixed_port);
    let bypass_subtitle = format!(
        "已配置 {} 条本机与内网规则",
        settings.system_proxy_bypass.len()
    );

    let port_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .child(mono_pill(proxy_addr.clone(), cx))
        .child(
            Clipboard::new("set-copy-mixed-port")
                .value(proxy_addr)
                .tooltip("复制混合代理地址"),
        )
        .child(
            Button::new("set-edit-mixed-port")
                .outline()
                .with_size(Size::Small)
                .label("修改…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_mixed_port_dialog(window, cx);
                })),
        )
        .into_any_element();

    let allow_lan_switch = Switch::new("set-allow-lan")
        .checked(settings.allow_lan)
        .accessibility_label("允许局域网连接")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let val = *checked;
            this.snapshot.config.settings.allow_lan = val;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.allow_lan = val;
                })));
        }))
        .into_any_element();

    let bypass_trailing = Button::new("set-edit-bypass")
        .outline()
        .with_size(Size::Small)
        .label("编辑…")
        .on_click(cx.listener(|this, _, window, cx| {
            this.open_bypass_list_dialog(window, cx);
        }))
        .into_any_element();

    let auto_route_switch = Switch::new("set-tun-auto-route")
        .checked(settings.tun.auto_route)
        .accessibility_label("TUN 自动路由")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let val = *checked;
            this.snapshot.config.settings.tun.auto_route = val;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.tun.auto_route = val;
                })));
        }))
        .into_any_element();

    let strict_route_switch = Switch::new("set-tun-strict-route")
        .checked(settings.tun.strict_route)
        .accessibility_label("TUN 严格路由")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let val = *checked;
            this.snapshot.config.settings.tun.strict_route = val;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.tun.strict_route = val;
                })));
        }))
        .into_any_element();

    let mtu_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .child(mono_pill(settings.tun.mtu.to_string(), cx))
        .child(
            Button::new("set-edit-tun-mtu")
                .outline()
                .with_size(Size::Small)
                .label("修改…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_tun_mtu_dialog(window, cx);
                })),
        )
        .into_any_element();

    let tun_addr_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .flex_wrap()
        .justify_end()
        .child(mono_pill(settings.tun.ipv4_address.clone(), cx))
        .child(mono_pill(settings.tun.ipv6_address.clone(), cx))
        .into_any_element();

    let tun_iface_sub = format!(
        "虚拟网卡接口 {} · 协议栈 {}",
        settings.tun.interface_name, settings.tun.stack
    );

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("本地代理", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-mixed-port",
                            "本地混合端口",
                            Some("同时监听 HTTP 与 SOCKS5 协议（1024–65535）"),
                            port_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-allow-lan",
                            t(settings.language, TextKey::SettingsAllowLanTitle),
                            Some("监听 0.0.0.0，允许同一局域网设备通过混合端口接入代理"),
                            allow_lan_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-bypass",
                            "系统代理绕过列表",
                            Some(&bypass_subtitle),
                            bypass_trailing,
                            false,
                            cx,
                        )),
                ),
        )
        .children(
            settings
                .allow_lan
                .then(|| render_lan_devices_section(view, cx)),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("TUN 虚拟网卡", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-tun-strict",
                            "严格路由（Strict Route）",
                            Some("阻止应用绕过虚拟网卡导致 DNS 或流量泄漏"),
                            strict_route_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-tun-auto-route",
                            "自动路由（Auto Route）",
                            Some("自动配置虚拟网卡默认路由规则"),
                            auto_route_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-tun-mtu",
                            "虚拟网卡 MTU",
                            Some("建议 1280–1500，默认 1500"),
                            mtu_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-tun-addr",
                            "IPv4 / IPv6 网卡地址",
                            Some(&tun_iface_sub),
                            tun_addr_trailing,
                            false,
                            cx,
                        )),
                ),
        )
        .child(render_global_advanced_protocol_card(view, cx))
}

#[allow(clippy::too_many_lines)]
fn render_global_advanced_protocol_card(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let proto = &view.snapshot.config.settings.protocol_defaults;
    let expanded = view.settings_advanced_proto_open;
    let configured_summary = summarize_protocol_tuning(proto);

    let header = h_flex()
        .id("set-adv-proto-header")
        .w_full()
        .min_h(px(46.0))
        .px(px(16.0))
        .py(px(8.0))
        .items_center()
        .justify_between()
        .gap_3()
        .when(expanded, |s| s.border_b_1().border_color(pal.separator))
        .on_click(cx.listener(|this, _, _, cx| {
            this.settings_advanced_proto_open = !this.settings_advanced_proto_open;
            cx.notify();
        }))
        .child(
            h_flex()
                .items_center()
                .gap_2()
                .min_w_0()
                .child(
                    div().text_color(pal.text_secondary).child(
                        Icon::new(if expanded {
                            LucideIcon::ChevronDown
                        } else {
                            LucideIcon::ChevronRight
                        })
                        .with_size(Size::Small),
                    ),
                )
                .child(
                    v_flex()
                        .min_w_0()
                        .gap(px(2.0))
                        .child(
                            div()
                                .text_size(text_size(TextRole::CardTitle))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(pal.text_primary)
                                .child("高级协议参数（全局默认）"),
                        )
                        .child(
                            div()
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_tertiary)
                                .child(configured_summary),
                        ),
                ),
        )
        .child(
            Button::new("set-edit-global-proto")
                .outline()
                .with_size(Size::Small)
                .label("编辑…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_global_protocol_dialog(window, cx);
                })),
        );

    let body = expanded.then(|| {
        let opt_bool = |v: Option<bool>| match v {
            None => "核心默认",
            Some(true) => "开启",
            Some(false) => "关闭",
        };
        let opt_str = |s: &str| {
            if s.trim().is_empty() {
                "核心默认".to_string()
            } else {
                s.trim().to_string()
            }
        };
        v_flex()
            .w_full()
            .px(px(16.0))
            .py(px(10.0))
            .gap(px(6.0))
            .child(proto_kv_line(
                "多路径数 (paths) / 端口轮换 (hop)",
                format!(
                    "{} / {}",
                    proto
                        .paths
                        .map_or_else(|| "默认".to_string(), |v| v.to_string()),
                    opt_str(&proto.hop)
                ),
                cx,
            ))
            .child(proto_kv_line(
                "FEC / HARQ / 最小冗余 / 残余目标",
                format!(
                    "{} / {} / {} / {}",
                    opt_bool(proto.fec),
                    opt_bool(proto.harq),
                    proto
                        .fec_min_redundancy
                        .map_or_else(|| "默认".to_string(), |v| v.to_string()),
                    proto
                        .fec_residual_target
                        .map_or_else(|| "默认".to_string(), |v| format!("{v}"))
                ),
                cx,
            ))
            .child(proto_kv_line(
                "UDP over Stream / HTTP/3 降级 / QUIC 静默",
                format!(
                    "{} / {} / {}",
                    opt_bool(proto.udp_over_stream),
                    opt_bool(proto.http3_downgrade),
                    opt_bool(proto.rests)
                ),
                cx,
            ))
            .child(proto_kv_line(
                "上行限速 / 流控窗口 / MTU / 回退超时",
                format!(
                    "{} / {} / {} / {}",
                    opt_str(&proto.max_rate),
                    proto
                        .conn_window
                        .map_or_else(|| "默认".to_string(), |v| v.to_string()),
                    proto
                        .mtu
                        .map_or_else(|| "默认".to_string(), |v| v.to_string()),
                    opt_str(&proto.fallback_timeout)
                ),
                cx,
            ))
    });

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(section_label("Tsubasa 协议调优", cx))
        .child(grouped_card(cx).child(header).children(body))
}

fn proto_kv_line(label: &'static str, value: String, cx: &App) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    h_flex()
        .w_full()
        .items_center()
        .justify_between()
        .gap_3()
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_secondary)
                .child(label),
        )
        .child(
            div()
                .font(theme::mono_font(cx))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_primary)
                .child(value),
        )
}

fn summarize_protocol_tuning(proto: &ProtocolTuning) -> String {
    if proto.is_empty() {
        return "全部沿用核心默认参数（开箱即用，点击展开或按需调优）".to_string();
    }
    let mut parts = Vec::new();
    if let Some(p) = proto.paths {
        parts.push(format!("paths={p}"));
    }
    if !proto.hop.trim().is_empty() {
        parts.push(format!("hop={}", proto.hop.trim()));
    }
    if let Some(f) = proto.fec {
        parts.push(format!("fec={f}"));
    }
    if let Some(h) = proto.harq {
        parts.push(format!("harq={h}"));
    }
    if let Some(u) = proto.udp_over_stream {
        parts.push(format!("uos={u}"));
    }
    if !proto.max_rate.trim().is_empty() {
        parts.push(format!("max_rate={}", proto.max_rate.trim()));
    }
    if let Some(m) = proto.mtu {
        parts.push(format!("mtu={m}"));
    }
    if let Some(h3) = proto.http3_downgrade {
        parts.push(format!("h3_downgrade={h3}"));
    }
    if parts.is_empty() {
        "已配置部分高级参数".to_string()
    } else {
        format!("已覆写：{}", parts.join(" · "))
    }
}

#[allow(clippy::too_many_lines)]
fn render_dns_rules_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let settings = &view.snapshot.config.settings;
    let dns_idx = match settings.dns.remote_protocol {
        RemoteDnsProtocol::Doh => 0,
        RemoteDnsProtocol::Dot => 1,
        RemoteDnsProtocol::Doq => 2,
    };
    let cadence_idx = match settings.ruleset_cadence {
        RulesetCadence::Weekly => 0,
        RulesetCadence::Daily => 1,
        RulesetCadence::Manual => 2,
    };
    let log_level_idx = match settings.log_level.trim().to_ascii_lowercase().as_str() {
        "debug" => 0,
        "warn" | "warning" => 2,
        "error" => 3,
        _ => 1,
    };

    let fakeip_switch = Switch::new("set-fakeip")
        .checked(!settings.dns.disable_fakeip)
        .accessibility_label("启用 FakeIP 加速")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let disable = !*checked;
            this.snapshot.config.settings.dns.disable_fakeip = disable;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.dns.disable_fakeip = disable;
                })));
        }))
        .into_any_element();

    let ipv6_switch = Switch::new("set-ipv6")
        .checked(settings.dns.enable_ipv6)
        .accessibility_label("启用 IPv6 解析")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let enable = *checked;
            this.snapshot.config.settings.dns.enable_ipv6 = enable;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.dns.enable_ipv6 = enable;
                })));
        }))
        .into_any_element();

    let remote_dns_trailing = h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("set-dns-proto")
                .segmented()
                .small()
                .selected_index(dns_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    let proto = match *idx {
                        1 => RemoteDnsProtocol::Dot,
                        2 => RemoteDnsProtocol::Doq,
                        _ => RemoteDnsProtocol::Doh,
                    };
                    this.snapshot.config.settings.dns.remote_protocol = proto;
                    apply_remote_dns_default_server(&mut this.snapshot.config.settings, proto);
                    cx.notify();
                    this.controller
                        .send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.dns.remote_protocol = proto;
                            apply_remote_dns_default_server(s, proto);
                        })));
                }))
                .child(Tab::new().label("DoH"))
                .child(Tab::new().label("DoT"))
                .child(Tab::new().label("DoQ")),
        )
        .child(
            Button::new("set-edit-remote-dns")
                .outline()
                .with_size(Size::Small)
                .label("服务器…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_remote_dns_dialog(window, cx);
                })),
        )
        .into_any_element();

    let remote_server_sub = format!("当前服务器：{}", settings.dns.remote_server);

    let direct_dns_idx = match settings.dns.direct_protocol {
        DirectDnsProtocol::Doh => 0,
        DirectDnsProtocol::Dot => 1,
        DirectDnsProtocol::Udp => 2,
        DirectDnsProtocol::Local => 3,
    };
    let direct_is_local = settings.dns.direct_protocol == DirectDnsProtocol::Local;
    let direct_server_sub = if direct_is_local {
        "使用操作系统默认 DNS 解析直连域名".to_string()
    } else {
        format!("当前服务器：{}", settings.dns.direct_server)
    };
    let direct_dns_trailing = h_flex()
        .gap_2()
        .items_center()
        .child(
            TabBar::new("set-direct-dns-proto")
                .segmented()
                .small()
                .selected_index(direct_dns_idx)
                .on_click(cx.listener(|this, idx: &usize, _, cx| {
                    let proto = match *idx {
                        1 => DirectDnsProtocol::Dot,
                        2 => DirectDnsProtocol::Udp,
                        3 => DirectDnsProtocol::Local,
                        _ => DirectDnsProtocol::Doh,
                    };
                    this.snapshot.config.settings.dns.direct_protocol = proto;
                    cx.notify();
                    this.controller
                        .send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.dns.direct_protocol = proto;
                        })));
                }))
                .child(Tab::new().label("DoH"))
                .child(Tab::new().label("DoT"))
                .child(Tab::new().label("UDP"))
                .child(Tab::new().label("系统")),
        )
        .child(
            Button::new("set-edit-direct-dns")
                .outline()
                .with_size(Size::Small)
                .disabled(direct_is_local)
                .label("服务器…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_direct_dns_dialog(window, cx);
                })),
        )
        .into_any_element();

    let bootstrap_display = if settings.dns.bootstrap_server.trim().is_empty() {
        "系统默认".to_string()
    } else {
        settings.dns.bootstrap_server.trim().to_string()
    };
    let bootstrap_dns_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .child(mono_pill(bootstrap_display, cx))
        .child(
            Button::new("set-edit-bootstrap-dns")
                .outline()
                .with_size(Size::Small)
                .label("修改…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_bootstrap_dns_dialog(window, cx);
                })),
        )
        .into_any_element();

    let cadence_tabs = TabBar::new("set-ruleset-cadence")
        .segmented()
        .small()
        .selected_index(cadence_idx)
        .on_click(cx.listener(|this, idx: &usize, _, cx| {
            let cadence = match *idx {
                1 => RulesetCadence::Daily,
                2 => RulesetCadence::Manual,
                _ => RulesetCadence::Weekly,
            };
            this.snapshot.config.settings.ruleset_cadence = cadence;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.ruleset_cadence = cadence;
                })));
        }))
        .child(Tab::new().label("每周"))
        .child(Tab::new().label("每日"))
        .child(Tab::new().label("仅手动"))
        .into_any_element();

    let url_test_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .min_w_0()
        .child(truncated_mono_pill(
            "set-url-test-pill",
            settings.url_test_url.clone(),
            168.0,
            cx,
        ))
        .child(
            Button::new("set-edit-url-test")
                .outline()
                .with_size(Size::Small)
                .label("修改…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_url_test_dialog(window, cx);
                })),
        )
        .into_any_element();

    let log_level_tabs = TabBar::new("set-log-level-tabs")
        .segmented()
        .small()
        .selected_index(log_level_idx)
        .on_click(cx.listener(|this, idx: &usize, _, cx| {
            let level = match *idx {
                0 => "debug",
                2 => "warn",
                3 => "error",
                _ => "info",
            };
            this.snapshot.config.settings.log_level = level.to_string();
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.log_level = level.to_string();
                })));
        }))
        .child(Tab::new().label("调试"))
        .child(Tab::new().label("信息"))
        .child(Tab::new().label("警告"))
        .child(Tab::new().label("错误"))
        .into_any_element();

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("DNS 解析", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-fakeip",
                            "启用 FakeIP 加速",
                            Some("减少代理场景下的 DNS 解析往返延迟"),
                            fakeip_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-ipv6",
                            "启用 IPv6 解析",
                            Some("允许核心解析并转发 AAAA 记录"),
                            ipv6_switch,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-remote-dns",
                            "远程 DNS",
                            Some(&remote_server_sub),
                            remote_dns_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-direct-dns",
                            "直连 DNS",
                            Some(&direct_server_sub),
                            direct_dns_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-bootstrap-dns",
                            "Bootstrap DNS IP",
                            Some("用于解析 DoH / DoT / DoQ 服务器域名，留空使用系统 DNS"),
                            bootstrap_dns_trailing,
                            false,
                            cx,
                        )),
                ),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("规则集与核心维护", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-ruleset-cadence",
                            "规则集自动更新",
                            None,
                            cadence_tabs,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-url-test",
                            "测速 URL",
                            Some("节点并发延迟测试的目标端点"),
                            url_test_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-log-level",
                            "核心日志级别",
                            None,
                            log_level_tabs,
                            false,
                            cx,
                        )),
                ),
        )
}

#[allow(clippy::too_many_lines)]
fn render_helper_repair_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let snap = &view.snapshot;
    let paths = view.controller.paths();

    let helper_version = match &snap.helper_state {
        UiConnectionState::Connected(status) if !status.helper_version.is_empty() => {
            Some(status.helper_version.as_str())
        }
        _ => None,
    };
    let helper_subtitle = if snap.helper_service_running {
        format!(
            "运行中 · Helper v{}",
            helper_version.unwrap_or(env!("CARGO_PKG_VERSION"))
        )
    } else if paths.portable {
        "便携模式不支持注册特权服务，可直接使用系统代理模式".to_string()
    } else {
        "未安装（按需启用，用于 TUN 虚拟网卡与异常网络自愈）".to_string()
    };

    let helper_leading = h_flex()
        .gap_2()
        .items_center()
        .child(status_dot(
            if snap.helper_service_running {
                pal.connected
            } else {
                pal.text_tertiary
            },
            7.0,
            false,
        ))
        .child(
            v_flex()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::CardTitle))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child("TsubasaXHelper 后台特权服务"),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .child(helper_subtitle),
                ),
        );

    let helper_action = if snap.helper_service_running {
        Button::new("set-uninstall-svc")
            .danger()
            .with_size(Size::Small)
            .disabled(snap.busy_message.is_some())
            .label("卸载服务")
            .on_click(cx.listener(|this, _, window, cx| {
                let ctrl = this.controller.clone();
                this.confirm_action(
                    "卸载 TsubasaXHelper 特权服务？",
                    "卸载过程将触发管理员 UAC 授权，停止当前代理并回退至用户态系统代理模式。",
                    "卸载服务",
                    true,
                    window,
                    cx,
                    move || ctrl.send(UiCommand::UninstallHelperService),
                );
            }))
            .into_any_element()
    } else {
        Button::new("set-install-svc")
            .primary()
            .with_size(Size::Small)
            .disabled(snap.busy_message.is_some() || paths.portable)
            .label("安装服务")
            .on_click(cx.listener(|this, _, window, cx| {
                let ctrl = this.controller.clone();
                this.confirm_action(
                    "安装 TsubasaXHelper 特权服务？",
                    "将通过 Windows UAC 管理员授权注册并启动后台特权服务，用于支持虚拟网卡（TUN）模式与崩溃网络自愈。",
                    "授权并安装",
                    false,
                    window,
                    cx,
                    move || {
                        ctrl.send(UiCommand::InstallHelperService {
                            switch_to_tun: false,
                        });
                    },
                );
            }))
            .into_any_element()
    };

    let helper_row = h_flex()
        .id("set-row-helper")
        .w_full()
        .min_h(px(52.0))
        .px(px(16.0))
        .py(px(10.0))
        .justify_between()
        .items_center()
        .gap_4()
        .child(helper_leading)
        .child(helper_action);

    let repair_btn = Button::new("set-repair-net")
        .outline()
        .with_size(Size::Small)
        .disabled(snap.busy_message.is_some())
        .icon(LucideIcon::Wrench)
        .label("一键修复网络")
        .on_click(cx.listener(|this, _, window, cx| {
            let ctrl = this.controller.clone();
            this.confirm_action(
                "执行网络修复？",
                "将重置 Windows 系统代理配置并清理可能残留的虚拟网卡路由。",
                "执行修复",
                false,
                window,
                cx,
                move || ctrl.send(UiCommand::RepairNetwork),
            );
        }))
        .into_any_element();

    let export_btn = Button::new("set-export-diag")
        .outline()
        .with_size(Size::Small)
        .disabled(snap.busy_message.is_some())
        .icon(LucideIcon::Download)
        .label("导出诊断包…")
        .on_click(cx.listener(|this, _, window, cx| {
            this.prompt_export_diagnostics(window, cx);
        }))
        .into_any_element();

    let metrics_url = snap.control_api_metrics_url.clone();
    let metrics_trailing = match metrics_url {
        Some(url) => {
            let url_copy = url.clone();
            h_flex()
                .gap_2()
                .items_center()
                .child(mono_pill(url, cx))
                .child(
                    Button::new("set-copy-metrics-url")
                        .ghost()
                        .with_size(Size::XSmall)
                        .icon(LucideIcon::Copy)
                        .tooltip("复制本地 Prometheus 指标端点地址")
                        .accessibility_label("复制本地指标端点地址")
                        .on_click(move |_, window, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(url_copy.clone()));
                            window.push_notification(
                                Notification::success(
                                    "已复制 /metrics 端点地址（访问时需携带本地会话 Token）",
                                ),
                                cx,
                            );
                        }),
                )
                .into_any_element()
        }
        None => div()
            .text_size(text_size(TextRole::Caption))
            .text_color(pal.text_tertiary)
            .child("代理运行后可用")
            .into_any_element(),
    };

    let windivert_badge = if snap.windivert_status.is_ready_for_faketcp() {
        "已就绪（驱动与特权服务正常）".to_string()
    } else {
        snap.windivert_status
            .missing_reason()
            .unwrap_or_else(|| "未检测到 WinDivert 驱动".to_string())
    };
    let windivert_trailing = div()
        .text_size(text_size(TextRole::Caption))
        .text_color(if snap.windivert_status.is_ready_for_faketcp() {
            pal.connected
        } else {
            pal.text_tertiary
        })
        .child(windivert_badge)
        .into_any_element();

    let log_dir = paths.log_dir.clone();
    let log_storage_trailing = h_flex()
        .gap_2()
        .items_center()
        .child(mono_pill(
            format!(
                "{} / {}",
                format_bytes(snap.log_dir_bytes),
                format_bytes(DEFAULT_LOG_RETENTION_BYTES)
            ),
            cx,
        ))
        .child(
            Button::new("set-open-log-dir")
                .ghost()
                .with_size(Size::XSmall)
                .icon(LucideIcon::FolderOpen)
                .tooltip("在资源管理器中打开日志目录")
                .accessibility_label("在资源管理器中打开日志目录")
                .on_click(move |_, _, cx| {
                    cx.reveal_path(&log_dir);
                }),
        )
        .into_any_element();

    let data_dir = paths.data_dir.clone();
    let ruleset_storage_trailing = h_flex()
        .gap_2()
        .items_center()
        .child(mono_pill(
            format!(
                "{} / {}",
                format_bytes(snap.ruleset_dir_bytes),
                format_bytes(DEFAULT_RULESET_CACHE_BUDGET_BYTES)
            ),
            cx,
        ))
        .child(
            Button::new("set-open-data-dir")
                .ghost()
                .with_size(Size::XSmall)
                .icon(LucideIcon::FolderOpen)
                .tooltip("在资源管理器中打开数据目录")
                .accessibility_label("在资源管理器中打开数据目录")
                .on_click(move |_, _, cx| {
                    cx.reveal_path(&data_dir);
                }),
        )
        .into_any_element();

    let uninstall_btn = Button::new("set-uninstall-app")
        .ghost()
        .with_size(Size::Small)
        .disabled(snap.busy_message.is_some())
        .icon(LucideIcon::Trash)
        .label("卸载向导…")
        .tooltip("打开 TsubasaX 卸载向导（可选保留配置或彻底清理）")
        .on_click(cx.listener(|this, _, window, cx| {
            launch_uninstall_wizard(this, window, cx);
        }))
        .into_any_element();

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("特权服务", cx))
                .child(grouped_card(cx).child(helper_row)),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("修复与诊断", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-repair",
                            "一键修复网络",
                            Some("重置系统代理设置并清理异常退出残留路由"),
                            repair_btn,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-diag",
                            "导出脱敏诊断包",
                            Some("包含脱敏配置与滚动运行日志（上限 20 MiB）"),
                            export_btn,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-metrics",
                            t(snap.config.settings.language, TextKey::MetricsEndpointTitle),
                            Some("Prometheus 文本格式，仅监听回环地址且需携带本地会话 Bearer Token 鉴权"),
                            metrics_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-windivert",
                            "FakeTCP 驱动状态 (WinDivert)",
                            Some("仅使用 FakeTCP 传输时需要 WinDivert.dll 与 WinDivert64.sys 及特权服务"),
                            windivert_trailing,
                            false,
                            cx,
                        )),
                ),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("磁盘占用与目录", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-log-storage",
                            "日志占用",
                            Some("保留最近 7 天，自动按 50 MiB 上限轮转"),
                            log_storage_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-ruleset-storage",
                            "规则集缓存占用",
                            Some("上限 32 MiB，与数据目录同级存放"),
                            ruleset_storage_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-uninstall",
                            "卸载 TsubasaX",
                            Some("移除服务、清理开机自启与系统代理配置"),
                            uninstall_btn,
                            false,
                            cx,
                        )),
                ),
        )
}

#[allow(clippy::too_many_lines)]
fn render_about_update_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let paths = view.controller.paths();
    let mode_label = if paths.portable {
        "便携模式 (Portable)"
    } else {
        "安装模式 (Standard)"
    };
    let helper_summary = match &view.snapshot.helper_state {
        UiConnectionState::Connected(status) if !status.helper_version.is_empty() => {
            format!("Helper v{}", status.helper_version)
        }
        _ => "Helper 按需启动".to_string(),
    };

    let brand_card = surface_card(cx).child(
        h_flex()
            .w_full()
            .gap(px(14.0))
            .items_center()
            .child(
                img("brand/tsubasax-icon.png")
                    .size(px(48.0))
                    .rounded(px(11.0))
                    .flex_shrink_0(),
            )
            .child(
                v_flex()
                    .flex_1()
                    .min_w_0()
                    .gap(px(3.0))
                    .child(
                        div()
                            .text_size(text_size(TextRole::Title))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(pal.text_primary)
                            .child("TsubasaX"),
                    )
                    .child(
                        div()
                            .font(theme::mono_font(cx))
                            .text_size(text_size(TextRole::Body))
                            .text_color(pal.text_secondary)
                            .child(format!(
                                "v{} · Windows x64 · {mode_label}",
                                env!("CARGO_PKG_VERSION")
                            )),
                    )
                    .child(
                        div()
                            .font(theme::mono_font(cx))
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.text_tertiary)
                            .child(helper_summary),
                    ),
            ),
    );

    let data_dir_str = paths.data_dir.to_string_lossy().into_owned();
    let data_dir_reveal = paths.data_dir.clone();
    let data_dir_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .min_w_0()
        .child(truncated_mono_pill(
            "set-about-data-dir-pill",
            data_dir_str.clone(),
            172.0,
            cx,
        ))
        .child(
            Clipboard::new("set-about-copy-data-dir")
                .value(data_dir_str)
                .tooltip("复制数据目录路径"),
        )
        .child(
            Button::new("set-about-open-data-dir")
                .ghost()
                .with_size(Size::XSmall)
                .icon(LucideIcon::FolderOpen)
                .tooltip("在资源管理器中打开")
                .accessibility_label("在资源管理器中打开数据目录")
                .on_click(move |_, _, cx| {
                    cx.reveal_path(&data_dir_reveal);
                }),
        )
        .into_any_element();

    let mode_trailing = mono_pill(
        if paths.portable {
            "Portable"
        } else {
            "Standard"
        },
        cx,
    )
    .into_any_element();

    let update_section = render_update_management_section(view, cx);

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(brand_card)
        .child(update_section)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("运行环境", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-about-mode",
                            "运行模式",
                            Some("便携模式将配置与日志存放于程序同级 data 目录"),
                            mode_trailing,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-about-data-dir",
                            "数据目录",
                            None,
                            data_dir_trailing,
                            false,
                            cx,
                        )),
                ),
        )
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("开源许可与合规", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-about-gpl",
                            "客户端与核心许可",
                            Some("TsubasaX 桌面端与裁剪版 sing-box 数据面遵循 GPL-3.0 协议"),
                            mono_pill("GPL-3.0", cx).into_any_element(),
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-about-polyform",
                            "Tsubasa 协议组件边界",
                            Some("outbound/tsubasa 严格隔离于可插拔出站边界内，仅限非商业用途"),
                            mono_pill("PolyForm-Noncommercial-1.0.0", cx).into_any_element(),
                            false,
                            cx,
                        )),
                ),
        )
}

fn truncated_mono_pill(
    id: &'static str,
    text: String,
    max_width_px: f32,
    cx: &App,
) -> impl IntoElement {
    let pal = theme::palette(cx);
    let tip = text.clone();
    div()
        .id(id)
        .max_w(px(max_width_px))
        .px_2()
        .py_0p5()
        .rounded(px(6.0))
        .bg(pal.subtle_fill)
        .font(theme::mono_font(cx))
        .text_size(text_size(TextRole::Label))
        .text_color(pal.text_secondary)
        .truncate()
        .tooltip(move |window, cx| Tooltip::new(tip.clone()).build(window, cx))
        .child(text)
}

fn setting_row(
    id: impl Into<ElementId>,
    label: &'static str,
    subtitle: Option<&str>,
    trailing: AnyElement,
    show_divider: bool,
    cx: &App,
) -> gpui_kit::Stateful<gpui_kit::Div> {
    let pal = theme::palette(cx);
    let mut left = v_flex().min_w_0().gap(px(2.0)).child(
        div()
            .text_size(text_size(TextRole::CardTitle))
            .font_weight(FontWeight::MEDIUM)
            .text_color(pal.text_primary)
            .child(label),
    );
    if let Some(sub) = subtitle {
        left = left.child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(sub.to_string()),
        );
    }

    let mut row = h_flex()
        .id(id)
        .w_full()
        .min_h(px(45.0))
        .px(px(16.0))
        .py(px(8.0))
        .justify_between()
        .items_center()
        .gap_4()
        .child(left)
        .child(div().flex_shrink_0().child(trailing));

    if show_divider {
        row = row.border_b_1().border_color(pal.separator);
    }
    row
}

fn apply_remote_dns_default_server(settings: &mut AppSettings, proto: RemoteDnsProtocol) {
    match proto {
        RemoteDnsProtocol::Doq => {
            if settings.dns.remote_server.is_empty() || settings.dns.remote_server == "1.1.1.1" {
                settings.dns.remote_server = "dns.adguard-dns.com".to_string();
            }
        }
        RemoteDnsProtocol::Doh | RemoteDnsProtocol::Dot => {
            if settings.dns.remote_server.is_empty()
                || settings.dns.remote_server == "dns.adguard-dns.com"
            {
                settings.dns.remote_server = "1.1.1.1".to_string();
            }
        }
    }
}

fn launch_uninstall_wizard(
    view: &TsubasaXAppView,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) {
    let sandbox = view.controller.paths().portable;
    let current_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(std::path::Path::to_path_buf));
    let install_dir = if sandbox {
        current_dir
    } else {
        crate::setup_engine::read_registered_install_location().or(current_dir)
    };
    let Some(dir) = install_dir else {
        view.push_toast(false, "无法定位当前安装目录", window, cx);
        return;
    };
    match crate::setup_engine::relaunch_uninstaller_from_temp_if_needed(&dir, sandbox, None) {
        Ok(true) => {
            view.controller
                .shutdown_blocking(std::time::Duration::from_secs(5));
            cx.quit();
        }
        Ok(false) => {
            if let Ok(exe) = std::env::current_exe() {
                let mut cmd = std::process::Command::new(exe);
                cmd.arg("--uninstall-wizard").arg("--install-dir").arg(&dir);
                if sandbox {
                    cmd.arg("--sandbox");
                }
                if let Err(err) = cmd.spawn() {
                    view.push_toast(false, &format!("启动卸载向导失败: {err}"), window, cx);
                }
            }
        }
        Err(err) => {
            view.push_toast(false, &err, window, cx);
        }
    }
}

fn parse_bypass_entries(raw: &str) -> Vec<String> {
    raw.split(['\n', '\r', ','])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .collect()
}

impl TsubasaXAppView {
    pub fn open_mixed_port_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let current = self.snapshot.config.settings.mixed_port.to_string();
        let port_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("7890")
                .default_value(current)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                port_input.focus_handle(cx).focus(window, cx);
            }
            let input_ok = port_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = input_ok.read(cx).value().to_string();
                let Ok(port) = raw.trim().parse::<u16>() else {
                    window.push_notification(
                        Notification::warning("端口号需为 1024–65535 之间的整数"),
                        cx,
                    );
                    return false;
                };
                if port < MIN_MIXED_PORT {
                    window.push_notification(
                        Notification::warning("端口号需为 1024–65535 之间的整数"),
                        cx,
                    );
                    return false;
                }
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.mixed_port = port;
                })));
                window.push_notification(Notification::success("网络设置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("修改本地混合端口")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("端口号（1024–65535）").text_xs())
                        .child(Input::new(&port_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    pub fn open_bypass_list_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let initial = self.snapshot.config.settings.system_proxy_bypass.join("\n");
        let textarea = cx.new(|cx| {
            TextareaState::new(window, cx)
                .placeholder("localhost\n127.*\n10.*\n<local>")
                .default_value(initial)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                textarea.focus_handle(cx).focus(window, cx);
            }
            let area_ok = textarea.clone();
            let area_reset = textarea.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = area_ok.read(cx).value().to_string();
                let entries = parse_bypass_entries(&raw);
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.system_proxy_bypass = entries;
                })));
                window.push_notification(Notification::success("网络设置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);
            let on_btn = Rc::clone(&on_confirm);

            let footer = DialogFooter::new()
                .w_full()
                .child(
                    Button::new("set-bypass-reset")
                        .ghost()
                        .label("恢复默认")
                        .on_click(move |_, window, cx| {
                            let default_text =
                                AppSettings::default().system_proxy_bypass.join("\n");
                            area_reset.update(cx, |state, cx| {
                                state.set_value(default_text, window, cx);
                            });
                        }),
                )
                .child(div().flex_1())
                .child(
                    Button::new("dialog-cancel")
                        .label("取消")
                        .on_click(|_, window, cx| {
                            window.close_dialog(cx);
                        }),
                )
                .child(Button::new("dialog-ok").primary().label("保存").on_click(
                    move |_, window, cx| {
                        if on_btn(window, cx) {
                            window.close_dialog(cx);
                        }
                    },
                ));

            dialog
                .title("代理绕过列表")
                .child(
                    v_flex()
                        .gap_2p5()
                        .child(
                            Label::new(
                                "每行填写一个域名、后缀或 CIDR 网段，开启系统代理时自动直连。",
                            )
                            .text_xs(),
                        )
                        .child(
                            Textarea::new(&textarea)
                                .h(px(180.0))
                                .font(theme::mono_font(cx)),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(footer)
        });
    }

    pub fn open_tun_mtu_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let current = self.snapshot.config.settings.tun.mtu.to_string();
        let mtu_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("1500")
                .default_value(current)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                mtu_input.focus_handle(cx).focus(window, cx);
            }
            let input_ok = mtu_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = input_ok.read(cx).value().to_string();
                let Ok(mtu) = raw.trim().parse::<u32>() else {
                    window.push_notification(
                        Notification::warning("MTU 需为 576–9000 之间的整数"),
                        cx,
                    );
                    return false;
                };
                if !(MIN_TUN_MTU..=MAX_TUN_MTU).contains(&mtu) {
                    window.push_notification(
                        Notification::warning("MTU 需为 576–9000 之间的整数"),
                        cx,
                    );
                    return false;
                }
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.tun.mtu = mtu;
                })));
                window.push_notification(Notification::success("网络设置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("修改虚拟网卡 MTU")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("MTU 值（576–9000，默认 1500）").text_xs())
                        .child(Input::new(&mtu_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    pub fn open_remote_dns_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let current = self.snapshot.config.settings.dns.remote_server.clone();
        let server_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("1.1.1.1 或 dns.adguard-dns.com")
                .default_value(current)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                server_input.focus_handle(cx).focus(window, cx);
            }
            let input_ok = server_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let server = input_ok.read(cx).value().trim().to_string();
                if server.is_empty() {
                    window.push_notification(Notification::warning("远程 DNS 服务器不能为空"), cx);
                    return false;
                }
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.dns.remote_server = server;
                })));
                window.push_notification(Notification::success("配置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("修改远程 DNS 服务器")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("服务器地址或域名").text_xs())
                        .child(Input::new(&server_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    pub fn open_direct_dns_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let current = self.snapshot.config.settings.dns.direct_server.clone();
        let server_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder(DEFAULT_DIRECT_DNS)
                .default_value(current)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                server_input.focus_handle(cx).focus(window, cx);
            }
            let input_ok = server_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = input_ok.read(cx).value().trim().to_string();
                let server = if raw.is_empty() {
                    DEFAULT_DIRECT_DNS.to_string()
                } else {
                    raw
                };
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.dns.direct_server = server;
                })));
                window.push_notification(Notification::success("配置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("修改直连 DNS 服务器")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("服务器地址（留空恢复 223.5.5.5）").text_xs())
                        .child(Input::new(&server_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    pub fn open_bootstrap_dns_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let current = self.snapshot.config.settings.dns.bootstrap_server.clone();
        let ip_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("例如 223.5.5.5（留空使用系统 DNS）")
                .default_value(current)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                ip_input.focus_handle(cx).focus(window, cx);
            }
            let input_ok = ip_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = input_ok.read(cx).value().trim().to_string();
                if !raw.is_empty() && raw.parse::<IpAddr>().is_err() {
                    window.push_notification(
                        Notification::warning("Bootstrap DNS 必须填写有效的 IPv4 或 IPv6 地址"),
                        cx,
                    );
                    return false;
                }
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.dns.bootstrap_server = raw;
                })));
                window.push_notification(Notification::success("配置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("修改 Bootstrap DNS IP")
                .child(
                    v_flex()
                        .gap_2()
                        .child(
                            Label::new("引导 DNS IP 地址（IPv4 / IPv6，留空则使用系统默认）")
                                .text_xs(),
                        )
                        .child(Input::new(&ip_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    pub fn open_url_test_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let current = self.snapshot.config.settings.url_test_url.clone();
        let url_input = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder(DEFAULT_URL_TEST)
                .default_value(current)
        });
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                url_input.focus_handle(cx).focus(window, cx);
            }
            let input_ok = url_input.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let raw = input_ok.read(cx).value().trim().to_string();
                let url = if raw.is_empty() {
                    DEFAULT_URL_TEST.to_string()
                } else if is_valid_http_url(&raw) {
                    raw
                } else {
                    window.push_notification(
                        Notification::warning("请输入有效的 http:// 或 https:// 测速地址"),
                        cx,
                    );
                    return false;
                };
                ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.url_test_url = url;
                })));
                window.push_notification(Notification::success("配置已生效"), cx);
                true
            });
            let on_key = Rc::clone(&on_confirm);

            dialog
                .title("修改延迟测速 URL")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("HTTP / HTTPS 测速地址（留空恢复默认）").text_xs())
                        .child(Input::new(&url_input)),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "保存", on_confirm))
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_global_protocol_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let lang = self.snapshot.config.settings.language;
        let initial = self.snapshot.config.settings.protocol_defaults.clone();
        let paths_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("留空默认")
                .default_value(initial.paths.map_or_else(String::new, |v| v.to_string()))
        });
        let hop_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 30s")
                .default_value(initial.hop.clone())
        });
        let max_rate_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 30M / 1.5G / 0")
                .default_value(initial.max_rate.clone())
        });
        let conn_window_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("字节数，留空默认")
                .default_value(
                    initial
                        .conn_window
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let mtu_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("留空默认")
                .default_value(initial.mtu.map_or_else(String::new, |v| v.to_string()))
        });
        let fec_min_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("正整数")
                .default_value(
                    initial
                        .fec_min_redundancy
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let fec_target_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 0.01")
                .default_value(
                    initial
                        .fec_residual_target
                        .map_or_else(String::new, |v| v.to_string()),
                )
        });
        let fb_timeout_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 8s")
                .default_value(initial.fallback_timeout.clone())
        });
        let autotune_in = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("如 30m（仅混淆模式生效）")
                .default_value(initial.autotune.clone())
        });
        let fec_tri = cx.new(|_| initial.fec);
        let harq_tri = cx.new(|_| initial.harq);
        let no_tail_repair_tri = cx.new(|_| initial.no_tail_repair);
        let uos_tri = cx.new(|_| initial.udp_over_stream);
        let h3_tri = cx.new(|_| initial.http3_downgrade);
        let rests_tri = cx.new(|_| initial.rests);

        let ctrl = self.controller.clone();
        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let paths_ok = paths_in.clone();
            let hop_ok = hop_in.clone();
            let max_rate_ok = max_rate_in.clone();
            let conn_window_ok = conn_window_in.clone();
            let mtu_ok = mtu_in.clone();
            let fec_min_ok = fec_min_in.clone();
            let fec_target_ok = fec_target_in.clone();
            let fb_timeout_ok = fb_timeout_in.clone();
            let autotune_ok = autotune_in.clone();
            let fec_ok = fec_tri.clone();
            let harq_ok = harq_tri.clone();
            let no_tail_repair_ok = no_tail_repair_tri.clone();
            let uos_ok = uos_tri.clone();
            let h3_ok = h3_tri.clone();
            let rests_ok = rests_tri.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                match parse_protocol_tuning_fields(
                    &paths_ok.read(cx).value(),
                    &hop_ok.read(cx).value(),
                    *fec_ok.read(cx),
                    &fec_min_ok.read(cx).value(),
                    &fec_target_ok.read(cx).value(),
                    *harq_ok.read(cx),
                    *no_tail_repair_ok.read(cx),
                    &autotune_ok.read(cx).value(),
                    *uos_ok.read(cx),
                    &max_rate_ok.read(cx).value(),
                    &conn_window_ok.read(cx).value(),
                    &mtu_ok.read(cx).value(),
                    *h3_ok.read(cx),
                    *rests_ok.read(cx),
                    &fb_timeout_ok.read(cx).value(),
                ) {
                    Ok(tuning) => {
                        ctrl_ok.send(UiCommand::UpdateSettings(Box::new(move |s| {
                            s.protocol_defaults = tuning;
                        })));
                        window.push_notification(Notification::success("全局协议参数已保存"), cx);
                        true
                    }
                    Err(err_msg) => {
                        window.push_notification(Notification::error(err_msg), cx);
                        false
                    }
                }
            });
            let on_key = Rc::clone(&on_confirm);
            let on_btn = Rc::clone(&on_confirm);
            let ctrl_reset = ctrl.clone();

            let footer = DialogFooter::new()
                .w_full()
                .child(
                    Button::new("global-proto-reset")
                        .ghost()
                        .label("恢复全部默认")
                        .on_click(move |_, window, cx| {
                            ctrl_reset.send(UiCommand::UpdateSettings(Box::new(|s| {
                                s.protocol_defaults = ProtocolTuning::default();
                            })));
                            window.push_notification(
                                Notification::success("已恢复全部默认协议参数"),
                                cx,
                            );
                            window.close_dialog(cx);
                        }),
                )
                .child(div().flex_1())
                .child(
                    Button::new("dialog-cancel")
                        .label("取消")
                        .on_click(|_, window, cx| window.close_dialog(cx)),
                )
                .child(Button::new("dialog-ok").primary().label("保存").on_click(
                    move |_, window, cx| {
                        if on_btn(window, cx) {
                            window.close_dialog(cx);
                        }
                    },
                ));

            dialog
                .w(px(500.0))
                .title("全局高级协议参数")
                .child(
                    div()
                        .id("global-proto-dialog-scroll")
                        .max_h(px(460.0))
                        .overflow_y_scrollbar()
                        .pr_1()
                        .child(
                            v_flex()
                                .gap_2p5()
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
                                                .child(
                                                    Label::new("流控窗口（conn_window）").text_xs(),
                                                )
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
                                                .child(
                                                    Label::new("回退超时（fallback_timeout）")
                                                        .text_xs(),
                                                )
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
                                .child(settings_tristate_row(
                                    "set-proto-fec",
                                    "FEC 前向纠错",
                                    &fec_tri,
                                    cx,
                                ))
                                .child(settings_tristate_row(
                                    "set-proto-harq",
                                    "HARQ 重传",
                                    &harq_tri,
                                    cx,
                                ))
                                .child(settings_tristate_row(
                                    "set-proto-no-tail-repair",
                                    "禁用尾包修复（no_tail_repair）",
                                    &no_tail_repair_tri,
                                    cx,
                                ))
                                .child(
                                    v_flex()
                                        .gap_1()
                                        .child(
                                            Label::new(
                                                "混淆前缀自动寻优（autotune，仅混淆模式生效）",
                                            )
                                            .text_xs(),
                                        )
                                        .child(Input::new(&autotune_in).small()),
                                )
                                .child(
                                    v_flex()
                                        .w_full()
                                        .gap_1()
                                        .child(settings_tristate_row(
                                            "set-proto-uos",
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
                                .child(settings_tristate_row(
                                    "set-proto-h3",
                                    "HTTP/3 主动降级",
                                    &h3_tri,
                                    cx,
                                ))
                                .child(settings_tristate_row(
                                    "set-proto-rests",
                                    "QUIC 空闲静默（rests）",
                                    &rests_tri,
                                    cx,
                                )),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(footer)
        });
    }

    #[allow(clippy::too_many_lines)]
    pub fn open_export_backup_dialog(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let mode_state = cx.new(|_| BackupExportMode::Redacted);
        let cred_ack_state = cx.new(|_| false);
        let cfg_snapshot = self.snapshot.config.clone();
        let data_dir = self.controller.paths().data_dir.clone();

        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let mode = *mode_state.read(cx);
            let cred_ack = *cred_ack_state.read(cx);
            let mode_idx = usize::from(mode == BackupExportMode::WithCredentials);
            let mode_tab = mode_state.clone();
            let ack_cb = cred_ack_state.clone();

            let mode_ok = mode_state.clone();
            let ack_ok = cred_ack_state.clone();
            let cfg_ok = cfg_snapshot.clone();
            let dir_ok = data_dir.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let selected_mode = *mode_ok.read(cx);
                if selected_mode == BackupExportMode::WithCredentials && !*ack_ok.read(cx) {
                    window.push_notification(
                        Notification::warning("含凭据导出前请先勾选安全确认项"),
                        cx,
                    );
                    return false;
                }
                let backup = match export_backup_prefer_ssot(&cfg_ok, selected_mode) {
                    Ok(b) => b,
                    Err(err) => {
                        window.push_notification(
                            Notification::error(format!("生成配置备份失败：{err}")),
                            cx,
                        );
                        return false;
                    }
                };
                let json_bytes = match serde_json::to_vec_pretty(&backup) {
                    Ok(bytes) => bytes,
                    Err(err) => {
                        window.push_notification(
                            Notification::error(format!("序列化配置备份失败：{err}")),
                            cx,
                        );
                        return false;
                    }
                };
                let initial_dir = std::env::var_os("USERPROFILE")
                    .map(|p| std::path::PathBuf::from(p).join("Desktop"))
                    .filter(|d| d.is_dir())
                    .unwrap_or_else(|| dir_ok.clone());
                let suffix = if selected_mode == BackupExportMode::Redacted {
                    "redacted"
                } else {
                    "full"
                };
                let file_name = format!("tsubasax-backup-{suffix}.json");
                let prompt = cx.prompt_for_new_path(&initial_dir, Some(&file_name));
                window
                    .spawn(cx, async move |cx| {
                        let Ok(Ok(Some(mut path))) = prompt.await else {
                            return;
                        };
                        if path.extension().is_none() {
                            path.set_extension("json");
                        }
                        let write_res = std::fs::write(&path, &json_bytes);
                        let _ = cx.update(|window, cx| match write_res {
                            Ok(()) => window.push_notification(
                                Notification::success(format!("配置已导出至 {}", path.display())),
                                cx,
                            ),
                            Err(err) => window.push_notification(
                                Notification::error(format!("写入备份文件失败：{err}")),
                                cx,
                            ),
                        });
                    })
                    .detach();
                true
            });
            let on_key = Rc::clone(&on_confirm);

            let cred_warning = (mode == BackupExportMode::WithCredentials).then(|| {
                v_flex()
                    .gap_2()
                    .p(px(10.0))
                    .rounded(px(8.0))
                    .bg(pal.warning.opacity(0.10))
                    .border_1()
                    .border_color(pal.warning.opacity(0.35))
                    .child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.warning)
                            .child(
                                "含凭据导出将明文包含手动节点密码与完整订阅令牌，请妥善保管导出文件，勿上传至公开位置。",
                            ),
                    )
                    .child(
                        Checkbox::new("export-backup-cred-ack")
                            .small()
                            .checked(cred_ack)
                            .label("我已知晓风险，确认导出包含明文凭据")
                            .on_change(move |checked: &bool, window, cx| {
                                ack_cb.update(cx, |v, cx| {
                                    *v = *checked;
                                    cx.notify();
                                });
                                window.refresh();
                            }),
                    )
            });

            dialog
                .w(px(460.0))
                .title("导出配置备份")
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            div()
                                .text_size(text_size(TextRole::Body))
                                .text_color(pal.text_secondary)
                                .child("包含手动节点、订阅列表、自定义规则、策略组、自定义规则集与核心设置。"),
                        )
                        .child(
                            TabBar::new("export-backup-mode")
                                .segmented()
                                .small()
                                .selected_index(mode_idx)
                                .on_click(move |i: &usize, window, cx| {
                                    let next = if *i == 1 {
                                        BackupExportMode::WithCredentials
                                    } else {
                                        BackupExportMode::Redacted
                                    };
                                    mode_tab.update(cx, |v, cx| {
                                        *v = next;
                                        cx.notify();
                                    });
                                    window.refresh();
                                })
                                .child(Tab::new().label("脱敏导出（推荐）"))
                                .child(Tab::new().label("含凭据导出")),
                        )
                        .children(cred_warning),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "选择保存位置…", on_confirm))
        });
    }

    pub fn prompt_import_backup_file(&self, window: &mut Window, cx: &mut Context<Self>) {
        let prompt = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("选择 TsubasaX 配置备份 JSON 文件".into()),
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
                    let bytes = match std::fs::read(&first) {
                        Ok(b) => b,
                        Err(err) => {
                            this.push_toast(false, &format!("读取备份文件失败：{err}"), window, cx);
                            return;
                        }
                    };
                    match validate_backup_prefer_ssot(&bytes) {
                        Ok(validated) => {
                            this.open_import_backup_preview_dialog(validated, window, cx);
                        }
                        Err(err) => {
                            this.push_toast(false, &format!("配置备份校验失败：{err}"), window, cx);
                        }
                    }
                }
                Ok(None) => {}
                Err(err) => {
                    this.push_toast(false, &format!("打开文件选择器失败：{err}"), window, cx);
                }
            });
        })
        .detach();
    }

    #[allow(clippy::too_many_lines)]
    fn open_import_backup_preview_dialog(
        &self,
        validated: ValidateBackupResponse,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let mode_state = cx.new(|_| BackupImportMode::Merge);
        let ctrl = self.controller.clone();
        let validated_rc = Rc::new(validated);

        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let mode = *mode_state.read(cx);
            let mode_idx = usize::from(mode == BackupImportMode::Overwrite);
            let mode_tab = mode_state.clone();
            let v = &validated_rc;
            let sum = &v.summary;

            let mode_ok = mode_state.clone();
            let backup_ok = v.backup.clone();
            let ctrl_ok = ctrl.clone();

            let on_confirm: DialogConfirmFn = Rc::new(move |_window, cx| {
                let selected_mode = *mode_ok.read(cx);
                ctrl_ok.send(UiCommand::ImportBackup {
                    backup: Box::new(backup_ok.clone()),
                    mode: selected_mode,
                });
                true
            });
            let on_key = Rc::clone(&on_confirm);

            let warnings_block = (!v.warnings.is_empty()).then(|| {
                let mut box_v = v_flex()
                    .gap_1()
                    .p(px(10.0))
                    .rounded(px(8.0))
                    .bg(pal.warning.opacity(0.10))
                    .border_1()
                    .border_color(pal.warning.opacity(0.35));
                for w in &v.warnings {
                    box_v = box_v.child(
                        div()
                            .text_size(text_size(TextRole::Caption))
                            .text_color(pal.warning)
                            .child(w.clone()),
                    );
                }
                box_v
            });

            dialog
                .w(px(480.0))
                .title("导入配置备份（预览与校验）")
                .child(
                    v_flex()
                        .gap_3()
                        .child(
                            grouped_card(cx).child(
                                v_flex()
                                    .w_full()
                                    .px(px(14.0))
                                    .py(px(10.0))
                                    .gap(px(5.0))
                                    .child(proto_kv_line(
                                        "来源平台 / Schema 版本",
                                        format!(
                                            "{} / v{}{}",
                                            v.backup.source_platform,
                                            v.schema_version,
                                            if v.redacted {
                                                "（脱敏）"
                                            } else {
                                                "（含凭据）"
                                            }
                                        ),
                                        cx,
                                    ))
                                    .child(proto_kv_line(
                                        "手动节点",
                                        format!(
                                            "{} 个（缺凭据 {} 个）",
                                            sum.manual_node_count, sum.nodes_missing_credentials
                                        ),
                                        cx,
                                    ))
                                    .child(proto_kv_line(
                                        "订阅源",
                                        format!(
                                            "{} 个（已脱敏 {} 个）",
                                            sum.subscription_count, sum.subscriptions_redacted
                                        ),
                                        cx,
                                    ))
                                    .child(proto_kv_line(
                                        "规则 / 策略组 / 自定义规则集",
                                        format!(
                                            "{} 条 / {} 组 / {} 项",
                                            sum.user_rule_count,
                                            sum.custom_group_count,
                                            sum.custom_rule_set_count
                                        ),
                                        cx,
                                    )),
                            ),
                        )
                        .children(warnings_block)
                        .child(
                            v_flex()
                                .gap_1()
                                .child(Label::new("导入方式").text_xs())
                                .child(
                                    TabBar::new("import-backup-mode")
                                        .segmented()
                                        .small()
                                        .selected_index(mode_idx)
                                        .on_click(move |i: &usize, window, cx| {
                                            let next = if *i == 1 {
                                                BackupImportMode::Overwrite
                                            } else {
                                                BackupImportMode::Merge
                                            };
                                            mode_tab.update(cx, |v, cx| {
                                                *v = next;
                                                cx.notify();
                                            });
                                            window.refresh();
                                        })
                                        .child(Tab::new().label("合并导入（保留现有）"))
                                        .child(Tab::new().label("覆盖导入（替换全部）")),
                                ),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "确认导入", on_confirm))
        });
    }

    pub fn open_release_notes_dialog(
        &self,
        release: crate::updater::UpdateReleaseInfo,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let notes = if release.release_notes.trim().is_empty() {
                "该版本未附带更新说明。".to_string()
            } else {
                release.release_notes.clone()
            };
            dialog
                .w(px(500.0))
                .title(format!("更新说明 · v{}", release.version))
                .child(
                    v_flex()
                        .gap_2p5()
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_tertiary)
                                .child(format!(
                                    "标签：{} · 发布时间：{} · 体积：{}",
                                    release.tag_name,
                                    release.published_at,
                                    format_bytes(release.asset_size)
                                )),
                        )
                        .child(
                            div()
                                .id("release-notes-scroll")
                                .max_h(px(320.0))
                                .overflow_y_scrollbar()
                                .p(px(12.0))
                                .rounded(px(8.0))
                                .bg(pal.inset_fill)
                                .border_1()
                                .border_color(pal.separator)
                                .text_size(text_size(TextRole::Body))
                                .text_color(pal.text_primary)
                                .child(notes),
                        ),
                )
                .footer(
                    h_flex().w_full().justify_end().child(
                        Button::new("release-notes-close")
                            .primary()
                            .label("关闭")
                            .on_click(|_, window, cx| window.close_dialog(cx)),
                    ),
                )
        });
    }
}

fn settings_tristate_row(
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
fn render_update_management_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let settings = &view.snapshot.config.settings;
    let update_state = &view.snapshot.update_state;
    let is_checking = matches!(update_state, UpdateUiState::Checking);
    let is_downloading = matches!(update_state, UpdateUiState::Downloading { .. });

    let auto_check_switch = Switch::new("set-auto-check-updates")
        .checked(settings.auto_check_updates)
        .accessibility_label("自动检查更新")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let val = *checked;
            this.snapshot.config.settings.auto_check_updates = val;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.auto_check_updates = val;
                })));
        }))
        .into_any_element();

    let (status_title, status_sub, action_area) = match update_state {
        UpdateUiState::Idle => (
            format!("当前版本 v{}", crate::setup_engine::APP_VERSION),
            "点击右侧按钮从 GitHub Releases 检查新版本".to_string(),
            Button::new("set-check-updates")
                .outline()
                .with_size(Size::Small)
                .icon(LucideIcon::RefreshCw)
                .label("检查更新")
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller
                        .send(UiCommand::CheckForUpdates { manual: true });
                }))
                .into_any_element(),
        ),
        UpdateUiState::Checking => (
            "正在检查更新…".to_string(),
            "正在查询 GitHub Releases 与更新清单".to_string(),
            Spinner::new()
                .with_size(Size::Small)
                .color(pal.brand)
                .into_any_element(),
        ),
        UpdateUiState::UpToDate { current_version } => (
            format!("v{current_version} 已是最新版本"),
            "未发现更高版本发布".to_string(),
            Button::new("set-check-updates-again")
                .outline()
                .with_size(Size::Small)
                .icon(LucideIcon::RefreshCw)
                .label("重新检查")
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller
                        .send(UiCommand::CheckForUpdates { manual: true });
                }))
                .into_any_element(),
        ),
        UpdateUiState::Available(info) => {
            let notes_info = info.clone();
            let sub_text = if info.can_auto_apply {
                format!(
                    "体积 {} · SHA-256 校验 · 升级保留配置与便携模式",
                    format_bytes(info.asset_size)
                )
            } else {
                format!(
                    "要求已安装版本 >= v{}，请手动下载安装",
                    info.minimum_source_version
                )
            };
            let html_url = info.html_url.clone();
            let can_apply = info.can_auto_apply;
            let primary_btn = if can_apply {
                Button::new("set-download-update")
                    .primary()
                    .with_size(Size::Small)
                    .icon(LucideIcon::Download)
                    .label("下载更新")
                    .on_click(cx.listener(|this, _, _, _| {
                        this.controller.send(UiCommand::DownloadUpdate);
                    }))
                    .into_any_element()
            } else {
                Button::new("set-open-release-url")
                    .outline()
                    .with_size(Size::Small)
                    .icon(LucideIcon::ExternalLink)
                    .label("打开发布页")
                    .on_click(move |_, _, cx| {
                        if !html_url.is_empty() {
                            cx.open_url(&html_url);
                        }
                    })
                    .into_any_element()
            };
            (
                format!("发现新版本 v{}", info.version),
                sub_text,
                h_flex()
                    .gap_2()
                    .items_center()
                    .child(
                        Button::new("set-view-release-notes")
                            .ghost()
                            .with_size(Size::Small)
                            .label("更新说明…")
                            .on_click(cx.listener(move |this, _, window, cx| {
                                this.open_release_notes_dialog(notes_info.clone(), window, cx);
                            })),
                    )
                    .child(primary_btn)
                    .into_any_element(),
            )
        }
        UpdateUiState::Downloading {
            release,
            downloaded,
            total,
        } => {
            #[allow(clippy::cast_precision_loss)]
            let pct = if *total > 0 {
                (*downloaded as f64 / *total as f64 * 100.0).clamp(0.0, 100.0)
            } else {
                0.0
            };
            (
                format!("正在下载 v{}（{pct:.0}%）", release.version),
                format!("{} / {}", format_bytes(*downloaded), format_bytes(*total)),
                Spinner::new()
                    .with_size(Size::Small)
                    .color(pal.brand)
                    .into_any_element(),
            )
        }
        UpdateUiState::ReadyToApply {
            release,
            payload_dir,
        } => {
            let notes_info = release.clone();
            let payload_for_apply = payload_dir.clone();
            let ver = release.version.clone();
            let ver_for_apply = release.version.clone();
            (
                format!("v{ver} 已下载并校验通过"),
                "点击后将优雅停止代理核心与 Helper，事务替换文件并自动重启".to_string(),
                h_flex()
                    .gap_2()
                    .items_center()
                    .child(
                        Button::new("set-ready-notes")
                            .ghost()
                            .with_size(Size::Small)
                            .label("更新说明…")
                            .on_click(cx.listener(move |this, _, window, cx| {
                                this.open_release_notes_dialog(notes_info.clone(), window, cx);
                            })),
                    )
                    .child(
                        Button::new("set-apply-update")
                            .primary()
                            .with_size(Size::Small)
                            .label("重启并应用更新")
                            .on_click(cx.listener(move |this, _, window, cx| {
                                apply_staged_update(
                                    this,
                                    &payload_for_apply,
                                    &ver_for_apply,
                                    window,
                                    cx,
                                );
                            })),
                    )
                    .into_any_element(),
            )
        }
        UpdateUiState::Error(err) => (
            "更新检查或下载失败".to_string(),
            err.clone(),
            Button::new("set-retry-updates")
                .outline()
                .with_size(Size::Small)
                .disabled(is_checking || is_downloading)
                .icon(LucideIcon::RefreshCw)
                .label("重试")
                .on_click(cx.listener(|this, _, _, _| {
                    this.controller
                        .send(UiCommand::CheckForUpdates { manual: true });
                }))
                .into_any_element(),
        ),
    };

    #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation)]
    let progress_bar = match update_state {
        UpdateUiState::Downloading {
            downloaded, total, ..
        } if *total > 0 => {
            let ratio = (*downloaded as f64 / *total as f64).clamp(0.0, 1.0) as f32;
            Some(
                div().w_full().px(px(16.0)).pb(px(10.0)).child(
                    div()
                        .w_full()
                        .h(px(5.0))
                        .rounded_full()
                        .bg(pal.subtle_fill)
                        .overflow_hidden()
                        .child(
                            div()
                                .h_full()
                                .w(relative(ratio))
                                .rounded_full()
                                .bg(pal.brand),
                        ),
                ),
            )
        }
        _ => None,
    };

    let status_row = h_flex()
        .id("set-row-update-status")
        .w_full()
        .min_h(px(52.0))
        .px(px(16.0))
        .py(px(10.0))
        .justify_between()
        .items_center()
        .gap_4()
        .border_b_1()
        .border_color(pal.separator)
        .child(
            v_flex()
                .min_w_0()
                .flex_1()
                .gap(px(2.0))
                .child(
                    div()
                        .text_size(text_size(TextRole::CardTitle))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(pal.text_primary)
                        .child(status_title),
                )
                .child(
                    div()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_tertiary)
                        .child(status_sub),
                ),
        )
        .child(div().flex_shrink_0().child(action_area));

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(section_label("软件更新", cx))
        .child(
            grouped_card(cx)
                .child(status_row)
                .children(progress_bar)
                .child(setting_row(
                    "set-row-auto-check-updates",
                    "启动时自动检查更新",
                    Some("在后台检查 GitHub Releases 新版本（不自动覆盖安装）"),
                    auto_check_switch,
                    false,
                    cx,
                )),
        )
}

fn apply_staged_update(
    view: &TsubasaXAppView,
    payload_dir: &std::path::Path,
    new_version: &str,
    window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) {
    let Some(target_dir) = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(std::path::Path::to_path_buf))
    else {
        view.push_toast(false, "无法定位当前程序目录", window, cx);
        return;
    };
    #[cfg(target_os = "windows")]
    {
        view.controller
            .shutdown_blocking(std::time::Duration::from_secs(5));
        match crate::setup_engine::relaunch_updater_from_temp(
            payload_dir,
            &target_dir,
            Some(new_version),
        ) {
            Ok(()) => {
                cx.quit();
            }
            Err(err) => {
                view.push_toast(false, &format!("启动更新程序失败：{err}"), window, cx);
            }
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = (payload_dir, target_dir, new_version);
        view.push_toast(false, "仅 Windows 平台支持应用内原地更新", window, cx);
    }
}

#[allow(clippy::too_many_lines)]
fn render_lan_devices_section(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let pal = theme::palette(cx);
    let lang = view.snapshot.config.settings.language;
    let devices = &view.snapshot.config.settings.lan_devices;
    let port = view.snapshot.config.settings.mixed_port;

    let mut card = grouped_card(cx);
    if devices.is_empty() {
        card = card.child(
            div()
                .w_full()
                .px(px(16.0))
                .py(px(12.0))
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(t(lang, TextKey::LanDevicesEmpty)),
        );
    } else {
        for (idx, dev) in devices.iter().enumerate() {
            let dev_id = dev.id;
            let dev_clone = dev.clone();
            let dev_name_revoke = dev.name.clone();
            let is_last = idx + 1 == devices.len();
            let key_hint = if dev.enabled {
                "txlan_•••• · 已启用"
            } else {
                "txlan_•••• · 已停用"
            };
            let mut row = h_flex()
                .id(SharedString::from(format!("set-lan-dev-{idx}")))
                .w_full()
                .min_h(px(48.0))
                .px(px(16.0))
                .py(px(8.0))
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
                                .child(dev.name.clone()),
                        )
                        .child(
                            div()
                                .font(theme::mono_font(cx))
                                .text_size(text_size(TextRole::Caption))
                                .text_color(pal.text_tertiary)
                                .child(key_hint),
                        ),
                )
                .child(
                    h_flex()
                        .gap_2()
                        .items_center()
                        .child(
                            Switch::new(SharedString::from(format!("set-lan-dev-en-{idx}")))
                                .small()
                                .checked(dev.enabled)
                                .accessibility_label("启用设备密钥")
                                .on_change(cx.listener(move |this, checked: &bool, _, _| {
                                    this.controller.send(UiCommand::ToggleLanDevice {
                                        id: dev_id,
                                        enabled: *checked,
                                    });
                                })),
                        )
                        .child(
                            Button::new(SharedString::from(format!("set-lan-dev-qr-{idx}")))
                                .ghost()
                                .with_size(Size::XSmall)
                                .icon(LucideIcon::QrCode)
                                .label(t(lang, TextKey::LanDevicesShowQr))
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.open_lan_device_qr_dialog(
                                        dev_clone.clone(),
                                        port,
                                        window,
                                        cx,
                                    );
                                })),
                        )
                        .child(
                            Button::new(SharedString::from(format!("set-lan-dev-del-{idx}")))
                                .ghost()
                                .with_size(Size::XSmall)
                                .icon(LucideIcon::Trash)
                                .tooltip(t(lang, TextKey::LanDevicesRevoke))
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    let ctrl = this.controller.clone();
                                    this.confirm_action(
                                        format!("吊销设备「{dev_name_revoke}」的访问密钥？"),
                                        "吊销后该设备将立即无法通过局域网代理接入并自动重载配置。",
                                        "确认吊销",
                                        true,
                                        window,
                                        cx,
                                        move || {
                                            ctrl.send(UiCommand::RevokeLanDevice(dev_id));
                                        },
                                    );
                                })),
                        ),
                );
            if !is_last {
                row = row.border_b_1().border_color(pal.separator);
            }
            card = card.child(row);
        }
    }

    v_flex()
        .w_full()
        .gap(px(6.0))
        .child(
            h_flex()
                .w_full()
                .items_center()
                .justify_between()
                .child(section_label(t(lang, TextKey::LanDevicesTitle), cx))
                .child(
                    Button::new("set-add-lan-device")
                        .outline()
                        .with_size(Size::XSmall)
                        .icon(LucideIcon::Plus)
                        .label(t(lang, TextKey::LanDevicesAdd))
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.open_add_lan_device_dialog(window, cx);
                        })),
                ),
        )
        .child(
            div()
                .text_size(text_size(TextRole::Caption))
                .text_color(pal.text_tertiary)
                .child(t(lang, TextKey::LanDevicesSubtitle)),
        )
        .child(card)
}

impl TsubasaXAppView {
    pub fn open_add_lan_device_dialog(&self, window: &mut Window, cx: &mut Context<Self>) {
        let name_in = cx.new(|cx| InputState::new(window, cx).placeholder("例如 AppleTV / Switch"));
        let focus_once = Cell::new(true);
        let ctrl = self.controller.clone();

        window.open_dialog(cx, move |dialog, window, cx| {
            if focus_once.replace(false) {
                name_in.focus_handle(cx).focus(window, cx);
            }
            let n_ok = name_in.clone();
            let c_ok = ctrl.clone();
            let on_confirm: DialogConfirmFn = Rc::new(move |window, cx| {
                let name = n_ok.read(cx).value().trim().to_string();
                if name.is_empty() {
                    window.push_notification(Notification::warning("请输入设备名称"), cx);
                    return false;
                }
                c_ok.send(UiCommand::AddLanDevice { name });
                true
            });
            let on_key = Rc::clone(&on_confirm);
            dialog
                .w(px(400.0))
                .title("添加局域网设备密钥")
                .child(
                    v_flex()
                        .gap_2()
                        .child(Label::new("设备名称（将作为代理用户名）").text_xs())
                        .child(Input::new(&name_in).small())
                        .child(
                            Label::new("将自动生成 256-bit 随机访问密钥（txlan_ 前缀），仅允许私有局域网源 IP 接入。")
                                .text_xs(),
                        ),
                )
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(true)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("取消", "生成密钥", on_confirm))
        });
    }

    pub fn open_lan_device_qr_dialog(
        &self,
        device: LanDeviceKey,
        port: u16,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let host = local_lan_host_hint();
        let http_uri = device.http_proxy_uri(&host, port);
        let socks_uri = device.socks5_proxy_uri(&host, port);
        let qr_image = generate_qr_png(&http_uri, 8)
            .ok()
            .map(|bytes| Arc::new(GpuiImage::from_bytes(GpuiImageFormat::Png, bytes)));

        window.open_dialog(cx, move |dialog, _window, cx| {
            let pal = theme::palette(cx);
            let http_copy = http_uri.clone();
            let socks_copy = socks_uri.clone();
            let on_confirm: DialogConfirmFn = Rc::new(|_, _| true);
            let on_key = Rc::clone(&on_confirm);

            let mut body = v_flex().w_full().items_center().gap_3();
            if let Some(image) = qr_image.clone() {
                body = body.child(
                    div()
                        .p(px(10.0))
                        .rounded(px(10.0))
                        .bg(gpui_kit::white())
                        .child(img(image).size(px(180.0))),
                );
            }
            body = body
                .child(
                    div()
                        .w_full()
                        .text_size(text_size(TextRole::Caption))
                        .text_color(pal.text_secondary)
                        .child(format!(
                            "主机：{host}:{port} · 用户名：{}（若局域网 IP 变化请替换为本机当前内网 IP）",
                            device.name
                        )),
                )
                .child(
                    h_flex()
                        .w_full()
                        .gap_2()
                        .child(
                            Button::new("lan-dev-copy-http")
                                .outline()
                                .small()
                                .icon(LucideIcon::Copy)
                                .label("复制 HTTP 代理链接")
                                .on_click(move |_, window, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        http_copy.clone(),
                                    ));
                                    window.push_notification(
                                        Notification::success("已复制 HTTP 代理连接串"),
                                        cx,
                                    );
                                }),
                        )
                        .child(
                            Button::new("lan-dev-copy-socks")
                                .outline()
                                .small()
                                .icon(LucideIcon::Copy)
                                .label("复制 SOCKS5 代理链接")
                                .on_click(move |_, window, cx| {
                                    cx.write_to_clipboard(ClipboardItem::new_string(
                                        socks_copy.clone(),
                                    ));
                                    window.push_notification(
                                        Notification::success("已复制 SOCKS5 代理连接串"),
                                        cx,
                                    );
                                }),
                        ),
                );

            dialog
                .w(px(460.0))
                .title(format!("局域网设备「{}」接入凭据", device.name))
                .child(body)
                .button_props(
                    DialogButtonProps::default()
                        .show_cancel(false)
                        .on_ok(move |_, window, cx| on_key(window, cx)),
                )
                .footer(build_dialog_footer("关闭", "完成", on_confirm))
        });
    }
}

fn local_lan_host_hint() -> String {
    std::net::UdpSocket::bind("0.0.0.0:0")
        .and_then(|sock| {
            sock.connect("192.0.2.1:80")?;
            sock.local_addr()
        })
        .map_or_else(|_| "127.0.0.1".to_string(), |addr| addr.ip().to_string())
}
