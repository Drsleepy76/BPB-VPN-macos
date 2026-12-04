package main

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
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestCoreStartsAndStopsRealProxy(t *testing.T) {
	t.Setenv("xray.location.asset", "")
	t.Setenv("xray.location.cert", "")
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, "through proxy")
	}))
	defer target.Close()

	portListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxyAddress := portListener.Addr().String()
	port := portListener.Addr().(*net.TCPAddr).Port
	if err := portListener.Close(); err != nil {
		t.Fatal(err)
	}

	inputReader, inputWriter := io.Pipe()
	outputReader, outputWriter := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := run(inputReader, outputWriter)
		outputWriter.Close()
		done <- err
	}()
	defer func() {
		inputWriter.Close()
		outputReader.Close()
		if err := <-done; err != nil {
			t.Errorf("worker stopped: %v", err)
		}
	}()
	encoder := json.NewEncoder(inputWriter)
	reader := bufio.NewReader(outputReader)
	send := func(cmd command) response {
		t.Helper()
		if err := encoder.Encode(cmd); err != nil {
			t.Fatal(err)
		}
		var result response
		line, err := reader.ReadBytes('\n')
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(line, &result); err != nil {
			t.Fatal(err)
		}
		return result
	}

	config, err := json.Marshal(map[string]any{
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
	})
	if err != nil {
		t.Fatal(err)
	}
	result := send(command{Method: "start", Config: config, AssetDir: t.TempDir(), SSH: "{}"})
	if result.State != "disconnected" || result.Error == "" {
		t.Fatalf("invalid SSH configuration: %+v", result)
	}
	result = send(command{Method: "start", Config: config, AssetDir: t.TempDir()})
	if result.State != "connected" || result.Error != "" {
		t.Fatalf("start: %+v", result)
	}
	result = send(command{Method: "start", Config: config, AssetDir: t.TempDir()})
	if result.State != "connected" || result.Error == "" {
		t.Fatalf("duplicate start: %+v", result)
	}
	proxyURL := &url.URL{Scheme: "http", Host: proxyAddress}
	client := &http.Client{
		Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)},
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

	result = send(command{Method: "traffic"})
	if result.Error != "" || result.Traffic == nil || result.Traffic.ProxyUp <= 0 || result.Traffic.ProxyDown <= 0 {
		t.Fatalf("traffic: %+v", result)
	}
	result = send(command{Method: "traffic"})
	if result.Error != "" || result.Traffic == nil || result.Traffic.ProxyUp != 0 || result.Traffic.ProxyDown != 0 {
		t.Fatalf("traffic not reset: %+v", result)
	}
	result = send(command{Method: "stop"})
	if result.State != "disconnected" || result.Error != "" {
		t.Fatalf("stop: %+v", result)
	}
	conn, err := net.DialTimeout("tcp", proxyAddress, time.Second)
	if err == nil {
		conn.Close()
		t.Fatal("proxy still accepts connections after stop")
	}
}

func TestSampleTrafficExcludesDirectAndChainedOutbounds(t *testing.T) {
	raw := "proxy-1,uplink,10;proxy-2,downlink,20;direct,uplink,999;exit,downlink,999;chain-1,uplink,999;redirect-out-1,downlink,999;dns-out,uplink,999;block,uplink,999;proxy-1,uplink,invalid;"
	got := sampleTraffic(raw)
	if got.ProxyUp != 10 || got.ProxyDown != 20 {
		t.Fatalf("sample: %+v", got)
	}
}

func TestScannerCommandsRunLocalProbe(t *testing.T) {
	t.Setenv("xray.location.asset", "")
	t.Setenv("xray.location.cert", "")
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer target.Close()
	options, err := json.Marshal(map[string]any{
		"protocol": "vless", "sni": "localhost", "port": 443,
		"cidrs": []string{"127.0.0.1/32"}, "probeCount": 1, "outputCount": 1,
		"attemptCount": 1, "attemptInterval": 10, "probeInterval": 100,
		"outbound": map[string]any{"protocol": "freedom", "settings": map[string]any{}},
		"probeUrl": target.URL,
	})
	if err != nil {
		t.Fatal(err)
	}
	input, writer := io.Pipe()
	reader, output := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := run(input, output)
		output.Close()
		done <- err
	}()
	defer func() {
		writer.Close()
		reader.Close()
		if err := <-done; err != nil {
			t.Errorf("worker: %v", err)
		}
	}()
	lines := bufio.NewReader(reader)
	send := func(cmd command) response {
		t.Helper()
		if err := json.NewEncoder(writer).Encode(cmd); err != nil {
			t.Fatal(err)
		}
		line, err := lines.ReadBytes('\n')
		if err != nil {
			t.Fatal(err)
		}
		var result response
		if err := json.Unmarshal(line, &result); err != nil {
			t.Fatal(err)
		}
		if result.Error != "" {
			t.Fatal(result.Error)
		}
		return result
	}
	send(command{Method: "scannerStart", Config: options, AssetDir: t.TempDir()})
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); {
		result := send(command{Method: "scannerPoll"})
		if len(result.Event) == 0 {
			continue
		}
		var event struct {
			Type    string `json:"type"`
			Results []struct {
				IP string `json:"ip"`
			} `json:"results"`
		}
		if err := json.Unmarshal(result.Event, &event); err != nil {
			t.Fatal(err)
		}
		if event.Type == "error" {
			t.Fatalf("scanner failed: %s", result.Event)
		}
		if event.Type == "done" {
			if len(event.Results) != 1 || event.Results[0].IP != "127.0.0.1" {
				t.Fatalf("scanner results: %s", result.Event)
			}
			return
		}
	}
	t.Fatal("scanner did not finish")
}

