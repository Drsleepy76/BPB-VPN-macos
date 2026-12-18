package api

import (
	"bufio"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type reply struct {
	ID      *int            `json:"id"`
	Success bool            `json:"success"`
	Data    json.RawMessage `json:"data"`
	Error   string          `json:"error"`
}

// client talks to a core's Serve over pipes, like the desktop app does over stdin and stdout.
type client struct {
	t         *testing.T
	in        *io.PipeWriter
	out       *bufio.Reader
	nextID    int
	done      chan error
	closeOnce sync.Once
}

func newClient(t *testing.T) *client {
	t.Helper()
	t.Setenv("xray.location.asset", "")
	t.Setenv("xray.location.cert", "")
	inReader, inWriter := io.Pipe()
	outReader, outWriter := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := New().Serve(inReader, outWriter)
		outWriter.Close()
		done <- err
	}()
	c := &client{t: t, in: inWriter, out: bufio.NewReader(outReader), done: done}
	t.Cleanup(c.close)
	return c
}

// close ends the input, as the app does when it exits, and waits for Serve to finish.
func (c *client) close() {
	c.closeOnce.Do(func() {
		c.in.Close()
		if err := <-c.done; err != nil {
			c.t.Errorf("serve: %v", err)
		}
	})
}

func (c *client) raw(line string) reply {
	c.t.Helper()
	if _, err := io.WriteString(c.in, line+"\n"); err != nil {
		c.t.Fatal(err)
	}
	encoded, err := c.out.ReadBytes('\n')
	if err != nil {
		c.t.Fatal(err)
	}
	var result reply
	if err := json.Unmarshal(encoded, &result); err != nil {
		c.t.Fatalf("response %q: %v", encoded, err)
	}
	return result
}

func (c *client) call(method string, params any) reply {
	c.t.Helper()
	c.nextID++
	request := map[string]any{"id": c.nextID, "method": method}
	if params != nil {
		request["params"] = params
	}
	line, err := json.Marshal(request)
	if err != nil {
		c.t.Fatal(err)
	}
	result := c.raw(string(line))
	if result.ID == nil || *result.ID != c.nextID {
		c.t.Fatalf("%s: response id %v, want %d", method, result.ID, c.nextID)
	}
	return result
}

func (c *client) mustCall(method string, params any) json.RawMessage {
	c.t.Helper()
	result := c.call(method, params)
	if !result.Success {
		c.t.Fatalf("%s: %s", method, result.Error)
	}
	return result.Data
}

func (c *client) initialize() {
	c.t.Helper()
	c.mustCall("core.init", map[string]any{"assetDir": c.t.TempDir()})
}

func (c *client) isRunning() bool {
	c.t.Helper()
	return decode[running](c.t, c.mustCall("xray.state", nil)).Running
}

func decode[T any](t *testing.T, raw json.RawMessage) T {
	t.Helper()
	var value T
	if err := json.Unmarshal(raw, &value); err != nil {
		t.Fatalf("data %s: %v", raw, err)
	}
	return value
}

func freePort(t *testing.T) (address string, port int) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	return listener.Addr().String(), listener.Addr().(*net.TCPAddr).Port
}

func proxyConfig(port int) map[string]any {
	return map[string]any{
		"log": map[string]any{"loglevel": "none"},
		"inbounds": []any{map[string]any{
			"listen": "127.0.0.1", "port": port, "protocol": "mixed",
			"settings": map[string]any{"auth": "noauth", "udp": true},
		}},
		"outbounds": []any{map[string]any{"protocol": "freedom", "tag": "proxy"}},
		"stats":     map[string]any{},
		"policy": map[string]any{"system": map[string]any{
			"statsOutboundUplink": true, "statsOutboundDownlink": true,
		}},
	}
}

func requireClosed(t *testing.T, address string) {
	t.Helper()
	conn, err := net.DialTimeout("tcp", address, time.Second)
	if err == nil {
		conn.Close()
		t.Fatalf("%s still accepts connections", address)
	}
}

func TestStartsAndStopsRealProxy(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, "through proxy")
	}))
	defer target.Close()
	proxyAddress, port := freePort(t)
	config := proxyConfig(port)

	c := newClient(t)
	c.initialize()

	if result := c.call("xray.start", map[string]any{"config": map[string]any{"inbounds": "wrong"}}); result.Success {
		t.Fatalf("invalid config started Xray: %+v", result)
	}
	if c.isRunning() {
		t.Fatal("running after a failed start")
	}
	if !decode[running](t, c.mustCall("xray.start", map[string]any{"config": config})).Running {
		t.Fatal("start did not report running")
	}
	if result := c.call("xray.start", map[string]any{"config": config}); result.Success {
		t.Fatalf("duplicate start succeeded: %+v", result)
	}
	if !c.isRunning() {
		t.Fatal("not running after start")
	}

	client := &http.Client{
		Transport: &http.Transport{Proxy: http.ProxyURL(&url.URL{Scheme: "http", Host: proxyAddress})},
		Timeout:   5 * time.Second,
	}
	httpResponse, err := client.Get(target.URL)
	if err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(httpResponse.Body)
	httpResponse.Body.Close()
	if err != nil || string(body) != "through proxy" {
		t.Fatalf("proxied response %q: %v", body, err)
	}
	client.CloseIdleConnections()

	sample := decode[traffic](t, c.mustCall("xray.traffic", nil))
	if sample.ProxyUp <= 0 || sample.ProxyDown <= 0 {
		t.Fatalf("traffic: %+v", sample)
	}
	sample = decode[traffic](t, c.mustCall("xray.traffic", nil))
	if sample.ProxyUp != 0 || sample.ProxyDown != 0 {
		t.Fatalf("traffic not reset: %+v", sample)
	}

	if decode[running](t, c.mustCall("xray.stop", nil)).Running || c.isRunning() {
		t.Fatal("running after stop")
	}
	requireClosed(t, proxyAddress)
}

