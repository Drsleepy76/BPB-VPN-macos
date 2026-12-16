package com.bpb

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject

class BpbVpnService : VpnService() {

    companion object {
        private const val TAG = "BpbVpnService"
        private const val ACTION_START = "com.bpb.START"
        private const val ACTION_STOP = "com.bpb.STOP"
        private const val ACTION_REFRESH_NOTIFICATION = "com.bpb.REFRESH_NOTIFICATION"
        private const val CHANNEL_ID = "bpb"
        private const val NOTIFICATION_ID = 1
        private const val EVENTS_JOIN_TIMEOUT_MS = 5000L

        private const val TUN_IPV4 = "10.0.0.1"
        private const val TUN_IPV6 = "fc00::1"
        private const val TUN_DNS = "1.1.1.1"
        private const val LOCAL_HTTP_PROXY_PORT = 10808

        fun start(context: Context) {
            val intent = Intent(context, BpbVpnService::class.java).setAction(ACTION_START)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        // Re-posts the status notification, e.g. once notification permission is granted
        // (a notification posted before the grant was dropped and isn't shown later).
        fun refreshNotification(context: Context) {
            if (CoreManager.state == CoreManager.State.DISCONNECTED) return
            context.startService(Intent(context, BpbVpnService::class.java).setAction(ACTION_REFRESH_NOTIFICATION))
        }

        fun stop(context: Context) {
            if (CoreManager.state == CoreManager.State.DISCONNECTED) return
            context.startService(Intent(context, BpbVpnService::class.java).setAction(ACTION_STOP))
        }
    }

    private var tun: ParcelFileDescriptor? = null
    private val worker = Executors.newSingleThreadExecutor()

    /** Samples traffic and refreshes the notification once a second while connected. */
    private val ticker = Executors.newSingleThreadScheduledExecutor()
    private var tick: ScheduledFuture<*>? = null
    private var remark = ""

    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var physicalNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var defaultNetwork: Network? = null
    private var defaultLinkProperties: NetworkLinkSnapshot? = null

    private data class NetworkLinkSnapshot(
        val interfaceName: String?,
        val addresses: List<String>,
        val routes: List<String>,
        val dns: List<String>,
        val domains: String?,
        val mtu: Int,
    ) {
        constructor(properties: LinkProperties) : this(
            properties.interfaceName,
            properties.linkAddresses.map { it.toString() },
            properties.routes.map { it.toString() },
            properties.dnsServers.map { it.hostAddress ?: it.toString() },
            properties.domains,
            properties.mtu,
        )
    }

    /** Set by Stop, so a start it interrupts (e.g. waiting for Psiphon or Tor) isn't reported as a failure. */
    @Volatile
    private var stopRequested = false

    /** Bumped for every connection, so the events of an old one are never applied to a new one. */
    @Volatile
    private var connectionGeneration = 0L

    /** The thread polling vpn.poll; only one runs at a time (Go keeps a single event queue). */
    @Volatile
    private var eventsThread: Thread? = null

    private var vpnConnectedHandled = false

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopRequested = true
            if (CoreManager.state != CoreManager.State.DISCONNECTED) {
                CoreManager.setState(CoreManager.State.DISCONNECTING)
            }
            worker.execute { stopVpn() }
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_REFRESH_NOTIFICATION) {
            val connected = CoreManager.state == CoreManager.State.CONNECTED
            notify(buildNotification(ConfigStore.loadOptions(this).remark, connected))
            return START_STICKY
        }
        // ACTION_START from the app/tile, or android.net.VpnService / null from always-on VPN.
        val options = ConfigStore.loadOptions(this)
        startForegroundCompat(buildNotification(options.remark, connected = false))
        stopRequested = false
        worker.execute { startVpn() }
        return START_STICKY
    }

    override fun onRevoke() {
        stopRequested = true
        worker.execute { stopVpn() }
    }

    override fun onDestroy() {
        stopRequested = true
        if (CoreManager.state != CoreManager.State.DISCONNECTED) {
            shutdownCore()
            CoreManager.setState(CoreManager.State.DISCONNECTED)
        }
        worker.shutdown()
        ticker.shutdownNow()
        super.onDestroy()
    }

    private fun startVpn() {
        if (!CoreManager.beginVpnStart()) {
            CoreManager.setState(CoreManager.State.DISCONNECTED, "Stop the scanner before starting the VPN")
            stopSelfCompat()
            return
        }
        vpnConnectedHandled = false
        val config = ConfigStore.loadConfig(this)
        if (config == null) {
            fail("No configuration found. Open the app and connect once.")
            return
        }
        val options = ConfigStore.loadOptions(this)
        try {
            CoreManager.initEnv(this)
            // Restarting with a new config: tear down the previous session first. The generation
            // goes up first, so the events Go queues for the old connection are ignored.
            connectionGeneration++
            shutdownCore()
            if (options.browserDialer) BrowserDialer.start(this)

            if (options.proxyOnly) {
                startCore(config, 0, options)
                return
            }

            val builder = Builder()
                .setSession(options.remark)
                .setMtu(options.mtu)
                .addAddress(TUN_IPV4, 30)
                .addRoute("0.0.0.0", 0)
                .addDnsServer(TUN_DNS)
            // Always capture IPv6 so it cannot leak around the tunnel; the core
            // decides whether IPv6 is actually used (see the DNS queryStrategy).
            builder.addAddress(TUN_IPV6, 126).addRoute("::", 0)
            applyPerAppRules(builder, options)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                builder.setMetered(false)
                if (options.appendHttpProxy) {
                    builder.setHttpProxy(
                        ProxyInfo.buildDirectProxy("127.0.0.1", LOCAL_HTTP_PROXY_PORT),
                    )
                }
            }
            builder.setConfigureIntent(openAppIntent())

            val fd = builder.establish()
                ?: throw IllegalStateException("VPN permission was not granted")
            tun = fd

            startCore(config, fd.fd, options)
        } catch (e: Exception) {
            if (stopRequested) {
                shutdownCore() // stopVpn, queued next, finishes the stop
                return
            }
            Log.e(TAG, "Failed to start VPN", e)
            fail(e.message ?: e.toString())
        }
    }

    private fun startCore(config: String, tunFd: Int, options: ConfigStore.Options) {
        val params = JSONObject()
            .put("config", JSONObject(config))
            .put("tunFd", tunFd)
            .put("verify", options.verifyConnection)

        options.sshConfig?.takeIf { it.isNotEmpty() }?.let { params.put("ssh", JSONObject(it)) }

        options.controlled?.let { controlled ->
            val launch = JSONObject(controlled)
            val name = launch.optString("name")
            val key = when (name) {
                "psiphon", "tor" -> name
                else -> throw IllegalStateException("Unknown controlled core: $name")
            }
            launch.remove("name")
            params.put(key, launch)
        }

        CoreManager.invoke("vpn.start", params)
        // The events thread goes first: if watching the network fails, shutdownCore still finds
        // it and waits for it, so no event of this connection is left for the next one.
        startVpnEvents(options)
        if (options.verifyConnection) watchNetwork(options)
    }

    /** Runs for the first `connected` event of a connection. */
    private fun onCoreStarted(options: ConfigStore.Options) {
        if (stopRequested) return
        remark = options.remark
        startTicker()
    }

    /** Tells Go the network under the connection changed; Go checks the connection again. */
    private fun notifyNetworkChanged() {
        if (stopRequested) return
        try {
            CoreManager.invoke("vpn.networkChanged")
        } catch (e: Exception) {
            Log.w(TAG, "Telling the core about a network change failed", e)
        }
    }

    /** Polls the whole-VPN event stream, started by startCore after vpn.start. */
    private fun startVpnEvents(options: ConfigStore.Options) {
        val generation = connectionGeneration
        val thread = Thread({
            while (true) {
                val events = try {
                    CoreManager.invoke("vpn.poll", JSONObject().put("timeoutMs", 1000))
                        .optJSONArray("events") ?: JSONArray()
                } catch (e: Exception) {
                    break
                }
                var disconnected = false
                for (i in 0 until events.length()) {
                    val event = events.optJSONObject(i) ?: continue
                    dispatchToWorker { applyVpnEvent(options, event, generation) }
                    if (event.optString("state") == "disconnected") {
                        disconnected = true
                        break
                    }
                }
                if (disconnected) break
            }
        }, "vpn-events")
        eventsThread = thread
        thread.start()
    }

    private fun applyVpnEvent(options: ConfigStore.Options, event: JSONObject, generation: Long) {
        // Events queued before the current connection started (its predecessor's teardown).
        if (generation != connectionGeneration) return
        val detail = event.optString("detail").takeIf {
            event.has("detail") && !event.isNull("detail") && it.isNotEmpty()
        }
        when (event.optString("state")) {
            "connecting" -> {
                // After a stop the UI already shows DISCONNECTING; a late check event must not undo it.
                if (stopRequested) return
                CoreManager.setState(CoreManager.State.CONNECTING)
                CoreManager.setDetail(detail)
                notify(buildNotification(options.remark, connected = false))
            }
            "connected" -> {
                if (stopRequested) return
                if (!vpnConnectedHandled) {
                    vpnConnectedHandled = true
                    onCoreStarted(options)
                }
                CoreManager.setState(CoreManager.State.CONNECTED)
                CoreManager.setDetail(detail)
                notify(buildNotification(options.remark, connected = true))
            }
            "disconnecting" -> Unit
            "disconnected" -> {
                if (!stopRequested) {
                    val error = event.optString("error").takeIf {
                        event.has("error") && !event.isNull("error")
                    } ?: "Connection ended"
                    fail(error)
                }
            }
        }
    }

    private fun dispatchToWorker(action: () -> Unit) {
        try {
            worker.execute(action)
        } catch (e: RejectedExecutionException) {
            if (!stopRequested) Log.w(TAG, "VPN worker rejected an action", e)
        }
    }

    private fun watchNetwork(options: ConfigStore.Options) {
        val manager = getSystemService(ConnectivityManager::class.java)
        val physicalNetworks = PhysicalNetworks(
            manager.allNetworks.mapNotNull { network ->
                val caps = manager.getNetworkCapabilities(network)
                if (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) != true ||
                    !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) {
                    null
                } else {
                    network to manager.getLinkProperties(network)?.let(::NetworkLinkSnapshot)
                }
            }.toMap()
        )
        val physicalCallback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                dispatchToWorker {
                    if (physicalNetworkCallback !== this) return@dispatchToWorker
                    if (physicalNetworks.available(network) && options.verifyConnection) notifyNetworkChanged()
                }
            }

            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                val snapshot = NetworkLinkSnapshot(properties)
                dispatchToWorker {
                    if (physicalNetworkCallback !== this) return@dispatchToWorker
                    if (physicalNetworks.linkChanged(network, snapshot) && options.verifyConnection) notifyNetworkChanged()
                }
            }

            override fun onLost(network: Network) {
                dispatchToWorker {
                    if (physicalNetworkCallback !== this) return@dispatchToWorker
                    if (physicalNetworks.lost(network) && options.verifyConnection) notifyNetworkChanged()
                }
            }
        }
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        physicalNetworkCallback = physicalCallback
        try {
            manager.registerNetworkCallback(request, physicalCallback)
        } catch (e: RuntimeException) {
            physicalNetworkCallback = null
            throw IllegalStateException("Cannot monitor underlying network changes", e)
        }
        val active = manager.activeNetwork
        if (active != null && manager.getNetworkCapabilities(active)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) != true) {
            defaultNetwork = active
            defaultLinkProperties = manager.getLinkProperties(active)?.let(::NetworkLinkSnapshot)
        }
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (manager.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) return
                dispatchToWorker {
                    if (networkCallback !== this || defaultNetwork == network) return@dispatchToWorker
                    defaultNetwork = network
                    defaultLinkProperties = null
                    if (options.verifyConnection) notifyNetworkChanged()
                }
            }

            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                dispatchToWorker {
                    if (networkCallback !== this || defaultNetwork != network) return@dispatchToWorker
                    val previous = defaultLinkProperties
                    val current = NetworkLinkSnapshot(properties)
                    defaultLinkProperties = current
                    if (previous != null && previous != current && options.verifyConnection) {
                        notifyNetworkChanged()
                    }
                }
            }

            override fun onLost(network: Network) {
                dispatchToWorker {
                    if (networkCallback !== this || defaultNetwork != network) return@dispatchToWorker
                    defaultNetwork = null
                    defaultLinkProperties = null
                    if (options.verifyConnection) notifyNetworkChanged()
                }
            }
        }
        networkCallback = callback
        try {
            manager.registerDefaultNetworkCallback(callback)
        } catch (e: RuntimeException) {
            networkCallback = null
            throw IllegalStateException("Cannot monitor network changes", e)
        }
    }

    /** Unregisters the network callbacks (the connection check itself is Go's). */
    private fun stopNetworkWatch() {
        networkCallback?.let {
            getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it)
        }
        physicalNetworkCallback?.let {
            getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it)
        }
        networkCallback = null
        physicalNetworkCallback = null
        defaultNetwork = null
        defaultLinkProperties = null
    }

    private fun applyPerAppRules(builder: Builder, options: ConfigStore.Options) {
        val apps = options.apps.filter { it != packageName }
        // Our own traffic (the core's outbound sockets) must never enter the tunnel.
        if (options.perAppMode == "include" && apps.isNotEmpty()) {
            apps.forEach { addApp { builder.addAllowedApplication(it) } }
        } else {
            builder.addDisallowedApplication(packageName)
            if (options.perAppMode == "exclude") {
                apps.forEach { addApp { builder.addDisallowedApplication(it) } }
            }
        }
    }

    private inline fun addApp(block: () -> Unit) {
        try {
            block()
        } catch (e: PackageManager.NameNotFoundException) {
            // App was uninstalled since it was selected; skip it.
        }
    }

    private fun stopVpn() {
        if (CoreManager.state == CoreManager.State.DISCONNECTED) {
            stopSelfCompat()
            return
        }
        CoreManager.setState(CoreManager.State.DISCONNECTING)
        shutdownCore()
        CoreManager.setState(CoreManager.State.DISCONNECTED)
        stopSelfCompat()
    }

    private fun fail(message: String) {
        shutdownCore()
        CoreManager.setState(CoreManager.State.DISCONNECTED, message)
        stopSelfCompat()
    }

    private fun startTicker() {
        TrafficMeter.reset()
        tick?.cancel(false)
        tick = ticker.scheduleWithFixedDelay({
            if (CoreManager.state != CoreManager.State.CONNECTED &&
                CoreManager.state != CoreManager.State.CONNECTING) return@scheduleWithFixedDelay
            TrafficMeter.sample()
            notify(buildNotification(remark, connected = CoreManager.state == CoreManager.State.CONNECTED))
        }, 1, 1, TimeUnit.SECONDS)
    }

    private fun shutdownCore() {
        stopNetworkWatch()
        tick?.cancel(false)
        tick = null
        TrafficMeter.reset()
        try {
            CoreManager.invoke("vpn.stop")
        } catch (e: Exception) {
            Log.w(TAG, "Stopping VPN core failed", e)
        }
        // Go queues the old connection's events before vpn.stop returns. The thread polling them
        // must be gone before a new connection starts, or the two would take each other's events.
        val events = eventsThread
        if (events != null && events !== Thread.currentThread()) {
            try {
                events.join(EVENTS_JOIN_TIMEOUT_MS)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
            }
            if (events.isAlive) {
                Log.w(TAG, "The previous connection's event thread did not end")
            } else if (eventsThread === events) {
                eventsThread = null
            }
        }
        BrowserDialer.stop()
        try {
            tun?.close()
        } catch (e: Exception) {
            Log.w(TAG, "Closing tun failed", e)
        }
        tun = null
    }

    private fun stopSelfCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    // region notification

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun notify(notification: Notification) {
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification)
    }

    private fun buildNotification(remark: String, connected: Boolean): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "VPN status", NotificationManager.IMPORTANCE_LOW)
                )
            }
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, BpbVpnService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        if (connected) {
            // Proxy line when collapsed; proxy and direct when expanded.
            val rate = TrafficMeter.rate
            val proxy = "Proxy  ↑ ${TrafficMeter.format(rate.proxyUp)}/s  ↓ ${TrafficMeter.format(rate.proxyDown)}/s"
            val direct = "Direct  ↑ ${TrafficMeter.format(rate.directUp)}/s  ↓ ${TrafficMeter.format(rate.directDown)}/s"
            builder
                .setContentText(proxy)
                .setStyle(Notification.BigTextStyle().bigText("$proxy\n$direct"))
                // Live connection timer in the header: "BPB · Worker · 01:23".
                .setWhen(CoreManager.connectedAt)
                .setUsesChronometer(true)
        } else {
            val label = if (CoreManager.connectedAt > 0) "Reconnecting" else "Connecting"
            val detail = CoreManager.detail
            builder.setContentText(if (detail == null) "$label…" else "$label · $detail")
        }

        // No title: the header (app name · mode · timer) already says it all.
        return builder
            .setSmallIcon(R.drawable.ic_stat_vpn)
            .setSubText(remark)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(connected)
            .setContentIntent(openAppIntent())
            .addAction(Notification.Action.Builder(null, "Disconnect", stopIntent).build())
            .build()
    }

    private fun openAppIntent(): PendingIntent = PendingIntent.getActivity(
        this, 0,
        Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    // endregion
}
