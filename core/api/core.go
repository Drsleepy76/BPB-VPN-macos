package api

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"bpb/core/logs"
	"bpb/core/xray"
)

type initParams struct {
	AssetDir string `json:"assetDir"`
	LogDir   string `json:"logDir,omitempty"`
}

func initCore(c *Core, p initParams) (any, error) {
	if !filepath.IsAbs(p.AssetDir) {
		return nil, errors.New("asset directory must be an absolute path")
	}
	info, err := os.Stat(p.AssetDir)
	if err != nil {
		return nil, fmt.Errorf("asset directory: %w", err)
	}
	if !info.IsDir() {
		return nil, errors.New("asset path is not a directory")
	}
	if p.LogDir != "" {
		store, err := logs.New(p.LogDir)
		if err != nil {
			return nil, err
		}
		c.logsMu.Lock()
		c.logs = store
		c.logsMu.Unlock()
	}
	xray.InitEnv(p.AssetDir)
	c.initialized.Store(true)
	return empty, nil
}

// logStore is the store of the log directory that core.init was given.
func (c *Core) logStore() (*logs.Store, error) {
	c.logsMu.Lock()
	defer c.logsMu.Unlock()
	if c.logs == nil {
		return nil, errors.New("log directory is not set: pass logDir to core.init")
	}
	return c.logs, nil
}

func version(*Core, none) (any, error) {
	return struct {
		Xray string `json:"xray"`
	}{xray.Version()}, nil
}
