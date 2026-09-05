package com.khushi.puldevice

import java.io.DataInputStream
import java.io.DataOutputStream
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * The PUL Device wire protocol — the Android half.
 *
 * This file is the mirror image of PULFrame.swift / PULMessage.swift on the
 * Mac. The two MUST be changed together: the constants here are the wire
 * format, not an implementation detail.
 *
 *     ┌────────┬────────┬──────────────┬───────────────┐
 *     │ channel│  type  │  length (BE) │    payload    │
 *     │  u8    │  u8    │     u16      │   0…65535 B   │
 *     └────────┴────────┴──────────────┴───────────────┘
 *
 * Everything is big-endian, which is what java.io.DataOutputStream writes
 * natively — so this end needs no byte-swapping at all.
 */
object PULProtocol {

    /** Bumped when framing or an existing message layout changes. */
    const val VERSION = 2

    // Channels — never renumber a shipped value.
    const val CHANNEL_CONTROL: Int = 0
    const val CHANNEL_INPUT: Int = 1
    const val CHANNEL_SENSOR: Int = 2
    const val CHANNEL_HAPTIC: Int = 3
    const val CHANNEL_CAMERA: Int = 4

    // Control message types
    const val CONTROL_HELLO: Int = 0
    const val CONTROL_CAPABILITIES: Int = 1
    const val CONTROL_PING: Int = 2
    const val CONTROL_PONG: Int = 3
    const val CONTROL_ERROR: Int = 4

    /**
     * Phone → Mac: whether the phone app can currently receive input.
     *
     * Android only delivers touch and key events to the FOREGROUND app, so
     * a call, the notification shade, or an app switch silently stops the
     * trackpad while sensors keep streaming. Without this the Mac cannot
     * tell "phone not being touched" from "phone can no longer see touches",
     * and the product just feels broken at random.
     */
    const val CONTROL_INPUT_STATE: Int = 5

    /**
     * Phone → Mac: pointer tuning.
     *
     *     [sensitivity f32][flags u8]   flags bit0 = natural scrolling
     *
     * Sensitivity is applied on the MAC, not here. The phone could scale
     * its own deltas before sending, but they are int16 pixels: scaling
     * down before quantising throws away precision that cannot be
     * recovered, and slow deliberate movement is exactly where a trackpad
     * must not lose resolution. So the wire carries raw deltas and the Mac
     * does the float maths.
     */
    const val CONTROL_CONFIG: Int = 6

    // Input message types (phone → Mac)
    const val INPUT_POINTER_MOVE: Int = 0
    const val INPUT_POINTER_BUTTON: Int = 1
    const val INPUT_SCROLL: Int = 2
    const val INPUT_KEY: Int = 3

    // Keys, as PUL concepts rather than Android keycodes.
    //
    // Deliberately NOT AKEYCODE_* values: the wire should describe intent
    // ("the volume-up control was pressed"), not one platform's numbering.
    // That keeps the Mac free of Android constants and leaves room to map
    // the same key to something else entirely in Phase 7.
    const val KEY_VOLUME_UP: Int = 0
    const val KEY_VOLUME_DOWN: Int = 1

    // Pointer buttons
    const val BUTTON_LEFT: Int = 0
    const val BUTTON_RIGHT: Int = 1
    const val BUTTON_MIDDLE: Int = 2

    // Sensor
    const val SENSOR_EVENT: Int = 0
    const val SENSOR_ACCELEROMETER: Int = 0
    const val SENSOR_GYROSCOPE: Int = 1

    // Haptic (Mac → phone)
    const val HAPTIC_VIBRATE: Int = 0

    // Camera.
    //   CONFIG carries [width u16][height u16][SPS/PPS annex-b] and MUST
    //   arrive before any frame: VideoToolbox cannot build a format
    //   description, and so cannot decode anything at all, without it.
    //   FRAME carries [flags u8 (bit0 = keyframe)][ptsUs u64][annex-b].
    const val CAMERA_CONFIG: Int = 0   // phone → Mac
    const val CAMERA_FRAME: Int = 1    // phone → Mac
    const val CAMERA_START: Int = 2    // Mac → phone
    const val CAMERA_STOP: Int = 3     // Mac → phone

    const val CAP_CAMERA: Int = 1 shl 5

