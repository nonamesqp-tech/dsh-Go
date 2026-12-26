package io.github.ccch1mneyyy.dsh_app.nativemedia

import android.content.res.AssetManager

/**
 * Lite build: bundled ONNX neural VAD/turn models are stripped; always uses the
 * lightweight energy-based [SpeechGate].
 */
object SpeechGates {
    fun create(assets: AssetManager, echoCancelled: Boolean, marks: NativeTrial.Marks): TurnGate =
        SpeechGate(echoCancelled)
}
