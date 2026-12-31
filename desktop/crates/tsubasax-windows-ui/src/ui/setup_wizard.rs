use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use gpui_kit::assets::IconName as LucideIcon;
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::checkbox::Checkbox;
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::notification::Notification;
use gpui_kit::component::progress::Progress;
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::{
    ActiveTheme as _, Disableable as _, Icon, Sizable as _, Size, TitleBar, WindowExt as _, h_flex,
    v_flex,
};
use gpui_kit::{
    AppContext as _, ClipboardItem, Context, Entity, FontWeight, InteractiveElement as _,
    IntoElement, ParentElement as _, PathPromptOptions, Render, Styled as _, Subscription, Window,
    div, img, px,
};

use crate::model::ThemePreference;
use crate::setup_engine::{
    InstallError, InstallOptions, InstallProgress, InstallReceipt, UninstallOptions,
    UninstallReport, WizardMode, default_install_dir, discover_default_payload_dir,
    launch_installed_app, paths_equivalent, read_registered_install_location,
    resolve_initial_install_dir, run_elevated_install_via_worker, run_safe_uninstall,
    run_transactional_install, schedule_temp_self_delete, target_supports_privileged_service,
    validate_install_path_and_ownership, validate_uninstall_target,
};
use crate::ui::theme;

#[derive(Debug, Clone)]
pub struct SetupWizardLaunchConfig {
    pub mode: WizardMode,
    pub payload_dir: Option<PathBuf>,
    pub install_dir: Option<PathBuf>,
    pub sandbox_mode: bool,
    pub cleanup_self: bool,
    pub theme: ThemePreference,
}

#[derive(Debug, Clone)]
enum WizardPhase {
    InstallWelcome,
    Installing,
    InstallDone(InstallReceipt),
    InstallFailed(InstallError),
    UninstallConfirm,
    Uninstalling,
    UninstallBlocked(UninstallReport),
    UninstallFailed(UninstallReport),
    UninstallDone(UninstallReport),
}

#[derive(Debug, Default)]
struct SharedProgress {
    percent: u8,
    message: String,
    install_result: Option<Result<InstallReceipt, InstallError>>,
    uninstall_result: Option<UninstallReport>,
}

#[allow(clippy::struct_excessive_bools)]
pub struct SetupWizardView {
    config: SetupWizardLaunchConfig,
    phase: WizardPhase,
    path_input: Entity<InputState>,
    path_expanded: bool,
    path_error: Option<String>,
    create_desktop_shortcut: bool,
    install_helper_service: bool,
    last_path_supported_service: bool,
    launch_after_install: bool,
    remove_user_data: bool,
    details_expanded: bool,
    registered_location: Option<PathBuf>,
    progress_percent: u8,
    progress_message: String,
    shared: Arc<Mutex<SharedProgress>>,
    _subscriptions: Vec<Subscription>,
}

