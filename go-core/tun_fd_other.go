//go:build !darwin

package vlesscore

import "errors"

// GetTunnelFileDescriptor is only implemented on Darwin (iOS/macOS).
func GetTunnelFileDescriptor() int32 {
	return -1
}

func getTunnelName(fd int) (string, error) {
	return "", errors.New("unsupported platform")
}
