use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::clipboard::Clipboard;
use gpui_kit::component::switch::Switch;
use gpui_kit::component::tab::{Tab, TabBar};
use gpui_kit::component::{ActiveTheme as _, Disableable as _, Sizable as _, Size, h_flex, v_flex};
use gpui_kit::{Context, FontWeight, IntoElement, ParentElement as _, Styled as _, Window, div};

use crate::i18n::{TextKey, format_bytes, t};
use crate::model::{
    DEFAULT_LOG_RETENTION_BYTES, DEFAULT_RULESET_CACHE_BUDGET_BYTES, MAX_UI_FONT_SIZE,
    MIN_UI_FONT_SIZE, RemoteDnsProtocol, ThemePreference, clamp_ui_font_size,
};
use crate::platform_win;
use crate::runtime::UiCommand;
use crate::ui::TsubasaXAppView;
use crate::ui::components::{
    grouped_card, list_row, micro_pill, mono_pill, page_header, section_label,
};
use crate::ui::theme;

#[allow(clippy::too_many_lines)]
pub fn render_logs_settings(
    view: &TsubasaXAppView,
    _window: &mut Window,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement {
    let snap = &view.snapshot;
    let settings = &snap.config.settings;
    let lang = settings.language;

    let header = page_header(
        "settings-header",
        t(lang, TextKey::NavLogsSettings),
        None,
        cx,
    );

    let appearance = render_appearance_group(view, cx);
    let general = render_general_group(view, cx);
    let network = render_network_group(view, cx);
    let system = render_system_group(view, cx);

    v_flex()
        .w_full()
        .gap_5()
        .child(header)
        .child(appearance)
        .child(general)
        .child(network)
        .child(system)
}

#[allow(clippy::too_many_lines)]
fn render_appearance_group(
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

    let theme_control = TabBar::new("set-theme-tabs")
        .segmented()
        .with_size(Size::Small)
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
        .child(Tab::new().label("系统"))
        .child(Tab::new().label("浅色"))
        .child(Tab::new().label("深色"))
        .into_any_element();

    let font_control = h_flex()
        .gap_2()
        .items_center()
        .child(
            Button::new("set-font-dec")
                .ghost()
                .with_size(Size::XSmall)
                .icon(LucideIcon::Minus)
                .tooltip("减小字号")
                .accessibility_label("Decrease font size")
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
                .font(theme::mono_font(cx))
                .text_sm()
                .font_weight(FontWeight::MEDIUM)
                .text_color(cx.theme().foreground)
                .child(format!("{font_size} px")),
        )
        .child(
            Button::new("set-font-inc")
                .ghost()
                .with_size(Size::XSmall)
                .icon(LucideIcon::Plus)
                .tooltip("增大字号")
                .accessibility_label("Increase font size")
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

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label("外观", cx))
        .child(
            grouped_card(cx)
                .child(list_row(
                    "set-row-theme",
                    LucideIcon::Sun,
                    "主题",
                    theme_control,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-font-size",
                    LucideIcon::Type,
                    "字体大小",
                    font_control,
                    false,
                    cx,
                )),
        )
}

fn render_general_group(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let settings = &view.snapshot.config.settings;

    let tray_switch = Switch::new("set-close-tray")
        .checked(settings.close_to_tray)
        .accessibility_label("Close to tray")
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

    let autostart_switch = Switch::new("set-autostart")
        .checked(settings.launch_at_startup)
        .accessibility_label("Launch at startup")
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
        .accessibility_label("Silent start")
        .on_change(cx.listener(|this, checked: &bool, _, cx| {
            let silent = *checked;
            this.snapshot.config.settings.silent_start = silent;
            cx.notify();
            if this.snapshot.config.settings.launch_at_startup {
                let _ = platform_win::set_launch_at_startup(true, silent);
            }
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.silent_start = silent;
                })));
        }))
        .into_any_element();

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label("通用", cx))
        .child(
            grouped_card(cx)
                .child(list_row(
                    "set-row-tray",
                    LucideIcon::Monitor,
                    "关闭时最小化到托盘",
                    tray_switch,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-autostart",
                    LucideIcon::Power,
                    "开机自启",
                    autostart_switch,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-silent",
                    LucideIcon::Moon,
                    "静默启动",
                    silent_switch,
                    false,
                    cx,
                )),
        )
}

