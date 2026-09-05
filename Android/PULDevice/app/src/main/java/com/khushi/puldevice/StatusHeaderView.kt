package com.khushi.puldevice

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.view.View

/**
 * The status line at the top: a state dot, a title, and a subtitle.
 *
 * Drawn rather than composed from TextViews so the whole screen stays one
 * view hierarchy three levels deep. It is also the only place the user can
 * learn *why* nothing is happening — this app's logcat output is suppressed
 * on Samsung devices, so the screen is the only diagnostic channel there is.
 */
class StatusHeaderView(context: Context) : View(context) {

    enum class State { WAITING, CONNECTED }

    var state: State = State.WAITING
        set(value) { field = value; invalidate() }

    var title: String = "PUL Device"
        set(value) { field = value; invalidate() }

    var subtitle: String = "Waiting for your Mac"
        set(value) { field = value; invalidate() }

    private val dot = Paint(Paint.ANTI_ALIAS_FLAG)
    private val titlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.textPrimary
        textSize = PULTheme.dp(context, 15f)
        isFakeBoldText = true
    }
    private val subtitlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.textSecondary
        textSize = PULTheme.dp(context, 12f)
    }

    /** Right-aligned affordance; the whole header is the tap target. */
    var actionLabel: String = "Settings"
        set(value) { field = value; invalidate() }

    private val actionPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.accent
        textSize = PULTheme.dp(context, 13f)
        textAlign = Paint.Align.RIGHT
    }

    private val dotRadius = PULTheme.dp(context, 4.5f)
    private val padding = PULTheme.dp(context, 4f)

    override fun onDraw(canvas: Canvas) {
        val cx = dotRadius + padding
        val cy = height / 2f - PULTheme.dp(context, 7f)

        dot.color = when (state) {
            State.CONNECTED -> PULTheme.connected
            State.WAITING -> PULTheme.idle
        }
        canvas.drawCircle(cx, cy, dotRadius, dot)

        val textX = cx + dotRadius + PULTheme.dp(context, 10f)
        canvas.drawText(title, textX, cy + PULTheme.dp(context, 5f), titlePaint)
        canvas.drawText(subtitle, textX,
            cy + PULTheme.dp(context, 23f), subtitlePaint)

        canvas.drawText(actionLabel, width.toFloat() - padding,
            cy + PULTheme.dp(context, 5f), actionPaint)
    }
}
