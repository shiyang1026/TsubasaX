use std::cell::Cell;
use std::rc::Rc;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::clipboard::Clipboard;
use gpui_kit::component::dialog::{DialogButtonProps, DialogFooter};
use gpui_kit::component::input::{Input, InputState, Textarea, TextareaState};
use gpui_kit::component::label::Label;
use gpui_kit::component::notification::Notification;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::tooltip::Tooltip;
use gpui_kit::component::{
    Disableable as _, Icon, Sizable as _, Size, WindowExt as _, h_flex, v_flex,
};
use gpui_kit::{
    AnyElement, App, AppContext as _, Context, ElementId, Focusable as _, FontWeight,
    InteractiveElement as _, IntoElement, ParentElement as _, StatefulInteractiveElement as _,
    Styled as _, Window, div, img, prelude::FluentBuilder as _, px,
};

use crate::i18n::format_bytes;
use crate::ipc_bridge::UiConnectionState;
use crate::model::{
    AppSettings, DEFAULT_LOG_RETENTION_BYTES, DEFAULT_RULESET_CACHE_BUDGET_BYTES, DEFAULT_URL_TEST,
    MAX_UI_FONT_SIZE, MIN_UI_FONT_SIZE, RemoteDnsProtocol, RulesetCadence, ShellExportFormat,
    ThemePreference, clamp_ui_font_size,
};
use crate::platform_win;
use crate::presentation::is_valid_http_url;
use crate::runtime::UiCommand;
use crate::ui::components::{
    DialogConfirmFn, build_dialog_footer, grouped_card, mono_pill, section_label, status_dot,
    surface_card,
};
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
    label: &'static str,
    id: &'static str,
}

const SECTION_NAV_ITEMS: [SectionNavItem; 5] = [
    SectionNavItem {
        section: SettingsSection::General,
        icon: LucideIcon::SlidersHorizontal,
        label: "常规",
        id: "settings-nav-general",
    },
    SectionNavItem {
        section: SettingsSection::ProxyNetwork,
        icon: LucideIcon::Network,
        label: "代理与网络",
        id: "settings-nav-proxy-network",
    },
    SectionNavItem {
        section: SettingsSection::DnsRules,
        icon: LucideIcon::Globe,
        label: "DNS 与规则",
        id: "settings-nav-dns-rules",
    },
    SectionNavItem {
        section: SettingsSection::HelperRepair,
        icon: LucideIcon::ShieldCheck,
        label: "特权服务与修复",
        id: "settings-nav-helper-repair",
    },
    SectionNavItem {
        section: SettingsSection::AboutUpdate,
        icon: LucideIcon::Info,
        label: "关于与更新",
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
                        .child(item.label),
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
        .child(Tab::new().label("跟随系统"))
        .child(Tab::new().label("浅色"))
        .child(Tab::new().label("深色"))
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

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(
            v_flex()
                .w_full()
                .gap(px(6.0))
                .child(section_label("外观与显示", cx))
                .child(
                    grouped_card(cx)
                        .child(setting_row(
                            "set-row-theme",
                            "外观主题",
                            None,
                            theme_control,
                            true,
                            cx,
                        ))
                        .child(setting_row(
                            "set-row-font-size",
                            "字体大小",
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
                .child(section_label("启动与窗口行为", cx))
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
                            "set-row-bypass",
                            "系统代理绕过列表",
                            Some(&bypass_subtitle),
                            bypass_trailing,
                            false,
                            cx,
                        )),
                ),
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

    let direct_dns_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .child(mono_pill(settings.dns.direct_server.clone(), cx))
        .child(
            Button::new("set-edit-direct-dns")
                .outline()
                .with_size(Size::Small)
                .label("修改…")
                .on_click(cx.listener(|this, _, window, cx| {
                    this.open_direct_dns_dialog(window, cx);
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
                            "直连 DNS 服务器",
                            Some("用于国内直连域名解析"),
                            direct_dns_trailing,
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

    v_flex()
        .w_full()
        .gap(layout::SECTION_GAP)
        .child(brand_card)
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
}
