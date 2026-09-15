package com.khushi.pul.link

import android.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * The PUL Link wire format — one JSON object per line.
 *
 * Mac counterpart, with the full session description:
 * PULLink/Protocol/LinkProtocol.swift. Change both or neither.
 */
object LinkProtocol {
    const val VERSION = 1
    const val SERVICE_TYPE = "_pul-link._tcp"

    const val PRODUCT_PUL = "pul"
    const val PRODUCT_DEVICE = "device"

    const val ACTION_WAKE = "wake"
    const val ACTION_STOP = "stop"

    /** HMAC-SHA256(secret, "action|nonce|product|device"), base64. */
    fun proof(secret: ByteArray, action: String, nonce: String, product: String, device: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        val digest = mac.doFinal("$action|$nonce|$product|$device".toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(digest, Base64.NO_WRAP)
    }
}

/**
 * A failure the user can act on. [code] matches the Mac's LinkError codes,
 * plus a few that only the phone can produce.
 */
data class LinkFailure(val code: String, val message: String) {

    /** True when turning on Wireless debugging is the likely fix. */
    val needsWirelessDebugging: Boolean get() = code == "adb_unreachable"

    /** True when pairing again is the fix. */
    val needsPairing: Boolean get() = code == "unpaired" || code == "bad_proof"

    companion object {
        val notFound = LinkFailure(
            "not_found",
            "Couldn't find your Mac. Make sure PUL Link is running on it and both are on the same Wi-Fi.")
        val cancelled = LinkFailure("cancelled", "Pairing cancelled.")
        fun network(detail: String?) = LinkFailure(
            "network", "Lost the connection to your Mac${detail?.let { ": $it" } ?: "."}")
    }
}
