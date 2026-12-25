use std::rc::Rc;

use gpui_kit::component::ActiveTheme as _;
use gpui_kit::component::theme::{Theme, ThemeMode, ThemeSet};
use gpui_kit::{
    Anchor, App, BoxShadow, Font, FontFallbacks, FontFeatures, FontStyle, FontWeight, Hsla, Rems,
    SharedString, Window, WindowAppearance, point, px, rems, rgb, rgba,
};

use crate::model::{DEFAULT_UI_FONT_SIZE, ThemePreference, clamp_ui_font_size};

// Values mirror apple/Sources/TsubasaXDesignSystem/Theme/TsubasaXTheme.swift (semantic colors)
// and apple/Apps/macOS/Views/Shell/MacPalette.swift (neutral surfaces) so all clients share
// one visual language; gpui-kit component tokens below are derived from the same values.
const TSUBASAX_THEME_SET_JSON: &str = r##"{
  "name": "TsubasaX",
  "themes": [
    {
      "is_default": true,
      "name": "TsubasaX Light",
      "mode": "light",
      "font.family": "Segoe UI",
      "font.size": 14,
      "mono_font.family": "Consolas",
      "mono_font.size": 13,
      "radius": 7,
      "radius.lg": 14,
      "shadow": true,
      "colors": {
        "background": "#F2F4F8",
        "foreground": "#141A24",
        "border": "#00000014",
        "input.border": "#00000024",
        "ring": "#006BD9",
        "caret": "#141A24",
        "accent.background": "#0000000B",
        "accent.foreground": "#141A24",
        "group_box.background": "#FFFFFF",
        "group_box.foreground": "#141A24",
        "popover.background": "#FFFFFF",
        "popover.foreground": "#141A24",
        "primary.background": "#006BD9",
        "primary.hover.background": "#005FC2",
        "primary.active.background": "#0053AA",
        "primary.foreground": "#FFFFFF",
        "secondary.background": "#0000000B",
        "secondary.hover.background": "#00000014",
        "secondary.active.background": "#0000001F",
        "secondary.foreground": "#141A24",
        "muted.background": "#00000008",
        "muted.foreground": "#576173",
        "sidebar.background": "#FFFFFF",
        "sidebar.foreground": "#141A24",
        "sidebar.border": "#00000014",
        "sidebar.accent.background": "#006BD91F",
        "sidebar.accent.foreground": "#141A24",
        "sidebar.primary.background": "#006BD9",
        "sidebar.primary.foreground": "#FFFFFF",
        "title_bar.background": "#F2F4F8",
        "title_bar.border": "#00000000",
        "status_bar.background": "#F2F4F8",
        "status_bar.border": "#00000014",
        "tab_bar.background": "#0000000B",
        "tab_bar.segmented.background": "#0000000B",
        "tab.background": "#00000000",
        "tab.foreground": "#576173",
        "tab.active.background": "#FFFFFF",
        "tab.active.foreground": "#141A24",
        "switch.background": "#00000029",
        "table.background": "#FFFFFF",
        "table.head.background": "#FFFFFF",
        "table.head.foreground": "#576173",
        "table.even.background": "#00000005",
        "table.hover.background": "#0000000B",
        "table.row.border": "#00000014",
        "list.background": "#FFFFFF",
        "list.even.background": "#00000005",
        "list.hover.background": "#0000000B",
        "description_list.label.background": "#00000008",
        "description_list.label.foreground": "#576173",
        "chart.1": "#0274BD",
        "chart.2": "#4F69D1",
        "chart.3": "#188F41",
        "chart.grid": "#00000014",
        "success.background": "#188F41",
        "success.foreground": "#FFFFFF",
        "info.background": "#006BD9",
        "info.foreground": "#FFFFFF",
        "warning.background": "#C2410C",
        "warning.foreground": "#FFFFFF",
        "danger.background": "#C72125",
        "danger.foreground": "#FFFFFF",
        "button.danger.background": "#C72125",
        "button.danger.hover.background": "#A81B1F",
        "button.danger.active.background": "#8E171A",
        "button.danger.foreground": "#FFFFFF",
        "window.border": "#00000014"
      }
    },
    {
      "is_default": true,
      "name": "TsubasaX Dark",
      "mode": "dark",
      "font.family": "Segoe UI",
      "font.size": 14,
      "mono_font.family": "Consolas",
      "mono_font.size": 13,
      "radius": 7,
      "radius.lg": 14,
      "shadow": false,
      "colors": {
        "background": "#0E1015",
        "foreground": "#FFFFFFF0",
        "border": "#FFFFFF17",
        "input.border": "#FFFFFF24",
        "ring": "#419DFF",
        "caret": "#FFFFFFF0",
        "accent.background": "#FFFFFF12",
        "accent.foreground": "#FFFFFFF0",
        "group_box.background": "#1E2229",
        "group_box.foreground": "#FFFFFFF0",
        "popover.background": "#252A33",
        "popover.foreground": "#FFFFFFF0",
        "primary.background": "#0070E0",
        "primary.hover.background": "#1A80E6",
        "primary.active.background": "#0062C4",
        "primary.foreground": "#FFFFFF",
        "secondary.background": "#FFFFFF12",
        "secondary.hover.background": "#FFFFFF1C",
        "secondary.active.background": "#FFFFFF26",
        "secondary.foreground": "#FFFFFFF0",
        "muted.background": "#FFFFFF09",
        "muted.foreground": "#FFFFFF99",
        "sidebar.background": "#1C1F27",
        "sidebar.foreground": "#FFFFFFF0",
        "sidebar.border": "#FFFFFF17",
        "sidebar.accent.background": "#419DFF33",
        "sidebar.accent.foreground": "#FFFFFFF0",
        "sidebar.primary.background": "#0070E0",
        "sidebar.primary.foreground": "#FFFFFF",
        "title_bar.background": "#0E1015",
        "title_bar.border": "#00000000",
        "status_bar.background": "#0E1015",
        "status_bar.border": "#FFFFFF17",
        "tab_bar.background": "#FFFFFF12",
        "tab_bar.segmented.background": "#FFFFFF12",
        "tab.background": "#00000000",
        "tab.foreground": "#FFFFFF99",
        "tab.active.background": "#FFFFFF29",
        "tab.active.foreground": "#FFFFFFF0",
        "switch.background": "#FFFFFF29",
        "table.background": "#1E2229",
        "table.head.background": "#1E2229",
        "table.head.foreground": "#FFFFFF99",
        "table.even.background": "#FFFFFF05",
        "table.hover.background": "#FFFFFF0D",
        "table.row.border": "#FFFFFF17",
        "list.background": "#1E2229",
        "list.even.background": "#FFFFFF05",
        "list.hover.background": "#FFFFFF0D",
        "description_list.label.background": "#FFFFFF09",
        "description_list.label.foreground": "#FFFFFF99",
        "chart.1": "#3DBFFB",
        "chart.2": "#85A3FC",
        "chart.3": "#30D158",
        "chart.grid": "#FFFFFF17",
        "success.background": "#30D158",
        "success.foreground": "#04210F",
        "info.background": "#419DFF",
        "info.foreground": "#041A33",
        "warning.background": "#FB923C",
        "warning.foreground": "#2A1104",
        "danger.background": "#FF595E",
        "danger.foreground": "#2B0506",
        "button.danger.background": "#DC2626",
        "button.danger.hover.background": "#B91C1C",
        "button.danger.active.background": "#991B1B",
        "button.danger.foreground": "#FFFFFF",
        "window.border": "#FFFFFF17"
      }
    }
  ]
}"##;

