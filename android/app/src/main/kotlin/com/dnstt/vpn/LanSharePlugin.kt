package com.dnstt.vpn

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class LanSharePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "com.dnstt.vpn/share")
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                val port = (call.argument<Number>("port") ?: 8080).toInt()
                try {
                    result.success(LanHttpProxy.start(port))
                } catch (e: Exception) {
                    result.error("SHARE_PROXY_START_FAILED", e.message ?: "Could not start LAN proxy", null)
                }
            }
            "stop" -> {
                LanHttpProxy.stop()
                result.success(LanHttpProxy.info())
            }
            "info" -> result.success(LanHttpProxy.info())
            else -> result.notImplemented()
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }
}