impl SetupWizardView {
    pub fn new(
        config: SetupWizardLaunchConfig,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        theme::apply_theme_preference(config.theme, window, cx);
        let registered_location = if config.sandbox_mode {
            None
        } else {
            read_registered_install_location()
        };
        let initial_dir = match config.mode {
            WizardMode::Install => resolve_initial_install_dir(
                config.install_dir.as_deref(),
                registered_location.as_deref(),
            ),
            WizardMode::Uninstall => config
                .install_dir
                .clone()
                .or_else(|| registered_location.clone())
                .unwrap_or_else(default_install_dir),
        };
        let default_install_service =
            config.mode == WizardMode::Install && target_supports_privileged_service(&initial_dir);

        let path_input = cx.new(|cx| {
            InputState::new(window, cx)
                .default_value(initial_dir.to_string_lossy().into_owned())
                .placeholder("选择本地安装目录")
        });

        let sub_path = cx.subscribe(&path_input, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Change) {
                this.revalidate_path(cx);
                cx.notify();
            }
        });
        let entity_app = cx.entity().downgrade();
        let pref = config.theme;
        let sub_appearance = window.observe_window_appearance(move |window, cx| {
            if entity_app.upgrade().is_some() {
                theme::apply_theme_preference(pref, window, cx);
            }
        });

        let phase = match config.mode {
            WizardMode::Install => WizardPhase::InstallWelcome,
            WizardMode::Uninstall => WizardPhase::UninstallConfirm,
        };

        let mut view = Self {
            config,
            phase,
            path_input,
            path_expanded: false,
            path_error: None,
            create_desktop_shortcut: true,
            install_helper_service: default_install_service,
            last_path_supported_service: default_install_service,
            launch_after_install: true,
            remove_user_data: false,
            details_expanded: false,
            registered_location,
            progress_percent: 0,
            progress_message: String::new(),
            shared: Arc::new(Mutex::new(SharedProgress::default())),
            _subscriptions: vec![sub_path, sub_appearance],
        };
        view.revalidate_path(cx);
        Self::install_window_close_guard(window, cx);
        view
    }

    fn install_window_close_guard(window: &mut Window, cx: &mut Context<Self>) {
        let weak = cx.entity().downgrade();
        window.on_window_should_close(cx, move |window, cx| {
            let Some(entity) = weak.upgrade() else {
                return true;
            };
            let (in_progress, cleanup_self) = {
                let state = entity.read(cx);
                (
                    matches!(
                        state.phase,
                        WizardPhase::Installing | WizardPhase::Uninstalling
                    ),
                    state.config.cleanup_self,
                )
            };
            if in_progress {
                window.push_notification(
                    Notification::warning("正在执行目录切换，请等待当前步骤完成…"),
                    cx,
                );
                return false;
            }
            if cleanup_self {
                schedule_temp_self_delete();
            }
            true
        });
    }

    fn spawn_active_progress_pump(window: &mut Window, cx: &mut Context<Self>) {
        cx.spawn_in(window, async move |weak_this, cx| {
            loop {
                cx.background_executor()
                    .timer(Duration::from_millis(80))
                    .await;
                let keep_going = weak_this
                    .update_in(cx, |this, _, cx| this.poll_worker_state(cx))
                    .unwrap_or(false);
                if !keep_going {
                    break;
                }
            }
        })
        .detach();
    }

    fn poll_worker_state(&mut self, cx: &mut Context<Self>) -> bool {
        let Ok(mut guard) = self.shared.lock() else {
            return false;
        };
        let mut changed = false;
        if guard.percent > self.progress_percent {
            self.progress_percent = guard.percent;
            changed = true;
        }
        if !guard.message.is_empty() && guard.message != self.progress_message {
            self.progress_message.clone_from(&guard.message);
            changed = true;
        }
        if let Some(res) = guard.install_result.take() {
            self.phase = match res {
                Ok(receipt) => {
                    self.progress_percent = 100;
                    WizardPhase::InstallDone(receipt)
                }
                Err(err) => WizardPhase::InstallFailed(err),
            };
            changed = true;
        }
        if let Some(report) = guard.uninstall_result.take() {
            self.phase = if !report.blocked_files.is_empty() {
                WizardPhase::UninstallBlocked(report)
            } else if report.completed {
                self.progress_percent = 100;
                WizardPhase::UninstallDone(report)
            } else {
                WizardPhase::UninstallFailed(report)
            };
            changed = true;
        }
        if changed {
            cx.notify();
        }
        matches!(
            self.phase,
            WizardPhase::Installing | WizardPhase::Uninstalling
        )
    }

    fn payload_dir(&self) -> Option<PathBuf> {
        self.config
            .payload_dir
            .clone()
            .or_else(discover_default_payload_dir)
    }

    fn current_target_path(&self, cx: &Context<Self>) -> PathBuf {
        PathBuf::from(self.path_input.read(cx).value().trim().to_string())
    }

    fn revalidate_path(&mut self, cx: &Context<Self>) {
        let raw = self.path_input.read(cx).value().to_string();
        self.path_error = match self.config.mode {
            WizardMode::Install => {
                validate_install_path_and_ownership(&raw, self.registered_location.as_deref()).err()
            }
            WizardMode::Uninstall => validate_uninstall_target(&PathBuf::from(&raw)).err(),
        };
        let target = PathBuf::from(raw.trim());
        let supports_service = target_supports_privileged_service(&target);
        if !supports_service {
            self.install_helper_service = false;
        } else if !self.last_path_supported_service {
            self.install_helper_service = true;
        }
        self.last_path_supported_service = supports_service;
    }

    fn pick_install_folder(window: &mut Window, cx: &mut Context<Self>) {
        let prompt = cx.prompt_for_paths(PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: Some("选择 TsubasaX 安装目录".into()),
        });
        cx.spawn_in(window, async move |weak_this, cx| {
            let Ok(Ok(Some(paths))) = prompt.await else {
                return;
            };
            let Some(chosen) = paths.into_iter().next() else {
                return;
            };
            let chosen = if chosen
                .file_name()
                .is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case("TsubasaX"))
            {
                chosen
            } else {
                chosen.join("TsubasaX")
            };
            let _ = weak_this.update_in(cx, |this, window, cx| {
                this.path_input.update(cx, |state, cx| {
                    state.set_value(chosen.to_string_lossy().into_owned(), window, cx);
                });
                this.revalidate_path(cx);
                cx.notify();
            });
        })
        .detach();
    }

    fn start_install(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if matches!(
            self.phase,
            WizardPhase::Installing | WizardPhase::Uninstalling
        ) {
            return;
        }
        self.revalidate_path(cx);
        if self.path_error.is_some() {
            self.path_expanded = true;
            cx.notify();
            return;
        }
        let Some(payload_dir) = self.payload_dir() else {
            self.phase = WizardPhase::InstallFailed(InstallError {
                summary: "未找到安装载荷目录。".to_string(),
                detail: "请通过 --payload-dir 指定包含 tsubasax-windows-ui.exe、tsubasax-helper.exe 与 tsubasax-core.exe 的目录。".to_string(),
                backup_dir: None,
            });
            cx.notify();
            return;
        };
        let target_dir = self.current_target_path(cx);
        let allow_service =
            self.install_helper_service && target_supports_privileged_service(&target_dir);
        let needs_elevation = !self.config.sandbox_mode
            && target_supports_privileged_service(&target_dir)
            && !crate::platform_win::is_process_elevated();
        let opts = InstallOptions {
            payload_dir,
            target_dir,
            create_desktop_shortcut: self.create_desktop_shortcut,
            install_helper_service: allow_service,
            sandbox_mode: self.config.sandbox_mode,
            skip_user_shell_registration: needs_elevation,
            legacy_install_dir: self.registered_location.clone(),
            user_data_dir: crate::storage::AppPaths::resolve_default()
                .ok()
                .filter(|p| !p.portable)
                .map(|p| p.data_dir),
        };

        self.phase = WizardPhase::Installing;
        self.progress_percent = 3;
        self.progress_message = if needs_elevation {
            "正在请求管理员权限…".to_string()
        } else {
            "正在准备安装…".to_string()
        };
        if let Ok(mut guard) = self.shared.lock() {
            *guard = SharedProgress {
                percent: 3,
                message: self.progress_message.clone(),
                install_result: None,
                uninstall_result: None,
            };
        }
        Self::spawn_active_progress_pump(window, cx);
        let shared = Arc::clone(&self.shared);
        std::thread::spawn(move || {
            let shared_cb = Arc::clone(&shared);
            let progress_cb = move |p: InstallProgress| {
                if let Ok(mut guard) = shared_cb.lock() {
                    if p.percent > guard.percent {
                        guard.percent = p.percent;
                    }
                    guard.message = p.message;
                }
            };
            let res = if needs_elevation {
                run_elevated_install_via_worker(&opts, progress_cb)
            } else {
                run_transactional_install(&opts, progress_cb)
            };
            if let Ok(mut guard) = shared.lock() {
                guard.install_result = Some(res);
            }
        });
        cx.notify();
    }

    fn start_uninstall(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if matches!(
            self.phase,
            WizardPhase::Installing | WizardPhase::Uninstalling
        ) {
            return;
        }
        self.revalidate_path(cx);
        if self.path_error.is_some() {
            cx.notify();
            return;
        }
        let target_dir = self.current_target_path(cx);
        let opts = UninstallOptions {
            install_dir: target_dir,
            remove_user_data: self.remove_user_data,
            sandbox_mode: self.config.sandbox_mode,
            user_data_dirs_override: None,
        };
        self.phase = WizardPhase::Uninstalling;
        self.progress_percent = 5;
        self.progress_message = "正在准备卸载…".to_string();
        if let Ok(mut guard) = self.shared.lock() {
            *guard = SharedProgress {
                percent: 5,
                message: self.progress_message.clone(),
                install_result: None,
                uninstall_result: None,
            };
        }
        Self::spawn_active_progress_pump(window, cx);
        let shared = Arc::clone(&self.shared);
        std::thread::spawn(move || {
            let shared_cb = Arc::clone(&shared);
            let report = run_safe_uninstall(&opts, move |p: InstallProgress| {
                if let Ok(mut guard) = shared_cb.lock() {
                    if p.percent > guard.percent {
                        guard.percent = p.percent;
                    }
                    guard.message = p.message;
                }
            });
            if let Ok(mut guard) = shared.lock() {
                guard.uninstall_result = Some(report);
            }
        });
        cx.notify();
    }

    fn save_report_text(
        suggested_name: &'static str,
        report_text: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let initial_dir = std::env::var_os("USERPROFILE")
            .map(|p| PathBuf::from(p).join("Desktop"))
            .filter(|d| d.is_dir())
            .unwrap_or_else(std::env::temp_dir);
        let prompt = cx.prompt_for_new_path(&initial_dir, Some(suggested_name));
        cx.spawn_in(window, async move |_, cx| {
            let Ok(Ok(Some(dest))) = prompt.await else {
                return;
            };
            let res = std::fs::write(&dest, report_text.as_bytes());
            let _ = cx.update(|window, cx| match res {
                Ok(()) => window.push_notification(
                    Notification::success(format!("报告已保存至 {}", dest.display())),
                    cx,
                ),
                Err(err) => window
                    .push_notification(Notification::error(format!("保存报告失败: {err}")), cx),
            });
        })
        .detach();
    }

    fn finish_and_close(
        &self,
        launch_path: Option<PathBuf>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if let Some(exe) = launch_path
            && let Err(err) = launch_installed_app(&exe)
        {
            window.push_notification(
                Notification::error(format!("{err}。请重试，或取消勾选立即启动后关闭安装程序。")),
                cx,
            );
            return;
        }
        if self.config.cleanup_self {
            schedule_temp_self_delete();
        }
        cx.quit();
    }

    fn render_brand_hero(
        &self,
        subtitle: &str,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let sandbox_badge = self.config.sandbox_mode.then(|| {
            div()
                .px_2p5()
                .py_0p5()
                .rounded_full()
                .bg(theme::brand(cx).opacity(0.16))
                .text_xs()
                .font_weight(FontWeight::MEDIUM)
                .text_color(theme::brand(cx))
                .child("沙箱自测模式（不改动系统注册表、快捷方式与宿主机数据）")
        });

        v_flex()
            .w_full()
            .items_center()
            .gap_3()
            .child(img("brand/tsubasax-icon.png").size(px(72.0)))
            .child(
                v_flex()
                    .items_center()
                    .gap_1()
                    .child(
                        div()
                            .text_2xl()
                            .font_weight(FontWeight::BOLD)
                            .text_color(cx.theme().foreground)
                            .child("TsubasaX"),
                    )
                    .child(
                        div()
                            .text_xs()
                            .font(theme::mono_font(cx))
                            .text_color(cx.theme().muted_foreground)
                            .child(format!(
                                "v{} · {subtitle}",
                                crate::setup_engine::APP_VERSION
                            )),
                    ),
            )
            .children(sandbox_badge)
    }

    #[allow(clippy::too_many_lines)]
    fn render_install_welcome(&self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let target = self.current_target_path(cx);
        let can_register_service = target_supports_privileged_service(&target);

        let mut body = v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("Windows 安装向导", cx));

        let mut controls = v_flex().w_full().items_center().gap_3();

        if self.path_expanded {
            let mut path_box = v_flex()
                .w_full()
                .p_3p5()
                .gap_2p5()
                .rounded(px(12.0))
                .bg(cx.theme().group_box)
                .border_1()
                .border_color(cx.theme().border)
                .child(
                    h_flex()
                        .w_full()
                        .gap_2()
                        .items_center()
                        .child(div().flex_1().min_w_0().child(Input::new(&self.path_input)))
                        .child(
                            Button::new("wizard-browse-btn")
                                .with_size(Size::Small)
                                .label("选择")
                                .on_click(cx.listener(|_, _, window, cx| {
                                    Self::pick_install_folder(window, cx);
                                })),
                        ),
                );
            if let Some(err) = &self.path_error {
                path_box = path_box.child(
                    div()
                        .text_xs()
                        .text_color(cx.theme().danger)
                        .child(err.clone()),
                );
            }
            path_box = path_box
                .child(
                    Checkbox::new("wizard-chk-desktop")
                        .label("创建桌面快捷方式")
                        .checked(self.create_desktop_shortcut)
                        .on_change(cx.listener(|this, checked: &bool, _, cx| {
                            this.create_desktop_shortcut = *checked;
                            cx.notify();
                        })),
                )
                .child(
                    Checkbox::new("wizard-chk-service")
                        .label(if can_register_service {
                            "同时注册特权服务（支持虚拟网卡 TUN，需 UAC 授权）"
                        } else {
                            "特权服务仅支持安装至 Program Files 目录时注册"
                        })
                        .checked(self.install_helper_service && can_register_service)
                        .disabled(!can_register_service)
                        .on_change(cx.listener(|this, checked: &bool, _, cx| {
                            this.install_helper_service = *checked;
                            cx.notify();
                        })),
                );
            controls = controls.child(path_box);
        } else {
            let summary = if can_register_service {
                format!(
                    "将安装至 {}（自动注册 TUN 特权服务，需管理员授权）",
                    target.display()
                )
            } else {
                format!(
                    "将安装至 {}（仅系统代理，启用 TUN 需安装至 Program Files）",
                    target.display()
                )
            };
            controls = controls
                .child(
                    div()
                        .text_xs()
                        .text_color(cx.theme().muted_foreground)
                        .child(summary),
                )
                .child(
                    Button::new("wizard-expand-path")
                        .ghost()
                        .with_size(Size::Small)
                        .icon(LucideIcon::FolderOpen)
                        .label("更改安装位置与选项")
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.path_expanded = true;
                            cx.notify();
                        })),
                );
            if let Some(err) = &self.path_error {
                controls = controls.child(
                    div()
                        .text_xs()
                        .text_color(cx.theme().danger)
                        .child(err.clone()),
                );
            }
        }

        controls = controls.child(
            Button::new("wizard-install-btn")
                .primary()
                .w(px(180.0))
                .h(px(42.0))
                .label("立即安装")
                .disabled(self.path_error.is_some())
                .on_click(cx.listener(|this, _, window, cx| {
                    this.start_install(window, cx);
                })),
        );

        body = body.child(controls);
        body
    }

    fn render_progress_view(
        &self,
        subtitle: &str,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let pct = self.progress_percent;
        let status_line = format!("{} {}%", self.progress_message, pct);
        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_10()
            .py_8()
            .child(self.render_brand_hero(subtitle, cx))
            .child(
                v_flex()
                    .w_full()
                    .items_center()
                    .gap_3()
                    .pb_4()
                    .child(
                        Progress::new("wizard-progress")
                            .value(f32::from(pct))
                            .h(px(6.0))
                            .rounded_full()
                            .color(theme::brand(cx)),
                    )
                    .child(
                        div()
                            .text_sm()
                            .text_color(cx.theme().muted_foreground)
                            .child(status_line),
                    ),
            )
    }

    fn render_install_done(
        &self,
        receipt: &InstallReceipt,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let app_exe = receipt.app_exe.clone();
        let launch_after = self.launch_after_install;
        let green = theme::connected_green(cx);
        let summary = if receipt.upgraded {
            format!(
                "已升级至 v{}（{} 个文件）",
                crate::setup_engine::APP_VERSION,
                receipt.files_installed
            )
        } else {
            format!("安装完成（{} 个文件）", receipt.files_installed)
        };

        let mut bottom = v_flex()
            .w_full()
            .items_center()
            .gap_3()
            .child(
                h_flex()
                    .gap_2()
                    .items_center()
                    .text_color(green)
                    .child(Icon::new(LucideIcon::CircleCheck).with_size(Size::Medium))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(cx.theme().foreground)
                            .child(summary),
                    ),
            )
            .child(
                div()
                    .font(theme::mono_font(cx))
                    .text_xs()
                    .text_color(cx.theme().muted_foreground)
                    .child(receipt.install_dir.to_string_lossy().into_owned()),
            );

        if !receipt.warnings.is_empty() {
            bottom = bottom.child(
                div()
                    .id("wizard-install-warnings")
                    .w_full()
                    .max_h(px(108.0))
                    .overflow_y_scrollbar()
                    .p_3()
                    .rounded(px(10.0))
                    .bg(theme::warning_color(cx).opacity(0.12))
                    .text_xs()
                    .text_color(theme::warning_color(cx))
                    .child(receipt.warnings.join("\n")),
            );
        }

        bottom = bottom
            .child(
                Checkbox::new("wizard-chk-launch")
                    .label("立即启动 TsubasaX")
                    .checked(self.launch_after_install)
                    .on_change(cx.listener(|this, checked: &bool, _, cx| {
                        this.launch_after_install = *checked;
                        cx.notify();
                    })),
            )
            .child(
                Button::new("wizard-finish-btn")
                    .primary()
                    .w(px(180.0))
                    .h(px(42.0))
                    .label("完成")
                    .on_click(cx.listener(move |this, _, window, cx| {
                        let target = launch_after.then(|| app_exe.clone());
                        this.finish_and_close(target, window, cx);
                    })),
            );

        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("安装完成", cx))
            .child(bottom)
    }

    #[allow(clippy::too_many_lines)]
    fn render_install_failed(
        &self,
        err: &InstallError,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let report_copy = err.format_report();
        let report_save = report_copy.clone();
        let mut box_col = v_flex()
            .w_full()
            .p_4()
            .gap_2p5()
            .rounded(px(12.0))
            .bg(cx.theme().group_box)
            .border_1()
            .border_color(cx.theme().danger.opacity(0.45))
            .child(
                h_flex()
                    .gap_2()
                    .items_center()
                    .text_color(cx.theme().danger)
                    .child(Icon::new(LucideIcon::CircleX).with_size(Size::Medium))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(err.summary.clone()),
                    ),
            );

        if self.details_expanded {
            box_col = box_col.child(
                div()
                    .id("wizard-err-detail-scroll")
                    .w_full()
                    .max_h(px(110.0))
                    .overflow_y_scrollbar()
                    .p_2p5()
                    .rounded(px(8.0))
                    .bg(cx.theme().secondary)
                    .font(theme::mono_font(cx))
                    .text_xs()
                    .text_color(cx.theme().muted_foreground)
                    .child(err.detail.clone()),
            );
        }

        box_col = box_col.child(
            h_flex()
                .w_full()
                .gap_2()
                .justify_end()
                .child(
                    Button::new("wizard-toggle-details")
                        .ghost()
                        .with_size(Size::Small)
                        .icon(if self.details_expanded {
                            LucideIcon::ChevronUp
                        } else {
                            LucideIcon::ChevronDown
                        })
                        .label(if self.details_expanded {
                            "隐藏详情"
                        } else {
                            "显示详情"
                        })
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.details_expanded = !this.details_expanded;
                            cx.notify();
                        })),
                )
                .child(
                    Button::new("wizard-copy-err")
                        .ghost()
                        .with_size(Size::Small)
                        .icon(LucideIcon::Copy)
                        .label("复制错误信息")
                        .on_click(move |_, window, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(report_copy.clone()));
                            window.push_notification(
                                Notification::success("错误信息已复制到剪贴板"),
                                cx,
                            );
                        }),
                )
                .child(
                    Button::new("wizard-save-err")
                        .ghost()
                        .with_size(Size::Small)
                        .icon(LucideIcon::Download)
                        .label("保存错误报告…")
                        .on_click(cx.listener(move |_, _, window, cx| {
                            Self::save_report_text(
                                "tsubasax-install-error.txt",
                                report_save.clone(),
                                window,
                                cx,
                            );
                        })),
                ),
        );

        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("安装未完成", cx))
            .child(box_col)
            .child(
                h_flex()
                    .gap_3()
                    .child(
                        Button::new("wizard-retry-install")
                            .label("返回重选")
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.phase = WizardPhase::InstallWelcome;
                                this.path_expanded = true;
                                cx.notify();
                            })),
                    )
                    .child(
                        Button::new("wizard-close-failed")
                            .primary()
                            .label("关闭")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.finish_and_close(None, window, cx);
                            })),
                    ),
            )
    }

    fn render_uninstall_confirm(&self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let target_path = self.current_target_path(cx);
        let target_text = target_path.to_string_lossy().into_owned();
        let owner_mismatch = self
            .registered_location
            .as_ref()
            .filter(|reg| !paths_equivalent(reg, &target_path));

        let mut scope_card = v_flex()
            .w_full()
            .p_4()
            .gap_3()
            .rounded(px(12.0))
            .bg(cx.theme().group_box)
            .border_1()
            .border_color(cx.theme().border)
            .child(
                div()
                    .text_xs()
                    .text_color(cx.theme().muted_foreground)
                    .child("将停止 TsubasaX、恢复系统网络设置，并清理以下目录："),
            )
            .child(
                div()
                    .font(theme::mono_font(cx))
                    .text_xs()
                    .text_color(cx.theme().foreground)
                    .child(target_text),
            );

        if let Some(reg) = owner_mismatch {
            scope_card = scope_card.child(
                div()
                    .p_2p5()
                    .rounded(px(8.0))
                    .bg(theme::warning_color(cx).opacity(0.14))
                    .text_xs()
                    .text_color(theme::warning_color(cx))
                    .child(format!(
                        "检测到系统登记的安装目录为 {}，本次仅清理当前目标目录，不会移除其他安装位置及共享用户数据。",
                        reg.display()
                    )),
            );
        }

        if let Some(err) = &self.path_error {
            scope_card = scope_card.child(
                div()
                    .text_xs()
                    .text_color(cx.theme().danger)
                    .child(err.clone()),
            );
        }

        let clean_disabled = owner_mismatch.is_some() || self.config.sandbox_mode;
        scope_card = scope_card.child(
            Checkbox::new("wizard-chk-clean-data")
                .label(if self.config.sandbox_mode {
                    "沙箱模式不清理宿主机个人配置与订阅"
                } else {
                    "同时彻底清除全部个人配置、订阅、规则缓存与日志（零残留）"
                })
                .checked(self.remove_user_data && !clean_disabled)
                .disabled(clean_disabled)
                .on_change(cx.listener(|this, checked: &bool, _, cx| {
                    this.remove_user_data = *checked;
                    cx.notify();
                })),
        );

        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("Windows 卸载向导", cx))
            .child(scope_card)
            .child(
                h_flex()
                    .gap_3()
                    .child(
                        Button::new("wizard-cancel-uninstall")
                            .w(px(120.0))
                            .h(px(40.0))
                            .label("取消")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.finish_and_close(None, window, cx);
                            })),
                    )
                    .child(
                        Button::new("wizard-start-uninstall")
                            .danger()
                            .w(px(150.0))
                            .h(px(40.0))
                            .label("开始卸载")
                            .disabled(self.path_error.is_some())
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.start_uninstall(window, cx);
                            })),
                    ),
            )
    }

    fn render_uninstall_blocked(
        &self,
        report: &UninstallReport,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let report_text = report.format_report();
        let list_text = report
            .blocked_files
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join("\n");

        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("卸载被文件占用中断", cx))
            .child(
                v_flex()
                    .w_full()
                    .p_4()
                    .gap_2()
                    .rounded(px(12.0))
                    .bg(cx.theme().group_box)
                    .border_1()
                    .border_color(cx.theme().danger.opacity(0.45))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(cx.theme().danger)
                            .child("无法删除以下文件，请关闭占用程序后点击重试："),
                    )
                    .child(
                        div()
                            .id("wizard-blocked-scroll")
                            .w_full()
                            .max_h(px(120.0))
                            .overflow_y_scrollbar()
                            .font(theme::mono_font(cx))
                            .text_xs()
                            .text_color(cx.theme().muted_foreground)
                            .child(list_text),
                    ),
            )
            .child(
                h_flex()
                    .gap_3()
                    .child(
                        Button::new("wizard-save-blocked")
                            .ghost()
                            .icon(LucideIcon::Download)
                            .label("保存清理报告…")
                            .on_click(cx.listener(move |_, _, window, cx| {
                                Self::save_report_text(
                                    "tsubasax-uninstall-report.txt",
                                    report_text.clone(),
                                    window,
                                    cx,
                                );
                            })),
                    )
                    .child(
                        Button::new("wizard-retry-uninstall")
                            .primary()
                            .label("重试")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.start_uninstall(window, cx);
                            })),
                    )
                    .child(Button::new("wizard-close-blocked").label("关闭").on_click(
                        cx.listener(|this, _, window, cx| {
                            this.finish_and_close(None, window, cx);
                        }),
                    )),
            )
    }

    fn render_uninstall_failed(
        &self,
        report: &UninstallReport,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let report_text = report.format_report();
        let detail = if report.warnings.is_empty() {
            "卸载未能完成，请查看清理报告。".to_string()
        } else {
            report.warnings.join("\n")
        };

        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("卸载未完成", cx))
            .child(
                v_flex()
                    .w_full()
                    .p_4()
                    .gap_2()
                    .rounded(px(12.0))
                    .bg(cx.theme().group_box)
                    .border_1()
                    .border_color(cx.theme().danger.opacity(0.45))
                    .child(
                        h_flex()
                            .gap_2()
                            .items_center()
                            .text_color(cx.theme().danger)
                            .child(Icon::new(LucideIcon::CircleX).with_size(Size::Medium))
                            .child(
                                div()
                                    .text_sm()
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .child("本次操作已中止，未执行破坏性删除"),
                            ),
                    )
                    .child(
                        div()
                            .id("wizard-uninstall-fail-scroll")
                            .w_full()
                            .max_h(px(120.0))
                            .overflow_y_scrollbar()
                            .text_xs()
                            .text_color(cx.theme().muted_foreground)
                            .child(detail),
                    ),
            )
            .child(
                h_flex()
                    .gap_3()
                    .child(
                        Button::new("wizard-save-unfail")
                            .ghost()
                            .icon(LucideIcon::Download)
                            .label("保存清理报告…")
                            .on_click(cx.listener(move |_, _, window, cx| {
                                Self::save_report_text(
                                    "tsubasax-uninstall-report.txt",
                                    report_text.clone(),
                                    window,
                                    cx,
                                );
                            })),
                    )
                    .child(
                        Button::new("wizard-close-unfail")
                            .primary()
                            .label("关闭")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.finish_and_close(None, window, cx);
                            })),
                    ),
            )
    }

    fn render_uninstall_done(
        &self,
        report: &UninstallReport,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let report_text = report.format_report();
        let green = theme::connected_green(cx);
        let summary = if report.warnings.is_empty() {
            format!("卸载已完成，已清理 {} 项", report.removed_items.len())
        } else {
            format!(
                "卸载已完成（已清理 {} 项，{} 项提示）",
                report.removed_items.len(),
                report.warnings.len()
            )
        };

        let mut info = v_flex().w_full().items_center().gap_2p5().child(
            h_flex()
                .gap_2()
                .items_center()
                .text_color(green)
                .child(Icon::new(LucideIcon::CircleCheck).with_size(Size::Medium))
                .child(
                    div()
                        .text_sm()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(cx.theme().foreground)
                        .child(summary),
                ),
        );
        if !report.warnings.is_empty() {
            info = info.child(
                div()
                    .id("wizard-uninstall-warnings")
                    .w_full()
                    .max_h(px(110.0))
                    .overflow_y_scrollbar()
                    .p_3()
                    .rounded(px(10.0))
                    .bg(theme::warning_color(cx).opacity(0.12))
                    .text_xs()
                    .text_color(theme::warning_color(cx))
                    .child(report.warnings.join("\n")),
            );
        }

        v_flex()
            .w_full()
            .flex_1()
            .min_h_0()
            .items_center()
            .justify_between()
            .px_8()
            .py_6()
            .child(self.render_brand_hero("卸载已完成", cx))
            .child(info)
            .child(
                h_flex()
                    .gap_3()
                    .child(
                        Button::new("wizard-save-report")
                            .ghost()
                            .icon(LucideIcon::Download)
                            .label("保存清理报告…")
                            .on_click(cx.listener(move |_, _, window, cx| {
                                Self::save_report_text(
                                    "tsubasax-uninstall-report.txt",
                                    report_text.clone(),
                                    window,
                                    cx,
                                );
                            })),
                    )
                    .child(
                        Button::new("wizard-uninstall-finish")
                            .primary()
                            .w(px(140.0))
                            .h(px(40.0))
                            .label("完成")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.finish_and_close(None, window, cx);
                            })),
                    ),
            )
    }
}