/// Named product tokens for surfaces and semantics that gpui-kit has no role for.
#[derive(Debug, Clone, Copy)]
pub struct Palette {
    pub brand: Hsla,
    pub brand_fill: Hsla,
    pub connected: Hsla,
    pub warning: Hsla,
    pub danger: Hsla,
    pub download: Hsla,
    pub upload: Hsla,
    pub canvas: Hsla,
    pub window_bg: Hsla,
    pub card: Hsla,
    pub sidebar: Hsla,
    pub subtle_fill: Hsla,
    pub inset_fill: Hsla,
    pub separator: Hsla,
    pub text_primary: Hsla,
    pub text_secondary: Hsla,
    pub text_tertiary: Hsla,
    pub zebra: Hsla,
    pub selection: Hsla,
    pub tile_selected: Hsla,
    pub shadow: Hsla,
}

fn hex(value: u32) -> Hsla {
    rgb(value).into()
}

fn hexa(value: u32) -> Hsla {
    rgba(value).into()
}

fn light_palette() -> Palette {
    Palette {
        brand: hex(0x0000_6BD9),
        brand_fill: hex(0x0000_6BD9),
        connected: hex(0x0018_8F41),
        warning: hex(0x00C2_410C),
        danger: hex(0x00C7_2125),
        download: hex(0x0002_74BD),
        upload: hex(0x004F_69D1),
        canvas: hex(0x00F2_F4F8),
        window_bg: hex(0x00F5_F6F9),
        card: hex(0x00FF_FFFF),
        sidebar: hex(0x00FF_FFFF),
        subtle_fill: hexa(0x0000_000B),
        inset_fill: hexa(0x0000_0008),
        separator: hexa(0x0000_0014),
        text_primary: hex(0x0014_1A24),
        text_secondary: hex(0x0057_6173),
        text_tertiary: hex(0x0080_8A99),
        zebra: hexa(0x0000_0005),
        selection: hexa(0x006B_D91F),
        tile_selected: hexa(0x006B_D914),
        shadow: hexa(0x0000_0012),
    }
}

