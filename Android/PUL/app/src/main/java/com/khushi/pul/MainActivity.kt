package com.khushi.pul

import android.app.Activity
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import com.khushi.pul.link.LinkClient
import com.khushi.pul.link.LinkDialogs
import com.khushi.pul.link.LinkProtocol
import com.khushi.pul.link.WirelessDebugging

/**
 * PUL on the phone: open it, and your Mac starts mirroring.
 *
 * The whole screen is one status and at most two buttons. Opening the app
 * (or bringing it back to the foreground) is the action; everything else is
 * feedback about how far that got, or the one thing that would unstick it.
 *
 * Mirroring does not depend on this app staying open — scrcpy-server runs
 * under adb on the phone, and the session ends when PUL is closed on the
 * Mac or Stop is pressed here.
 */
class MainActivity : Activity(), LinkClient.Listener {

    private lateinit var link: LinkClient

    private lateinit var dot: View
    private lateinit var title: TextView
    private lateinit var detail: TextView
    private lateinit var primary: Button
    private lateinit var secondary: Button
    private lateinit var footer: TextView

    /** Set while a Stop is in flight, so its "ready" is not read as mirroring. */
    private var stopping = false

    private var primaryAction: () -> Unit = {}
    private var secondaryAction: () -> Unit = {}

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        link = LinkClient(this, LinkProtocol.PRODUCT_PUL, this)
        setContentView(buildLayout())
    }

    override fun onStart() {
        super.onStart()
        // Opening the app is the request. A session already running on the
        // Mac is left untouched by a repeat wake, so this is always safe.
        wake()
    }

    override fun onResume() {
        super.onResume()
        // The user may be coming back from Developer options.
        updateFooter()
    }

    override fun onDestroy() {
        super.onDestroy()
        link.cancel()
    }

    private fun wake() {
        stopping = false
        link.wake()
    }

    private fun stop() {
        stopping = true
        link.stop()
    }

    // MARK: - LinkClient.Listener

    override fun onStatus(status: LinkClient.Status) {
        when (status) {
            is LinkClient.Status.Searching -> show(
                PULTheme.idle, "Finding your Mac…",
                "Looking for PUL Link on this Wi-Fi network.")

            is LinkClient.Status.Pairing -> show(
                PULTheme.accent, "Pair with ${status.macName}",
                "Enter the code shown on your Mac.")

            is LinkClient.Status.Working -> show(
                PULTheme.warning, status.message,
                status.macName,
                secondary = "Cancel" to { link.cancel(); showIdle() })

            is LinkClient.Status.Ready -> if (stopping) show(
                PULTheme.idle, "Mirroring stopped",
                "Open PUL again, or tap below, to start mirroring.",
                primary = "Start mirroring" to { wake() })
            else show(
                PULTheme.connected, "Mirroring to ${status.macName}",
                "You can leave this app — mirroring keeps going. Close PUL on the Mac, or press Stop, to end it.",
                primary = "Stop mirroring" to { stop() },
                secondary = "Reconnect" to { wake() })

            is LinkClient.Status.Failed -> {
                val failure = status.failure
                when {
                    failure.needsWirelessDebugging && !WirelessDebugging.canEnable(this) -> show(
                        PULTheme.error, "Turn on Wireless debugging",
                        failure.message + "\n\nYou only need to do this once — after that PUL switches it on by itself.",
                        primary = "Open Developer options" to { WirelessDebugging.openDeveloperOptions(this) },
                        secondary = "Try again" to { wake() })

                    failure.code == "cancelled" -> show(
                        PULTheme.idle, "Not paired",
                        "PUL needs to be paired with your Mac once.",
                        primary = "Pair" to { wake() })

                    else -> show(
                        PULTheme.error, "Couldn't start mirroring",
                        failure.message,
                        primary = "Try again" to { wake() })
                }
            }
        }
        updateFooter()
    }

    override fun onPairingCode(macName: String, retry: Boolean, submit: (String?) -> Unit) {
        LinkDialogs.pairingCode(this, macName, retry, submit)
    }

    // MARK: - Rendering

    private fun showIdle() = show(PULTheme.idle, "Ready", "Open PUL again, or tap below, to start mirroring.",
        primary = "Start mirroring" to { wake() })

    private fun show(
        color: Int, heading: String, body: String,
        primary: Pair<String, () -> Unit>? = null,
        secondary: Pair<String, () -> Unit>? = null,
    ) {
        (dot.background as GradientDrawable).setColor(color)
        title.text = heading
        detail.text = body

        this.primary.visibility = if (primary != null) View.VISIBLE else View.GONE
        primary?.let { (label, action) -> this.primary.text = label; primaryAction = action }

        this.secondary.visibility = if (secondary != null) View.VISIBLE else View.GONE
        secondary?.let { (label, action) -> this.secondary.text = label; secondaryAction = action }
    }

    private fun updateFooter() {
        footer.text = when {
            !WirelessDebugging.isSupported ->
                "Wireless debugging needs Android 11. Use adb tcpip over USB instead."
            WirelessDebugging.isEnabled(this) && WirelessDebugging.canEnable(this) ->
                "Wireless debugging on · kept on automatically"
            WirelessDebugging.isEnabled(this) ->
                "Wireless debugging on"
            else ->
                "Wireless debugging off"
        }
    }

    private fun buildLayout(): View {
        val dp = { v: Float -> PULTheme.dp(this, v).toInt() }

        val wordmark = TextView(this).apply {
            text = "PUL"
            setTextColor(PULTheme.textPrimary)
            textSize = 30f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            letterSpacing = 0.08f
        }
        val tagline = TextView(this).apply {
            text = "See it. Control it. Interact with it."
            setTextColor(PULTheme.textFaint)
            textSize = 13f
        }

        dot = View(this).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(PULTheme.idle)
            }
        }
        title = TextView(this).apply {
            setTextColor(PULTheme.textPrimary)
            textSize = 22f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        detail = TextView(this).apply {
            setTextColor(PULTheme.textSecondary)
            textSize = 15f
            setLineSpacing(0f, 1.2f)
        }

        primary = button(filled = true).apply { setOnClickListener { primaryAction() } }
        secondary = button(filled = false).apply { setOnClickListener { secondaryAction() } }

        footer = TextView(this).apply {
            setTextColor(PULTheme.textFaint)
            textSize = 12f
            gravity = Gravity.CENTER
        }

        val statusRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(dot, LinearLayout.LayoutParams(dp(10f), dp(10f)).apply { rightMargin = dp(12f) })
            addView(title, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        }

        return LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(PULTheme.background)
            setPadding(dp(28f), dp(64f), dp(28f), dp(28f))
            fitsSystemWindows = true

            addView(wordmark)
            addView(tagline, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(2f) })

            addView(View(this@MainActivity), LinearLayout.LayoutParams(-1, 0, 1f))

            addView(statusRow)
            addView(detail, LinearLayout.LayoutParams(-1, -2).apply {
                topMargin = dp(10f); leftMargin = dp(22f)
            })

            addView(View(this@MainActivity), LinearLayout.LayoutParams(-1, 0, 1f))

            addView(primary, LinearLayout.LayoutParams(-1, dp(54f)))
            addView(secondary, LinearLayout.LayoutParams(-1, dp(48f)).apply { topMargin = dp(8f) })
            addView(footer, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(20f) })
        }.also {
            show(PULTheme.idle, "Finding your Mac…", "")
        }
    }

    private fun button(filled: Boolean) = Button(this).apply {
        isAllCaps = false
        textSize = 16f
        stateListAnimator = null
        setTextColor(if (filled) Color.BLACK else PULTheme.textPrimary)
        background = GradientDrawable().apply {
            cornerRadius = PULTheme.dp(this@MainActivity, 14f)
            setColor(if (filled) PULTheme.textPrimary else PULTheme.surface)
        }
    }
}