func TestStopsXrayWhenInputEnds(t *testing.T) {
	proxyAddress, port := freePort(t)
	c := newClient(t)
	c.initialize()
	c.mustCall("xray.start", map[string]any{"config": proxyConfig(port)})
	c.close()
	requireClosed(t, proxyAddress)
}

func TestSampleTrafficSplitsDirectAndLeavesOutCountedOutbounds(t *testing.T) {
	raw := "proxy-1,uplink,10;proxy-2,downlink,20;direct,uplink,5;direct,downlink,6;exit,downlink,999;chain-1,uplink,999;redirect-out-1,downlink,999;dns-out,uplink,999;block,uplink,999;proxy-1,uplink,invalid;"
	want := traffic{ProxyUp: 10, ProxyDown: 20, DirectUp: 5, DirectDown: 6}
	if got := sampleTraffic(raw); got != want {
		t.Fatalf("sample: %+v, want %+v", got, want)
	}
}

func TestScannerRunsLocalProbe(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer target.Close()
	options := map[string]any{
		"protocol": "vless", "sni": "localhost", "port": 443,
		"cidrs": []string{"127.0.0.1/32"}, "probeCount": 1, "outputCount": 1,
		"attemptCount": 1, "attemptInterval": 10, "probeInterval": 100,
		"outbound": map[string]any{"protocol": "freedom", "settings": map[string]any{}},
		"probeUrl": target.URL,
	}

	c := newClient(t)
	c.initialize()
	if decode[running](t, c.mustCall("scanner.state", nil)).Running {
		t.Fatal("scanner running before it was started")
	}
	c.mustCall("scanner.start", options)
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); {
		next := decode[polled](t, c.mustCall("events.poll", map[string]any{"timeoutMs": 100}))
		if len(next.Event) == 0 || bytes.Equal(next.Event, []byte("null")) {
			continue
		}
		var event struct {
			Type    string `json:"type"`
			Results []struct {
				IP string `json:"ip"`
			} `json:"results"`
		}
		if err := json.Unmarshal(next.Event, &event); err != nil {
			t.Fatal(err)
		}
		if event.Type == "error" {
			t.Fatalf("scanner failed: %s", next.Event)
		}
		if event.Type == "done" {
			if len(event.Results) != 1 || event.Results[0].IP != "127.0.0.1" {
				t.Fatalf("scanner results: %s", next.Event)
			}
			return
		}
	}
	t.Fatal("scanner did not finish")
}

// sshServer runs an SSH server on localhost that accepts one password. It returns the settings
// for ssh.start and the server's key fingerprint.
func sshServer(t *testing.T) (settings map[string]any, fingerprint string) {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	serverConfig := &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if string(password) != "secret" {
				return nil, errors.New("bad password")
			}
			return nil, nil
		},
	}
	serverConfig.AddHostKey(signer)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, channels, requests, err := ssh.NewServerConn(conn, serverConfig)
				if err != nil {
					return
				}
				go ssh.DiscardRequests(requests)
				for channel := range channels {
					channel.Reject(ssh.Prohibited, "")
				}
			}()
		}
	}()
	host, portText, err := net.SplitHostPort(listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil {
		t.Fatal(err)
	}
	return map[string]any{"host": host, "port": port, "user": "test", "password": "secret"},
		ssh.FingerprintSHA256(signer.PublicKey())
}

const sshSocksAddress = "127.0.0.1:1080"

