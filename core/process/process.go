// Package process runs the external programs the core controls (Tor, Psiphon): one child
// process with its output delivered line by line, and a stop that never leaves it behind. It
// knows nothing about what the program is; the controllers (packages tor and psiphon) do.
package process

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"sync"
	"syscall"
	"time"
)

// pipeDrain bounds how long Wait lets the output of a finished process drain: a grandchild
// (Tor's pluggable transport) may still hold the pipes open.
const pipeDrain = 2 * time.Second

// maxLine is the longest line delivered whole; a longer one is delivered in pieces.
const maxLine = 1 << 20

// Options says what to run.
type Options struct {
	// Path is the program, an absolute path.
	Path string
	Args []string
	// Dir is the working directory ("" for the core's own).
	Dir string
	// Env is the environment, as "KEY=value" entries; nil is the core's own.
	Env []string
	// OnLine gets each line of stdout and stderr, without its line break. It may be called from
	// two goroutines at once.
	OnLine func(line string)
}

// Process is a running (or finished) child process.
type Process struct {
	cmd   *exec.Cmd
	stdin io.WriteCloser
	done  chan struct{}
	code  int
}

// Start runs the program, without a window on Windows.
func Start(o Options) (*Process, error) {
	if o.Path == "" {
		return nil, errors.New("no executable")
	}
	onLine := o.OnLine
	if onLine == nil {
		onLine = func(string) {}
	}
	out, errOut := &lineWriter{emit: onLine}, &lineWriter{emit: onLine}
	cmd := exec.Command(o.Path, o.Args...)
	cmd.Dir = o.Dir
	cmd.Env = o.Env
	cmd.Stdout = out
	cmd.Stderr = errOut
	cmd.WaitDelay = pipeDrain
	hideWindow(cmd)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("start %s: %w", o.Path, err)
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start %s: %w", o.Path, err)
	}
	p := &Process{cmd: cmd, stdin: stdin, done: make(chan struct{})}
	go func() {
		// An output error (ErrWaitDelay) does not change how the process ended.
		_ = cmd.Wait()
		out.flush()
		errOut.flush()
		if cmd.ProcessState != nil {
			p.code = cmd.ProcessState.ExitCode()
		} else {
			p.code = -1
		}
		close(p.done)
	}()
	return p, nil
}

// Pid is the child's process ID.
func (p *Process) Pid() int { return p.cmd.Process.Pid }

// Done is closed when the process has ended and its output has been delivered.
func (p *Process) Done() <-chan struct{} { return p.done }

// ExitCode is the exit code, valid once Done is closed.
func (p *Process) ExitCode() int { return p.code }

// Stop ends the process and waits for it: with closeStdin, by closing its stdin first (Psiphon
// exits when it closes); otherwise by asking it to terminate (SIGTERM; Windows has no such
// request, so it is killed). It is killed if it has not ended after grace. Stop returns an error
// only if even that did not end it.
func (p *Process) Stop(closeStdin bool, grace time.Duration) error {
	select {
	case <-p.done:
		return nil
	default:
	}
	if closeStdin {
		_ = p.stdin.Close()
	} else if err := p.cmd.Process.Signal(syscall.SIGTERM); err != nil {
		_ = p.cmd.Process.Kill()
	}
	if p.wait(grace) {
		return nil
	}
	_ = p.cmd.Process.Kill()
	if p.wait(5 * time.Second) {
		return nil
	}
	return errors.New("could not stop the process")
}

func (p *Process) wait(d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-p.done:
		return true
	case <-timer.C:
		return false
	}
}

// lineWriter splits what is written to it into lines.
type lineWriter struct {
	emit func(string)
	mu   sync.Mutex
	buf  []byte
}

func (w *lineWriter) Write(data []byte) (int, error) {
	w.mu.Lock()
	var lines []string
	w.buf = append(w.buf, data...)
	for {
		i := bytes.IndexByte(w.buf, '\n')
		if i < 0 {
			break
		}
		lines = append(lines, trimLine(w.buf[:i]))
		w.buf = w.buf[i+1:]
	}
	for len(w.buf) > maxLine {
		lines = append(lines, trimLine(w.buf[:maxLine]))
		w.buf = w.buf[maxLine:]
	}
	// Keep the remainder in its own array so the consumed lines can be freed.
	w.buf = append([]byte(nil), w.buf...)
	w.mu.Unlock()
	for _, line := range lines {
		w.emit(line)
	}
	return len(data), nil
}

// flush delivers a last line that had no line break.
func (w *lineWriter) flush() {
	w.mu.Lock()
	rest := w.buf
	w.buf = nil
	w.mu.Unlock()
	if len(rest) > 0 {
		w.emit(trimLine(rest))
	}
}

func trimLine(line []byte) string {
	return string(bytes.TrimSuffix(line, []byte("\r")))
}
