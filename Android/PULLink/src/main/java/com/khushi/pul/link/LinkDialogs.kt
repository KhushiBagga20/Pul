package com.khushi.pul.link

import android.app.Activity
import android.app.AlertDialog
import android.text.InputFilter
import android.text.InputType
import android.view.Gravity
import android.view.WindowManager
import android.widget.EditText
import android.widget.FrameLayout

/**
 * The two dialogs both phone apps need. Plain framework AlertDialogs in the
 * device's dark Material theme — no layout files, no androidx.
 */
object LinkDialogs {

    /** Ask for the six-digit code PUL Link shows on the Mac. */
    fun pairingCode(activity: Activity, macName: String, retry: Boolean, submit: (String?) -> Unit) {
        if (activity.isFinishing || activity.isDestroyed) {
            submit(null)
            return
        }

        val density = activity.resources.displayMetrics.density
        val input = EditText(activity).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            filters = arrayOf(InputFilter.LengthFilter(6))
            gravity = Gravity.CENTER
            textSize = 28f
            letterSpacing = 0.3f
            hint = "000000"
        }
        val container = FrameLayout(activity).apply {
            val pad = (24 * density).toInt()
            setPadding(pad, (8 * density).toInt(), pad, 0)
            addView(input)
        }

        val message = buildString {
            if (retry) append("That code didn't match. ")
            append("On your Mac, open PUL Link in the menu bar and choose “Pair a Phone…”, then enter the code it shows.")
        }

        var answered = false
        val dialog = AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle("Pair with $macName")
            .setMessage(message)
            .setView(container)
            .setPositiveButton("Pair") { _, _ ->
                answered = true
                submit(input.text.toString())
            }
            .setNegativeButton("Cancel") { _, _ ->
                answered = true
                submit(null)
            }
            .setOnDismissListener { if (!answered) submit(null) }
            .create()

        dialog.window?.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE)
        dialog.show()
        input.requestFocus()
    }

    /**
     * Explain a failure, offering the action that fixes it: Developer
     * options when Wireless debugging is off, otherwise Retry.
     */
    fun failure(activity: Activity, failure: LinkFailure, onRetry: () -> Unit) {
        if (activity.isFinishing || activity.isDestroyed) return

        val builder = AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle("Couldn't start on your Mac")
            .setMessage(failure.message)
            .setNegativeButton("Close", null)

        if (failure.needsWirelessDebugging && !WirelessDebugging.canEnable(activity)) {
            builder.setMessage(failure.message +
                "\n\nAfter the first successful connection this app turns Wireless debugging on by itself.")
            builder.setPositiveButton("Developer options") { _, _ ->
                WirelessDebugging.openDeveloperOptions(activity)
            }
            builder.setNeutralButton("Retry") { _, _ -> onRetry() }
        } else {
            builder.setPositiveButton("Retry") { _, _ -> onRetry() }
        }

        builder.show()
    }
}
