package com.khushi.puldevice

import android.content.Context
import android.graphics.Color

/**
 * Colours and metrics for the phone UI.
 *
 * Centralised so the surface has one visual language rather than magic
 * numbers scattered across three views. Dark by default and deliberately
 * low-contrast: this screen sits under your hand next to a Mac display,
 * and a bright panel in peripheral vision is a distraction, not a feature.
 */
object PULTheme {

    val background = Color.rgb(11, 11, 13)
    val surface = Color.rgb(22, 22, 26)
    val surfacePressed = Color.rgb(34, 34, 40)
    val border = Color.argb(28, 255, 255, 255)

    val textPrimary = Color.argb(232, 255, 255, 255)
    val textSecondary = Color.argb(130, 255, 255, 255)
    val textFaint = Color.argb(70, 255, 255, 255)

    val accent = Color.rgb(94, 176, 255)
    val connected = Color.rgb(86, 199, 122)
    val warning = Color.rgb(232, 174, 74)
    val idle = Color.argb(120, 255, 255, 255)

    /** Touch feedback fill. */
    val touch = Color.argb(46, 120, 190, 255)

    fun dp(context: Context, value: Float): Float =
        value * context.resources.displayMetrics.density
}
