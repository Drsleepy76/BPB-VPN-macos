package process

import (
	"os"
	"path/filepath"
	"sync"
)

// Log appends lines to a log file the app reads. A nil *Log (no path given) does nothing, and
// a write error is dropped: a log must never stop the program it logs.
type Log struct {
	mu   sync.Mutex
	file *os.File
}

// OpenLog opens path for appending, creating it and its directory; "" gives a nil Log.
func OpenLog(path string) (*Log, error) {
	if path == "" {
		return nil, nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	file, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return nil, err
	}
	return &Log{file: file}, nil
}

// Line appends line and a line break.
func (l *Log) Line(line string) {
	if l == nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file != nil {
		_, _ = l.file.WriteString(line + "\n")
	}
}

// Close closes the file; later lines are dropped.
func (l *Log) Close() {
	if l == nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
}
