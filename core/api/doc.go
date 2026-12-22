// Package api is the BPB core's public surface, the same on every platform. A client sends one
// JSON request and gets one JSON response:
//
//	{"id": 1, "method": "xray.start", "params": {...}}
//	{"id": 1, "success": true, "data": {...}}
//	{"id": 1, "success": false, "error": "..."}
//
// "id" is optional and echoed back, so a client with several requests in flight can match the
// responses to them (they are answered as they finish, not in order). Unknown fields are
// rejected.
//
// The core is reached through [Core.Invoke] (gomobile binds this package for Android, see
// scripts/build_core.py) or through [Core.Serve], one request per line on stdin and one response
// per line on stdout (the desktop executable, see cmd/bpb-core). Only the transport differs.
//
// Methods:
//
//	core.init {assetDir, logDir?}            assetDir: directory of geoip.dat, geosite.dat and
//	                                         certificates. logDir: where the logs (xray.log,
//	                                         psiphon.log, tor.log) are kept; vpn.start needs it.
//	                                         Both are absolute paths. Call it first.
//	core.version                             {xray}
//	xray.start {config, tunFd?, verify?}     Starts Xray from the JSON config {running}. tunFd is
//	                                         the TUN device the platform opened (Android); without
//	                                         it a TUN inbound needs administrator rights, since
//	                                         Xray creates the device. verify probes the proxy
//	                                         while starting.
//	xray.stop                                {running}
//	xray.state                               {running}
//	xray.delay {url?}                        {delay} in ms, through the running instance
//	xray.myip {url}                          {ip, country_code, organization_name?}
//	xray.traffic                             {proxyUp, proxyDown, directUp, directDown}: bytes since
//	                                         the last call (the counters reset on every read, so
//	                                         there must be one reader)
//	xray.browserDialer {address}             Browser dialer's listen address, "" turns it off
//	ssh.start {host, port, user, password?, privateKey?, passphrase?, hostKey?,
//	           keepAliveInterval?, tcpKeepAliveInterval?}
//	                                         Starts the SSH exit, a SOCKS proxy on
//	                                         127.0.0.1:1080 that an Xray outbound connects to. Start
//	                                         it before Xray; it runs until ssh.stop. {running}
//	ssh.stop                                 {running}
//	ssh.state                                {running}
//	ssh.hostKey                              {hostKey} for the app to remember, "" if none yet
//	snispoof.start {listen, connect, sni, method?}
//	                                         Starts the SNI spoofing forwarder from listen to
//	                                         connect, which an Xray outbound dials. Needs
//	                                         administrator/root rights. Start it before Xray; it
//	                                         runs until snispoof.stop. {running}
//	snispoof.stop                            {running}
//	snispoof.state                           {running}
//	psiphon.start {binary, dataDir, config} Runs Psiphon: {session, running}. binary and dataDir
//	                                         are absolute paths. config is the complete Psiphon
//	                                         config object, generated ready-made by the app; the
//	                                         core writes it unchanged to dataDir/config.json and
//	                                         runs binary -config .... Start after Xray when
//	                                         Psiphon is used as an upstream core; stop before
//	                                         Xray. Returns at once; poll for events.
//	psiphon.stop                             {running}: ends Psiphon and waits for it
//	psiphon.state                            {running, session?}
//	psiphon.poll {session, timeoutMs, max?}  {events, ended}: like tor.poll
//	tor.start {binary, dataDir, torrc, controlPort, cookiePath, workingDir?}
//	                                         Runs Tor: {session, running}. binary/dataDir/cookiePath
//	                                         are absolute paths; cookiePath is control_auth_cookie in
//	                                         the DataDirectory the torrc names. torrc is the
//	                                         complete torrc text, generated ready-made by the app;
//	                                         the core writes it to dataDir/torrc, with the core's
//	                                         own process as __OwningControllerProcess so Tor exits
//	                                         with it, and runs binary -f .... The core logs in to
//	                                         the control port and issues TAKEOWNERSHIP too. An
//	                                         error Tor cannot go on after (its bridge transport
//	                                         does not start, the control port refuses the core)
//	                                         ends it. workingDir is used when bridges need a
//	                                         specific executable dir. Start after Xray when Tor is
//	                                         used as an upstream core; stop before Xray. Returns at
//	                                         once; poll for events.
//	tor.stop                                 {running}: ends Tor and waits for it
//	tor.state                                {running, session?}
//	tor.poll {session, timeoutMs, max?}      {events, ended}: up to max (default 256) events of the
//	                                         session, waiting up to timeoutMs (at most 5000) for
//	                                         the first; ended is true once the session is over and
//	                                         read to its end, or unknown. One reader per session.
//	                                         An event is {type, line?, detail?, message?}:
//	                                           log     line: one line of the program's output
//	                                           detail  detail: what it is doing, "" for nothing
//	                                           status  message: the core's own status line
//	                                           ready   connected and serving
//	                                           error   message: an error it reported
//	                                           exited  the last event; message says why, "" when
//	                                                   stop ended it
//	vpn.start {config, tunFd?, verify?, ssh?, psiphon?, tor?, sniSpoof?}
//	                                         Runs a whole connection and returns at once: SSH (ssh,
//	                                         the ssh.start params), then Xray (config and tunFd as
//	                                         in xray.start; its log goes to the xray log), then the
//	                                         exit (psiphon or tor, the start params of that core;
//	                                         at most one). verify makes the core check the
//	                                         connection once it is up, with retries after 2, 4, 8,
//	                                         16, then 30 seconds: the state stays connecting, with
//	                                         the detail "Checking connection…" or "Failed
//	                                         · Retrying…", until a check passes, and a failed check
//	                                         never ends the connection. Needs logDir and empties the
//	                                         logs. Every stage ends at once when vpn.stop is
//	                                         called. The psiphon.* and tor.* methods stay for
//	                                         running one of them alone (the setup wizard).
//	vpn.stop                                 Disconnects, whatever the stage, and returns when
//	                                         everything is torn down. The disconnecting event is
//	                                         queued first.
//	vpn.state                                The latest event, see vpn.poll
//	vpn.poll {timeoutMs, max?}               {events}: up to max (default 256) events, waiting up
//	                                         to timeoutMs (at most 5000) for the first. An event is
//	                                         {state, error?, detail?, connectedAt?}: state is
//	                                         connecting, connected, disconnecting or disconnected;
//	                                         error says why it disconnected; detail is what the
//	                                         exit is doing; connectedAt is Unix milliseconds.
//	vpn.networkChanged                       {}: the network under the connection changed (Wi-Fi to
//	                                         mobile data, say). The core checks the connection
//	                                         again after 500 ms; it shows as connecting, then
//	                                         connected again. Does nothing when no connection
//	                                         runs, it has no verify, or the first check has not
//	                                         started yet.
//	geo.cidrs {code}                         {cidrs} of a geoip.dat category
//	dns.check {...}                          Result of a DNS server check
//	ech.gateway                              Starts the local ECH gateway
//	scanner.start {...options}               Starts a scan (not while Xray runs)
//	scanner.pause / scanner.resume / scanner.stop
//	scanner.state                            {running}
//	events.poll {timeoutMs}                  {event}: the next scanner event, or null after the
//	                                         timeout (at most 5000)
package api
