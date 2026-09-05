package com.khushi.puldevice

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PointF
import android.graphics.RectF
import android.util.AttributeSet
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

/**
 * The touch surface. Turns finger movement into pointer deltas.
 *
 * WHY DELTAS AND NOT ABSOLUTE POSITIONS
 *
 * A phone screen is not a map of the Mac's desktop. Absolute mapping would
 * tie pointer travel to the phone's physical size, break the moment a
 * second display is attached, and make precise work impossible at the
 * edges. Every real trackpad reports relative motion, and so does this.
 *
 * GESTURES
 *
 *   one finger drag        → move
 *   tap                    → left click
 *   two-finger tap         → right click
 *   two-finger drag        → scroll
 *   long press then drag   → press-and-drag (selection, window moves)
 *   double tap             → double click
 *
 * Everything is decided here on the phone rather than on the Mac, because
 * the decisions need the raw touch stream — pointer count, timing, slop —
 * and shipping all of that over the wire to re-derive it would cost both
 * bandwidth and latency for no benefit.
 */
class TrackpadView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : View(context, attrs) {

    /** Set by MainActivity when a client connects; null when it goes away. */
    var writer: PULFrameWriter? = null

    /** Called for local haptic confirmation of a click. */
    var onLocalClick: (() -> Unit)? = null

    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
    private val longPressTimeout = ViewConfiguration.getLongPressTimeout().toLong()
    private val tapTimeout = ViewConfiguration.getTapTimeout().toLong()
    private val doubleTapTimeout = ViewConfiguration.getDoubleTapTimeout().toLong()

    // Gesture state
    private var downX = 0f
    private var downY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var downTime = 0L
    private var movedBeyondSlop = false
    private var pointerCount = 0
    private var maxPointers = 0
    private var isDragging = false
    private var lastTapUpTime = 0L

    // Two-finger scroll accumulates sub-pixel motion so slow scrolling is
    // not rounded away to nothing.
    private var scrollRemainderX = 0f
    private var scrollRemainderY = 0f

    private val longPressRunnable = Runnable {
        if (!movedBeyondSlop && maxPointers == 1 && !isDragging) {
            isDragging = true
            sendButton(PULProtocol.BUTTON_LEFT, true)
            onLocalClick?.invoke()
        }
    }

    // ---- Visual feedback ----
    //
    // A trackpad with no feedback is unnerving: when the cursor does not
    // move you cannot tell whether the pad missed your finger or the link
    // dropped. Live contact points answer that at a glance, and the fading
    // ring after a lift confirms the tap registered.

    /// Live contact points, keyed by pointer id.
    private val contacts = HashMap<Int, PointF>()

    /// Lifted touches still fading out: x, y, and the time they ended.
    private val ripples = ArrayList<Triple<Float, Float, Long>>()

    private val rippleDuration = 260L

