package com.dnstt.vpn

import java.security.MessageDigest

internal fun sha256(data: ByteArray): String =
    MessageDigest.getInstance("SHA-256")
        .digest(data)
        .joinToString("") { "%02x".format(it) }
