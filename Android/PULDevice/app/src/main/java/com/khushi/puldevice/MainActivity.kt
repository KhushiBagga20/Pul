package com.khushi.puldevice

import android.app.Activity
import android.graphics.Color
import android.os.Bundle
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import com.khushi.pul.link.LinkClient
import com.khushi.pul.link.LinkDialogs
import com.khushi.pul.link.LinkProtocol

/**
 * The phone-side app: a status header, a trackpad, a click bar, and a
 * legend of the gestures.
 *
 * Views are built in code rather than XML or Compose. This screen is under
 * the user's hand while they work and must not drop a frame or add a
 * millisecond of input latency; a layout this simple gains nothing from a
 * UI framework, and the project has no third-party dependencies anywhere
 * else either.
 *
 * The screen is held awake while the app is up — a trackpad that sleeps
 * under your hand is not a trackpad. Because the display must be on for
 * the app to be usable at all, Doze never enters the picture.
 *
 * Opening the app also asks PUL Link on the Mac to arm the forward and open
 * PUL Device there, so neither a terminal nor a Connect click is needed.
 */
class MainActivity : Activity(), LinkClient.Listener {

    private companion object { const val REQ_CAMERA = 1001 }

    private lateinit var header: StatusHeaderView
    private lateinit var trackpad: TrackpadView
    private lateinit var clickBar: ClickBarView

    private lateinit var settings: Settings
    private lateinit var settingsPanel: SettingsPanel

    private lateinit var sensors: SensorStreamer
    private lateinit var haptics: Haptics
    private lateinit var camera: CameraStreamer
    private var server: PULServer? = null
    private lateinit var link: LinkClient

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        settings = Settings(this)
        sensors = SensorStreamer(this)
        haptics = Haptics(this)
        camera = CameraStreamer(this)

        val pad = PULTheme.dp(this, 16f).toInt()

        header = StatusHeaderView(this)

        trackpad = TrackpadView(this).apply {
            onLocalClick = { haptics.vibrate(12, 120) }
        }

        clickBar = ClickBarView(this).apply {
            onPress = { haptics.vibrate(12, 120) }
        }

        val hints = GestureHintView(this)

        settingsPanel = SettingsPanel(this, settings) {
            // Live, not on a Done button: pointer speed can only be judged
            // by moving the pointer while changing it.
            settings.send(trackpad.writer)
        }.apply { visibility = View.GONE }

        header.setOnClickListener {
            val showing = settingsPanel.visibility == View.VISIBLE
            settingsPanel.visibility = if (showing) View.GONE else View.VISIBLE
            hints.visibility = if (showing) View.VISIBLE else View.GONE
            header.actionLabel = if (showing) "Settings" else "Done"
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(PULTheme.background)
            setPadding(pad, pad, pad, pad)

            addView(header, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                PULTheme.dp(this@MainActivity, 46f).toInt()))

