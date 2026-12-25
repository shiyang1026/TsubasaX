use std::rc::Rc;

use gpui_kit::component::ActiveTheme as _;
use gpui_kit::component::theme::{Theme, ThemeMode, ThemeSet};
use gpui_kit::{
    App, Background, Font, FontFallbacks, FontFeatures, FontStyle, FontWeight, Hsla, Window,
    WindowAppearance, linear_color_stop, linear_gradient, px,
};

use crate::model::{ThemePreference, clamp_ui_font_size};

/// Neutral Deep Carbon + `TsubasaX` Gold (Dark) & Clean Neutral Alabaster + Deep `TsubasaX` Gold (Light).
/// Uses borderless surface elevation steps and embedded `Geist` + `JetBrains Mono` typography.
const TSUBASAX_THEME_SET_JSON: &str = r##"{
  "name": "TsubasaX",
  "themes": [
    {
      "is_default": true,
      "name": "TsubasaX Alabaster",
      "mode": "light",
      "font.family": "Geist",
      "font.size": 16,
      "mono_font.family": "JetBrains Mono",
      "mono_font.size": 14.5,
      "radius": 10,
      "radius.lg": 16,
      "shadow": true,
      "colors": {
        "background": "#f3f4f6",
        "foreground": "#111318",
        "border": "#00000014",
        "input.border": "#d4d7de",
        "ring": "#a16207",
        "caret": "#111318",
        "accent.background": "#e5e7ec",
        "accent.foreground": "#111318",
        "group_box.background": "#ffffff",
        "group_box.foreground": "#111318",
        "popover.background": "#ffffff",
        "popover.foreground": "#111318",
        "primary.background": "#a16207",
        "primary.hover.background": "#854d0e",
        "primary.active.background": "#713f12",
        "primary.foreground": "#ffffff",
        "secondary.background": "#eaecf0",
        "secondary.hover.background": "#dfe2e8",
        "secondary.active.background": "#d3d7df",
        "secondary.foreground": "#1f2329",
        "muted.background": "#eaecf0",
        "muted.foreground": "#5c6370",
        "sidebar.background": "#eceef2",
        "sidebar.foreground": "#181b20",
        "sidebar.border": "#0000000f",
        "sidebar.accent.background": "#e1e4ea",
        "sidebar.accent.foreground": "#111318",
        "sidebar.primary.background": "#a16207",
        "sidebar.primary.foreground": "#ffffff",
        "title_bar.background": "#f3f4f6",
        "title_bar.border": "#00000000",
        "status_bar.background": "#eceef2",
        "status_bar.border": "#0000000f",
        "tab_bar.background": "#e6e8ed",
        "tab_bar.segmented.background": "#e6e8ed",
        "tab.background": "#00000000",
        "tab.foreground": "#525866",
        "tab.active.background": "#ffffff",
        "tab.active.foreground": "#111318",
        "switch.background": "#b8bfc9",
        "table.background": "#ffffff",
        "table.head.background": "#f7f8fa",
        "table.head.foreground": "#5c6370",
        "table.even.background": "#f9fafb",
        "table.hover.background": "#f1f3f6",
        "table.row.border": "#0000000f",
        "list.background": "#ffffff",
        "list.even.background": "#f9fafb",
        "list.hover.background": "#f1f3f6",
        "description_list.label.background": "#f7f8fa",
        "description_list.label.foreground": "#525866",
        "chart.1": "#c27803",
        "chart.2": "#0284c7",
        "chart.3": "#16a34a",
        "chart.grid": "#0000000f",
        "success.background": "#15803d",
        "success.foreground": "#ffffff",
        "info.background": "#0369a1",
        "info.foreground": "#ffffff",
        "warning.background": "#b45309",
        "warning.foreground": "#ffffff",
        "danger.background": "#b91c1c",
        "danger.foreground": "#ffffff",
        "button.danger.background": "#b91c1c",
        "button.danger.hover.background": "#991b1b",
        "button.danger.active.background": "#7f1d1d",
        "button.danger.foreground": "#ffffff",
        "window.border": "#00000014"
      }
    },
    {
      "is_default": true,
      "name": "TsubasaX Carbon",
      "mode": "dark",
      "font.family": "Geist",
      "font.size": 16,
      "mono_font.family": "JetBrains Mono",
      "mono_font.size": 14.5,
      "radius": 10,
      "radius.lg": 16,
      "shadow": false,
      "colors": {
        "background": "#0f1012",
        "foreground": "#f3f4f6",
        "border": "#ffffff12",
        "input.border": "#2a2d35",
        "ring": "#f59e0b",
        "caret": "#f3f4f6",
        "accent.background": "#23262d",
        "accent.foreground": "#f9fafb",
        "group_box.background": "#18191d",
        "group_box.foreground": "#f3f4f6",
        "popover.background": "#1d1f25",
        "popover.foreground": "#f3f4f6",
        "primary.background": "#f59e0b",
        "primary.hover.background": "#fbbf24",
        "primary.active.background": "#d97706",
        "primary.foreground": "#0f1012",
        "secondary.background": "#22242a",
        "secondary.hover.background": "#2b2e36",
        "secondary.active.background": "#343842",
        "secondary.foreground": "#e5e7eb",
        "muted.background": "#1c1e23",
        "muted.foreground": "#868b96",
        "sidebar.background": "#131418",
        "sidebar.foreground": "#e5e7eb",
        "sidebar.border": "#ffffff0d",
        "sidebar.accent.background": "#1f2127",
        "sidebar.accent.foreground": "#f9fafb",
        "sidebar.primary.background": "#f59e0b",
        "sidebar.primary.foreground": "#0f1012",
        "title_bar.background": "#0f1012",
        "title_bar.border": "#00000000",
        "status_bar.background": "#131418",
        "status_bar.border": "#ffffff0d",
        "tab_bar.background": "#18191d",
        "tab_bar.segmented.background": "#18191d",
        "tab.background": "#00000000",
        "tab.foreground": "#8e94a0",
        "tab.active.background": "#272a32",
        "tab.active.foreground": "#f9fafb",
        "switch.background": "#323640",
        "table.background": "#18191d",
        "table.head.background": "#1c1e23",
        "table.head.foreground": "#868b96",
        "table.even.background": "#1b1d22",
        "table.hover.background": "#22252c",
        "table.row.border": "#ffffff0f",
        "list.background": "#18191d",
        "list.even.background": "#1b1d22",
        "list.hover.background": "#22252c",
        "description_list.label.background": "#1d1f25",
        "description_list.label.foreground": "#9ca3af",
        "chart.1": "#f59e0b",
        "chart.2": "#38bdf8",
        "chart.3": "#22c55e",
        "chart.grid": "#ffffff0e",
        "success.background": "#22c55e",
        "success.foreground": "#052e16",
        "info.background": "#38bdf8",
        "info.foreground": "#082f49",
        "warning.background": "#f59e0b",
        "warning.foreground": "#0f1012",
        "danger.background": "#f87171",
        "danger.foreground": "#0f1012",
        "button.danger.background": "#dc2626",
        "button.danger.hover.background": "#b91c1c",
        "button.danger.active.background": "#991b1b",
        "button.danger.foreground": "#ffffff",
        "window.border": "#ffffff12"
      }
    }
  ]
}"##;

