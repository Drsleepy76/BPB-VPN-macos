// Package logs is the app's log files (Xray, Tor, Psiphon), written by the core in batches and
// read as a tail, so Android and Windows keep and show them the same way.
package logs

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
)

// Names are the logs: one file each, "<name>.log", in the store's directory.
var Names = []string{"xray", "tor", "psiphon"}

const defaultReadBytes = 64 * 1024

// Store keeps the logs in one directory. It is safe for concurrent use: a batch passed to Append
// is never interleaved with another.
type Store struct {
	dir string
	mu  sync.Mutex
}

// New returns a store for the directory dir, which must be an absolute path. Clear and Append
// create it.
func New(dir string) (*Store, error) {
	if dir == "" || !filepath.IsAbs(dir) {
		return nil, errors.New("log directory must be an absolute path")
	}
	return &Store{dir: dir}, nil
}

// Path is the absolute path of the log called name.
func (s *Store) Path(name string) (string, error) {
	if !slices.Contains(Names, name) {
		return "", fmt.Errorf("unknown log %q", name)
	}
	return filepath.Join(s.dir, name+".log"), nil
}

// Clear creates the directory and empties every log.
func (s *Store) Clear() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := os.MkdirAll(s.dir, 0o755); err != nil {
		return err
	}
	var errs []error
	for _, name := range Names {
		if err := os.WriteFile(filepath.Join(s.dir, name+".log"), nil, 0o644); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// Append adds the lines to the log in one write, each followed by a line break, in order.
func (s *Store) Append(name string, lines []string) error {
	path, err := s.Path(name)
	if err != nil {
		return err
	}
	if len(lines) == 0 {
		return nil
	}
	var batch strings.Builder
	for _, line := range lines {
		batch.WriteString(line)
		batch.WriteByte('\n')
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := os.MkdirAll(s.dir, 0o755); err != nil {
		return err
	}
	file, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	_, err = file.WriteString(batch.String())
	return errors.Join(err, file.Close())
}

// Status appends one line of the app's own, in Xray's line format: the time in UTC, [App], the
// message.
func (s *Store) Status(name, message string) error {
	line := time.Now().UTC().Format("2006/01/02 15:04:05.000000") + " [App] " + message
	return s.Append(name, []string{line})
}

// Read returns the last maxBytes of the log (65536 when maxBytes <= 0), from the start of a line:
// when it cuts into the file, the partial first line is left out. A log that does not exist is "".
func (s *Store) Read(name string, maxBytes int) (string, error) {
	path, err := s.Path(name)
	if err != nil {
		return "", err
	}
	if maxBytes <= 0 {
		maxBytes = defaultReadBytes
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	file, err := os.Open(path)
	if errors.Is(err, fs.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return "", err
	}
	size := info.Size()
	offset := max(size-int64(maxBytes), 0)
	// One byte more than wanted, to tell whether the tail starts at a line.
	start := max(offset-1, 0)
	data := make([]byte, size-start)
	n, err := file.ReadAt(data, start)
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	data = data[:n]
	if offset > 0 && len(data) > 0 {
		if data[0] == '\n' {
			data = data[1:]
		} else if i := bytes.IndexByte(data, '\n'); i >= 0 {
			data = data[i+1:]
		} else {
			return "", nil
		}
	}
	return string(data), nil
}

// Sizes is the size in bytes of every log, 0 for one that does not exist.
func (s *Store) Sizes() (map[string]int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sizes := make(map[string]int64, len(Names))
	for _, name := range Names {
		info, err := os.Stat(filepath.Join(s.dir, name+".log"))
		switch {
		case err == nil:
			sizes[name] = info.Size()
		case errors.Is(err, fs.ErrNotExist):
			sizes[name] = 0
		default:
			return nil, err
		}
	}
	return sizes, nil
}