            // The pad takes every pixel left over: weight 1 against the
            // fixed-height rows, so it grows on a tablet and survives a
            // rotation without a second layout pass.
            addView(trackpad, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f).apply {
                bottomMargin = pad / 2
            })

            addView(clickBar, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                PULTheme.dp(this@MainActivity, 58f).toInt()))

            addView(settingsPanel, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = pad
            })

            addView(hints, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = pad
            })
        }

        setContentView(root)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        startServer()
        link = LinkClient(this, LinkProtocol.PRODUCT_DEVICE, this)
    }

    // MARK: - PUL Link

    override fun onStart() {
        super.onStart()
        // The listener is already up (onCreate), so the Mac's first connect
        // attempt after the wake finds it. Skip while a Mac is attached.
        if (server?.writer == null) link.wake()
    }

    override fun onStatus(status: LinkClient.Status) {
        // Once the Mac has connected, the header belongs to the session.
        if (server?.writer != null) return
        header.subtitle = when (status) {
            is LinkClient.Status.Searching -> "Finding your Mac…"
            is LinkClient.Status.Pairing -> "Pairing with ${status.macName}…"
            is LinkClient.Status.Working -> "Starting on ${status.macName}…"
            is LinkClient.Status.Ready -> "Connecting to ${status.macName}…"
            is LinkClient.Status.Failed -> when (status.failure.code) {
                // PUL Device still works without PUL Link (manual adb
                // forward), so not finding it is not worth a dialog.
                "not_found", "cancelled" -> "Waiting for your Mac"
                else -> {
                    LinkDialogs.failure(this, status.failure) { link.wake() }
                    "Waiting for your Mac"
                }
            }
        }
    }

    override fun onPairingCode(macName: String, retry: Boolean, submit: (String?) -> Unit) {
        LinkDialogs.pairingCode(this, macName, retry, submit)
    }

    private fun startServer() {
        val capabilities = PULProtocol.CAP_TRACKPAD or
                PULProtocol.CAP_VOLUME_KEYS or
                sensors.capabilities() or
                haptics.capabilities() or
                camera.capabilities()

        server = PULServer(
            capabilities = capabilities,
            onClientConnected = { writer ->
                sensors.writer = writer
                sensors.start()
                runOnUiThread {
                    trackpad.writer = writer
                    clickBar.writer = writer
                    header.state = StatusHeaderView.State.CONNECTED
                    header.subtitle = "Connected to your Mac"
                    trackpad.invalidate()
                }
                // The Mac starts from its own defaults, so the phone's
                // stored preferences must be pushed on every connect.
                settings.send(writer)
                haptics.vibrate(30, 160)
            },
            onClientDisconnected = {
                camera.stop()
                camera.writer = null
                sensors.stop()
                sensors.writer = null
                runOnUiThread {
                    trackpad.writer = null
                    clickBar.writer = null
                    header.state = StatusHeaderView.State.WAITING
                    header.subtitle = "Waiting for your Mac"
                    trackpad.invalidate()
                }
            },
            onHaptic = { duration, amplitude -> haptics.vibrate(duration, amplitude) },
            onCamera = { start ->
                if (start) {
                    // Ask on demand rather than at launch: a camera prompt
                    // on first run, before the user has asked for video,
                    // reads as an app overreaching.
                    if (!hasCameraPermission()) {
                        runOnUiThread { requestPermissions(
                            arrayOf(android.Manifest.permission.CAMERA), REQ_CAMERA) }
                    } else {
                        camera.writer = server?.writer
                        camera.start()
                    }
                } else {
                    camera.stop()
                }
            },
        ).also { it.start() }
    }

    // MARK: - Camera permission

    private fun hasCameraPermission(): Boolean =
        checkSelfPermission(android.Manifest.permission.CAMERA) ==
            android.content.pm.PackageManager.PERMISSION_GRANTED

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, results: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, results)
        if (requestCode != REQ_CAMERA) return
        if (results.firstOrNull() == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            camera.writer = server?.writer
            camera.start()
        }
    }

    // MARK: - Physical controls

    /**
     * Volume keys become Mac controls while this screen is up: the press is
     * forwarded and consumed, so the phone's own volume does not move and no
     * volume overlay appears.
     *
     * `repeatCount == 0` filters auto-repeat. Android repeats a held key
     * ~20x/second; forwarding those would send one press racing the Mac's
     * volume to the top.
     */
    private fun pulKey(keyCode: Int): Int? = when (keyCode) {
        KeyEvent.KEYCODE_VOLUME_UP -> PULProtocol.KEY_VOLUME_UP
        KeyEvent.KEYCODE_VOLUME_DOWN -> PULProtocol.KEY_VOLUME_DOWN
        else -> null
    }

    private fun sendKey(key: Int, down: Boolean) {
        val w = trackpad.writer ?: return
        val body = byteArrayOf(
            ((key shr 8) and 0xFF).toByte(), (key and 0xFF).toByte(),
            if (down) 1 else 0,
        )
        runCatching { w.send(PULProtocol.CHANNEL_INPUT, PULProtocol.INPUT_KEY, body) }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        val key = pulKey(keyCode) ?: return super.onKeyDown(keyCode, event)
        if (event?.repeatCount == 0) sendKey(key, true)
        return true
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent?): Boolean {
        val key = pulKey(keyCode) ?: return super.onKeyUp(keyCode, event)
        sendKey(key, false)
        return true
    }

    // MARK: - Foreground state

    private fun sendInputState(active: Boolean) {
        val w = trackpad.writer ?: return
        runCatching {
            w.send(PULProtocol.CHANNEL_CONTROL, PULProtocol.CONTROL_INPUT_STATE,
                   byteArrayOf(if (active) 1 else 0))
        }
    }

    override fun onResume() {
        super.onResume()
        sendInputState(true)
    }

    override fun onPause() {
        super.onPause()
        // Android delivers touch and keys only to the foreground app, so the
        // Mac must be told the trackpad has gone deaf — otherwise it looks
        // connected and simply stops responding. Release anything held on
        // the way out, or the Mac is left with a stuck button.
        trackpad.releaseHeldButtons()
        clickBar.releaseAll()
        sendInputState(false)
    }

    override fun onDestroy() {
        super.onDestroy()
        link.cancel()
        camera.stop()
        sensors.stop()
        server?.stop()
        server = null
    }
}
