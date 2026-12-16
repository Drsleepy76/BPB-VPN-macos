package api

import (
	"encoding/json"
	"testing"
)

// The Android app reaches the core through NewCore and Invoke (gomobile binds this package).
func TestNewCoreInvoke(t *testing.T) {
	core := NewCore()
	t.Cleanup(func() { core.Close() })
	var result struct {
		Success bool `json:"success"`
		Data    struct {
			Xray string `json:"xray"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(core.Invoke(`{"method":"core.version"}`)), &result); err != nil {
		t.Fatal(err)
	}
	if !result.Success || result.Data.Xray == "" {
		t.Fatalf("response: %+v", result)
	}
}
