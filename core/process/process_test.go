package process

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
)

func TestLineWriterLines(t *testing.T) {
	tests := []struct {
		name   string
		writes [][]byte
		want   []string
	}{
		{
			name:   "several lines in one write",
			writes: [][]byte{[]byte("one\ntwo\nthree\n")},
			want:   []string{"one", "two", "three"},
		},
		{
			name:   "line split across two writes",
			writes: [][]byte{[]byte("hel"), []byte("lo\n")},
			want:   []string{"hello"},
		},
		{
			name:   "split and multiple lines preserve order",
			writes: [][]byte{[]byte("first\nsec"), []byte("ond\nthird\n")},
			want:   []string{"first", "second", "third"},
		},
		{
			name:   "empty line",
			writes: [][]byte{[]byte("a\n\nb\n")},
			want:   []string{"a", "", "b"},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var got []string
			w := &lineWriter{emit: func(line string) {
				got = append(got, line)
			}}
			for _, p := range tc.writes {
				n, err := w.Write(p)
				if err != nil {
					t.Fatalf("Write(%q) error = %v", p, err)
				}
				if n != len(p) {
					t.Fatalf("Write(%q) = %d, want %d", p, n, len(p))
				}
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got lines %q, want %q", got, tc.want)
			}
		})
	}
}

func TestLineWriterCRLF(t *testing.T) {
	tests := []struct {
		name  string
		input []byte
		want  []string
	}{
		{
			name:  "trims trailing CR",
			input: []byte("alpha\r\nbeta\r\n"),
			want:  []string{"alpha", "beta"},
		},
		{
			name:  "keeps interior CR",
			input: []byte("foo\rbar\r\nbaz\rqux\n"),
			want:  []string{"foo\rbar", "baz\rqux"},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var got []string
			w := &lineWriter{emit: func(line string) {
				got = append(got, line)
			}}
			if _, err := w.Write(tc.input); err != nil {
				t.Fatalf("Write error = %v", err)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got lines %q, want %q", got, tc.want)
			}
		})
	}
}

func TestLineWriterFlush(t *testing.T) {
	t.Run("empty buffer delivers nothing", func(t *testing.T) {
		var got []string
		w := &lineWriter{emit: func(line string) {
			got = append(got, line)
		}}
		w.flush()
		if len(got) != 0 {
			t.Fatalf("got lines %q, want none", got)
		}
	})

	t.Run("partial last line delivered once on flush", func(t *testing.T) {
		var got []string
		w := &lineWriter{emit: func(line string) {
			got = append(got, line)
		}}
		if _, err := w.Write([]byte("line1\npartial\r")); err != nil {
			t.Fatalf("Write error = %v", err)
		}
		if want := []string{"line1"}; !reflect.DeepEqual(got, want) {
			t.Fatalf("before flush got %q, want %q", got, want)
		}

		w.flush()
		if want := []string{"line1", "partial"}; !reflect.DeepEqual(got, want) {
			t.Fatalf("after first flush got %q, want %q", got, want)
		}

		w.flush()
		if want := []string{"line1", "partial"}; !reflect.DeepEqual(got, want) {
			t.Fatalf("after second flush got %q, want %q", got, want)
		}
	})
}

func TestLineWriterLongLine(t *testing.T) {
	pattern := []byte("0123456789abcdef")
	targetLen := maxLine*2 + 123
	input := bytes.Repeat(pattern, targetLen/len(pattern)+1)[:targetLen]

	var got []string
	w := &lineWriter{emit: func(line string) {
		got = append(got, line)
	}}
	if _, err := w.Write(input); err != nil {
		t.Fatalf("Write error = %v", err)
	}
	w.flush()

	if len(got) < 2 {
		t.Fatalf("got %d piece(s), want multiple pieces", len(got))
	}
	for i, piece := range got {
		if len(piece) > maxLine {
			t.Fatalf("piece %d has length %d > maxLine (%d)", i, len(piece), maxLine)
		}
	}
	if joined := strings.Join(got, ""); joined != string(input) {
		t.Fatalf("joined length = %d, want %d; content matches = %v", len(joined), len(input), joined == string(input))
	}
}

func TestStartErrors(t *testing.T) {
	tests := []struct {
		name string
		opts Options
	}{
		{
			name: "empty path",
			opts: Options{},
		},
		{
			name: "nonexistent path",
			opts: Options{Path: filepath.Join(t.TempDir(), "does-not-exist")},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			p, err := Start(tc.opts)
			if err == nil {
				t.Fatalf("Start(%+v) error = nil, want error", tc.opts)
			}
			if p != nil {
				t.Fatalf("Start(%+v) process = %v, want nil", tc.opts, p)
			}
		})
	}
}

func TestGoResolverEnvNonWindows(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("non-Windows behavior")
	}
	if env := GoResolverEnv(); env != nil {
		t.Fatalf("GoResolverEnv() = %v, want nil", env)
	}
}

func TestGoResolverEnvWindows(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows-only behavior")
	}

	tests := []struct {
		name     string
		unset    bool
		godebug  string
		wantItem string
	}{
		{
			name:     "unset GODEBUG",
			unset:    true,
			wantItem: "GODEBUG=netdns=go",
		},
		{
			name:     "existing GODEBUG without netdns",
			godebug:  "http2debug=1",
			wantItem: "GODEBUG=http2debug=1,netdns=go",
		},
		{
			name:     "existing GODEBUG with netdns=cgo",
			godebug:  "netdns=cgo",
			wantItem: "GODEBUG=netdns=cgo",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("GODEBUG", tc.godebug)
			if tc.unset {
				if err := os.Unsetenv("GODEBUG"); err != nil {
					t.Fatalf("os.Unsetenv(GODEBUG) error = %v", err)
				}
			}

			env := GoResolverEnv()
			var godebugEntries []string
			for _, entry := range env {
				if len(entry) >= len("GODEBUG=") && strings.EqualFold(entry[:len("GODEBUG=")], "GODEBUG=") {
					godebugEntries = append(godebugEntries, entry)
				}
			}
			if len(godebugEntries) != 1 || godebugEntries[0] != tc.wantItem {
				t.Fatalf("GODEBUG entries = %q, want [%q]", godebugEntries, tc.wantItem)
			}
		})
	}
}
