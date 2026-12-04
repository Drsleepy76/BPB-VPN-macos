package main

import (
	"fmt"
	"os"
)

func main() {
	output := os.Stdout
	os.Stdout = os.Stderr
	if len(os.Args) != 1 {
		fmt.Fprintln(os.Stderr, "invalid arguments")
		os.Exit(1)
	}
	if err := run(os.Stdin, output); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
