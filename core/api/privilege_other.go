//go:build !windows

package api

import (
	"errors"
	"os"
)

func requireAdministrator() error {
	if os.Geteuid() != 0 {
		return errors.New("VPN mode needs root privileges. Restart BPB with elevated privileges, or use proxy mode.")
	}
	return nil
}
