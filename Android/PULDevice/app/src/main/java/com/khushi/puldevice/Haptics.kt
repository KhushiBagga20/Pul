package com.khushi.puldevice

import android.content.Context
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * Mac → phone vibration.
 *
 * Android's vibrator API changed twice in ways that matter here, so this
 * wraps all three shapes: VibratorManager (S+), VibrationEffect with
 * amplitude control (O+), and the deprecated duration-only call before
 * that. Amplitude is silently ignored on hardware that cannot vary it,
 * which is why `hasAmplitudeControl` is not part of the capability bit —
 * the device can still buzz.
 */
class Haptics(context: Context) {

    private val vibrator: Vibrator? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val manager = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
        manager?.defaultVibrator
    } else {
        @Suppress("DEPRECATION")
        context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
    }

    fun capabilities(): Int =
        if (vibrator?.hasVibrator() == true) PULProtocol.CAP_HAPTICS else 0

    fun vibrate(durationMs: Int, amplitude: Int) {
        val v = vibrator ?: return
        if (!v.hasVibrator()) return

        val duration = durationMs.coerceIn(1, 5000).toLong()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val level = amplitude.coerceIn(1, 255)
            v.vibrate(VibrationEffect.createOneShot(duration, level))
        } else {
            @Suppress("DEPRECATION")
            v.vibrate(duration)
        }
    }
}