fn dark_palette() -> Palette {
    Palette {
        brand: hex(0x0041_9DFF),
        brand_fill: hex(0x0000_70E0),
        connected: hex(0x0030_D158),
        warning: hex(0x00FB_923C),
        danger: hex(0x00FF_595E),
        download: hex(0x003D_BFFB),
        upload: hex(0x0085_A3FC),
        canvas: hex(0x000E_1015),
        window_bg: hex(0x0015_171D),
        card: hex(0x001E_2229),
        sidebar: hex(0x001C_1F27),
        subtle_fill: hexa(0xFFFF_FF12),
        inset_fill: hexa(0xFFFF_FF09),
        separator: hexa(0xFFFF_FF17),
        text_primary: hexa(0xFFFF_FFF0),
        text_secondary: hexa(0xFFFF_FF99),
        text_tertiary: hexa(0xFFFF_FF61),
        zebra: hexa(0xFFFF_FF05),
        selection: hexa(0x419D_FF33),
        tile_selected: hexa(0x419D_FF29),
        shadow: hexa(0x0000_0042),
    }
}

#[must_use]
pub fn palette(cx: &App) -> Palette {
    if cx.theme().mode.is_dark() {
        dark_palette()
    } else {
        light_palette()
    }
}

/// Layout constants shared with apple/Apps/macOS/Views/Shell/MacPalette.swift (`MacLayout`).
pub mod layout {
    use gpui_kit::{Pixels, px};

    pub const TITLE_BAR_HEIGHT: Pixels = px(40.0);
    pub const SIDEBAR_WIDTH: Pixels = px(204.0);
    pub const SIDEBAR_INSET: Pixels = px(10.0);
    pub const PAGE_PADDING_X: Pixels = px(22.0);
    pub const PAGE_PADDING_BOTTOM: Pixels = px(20.0);
    pub const CARD_RADIUS: Pixels = px(14.0);
    pub const TILE_RADIUS: Pixels = px(12.0);
    pub const NAV_RADIUS: Pixels = px(9.0);
    pub const NAV_ROW_HEIGHT: Pixels = px(32.0);
    pub const SECTION_GAP: Pixels = px(14.0);
    pub const WINDOW_DEFAULT_WIDTH: f32 = 1080.0;
    pub const WINDOW_DEFAULT_HEIGHT: f32 = 700.0;
    pub const WINDOW_MIN_WIDTH: f32 = 880.0;
    pub const WINDOW_MIN_HEIGHT: f32 = 580.0;
}

