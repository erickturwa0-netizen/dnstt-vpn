package com.github.shadowsocks.bg

/**
 * JNI entry points provided by the upstream Rust tun2proxy Android library.
 * Keep this package/class/method signature in sync with upstream src/android.rs.
 */
class Tun2proxy {
    companion object {
        init {
            System.loadLibrary("tun2proxy")
        }

        @JvmStatic external fun run(cliArgs: String, tunMtu: Char): Int
        @JvmStatic external fun stop(): Int
    }
}