func TestSSHServiceIsIndependentOfXray(t *testing.T) {
	settings, fingerprint := sshServer(t)
	c := newClient(t)
	c.initialize()

	if result := c.call("ssh.start", map[string]any{}); result.Success {
		t.Fatalf("ssh.start without settings succeeded: %+v", result)
	}
	if result := c.call("ssh.start", map[string]any{"host": "x", "unexpected": 1}); result.Success {
		t.Fatalf("ssh.start with an unknown field succeeded: %+v", result)
	}
	if decode[running](t, c.mustCall("ssh.state", nil)).Running {
		t.Fatal("ssh running after failed starts")
	}

	if !decode[running](t, c.mustCall("ssh.start", settings)).Running {
		t.Fatal("ssh.start did not report running")
	}
	if result := c.call("ssh.start", settings); result.Success {
		t.Fatalf("duplicate ssh.start succeeded: %+v", result)
	}
	hostKey := decode[struct {
		HostKey string `json:"hostKey"`
	}](t, c.mustCall("ssh.hostKey", nil))
	if hostKey.HostKey != fingerprint {
		t.Fatalf("host key %q, want %q", hostKey.HostKey, fingerprint)
	}
	if c.isRunning() {
		t.Fatal("Xray running without xray.start")
	}

	// Xray neither starts nor stops it.
	_, port := freePort(t)
	c.mustCall("xray.start", map[string]any{"config": proxyConfig(port)})
	c.mustCall("xray.stop", nil)
	if !decode[running](t, c.mustCall("ssh.state", nil)).Running {
		t.Fatal("xray.stop stopped SSH")
	}

	if decode[running](t, c.mustCall("ssh.stop", nil)).Running {
		t.Fatal("running after ssh.stop")
	}
	requireClosed(t, sshSocksAddress)
	c.mustCall("ssh.stop", nil) // stopping twice is fine
}

func TestStopsSSHWhenInputEnds(t *testing.T) {
	settings, _ := sshServer(t)
	c := newClient(t)
	c.mustCall("ssh.start", settings)
	c.close()
	requireClosed(t, sshSocksAddress)
}

func TestRejectsInvalidRequests(t *testing.T) {
	c := newClient(t)
	for _, line := range []string{
		``,
		`not json`,
		`{"method":"xray.state","unexpected":true}`,
		`{"method":"xray.state"} {}`,
		`{"id":1,"method":"nope"}`,
		`{"id":2,"method":"xray.state","params":{"unexpected":true}}`,
		`{"id":3,"method":"core.init","params":{"assetDir":"relative"}}`,
		`{"id":4,"method":"xray.start","params":{"config":{}}}`, // before core.init
	} {
		if result := c.raw(line); result.Success || result.Error == "" {
			t.Fatalf("request %q returned %+v", line, result)
		}
	}
	c.initialize()
	for _, line := range []string{
		`{"id":5,"method":"xray.start","params":{"config":null}}`,
		`{"id":6,"method":"xray.start","params":{"config":{},"unexpected":1}}`,
		`{"id":7,"method":"xray.start","params":{"config":{"inbounds":"wrong"}}}`,
		`{"id":8,"method":"scanner.start"}`,
	} {
		if result := c.raw(line); result.Success || result.Error == "" {
			t.Fatalf("request %q returned %+v", line, result)
		}
	}
	if c.isRunning() {
		t.Fatal("running after rejected requests")
	}
}

func TestInvokeEchoesIDAndIsConcurrent(t *testing.T) {
	core := New()
	var wg sync.WaitGroup
	for id := 1; id <= 64; id++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var result reply
			encoded := core.Invoke(fmt.Sprintf(`{"id":%d,"method":"xray.state"}`, id))
			if err := json.Unmarshal([]byte(encoded), &result); err != nil {
				t.Errorf("response %q: %v", encoded, err)
				return
			}
			if !result.Success || result.ID == nil || *result.ID != id || string(result.Data) != `{"running":false}` {
				t.Errorf("request %d got %s", id, encoded)
			}
		}()
	}
	wg.Wait()
}

func TestInvokeWithStringID(t *testing.T) {
	encoded := New().Invoke(`{"id":"a-1","method":"core.version"}`)
	var result struct {
		ID      string `json:"id"`
		Success bool   `json:"success"`
		Data    struct {
			Xray string `json:"xray"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(encoded), &result); err != nil {
		t.Fatal(err)
	}
	if !result.Success || result.ID != "a-1" || result.Data.Xray == "" {
		t.Fatalf("response %s", encoded)
	}
}

// The Android app reaches the core through NewCore and Invoke (gomobile binds this package).
func TestNewCoreInvoke(t *testing.T) {
	core := NewCore()
	t.Cleanup(func() { core.Close() })
	var result reply
	if err := json.Unmarshal([]byte(core.Invoke(`{"method":"core.version"}`)), &result); err != nil {
		t.Fatal(err)
	}
	if !result.Success {
		t.Fatalf("response: %+v", result)
	}
}

func TestPanicBecomesError(t *testing.T) {
	methods["test.panic"] = func(*Core, json.RawMessage) (any, error) { panic("boom") }
	t.Cleanup(func() { delete(methods, "test.panic") })
	var result reply
	if err := json.Unmarshal([]byte(New().Invoke(`{"id":9,"method":"test.panic"}`)), &result); err != nil {
		t.Fatal(err)
	}
	if result.Success || result.Error == "" || result.ID == nil || *result.ID != 9 {
		t.Fatalf("response %+v", result)
	}
}

func TestHasTunInbound(t *testing.T) {
	for config, want := range map[string]bool{
		`{"inbounds":[{"protocol":"mixed"},{"protocol":"tun"}]}`: true,
		`{"inbounds":[{"protocol":"mixed"}]}`:                    false,
		`{}`:                                                     false,
		`not json`:                                               false,
	} {
		if got := hasTunInbound(json.RawMessage(config)); got != want {
			t.Errorf("hasTunInbound(%s) = %v", config, got)
		}
	}
}