/// Compact desktop type ramp expressed relative to `DEFAULT_UI_FONT_SIZE` (14 px),
/// keeping body copy at 13 px and labels at 12 px to fit dense 24 px toolbar/card controls
/// while scaling proportionally with the user's font-size preference.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextRole {
    Headline,
    Metric,
    Title,
    Value,
    Section,
    Nav,
    CardTitle,
    Body,
    Label,
    Caption,
    Micro,
}

impl TextRole {
    #[must_use]
    pub const fn reference_px(self) -> f32 {
        match self {
            Self::Headline => 24.0,
            Self::Metric => 20.0,
            Self::Title => 15.5,
            Self::Value => 14.5,
            Self::Section => 14.0,
            Self::Nav => 13.5,
            Self::CardTitle | Self::Body => 13.0,
            Self::Label => 12.0,
            Self::Caption => 11.5,
            Self::Micro => 11.0,
        }
    }
}

#[must_use]
pub fn text_size(role: TextRole) -> Rems {
    rems(role.reference_px() / f32::from(DEFAULT_UI_FONT_SIZE))
}

const UI_FONT_CANDIDATES: &[&str] = &[
    "HarmonyOS Sans SC",
    "PingFang SC",
    "Noto Sans SC",
    "Source Han Sans SC",
    "Sarasa UI SC",
    "MiSans",
    "Segoe UI Variable Text",
    "Segoe UI Variable",
    "Segoe UI",
];
const MONO_FONT_CANDIDATES: &[&str] = &["Cascadia Mono", "Cascadia Code", "Consolas"];
const CJK_FALLBACKS: &[&str] = &[
    "HarmonyOS Sans SC",
    "Noto Sans SC",
    "Source Han Sans SC",
    "Sarasa UI SC",
    "MiSans",
    "Microsoft YaHei UI",
    "Microsoft YaHei",
    "SimSun",
];

fn pick_installed_family(installed: &[String], candidates: &[&str]) -> Option<SharedString> {
    candidates
        .iter()
        .find(|family| installed.iter().any(|name| name == *family))
        .map(|family| SharedString::from(*family))
}

pub fn install_tsubasax_themes(cx: &mut App, font_size: u8) {
    let clamped = clamp_ui_font_size(font_size);
    let Ok(set) = serde_json::from_str::<ThemeSet>(TSUBASAX_THEME_SET_JSON) else {
        tracing::warn!(
            event = "tsubasax_theme_parse_failed",
            "failed to parse embedded TsubasaX ThemeSet; falling back to gpui-kit defaults"
        );
        return;
    };

    let installed = cx.text_system().all_font_names();
    let ui_family = pick_installed_family(&installed, UI_FONT_CANDIDATES);
    let mono_family = pick_installed_family(&installed, MONO_FONT_CANDIDATES);
    tracing::info!(
        event = "tsubasax_fonts_resolved",
        ui = ui_family.as_deref().unwrap_or("default"),
        mono = mono_family.as_deref().unwrap_or("default"),
        "resolved system font families"
    );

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
        apply_font_families(theme, ui_family.clone(), mono_family.clone());
        apply_font_metrics(theme, clamped);
        theme.notification.placement = Anchor::TopCenter;
        theme.notification.margins.top = layout::TITLE_BAR_HEIGHT + px(8.0);
    });
    cx.set_global(ResolvedFonts {
        ui: ui_family,
        mono: mono_family,
    });
}

struct ResolvedFonts {
    ui: Option<SharedString>,
    mono: Option<SharedString>,
}

impl gpui_kit::Global for ResolvedFonts {}

fn apply_font_families(theme: &mut Theme, ui: Option<SharedString>, mono: Option<SharedString>) {
    if let Some(family) = ui {
        theme.font_family = family;
    }
    if let Some(family) = mono {
        theme.mono_font_family = family;
    }
}

fn apply_font_metrics(theme: &mut Theme, size_px: u8) {
    theme.font_size = px(f32::from(size_px));
    theme.mono_font_size = px(f32::from(size_px) - 1.0);
}