    // Capability bits, matching PULCapabilities.swift.
    const val CAP_TRACKPAD: Int = 1 shl 0
    const val CAP_ACCELEROMETER: Int = 1 shl 1
    const val CAP_GYROSCOPE: Int = 1 shl 2
    const val CAP_HAPTICS: Int = 1 shl 3
    const val CAP_VOLUME_KEYS: Int = 1 shl 4
}

/**
 * Writes frames to the Mac.
 *
 * MEASURED: Android throws NetworkOnMainThreadException for any socket
 * write from the main looper, and both producers here are main-thread —
 * TrackpadView.onTouchEvent and SensorManager's delivery callback. The
 * first build failed exactly this way: sensors registered and fired (565
 * events in 4s) with every single send rejected.
 *
 * So frames are queued and written by one dedicated thread. That also
 * serialises the stream — two producers interleaving bytes mid-frame would
 * desynchronise the Mac's parser permanently — which is why no lock is
 * needed here any more.
 *
 * BACKPRESSURE. The queue is bounded. If the link stalls, high-rate frames
 * (pointer motion, scroll, sensors) are DROPPED rather than buffered: a
 * pointer delta that arrives late is worse than one that never arrives,
 * and an unbounded queue would trade latency for memory forever. Anything
 * stateful — button up/down, control, haptics — waits instead, because
 * dropping a button-up leaves the Mac with a stuck mouse button.
 */
class PULFrameWriter(private val out: DataOutputStream) {

    companion object {
        /** Must match PULFrameParser.maxPayloadSize on the Mac. */
        const val MAX_PAYLOAD = 4 * 1024 * 1024
    }

    private val queue = ArrayBlockingQueue<ByteArray>(512)

    @Volatile private var running = true

    /** Set when the writer thread dies, so callers stop enqueuing. */
    @Volatile var failure: Exception? = null
        private set

    private val worker = thread(name = "pul-writer", isDaemon = true) { drain() }

    fun send(channel: Int, type: Int, payload: ByteArray = ByteArray(0)) {
        require(payload.size <= MAX_PAYLOAD) { "payload exceeds the agreed cap" }
        if (!running) return

        val frame = ByteArray(6 + payload.size)
        frame[0] = channel.toByte()
        frame[1] = type.toByte()
        frame[2] = ((payload.size ushr 24) and 0xFF).toByte()
        frame[3] = ((payload.size ushr 16) and 0xFF).toByte()
        frame[4] = ((payload.size ushr 8) and 0xFF).toByte()
        frame[5] = (payload.size and 0xFF).toByte()
        payload.copyInto(frame, 6)

        val droppable = when {
            channel == PULProtocol.CHANNEL_SENSOR -> true
            channel == PULProtocol.CHANNEL_INPUT &&
                (type == PULProtocol.INPUT_POINTER_MOVE ||
                 type == PULProtocol.INPUT_SCROLL) -> true
            // Video frames are large and continuous. If the link cannot
            // keep up, shedding them is the only sane answer: buffering
            // would grow without bound (a keyframe is ~100 KB) and deliver
            // stale video. CAMERA_CONFIG is exempt — losing the SPS/PPS
            // means the Mac can never decode anything at all.
            channel == PULProtocol.CHANNEL_CAMERA &&
                type == PULProtocol.CAMERA_FRAME -> true
            else -> false
        }

        if (droppable) {
            queue.offer(frame)
        } else {
            queue.offer(frame, 250, TimeUnit.MILLISECONDS)
        }
    }

    private fun drain() {
        try {
            while (running) {
                val frame = queue.take()
                out.write(frame)
                // Coalesce flushes: only push when nothing else is waiting,
                // so a burst costs one syscall instead of one per frame.
                if (queue.isEmpty()) out.flush()
            }
        } catch (e: InterruptedException) {
            // Normal shutdown.
        } catch (e: Exception) {
            failure = e
        } finally {
            running = false
        }
    }

    fun close() {
        running = false
        worker.interrupt()
    }
}

/** Reads frames from the Mac. Blocking; run on its own thread. */
class PULFrameReader(private val input: DataInputStream) {

    /** One frame, or null at end of stream. */
    fun read(): Triple<Int, Int, ByteArray>? {
        val channel = input.read()
        if (channel < 0) return null
        val type = input.read()
        if (type < 0) return null

        var length = 0
        for (i in 0 until 4) {
            val b = input.read()
            if (b < 0) return null
            length = (length shl 8) or b
        }

        val payload = ByteArray(length)
        input.readFully(payload)
        return Triple(channel, type, payload)
    }
}
