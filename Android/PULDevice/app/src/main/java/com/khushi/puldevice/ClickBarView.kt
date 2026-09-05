package com.khushi.puldevice

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.view.MotionEvent
import android.view.View

/**
 * The physical click strip beneath the trackpad: an explicit left and right
 * button.
 *
 * Tap-to-click and two-finger-tap already work on the pad itself, but both
 * are invisible — a new user has no way to discover that a two-finger tap
 * is a right click, and no way to right-click deliberately without knowing.
 * A real trackpad has a click area for exactly this reason.
 *
 * Presses are reported straight through as button down/up, so press-and-hold
 * on the left button while dragging on the pad above gives a two-handed
 * drag, the same as a laptop trackpad.
 */
class ClickBarView(context: Context) : View(context) {

    var writer: PULFrameWriter? = null
    var onPress: (() -> Unit)? = null

    private var leftDown = false
    private var rightDown = false

    /** Pointer id currently holding each half, so multi-touch is coherent. */
    private var leftPointer = -1
    private var rightPointer = -1

    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = PULTheme.dp(context, 1f)
        color = PULTheme.border
    }
    private val label = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.textSecondary
        textSize = PULTheme.dp(context, 11f)
        textAlign = Paint.Align.CENTER
    }

    private val rect = RectF()
    private val radius = PULTheme.dp(context, 12f)
    private val gap = PULTheme.dp(context, 8f)

    override fun onDraw(canvas: Canvas) {
        val half = (width - gap) / 2f
        drawHalf(canvas, 0f, half, leftDown, "Left")
        drawHalf(canvas, half + gap, width.toFloat(), rightDown, "Right")
    }

    private fun drawHalf(canvas: Canvas, left: Float, right: Float, pressed: Boolean, text: String) {
        rect.set(left, 0f, right, height.toFloat())
        fill.color = if (pressed) PULTheme.surfacePressed else PULTheme.surface
        canvas.drawRoundRect(rect, radius, radius, fill)
        canvas.drawRoundRect(rect, radius, radius, stroke)
        canvas.drawText(text, rect.centerX(),
            rect.centerY() + label.textSize / 3f, label)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val half = width / 2f

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val index = event.actionIndex
                val id = event.getPointerId(index)
                if (event.getX(index) < half) press(left = true, id = id)
                else press(left = false, id = id)
            }

            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP,
            MotionEvent.ACTION_CANCEL -> {
                val id = event.getPointerId(event.actionIndex)
                if (id == leftPointer) release(left = true)
                if (id == rightPointer) release(left = false)
            }
        }
        return true
    }

    private fun press(left: Boolean, id: Int) {
        if (left) {
            if (leftDown) return
            leftDown = true; leftPointer = id
            send(PULProtocol.BUTTON_LEFT, true)
        } else {
            if (rightDown) return
            rightDown = true; rightPointer = id
            send(PULProtocol.BUTTON_RIGHT, true)
        }
        onPress?.invoke()
        invalidate()
    }

    private fun release(left: Boolean) {
        if (left) {
            if (!leftDown) return
            leftDown = false; leftPointer = -1
            send(PULProtocol.BUTTON_LEFT, false)
        } else {
            if (!rightDown) return
            rightDown = false; rightPointer = -1
            send(PULProtocol.BUTTON_RIGHT, false)
        }
        invalidate()
    }

    /** Release anything held — used when the app loses focus mid-press. */
    fun releaseAll() {
        release(left = true)
        release(left = false)
    }

    private fun send(button: Int, down: Boolean) {
        val w = writer ?: return
        runCatching {
            w.send(PULProtocol.CHANNEL_INPUT, PULProtocol.INPUT_POINTER_BUTTON,
                   byteArrayOf(button.toByte(), if (down) 1 else 0))
        }
    }
}
