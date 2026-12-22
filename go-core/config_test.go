package vlesscore

import (
	"os/exec"
	"strings"
	"testing"
)

func TestCheckConfig_FromPythonGenerator(t *testing.T) {
	link := "vless://11111111-2222-3333-4444-555555555555@example.com:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.apple.com&fp=chrome&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=0123abcd&type=tcp#TestNode"
	cmd := exec.Command("python3", "../tools/vless_to_singbox.py", link)
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("python generator failed: %v", err)
	}
	if err := CheckConfig(string(out)); err != nil {
		t.Fatalf("CheckConfig rejected generated config: %v\nConfig:\n%s", err, string(out))
	}
}

func TestCheckConfig_RuleModeWithRejectAndDNSRules(t *testing.T) {
	cfg := `{
  "log": { "level": "warn", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "https", "tag": "dns_proxy", "server": "1.1.1.1", "detour": "proxy" },
      { "type": "udp", "tag": "dns_direct", "server": "223.5.5.5" }
    ],
    "rules": [
      { "domain_suffix": ["cn"], "action": "route", "server": "dns_direct" },
      { "domain_keyword": ["doubleclick"], "action": "predefined", "rcode": "REFUSED" },
      { "domain": ["www.google.com"], "action": "route", "server": "dns_proxy" }
    ],
    "final": "dns_proxy",
    "strategy": "ipv4_only"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": ["10.7.1.1/24"],
      "mtu": 1400,
      "auto_route": false,
      "strict_route": false,
      "stack": "gvisor"
    }
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "example.com",
      "server_port": 443,
      "uuid": "11111111-2222-3333-4444-555555555555",
      "flow": "xtls-rprx-vision",
      "packet_encoding": "xudp",
      "tls": {
        "enabled": true,
        "server_name": "www.apple.com",
        "utls": { "enabled": true, "fingerprint": "chrome" },
        "reality": {
          "enabled": true,
          "public_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
          "short_id": "0123abcd"
        }
      }
    },
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "ip_cidr": ["10.7.0.0/24"], "outbound": "direct" },
      { "ip_is_private": true, "outbound": "direct" },
      { "domain_suffix": ["cn"], "action": "route", "outbound": "direct" },
      { "domain_keyword": ["doubleclick"], "action": "reject" },
      { "domain": ["www.google.com"], "action": "route", "outbound": "proxy" },
      { "ip_cidr": ["1.2.3.4/32"], "action": "route", "outbound": "direct" }
    ],
    "default_domain_resolver": "dns_direct",
    "final": "proxy",
    "auto_detect_interface": true
  }
}`
	if err := CheckConfig(cfg); err != nil {
		t.Fatalf("CheckConfig rejected rule-mode config: %v", err)
	}
}

func TestCheckConfig_HeadlessURLTestConfig(t *testing.T) {
	cfg := `{
  "log": { "level": "warn", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "udp", "tag": "dns_direct", "server": "223.5.5.5" }
    ],
    "final": "dns_direct",
    "strategy": "ipv4_only"
  },
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "example.com",
      "server_port": 443,
      "uuid": "11111111-2222-3333-4444-555555555555",
      "flow": "xtls-rprx-vision",
      "packet_encoding": "xudp",
      "tls": {
        "enabled": true,
        "server_name": "www.apple.com",
        "utls": { "enabled": true, "fingerprint": "chrome" },
        "reality": {
          "enabled": true,
          "public_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
          "short_id": "0123abcd"
        }
      }
    },
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "default_domain_resolver": "dns_direct",
    "final": "proxy"
  }
}`
	if err := CheckConfig(cfg); err != nil {
		t.Fatalf("CheckConfig rejected headless config: %v", err)
	}
}

func TestCheckConfig_RejectsInvalidJSON(t *testing.T) {
	err := CheckConfig(`{"outbounds": [{"type": "bogus"}]}`)
	if err == nil || !strings.Contains(err.Error(), "parse") {
		t.Fatalf("expected parse error for invalid outbound type, got: %v", err)
	}
}
