package main

import (
	"errors"

	"golang.org/x/sys/windows"
)

func requireAdministrator() error {
	if !windows.GetCurrentProcessToken().IsElevated() {
		return errors.New("VPN mode needs administrator rights. Restart BPB as administrator, or use proxy mode.")
	}
	return nil
}
