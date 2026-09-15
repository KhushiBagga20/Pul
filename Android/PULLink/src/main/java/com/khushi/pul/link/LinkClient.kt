package com.khushi.pul.link

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStream
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/**
 * Finds PUL Link on the local network and asks it to start [product].
 *
 * Two searches race, and the first paired Mac to answer wins:
 *
 *  - the address the Mac answered on last time, tried directly — usually
 *    connected before Bonjour has even replied, and
 *  - NsdManager discovery of `_pul-link._tcp`, for a first run, a new
 *    network, or a Mac whose address changed.
 *
 * Every callback on [Listener] arrives on the main thread. Networking is on
 * plain threads, matching PULServer: nothing here is hot enough to need
 * more machinery than that.
 */
class LinkClient(
    context: Context,
    private val product: String,
    private val listener: Listener,
) {
    sealed class Status {
        object Searching : Status()
        data class Pairing(val macName: String) : Status()
        data class Working(val macName: String, val message: String) : Status()
        data class Ready(val macName: String, val message: String) : Status()
        data class Failed(val failure: LinkFailure, val macName: String? = null) : Status()
    }

    interface Listener {
        fun onStatus(status: Status)

        /**
         * The Mac needs this app paired. Call [submit] with the six-digit
         * code, or with null to cancel. [retry] is true after a wrong code.
         */
        fun onPairingCode(macName: String, retry: Boolean, submit: (String?) -> Unit)
    }

    private val appContext = context.applicationContext
    private val store = LinkStore(appContext)
    private val nsd = appContext.getSystemService(NsdManager::class.java)
    private val main = Handler(Looper.getMainLooper())

    /** Bumped by every run and by cancel(); stale work checks it and stops. */
    @Volatile private var generation = 0
    private var discovery: NsdManager.DiscoveryListener? = null

    /** An unpaired Mac seen while looking for a paired one. */
    @Volatile private var unpairedCandidate: Pair<String, Int>? = null

    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    var status: Status = Status.Searching
        private set

    // MARK: - Public

    /** Ask the Mac to start [product]. Switches Wireless debugging on first. */
    fun wake() = run(LinkProtocol.ACTION_WAKE)

    /** Ask the Mac to stop [product]. */
    fun stop() = run(LinkProtocol.ACTION_STOP)

    fun cancel() {
        generation++
        stopDiscovery()
        main.removeCallbacksAndMessages(null)
    }

    // MARK: - Run

    private fun run(action: String) {
        cancel()
        val gen = generation
        val claim = AtomicBoolean(false)
        unpairedCandidate = null

        if (action == LinkProtocol.ACTION_WAKE) WirelessDebugging.ensureEnabled(appContext)

        post(gen, Status.Searching)

        // Fast path: every paired Mac's last-known address, in parallel.
        for (mac in store.macs()) {
            val host = mac.host ?: continue
            if (mac.port <= 0) continue
            thread(name = "pul-link-direct") { session(gen, claim, action, host, mac.port) }
        }

        startDiscovery(gen, claim, action)

        main.postDelayed({
            if (gen != generation || claim.get()) return@postDelayed
            val candidate = unpairedCandidate
            if (candidate != null) {
                // Only an unpaired Mac answered: pair with it rather than fail.
                thread(name = "pul-link-pair") {
                    session(gen, claim, action, candidate.first, candidate.second, allowUnpaired = true)
                    if (!claim.get()) post(gen, Status.Failed(LinkFailure.notFound))
                }
            } else {
                stopDiscovery()
                post(gen, Status.Failed(LinkFailure.notFound))
            }
        }, SEARCH_TIMEOUT_MS)
    }

    // MARK: - Discovery

    private fun startDiscovery(gen: Int, claim: AtomicBoolean, action: String) {
        val discoveryListener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceLost(serviceInfo: NsdServiceInfo) {}

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                main.post {
                    if (gen != generation || claim.get()) return@post
                    resolveQueue.addLast(serviceInfo)
                    resolveNext(gen, claim, action)
                }
            }
        }
        discovery = discoveryListener
        runCatching {
            nsd.discoverServices(LinkProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener)
        }
    }

    /** Main thread only. Cleared synchronously: cancel() drops pending posts. */
    private fun stopDiscovery() {
        resolveQueue.clear()
        resolving = false
        val current = discovery ?: return
        discovery = null
        runCatching { nsd.stopServiceDiscovery(current) }
    }

    /**
     * Resolve one service at a time: before API 34, NsdManager rejects a
     * second concurrent resolve with FAILURE_ALREADY_ACTIVE.
     */
    @Suppress("DEPRECATION")
    private fun resolveNext(gen: Int, claim: AtomicBoolean, action: String) {
        if (resolving) return
        val next = resolveQueue.removeFirstOrNull() ?: return
        resolving = true

        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                main.post {
                    resolving = false
                    if (gen == generation) resolveNext(gen, claim, action)
                }
            }

            override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                val address = if (Build.VERSION.SDK_INT >= 34) {
                    serviceInfo.hostAddresses.firstOrNull { it is Inet4Address }
                        ?: serviceInfo.hostAddresses.firstOrNull()
                } else {
                    serviceInfo.host
                }
                val port = serviceInfo.port
                main.post {
                    resolving = false
                    if (gen != generation) return@post
                    if (address != null && !claim.get()) {
                        val host = address.hostAddress ?: return@post
                        thread(name = "pul-link-nsd") { session(gen, claim, action, host, port) }
                    }
                    resolveNext(gen, claim, action)
                }
            }
        })
    }

    // MARK: - Session

    private fun session(
        gen: Int, claim: AtomicBoolean, action: String,
        host: String, port: Int, allowUnpaired: Boolean = false,
    ) {
        var macName: String? = null
        try {
            Socket().use { socket ->
                socket.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
                socket.tcpNoDelay = true
                socket.soTimeout = READ_TIMEOUT_MS

                val reader = BufferedReader(InputStreamReader(socket.getInputStream(), Charsets.UTF_8))
                val out = socket.getOutputStream()

                val hello = reader.readLine()?.let(::JSONObject) ?: return
                if (hello.optString("t") != "hello") return
                val macId = hello.optString("id")
                val nonce = hello.optString("nonce")
                val name = hello.optString("name", "your Mac")
                macName = name
                if (macId.isEmpty() || nonce.isEmpty()) return

                var secret = store.mac(macId)?.secret

                // Prefer a Mac we already trust. An unpaired one is kept as a
                // fallback, unless it is the only kind of Mac we know about.
                if (secret == null && !allowUnpaired && store.macs().isNotEmpty()) {
                    unpairedCandidate = host to port
                    return
                }

                if (gen != generation || !claim.compareAndSet(false, true)) return
                main.post { stopDiscovery() }

                if (secret == null) {
                    secret = pair(gen, socket, reader, out, macId, name) ?: return
                }
                store.rememberEndpoint(macId, name, host, port)

                sendLine(out, JSONObject()
                    .put("t", "cmd")
                    .put("action", action)
                    .put("product", product)
                    .put("device", store.deviceId)
                    .put("ips", JSONArray(localIPv4Addresses()))
                    .put("proof", LinkProtocol.proof(secret, action, nonce, product, store.deviceId)))

                post(gen, Status.Working(name,
                    if (action == LinkProtocol.ACTION_WAKE) "Asking $name to start…" else "Stopping…"))

                // adb resolution alone can take ~15 s on the Mac.
                socket.soTimeout = COMMAND_TIMEOUT_MS
                while (gen == generation) {
                    val reply = reader.readLine()?.let(::JSONObject)
                        ?: throw java.io.IOException("the Mac closed the connection")
                    when (reply.optString("t")) {
                        "status" -> post(gen, Status.Working(name, reply.optString("message")))
                        "ready" -> {
                            post(gen, Status.Ready(name, reply.optString("message")))
                            sendLine(out, JSONObject().put("t", "bye"))
                            return
                        }
                        "error" -> {
                            val failure = LinkFailure(reply.optString("error"), reply.optString("message"))
                            if (failure.needsPairing) store.forget(macId)
                            post(gen, Status.Failed(failure, name))
                            return
                        }
                    }
                }
            }
        } catch (e: Exception) {
            // A failed direct attempt or a stale NSD record is normal while
            // searching. Only a session that claimed the run reports it.
            if (claim.get() && macName != null) {
                post(gen, Status.Failed(LinkFailure.network(e.message), macName))
            }
        }
    }

    /** Returns the new secret, or null if pairing was cancelled or failed. */
    private fun pair(
        gen: Int, socket: Socket, reader: BufferedReader, out: OutputStream,
        macId: String, macName: String,
    ): ByteArray? {
        var retry = false
        while (gen == generation) {
            post(gen, Status.Pairing(macName))

            val answer = SynchronousQueue<String>()
            main.post {
                if (gen != generation) return@post
                listener.onPairingCode(macName, retry) { code -> thread { answer.offer(code ?: "") } }
            }
            val code = answer.poll(PAIRING_TIMEOUT_S, TimeUnit.SECONDS)
            if (code.isNullOrEmpty()) {
                post(gen, Status.Failed(LinkFailure.cancelled, macName))
                return null
            }

            sendLine(out, JSONObject()
                .put("t", "pair")
                .put("code", code.trim())
                .put("device", store.deviceId)
                .put("name", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
                .put("app", product))

            socket.soTimeout = READ_TIMEOUT_MS
            val reply = reader.readLine()?.let(::JSONObject)
                ?: throw java.io.IOException("the Mac closed the connection")
            when (reply.optString("t")) {
                "paired" -> {
                    val secret = Base64.decode(reply.optString("secret"), Base64.NO_WRAP)
                    store.savePairing(macId, macName, secret)
                    return secret
                }
                "error" -> {
                    val failure = LinkFailure(reply.optString("error"), reply.optString("message"))
                    if (failure.code != "bad_code") {
                        post(gen, Status.Failed(failure, macName))
                        return null
                    }
                    retry = true
                }
                else -> return null
            }
        }
        return null
    }

    // MARK: - Helpers

    private fun sendLine(out: OutputStream, message: JSONObject) {
        out.write((message.toString() + "\n").toByteArray(Charsets.UTF_8))
        out.flush()
    }

    private fun post(gen: Int, newStatus: Status) {
        main.post {
            if (gen != generation) return@post
            status = newStatus
            listener.onStatus(newStatus)
        }
    }

    private fun localIPv4Addresses(): List<String> = runCatching {
        NetworkInterface.getNetworkInterfaces().toList()
            .filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filterIsInstance<Inet4Address>()
            .filter { it.isSiteLocalAddress }
            .mapNotNull { it.hostAddress }
    }.getOrDefault(emptyList())

    private companion object {
        const val SEARCH_TIMEOUT_MS = 8_000L
        const val CONNECT_TIMEOUT_MS = 2_500
        const val READ_TIMEOUT_MS = 15_000
        const val COMMAND_TIMEOUT_MS = 60_000
        const val PAIRING_TIMEOUT_S = 170L
    }
}
