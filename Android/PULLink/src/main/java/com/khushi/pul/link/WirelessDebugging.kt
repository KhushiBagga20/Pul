package com.khushi.pul.link

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings

/**
 * Keeps Android's Wireless debugging switched on while the app is in use.
 *
 * WHY THIS IS THE FIX FOR "WIRELESS IS HARD"
 *
 * `adb tcpip 5555` is forgotten on every reboot and can only be re-armed
 * over USB. Wireless debugging (Android 11+) keeps its pairing across
 * reboots, but Android switches it off when the phone leaves the network
 * or restarts. An app holding WRITE_SECURE_SETTINGS can simply switch it
 * back on — so opening the app is enough to make the phone reachable again.
 *
 * The permission is granted over adb by PUL Link the first time a link
 * succeeds; until then this reports [canEnable] = false and the user flips
 * the switch once by hand.
 *
 * On a Wi-Fi network the phone has not trusted yet, Android shows its own
 * "Allow wireless debugging on this network?" prompt. That is Android's
 * gate, not ours, and it is shown once per network.
 */
object WirelessDebugging {

    /** Settings.Global.ADB_WIFI_ENABLED, which is @hide in the SDK. */
    private const val ADB_WIFI_ENABLED = "adb_wifi_enabled"

    val isSupported: Boolean get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    fun isEnabled(context: Context): Boolean =
        isSupported && Settings.Global.getInt(context.contentResolver, ADB_WIFI_ENABLED, 0) == 1

    fun canEnable(context: Context): Boolean =
        isSupported && context.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) ==
            PackageManager.PERMISSION_GRANTED

    /** Switch it on if it is off and we are allowed. Returns the resulting state. */
    fun ensureEnabled(context: Context): Boolean {
        if (isEnabled(context)) return true
        if (!canEnable(context)) return false
        return runCatching {
            Settings.Global.putInt(context.contentResolver, ADB_WIFI_ENABLED, 1)
        }.getOrDefault(false) && isEnabled(context)
    }

    fun openDeveloperOptions(activity: Activity) {
        runCatching {
            activity.startActivity(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS))
        }.onFailure {
            activity.startActivity(Intent(Settings.ACTION_SETTINGS))
        }
    }
}
