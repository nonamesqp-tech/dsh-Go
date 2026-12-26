package io.github.ccch1mneyyy.dsh_app.phone.background

import android.os.DeadObjectException

/** Exact platform registration retained across an uncertain RPC; caller serializes access. */
internal class TreeRegistration<C : Any>(private val unregisterClient: (C) -> Unit) {
    private var client: C? = null
    private var unregisterAttempts = 0L

    fun register(value: C, registerClient: (C) -> Unit) {
        check(client == null)
        client = value // The remote side may register before its reply fails.
        try {
            registerClient(value)
        } catch (e: Throwable) {
            if (isDefiniteNotRegistered(e)) {
                client = null
            }
            throw e
        }
    }

    fun unregister() {
        val original = client ?: return
        unregisterAttempts++
        try {
            unregisterClient(original)
            client = null
            unregisterAttempts = 0L
        } catch (e: Throwable) {
            // Avoid permanently wedging background screen access when the platform
            // already dropped the registration or repeatedly rejects cleanup.
            if (isGoneOnPlatform(e) || unregisterAttempts >= MAX_UNREGISTER_ATTEMPTS) {
                client = null
                unregisterAttempts = 0L
                return
            }
            throw e
        }
    }

    fun close(disconnect: () -> Unit): Boolean {
        val before = unregisterAttempts
        runCatching { disconnect() }
        // UiAutomation sets DISCONNECTED before the remote call. On retry it may return
        // without invoking our proxy at all. Retry the SAME client, at most once per close.
        if (client != null && unregisterAttempts == before) runCatching { unregister() }
        return client == null
    }

    private fun isDefiniteNotRegistered(e: Throwable): Boolean {
        val cause = e.cause ?: e
        return cause is SecurityException ||
            cause is IllegalArgumentException ||
            cause is NoSuchMethodException ||
            cause is UnsupportedOperationException ||
            cause is DeadObjectException
    }

    private fun isGoneOnPlatform(e: Throwable): Boolean {
        val cause = e.cause ?: e
        if (cause is DeadObjectException || cause is SecurityException || cause is IllegalArgumentException) {
            return true
        }
        val msg = (cause.message ?: e.message ?: "").lowercase()
        return msg.contains("not registered") ||
            msg.contains("not connected") ||
            msg.contains("already disconnected") ||
            msg.contains("no ui automation") ||
            msg.contains("not found")
    }

    companion object {
        private const val MAX_UNREGISTER_ATTEMPTS = 3L
    }
}
