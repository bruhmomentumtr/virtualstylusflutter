package com.example.virtualstylus

import android.media.MediaCodecList
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val DEVICE_CHANNEL = "com.virtualstylus/device"
    }

    private var deviceChannel: MethodChannel? = null
    private var hwVideoPlayer: HardwareVideoPlayer? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL)
        deviceChannel = channel

        hwVideoPlayer = HardwareVideoPlayer(flutterEngine.renderer) { w, h ->
            deviceChannel?.invokeMethod(
                "onNativeVideoDimensions",
                mapOf("width" to w, "height" to h)
            )
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getHardwareDecoders" -> {
                    result.success(getHardwareDecoders())
                }
                "getDisplayRefreshRate" -> {
                    result.success(getDisplayRefreshRate())
                }
                "setKeepScreenOn" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    runOnUiThread {
                        if (enabled) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    }
                    result.success(null)
                }
                "startNativeVideo" -> {
                    val hostIp = call.argument<String>("hostIp") ?: ""
                    val port = call.argument<Int>("port") ?: 4002
                    if (hostIp.isEmpty()) {
                        result.error("INVALID_ARGS", "hostIp required", null)
                    } else {
                        val texId = hwVideoPlayer?.start(hostIp, port) ?: -1L
                        result.success(texId)
                    }
                }
                "stopNativeVideo" -> {
                    hwVideoPlayer?.stop()
                    result.success(null)
                }
                "getNativeVideoStats" -> {
                    result.success(hwVideoPlayer?.getStats() ?: emptyMap<String, Any>())
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        hwVideoPlayer?.stop()
        hwVideoPlayer = null
        super.onDestroy()
    }

    private fun getDisplayRefreshRate(): Int {
        return try {
            val rate = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display?.refreshRate
            } else {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay?.refreshRate
            }
            (rate?.toInt() ?: 60).coerceIn(30, 240)
        } catch (_: Exception) {
            60
        }
    }

    private fun normalizeDecoderTag(codecName: String): String {
        val lower = codecName.lowercase()
        return when {
            lower.contains("qti") || lower.contains("qcom") -> "Qualcomm"
            lower.contains("exynos") -> "Exynos"
            lower.contains("sec.") -> "Samsung"
            lower.contains("mtk") -> "MediaTek"
            lower.contains("kirin") || lower.contains("hisi") -> "Kirin"
            lower.contains("rk.") -> "Rockchip"
            lower.contains("amlogic") -> "Amlogic"
            else -> codecName
        }
    }

    private fun getHardwareDecoders(): Map<String, Any> {
        val mimeMap = mapOf(
            "h264" to "video/avc",
            "h265" to "video/hevc",
            "vp8" to "video/x-vnd.on2.vp8",
            "vp9" to "video/x-vnd.on2.vp9",
            "av1" to "video/av01"
        )
        val flags = mutableMapOf<String, Any>(
            "h264" to false,
            "h265" to false,
            "vp8" to false,
            "vp9" to false,
            "av1" to false
        )
        val details = mutableMapOf<String, MutableList<String>>(
            "h264" to mutableListOf(),
            "h265" to mutableListOf(),
            "vp8" to mutableListOf(),
            "vp9" to mutableListOf(),
            "av1" to mutableListOf()
        )

        try {
            val codecList = MediaCodecList(MediaCodecList.ALL_CODECS)
            for (info in codecList.codecInfos) {
                if (info.isEncoder) continue
                val isHardware = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    info.isHardwareAccelerated
                } else {
                    val lowerName = info.name.lowercase()
                    !lowerName.startsWith("omx.google.") &&
                        !lowerName.startsWith("c2.android.") &&
                        !lowerName.contains(".sw.")
                }
                if (!isHardware) continue

                val tag = normalizeDecoderTag(info.name)
                for (type in info.supportedTypes) {
                    val lowerType = type.lowercase()
                    for ((key, mime) in mimeMap) {
                        if (lowerType == mime) {
                            flags[key] = true
                            val list = details[key]!!
                            if (!list.contains(tag)) {
                                list.add(tag)
                            }
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // Fall back to false map if MediaCodecList is unavailable.
        }

        flags["details"] = details
        return flags
    }
}
