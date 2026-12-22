package vlesscore

import (
	"sync"

	tun "github.com/sagernet/sing-tun"
)

var (
	defaultTunnelIP = [4]byte{10, 7, 1, 1}
	defaultDeviceIP = [4]byte{10, 7, 0, 1}
)

// ReflectIfLoopbackIPv4 checks whether pkt (raw IPv4, with or without Darwin's 4-byte utun AF_INET header)
// is traffic between tunnelIP (10.7.1.1) and deviceIP (10.7.0.1).
// If so, it swaps the source and destination IPv4 addresses in place (preserving both IPv4 header
// and TCP/UDP pseudo-header checksums by commutativity of one's-complement addition) and returns true.
func ReflectIfLoopbackIPv4(pkt []byte, tunnelIP, deviceIP [4]byte) bool {
	offset := 0
	// Darwin utun prepends a 4-byte big-endian address family header: AF_INET == 2.
	if len(pkt) >= 24 && pkt[0] == 0 && pkt[1] == 0 && pkt[2] == 0 && pkt[3] == 2 && (pkt[4]>>4) == 4 {
		offset = 4
	} else if len(pkt) < 20 || (pkt[0]>>4) != 4 {
		return false
	}

	ihl := int(pkt[offset]&0x0F) * 4
	if ihl < 20 || len(pkt)-offset < ihl {
		return false
	}

	srcStart := offset + 12
	dstStart := offset + 16
	src := [4]byte{pkt[srcStart], pkt[srcStart+1], pkt[srcStart+2], pkt[srcStart+3]}
	dst := [4]byte{pkt[dstStart], pkt[dstStart+1], pkt[dstStart+2], pkt[dstStart+3]}

	isToDevice := dst == deviceIP
	isFromDevice := src == deviceIP && dst == tunnelIP
	if !isToDevice && !isFromDevice {
		return false
	}

	pkt[srcStart], pkt[srcStart+1], pkt[srcStart+2], pkt[srcStart+3] = dst[0], dst[1], dst[2], dst[3]
	pkt[dstStart], pkt[dstStart+1], pkt[dstStart+2], pkt[dstStart+3] = src[0], src[1], src[2], src[3]
	return true
}

// loopbackTun wraps a real sing-tun Tun so that packets targeting 10.7.0.1 are reflected
// directly back onto the underlying utun interface before sing-box ever processes them.
// This eliminates any dual-reader race on PacketTunnelProvider.packetFlow.
type loopbackTun struct {
	inner     tun.Tun
	tunnelIP  [4]byte
	deviceIP  [4]byte
	writeLock sync.Mutex
}

func newLoopbackTun(inner tun.Tun, tunnelIP, deviceIP [4]byte) tun.Tun {
	return &loopbackTun{
		inner:    inner,
		tunnelIP: tunnelIP,
		deviceIP: deviceIP,
	}
}

func (l *loopbackTun) Read(p []byte) (int, error) {
	for {
		n, err := l.inner.Read(p)
		if err != nil || n == 0 {
			return n, err
		}
		if ReflectIfLoopbackIPv4(p[:n], l.tunnelIP, l.deviceIP) {
			l.writeLock.Lock()
			_, _ = l.inner.Write(p[:n])
			l.writeLock.Unlock()
			continue
		}
		return n, nil
	}
}

func (l *loopbackTun) Write(p []byte) (int, error) {
	l.writeLock.Lock()
	defer l.writeLock.Unlock()
	return l.inner.Write(p)
}

func (l *loopbackTun) Close() error {
	return l.inner.Close()
}

func (l *loopbackTun) Name() (string, error) {
	return l.inner.Name()
}

func (l *loopbackTun) Start() error {
	return l.inner.Start()
}

func (l *loopbackTun) UpdateRouteOptions(tunOptions tun.Options) error {
	return l.inner.UpdateRouteOptions(tunOptions)
}
