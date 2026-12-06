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
// The core is reached through [Core.Invoke] (gomobile, see package mobile) or through
// [Core.Serve], one request per line on stdin and one response per line on stdout (the
// desktop executable, see package desktop). Only the transport differs.
//
// Methods:
//
//	core.init {assetDir}                     Directory of geoip.dat, geosite.dat and certificates
//	                                         (absolute path). Call it first.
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
//	geo.cidrs {code}                         {cidrs} of a geoip.dat category
//	dns.check {...}                          Result of a DNS server check
//	ech.gateway                              Starts the local ECH gateway
//	scanner.start {...options}               Starts a scan (not while Xray runs)
//	scanner.pause / scanner.resume / scanner.stop
//	scanner.state                            {running}
//	events.poll {timeoutMs}                  {event}: the next scanner event, or null after the
//	                                         timeout (at most 5000)
package api
