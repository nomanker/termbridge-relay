package dev.termbridge.herdr.ui

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

object HerdrColors {
    val Background = Color(0xFF0D1117)
    val Surface = Color(0xFF161B22)
    val SurfaceElevated = Color(0xFF21262D)
    val Border = Color(0xFF30363D)
    val TextPrimary = Color(0xFFE6EDF3)
    val TextSecondary = Color(0xFF8B949E)
    val Accent = Color(0xFF58A6FF)
    val Green = Color(0xFF3FB950)
    val Amber = Color(0xFFD29922)
    val Red = Color(0xFFF85149)
    val Purple = Color(0xFFBC8CFF)
}

private val DarkColors = darkColorScheme(
    primary = HerdrColors.Accent,
    onPrimary = Color(0xFF0D1117),
    secondary = HerdrColors.Green,
    background = HerdrColors.Background,
    onBackground = HerdrColors.TextPrimary,
    surface = HerdrColors.Surface,
    onSurface = HerdrColors.TextPrimary,
    surfaceVariant = HerdrColors.SurfaceElevated,
    onSurfaceVariant = HerdrColors.TextSecondary,
    outline = HerdrColors.Border,
    error = HerdrColors.Red,
)

@Composable
fun TermBridgeHerdrTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = DarkColors,
        content = content,
    )
}