pub fn install_tsubasax_themes(cx: &mut App, font_size: u8) {
    let clamped = clamp_ui_font_size(font_size);
    let Ok(set) = serde_json::from_str::<ThemeSet>(TSUBASAX_THEME_SET_JSON) else {
        tracing::warn!(
            event = "tsubasax_theme_parse_failed",
            "failed to parse embedded TsubasaX ThemeSet; falling back to gpui-kit defaults"
        );
        return;
    };

    let light_cfg = set.themes.iter().find(|t| !t.mode.is_dark()).cloned();
    let dark_cfg = set.themes.iter().find(|t| t.mode.is_dark()).cloned();

    Theme::update(cx, |theme| {
        if let Some(cfg) = light_cfg {
            theme.light_theme = Rc::new(cfg);
        }
        if let Some(cfg) = dark_cfg {
            theme.dark_theme = Rc::new(cfg);
        }
        let active = if theme.mode.is_dark() {
            theme.dark_theme.clone()
        } else {
            theme.light_theme.clone()
        };
        theme.apply_config(&active);
        theme.font_size = px(f32::from(clamped));
        theme.mono_font_size = px((f32::from(clamped) - 1.5).max(11.0));
    });
}

pub fn apply_font_size(size_px: u8, cx: &mut App) {
    let clamped = clamp_ui_font_size(size_px);
    Theme::update(cx, |theme| {
        theme.font_size = px(f32::from(clamped));
        theme.mono_font_size = px((f32::from(clamped) - 1.5).max(11.0));
    });
}

