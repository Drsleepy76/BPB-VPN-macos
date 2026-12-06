// Package mobile is the core's gomobile front-end (scripts/build_core.py android builds it into
// core.aar): one function, with the request and response of package api.
package mobile

import "bpb/core/api"

var core = api.New()

// Invoke runs one request of package api, e.g. {"method":"core.version"}, and returns the JSON
// response. It is safe to call from several threads.
func Invoke(request string) string {
	return core.Invoke(request)
}