pub fn apply_font_size(size_px: u8, cx: &mut App) {
    let clamped = clamp_ui_font_size(size_px);
    Theme::update(cx, |theme| apply_font_metrics(theme, clamped));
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
    // Theme::change re-applies the theme config, which resets families and notification
    // placement, so the resolved product overrides are restored afterwards.
    Theme::change(target, Some(window), cx);
    let (ui, mono) = cx
        .try_global::<ResolvedFonts>()
        .map_or((None, None), |fonts| (fonts.ui.clone(), fonts.mono.clone()));
    Theme::update(cx, |theme| {
        theme.font_size = current_size;
        theme.mono_font_size = current_mono_size;
        apply_font_families(theme, ui, mono);
        theme.notification.placement = Anchor::TopCenter;
        theme.notification.margins.top = layout::TITLE_BAR_HEIGHT + px(8.0);
    });
}

fn cjk_fallbacks() -> FontFallbacks {
    FontFallbacks::from_fonts(CJK_FALLBACKS.iter().map(|f| (*f).to_string()).collect())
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

/// Card elevation from `MacCard`: a soft shadow in light mode, none in dark mode.
#[must_use]
pub fn card_shadow(cx: &App) -> Vec<BoxShadow> {
    if cx.theme().mode.is_dark() {
        return Vec::new();
    }
    vec![BoxShadow {
        color: hexa(0x0000_0009),
        offset: point(px(0.0), px(3.0)),
        blur_radius: px(8.0),
        spread_radius: px(0.0),
        inset: false,
    }]
}

/// Floating sidebar elevation from `MacSidebarCard`.
#[must_use]
pub fn sidebar_shadow(cx: &App) -> Vec<BoxShadow> {
    vec![BoxShadow {
        color: palette(cx).shadow,
        offset: point(px(0.0), px(4.0)),
        blur_radius: px(12.0),
        spread_radius: px(0.0),
        inset: false,
    }]
}

#[must_use]
pub fn brand(cx: &App) -> Hsla {
    palette(cx).brand
}

#[must_use]
pub fn connected_green(cx: &App) -> Hsla {
    palette(cx).connected
}

#[must_use]
pub fn warning_color(cx: &App) -> Hsla {
    palette(cx).warning
}

#[must_use]
pub fn down_chart_color(cx: &App) -> Hsla {
    palette(cx).download
}

#[must_use]
pub fn up_chart_color(cx: &App) -> Hsla {
    palette(cx).upload
}

#[must_use]
pub fn hairline_color(cx: &App) -> Hsla {
    palette(cx).separator
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pick_installed_family_prefers_candidate_order() {
        let installed = vec!["Consolas".to_string(), "Cascadia Mono".to_string()];
        let picked = pick_installed_family(&installed, MONO_FONT_CANDIDATES);
        assert_eq!(picked.as_deref(), Some("Cascadia Mono"));
    }

    #[test]
    fn pick_installed_family_returns_none_when_missing() {
        let installed = vec!["Arial".to_string()];
        assert!(pick_installed_family(&installed, UI_FONT_CANDIDATES).is_none());
    }

    #[test]
    fn embedded_theme_set_parses_with_light_and_dark() {
        let Ok(set) = serde_json::from_str::<ThemeSet>(TSUBASAX_THEME_SET_JSON) else {
            panic!("embedded theme set must parse");
        };
        assert!(set.themes.iter().any(|t| t.mode.is_dark()));
        assert!(set.themes.iter().any(|t| !t.mode.is_dark()));
    }

    #[test]
    fn text_roles_scale_from_default_font_size() {
        let headline = text_size(TextRole::Headline);
        let section = text_size(TextRole::Section);
        let body = text_size(TextRole::Body);
        let caption = text_size(TextRole::Caption);
        let micro = text_size(TextRole::Micro);
        assert!(headline.0 > section.0);
        assert!(section.0 > body.0);
        assert!(body.0 > caption.0);
        assert!(caption.0 > micro.0);
        assert!((section.0 - 1.0).abs() < f32::EPSILON);
    }
}