pub fn apply_theme_preference(pref: ThemePreference, window: &mut Window, cx: &mut App) {
    let target = match pref {
        ThemePreference::Dark => ThemeMode::Dark,
        ThemePreference::Light => ThemeMode::Light,
        ThemePreference::System => match window.appearance() {
            WindowAppearance::Dark | WindowAppearance::VibrantDark => ThemeMode::Dark,
            WindowAppearance::Light | WindowAppearance::VibrantLight => ThemeMode::Light,
        },
    };
    let current_size = Theme::global(cx).font_size;
    let current_mono_size = Theme::global(cx).mono_font_size;
    Theme::change(target, Some(window), cx);
    Theme::update(cx, |theme| {
        theme.font_size = current_size;
        theme.mono_font_size = current_mono_size;
    });
}

fn cjk_fallbacks() -> FontFallbacks {
    FontFallbacks::from_fonts(vec![
        "HarmonyOS Sans SC".to_string(),
        "MiSans".to_string(),
        "PingFang SC".to_string(),
        "Microsoft YaHei UI".to_string(),
        "Segoe UI".to_string(),
    ])
}

#[must_use]
pub fn ui_font(cx: &App) -> Font {
    Font {
        family: cx.theme().font_family.clone(),
        features: FontFeatures::default(),
        fallbacks: Some(cjk_fallbacks()),
        weight: FontWeight::NORMAL,
        style: FontStyle::Normal,
    }
}

#[must_use]
pub fn mono_font(cx: &App) -> Font {
    Font {
        family: cx.theme().mono_font_family.clone(),
        features: FontFeatures::default(),
        fallbacks: Some(cjk_fallbacks()),
        weight: FontWeight::NORMAL,
        style: FontStyle::Normal,
    }
}

#[must_use]
pub fn gold_accent(cx: &App) -> Hsla {
    cx.theme().primary
}

#[must_use]
pub fn connected_green(cx: &App) -> Hsla {
    cx.theme().success
}

#[must_use]
pub fn down_chart_color(cx: &App) -> Hsla {
    cx.theme().chart_1
}

#[must_use]
pub fn up_chart_color(cx: &App) -> Hsla {
    cx.theme().chart_2
}

#[must_use]
pub fn hairline_color(cx: &App) -> Hsla {
    cx.theme().border
}

#[must_use]
pub fn sparkline_fill(color: Hsla) -> Background {
    linear_gradient(
        180.0,
        linear_color_stop(color.opacity(0.32), 0.0),
        linear_color_stop(color.opacity(0.0), 1.0),
    )
}

#[must_use]
pub fn hero_glow_bg(running: bool, is_error: bool, cx: &App) -> Background {
    let base = cx.theme().group_box;
    if is_error {
        let tint = cx.theme().danger.opacity(if cx.theme().mode.is_dark() {
            0.16
        } else {
            0.09
        });
        return linear_gradient(
            90.0,
            linear_color_stop(base, 0.45),
            linear_color_stop(base.blend(tint), 1.0),
        );
    }
    if running {
        let accent = gold_accent(cx).opacity(if cx.theme().mode.is_dark() {
            0.16
        } else {
            0.10
        });
        return linear_gradient(
            90.0,
            linear_color_stop(base, 0.48),
            linear_color_stop(base.blend(accent), 1.0),
        );
    }
    base.into()
}
