package com.khushi.puldevice

import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream

/**
 * Streams the phone camera to the Mac as H.264.
 *
 * PIPELINE
 *
 *     Camera2 ──► MediaCodec input Surface ──► H.264 ──► PUL frames
 *
 * The camera renders straight into the encoder's Surface, so frames never
 * travel through Java memory: no YUV copies, no per-frame allocation, and
 * the encoder runs on hardware. Reading ImageReader buffers and feeding
 * them in manually would cost a copy per frame for nothing.
 *
 * ENCODER SETTINGS are chosen for latency rather than quality. The
 * keyframe interval is one second because the Mac cannot start decoding
 * until it sees one — a long interval means a black window after connect.
 * B-frames are impossible at this profile anyway, which is what we want:
 * they would reorder output and add at least a frame of delay.
 */
class CameraStreamer(private val context: Context) {

    companion object {
        private const val TAG = "PULCamera"
        private const val WIDTH = 1280
        private const val HEIGHT = 720
        private const val FPS = 30
        private const val BITRATE = 3_000_000
    }

    var writer: PULFrameWriter? = null

    @Volatile private var running = false
    @Volatile var lastError: String? = null
        private set

    private var camera: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var encoder: MediaCodec? = null
    private var inputSurface: Surface? = null

    private var thread: HandlerThread? = null
    private var handler: Handler? = null

    fun hasCamera(): Boolean =
        context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)

    fun capabilities(): Int = if (hasCamera()) PULProtocol.CAP_CAMERA else 0

    private fun hasPermission(): Boolean =
        context.checkSelfPermission(android.Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED

    @Synchronized
    fun start() {
        if (running) return
        if (!hasPermission()) {
            lastError = "Camera permission not granted"
            Log.w(TAG, lastError!!)
            return
        }

        running = true
        lastError = null

        thread = HandlerThread("pul-camera").also { it.start() }
        handler = Handler(thread!!.looper)

        try {
            startEncoder()
            openCamera()
        } catch (e: Exception) {
            lastError = "${e.javaClass.simpleName}: ${e.message}"
            Log.e(TAG, "start failed", e)
            stop()
        }
    }

    @Synchronized
    fun stop() {
        running = false
        runCatching { session?.close() };  session = null
        runCatching { camera?.close() };   camera = null
        runCatching { encoder?.stop() }
        runCatching { encoder?.release() }; encoder = null
        runCatching { inputSurface?.release() }; inputSurface = null
        thread?.quitSafely(); thread = null; handler = null
        Log.i(TAG, "stopped")
    }

    // ---- Encoder ----

    private fun startEncoder() {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, WIDTH, HEIGHT).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, BITRATE)
            setInteger(MediaFormat.KEY_FRAME_RATE, FPS)
            // One keyframe per second: the Mac cannot decode anything until
            // it receives one, so this bounds the black-window time after a
            // (re)connect.
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(MediaFormat.KEY_LATENCY, 0)
            setInteger(MediaFormat.KEY_PRIORITY, 0)   // 0 = realtime
        }

        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(c: MediaCodec, index: Int) = Unit

            override fun onOutputBufferAvailable(
                c: MediaCodec, index: Int, info: MediaCodec.BufferInfo,
            ) {
                try {
                    val buffer = c.getOutputBuffer(index)
                    if (buffer != null && info.size > 0) {
                        val bytes = ByteArray(info.size)
                        buffer.position(info.offset)
                        buffer.get(bytes)

                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                            sendConfig(bytes)
                        } else {
                            val keyframe =
                                info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                            sendFrame(bytes, info.presentationTimeUs, keyframe)
                        }
                    }
                    c.releaseOutputBuffer(index, false)
                } catch (e: Exception) {
                    lastError = "encoder output: ${e.message}"
                }
            }

            override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {
                lastError = "encoder: ${e.message}"
                Log.e(TAG, "codec error", e)
            }

            override fun onOutputFormatChanged(c: MediaCodec, f: MediaFormat) {
                // csd-0 also arrives here on some devices; harmless to
                // forward again, and the Mac tolerates a repeat.
                f.getByteBuffer("csd-0")?.let { csd ->
                    val bytes = ByteArray(csd.remaining())
                    csd.get(bytes)
                    sendConfig(bytes)
                }
            }
        }, handler)

        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        inputSurface = codec.createInputSurface()
        codec.start()
        encoder = codec
        Log.i(TAG, "encoder started ${WIDTH}x$HEIGHT @${FPS}fps")
    }

    // ---- Camera ----

    private fun openCamera() {
        val manager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager

        // Prefer the back camera; fall back to whatever exists.
        val id = manager.cameraIdList.firstOrNull { candidate ->
            manager.getCameraCharacteristics(candidate)
                .get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
        } ?: manager.cameraIdList.firstOrNull()
        ?: throw IllegalStateException("no cameras")

        manager.openCamera(id, object : CameraDevice.StateCallback() {
            override fun onOpened(device: CameraDevice) {
                camera = device
                startSession(device)
            }
            override fun onDisconnected(device: CameraDevice) {
                lastError = "camera disconnected"; stop()
            }
            override fun onError(device: CameraDevice, error: Int) {
                lastError = "camera error $error"; stop()
            }
        }, handler)
    }

    private fun startSession(device: CameraDevice) {
        val surface = inputSurface ?: return

        @Suppress("DEPRECATION")
        device.createCaptureSession(listOf(surface),
            object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(configured: CameraCaptureSession) {
                    session = configured
                    val request = device.createCaptureRequest(
                        CameraDevice.TEMPLATE_RECORD).apply {
                        addTarget(surface)
                        set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE,
                            android.util.Range(FPS, FPS))
                    }.build()
                    configured.setRepeatingRequest(request, null, handler)
                    Log.i(TAG, "capture session running")
                }
                override fun onConfigureFailed(s: CameraCaptureSession) {
                    lastError = "capture session failed"; stop()
                }
            }, handler)
    }

    // ---- Wire ----

    private fun sendConfig(csd: ByteArray) {
        val w = writer ?: return
        val body = ByteArrayOutputStream()
        DataOutputStream(body).use { d ->
            d.writeShort(WIDTH); d.writeShort(HEIGHT); d.write(csd)
        }
        runCatching {
            w.send(PULProtocol.CHANNEL_CAMERA, PULProtocol.CAMERA_CONFIG, body.toByteArray())
        }
    }

    private fun sendFrame(data: ByteArray, ptsUs: Long, keyframe: Boolean) {
        val w = writer ?: return
        val body = ByteArrayOutputStream(data.size + 9)
        DataOutputStream(body).use { d ->
            d.writeByte(if (keyframe) 1 else 0)
            d.writeLong(ptsUs)
            d.write(data)
        }
        runCatching {
            w.send(PULProtocol.CHANNEL_CAMERA, PULProtocol.CAMERA_FRAME, body.toByteArray())
        }
    }
}