    private val surfacePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.surface
    }
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = PULTheme.dp(context, 1f)
        color = PULTheme.border
    }
    private val touchPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.touch
    }
    private val ripplePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = PULTheme.dp(context, 2f)
    }
    private val hintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PULTheme.textFaint
        textSize = PULTheme.dp(context, 13f)
        textAlign = Paint.Align.CENTER
    }

    private val padRect = RectF()
    private val corner = PULTheme.dp(context, 16f)
    private val contactRadius = PULTheme.dp(context, 26f)

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)

        padRect.set(0f, 0f, width.toFloat(), height.toFloat())
        canvas.drawRoundRect(padRect, corner, corner, surfacePaint)
        canvas.drawRoundRect(padRect, corner, corner, borderPaint)

        if (writer == null) {
            canvas.drawText("Waiting for your Mac…", width / 2f, height / 2f, hintPaint)
            return
        }

        for (point in contacts.values) {
            canvas.drawCircle(point.x, point.y, contactRadius, touchPaint)
        }

        val now = System.currentTimeMillis()
        val iterator = ripples.iterator()
        var animating = false
        while (iterator.hasNext()) {
            val (x, y, at) = iterator.next()
            val age = now - at
            if (age >= rippleDuration) { iterator.remove(); continue }
            animating = true
            val t = age / rippleDuration.toFloat()
            ripplePaint.alpha = ((1f - t) * 130).toInt()
            canvas.drawCircle(x, y, contactRadius * (1f + t * 0.9f), ripplePaint)
        }
        if (animating || contacts.isNotEmpty()) postInvalidateOnAnimation()
    }

    /// Mirror the touch stream into the drawing state. Deliberately separate
    /// from the gesture machine below: this only decides what is painted, and
    /// must never change what is sent.
    private fun updateVisuals(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val i = event.actionIndex
                contacts[event.getPointerId(i)] = PointF(event.getX(i), event.getY(i))
            }
            MotionEvent.ACTION_MOVE -> {
                for (i in 0 until event.pointerCount) {
                    contacts[event.getPointerId(i)]?.set(event.getX(i), event.getY(i))
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> {
                val i = event.actionIndex
                val id = event.getPointerId(i)
                contacts.remove(id)
                ripples.add(Triple(event.getX(i), event.getY(i), System.currentTimeMillis()))
            }
            MotionEvent.ACTION_CANCEL -> contacts.clear()
        }
        invalidate()
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        updateVisuals(event)

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = event.x; downY = event.y
                lastX = event.x; lastY = event.y
                downTime = System.currentTimeMillis()
                movedBeyondSlop = false
                pointerCount = 1
                maxPointers = 1
                scrollRemainderX = 0f; scrollRemainderY = 0f
                postDelayed(longPressRunnable, longPressTimeout)
                return true
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                pointerCount = event.pointerCount
                maxPointers = maxOf(maxPointers, pointerCount)
                // A second finger cancels a pending long press: this is
                // heading for a scroll or a right click, not a drag.
                removeCallbacks(longPressRunnable)
                lastX = event.getX(0); lastY = event.getY(0)
                return true
            }

            MotionEvent.ACTION_MOVE -> {
                val dx = event.getX(0) - lastX
                val dy = event.getY(0) - lastY

                if (!movedBeyondSlop &&
                    hypot(event.getX(0) - downX, event.getY(0) - downY) > touchSlop) {
                    movedBeyondSlop = true
                    if (!isDragging) removeCallbacks(longPressRunnable)
                }

                if (!movedBeyondSlop) return true

                if (event.pointerCount >= 2) {
                    sendScroll(dx, dy)
                } else {
                    sendMove(dx, dy)
                }

                lastX = event.getX(0); lastY = event.getY(0)
                return true
            }

            MotionEvent.ACTION_POINTER_UP -> {
                pointerCount = event.pointerCount - 1
                // Re-anchor to the finger that remains, or the pointer
                // jumps by the distance between the two fingers.
                val remaining = if (event.actionIndex == 0) 1 else 0
                if (remaining < event.pointerCount) {
                    lastX = event.getX(remaining)
                    lastY = event.getY(remaining)
                }
                return true
            }

            MotionEvent.ACTION_UP -> {
                removeCallbacks(longPressRunnable)
                val elapsed = System.currentTimeMillis() - downTime

                if (isDragging) {
                    sendButton(PULProtocol.BUTTON_LEFT, false)
                    isDragging = false
                } else if (!movedBeyondSlop && elapsed < longPressTimeout) {
                    when (maxPointers) {
                        1 -> {
                            val now = System.currentTimeMillis()
                            click(PULProtocol.BUTTON_LEFT)
                            // A second tap inside the double-tap window is
                            // sent as a second click; macOS itself decides
                            // that two clicks close together are a
                            // double-click, so no special message is needed.
                            lastTapUpTime = now
                        }
                        2 -> click(PULProtocol.BUTTON_RIGHT)
                        else -> click(PULProtocol.BUTTON_MIDDLE)
                    }
                }

                pointerCount = 0
                maxPointers = 0
                return true
            }

            MotionEvent.ACTION_CANCEL -> {
                removeCallbacks(longPressRunnable)
                // Never leave a button stuck down on the Mac.
                if (isDragging) {
                    sendButton(PULProtocol.BUTTON_LEFT, false)
                    isDragging = false
                }
                pointerCount = 0
                maxPointers = 0
                return true
            }
        }
        return super.onTouchEvent(event)
    }

    /// Release anything held, e.g. when the app loses focus mid-drag.
    fun releaseHeldButtons() {
        removeCallbacks(longPressRunnable)
        if (isDragging) {
            sendButton(PULProtocol.BUTTON_LEFT, false)
            isDragging = false
        }
    }

    // MARK: - Wire

    private fun click(button: Int) {
        sendButton(button, true)
        sendButton(button, false)
        onLocalClick?.invoke()
    }

    private fun sendMove(dx: Float, dy: Float) {
        val w = writer ?: return
        val ix = dx.roundToInt().coerceIn(-32768, 32767)
        val iy = dy.roundToInt().coerceIn(-32768, 32767)
        if (ix == 0 && iy == 0) return

        val body = ByteArrayOutputStream(4)
        DataOutputStream(body).use { d ->
            d.writeShort(ix); d.writeShort(iy)
        }
        runCatching {
            w.send(PULProtocol.CHANNEL_INPUT, PULProtocol.INPUT_POINTER_MOVE, body.toByteArray())
        }
    }

    private fun sendScroll(dx: Float, dy: Float) {
        val w = writer ?: return

        // Damped, and with the remainder carried, so a slow two-finger
        // drag still scrolls instead of rounding to zero every frame.
        val sx = dx * 0.4f + scrollRemainderX
        val sy = dy * 0.4f + scrollRemainderY
        val ix = sx.roundToInt()
        val iy = sy.roundToInt()
        scrollRemainderX = sx - ix
        scrollRemainderY = sy - iy
        if (ix == 0 && iy == 0) return

        val body = ByteArrayOutputStream(4)
        DataOutputStream(body).use { d ->
            d.writeShort(ix.coerceIn(-32768, 32767))
            d.writeShort(iy.coerceIn(-32768, 32767))
        }
        runCatching {
            w.send(PULProtocol.CHANNEL_INPUT, PULProtocol.INPUT_SCROLL, body.toByteArray())
        }
    }

    private fun sendButton(button: Int, down: Boolean) {
        val w = writer ?: return
        val body = byteArrayOf(button.toByte(), if (down) 1 else 0)
        runCatching {
            w.send(PULProtocol.CHANNEL_INPUT, PULProtocol.INPUT_POINTER_BUTTON, body)
        }
    }
}
