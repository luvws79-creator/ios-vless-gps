package vlesscore

import (
	"context"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/adapter/inbound"
	"github.com/sagernet/sing-box/adapter/outbound"
	boxService "github.com/sagernet/sing-box/adapter/service"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/dns/transport/local"
	"github.com/sagernet/sing-box/protocol/block"
	"github.com/sagernet/sing-box/protocol/direct"
	"github.com/sagernet/sing-box/protocol/tun"
	"github.com/sagernet/sing-box/protocol/vless"
)

// minimalContext registers strictly the protocols required by ios-vless-gps:
// - Inbound:  tun
// - Outbound: vless (+ REALITY + xtls-rprx-vision), direct, block
// - DNS:      udp, https, local
//
// Everything else (VMess, Trojan, Shadowsocks, QUIC, WireGuard, Tailscale, Naive, SSH, etc.)
// is intentionally excluded to keep the iOS PacketTunnel binary and RSS well below 50 MB.
func minimalContext(ctx context.Context) context.Context {
	inbounds := inbound.NewRegistry()
	tun.RegisterInbound(inbounds)

	outbounds := outbound.NewRegistry()
	direct.RegisterOutbound(outbounds)
	block.RegisterOutbound(outbounds)
	vless.RegisterOutbound(outbounds)

	dnsTransports := dns.NewTransportRegistry()
	transport.RegisterUDP(dnsTransports)
	transport.RegisterHTTPS(dnsTransports)
	local.RegisterTransport(dnsTransports)

	endpoints := endpoint.NewRegistry()
	services := boxService.NewRegistry()

	return box.Context(ctx, inbounds, outbounds, endpoints, dnsTransports, services)
}
