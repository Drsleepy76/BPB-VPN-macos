package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"strconv"
	"strings"

	"bpb/core/xray"
)

const defaultProbeURL = "https://www.gstatic.com/generate_204"

type running struct {
	Running bool `json:"running"`
}

type startParams struct {
	Config json.RawMessage `json:"config"`
	TunFd  int32           `json:"tunFd,omitempty"`
	Verify bool            `json:"verify,omitempty"`
}

func startXray(c *Core, p startParams) (any, error) {
	if err := c.requireInit(); err != nil {
		return nil, err
	}
	if c.controller.IsRunning() {
		return nil, errors.New("Xray is already running")
	}
	if isNull(p.Config) {
		return nil, errors.New("Xray configuration is required")
	}
	// Without a TUN device from the platform, Xray creates one itself.
	if p.TunFd == 0 && hasTunInbound(p.Config) {
		if err := requireAdministrator(); err != nil {
			return nil, err
		}
	}

	var startupLog bytes.Buffer
	previousLogOutput := log.Writer()
	err := func() error {
		log.SetOutput(io.MultiWriter(previousLogOutput, &startupLog))
		defer log.SetOutput(previousLogOutput)
		if p.Verify {
			return c.controller.StartWithEarlyVerification(string(p.Config), p.TunFd, defaultProbeURL)
		}
		return c.controller.Start(string(p.Config), p.TunFd)
	}()
	if err != nil {
		if detail := strings.TrimSpace(startupLog.String()); detail != "" {
			return nil, fmt.Errorf("%w\nCore startup log:\n%s", err, detail)
		}
		return nil, err
	}
	return running{true}, nil
}

func stopXray(c *Core, _ none) (any, error) {
	if err := c.controller.Stop(); err != nil {
		return nil, err
	}
	return running{false}, nil
}

func xrayState(c *Core, _ none) (any, error) {
	return running{c.controller.IsRunning()}, nil
}

type urlParams struct {
	URL string `json:"url"`
}

func xrayDelay(c *Core, p urlParams) (any, error) {
	url := p.URL
	if url == "" {
		url = defaultProbeURL
	}
	delay, err := c.controller.MeasureDelay(url)
	if err != nil {
		return nil, err
	}
	return struct {
		Delay int64 `json:"delay"`
	}{delay}, nil
}

func xrayMyIP(c *Core, p urlParams) (any, error) {
	return c.controller.GetMyIp(p.URL)
}

type traffic struct {
	ProxyUp    int64 `json:"proxyUp"`
	ProxyDown  int64 `json:"proxyDown"`
	DirectUp   int64 `json:"directUp"`
	DirectDown int64 `json:"directDown"`
}

func xrayTraffic(c *Core, _ none) (any, error) {
	if !c.controller.IsRunning() {
		return nil, errors.New("Xray is not running")
	}
	return sampleTraffic(c.controller.OutboundTraffic()), nil
}

// ignoredOutbounds carry no traffic of the user's: block and dns-out are not traffic, and the
// exit's counts are already on the outbound carrying it (Psiphon's "exit" reaches its servers
// through the proxies).
var ignoredOutbounds = map[string]bool{"block": true, "dns-out": true, "exit": true}

// sampleTraffic totals the controller's "tag,uplink|downlink,bytes;" counters into proxied and
// direct traffic. It leaves out what is already counted on the outbound that carries it:
// chain-N dials through proxy-N, and Domain Fronting's redirect-out-* hands connections to
// decrypting inbounds whose tls-repack-* outbounds carry them.
func sampleTraffic(raw string) traffic {
	var sample traffic
	for entry := range strings.SplitSeq(raw, ";") {
		parts := strings.Split(entry, ",")
		if len(parts) != 3 || ignoredOutbounds[parts[0]] ||
			strings.HasPrefix(parts[0], "chain-") || strings.HasPrefix(parts[0], "redirect-out-") {
			continue
		}
		n, err := strconv.ParseInt(parts[2], 10, 64)
		if err != nil || n <= 0 {
			continue
		}
		direct := parts[0] == "direct"
		switch {
		case parts[1] == "uplink" && direct:
			sample.DirectUp += n
		case parts[1] == "downlink" && direct:
			sample.DirectDown += n
		case parts[1] == "uplink":
			sample.ProxyUp += n
		case parts[1] == "downlink":
			sample.ProxyDown += n
		}
	}
	return sample
}

type addressParams struct {
	Address string `json:"address"`
}

func setBrowserDialer(_ *Core, p addressParams) (any, error) {
	xray.SetBrowserDialer(p.Address)
	return empty, nil
}

func isNull(raw json.RawMessage) bool {
	return len(raw) == 0 || bytes.Equal(raw, []byte("null"))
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
