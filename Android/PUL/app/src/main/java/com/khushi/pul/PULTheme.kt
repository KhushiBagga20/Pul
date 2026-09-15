package com.khushi.pul

import android.content.Context
import android.graphics.Color

/**
 * Colours for the PUL phone app — the same palette as PUL Device, so the
 * two siblings look related without sharing a UI module.
 */
object PULTheme {

    val background = Color.rgb(11, 11, 13)
    val surface = Color.rgb(22, 22, 26)

    val textPrimary = Color.argb(232, 255, 255, 255)
    val textSecondary = Color.argb(150, 255, 255, 255)
    val textFaint = Color.argb(80, 255, 255, 255)

    val accent = Color.rgb(94, 176, 255)
    val connected = Color.rgb(86, 199, 122)
    val warning = Color.rgb(232, 174, 74)
    val error = Color.rgb(235, 99, 90)
    val idle = Color.argb(120, 255, 255, 255)

    fun dp(context: Context, value: Float): Float =
        value * context.resources.displayMetrics.density
}
