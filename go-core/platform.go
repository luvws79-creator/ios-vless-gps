package vlesscore

import (
	"fmt"
	"sync"
	"syscall"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"
)

var _ adapter.PlatformInterface = (*platformAdapter)(nil)
var _ tun.DefaultInterfaceMonitor = (*defaultInterfaceMonitor)(nil)

// platformAdapter supplies the already-open iOS NEPacketTunnelProvider utun fd to sing-box
// wrapped with loopbackTun so 10.7.0.1 reflection and VLESS proxying share a single reader.
type platformAdapter struct {
	tunFd   int
	monitor *defaultInterfaceMonitor
}

func newPlatformAdapter(tunFd int) *platformAdapter {
	return &platformAdapter{
		tunFd:   tunFd,
		monitor: &defaultInterfaceMonitor{},
	}
}

func (p *platformAdapter) Initialize(networkManager adapter.NetworkManager) error {
	p.monitor.networkManager = networkManager
	return nil
}

func (p *platformAdapter) UsePlatformAutoDetectInterfaceControl() bool {
	return false
}

func (p *platformAdapter) AutoDetectInterfaceControl(fd int) error {
	return nil
}

func (p *platformAdapter) UsePlatformInterface() bool {
	return p.tunFd >= 0
}

func (p *platformAdapter) OpenInterface(options *tun.Options, platformOptions option.TunPlatformOptions) (tun.Tun, error) {
	if p.tunFd < 0 {
		return nil, fmt.Errorf("invalid tunnel fd: %d", p.tunFd)
	}
	dupFd, err := syscall.Dup(p.tunFd)
	if err != nil {
		return nil, fmt.Errorf("dup tunnel fd %d: %w", p.tunFd, err)
	}
	options.FileDescriptor = dupFd
	options.AutoRoute = false
	options.StrictRoute = false
	if name, nameErr := getTunnelName(dupFd); nameErr == nil && name != "" {
		options.Name = name
		p.monitor.RegisterMyInterface(name)
		if options.InterfaceMonitor != nil {
			options.InterfaceMonitor.RegisterMyInterface(name)
		}
	}

	rawTun, err := tun.New(*options)
	if err != nil {
		_ = syscall.Close(dupFd)
		return nil, err
	}
	return newLoopbackTun(rawTun, defaultTunnelIP, defaultDeviceIP), nil
}

func (p *platformAdapter) UsePlatformDefaultInterfaceMonitor() bool {
	return true
}

func (p *platformAdapter) CreateDefaultInterfaceMonitor(l logger.Logger) tun.DefaultInterfaceMonitor {
	p.monitor.logger = l
	return p.monitor
}

func (p *platformAdapter) UsePlatformNetworkInterfaces() bool {
	return false
}

func (p *platformAdapter) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	return nil, nil
}

func (p *platformAdapter) UnderNetworkExtension() bool {
	return true
}

func (p *platformAdapter) NetworkExtensionIncludeAllNetworks() bool {
	return false
}

func (p *platformAdapter) ClearDNSCache() {}

func (p *platformAdapter) RequestPermissionForWIFIState() error {
	return nil
}

func (p *platformAdapter) UsePlatformWIFIMonitor() bool {
	return false
}

func (p *platformAdapter) ReadWIFIState() adapter.WIFIState {
	return adapter.WIFIState{}
}

func (p *platformAdapter) SystemCertificates() []string {
	return nil
}

func (p *platformAdapter) UsePlatformConnectionOwnerFinder() bool {
	return false
}

func (p *platformAdapter) FindConnectionOwner(request *adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	return nil, nil
}

func (p *platformAdapter) UsePlatformNotification() bool {
	return false
}

func (p *platformAdapter) SendNotification(notification *adapter.Notification) error {
	return nil
}

// defaultInterfaceMonitor mirrors libbox's platformDefaultInterfaceMonitor so NWPathMonitor
// updates from Swift keep sing-box outbound sockets bound to the active physical interface (en0/pdp_ip0)
// without looping back into utun.
type defaultInterfaceMonitor struct {
	mu               sync.Mutex
	logger           logger.Logger
	networkManager   adapter.NetworkManager
	defaultInterface *control.Interface
	callbacks        list.List[tun.DefaultInterfaceUpdateCallback]
	myInterface      string
}

func (m *defaultInterfaceMonitor) Start() error {
	return nil
}

func (m *defaultInterfaceMonitor) Close() error {
	return nil
}

func (m *defaultInterfaceMonitor) DefaultInterface() *control.Interface {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.defaultInterface
}

func (m *defaultInterfaceMonitor) OverrideAndroidVPN() bool {
	return false
}

func (m *defaultInterfaceMonitor) AndroidVPNEnabled() bool {
	return false
}

func (m *defaultInterfaceMonitor) RegisterCallback(callback tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.callbacks.PushBack(callback)
}

func (m *defaultInterfaceMonitor) UnregisterCallback(element *list.Element[tun.DefaultInterfaceUpdateCallback]) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.callbacks.Remove(element)
}

func (m *defaultInterfaceMonitor) RegisterMyInterface(interfaceName string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.myInterface = interfaceName
}

func (m *defaultInterfaceMonitor) MyInterface() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.myInterface
}

func (m *defaultInterfaceMonitor) UpdateDefaultInterface(interfaceName string, interfaceIndex int32) {
	m.mu.Lock()
	nm := m.networkManager
	l := m.logger
	m.mu.Unlock()
	if nm == nil {
		return
	}

	if err := nm.UpdateInterfaces(); err != nil && l != nil {
		l.Error("update interfaces: ", err)
	}

	m.mu.Lock()
	if interfaceIndex < 0 {
		m.defaultInterface = nil
		cbs := m.callbacks.Array()
		m.mu.Unlock()
		for _, cb := range cbs {
			cb(nil, 0)
		}
		return
	}

	oldIf := m.defaultInterface
	newIf, err := nm.InterfaceFinder().ByIndex(int(interfaceIndex))
	if err != nil {
		m.mu.Unlock()
		if l != nil {
			l.Error("find updated interface ", interfaceName, ": ", err)
		}
		return
	}
	m.defaultInterface = newIf
	if oldIf != nil && oldIf.Name == newIf.Name && oldIf.Index == newIf.Index {
		m.mu.Unlock()
		return
	}
	cbs := m.callbacks.Array()
	m.mu.Unlock()
	for _, cb := range cbs {
		cb(newIf, 0)
	}
}
