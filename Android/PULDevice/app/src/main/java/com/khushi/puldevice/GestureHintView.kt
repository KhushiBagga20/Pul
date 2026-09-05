package com.khushi.puldevice

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.view.View

/**
 * A compact legend of what the pad understands.
 *
 * Two-finger tap for right click and long-press-then-drag are genuinely
 * undiscoverable — nothing on screen suggests them, and a user who never
 * finds them concludes the trackpad is worse than it is. Showing the map
 * costs one strip of text.
 */
class GestureHintView(context: Context) : View(context) {

    private val rows = listOf(
        "Tap" to "Click",
        "Two-finger tap" to "Right click",
        "Two-finger drag" to "Scroll",
        "Long-press, drag" to "Drag",
    )

    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.textFaint
        textSize = PULTheme.dp(context, 11f)
    }
    private val valuePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.textSecondary
        textSize = PULTheme.dp(context, 11f)
        textAlign = Paint.Align.RIGHT
    }

    private val rowHeight = PULTheme.dp(context, 19f)

    override fun onMeasure(widthSpec: Int, heightSpec: Int) {
        setMeasuredDimension(
            MeasureSpec.getSize(widthSpec),
            (rows.size * rowHeight).toInt()
        )
    }

    override fun onDraw(canvas: Canvas) {
        var y = rowHeight - PULTheme.dp(context, 5f)
        for ((gesture, action) in rows) {
            canvas.drawText(gesture, 0f, y, labelPaint)
            canvas.drawText(action, width.toFloat(), y, valuePaint)
            y += rowHeight
        }
    }
}
