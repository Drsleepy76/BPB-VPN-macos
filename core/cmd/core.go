package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"bpb/core/xray"
)

const maxCommandBytes = 4 << 20

type command struct {
	Method   string          `json:"method"`
	Config   json.RawMessage `json:"config,omitempty"`
	AssetDir string          `json:"assetDir,omitempty"`
	Verify   bool            `json:"verify,omitempty"`
	URL      string          `json:"url,omitempty"`
	SSH      string          `json:"ssh,omitempty"`
}

type response struct {
	State    string            `json:"state"`
	Error    string            `json:"error,omitempty"`
	Delay    *int64            `json:"delay,omitempty"`
	Geo      *xray.MyIp        `json:"geo,omitempty"`
	HostKey  string            `json:"hostKey,omitempty"`
	Traffic  *trafficSample    `json:"traffic,omitempty"`
	CIDRs    string            `json:"cidrs,omitempty"`
	Text     string            `json:"text,omitempty"`
	Versions map[string]string `json:"versions,omitempty"`
	Event    json.RawMessage   `json:"event,omitempty"`
}

type trafficSample struct {
	ProxyUp   int64 `json:"proxyUp"`
	ProxyDown int64 `json:"proxyDown"`
}

func sampleTraffic(raw string) trafficSample {
	var sample trafficSample
	for _, entry := range strings.Split(raw, ";") {
		parts := strings.Split(entry, ",")
		if len(parts) != 3 || parts[0] == "direct" || parts[0] == "block" ||
			parts[0] == "dns-out" || parts[0] == "exit" ||
			strings.HasPrefix(parts[0], "chain-") || strings.HasPrefix(parts[0], "redirect-out-") {
			continue
		}
		n, err := strconv.ParseInt(parts[2], 10, 64)
		if err != nil || n <= 0 {
			continue
		}
		switch parts[1] {
		case "uplink":
			sample.ProxyUp += n
		case "downlink":
			sample.ProxyDown += n
		}
	}
	return sample
}

func run(input io.Reader, output io.Writer) (runErr error) {
	controller := xray.NewController()
	scan := xray.NewScannerBridge()
	defer scan.CloseScan()
	defer func() {
		if err := controller.Stop(); err != nil {
			runErr = errors.Join(runErr, fmt.Errorf("stop Xray: %w", err))
		}
	}()

	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 4096), maxCommandBytes)
	encoder := json.NewEncoder(output)
	for scanner.Scan() {
		var cmd command
		decoder := json.NewDecoder(bytes.NewReader(scanner.Bytes()))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&cmd); err != nil {
			if err := encoder.Encode(response{State: state(controller), Error: "invalid command"}); err != nil {
				return fmt.Errorf("write response: %w", err)
			}
			continue
		}
		if err := decoder.Decode(new(any)); err != io.EOF {
			if err := encoder.Encode(response{State: state(controller), Error: "invalid command"}); err != nil {
				return fmt.Errorf("write response: %w", err)
			}
			continue
		}
		result := response{}
		var err error
		switch cmd.Method {
		case "start":
			var startupLog bytes.Buffer
			err = start(controller, cmd, &startupLog)
		case "checkDns":
			result.Text = xray.CheckDNSJSON(string(cmd.Config))
		case "echGateway":
			if message := xray.StartEchGateway(); message != "" {
				err = errors.New(message)
			}
		case "version":
			result.Text = xray.Version()
		case "versions":
			psiphon, tor := exitBinaryPaths()
			result.Versions = map[string]string{
				"xray":    xray.Version(),
				"psiphon": binaryVersion(psiphon, "-version"),
				"tor":     binaryVersion(tor, "--version"),
			}
		case "stop":
			err = controller.Stop()
		case "delay":
			var delay int64
			delay, err = controller.MeasureDelay("https://www.gstatic.com/generate_204")
			if err == nil {
				result.Delay = &delay
			}
		case "myip":
			result.Geo, err = controller.GetMyIp(cmd.URL)
		case "sshHostKey":
			if !controller.IsRunning() {
				err = errors.New("Xray is not running")
			} else {
				result.HostKey = controller.SSHHostKey()
			}
		case "traffic":
			if !controller.IsRunning() {
				err = errors.New("Xray is not running")
			} else {
				sample := sampleTraffic(controller.OutboundTraffic())
				result.Traffic = &sample
			}
		case "scannerCidrs":
			if err = initAssetDir(cmd.AssetDir); err == nil {
				result.CIDRs, err = xray.GeoIPCIDRs("cloudflare")
			}
		case "scannerStart":
			if controller.IsRunning() {
				err = errors.New("disconnect VPN before scanning")
			} else if err = initAssetDir(cmd.AssetDir); err == nil {
				if message := scan.StartScan(string(cmd.Config)); message != "" {
					err = errors.New(message)
				}
			}
		case "scannerPoll":
			if event := scan.PollEvent(100); event != "" {
				result.Event = json.RawMessage(event)
			}
		case "scannerPause", "scannerResume", "scannerStop":
			var message string
			switch cmd.Method {
			case "scannerPause":
				message = scan.PauseScan()
			case "scannerResume":
				message = scan.ResumeScan()
			case "scannerStop":
				message = scan.StopScan()
			}
			if message != "" {
				err = errors.New(message)
			}
		default:
			err = errors.New("unsupported command")
		}
		result.State = state(controller)
		if err != nil {
			result.Error = err.Error()
		}
		if err := encoder.Encode(result); err != nil {
			return fmt.Errorf("write response: %w", err)
		}
	}
	if err := scanner.Err(); err != nil {
		return fmt.Errorf("read command: %w", err)
	}
	return nil
}

