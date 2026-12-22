package vlesscore

import (
	"testing"
)

func makeIPv4Packet(src, dst [4]byte, withDarwinHeader bool) []byte {
	hdrLen := 0
	if withDarwinHeader {
		hdrLen = 4
	}
	pkt := make([]byte, hdrLen+20)
	if withDarwinHeader {
		pkt[3] = 2 // AF_INET
	}
	pkt[hdrLen] = 0x45 // IPv4, IHL=5 (20 bytes)
	copy(pkt[hdrLen+12:hdrLen+16], src[:])
	copy(pkt[hdrLen+16:hdrLen+20], dst[:])
	return pkt
}

func TestReflectIfLoopbackIPv4_Raw(t *testing.T) {
	tunnel := [4]byte{10, 7, 1, 1}
	device := [4]byte{10, 7, 0, 1}

	pkt := makeIPv4Packet(tunnel, device, false)
	if !ReflectIfLoopbackIPv4(pkt, tunnel, device) {
		t.Fatal("expected packet to 10.7.0.1 to be reflected")
	}
	if [4]byte(pkt[12:16]) != device || [4]byte(pkt[16:20]) != tunnel {
		t.Fatalf("unexpected swapped IPs: src=%v dst=%v", pkt[12:16], pkt[16:20])
	}
}

func TestReflectIfLoopbackIPv4_DarwinHeader(t *testing.T) {
	tunnel := [4]byte{10, 7, 1, 1}
	device := [4]byte{10, 7, 0, 1}

	pkt := makeIPv4Packet(tunnel, device, true)
	if !ReflectIfLoopbackIPv4(pkt, tunnel, device) {
		t.Fatal("expected Darwin utun packet to 10.7.0.1 to be reflected")
	}
	if pkt[3] != 2 {
		t.Fatalf("expected AF_INET header preserved, got %v", pkt[:4])
	}
	if [4]byte(pkt[16:20]) != device || [4]byte(pkt[20:24]) != tunnel {
		t.Fatalf("unexpected swapped IPs with Darwin header: src=%v dst=%v", pkt[16:20], pkt[20:24])
	}
}

func TestReflectIfLoopbackIPv4_IgnoresNormalTraffic(t *testing.T) {
	tunnel := [4]byte{10, 7, 1, 1}
	device := [4]byte{10, 7, 0, 1}

	pkt := makeIPv4Packet(tunnel, [4]byte{1, 1, 1, 1}, true)
	if ReflectIfLoopbackIPv4(pkt, tunnel, device) {
		t.Fatal("normal internet packet must not be reflected")
	}
}
