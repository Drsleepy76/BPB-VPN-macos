package com.bpb

import android.content.Context
import android.util.Log
import java.io.File
import java.io.RandomAccessFile

/**
 * The logs shown on the app's log page, one file each, cleared on every connect:
 * - [XRAY]: Xray's error and access logs, which Xray writes itself;
 * - [TOR]: Tor's own log (torrc `Log notice file`);
 * - [PSIPHON]: Psiphon's output, copied as is.
 * The core writes these files; this object only reads, sizes and clears them.
 */
object CoreLog {
    private const val TAG = "BpbCoreLog"
    const val XRAY = "xray"
    const val TOR = "tor"
    const val PSIPHON = "psiphon"
    val ALL = listOf(XRAY, TOR, PSIPHON)

    fun file(context: Context, log: String = XRAY) = File(context.filesDir, "$log.log")

    /** The absolute directory where the log files are stored. */
    fun logDir(context: Context): String = context.filesDir.absolutePath

    /** Empties every log. */
    fun clear(context: Context) {
        for (log in ALL) {
            try {
                file(context, log).writeText("")
            } catch (e: Exception) {
                Log.w(TAG, "Clearing the $log log failed", e)
            }
        }
    }

    /** Sizes of the logs in bytes, by name (0 for empty or missing). */
    fun sizes(context: Context): Map<String, Long> = ALL.associateWith { file(context, it).length() }

    /** The last [maxBytes] of [log], starting at a whole line. */
    fun tail(context: Context, log: String = XRAY, maxBytes: Int = 64 * 1024): String {
        val f = file(context, log)
        if (!f.exists()) return ""
        RandomAccessFile(f, "r").use { raf ->
            val length = raf.length()
            val start = (length - maxBytes).coerceAtLeast(0)
            raf.seek(start)
            val bytes = ByteArray((length - start).toInt())
            raf.readFully(bytes)
            val text = String(bytes, Charsets.UTF_8)
            return if (start > 0) text.substringAfter('\n') else text
        }
    }
}
