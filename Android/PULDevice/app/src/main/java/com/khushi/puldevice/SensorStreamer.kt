package com.khushi.puldevice

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream

/**
 * Streams device sensors to the Mac.
 *
 * Written against a generic sensor idea rather than "the gyroscope",
 * because the roadmap wants GPS, proximity and ambient light later and
 * none of them should require touching framing, transport, or the Mac's
 * dispatch path. Adding one is a `Sensor.TYPE_*` here and an enum case on
 * each side — nothing else.
 *
 *     [kind u8][seq u16][timestampNanos u64][count u8][values f32…]
 *
 * The sequence number lets the Mac see drops; the device timestamp lets it
 * tell sampling jitter apart from jitter the link introduced.
 */
class SensorStreamer(context: Context) : SensorEventListener {

    private val manager =
        context.getSystemService(Context.SENSOR_SERVICE) as SensorManager

    private val accelerometer: Sensor? =
        manager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    private val gyroscope: Sensor? =
        manager.getDefaultSensor(Sensor.TYPE_GYROSCOPE)

    var writer: PULFrameWriter? = null

    private var sequence = 0

    // Diagnostics. Samsung suppresses this app's logcat output entirely,
    // so counters surfaced in the UI are the only way to see inside.
    @Volatile var eventsReceived = 0; private set
    @Volatile var eventsSent = 0; private set
    @Volatile var registered = 0; private set
    @Volatile var lastError: String? = null; private set

    /** Capability bits for whatever this device actually has. */
    fun capabilities(): Int {
        var caps = 0
        if (accelerometer != null) caps = caps or PULProtocol.CAP_ACCELEROMETER
        if (gyroscope != null) caps = caps or PULProtocol.CAP_GYROSCOPE
        return caps
    }

    /**
     * SENSOR_DELAY_GAME is ~50 Hz. Deliberately not SENSOR_DELAY_FASTEST:
     * that can exceed 200 Hz, which costs battery and radio for data no
     * current consumer uses. Revisit per-capability when a use case
     * actually needs it.
     */
    fun start() {
        var count = 0
        accelerometer?.let {
            if (manager.registerListener(this, it, SensorManager.SENSOR_DELAY_GAME)) count++
        }
        gyroscope?.let {
            if (manager.registerListener(this, it, SensorManager.SENSOR_DELAY_GAME)) count++
        }
        registered = count
    }

    fun stop() {
        manager.unregisterListener(this)
    }

    override fun onSensorChanged(event: SensorEvent) {
        eventsReceived++
        val w = writer ?: return

        val kind = when (event.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> PULProtocol.SENSOR_ACCELEROMETER
            Sensor.TYPE_GYROSCOPE -> PULProtocol.SENSOR_GYROSCOPE
            else -> return
        }

        val values = event.values
        val body = ByteArrayOutputStream()
        DataOutputStream(body).use { d ->
            d.writeByte(kind)
            d.writeShort(sequence and 0xFFFF)
            d.writeLong(event.timestamp)
            d.writeByte(values.size)
            for (v in values) d.writeFloat(v)
        }
        sequence++

        try {
            w.send(PULProtocol.CHANNEL_SENSOR, PULProtocol.SENSOR_EVENT, body.toByteArray())
            eventsSent++
        } catch (e: Exception) {
            lastError = e.javaClass.simpleName + ": " + e.message
        }
        w.failure?.let { lastError = "writer: " + it.javaClass.simpleName }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}
