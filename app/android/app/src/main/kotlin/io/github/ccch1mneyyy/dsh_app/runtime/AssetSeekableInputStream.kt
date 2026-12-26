package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.res.AssetFileDescriptor
import java.io.Closeable

/** Lite build stub: local rootfs .tar.xz extraction and org.tukaani:xz are stripped. */
internal class AssetSeekableInputStream(private val asset: AssetFileDescriptor) : Closeable {
    override fun close() = asset.close()
}
