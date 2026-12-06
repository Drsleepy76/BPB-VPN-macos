package api

import (
	"encoding/json"
	"errors"

	"bpb/core/xray"
)

type codeParams struct {
	Code string `json:"code"`
}

func geoCIDRs(c *Core, p codeParams) (any, error) {
	if err := c.requireInit(); err != nil {
		return nil, err
	}
	cidrs, err := xray.GeoIPCIDRs(p.Code)
	if err != nil {
		return nil, err
	}
	return struct {
		CIDRs string `json:"cidrs"`
	}{cidrs}, nil
}

func dnsCheck(_ *Core, request json.RawMessage) (any, error) {
	if isNull(request) {
		return nil, errors.New("DNS check request is required")
	}
	return json.RawMessage(xray.CheckDNSJSON(string(request))), nil
}

func echGateway(_ *Core, _ none) (any, error) {
	return done(xray.StartEchGateway())
}
