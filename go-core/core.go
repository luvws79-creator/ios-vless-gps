package vlesscore

import (
	"context"
	"errors"
	"fmt"
	"os"
	"runtime/debug"
	"sync"
	"time"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/urltest"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/service"
)

var (
	stateMu        sync.Mutex
	activeBox      *box.Box
	activePlatform *platformAdapter
	activeCancel   context.CancelFunc
	activeTunFd    int32 = -1
)

// SetMemoryLimit configures Go's soft GC ceiling (in MiB) to stay inside iOS's ~50 MB Jetsam limit.
func SetMemoryLimit(megabytes int32) {
	if megabytes <= 0 {
		return
	}
	debug.SetMemoryLimit(int64(megabytes) * 1024 * 1024)
	debug.SetGCPercent(50)
}

func parseOptions(ctx context.Context, configJSON string) (option.Options, error) {
	options, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(configJSON))
	if err != nil {
		return option.Options{}, fmt.Errorf("parse sing-box config: %w", err)
	}
	return options, nil
}

// CheckConfig validates a sing-box JSON configuration without starting any listeners or TUN interface.
func CheckConfig(configJSON string) error {
	ctx, cancel := context.WithCancel(minimalContext(context.Background()))
	defer cancel()
	ctx = service.ContextWith[adapter.PlatformInterface](ctx, newPlatformAdapter(-1))

	options, err := parseOptions(ctx, configJSON)
	if err != nil {
		return err
	}
	instance, err := box.New(box.Options{
		Context: ctx,
		Options: options,
	})
	if err != nil {
		return err
	}
	return instance.Close()
}

// Start launches sing-box attached to the given iOS utun file descriptor wrapped with 10.7.0.1 loopback reflection.
func Start(configJSON string, tunFd int32) error {
	stateMu.Lock()
	defer stateMu.Unlock()

	if activeBox != nil {
		stopLocked()
	}

	platform := newPlatformAdapter(int(tunFd))
	ctx, cancel := context.WithCancel(minimalContext(context.Background()))
	ctx = service.ContextWith[adapter.PlatformInterface](ctx, platform)

	options, err := parseOptions(ctx, configJSON)
	if err != nil {
		cancel()
		return err
	}
	instance, err := box.New(box.Options{
		Context: ctx,
		Options: options,
	})
	if err != nil {
		cancel()
		return err
	}
	if err := instance.Start(); err != nil {
		_ = instance.Close()
		cancel()
		return err
	}

	activeBox = instance
	activePlatform = platform
	activeCancel = cancel
	activeTunFd = tunFd
	return nil
}

// Reload validates configJSON first, then swaps the running sing-box instance on the same utun fd.
// If validation fails, the existing running tunnel stays untouched.
func Reload(configJSON string) error {
	if err := CheckConfig(configJSON); err != nil {
		return err
	}

	stateMu.Lock()
	tunFd := activeTunFd
	stateMu.Unlock()
	if tunFd < 0 {
		return errors.New("tunnel is not running")
	}
	return Start(configJSON, tunFd)
}

// Stop shuts down the active sing-box instance and releases Go heap back to the OS.
func Stop() {
	stateMu.Lock()
	defer stateMu.Unlock()
	stopLocked()
	debug.FreeOSMemory()
}

func stopLocked() {
	if activeCancel != nil {
		activeCancel()
		activeCancel = nil
	}
	if activeBox != nil {
		_ = activeBox.Close()
		activeBox = nil
	}
	activePlatform = nil
	activeTunFd = -1
}

// UpdateDefaultInterface feeds the active physical interface (e.g. en0, pdp_ip0) from NWPathMonitor
// into sing-box's DefaultInterfaceMonitor. Pass interfaceIndex = -1 when offline.
func UpdateDefaultInterface(interfaceName string, interfaceIndex int32) {
	stateMu.Lock()
	p := activePlatform
	stateMu.Unlock()
	if p != nil && p.monitor != nil {
		p.monitor.UpdateDefaultInterface(interfaceName, interfaceIndex)
	}
}

// ResetNetwork notifies the active sing-box NetworkManager to refresh interfaces after connectivity returns.
func ResetNetwork() {
	stateMu.Lock()
	b := activeBox
	stateMu.Unlock()
	if b != nil && b.Network() != nil {
		b.Network().ResetNetwork()
	}
}

// URLTestResult is a single-return struct for clean Objective-C/Swift bridging via gomobile.
type URLTestResult struct {
	DelayMs int32
	Error   string
}

// TestNodeURL wraps URLTest in a single pointer return value so Swift never needs out-pointers.
func TestNodeURL(headlessConfigJSON string, targetURL string, timeoutMs int32) *URLTestResult {
	delay, err := URLTest(headlessConfigJSON, targetURL, timeoutMs)
	if err != nil {
		return &URLTestResult{DelayMs: -1, Error: err.Error()}
	}
	return &URLTestResult{DelayMs: delay, Error: ""}
}

// URLTest measures true end-to-end proxy latency (ms) for a single VLESS+TCP+REALITY+Vision node
// by spinning up a headless sing-box instance (no TUN) and calling `urltest.URLTest` against targetURL
// (defaults to https://www.gstatic.com/generate_204). Works even when the VPN tunnel is disconnected.
func URLTest(headlessConfigJSON string, targetURL string, timeoutMs int32) (int32, error) {
	if targetURL == "" {
		targetURL = "https://www.gstatic.com/generate_204"
	}
	if timeoutMs <= 0 {
		timeoutMs = 4000
	}

	ctx, cancel := context.WithTimeout(minimalContext(context.Background()), time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()
	ctx = service.ContextWith[adapter.PlatformInterface](ctx, newPlatformAdapter(-1))

	options, err := parseOptions(ctx, headlessConfigJSON)
	if err != nil {
		return -1, err
	}
	instance, err := box.New(box.Options{
		Context: ctx,
		Options: options,
	})
	if err != nil {
		return -1, err
	}
	defer func() {
		_ = instance.Close()
		if os.Getenv("GOMEMLIMIT") != "" {
			debug.FreeOSMemory()
		}
	}()

	if err := instance.Start(); err != nil {
		return -1, err
	}

	outbound, loaded := instance.Outbound().Outbound("proxy")
	if !loaded {
		return -1, errors.New("outbound 'proxy' not found in config")
	}

	delay, err := urltest.URLTest(ctx, targetURL, outbound)
	if err != nil {
		return -1, err
	}
	return int32(delay), nil
}
