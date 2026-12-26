package io.github.ccch1mneyyy.dsh_app.companion

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** Lite build stub: ONNX Runtime is stripped, so local embeddings report unavailable. */
class CompanionEmbeddingPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private val main = Handler(Looper.getMainLooper())
    private var directory: File? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        directory = File(binding.applicationContext.filesDir, "companion-embedding/bge-small-zh-v1.5-18e2da9")
        channel = MethodChannel(binding.binaryMessenger, "dsh/companion_embeddings").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "directory" -> result.success(directory?.absolutePath ?: "")
            "load", "unload" -> result.success(null)
            "validate", "embed" -> main.post {
                result.error("embedding_unavailable", "Local embeddings are disabled in Lite build", null)
            }
            else -> result.notImplemented()
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        directory = null
    }
}
