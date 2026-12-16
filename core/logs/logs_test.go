package logs

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
)

func newStore(t *testing.T) *Store {
	t.Helper()
	store, err := New(filepath.Join(t.TempDir(), "logs"))
	if err != nil {
		t.Fatal(err)
	}
	return store
}

func TestNewRequiresAnAbsoluteDirectory(t *testing.T) {
	for _, dir := range []string{"", "logs", filepath.Join("a", "b")} {
		if _, err := New(dir); err == nil {
			t.Errorf("New(%q) succeeded", dir)
		}
	}
}

func TestPathRejectsUnknownNames(t *testing.T) {
	store := newStore(t)
	for _, name := range []string{"", "other", "../xray", "xray.log"} {
		if _, err := store.Path(name); err == nil {
			t.Errorf("Path(%q) succeeded", name)
		}
	}
	path, err := store.Path("tor")
	if err != nil || filepath.Base(path) != "tor.log" {
		t.Fatalf("Path(tor) = %q, %v", path, err)
	}
}

func TestAppendWritesLinesInOrder(t *testing.T) {
	store := newStore(t)
	if err := store.Append("tor", []string{"a", "b"}); err != nil {
		t.Fatal(err)
	}
	if err := store.Append("tor", []string{"c"}); err != nil {
		t.Fatal(err)
	}
	got, err := store.Read("tor", 0)
	if err != nil || got != "a\nb\nc\n" {
		t.Fatalf("Read = %q, %v", got, err)
	}
}

func TestAppendRejectsUnknownNames(t *testing.T) {
	if err := newStore(t).Append("other", []string{"a"}); err == nil {
		t.Fatal("Append to an unknown log succeeded")
	}
}

func TestAppendWithNoLinesCreatesNothing(t *testing.T) {
	store := newStore(t)
	if err := store.Append("tor", nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(store.dir); !os.IsNotExist(err) {
		t.Fatalf("the directory exists: %v", err)
	}
}

func TestReadOfAMissingLogIsEmpty(t *testing.T) {
	got, err := newStore(t).Read("xray", 0)
	if err != nil || got != "" {
		t.Fatalf("Read = %q, %v", got, err)
	}
}

// numbered is line i: exactly 99 bytes, so 100 with its line break.
func numbered(i int) string { return fmt.Sprintf("%099d", i) }

func TestReadReturnsWholeLinesFromTheTail(t *testing.T) {
	store := newStore(t)
	lines := make([]string, 200)
	for i := range lines {
		lines[i] = numbered(i)
	}
	if err := store.Append("xray", lines); err != nil {
		t.Fatal(err)
	}

	// The tail starts exactly at a line: all ten lines are whole.
	got, err := store.Read("xray", 1000)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1000 || !strings.HasPrefix(got, numbered(190)+"\n") || !strings.HasSuffix(got, numbered(199)+"\n") {
		t.Fatalf("tail = %d bytes, from %.12q to %.12q", len(got), got, got[len(got)-13:])
	}

	// The tail starts inside a line: that line is left out.
	got, err = store.Read("xray", 950)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 900 || !strings.HasPrefix(got, numbered(191)+"\n") || !strings.HasSuffix(got, numbered(199)+"\n") {
		t.Fatalf("tail = %d bytes, from %.12q", len(got), got)
	}
}

func TestReadWithMoreThanTheFileHasReturnsAll(t *testing.T) {
	store := newStore(t)
	if err := store.Append("psiphon", []string{"one", "two"}); err != nil {
		t.Fatal(err)
	}
	got, err := store.Read("psiphon", 1<<20)
	if err != nil || got != "one\ntwo\n" {
		t.Fatalf("Read = %q, %v", got, err)
	}
}

func TestReadOfALongLineWithoutABreakIsEmpty(t *testing.T) {
	store := newStore(t)
	if err := store.Append("tor", []string{strings.Repeat("x", 500)}); err != nil {
		t.Fatal(err)
	}
	got, err := store.Read("tor", 100)
	if err != nil || got != "" {
		t.Fatalf("Read = %q, %v", got, err)
	}
}

func TestClearEmptiesTheLogsAndCreatesTheDirectory(t *testing.T) {
	store := newStore(t)
	if err := store.Clear(); err != nil {
		t.Fatal(err)
	}
	if err := store.Append("tor", []string{"a"}); err != nil {
		t.Fatal(err)
	}
	if err := store.Clear(); err != nil {
		t.Fatal(err)
	}
	if got, _ := store.Read("tor", 0); got != "" {
		t.Fatalf("Read after Clear = %q", got)
	}
	sizes, err := store.Sizes()
	if err != nil || len(sizes) != len(Names) {
		t.Fatalf("Sizes = %v, %v", sizes, err)
	}
	for name, size := range sizes {
		if size != 0 {
			t.Errorf("%s is %d bytes after Clear", name, size)
		}
	}
}

func TestSizes(t *testing.T) {
	store := newStore(t)
	if err := store.Append("xray", []string{"ab", "cde"}); err != nil {
		t.Fatal(err)
	}
	sizes, err := store.Sizes()
	if err != nil {
		t.Fatal(err)
	}
	if len(sizes) != 3 || sizes["xray"] != 7 || sizes["tor"] != 0 || sizes["psiphon"] != 0 {
		t.Fatalf("Sizes = %v", sizes)
	}
}

func TestStatusUsesXraysLineFormat(t *testing.T) {
	store := newStore(t)
	if err := store.Status("tor", "hello"); err != nil {
		t.Fatal(err)
	}
	got, _ := store.Read("tor", 0)
	if !regexp.MustCompile(`^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\.\d{6} \[App\] hello\n$`).MatchString(got) {
		t.Fatalf("line = %q", got)
	}
}

func TestConcurrentBatchesStayTogether(t *testing.T) {
	store := newStore(t)
	const writers, perBatch = 8, 50
	var wg sync.WaitGroup
	for w := 0; w < writers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			lines := make([]string, perBatch)
			for i := range lines {
				lines[i] = fmt.Sprintf("w%d-%d", w, i)
			}
			if err := store.Append("psiphon", lines); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()

	got, err := store.Read("psiphon", 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(got, "\n"), "\n")
	if len(lines) != writers*perBatch {
		t.Fatalf("got %d lines", len(lines))
	}
	seen := map[string]bool{}
	for start := 0; start < len(lines); start += perBatch {
		writer, _, _ := strings.Cut(lines[start], "-")
		seen[writer] = true
		for i := 0; i < perBatch; i++ {
			if want := fmt.Sprintf("%s-%d", writer, i); lines[start+i] != want {
				t.Fatalf("line %d = %q, want %q", start+i, lines[start+i], want)
			}
		}
	}
	if len(seen) != writers {
		t.Fatalf("batches seen: %v", seen)
	}
}