func TestSSHStartAndHostKey(t *testing.T) {
	t.Setenv("xray.location.asset", "")
	t.Setenv("xray.location.cert", "")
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
	defer listener.Close()
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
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
	host, portText, err := net.SplitHostPort(listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil {
		t.Fatal(err)
	}
	sshConfig, err := json.Marshal(map[string]any{
		"host": host, "port": port, "user": "test", "password": "secret",
	})
	if err != nil {
		t.Fatal(err)
	}
	var input, output bytes.Buffer
	encoder := json.NewEncoder(&input)
	for _, cmd := range []command{
		{Method: "start", Config: json.RawMessage(`{"log":{"loglevel":"none"},"outbounds":[{"protocol":"freedom"}]}`), AssetDir: t.TempDir(), SSH: string(sshConfig)},
		{Method: "sshHostKey"},
		{Method: "stop"},
	} {
		if err := encoder.Encode(cmd); err != nil {
			t.Fatal(err)
		}
	}
	if err := run(&input, &output); err != nil {
		t.Fatal(err)
	}
	decoder := json.NewDecoder(&output)
	for _, method := range []string{"start", "sshHostKey", "stop"} {
		var result response
		if err := decoder.Decode(&result); err != nil {
			t.Fatal(err)
		}
		if result.Error != "" {
			t.Fatalf("%s: %s", method, result.Error)
		}
		if method == "sshHostKey" && result.HostKey != ssh.FingerprintSHA256(signer.PublicKey()) {
			t.Fatalf("host key: %q", result.HostKey)
		}
	}
}

func TestCoreRejectsInvalidCommandsAndConfig(t *testing.T) {
	inputReader, inputWriter := io.Pipe()
	outputReader, outputWriter := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := run(inputReader, outputWriter)
		outputWriter.Close()
		done <- err
	}()
	defer func() {
		inputWriter.Close()
		outputReader.Close()
		if err := <-done; err != nil {
			t.Errorf("worker stopped: %v", err)
		}
	}()
	decoder := json.NewDecoder(outputReader)
	for _, line := range []string{
		`{"method":"start","config":null}`,
		`{"method":"start","config":{},"assetDir":"relative"}`,
		`{"method":"status","unexpected":true}`,
		`{"method":"stop"} {}`,
	} {
		if _, err := fmt.Fprintln(inputWriter, line); err != nil {
			t.Fatal(err)
		}

		var result response
		if err := decoder.Decode(&result); err != nil {
			t.Fatal(err)
		}
		if result.State != "disconnected" || result.Error == "" {
			t.Fatalf("command %s returned %+v", line, result)
		}
	}

}

func TestCoreStopsOnInputEOF(t *testing.T) {
	t.Setenv("xray.location.asset", "")
	t.Setenv("xray.location.cert", "")
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := listener.Addr().String()
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	config := fmt.Sprintf(`{"log":{"loglevel":"none"},"inbounds":[{"listen":"127.0.0.1","port":%d,"protocol":"mixed"}],"outbounds":[{"protocol":"freedom"}]}`, port)
	var input, output bytes.Buffer
	if err := json.NewEncoder(&input).Encode(command{
		Method: "start", Config: json.RawMessage(config), AssetDir: t.TempDir(),
	}); err != nil {
		t.Fatal(err)
	}
	if err := run(&input, &output); err != nil {
		t.Fatal(err)
	}
	var result response
	if err := json.NewDecoder(&output).Decode(&result); err != nil {
		t.Fatal(err)
	}
	if result.State != "connected" || result.Error != "" {
		t.Fatalf("start: %+v", result)
	}
	conn, err := net.DialTimeout("tcp", address, time.Second)
	if err == nil {
		conn.Close()
		t.Fatal("proxy still accepts connections after input EOF")
	}
}
