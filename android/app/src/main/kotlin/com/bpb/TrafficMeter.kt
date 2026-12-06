package com.bpb

import java.util.Locale

/**
 * Per-second traffic, split into proxied and direct, sampled from the core's xray.traffic
 * (which decides what counts as which). Xray resets its counters on every query, so this is the
 * only reader: the VPN service samples it each second and the app reads [rate] / [total] here.
 */
object TrafficMeter {
    data class Sample(
        val proxyUp: Long = 0,
        val proxyDown: Long = 0,
        val directUp: Long = 0,
        val directDown: Long = 0,
    ) {
        operator fun plus(o: Sample) =
            Sample(proxyUp + o.proxyUp, proxyDown + o.proxyDown, directUp + o.directUp, directDown + o.directDown)
    }

    /** Bytes in the last second. */
    @Volatile
    var rate = Sample()
        private set

    /** Bytes since the connection started. */
    @Volatile
    var total = Sample()
        private set

    fun reset() {
        rate = Sample()
        total = Sample()
    }

    /** Reads (and thereby resets) Xray's counters; call once per second while connected. */
    fun sample() {
        val traffic = try {
            CoreManager.invoke("xray.traffic")
        } catch (e: Exception) {
            return
        }
        val sample = Sample(
            proxyUp = traffic.optLong("proxyUp"),
            proxyDown = traffic.optLong("proxyDown"),
            directUp = traffic.optLong("directUp"),
            directDown = traffic.optLong("directDown"),
        )
        rate = sample
        total += sample
    }

    /** 1536 → "1.5 KB", like the app's formatBytes. */
    fun format(bytes: Long): String = when {
        bytes < 1024 -> "$bytes B"
        bytes < 1024 * 1024 -> String.format(Locale.US, "%.1f KB", bytes / 1024.0)
        bytes < 1024L * 1024 * 1024 -> String.format(Locale.US, "%.1f MB", bytes / 1024.0 / 1024)
        else -> String.format(Locale.US, "%.2f GB", bytes / 1024.0 / 1024 / 1024)
    }
}
