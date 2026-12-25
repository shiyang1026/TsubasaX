use tsubasax_ipc::Endpoint;

use crate::ipc_bridge::{HelperBridge, UiConnectionState, format_status_summary};

#[cfg(target_os = "windows")]
use std::borrow::Cow;

#[cfg(target_os = "windows")]
use gpui_kit::component::TitleBar;
#[cfg(target_os = "windows")]
use gpui_kit::{
    AppContext as _, AssetSource, Bounds, Result as GpuiResult, SharedString, Size, TaskExt as _,
    WindowBounds, WindowOptions, application, init, open_window, px, size,
};

#[cfg(target_os = "windows")]
const BRAND_ICON_PNG: &[u8] = include_bytes!("../assets/brand-icon.png");

#[cfg(target_os = "windows")]
const FLAG_SVGS: &[(&str, &[u8])] = &[
    ("flags/jp.svg", include_bytes!("../assets/flags/jp.svg")),
    ("flags/hk.svg", include_bytes!("../assets/flags/hk.svg")),
    ("flags/tw.svg", include_bytes!("../assets/flags/tw.svg")),
    ("flags/sg.svg", include_bytes!("../assets/flags/sg.svg")),
    ("flags/us.svg", include_bytes!("../assets/flags/us.svg")),
    ("flags/gb.svg", include_bytes!("../assets/flags/gb.svg")),
    ("flags/de.svg", include_bytes!("../assets/flags/de.svg")),
    ("flags/fr.svg", include_bytes!("../assets/flags/fr.svg")),
    ("flags/kr.svg", include_bytes!("../assets/flags/kr.svg")),
    ("flags/ca.svg", include_bytes!("../assets/flags/ca.svg")),
    ("flags/au.svg", include_bytes!("../assets/flags/au.svg")),
    ("flags/nl.svg", include_bytes!("../assets/flags/nl.svg")),
    ("flags/cn.svg", include_bytes!("../assets/flags/cn.svg")),
    ("flags/in.svg", include_bytes!("../assets/flags/in.svg")),
    ("flags/ru.svg", include_bytes!("../assets/flags/ru.svg")),
    ("flags/tr.svg", include_bytes!("../assets/flags/tr.svg")),
    ("flags/br.svg", include_bytes!("../assets/flags/br.svg")),
    ("flags/ch.svg", include_bytes!("../assets/flags/ch.svg")),
    ("flags/se.svg", include_bytes!("../assets/flags/se.svg")),
    ("flags/my.svg", include_bytes!("../assets/flags/my.svg")),
    ("flags/th.svg", include_bytes!("../assets/flags/th.svg")),
    ("flags/vn.svg", include_bytes!("../assets/flags/vn.svg")),
    ("flags/ph.svg", include_bytes!("../assets/flags/ph.svg")),
    ("flags/id.svg", include_bytes!("../assets/flags/id.svg")),
    ("flags/ie.svg", include_bytes!("../assets/flags/ie.svg")),
    ("flags/it.svg", include_bytes!("../assets/flags/it.svg")),
    ("flags/es.svg", include_bytes!("../assets/flags/es.svg")),
    ("flags/ae.svg", include_bytes!("../assets/flags/ae.svg")),
];

#[cfg(target_os = "windows")]
const EMBEDDED_FONTS: &[&[u8]] = &[
    include_bytes!("../assets/fonts/Geist-Regular.ttf"),
    include_bytes!("../assets/fonts/Geist-Medium.ttf"),
    include_bytes!("../assets/fonts/Geist-SemiBold.ttf"),
    include_bytes!("../assets/fonts/Geist-Bold.ttf"),
    include_bytes!("../assets/fonts/JetBrainsMono-Regular.ttf"),
    include_bytes!("../assets/fonts/JetBrainsMono-Medium.ttf"),
];

#[cfg(target_os = "windows")]
gpui_kit::assets::icon_assets!(
    TsubasaXIcons,
    [
        Activity,
        ArrowDown,
        ArrowUp,
        ArrowUpDown,
        Check,
        ChevronDown,
        ChevronRight,
        ChevronUp,
        CircleCheck,
        CircleX,
        Copy,
        Cpu,
        Download,
        FileText,
        FolderOpen,
        Globe,
        HardDrive,
        Info,
        LayoutDashboard,
        Link,
        Loader,
        Minus,
        Monitor,
        Moon,
        Network,
        PanelLeft,
        Plus,
        Power,
        Radio,
        RefreshCw,
        Search,
        Server,
        Settings,
        Shield,
        ShieldCheck,
        Shuffle,
        SlidersHorizontal,
        Sun,
        Terminal,
        Trash,
        TriangleAlert,
        Type,
        WindowClose,
        WindowMaximize,
        WindowMinimize,
        WindowRestore,
        Wrench,
        X,
        Zap,
    ]
);

#[cfg(target_os = "windows")]
struct TsubasaXAssets;

