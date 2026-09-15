package com.khushi.pul.link

import android.content.Context
import android.util.Base64
import org.json.JSONObject
import java.util.UUID

/**
 * Which Macs this app is paired with, and where each was last seen.
 *
 * Per app, not per phone: PUL and PUL Device are separate packages with
 * separate storage, so each pairs once. The Mac accepts both on one code.
 */
class LinkStore(context: Context) {

    data class PairedMac(
        val id: String,
        val name: String,
        val secret: ByteArray,
        val host: String?,
        val port: Int,
    )

    private val prefs = context.getSharedPreferences("pul_link", Context.MODE_PRIVATE)

    /** Random per-install identity the Mac keys its secret by. */
    val deviceId: String
        get() = prefs.getString("device_id", null) ?: UUID.randomUUID().toString().also {
            prefs.edit().putString("device_id", it).apply()
        }

    @Synchronized
    fun macs(): List<PairedMac> {
        val root = JSONObject(prefs.getString("macs", "{}") ?: "{}")
        return root.keys().asSequence().mapNotNull { id ->
            val entry = root.optJSONObject(id) ?: return@mapNotNull null
            val secret = runCatching { Base64.decode(entry.optString("secret"), Base64.NO_WRAP) }
                .getOrNull() ?: return@mapNotNull null
            PairedMac(
                id = id,
                name = entry.optString("name", "Mac"),
                secret = secret,
                host = entry.optString("host").ifEmpty { null },
                port = entry.optInt("port", 0),
            )
        }.toList()
    }

    fun mac(id: String): PairedMac? = macs().firstOrNull { it.id == id }

    @Synchronized
    fun savePairing(id: String, name: String, secret: ByteArray) = edit { root ->
        val entry = root.optJSONObject(id) ?: JSONObject()
        entry.put("name", name)
        entry.put("secret", Base64.encodeToString(secret, Base64.NO_WRAP))
        root.put(id, entry)
    }

    /** Remember where a paired Mac answered, for a fast reconnect next time. */
    @Synchronized
    fun rememberEndpoint(id: String, name: String, host: String, port: Int) = edit { root ->
        val entry = root.optJSONObject(id) ?: return@edit
        entry.put("name", name)
        entry.put("host", host)
        entry.put("port", port)
    }

    @Synchronized
    fun forget(id: String) = edit { it.remove(id) }

    private fun edit(block: (JSONObject) -> Unit) {
        val root = JSONObject(prefs.getString("macs", "{}") ?: "{}")
        block(root)
        prefs.edit().putString("macs", root.toString()).apply()
    }
}
