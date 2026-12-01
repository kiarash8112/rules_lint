// Command golangci_cacheprog is a GOLANGCI_LINT_CACHEPROG helper for Bazel.
//
// golangci-lint sends every cache get/put to this program. Entries live in
// plain directories, so Bazel can treat a package's fact store as a declared
// tree artifact:
//
//	facts action: golangci_cacheprog -dir=<declared output> -import-file=<dep stores>
//	lint action:  golangci_cacheprog -readonly -import-file=<own + dep stores>
//
// A get that no store can answer is a miss, so golangci-lint falls back to
// analyzing source. Missing facts are never treated as empty facts.
//
// Entries are deterministic (no timestamps), so the same inputs give the same
// store digest, which keeps Bazel's remote cache effective.
//
// Protocol: newline-delimited JSON over stdin/stdout, the same as GOCACHEPROG.
// See golangci-lint internal/go/cacheprog/cacheprog.go.
package main

import (
	"bufio"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Cmd, Request and Response mirror the cacheprog protocol types.
// They are copied because the original package is internal.
type Cmd string

const (
	CmdGet   Cmd = "get"
	CmdPut   Cmd = "put"
	CmdClose Cmd = "close"
)

type Request struct {
	ID       int64
	Command  Cmd
	ActionID []byte `json:",omitempty"`
	OutputID []byte `json:",omitempty"`
	BodySize int64  `json:",omitempty"`
}

type Response struct {
	ID            int64      `json:"ID"`
	Err           string     `json:",omitempty"`
	KnownCommands []Cmd      `json:",omitempty"`
	Miss          bool       `json:",omitempty"`
	OutputID      []byte     `json:",omitempty"`
	Size          int64      `json:",omitempty"`
	Time          *time.Time `json:",omitempty"` // never set: golangci-lint then uses "now"
	DiskPath      string     `json:",omitempty"`
}

// meta is what we store for each ActionID.
// It has no timestamp, so store contents depend only on inputs.
type meta struct {
	OutputID string `json:"output_id"` // hex
	Size     int64  `json:"size"`
}

type store struct {
	dir     string   // read/write directory ("" if none)
	imports []string // read-only directories
	stats   bool

	mu                       sync.Mutex
	gets, hits, misses, puts int
}

func main() {
	dir := flag.String("dir", "", "read/write cache directory")
	imports := flag.String("import", "", "comma-separated read-only cache directories")
	importFile := flag.String("import-file", "", "file with one read-only cache directory per line")
	readonly := flag.Bool("readonly", false, "do not accept puts (golangci-lint skips writes)")
	stats := flag.Bool("stats", false, "print get/hit/miss/put counts to stderr on close")
	verbose := flag.Bool("v", false, "log every request to stderr")
	flag.Parse()

	log.SetPrefix("golangci_cacheprog: ")
	log.SetFlags(0)

	s := &store{dir: *dir, stats: *stats}

	dirs := strings.Split(*imports, ",")
	if *importFile != "" {
		data, err := os.ReadFile(*importFile)
		if err != nil {
			log.Fatal(err)
		}
		dirs = append(dirs, strings.Split(string(data), "\n")...)
	}

	seen := map[string]bool{}
	for _, d := range dirs {
		if d = strings.TrimSpace(d); d == "" {
			continue
		}
		abs, err := filepath.Abs(d)
		if err != nil {
			log.Fatal(err)
		}
		if !seen[abs] {
			seen[abs] = true
			s.imports = append(s.imports, abs)
		}
	}

	if s.dir != "" {
		abs, err := filepath.Abs(s.dir)
		if err != nil {
			log.Fatal(err)
		}
		s.dir = abs
		if err := os.MkdirAll(s.dir, 0o755); err != nil {
			log.Fatal(err)
		}
	}

	// We need a local place for put bodies.
	if !*readonly && s.dir == "" {
		log.Fatal("-dir is required unless -readonly is set")
	}

	known := []Cmd{CmdGet, CmdClose}
	if !*readonly {
		known = append(known, CmdPut)
	}

	if err := s.serve(os.Stdin, os.Stdout, known, *verbose); err != nil {
		log.Fatal(err)
	}
}

func (s *store) serve(r io.Reader, w io.Writer, known []Cmd, verbose bool) error {
	bw := bufio.NewWriter(w)
	enc := json.NewEncoder(bw)

	send := func(res *Response) error {
		if err := enc.Encode(res); err != nil {
			return err
		}
		return bw.Flush()
	}

	// 1. Handshake: say which commands we support.
	if err := send(&Response{ID: 0, KnownCommands: known}); err != nil {
		return err
	}

	// A json.Decoder skips the blank lines golangci-lint writes between messages.
	dec := json.NewDecoder(bufio.NewReader(r))

	for {
		var req Request
		if err := dec.Decode(&req); err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return fmt.Errorf("decode request: %w", err)
		}

		if verbose {
			log.Printf("%s id=%d action=%x size=%d", req.Command, req.ID, req.ActionID, req.BodySize)
		}

		var res *Response

		switch req.Command {
		case CmdGet:
			res = s.get(&req)

		case CmdPut:
			// The body follows as one base64 JSON string.
			// Decoding a JSON string into []byte decodes base64 for us.
			var body []byte
			if req.BodySize > 0 {
				if err := dec.Decode(&body); err != nil {
					return fmt.Errorf("decode put body: %w", err)
				}
			}
			res = s.put(&req, body)

		case CmdClose:
			if err := send(&Response{ID: req.ID}); err != nil {
				return err
			}
			s.printStats()
			return nil

		default:
			res = &Response{ID: req.ID, Err: fmt.Sprintf("unknown command %q", req.Command)}
		}

		if err := send(res); err != nil {
			return err
		}
	}
}

