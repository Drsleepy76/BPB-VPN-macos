package com.bpb

import android.content.Context
import android.os.Process
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket

/**
 * Tor (Tor Project's Android expert bundle, see scripts/fetch_tor.py): libtor.so is the tor
 * executable and liblyrebird.so its pluggable transports. Serves SOCKS5, TCP only.
 *
 * The torrc is built by the app (lib/services/tor/tor_config.dart) and only written and run
 * here, so the service can restart Tor without the app (tile, always-on VPN). It is the
 * same torrc for every platform: as an exit Tor reaches relays through Xray's tor-in inbound,
 * without bridges; a direct one connects by itself with the chosen bridges.
 */
object TorExit {
    /** Tor's control port, torControlPort in tor_config.dart. */
    private const val CONTROL_PORT = 10831
    private const val COOKIE = "control_auth_cookie"

    fun start(context: Context, torrc: String) {
        val libDir = context.applicationInfo.nativeLibraryDir
        val dir = File(context.filesDir, "tor").apply { mkdirs() }
        val file = File(dir, "torrc")
        // Tor exits by itself if the app dies: the pid is this process's, so it's added here.
        file.writeText("$torrc\n__OwningControllerProcess ${Process.myPid()}\n")
        // A cookie from the last run would be stale; Tor writes a new one when it starts.
        val cookie = File(File(dir, "data"), COOKIE).apply { delete() }

        CoreLog.append(context, CoreLog.TOR, "starting")
        CoreManager.setDetail("Tor · Bootstrapped 0%")
        ExitProcess.start(
            context,
            CoreLog.TOR,
            listOf(File(libDir, "libtor.so").absolutePath, "-f", file.absolutePath),
            dir,
            ::parse,
            copyOutput = true, // the torrc logs to stdout
            onStarted = { control(context, cookie) },
        )
    }

    /**
     * Follows Tor through its control port: bootstrap progress (the home page's detail line,
     * and ready at 100%), and circuits lost / established once connected (reconnecting).
     */
    private fun control(context: Context, cookie: File) {
        val socket = openControl(cookie) ?: return
        try {
            socket.use { s ->
                val reader = s.getInputStream().bufferedReader()
                val writer = s.getOutputStream().bufferedWriter()
                fun send(command: String) {
                    writer.write("$command\r\n")
                    writer.flush()
                }

                send("AUTHENTICATE ${cookie.readBytes().joinToString("") { "%02x".format(it) }}")
                val auth = reader.readLine()
                if (auth?.startsWith("250") != true) {
                    CoreLog.append(context, CoreLog.TOR, "control port login failed: $auth")
                    return
                }
                send("SETEVENTS STATUS_CLIENT")
                val events = reader.readLine()
                if (events?.startsWith("250") != true) {
                    CoreLog.append(context, CoreLog.TOR, "control port events failed: $events")
                    return
                }
                // The phase reached before we subscribed; events follow from here.
                send("GETINFO status/bootstrap-phase")

                var connected = false
                var lost = false
                while (true) {
                    val line = reader.readLine() ?: return
                    when {
                        // "650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=45 TAG=… SUMMARY="…"", or the
                        // same after "250-status/bootstrap-phase=".
                        " BOOTSTRAP " in line -> {
                            val progress = Regex("""PROGRESS=(\d+)""").find(line)?.groupValues?.get(1)?.toInt() ?: continue
                            if (progress >= 100) {
                                connected = true
                                ExitProcess.ready()
                            } else if (!connected) {
                                CoreManager.setDetail("Tor · Bootstrapped $progress%")
                            }
                        }
                        "CIRCUIT_NOT_ESTABLISHED" in line -> if (connected && !lost) {
                            lost = true
                            val reason = Regex("""REASON=(\S+)""").find(line)?.groupValues?.get(1)
                            CoreLog.append(context, CoreLog.TOR, "circuits lost${reason?.let { " ($it)" } ?: ""}")
                            CoreManager.setDetail("Tor · Reconnecting…")
                        }
                        "CIRCUIT_ESTABLISHED" in line -> if (lost) {
                            lost = false
                            CoreLog.append(context, CoreLog.TOR, "circuits established")
                            CoreManager.setDetail(null)
                        }
                    }
                }
            }
        } catch (e: IOException) {
            // Tor exited or was stopped.
        }
    }

    /** Connects once Tor has written its cookie and opened the port; null if Tor stops first. */
    private fun openControl(cookie: File): Socket? {
        while (ExitProcess.running) {
            if (cookie.length() == 32L) {
                try {
                    return Socket().apply { connect(InetSocketAddress("127.0.0.1", CONTROL_PORT), 1000) }
                } catch (e: IOException) {
                    // Not listening yet.
                }
            }
            Thread.sleep(200)
        }
        return null
    }

    /** Tor's output (copied to its log): only errors are told apart; progress and ready come from the control port. */
    private fun parse(line: String): ExitProcess.Line =
        if ("[err]" in line) ExitProcess.Line.Error(line.substringAfter("] ", line)) else ExitProcess.Line.None
}
