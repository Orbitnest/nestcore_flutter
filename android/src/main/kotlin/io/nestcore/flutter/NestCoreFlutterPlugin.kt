package io.nestcore.flutter

import android.content.Context
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerStateListener
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native side of nestcore_flutter analytics: device / app info and the Google
 * Play Install Referrer. Everything here is best-effort; failures are reported
 * as a status, never thrown into the app.
 */
class NestCoreFlutterPlugin : FlutterPlugin, MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        val ctx = context
        if (ctx == null) {
            result.error("no_context", "Plugin is not attached", null)
            return
        }
        when (call.method) {
            "getDeviceInfo" -> {
                try {
                    result.success(deviceInfo(ctx))
                } catch (e: Exception) {
                    result.error("device_info_failed", e.message, null)
                }
            }
            "getInstallReferrer" -> installReferrer(ctx, result)
            else -> result.notImplemented()
        }
    }

    private fun deviceInfo(ctx: Context): Map<String, Any?> {
        var appVersion: String? = null
        var buildNumber: String? = null
        try {
            val pm = ctx.packageManager
            val info = if (Build.VERSION.SDK_INT >= 33) {
                pm.getPackageInfo(ctx.packageName, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(ctx.packageName, 0)
            }
            appVersion = info.versionName
            buildNumber = if (Build.VERSION.SDK_INT >= 28) {
                info.longVersionCode.toString()
            } else {
                @Suppress("DEPRECATION")
                info.versionCode.toString()
            }
        } catch (_: Exception) {
        }
        val smallestWidthDp = ctx.resources.configuration.smallestScreenWidthDp
        return mapOf(
            "model" to Build.MODEL,
            "brand" to Build.MANUFACTURER,
            "os_version" to Build.VERSION.RELEASE,
            "app_version" to appVersion,
            "build_number" to buildNumber,
            "timezone" to TimeZone.getDefault().id,
            "is_tablet" to (smallestWidthDp != Configuration.SMALLEST_SCREEN_WIDTH_DP_UNDEFINED &&
                smallestWidthDp >= 600),
        )
    }

    /**
     * Replies with {status: ok|unsupported|unavailable, ...}. "unavailable" means
     * try again on a later launch (Play Store busy / disconnected).
     */
    private fun installReferrer(ctx: Context, result: Result) {
        val replied = AtomicBoolean(false)
        fun reply(value: Map<String, Any?>) {
            if (replied.compareAndSet(false, true)) {
                mainHandler.post { result.success(value) }
            }
        }

        val client: InstallReferrerClient
        try {
            client = InstallReferrerClient.newBuilder(ctx).build()
        } catch (e: Exception) {
            reply(mapOf("status" to "unavailable", "error" to e.message))
            return
        }

        fun endConnection() {
            try {
                client.endConnection()
            } catch (_: Exception) {
            }
        }

        try {
            client.startConnection(object : InstallReferrerStateListener {
                override fun onInstallReferrerSetupFinished(responseCode: Int) {
                    when (responseCode) {
                        InstallReferrerClient.InstallReferrerResponse.OK -> {
                            try {
                                val details = client.installReferrer
                                reply(
                                    mapOf(
                                        "status" to "ok",
                                        "referrer" to details.installReferrer,
                                        "referrer_click_ts" to details.referrerClickTimestampSeconds,
                                        "install_begin_ts" to details.installBeginTimestampSeconds,
                                    )
                                )
                            } catch (e: Exception) {
                                reply(mapOf("status" to "unavailable", "error" to e.message))
                            }
                        }
                        InstallReferrerClient.InstallReferrerResponse.SERVICE_UNAVAILABLE ->
                            reply(mapOf("status" to "unavailable"))
                        // FEATURE_NOT_SUPPORTED (no Play Store), DEVELOPER_ERROR,
                        // PERMISSION_ERROR: retrying will not help.
                        else -> reply(mapOf("status" to "unsupported", "code" to responseCode))
                    }
                    endConnection()
                }

                override fun onInstallReferrerServiceDisconnected() {
                    reply(mapOf("status" to "unavailable"))
                }
            })
        } catch (e: Exception) {
            // e.g. SecurityException on some OEM builds.
            reply(mapOf("status" to "unavailable", "error" to e.message))
            endConnection()
        }
    }

    companion object {
        const val CHANNEL = "nestcore_flutter/analytics"
    }
}