#[allow(clippy::too_many_lines)]
fn render_network_group(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let settings = &view.snapshot.config.settings;
    let dns_idx = match settings.dns.remote_protocol {
        RemoteDnsProtocol::Doh => 0,
        RemoteDnsProtocol::Dot => 1,
        RemoteDnsProtocol::Doq => 2,
    };

    let fakeip_switch = Switch::new("set-fakeip")
        .checked(!settings.dns.disable_fakeip)
        .accessibility_label("Enable FakeIP DNS")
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
        .accessibility_label("Enable IPv6")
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

    let dns_tabs = TabBar::new("set-dns-proto")
        .segmented()
        .with_size(Size::Small)
        .selected_index(dns_idx)
        .on_click(cx.listener(|this, idx: &usize, _, cx| {
            let proto = match *idx {
                1 => RemoteDnsProtocol::Dot,
                2 => RemoteDnsProtocol::Doq,
                _ => RemoteDnsProtocol::Doh,
            };
            this.snapshot.config.settings.dns.remote_protocol = proto;
            cx.notify();
            this.controller
                .send(UiCommand::UpdateSettings(Box::new(move |s| {
                    s.dns.remote_protocol = proto;
                    match proto {
                        RemoteDnsProtocol::Doq => {
                            if s.dns.remote_server.is_empty() || s.dns.remote_server == "1.1.1.1" {
                                s.dns.remote_server = "dns.adguard-dns.com".to_string();
                            }
                        }
                        RemoteDnsProtocol::Doh | RemoteDnsProtocol::Dot => {
                            if s.dns.remote_server.is_empty()
                                || s.dns.remote_server == "dns.adguard-dns.com"
                            {
                                s.dns.remote_server = "1.1.1.1".to_string();
                            }
                        }
                    }
                })));
        }))
        .child(Tab::new().label("DoH"))
        .child(Tab::new().label("DoT"))
        .child(Tab::new().label("DoQ"))
        .into_any_element();

    let proxy_addr = format!("127.0.0.1:{}", settings.mixed_port);
    let port_trailing = h_flex()
        .gap_1p5()
        .items_center()
        .child(mono_pill(proxy_addr.clone(), cx))
        .child(
            Clipboard::new("set-copy-mixed-port")
                .value(proxy_addr)
                .tooltip("复制混合代理地址"),
        )
        .into_any_element();

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label("网络", cx))
        .child(
            grouped_card(cx)
                .child(list_row(
                    "set-row-port",
                    LucideIcon::Network,
                    "混合代理端口",
                    port_trailing,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-fakeip",
                    LucideIcon::Cpu,
                    "FakeIP DNS",
                    fakeip_switch,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-ipv6",
                    LucideIcon::Radio,
                    "IPv6",
                    ipv6_switch,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-dns",
                    LucideIcon::SlidersHorizontal,
                    "远程加密 DNS",
                    dns_tabs,
                    false,
                    cx,
                )),
        )
}