impl Render for SetupWizardView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let title_bar = TitleBar::new().child(
            h_flex()
                .h_full()
                .items_center()
                .gap_2()
                .pl_1()
                .child(img("brand/tsubasax-icon.png").size(px(16.0)))
                .child(
                    div()
                        .text_xs()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(cx.theme().muted_foreground)
                        .child(match self.config.mode {
                            WizardMode::Install => "TsubasaX 安装向导",
                            WizardMode::Uninstall => "TsubasaX 卸载向导",
                        }),
                ),
        );

        let content = match &self.phase {
            WizardPhase::InstallWelcome => self.render_install_welcome(cx).into_any_element(),
            WizardPhase::Installing => self.render_progress_view("正在安装", cx).into_any_element(),
            WizardPhase::InstallDone(receipt) => {
                self.render_install_done(receipt, cx).into_any_element()
            }
            WizardPhase::InstallFailed(err) => {
                self.render_install_failed(err, cx).into_any_element()
            }
            WizardPhase::UninstallConfirm => self.render_uninstall_confirm(cx).into_any_element(),
            WizardPhase::Uninstalling => {
                self.render_progress_view("正在卸载", cx).into_any_element()
            }
            WizardPhase::UninstallBlocked(report) => {
                self.render_uninstall_blocked(report, cx).into_any_element()
            }
            WizardPhase::UninstallFailed(report) => {
                self.render_uninstall_failed(report, cx).into_any_element()
            }
            WizardPhase::UninstallDone(report) => {
                self.render_uninstall_done(report, cx).into_any_element()
            }
        };

        v_flex()
            .size_full()
            .bg(cx.theme().background)
            .text_color(cx.theme().foreground)
            .font(theme::ui_font(cx))
            .child(title_bar)
            .child(content)
    }
}
