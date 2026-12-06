package api

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"bpb/core/xray"
)

type initParams struct {
	AssetDir string `json:"assetDir"`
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
	xray.InitEnv(p.AssetDir)
	c.initialized.Store(true)
	return empty, nil
}

func version(*Core, none) (any, error) {
	return struct {
		Xray string `json:"xray"`
	}{xray.Version()}, nil
}
