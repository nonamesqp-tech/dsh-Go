package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.InputStream

/** Lite build stub: local rootfs .tar.xz extraction and org.tukaani:xz are stripped. */
internal class ParallelXZInputStream private constructor() : InputStream() {
    override fun read(): Int = -1

    companion object {
        fun open(factory: () -> AssetSeekableInputStream, onProgress: (Long) -> Unit = {}): InputStream {
            throw UnsupportedOperationException("XZ extraction is disabled in Lite build")
        }
    }
}
