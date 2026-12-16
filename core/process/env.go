package process

import (
	"os"
	"runtime"
	"strings"
)

// GoResolverEnv is the core's environment with GODEBUG=netdns=go added on Windows, where WinTun
// hijacks the system resolver of a program that routing lets bypass the tunnel (Psiphon, a Go
// program, then resolves by itself). Elsewhere it is nil, which is the core's own environment.
func GoResolverEnv() []string {
	if runtime.GOOS != "windows" {
		return nil
	}
	const name = "GODEBUG="
	env := os.Environ()
	for i, entry := range env {
		if len(entry) >= len(name) && strings.EqualFold(entry[:len(name)], name) {
			switch {
			case entry[len(name):] == "":
				env[i] = name + "netdns=go"
			case !strings.Contains(entry, "netdns="):
				env[i] = entry + ",netdns=go"
			}
			return env
		}
	}
	return append(env, name+"netdns=go")
}
