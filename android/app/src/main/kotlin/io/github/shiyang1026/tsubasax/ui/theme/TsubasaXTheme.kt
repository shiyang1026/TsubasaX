package io.github.shiyang1026.tsubasax.ui.theme

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import io.github.shiyang1026.tsubasax.model.LatencyTier
import io.github.shiyang1026.tsubasax.model.ThemeMode

object TsubasaXSpacing {
    val Xs = 4.dp
    val Sm = 8.dp
    val Md = 12.dp
    val Lg = 16.dp
    val Xl = 20.dp
    val Xxl = 24.dp
}

object TsubasaXRadius {
    val Badge = 6.dp
    val Sm = 10.dp
    val Tile = 14.dp
    val Card = 20.dp
    val Pill = 999.dp
}

@Immutable
data class TsubasaXSemanticColors(
    val brand: Color,
    val connected: Color,
    val warning: Color,
    val danger: Color,
    val download: Color,
    val upload: Color,
    val cardSurface: Color,
    val tileSurface: Color,
    val canvasBackground: Color,
) {
    fun latencyColor(tier: LatencyTier): Color =
        when (tier) {
            LatencyTier.GOOD -> connected
            LatencyTier.MODERATE -> warning
            LatencyTier.HIGH, LatencyTier.TIMEOUT -> danger
            LatencyTier.UNTESTED -> Color.Unspecified
        }
}

private val LightSemanticColors =
    TsubasaXSemanticColors(
        brand = Color(0xFF006BD9),
        connected = Color(0xFF188F41),
        warning = Color(0xFFC2410C),
        danger = Color(0xFFC72125),
        download = Color(0xFF0274BD),
        upload = Color(0xFF4F69D1),
        cardSurface = Color(0xFFFFFFFF),
        tileSurface = Color(0xFFF1F2F6),
        canvasBackground = Color(0xFFF2F4F8),
    )

private val DarkSemanticColors =
    TsubasaXSemanticColors(
        brand = Color(0xFF419DFF),
        connected = Color(0xFF30D158),
        warning = Color(0xFFFB923C),
        danger = Color(0xFFFF595E),
        download = Color(0xFF3DBFFB),
        upload = Color(0xFF85A3FC),
        cardSurface = Color(0xFF1C2027),
        tileSurface = Color(0xFF2A2F38),
        canvasBackground = Color(0xFF090B0F),
    )

private val GlacierLightColorScheme =
    lightColorScheme(
        primary = Color(0xFF006BD9),
        onPrimary = Color(0xFFFFFFFF),
        primaryContainer = Color(0xFFD6E7FF),
        onPrimaryContainer = Color(0xFF001C3D),
        secondary = Color(0xFF47607E),
        onSecondary = Color(0xFFFFFFFF),
        secondaryContainer = Color(0xFFD5E4F7),
        onSecondaryContainer = Color(0xFF0A1D33),
        tertiary = Color(0xFF0274BD),
        onTertiary = Color(0xFFFFFFFF),
        error = Color(0xFFC72125),
        onError = Color(0xFFFFFFFF),
        errorContainer = Color(0xFFFFDAD6),
        onErrorContainer = Color(0xFF410002),
        background = Color(0xFFF2F4F8),
        onBackground = Color(0xFF131820),
        surface = Color(0xFFF8FAFC),
        onSurface = Color(0xFF131820),
        surfaceVariant = Color(0xFFE6EBF3),
        onSurfaceVariant = Color(0xFF424B57),
        outline = Color(0xFF727C8A),
        outlineVariant = Color(0xFFC6CEDB),
    )

private val GlacierDarkColorScheme =
    darkColorScheme(
        primary = Color(0xFF419DFF),
        onPrimary = Color(0xFF002F65),
        primaryContainer = Color(0xFF004793),
        onPrimaryContainer = Color(0xFFD6E7FF),
        secondary = Color(0xFFB3C7E0),
        onSecondary = Color(0xFF1D324A),
        secondaryContainer = Color(0xFF334863),
        onSecondaryContainer = Color(0xFFD5E4F7),
        tertiary = Color(0xFF3DBFFB),
        onTertiary = Color(0xFF00344D),
        error = Color(0xFFFF595E),
        onError = Color(0xFF690005),
        errorContainer = Color(0xFF93000A),
        onErrorContainer = Color(0xFFFFDAD6),
        background = Color(0xFF090B0F),
        onBackground = Color(0xFFE6ECF5),
        surface = Color(0xFF11151B),
        onSurface = Color(0xFFE6ECF5),
        surfaceVariant = Color(0xFF232934),
        onSurfaceVariant = Color(0xFFB5BFCB),
        outline = Color(0xFF838E9D),
        outlineVariant = Color(0xFF343C4A),
    )

val LocalTsubasaXColors = staticCompositionLocalOf { LightSemanticColors }

val MaterialTheme.tsubasaColors: TsubasaXSemanticColors
    @Composable
    get() = LocalTsubasaXColors.current

fun TextStyle.tabularNumbers(): TextStyle = copy(fontFeatureSettings = "tnum")

@Composable
fun TsubasaXTheme(
    themeMode: ThemeMode,
    dynamicColor: Boolean,
    content: @Composable () -> Unit,
) {
    val isDark =
        when (themeMode) {
            ThemeMode.SYSTEM -> isSystemInDarkTheme()
            ThemeMode.LIGHT -> false
            ThemeMode.DARK -> true
        }
    val context = LocalContext.current
    val useDynamic = dynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
    val colorScheme: ColorScheme =
        when {
            useDynamic && isDark -> dynamicDarkColorScheme(context)
            useDynamic && !isDark -> dynamicLightColorScheme(context)
            isDark -> GlacierDarkColorScheme
            else -> GlacierLightColorScheme
        }
    val semanticColors = if (isDark) DarkSemanticColors else LightSemanticColors
    val view = LocalView.current
    if (!view.isInEditMode) {
        SideEffect {
            val window = context.findActivity()?.window ?: return@SideEffect
            val controller = WindowCompat.getInsetsController(window, view)
            controller.isAppearanceLightStatusBars = !isDark
            controller.isAppearanceLightNavigationBars = !isDark
        }
    }

    CompositionLocalProvider(LocalTsubasaXColors provides semanticColors) {
        MaterialTheme(
            colorScheme = colorScheme,
            content = content,
        )
    }
}

private tailrec fun Context.findActivity(): Activity? =
    when (this) {
        is Activity -> this
        is ContextWrapper -> baseContext.findActivity()
        else -> null
    }
