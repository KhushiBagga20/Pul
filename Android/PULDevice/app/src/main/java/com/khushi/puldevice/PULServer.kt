package com.khushi.puldevice

import android.os.Build
import android.util.Log
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import kotlin.concurrent.thread

/**
 * Listens for the Mac and owns one session at a time.
 *
 * WHY A LOOPBACK TCP SOCKET AND NOT A LOCAL ABSTRACT ONE
 *
 * The obvious choice was `LocalServerSocket` + `adb forward localabstract:`,
 * which is exactly what scrcpy uses. MEASURED: it does not work for an
 * installed app. The socket binds and listens correctly — it is visible in
 * /proc/net/unix with SO_ACCEPTCON set — but adbd never manages to connect
 * to it, so accept() blocks forever and the Mac sees a TCP connection that
 * opens and then goes silent.
 *
 * The reason is SELinux domains. scrcpy's server is not an app: it is
 * started via app_process and runs as the *shell* uid, so its abstract
 * socket lives in a domain adbd is permitted to connect to. An app
 * installed from an APK runs as untrusted_app and does not get that.
 * PUL Device must be a real app — it needs a touch surface, sensors and a
 * vibrator — so it cannot borrow scrcpy's trick.
 *
 * A TCP socket bound to loopback is reachable by adbd, and keeps every
 * property that mattered:
 *
 *   - Bound to 127.0.0.1 explicitly, so it is NOT reachable from the LAN.
 *   - adb's existing authentication and pairing are inherited wholesale.
 *   - USB and Wi-Fi remain the same code path — adb hides the difference.
 *
 * The cost is the INTERNET permission, which Android requires to open any
 * socket at all, even a loopback one. Direct Wi-Fi with PUL's own pairing
 * is future work, and is why the Mac talks to a `PULTransport` interface
 * rather than to a socket.
 */
class PULServer(
    private val capabilities: Int,
    private val onClientConnected: (PULFrameWriter) -> Unit,
    private val onClientDisconnected: () -> Unit,
    private val onHaptic: (durationMs: Int, amplitude: Int) -> Unit,
    private val onCamera: (start: Boolean) -> Unit = {},
) {
    companion object {
        /** Must match ADBLoopbackTransport.defaultPort on the Mac. */
        const val PORT = 2740
        private const val TAG = "PULServer"
    }

    @Volatile private var running = false
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null

    /** Non-null only while a client is connected. */
    @Volatile var writer: PULFrameWriter? = null
        private set

    fun start() {
        if (running) return
        running = true

        acceptThread = thread(name = "pul-accept") {
            try {
                // MEASURED: InetAddress.getLoopbackAddress() returns the
                // IPv6 loopback (::1) on this device, so the socket bound to
                // [::1]:2740 only — and `adb forward tcp:` connects over
                // IPv4. The Mac saw a TCP connection that opened and then
                // went silent. Bind 127.0.0.1 explicitly.
                //
                // Loopback-only is deliberate: the wildcard address would
                // expose pointer injection to the whole network.
                //
                // Built unbound so reuseAddress can be set BEFORE bind —
                // on the constructor form the socket is already bound and
                // setting it afterwards is silently a no-op, which strands
                // the port for a minute after a restart.
                val server = ServerSocket()
                server.reuseAddress = true
                server.bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), PORT), 1)
                serverSocket = server
                Log.i(TAG, "listening on 127.0.0.1:$PORT")

                while (running) {
                    // One session at a time. A second client would fight the
                    // first for the cursor, so it simply waits here.
                    val client = server.accept()
                    handleClient(client)
                }
            } catch (e: Exception) {
                if (running) Log.e(TAG, "accept loop ended: ${e.message}")
            }
        }
    }

    fun stop() {
        running = false
        try { serverSocket?.close() } catch (_: Exception) {}
        serverSocket = null
        acceptThread = null
        writer = null
    }

    private fun handleClient(client: Socket) {
        Log.i(TAG, "client connected")

        try {
            // Interactive input: Nagle would coalesce pointer deltas into
            // bursts and add exactly the latency this product exists to avoid.
            client.tcpNoDelay = true

            val out = DataOutputStream(BufferedOutputStream(client.outputStream))
            val input = DataInputStream(client.inputStream)
            val w = PULFrameWriter(out)
            writer = w

            sendHello(w)
            onClientConnected(w)

            // Read until the Mac goes away. This thread is the session's
            // lifetime; everything else writes through `writer`.
            val reader = PULFrameReader(input)
            while (running) {
                val frame = reader.read() ?: break
                val (channel, type, payload) = frame
                dispatch(w, channel, type, payload)
            }
        } catch (e: Exception) {
            Log.w(TAG, "session ended: ${e.message}")
        } finally {
            writer?.close()
            writer = null
            try { client.close() } catch (_: Exception) {}
            onClientDisconnected()
            Log.i(TAG, "client disconnected")
        }
    }

    /**
     * HELLO is the first thing on the wire. Until the Mac sees it, it holds
     * the session in "handshaking" and injects nothing — so a half-open
     * socket can never move the user's cursor.
     *
     *     [version u16][capabilities u32][nameLength u8][name UTF-8]
     */
    private fun sendHello(w: PULFrameWriter) {
        val name = "${Build.MANUFACTURER} ${Build.MODEL}".trim()
        val nameBytes = name.toByteArray(Charsets.UTF_8).let {
            if (it.size > 255) it.copyOf(255) else it
        }

        val body = ByteArrayOutputStream()
        DataOutputStream(body).use { d ->
            d.writeShort(PULProtocol.VERSION)
            d.writeInt(capabilities)
            d.writeByte(nameBytes.size)
            d.write(nameBytes)
        }

        w.send(PULProtocol.CHANNEL_CONTROL, PULProtocol.CONTROL_HELLO, body.toByteArray())
        Log.i(TAG, "sent HELLO as \"$name\" caps=0x${capabilities.toString(16)}")
    }

    private fun dispatch(w: PULFrameWriter, channel: Int, type: Int, payload: ByteArray) {
        when (channel) {
            PULProtocol.CHANNEL_CONTROL -> when (type) {
                PULProtocol.CONTROL_PING ->
                    w.send(PULProtocol.CHANNEL_CONTROL, PULProtocol.CONTROL_PONG)
            }

            PULProtocol.CHANNEL_HAPTIC -> if (type == PULProtocol.HAPTIC_VIBRATE) {
                if (payload.size >= 3) {
                    val duration = ((payload[0].toInt() and 0xFF) shl 8) or
                                   (payload[1].toInt() and 0xFF)
                    val amplitude = payload[2].toInt() and 0xFF
                    onHaptic(duration, amplitude)
                }
            }

            PULProtocol.CHANNEL_CAMERA -> when (type) {
                PULProtocol.CAMERA_START -> onCamera(true)
                PULProtocol.CAMERA_STOP -> onCamera(false)
            }

            else -> Log.w(TAG, "ignoring frame on channel $channel")
        }
    }
}
