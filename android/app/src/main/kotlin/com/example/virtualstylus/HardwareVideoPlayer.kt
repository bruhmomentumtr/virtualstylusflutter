package com.example.virtualstylus

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Surface
import io.flutter.view.TextureRegistry
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class HardwareVideoPlayer(
    private val textureRegistry: TextureRegistry,
    private val onDimensionsChanged: (Int, Int) -> Unit
) {
    private var textureEntry: TextureRegistry.SurfaceTextureEntry? = null
    private var surface: Surface? = null
    private var workerThread: Thread? = null
    private var drainThread: Thread? = null
    private val running = AtomicBoolean(false)
    @Volatile private var activeSocket: Socket? = null
    @Volatile private var activeCodec: MediaCodec? = null
    @Volatile private var awaitingKeyframe: Boolean = true

    private val currentWidth = AtomicInteger(0)
    private val currentHeight = AtomicInteger(0)
    private val currentFps = AtomicInteger(0)
    private val configuredFps = AtomicInteger(60)
    @Volatile private var currentCodecName: String = ""
    @Volatile private var currentDecoderName: String = ""
    private val mainHandler = Handler(Looper.getMainLooper())

    fun start(hostIp: String, port: Int = 4002): Long {
        stop()
        val entry = textureRegistry.createSurfaceTexture()
        textureEntry = entry
        surface = Surface(entry.surfaceTexture())
        running.set(true)

        workerThread = Thread({
            runReceiveLoop(hostIp, port)
        }, "HwVideoRecv").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
        return entry.id()
    }

    fun stop() {
        running.set(false)
        try { activeSocket?.close() } catch (_: Exception) {}
        activeSocket = null
        workerThread?.interrupt()
        drainThread?.interrupt()
        releaseCodec()
        try { surface?.release() } catch (_: Exception) {}
        surface = null
        try { textureEntry?.release() } catch (_: Exception) {}
        textureEntry = null
        currentFps.set(0)
    }

    fun getStats(): Map<String, Any> = mapOf(
        "fps" to currentFps.get(),
        "width" to currentWidth.get(),
        "height" to currentHeight.get(),
        "codec" to currentCodecName,
        "decoder" to currentDecoderName
    )

    private fun releaseCodec() {
        val c = activeCodec
        activeCodec = null
        val dt = drainThread
        drainThread = null
        if (dt != null && dt !== Thread.currentThread()) {
            dt.interrupt()
            try { dt.join(200) } catch (_: InterruptedException) {}
        }
        if (c != null) {
            try { c.stop() } catch (_: Exception) {}
            try { c.release() } catch (_: Exception) {}
        }
    }

    private fun createPreferredDecoder(mime: String): MediaCodec {
        try {
            val codecList = MediaCodecList(MediaCodecList.ALL_CODECS)
            var bestLowLatencyHw: String? = null
            var bestHw: String? = null

            for (info in codecList.codecInfos) {
                if (info.isEncoder) continue
                val supportsMime = info.supportedTypes.any { it.equals(mime, ignoreCase = true) }
                if (!supportsMime) continue

                val isHw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    info.isHardwareAccelerated
                } else {
                    val lower = info.name.lowercase()
                    !lower.startsWith("omx.google.") &&
                        !lower.startsWith("c2.android.") &&
                        !lower.contains(".sw.")
                }
                if (!isHw) continue

                if (bestHw == null) {
                    bestHw = info.name
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    try {
                        val caps = info.getCapabilitiesForType(mime)
                        if (caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                            bestLowLatencyHw = info.name
                            break
                        }
                    } catch (_: Exception) {}
                }
            }

            val chosen = bestLowLatencyHw ?: bestHw
            if (chosen != null) {
                return MediaCodec.createByCodecName(chosen)
            }
        } catch (_: Exception) {}
        return MediaCodec.createDecoderByType(mime)
    }

    private fun buildDecoderFormat(
        mime: String,
        width: Int,
        height: Int,
        fps: Int,
        aggressiveLowLatency: Boolean
    ): MediaFormat {
        val format = MediaFormat.createVideoFormat(mime, width, height)
        format.setInteger(MediaFormat.KEY_PRIORITY, 0)
        format.setInteger(
            MediaFormat.KEY_OPERATING_RATE,
            if (aggressiveLowLatency) Short.MAX_VALUE.toInt() else fps
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        if (aggressiveLowLatency) {
            // Vendor-specific low-latency decoder flags (Qualcomm, MediaTek, Exynos, Kirin).
            format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
            format.setInteger("vendor.low-latency.enable", 1)
            format.setInteger("vendor.rtc-ext-dec-low-latency.enable", 1)
            format.setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1)
        }
        return format
    }

    private fun configureCodec(isHevc: Boolean, width: Int, height: Int, fps: Int): MediaCodec? {
        releaseCodec()
        val outSurface = surface ?: return null
        textureEntry?.surfaceTexture()?.setDefaultBufferSize(width, height)
        currentWidth.set(width)
        currentHeight.set(height)
        val clampedFps = fps.coerceIn(15, 240)
        configuredFps.set(clampedFps)
        currentCodecName = if (isHevc) "H265" else "H264"
        awaitingKeyframe = true
        mainHandler.post { onDimensionsChanged(width, height) }

        val mime = if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        var codec = createPreferredDecoder(mime)
        currentDecoderName = codec.name
        try {
            val fastFormat = buildDecoderFormat(mime, width, height, clampedFps, true)
            codec.configure(fastFormat, outSurface, null, 0)
        } catch (_: Exception) {
            try { codec.release() } catch (_: Exception) {}
            codec = MediaCodec.createDecoderByType(mime)
            currentDecoderName = codec.name
            val safeFormat = buildDecoderFormat(mime, width, height, clampedFps, false)
            codec.configure(safeFormat, outSurface, null, 0)
        }
        codec.start()
        activeCodec = codec

        drainThread?.interrupt()
        drainThread = Thread({
            drainOutputLoop(codec)
        }, "HwVideoDrain").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
        return codec
    }

    private fun drainOutputLoop(codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        var frameCount = 0
        var windowStart = System.nanoTime()
        while (running.get() && activeCodec === codec) {
            try {
                var latestIndex = codec.dequeueOutputBuffer(info, 10_000)
                if (latestIndex >= 0) {
                    // If multiple frames are already decoded, drop stale older
                    // frames and render only the newest frame for minimum latency.
                    while (running.get() && activeCodec === codec) {
                        val nextIndex = codec.dequeueOutputBuffer(info, 0)
                        if (nextIndex >= 0) {
                            codec.releaseOutputBuffer(latestIndex, false)
                            latestIndex = nextIndex
                        } else {
                            break
                        }
                    }
                    codec.releaseOutputBuffer(latestIndex, true)
                    frameCount++
                    val now = System.nanoTime()
                    val elapsedSec = (now - windowStart) / 1_000_000_000.0
                    if (elapsedSec >= 1.0) {
                        currentFps.set((frameCount / elapsedSec).toInt())
                        frameCount = 0
                        windowStart = now
                    }
                }
            } catch (_: Exception) {
                break
            }
        }
    }

    private fun readU16Le(input: DataInputStream): Int {
        val b0 = input.readUnsignedByte()
        val b1 = input.readUnsignedByte()
        return b0 or (b1 shl 8)
    }

    private fun readU32Le(input: DataInputStream): Int {
        val b0 = input.readUnsignedByte()
        val b1 = input.readUnsignedByte()
        val b2 = input.readUnsignedByte()
        val b3 = input.readUnsignedByte()
        return b0 or (b1 shl 8) or (b2 shl 16) or (b3 shl 24)
    }

    private fun runReceiveLoop(hostIp: String, port: Int) {
        val ptsCounter = AtomicLong(0L)
        while (running.get()) {
            var socket: Socket? = null
            try {
                socket = Socket()
                socket.tcpNoDelay = true
                // Tight 256 KB receive buffer prevents TCP queue bloat over Wi-Fi.
                socket.receiveBufferSize = 256 * 1024
                socket.connect(InetSocketAddress(hostIp, port), 3000)
                activeSocket = socket

                val input = DataInputStream(BufferedInputStream(socket.getInputStream(), 32768))
                var payloadBuf = ByteArray(512 * 1024)

                while (running.get()) {
                    val pktType = input.readUnsignedByte()
                    if (pktType == 0x01) {
                        val codecId = input.readUnsignedByte()
                        val width = readU16Le(input)
                        val height = readU16Le(input)
                        val fps = readU16Le(input)
                        if (width > 0 && height > 0) {
                            configureCodec(codecId == 1, width, height, fps)
                        }
                    } else if (pktType == 0x02) {
                        val flags = input.readUnsignedByte()
                        val size = readU32Le(input)
                        if (size <= 0 || size > 16 * 1024 * 1024) break
                        if (payloadBuf.size < size) {
                            payloadBuf = ByteArray(size)
                        }
                        input.readFully(payloadBuf, 0, size)

                        val isKeyframe = (flags and 1) != 0
                        if (awaitingKeyframe) {
                            if (!isKeyframe) continue
                            awaitingKeyframe = false
                        }

                        val codec = activeCodec ?: continue
                        val maxRetries = if (isKeyframe) 5 else 2
                        var inIndex = -1
                        for (attempt in 0 until maxRetries) {
                            inIndex = codec.dequeueInputBuffer(10_000)
                            if (inIndex >= 0 || !running.get()) break
                        }
                        if (inIndex >= 0) {
                            val inBuf = codec.getInputBuffer(inIndex)
                            if (inBuf != null) {
                                inBuf.clear()
                                inBuf.put(payloadBuf, 0, size)
                                val frameUs = 1_000_000L / configuredFps.get().coerceIn(15, 240)
                                val ptsUs = ptsCounter.incrementAndGet() * frameUs
                                val codecFlags = if (isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                                codec.queueInputBuffer(inIndex, 0, size, ptsUs, codecFlags)
                            }
                        }
                    } else {
                        break
                    }
                }
            } catch (_: Exception) {
                // Retry quickly if Windows is restarting the encoder on live reconfig.
                try { Thread.sleep(80) } catch (_: InterruptedException) { break }
            } finally {
                try { socket?.close() } catch (_: Exception) {}
                if (activeSocket === socket) activeSocket = null
            }
        }
        releaseCodec()
    }
}
