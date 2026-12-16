// Command bpb-core is the core's executable front-end (scripts/build_core.py windows builds it as
// bpb-core.exe): the app starts it and talks to it over stdin and stdout, one JSON request or
// response per line (package api). It stops Xray and exits when stdin closes.
package main

import (
	"fmt"
	"os"

	"bpb/core/api"
)

func main() {
	// Responses go to the real stdout; whatever else prints to stdout (Xray's console log) goes to
	// stderr instead, so it cannot get into the protocol.
	output := os.Stdout
	os.Stdout = os.Stderr
	if len(os.Args) != 1 {
		fmt.Fprintln(os.Stderr, "invalid arguments")
		os.Exit(1)
	}
	if err := api.New().Serve(os.Stdin, output); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
