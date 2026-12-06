package mobile

import (
	"encoding/json"
	"testing"
)

func TestInvoke(t *testing.T) {
	var result struct {
		Success bool `json:"success"`
		Data    struct {
			Xray string `json:"xray"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(Invoke(`{"method":"core.version"}`)), &result); err != nil {
		t.Fatal(err)
	}
	if !result.Success || result.Data.Xray == "" {
		t.Fatalf("response: %+v", result)
	}
}
