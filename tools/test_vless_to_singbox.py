import unittest

from vless_to_singbox import build_singbox_config, parse_vless_link


class TestVlessToSingbox(unittest.TestCase):
    VALID_LINK = (
        "vless://11111111-2222-3333-4444-555555555555@example.com:443"
        "?encryption=none&flow=xtls-rprx-vision&security=reality"
        "&sni=www.microsoft.com&fp=chrome&pbk=TEST_PUBLIC_KEY&sid=abcd1234&type=tcp#MyNode"
    )

    def test_parse_valid_reality_vision(self):
        node = parse_vless_link(self.VALID_LINK)
        self.assertEqual(node.host, "example.com")
        self.assertEqual(node.port, 443)
        self.assertEqual(node.uuid, "11111111-2222-3333-4444-555555555555")
        self.assertEqual(node.server_name, "www.microsoft.com")
        self.assertEqual(node.fingerprint, "chrome")
        self.assertEqual(node.public_key, "TEST_PUBLIC_KEY")
        self.assertEqual(node.short_id, "abcd1234")
        self.assertEqual(node.flow, "xtls-rprx-vision")
        self.assertEqual(node.name, "MyNode")

    def test_reject_non_tcp_transport(self):
        bad = self.VALID_LINK.replace("type=tcp", "type=grpc")
        with self.assertRaises(ValueError):
            parse_vless_link(bad)

    def test_reject_non_reality(self):
        bad = self.VALID_LINK.replace("security=reality", "security=tls")
        with self.assertRaises(ValueError):
            parse_vless_link(bad)

    def test_reject_missing_pbk(self):
        bad = self.VALID_LINK.replace("&pbk=TEST_PUBLIC_KEY", "")
        with self.assertRaises(ValueError):
            parse_vless_link(bad)

    def test_build_singbox_modern_schema(self):
        node = parse_vless_link(self.VALID_LINK)
        cfg = build_singbox_config(node)

        proxy = cfg["outbounds"][0]
        self.assertEqual(proxy["type"], "vless")
        self.assertEqual(proxy["flow"], "xtls-rprx-vision")
        self.assertTrue(proxy["tls"]["reality"]["enabled"])
        self.assertEqual(proxy["tls"]["reality"]["public_key"], "TEST_PUBLIC_KEY")
        self.assertEqual(proxy["tls"]["utls"]["fingerprint"], "chrome")

        # Verify sing-box 1.12–1.14 typed DNS format (no legacy `address` field)
        for server in cfg["dns"]["servers"]:
            self.assertIn("type", server)
            self.assertNotIn("address", server)

        self.assertEqual(cfg["route"]["default_domain_resolver"], "dns_direct")
        self.assertEqual(cfg["inbounds"][0]["auto_route"], False)
        self.assertIn("10.7.0.0/24", cfg["route"]["rules"][2]["ip_cidr"])

    def test_routing_mode_rule_with_custom_rules(self):
        node = parse_vless_link(self.VALID_LINK)
        cfg = build_singbox_config(
            node,
            routing_mode="rule",
            rule_default_to_proxy=True,
            custom_rules=[
                {"match_type": "domain_suffix", "value": "apple.com", "action": "direct", "enabled": True},
                {"match_type": "domain_keyword", "value": "ads", "action": "reject", "enabled": True},
                {"match_type": "ip_cidr", "value": "1.2.3.4/32", "action": "proxy", "enabled": True},
                {"match_type": "domain", "value": "ignored.example", "action": "direct", "enabled": False},
            ],
        )

        rules = cfg["route"]["rules"]
        # First 4 are sniff, hijack-dns, loopback, private
        self.assertIn({"domain_suffix": ["apple.com"], "action": "route", "outbound": "direct"}, rules)
        self.assertIn({"domain_keyword": ["ads"], "action": "reject"}, rules)
        self.assertIn({"ip_cidr": ["1.2.3.4/32"], "action": "route", "outbound": "proxy"}, rules)
        self.assertEqual(len(rules), 7)
        self.assertEqual(cfg["route"]["final"], "proxy")

        dns_rules = cfg["dns"]["rules"]
        self.assertIn({"domain_suffix": ["apple.com"], "action": "route", "server": "dns_direct"}, dns_rules)
        self.assertIn({"domain_keyword": ["ads"], "action": "predefined", "rcode": "REFUSED"}, dns_rules)
        self.assertEqual(len(dns_rules), 2)  # ip_cidr skipped in DNS rules

    def test_routing_mode_global_and_direct(self):
        node = parse_vless_link(self.VALID_LINK)

        gcfg = build_singbox_config(
            node,
            routing_mode="global",
            custom_rules=[{"match_type": "domain_suffix", "value": "cn", "action": "direct", "enabled": True}],
        )
        self.assertEqual(gcfg["route"]["final"], "proxy")
        self.assertEqual(gcfg["dns"]["final"], "dns_proxy")
        self.assertEqual(len(gcfg["route"]["rules"]), 4)

        dcfg = build_singbox_config(node, routing_mode="direct")
        self.assertEqual(dcfg["route"]["final"], "direct")
        self.assertEqual(dcfg["dns"]["final"], "dns_direct")
        # Loopback stays direct even in direct mode
        self.assertIn("10.7.0.0/24", dcfg["route"]["rules"][2]["ip_cidr"])


if __name__ == "__main__":
    unittest.main()
