package api

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
	"sync"
)

const maxRequestBytes = 4 << 20

// Serve answers the requests on input, one JSON request per line, with one JSON response per
// line on output, until input ends. Requests run concurrently (a slow one does not hold up the
// others) and are answered as they finish: a client sends a request that depends on an
// earlier one only after that one's response. When input ends Serve stops controlled cores, Xray,
// SSH and the scan.
func (c *Core) Serve(input io.Reader, output io.Writer) error {
	var (
		pending  sync.WaitGroup
		mu       sync.Mutex
		writeErr error
	)
	reply := func(line []byte) {
		defer pending.Done()
		out := append([]byte(encode(c.handle(line))), '\n')
		mu.Lock()
		defer mu.Unlock()
		if _, err := output.Write(out); err != nil && writeErr == nil {
			writeErr = err
		}
	}

	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 4096), maxRequestBytes)
	for scanner.Scan() {
		pending.Add(1)
		go reply(bytes.Clone(scanner.Bytes()))
	}
	readErr := scanner.Err()

	// Ends pending polls, so waiting for the requests in flight is short; controlled cores and
	// Xray are stopped after them, so a start that was still running cannot outlive Serve.
	c.scan.CloseScan()
	c.psiphon.Cancel()
	c.tor.Cancel()
	c.endPolls()
	pending.Wait()
	closeErr := c.Close()

	var errs []error
	if readErr != nil {
		errs = append(errs, fmt.Errorf("read request: %w", readErr))
	}
	if writeErr != nil {
		errs = append(errs, fmt.Errorf("write response: %w", writeErr))
	}
	return errors.Join(append(errs, closeErr)...)
}
