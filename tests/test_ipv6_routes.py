"""IPv6 planner and real shell route handling with isolated fake network tools."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("route_planner", ROOT / "local_ipv6_routes.py")
planner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(planner)

IFCONFIG = """en1: flags=8863<UP,BROADCAST,RUNNING,MULTICAST> mtu 1500
    inet 192.168.1.172 netmask 0xffffff00
    inet6 fe80::1%en1 prefixlen 64 secured
    inet6 fd12:3456:789a:1::abcd prefixlen 64 autoconf secured
en0: flags=8863<UP,BROADCAST,RUNNING,MULTICAST> mtu 1500
    inet 192.168.8.180 netmask 0xffffff00
    inet6 2001:db8:42::1234 prefixlen 64
utun7: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500
    inet6 fd98:abcd:12::2 prefixlen 64
utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1400
    inet6 fe80::9876%utun4 prefixlen 64
lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
    inet6 ::1 prefixlen 128
"""

DEVICES = {"result": {"devices": [{"connectionProperties": {
    "tunnelState": "connected", "tunnelIPAddress": "fd98:abcd:12::1"}}]}}


class PlannerTests(unittest.TestCase):
    def test_only_requested_physical_networks_and_connected_device_host(self):
        routes = planner.plan_routes(IFCONFIG, ["en1"], DEVICES)
        self.assertEqual([(r["prefix"], r["interface"]) for r in routes], [
            ("fd12:3456:789a:1::/64", "en1"), ("fd98:abcd:12::1/128", "utun7")])

    def test_disconnected_metadata_is_not_a_tunnel(self):
        devices = json.loads(json.dumps(DEVICES))
        devices["result"]["devices"][0]["connectionProperties"]["tunnelState"] = "disconnected"
        self.assertFalse(any(r["kind"] == "apple-device"
                             for r in planner.plan_routes(IFCONFIG, ["en1"], devices)))

    def test_missing_interface_drops_saved_tunnel(self):
        saved = planner.plan_routes(IFCONFIG, [], DEVICES)
        self.assertEqual(planner.plan_routes(IFCONFIG.split("utun7:")[0], [], saved=saved), [])

    def test_reused_utun_with_changed_address_is_rejected(self):
        saved = planner.plan_routes(IFCONFIG, [], DEVICES)
        text = IFCONFIG.replace("fd98:abcd:12::2", "fd98:abcd:12::3")
        self.assertEqual(planner.plan_routes(text, [], saved=saved), [])

    def test_no_broad_or_injected_cached_routes(self):
        saved = [{"kind": "lan", "prefix": "fc00::/7", "interface": "en1"},
                 {"kind": "apple-device", "prefix": "::/0", "interface": "utun7"},
                 {"kind": "lan", "prefix": "fd12:3456:789a:1::/64", "interface": "utun4"},
                 None, {"kind": "lan", "prefix": "not-an-ip", "interface": "en1"}]
        self.assertEqual(planner.plan_routes(IFCONFIG, [], saved=saved), [])

    def test_down_and_host_only_interfaces_are_ignored(self):
        text = IFCONFIG.replace("UP,BROADCAST,RUNNING,MULTICAST", "BROADCAST,MULTICAST")
        self.assertEqual(planner.plan_routes(text, ["en0", "en1"]), [])
        self.assertEqual(planner.plan_routes(IFCONFIG.replace("prefixlen 64", "prefixlen 128"), ["en1"]), [])

    def test_snapshot_does_not_overwrite_symlink(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            target = root / "target"
            target.write_text("untouched")
            link = root / "snapshot"
            link.symlink_to(target)
            result = subprocess.run(["/usr/bin/python3", str(ROOT / "local_ipv6_routes.py"),
                                     "--snapshot", str(link), "--save", "--interfaces", "en1"],
                                    input=IFCONFIG, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(target.read_text(), "untouched")


FAKE = r'''#!/usr/bin/python3
import json, os, subprocess, sys
from pathlib import Path
root = Path(os.environ['VPN_ROUTE_TEST'])
name = Path(sys.argv[0]).name
args = sys.argv[1:]
if name == 'ifconfig':
    print((root/'ifconfig').read_text())
elif name == 'netstat':
    pass
elif name == 'vpn':
    if args == ['stats']:
        print('    Tunnel Mode (IPv6):          ' + os.environ.get('VPN_IPV6_MODE', 'Split Exclude'))
elif name == 'route':
    if 'get' in args:
        print('  interface: ' + ('en0' if args[-1].startswith('2001:') else 'en1'))
    else:
        with (root/'route-events').open('a') as out:
            out.write(json.dumps(args)+'\n')
        if os.environ.get('VPN_ROUTE_FAIL'):
            sys.exit(1)
elif name == 'sudo':
    assert args[0] == str(root/'bin/route'), args
    sys.exit(subprocess.call(args))
elif name == 'sleep':
    pass
elif name == 'xcrun':
    if args[:4] == ['devicectl', 'device', 'info', 'processes']:
        print('ERROR: live device RPC failed')
        sys.exit(int(os.environ.get('VPN_DEVICE_CODE','1')))
    Path(args[args.index('--json-output')+1]).write_text('{}')
'''


class ShellRoutesTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="vpn-route-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name in ["ifconfig", "netstat", "vpn", "route", "sudo", "sleep", "xcrun", "security"]:
            path = bin_dir / name
            path.write_text(FAKE)
            path.chmod(0o700)
        (self.root / "ifconfig").write_text(IFCONFIG)
        directory = self.root / "scripts & tools"
        directory.mkdir()
        source = (ROOT / "vpn-script.sh").read_text()
        for original, fake in [("/opt/cisco/secureclient/bin/vpn", "vpn"),
                               ("/sbin/ifconfig", "ifconfig"), ("/sbin/route", "route"),
                               ("/usr/sbin/netstat", "netstat")]:
            source = source.replace(original, str(bin_dir / fake))
        self.script = directory / "vpn-script.sh"
        self.script.write_text(source)
        (directory / "local_ipv6_routes.py").write_text((ROOT / "local_ipv6_routes.py").read_text())
        self.env = dict(os.environ, HOME=str(self.root), VPN_ROUTE_TEST=str(self.root),
                        PATH=str(bin_dir) + ":/usr/bin:/bin:/usr/sbin:/sbin")

    def run_script(self, *args, expected=0):
        result = subprocess.run(["/bin/bash", str(self.script), *args], env=self.env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_dry_run_has_no_route_or_snapshot_changes(self):
        result = self.run_script('routes', '--dry-run')
        self.assertIn('fd12:3456:789a:1::/64 -> en1', result.stdout)
        self.assertFalse((self.root/'route-events').exists())
        self.assertFalse((self.root/'Library/Application Support/SecureClientAutoLogin/local-ipv6-routes.json').exists())

    def test_ipv6_drop_skips_ipv6_changes_and_keeps_ipv4_repair(self):
        self.env['VPN_IPV6_MODE'] = 'Drop All Traffic'
        result = self.run_script('routes', expected=2)
        self.assertIn('Drop All Traffic', result.stdout)
        self.assertNotIn('device request succeeded', result.stdout)
        events = [json.loads(line) for line in (self.root/'route-events').read_text().splitlines()]
        self.assertTrue(any('192.168.1.0' in args for args in events))
        self.assertFalse(any('-inet6' in args for args in events))
        self.assertIn('Local IPv4 route entries stable', result.stdout)
        self.assertFalse(any('disconnect' in args for args in events))

    def test_missing_ipv6_policy_is_not_reported_as_ready(self):
        self.env['VPN_IPV6_MODE'] = ''
        self.run_script('routes', '--dry-run', expected=1)

    def test_route_command_failure_is_not_reported_as_success(self):
        self.env['VPN_ROUTE_FAIL'] = '1'
        self.run_script('routes', expected=1)

    def test_real_rpc_failure_is_not_cached_device_success(self):
        self.run_script('device-check', 'watch-id', expected=1)
        self.env['VPN_DEVICE_CODE'] = '0'
        self.assertIn('Live device request succeeded', self.run_script('device-check', 'watch-id').stdout)


if __name__ == '__main__':
    unittest.main()
