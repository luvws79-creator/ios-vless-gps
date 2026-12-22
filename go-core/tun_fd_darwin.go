//go:build darwin

package vlesscore

import "golang.org/x/sys/unix"

const utunControlName = "com.apple.net.utun_control"

// GetTunnelFileDescriptor scans open file descriptors for Darwin's utun control socket
// belonging to the active NEPacketTunnelProvider (fallback if KVC `socket.fileDescriptor` fails).
func GetTunnelFileDescriptor() int32 {
	ctlInfo := &unix.CtlInfo{}
	copy(ctlInfo.Name[:], utunControlName)
	for fd := 0; fd < 1024; fd++ {
		addr, err := unix.Getpeername(fd)
		if err != nil {
			continue
		}
		addrCTL, loaded := addr.(*unix.SockaddrCtl)
		if !loaded {
			continue
		}
		if ctlInfo.Id == 0 {
			if err = unix.IoctlCtlInfo(fd, ctlInfo); err != nil {
				continue
			}
		}
		if addrCTL.ID == ctlInfo.Id {
			return int32(fd)
		}
	}
	return -1
}

func getTunnelName(fd int) (string, error) {
	return unix.GetsockoptString(fd, 2 /* SYSPROTO_CONTROL */, 2 /* UTUN_OPT_IFNAME */)
}