#[cfg(target_os = "windows")]
impl AssetSource for TsubasaXAssets {
    fn load(&self, path: &str) -> GpuiResult<Option<Cow<'static, [u8]>>> {
        if path == "brand/tsubasax-icon.png" {
            return Ok(Some(Cow::Borrowed(BRAND_ICON_PNG)));
        }
        if let Some((_, bytes)) = FLAG_SVGS.iter().find(|(p, _)| *p == path) {
            return Ok(Some(Cow::Borrowed(*bytes)));
        }
        if let Some(icon) = TsubasaXIcons.load(path)? {
            return Ok(Some(icon));
        }
        gpui_kit::assets::Assets.load(path)
    }

    fn list(&self, path: &str) -> GpuiResult<Vec<SharedString>> {
        let mut items = gpui_kit::assets::Assets.list(path)?;
        items.extend(TsubasaXIcons.list(path)?);
        if "brand/tsubasax-icon.png".starts_with(path) {
            items.push(SharedString::from("brand/tsubasax-icon.png"));
        }
        for (flag_path, _) in FLAG_SVGS {
            if flag_path.starts_with(path) {
                items.push(SharedString::from(*flag_path));
            }
        }
        Ok(items)
    }
}

pub struct TsubasaXShellView {
    bridge: HelperBridge,
    connection_state: UiConnectionState,
}

impl TsubasaXShellView {
    #[must_use]
    pub fn new(endpoint: Endpoint) -> Self {
        Self {
            bridge: HelperBridge::new(endpoint),
            connection_state: UiConnectionState::Disconnected,
        }
    }

    #[must_use]
    pub fn status_line(&self) -> String {
        format_status_summary(&self.connection_state)
    }

    #[must_use]
    pub fn endpoint_display(&self) -> String {
        self.bridge.endpoint().to_string()
    }
}

#[cfg(target_os = "windows")]
pub fn run_shell(endpoint: &Endpoint) {
    run_shell_with_options(endpoint, false);
}

#[cfg(target_os = "windows")]
pub fn run_shell_with_options(endpoint: &Endpoint, start_minimized: bool) {
    let endpoint = endpoint.clone();
    application().with_assets(TsubasaXAssets).run(move |cx| {
        init(cx);
        let fonts = EMBEDDED_FONTS
            .iter()
            .map(|bytes| Cow::Borrowed(*bytes))
            .collect();
        if let Err(err) = cx.text_system().add_fonts(fonts) {
            tracing::warn!(
                event = "tsubasax_embedded_fonts_failed",
                err = %err,
                "failed to register embedded Geist/JetBrains Mono fonts"
            );
        }
        let controller = match crate::runtime::AppController::spawn_with_visibility(
            endpoint.clone(),
            !start_minimized,
        ) {
            Ok(ctrl) => ctrl,
            Err(err) => {
                tracing::error!(
                    event = "ui_controller_spawn_failed",
                    err = %err,
                    "failed to initialize UI background runtime"
                );
                cx.quit();
                return;
            }
        };
        let initial_font_size = controller.snapshot().config.settings.ui_font_size;
        crate::ui::theme::install_tsubasax_themes(cx, initial_font_size);

        let bounds = Bounds::centered(None, size(px(1140.0), px(760.0)), cx);
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            window_min_size: Some(Size {
                width: px(920.0),
                height: px(620.0),
            }),
            show: !start_minimized,
            focus: !start_minimized,
            ..TitleBar::window_options()
        };

        open_window(options, cx, move |window, cx| {
            window.set_window_title("TsubasaX");
            cx.new(|cx| crate::ui::TsubasaXAppView::new(controller, start_minimized, window, cx))
        })
        .detach_and_log_err(cx);
    });
}

#[cfg(target_os = "windows")]
pub fn run_setup_wizard(config: crate::ui::setup_wizard::SetupWizardLaunchConfig) {
    application().with_assets(TsubasaXAssets).run(move |cx| {
        init(cx);
        let fonts = EMBEDDED_FONTS
            .iter()
            .map(|bytes| Cow::Borrowed(*bytes))
            .collect();
        let _ = cx.text_system().add_fonts(fonts);
        crate::ui::theme::install_tsubasax_themes(cx, crate::model::DEFAULT_UI_FONT_SIZE);

        let bounds = Bounds::centered(None, size(px(560.0), px(560.0)), cx);
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            window_min_size: Some(Size {
                width: px(500.0),
                height: px(480.0),
            }),
            is_resizable: false,
            show: true,
            focus: true,
            ..TitleBar::window_options()
        };

        let title = match config.mode {
            crate::setup_engine::WizardMode::Install => "TsubasaX 安装向导",
            crate::setup_engine::WizardMode::Uninstall => "TsubasaX 卸载向导",
        };
        open_window(options, cx, move |window, cx| {
            window.set_window_title(title);
            cx.new(|cx| crate::ui::setup_wizard::SetupWizardView::new(config, window, cx))
        })
        .detach_and_log_err(cx);
    });
}

#[cfg(not(target_os = "windows"))]
pub fn run_shell(endpoint: &Endpoint) {
    run_shell_with_options(endpoint, false);
}

#[cfg(not(target_os = "windows"))]
pub fn run_shell_with_options(endpoint: &Endpoint, _start_minimized: bool) {
    tracing::warn!(
        event = "ui_shell_unsupported_platform",
        endpoint = %endpoint,
        platform = std::env::consts::OS,
        "gpui-kit desktop shell is enabled on Windows builds only"
    );
}