func start(controller *xray.Controller, cmd command, startupLog *bytes.Buffer) error {
	if controller.IsRunning() {
		return errors.New("Xray is already running")
	}
	if len(cmd.Config) == 0 || bytes.Equal(cmd.Config, []byte("null")) {
		return errors.New("Xray configuration is required")
	}
	if hasTunInbound(cmd.Config) {
		if err := requireAdministrator(); err != nil {
			return err
		}
	}
	if err := initAssetDir(cmd.AssetDir); err != nil {
		return err
	}
	if message := controller.ConfigureSSH(cmd.SSH); message != "" {
		return errors.New(message)
	}
	previousLogOutput := log.Writer()
	err := func() error {
		log.SetOutput(io.MultiWriter(previousLogOutput, startupLog))
		defer log.SetOutput(previousLogOutput)
		return controller.Start(string(cmd.Config), 0)
	}()
	if err != nil {
		if detail := strings.TrimSpace(startupLog.String()); detail != "" {
			return fmt.Errorf("%w\nCore startup log:\n%s", err, detail)
		}
		return err
	}
	if cmd.Verify {
		if _, err := controller.MeasureDelay("https://www.gstatic.com/generate_204"); err != nil {
			return errors.Join(fmt.Errorf("connection verification failed: %w", err), controller.Stop())
		}
	}
	return nil
}

func exitBinaryPaths() (psiphon, tor string) {
	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	dir := executableDir()
	return filepath.Join(dir, "bpb-psiphon"+suffix), filepath.Join(dir, "tor-expert", "tor", "tor"+suffix)
}

func hasTunInbound(config json.RawMessage) bool {
	var parsed struct {
		Inbounds []struct {
			Protocol string `json:"protocol"`
		} `json:"inbounds"`
	}
	if err := json.Unmarshal(config, &parsed); err != nil {
		return false
	}
	for _, inbound := range parsed.Inbounds {
		if inbound.Protocol == "tun" {
			return true
		}
	}
	return false
}

func initAssetDir(dir string) error {
	if !filepath.IsAbs(dir) {
		return errors.New("asset directory must be an absolute path")
	}
	info, err := os.Stat(dir)
	if err != nil {
		return fmt.Errorf("asset directory: %w", err)
	}
	if !info.IsDir() {
		return errors.New("asset path is not a directory")
	}
	xray.InitEnv(dir)
	return nil
}

func executableDir() string {
	path, err := os.Executable()
	if err != nil {
		return "."
	}
	return filepath.Dir(path)
}

func binaryVersion(path string, arg string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, path, arg).CombinedOutput()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(output))
}

func state(controller *xray.Controller) string {
	if controller.IsRunning() {
		return "connected"
	}
	return "disconnected"
}
