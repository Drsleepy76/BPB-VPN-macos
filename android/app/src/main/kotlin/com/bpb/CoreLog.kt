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

    /** What a read returned (see [read]). */
    data class Chunk(val text: String, val offset: Long, val head: String, val reset: Boolean)

    /** How much one read returns at most: a message size, not a limit of the log. */
    const val CHUNK_BYTES = 1024 * 1024

    /** How much of the first line identifies the file. */
    private const val HEAD_BYTES = 64

    fun read(context: Context, log: String, offset: Long, head: String): Chunk =
        read(file(context, log), offset, head)

    /**
     * The whole lines of [file] after [offset] bytes (0: from the start), at most about [limit]
     * bytes. [head] is the head of the previous read (hex of the file's first line, up to 64
     * bytes): when the file no longer starts with it, or is shorter than [offset], it was emptied
     * and rewritten (a new connection), and the read starts over from the beginning with `reset`
     * set. A last line that is not finished is left for the next read.
     */
    fun read(file: File, offset: Long, head: String, limit: Int = CHUNK_BYTES): Chunk {
        if (!file.exists()) return Chunk("", 0, "", offset > 0)
        RandomAccessFile(file, "r").use { raf ->
            val length = raf.length()
            var start = offset
            var reset = false
            if (start > length || (start > 0 && !startsWith(raf, head))) {
                start = 0
                reset = true
            }

            // A line longer than the window makes the window grow until it holds a line break.
            var window = limit.toLong()
            var bytes = ByteArray(0)
            var end = 0
            while (true) {
                val want = if (start + window < length) window else length - start
                bytes = ByteArray(want.toInt())
                raf.seek(start)
                raf.readFully(bytes)
                val newline = bytes.lastIndexOf('\n'.code.toByte())
                if (newline >= 0) {
                    end = newline + 1
                    break
                }
                if (start + bytes.size >= length) break // an unfinished last line
                window *= 2
            }

            if (end == 0) return Chunk("", start, if (start == 0L) "" else head, reset)
            val text = String(bytes, 0, end, Charsets.UTF_8)
            val newHead = if (start == 0L) headOf(bytes, end) else head
            return Chunk(text, start + end, newHead, reset)
        }
    }

    /** Hex of the first line (with its line break when it fits), up to [HEAD_BYTES] bytes. */
    private fun headOf(bytes: ByteArray, end: Int): String {
        val newline = bytes.indexOf('\n'.code.toByte())
        val count = if (newline + 1 <= HEAD_BYTES) newline + 1 else HEAD_BYTES
        return (0 until minOf(count, end)).joinToString("") { "%02x".format(bytes[it]) }
    }

    /** The file starts with the bytes [head] (hex) stands for; false when [head] is empty. */
    private fun startsWith(raf: RandomAccessFile, head: String): Boolean {
        if (head.isEmpty() || head.length % 2 != 0) return false
        val expected = ByteArray(head.length / 2) { head.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
        if (raf.length() < expected.size) return false
        val actual = ByteArray(expected.size)
        raf.seek(0)
        raf.readFully(actual)
        return actual.contentEquals(expected)
    }
}
