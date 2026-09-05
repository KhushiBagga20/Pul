package com.khushi.puldevice

import android.content.Context
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.SeekBar
import android.widget.Switch
import android.widget.TextView

/**
 * The settings sheet: pointer speed and scroll direction.
 *
 * Built from framework widgets (SeekBar, Switch) rather than custom-drawn
 * ones — these are the two controls where matching platform behaviour and
 * accessibility matters more than matching the app's drawing style, and
 * they cost no dependency: android.widget is the platform, not androidx.
 *
 * Changes are pushed to the Mac live rather than on a Done button, because
 * pointer speed is only judgeable by moving the pointer while you change it.
 */
class SettingsPanel(
    context: Context,
    private val settings: Settings,
    private val onChanged: () -> Unit,
) : LinearLayout(context) {

    private val speedValue: TextView

    init {
        orientation = VERTICAL
        val pad = PULTheme.dp(context, 16f).toInt()
        setPadding(pad, pad, pad, pad)

        background = GradientDrawable().apply {
            cornerRadius = PULTheme.dp(context, 16f)
            setColor(PULTheme.surface)
            setStroke(PULTheme.dp(context, 1f).toInt(), PULTheme.border)
        }

        addView(sectionLabel("POINTER SPEED"))

        speedValue = TextView(context).apply {
            setTextColor(PULTheme.textPrimary)
            textSize = 13f
            text = format(settings.sensitivity)
        }
        addView(speedValue)

        // SeekBar is integer-only, so the float range is mapped onto
        // 0…100 and back rather than exposing raw steps to the user.
        addView(SeekBar(context).apply {
            max = 100
            progress = toProgress(settings.sensitivity)
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(bar: SeekBar?, value: Int, fromUser: Boolean) {
                    if (!fromUser) return
                    settings.sensitivity = fromProgress(value)
                    speedValue.text = format(settings.sensitivity)
                    onChanged()
                }
                override fun onStartTrackingTouch(bar: SeekBar?) = Unit
                override fun onStopTrackingTouch(bar: SeekBar?) = Unit
            })
        }, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))

        addView(TextView(context).apply {
            setTextColor(PULTheme.textFaint)
            textSize = 11f
            text = "Applied on the Mac, so slow movement keeps full precision."
            setPadding(0, PULTheme.dp(context, 2f).toInt(), 0, PULTheme.dp(context, 14f).toInt())
        })

        addView(Switch(context).apply {
            text = "Natural scrolling"
            setTextColor(PULTheme.textPrimary)
            textSize = 13f
            isChecked = settings.naturalScroll
            gravity = Gravity.CENTER_VERTICAL
            setOnCheckedChangeListener { _, checked ->
                settings.naturalScroll = checked
                onChanged()
            }
        }, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))

        addView(TextView(context).apply {
            setTextColor(PULTheme.textFaint)
            textSize = 11f
            text = "Content follows your fingers, as on macOS."
        })
    }

    private fun sectionLabel(text: String) = TextView(context).apply {
        setTextColor(PULTheme.textSecondary)
        textSize = 10f
        letterSpacing = 0.08f
        this.text = text
    }

    private fun format(value: Float) = String.format("%.2f×", value)

    private fun toProgress(value: Float): Int {
        val span = Settings.MAX_SENSITIVITY - Settings.MIN_SENSITIVITY
        return (((value - Settings.MIN_SENSITIVITY) / span) * 100f).toInt().coerceIn(0, 100)
    }

    private fun fromProgress(progress: Int): Float {
        val span = Settings.MAX_SENSITIVITY - Settings.MIN_SENSITIVITY
        return Settings.MIN_SENSITIVITY + (progress / 100f) * span
    }
}
