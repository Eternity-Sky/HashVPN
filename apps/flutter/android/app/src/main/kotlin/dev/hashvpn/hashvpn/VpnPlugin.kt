package dev.hashvpn.hashvpn

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * MethodChannel "hashvpn/vpn" + EventChannel "hashvpn/vpn_events".
 * The heavy lifting (tun fd, sing-box) lives in HashVpnVpnService.
 */
class VpnPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener {

    companion object {
        private const val METHOD_CHANNEL = "hashvpn/vpn"
        private const val EVENT_CHANNEL = "hashvpn/vpn_events"
        private const val REQ_VPN = 0x4856 // 'HV'
    }

    private lateinit var methodChannel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var appContext: Context? = null
    private var activity: Activity? = null
    private var eventSink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        methodChannel = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL)
        methodChannel.setMethodCallHandler(this)
        eventChannel = EventChannel(binding.binaryMessenger, EVENT_CHANNEL)
        eventChannel.setStreamHandler(this)
        HashVpnVpnService.eventSink = { type, data ->
            mainHandler.post {
                val map = HashMap<String, Any?>(data)
                map["type"] = type
                eventSink?.success(map)
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        HashVpnVpnService.eventSink = null
        appContext = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQ_VPN) {
            // Result is informational; VpnService.prepare() reflects the
            // granted state on the next call.
            return true
        }
        return false
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        // Replay current state so a late-attaching listener isn't blind.
        events?.success(mapOf(
            "type" to "state",
            "state" to if (HashVpnVpnService.running) "connected" else "disconnected",
        ))
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = appContext ?: run { result.error("no_context", null, null); return }
        when (call.method) {
            "prepare" -> {
                val intent = VpnService.prepare(ctx)
                if (intent == null) {
                    result.success(true)
                } else {
                    val act = activity
                    if (act != null) {
                        act.startActivityForResult(intent, REQ_VPN)
                        result.success(false)
                    } else {
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        ctx.startActivity(intent)
                        result.success(false)
                    }
                }
            }
            "connect" -> {
                val config = call.argument<String>("config")
                if (config.isNullOrEmpty()) {
                    result.error("bad_args", "config required", null)
                } else {
                    HashVpnVpnService.connect(ctx, config)
                    result.success(null)
                }
            }
            "disconnect" -> {
                HashVpnVpnService.disconnect(ctx)
                result.success(null)
            }
            "isRunning" -> result.success(HashVpnVpnService.running)
            else -> result.notImplemented()
        }
    }
}