#[allow(clippy::too_many_lines)]
fn render_system_group(
    view: &TsubasaXAppView,
    cx: &mut Context<TsubasaXAppView>,
) -> impl IntoElement + use<> {
    let snap = &view.snapshot;
    let paths = view.controller.paths();
    let green = theme::connected_green(cx);

    let service_trailing = h_flex()
        .gap_2()
        .items_center()
        .child(if snap.helper_service_running {
            micro_pill("运行中", green.opacity(0.16), green)
        } else {
            micro_pill("未安装", cx.theme().secondary, cx.theme().muted_foreground)
        })
        .child(if snap.helper_service_running {
            Button::new("set-uninstall-svc")
                .danger()
                .with_size(Size::Small)
                .disabled(snap.busy_message.is_some())
                .label("卸载")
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
        } else {
            Button::new("set-install-svc")
                .primary()
                .with_size(Size::Small)
                .disabled(snap.busy_message.is_some())
                .label("安装")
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
        })
        .into_any_element();

    let repair_trailing = Button::new("set-repair-net")
        .ghost()
        .with_size(Size::Small)
        .disabled(snap.busy_message.is_some())
        .icon(LucideIcon::Wrench)
        .label("执行修复")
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

    let export_trailing = Button::new("set-export-diag")
        .ghost()
        .with_size(Size::Small)
        .disabled(snap.busy_message.is_some())
        .icon(LucideIcon::Download)
        .label("导出 ZIP…")
        .on_click(cx.listener(|this, _, window, cx| {
            this.prompt_export_diagnostics(window, cx);
        }))
        .into_any_element();

    let data_dir = paths.data_dir.clone();
    let storage_trailing = h_flex()
        .gap_2()
        .items_center()
        .flex_wrap()
        .justify_end()
        .child(mono_pill(
            format!(
                "日志 {} / {}",
                format_bytes(snap.log_dir_bytes),
                format_bytes(DEFAULT_LOG_RETENTION_BYTES)
            ),
            cx,
        ))
        .child(mono_pill(
            format!(
                "规则 {} / {}",
                format_bytes(snap.ruleset_dir_bytes),
                format_bytes(DEFAULT_RULESET_CACHE_BUDGET_BYTES)
            ),
            cx,
        ))
        .child(mono_pill(
            if paths.portable {
                "Portable"
            } else {
                "Standard"
            },
            cx,
        ))
        .child(
            Button::new("set-open-data-dir")
                .ghost()
                .with_size(Size::XSmall)
                .icon(LucideIcon::FolderOpen)
                .tooltip("在资源管理器中打开数据目录")
                .accessibility_label("Open data directory")
                .on_click(move |_, _, cx| {
                    cx.reveal_path(&data_dir);
                }),
        )
        .into_any_element();

    let uninstall_trailing = Button::new("set-uninstall-app")
        .ghost()
        .with_size(Size::Small)
        .disabled(snap.busy_message.is_some())
        .icon(LucideIcon::Trash)
        .label("卸载向导…")
        .tooltip("打开 TsubasaX 卸载向导（可选保留配置或彻底清理）")
        .on_click(cx.listener(|this, _, window, cx| {
            let sandbox = this.controller.paths().portable;
            let current_dir = std::env::current_exe()
                .ok()
                .and_then(|p| p.parent().map(std::path::Path::to_path_buf));
            let install_dir = if sandbox {
                current_dir
            } else {
                crate::setup_engine::read_registered_install_location().or(current_dir)
            };
            let Some(dir) = install_dir else {
                this.push_toast(false, "无法定位当前安装目录", window, cx);
                return;
            };
            match crate::setup_engine::relaunch_uninstaller_from_temp_if_needed(&dir, sandbox, None)
            {
                Ok(true) => {
                    this.controller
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
                            this.push_toast(false, &format!("启动卸载向导失败: {err}"), window, cx);
                        }
                    }
                }
                Err(err) => {
                    this.push_toast(false, &err, window, cx);
                }
            }
        }))
        .into_any_element();

    v_flex()
        .w_full()
        .gap_2()
        .child(section_label("服务与维护", cx))
        .child(
            grouped_card(cx)
                .child(list_row(
                    "set-row-helper",
                    LucideIcon::ShieldCheck,
                    "特权服务",
                    service_trailing,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-repair",
                    LucideIcon::Wrench,
                    "网络修复",
                    repair_trailing,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-diag",
                    LucideIcon::FileText,
                    "诊断日志包",
                    export_trailing,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-storage",
                    LucideIcon::HardDrive,
                    "存储占用",
                    storage_trailing,
                    true,
                    cx,
                ))
                .child(list_row(
                    "set-row-uninstall",
                    LucideIcon::Trash,
                    "卸载 TsubasaX",
                    uninstall_trailing,
                    false,
                    cx,
                )),
        )
}