func (s *store) get(req *Request) *Response {
	s.count(func() { s.gets++ })

	// Look in the read/write dir first, then in the imports.
	dirs := s.imports
	if s.dir != "" {
		dirs = append([]string{s.dir}, s.imports...)
	}

	name := hex.EncodeToString(req.ActionID)

	for _, d := range dirs {
		data, err := os.ReadFile(filepath.Join(d, "a-"+name+".json"))
		if err != nil {
			continue
		}

		var m meta
		if err := json.Unmarshal(data, &m); err != nil {
			continue
		}

		outID, err := hex.DecodeString(m.OutputID)
		if err != nil {
			continue
		}

		blob := filepath.Join(d, "o-"+m.OutputID)
		if _, err := os.Stat(blob); err != nil {
			continue
		}

		s.count(func() { s.hits++ })
		return &Response{ID: req.ID, OutputID: outID, Size: m.Size, DiskPath: blob}
	}

	s.count(func() { s.misses++ })
	return &Response{ID: req.ID, Miss: true}
}

func (s *store) put(req *Request, body []byte) *Response {
	s.count(func() { s.puts++ })

	if int64(len(body)) != req.BodySize {
		return &Response{ID: req.ID, Err: fmt.Sprintf("body size %d, want %d", len(body), req.BodySize)}
	}

	outHex := hex.EncodeToString(req.OutputID)
	blob := filepath.Join(s.dir, "o-"+outHex)

	// Blobs are content-addressed: if it exists, it is the same content.
	if _, err := os.Stat(blob); err != nil {
		if err := writeAtomic(blob, body); err != nil {
			return &Response{ID: req.ID, Err: err.Error()}
		}
	}

	m, _ := json.Marshal(meta{OutputID: outHex, Size: req.BodySize})
	if err := writeAtomic(filepath.Join(s.dir, "a-"+hex.EncodeToString(req.ActionID)+".json"), m); err != nil {
		return &Response{ID: req.ID, Err: err.Error()}
	}

	return &Response{ID: req.ID, DiskPath: blob}
}

// writeAtomic writes to a temp file and renames it, so readers never see a partial file.
func writeAtomic(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmp.Name())
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmp.Name())
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func (s *store) count(f func()) {
	s.mu.Lock()
	f()
	s.mu.Unlock()
}

func (s *store) printStats() {
	if !s.stats {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	log.Printf("gets=%d hits=%d misses=%d puts=%d", s.gets, s.hits, s.misses, s.puts)
}
