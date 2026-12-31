package com.etuza.tunnelplus.engine.slipstream

internal object SlipstreamNative {
    @JvmStatic external fun nativeStart(configJson: String): Long
    @JvmStatic external fun nativeStop(handle: Long)
    @JvmStatic external fun nativeIsRunning(handle: Long): Boolean
    @JvmStatic external fun nativeLastError(handle: Long): String
    @JvmStatic external fun nativeUpdateKeepAliveInterval(handle: Long, intervalMs: Int): Boolean
}
