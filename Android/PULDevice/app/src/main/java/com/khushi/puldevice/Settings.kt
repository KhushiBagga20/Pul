package com.khushi.puldevice

import android.content.Context
import android.content.SharedPreferences
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream

/**
 * Pointer preferences, owned by the phone.
 *
 * They live here rather than on the Mac because this is the device in your
 * hand: adjusting pointer speed should not mean reaching for the machine
 * you are trying to avoid touching. The Mac is told the values and applies
 * them; the phone is the source of truth and remembers them across runs.
 */
class Settings(context: Context) {

    private val prefs: SharedPreferences =
        context.getSharedPreferences("pul-device", Context.MODE_PRIVATE)

    companion object {
        const val MIN_SENSITIVITY = 0.4f
        const val MAX_SENSITIVITY = 4.0f
        const val DEFAULT_SENSITIVITY = 1.6f
    }

    var sensitivity: Float
        get() = prefs.getFloat("sensitivity", DEFAULT_SENSITIVITY)
        set(value) { prefs.edit().putFloat("sensitivity", value).apply() }

    /** Content follows the finger, as on macOS by default. */
    var naturalScroll: Boolean
        get() = prefs.getBoolean("naturalScroll", true)
        set(value) { prefs.edit().putBoolean("naturalScroll", value).apply() }

    /** Encode for CONTROL_CONFIG. */
    fun encode(): ByteArray {
        val body = ByteArrayOutputStream()
        DataOutputStream(body).use { d ->
            d.writeFloat(sensitivity)
            d.writeByte(if (naturalScroll) 1 else 0)
        }
        return body.toByteArray()
    }

    /** Push to the Mac. Safe to call when disconnected — it simply no-ops. */
    fun send(writer: PULFrameWriter?) {
        val w = writer ?: return
        runCatching {
            w.send(PULProtocol.CHANNEL_CONTROL, PULProtocol.CONTROL_CONFIG, encode())
        }
    }
}
