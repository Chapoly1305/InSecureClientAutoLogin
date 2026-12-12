#!/usr/bin/python3
"""Plan narrow local IPv6 routes; never change routes or VPN policy here."""

import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import sys
import tempfile


def interface_networks(text):
    result = {}
    interface = None
    for line in text.splitlines():
        match = re.match(r"^([a-zA-Z0-9]+):.*flags=.*<([^>]+)>", line)
        if match:
            interface = match[1] if "UP" in match[2].split(",") else None
            continue
        match = re.search(r"\binet6\s+(\S+).*\bprefixlen\s+(\d+)", line)
        if interface and match:
            try:
                address = ipaddress.IPv6Interface(match[1].split("%")[0] + "/" + match[2])
            except ValueError:
                continue
            if (64 <= address.network.prefixlen < 128
                    and not address.ip.is_link_local
                    and not address.ip.is_loopback
                    and not address.ip.is_multicast
                    and not address.ip.is_unspecified):
                result.setdefault(interface, []).append(address)
    return result


def valid_route(route, networks, physical):
    if not isinstance(route, dict):
        return False
    interface, kind = route.get("interface"), route.get("kind")
    try:
        network = ipaddress.IPv6Network(route.get("prefix", ""), strict=True)
    except (ValueError, TypeError):
        return False
    if kind == "lan":
        return (interface in physical and re.fullmatch(r"en\d+", interface) is not None
                and any(network == address.network for address in networks.get(interface, [])))
    if kind == "apple-device":
        # Match the live interface address as well as the device prefix. utun
        # numbers can be reused by Cisco after a developer tunnel disappears.
        return (isinstance(interface, str) and re.fullmatch(r"utun\d+", interface) is not None
                and network.prefixlen == 128 and network.network_address in ipaddress.IPv6Network("fc00::/7")
                and any(str(address.ip) == route.get("local_address")
                        and network.network_address in address.network
                        and network.network_address != address.ip
                        for address in networks.get(interface, [])))
    return False


def plan_routes(ifconfig, physical, devices=None, saved=None):
    networks = interface_networks(ifconfig)
    candidates = [dict(kind="lan", prefix=str(address.network), interface=interface)
                  for interface in physical if re.fullmatch(r"en\d+", interface)
                  for address in networks.get(interface, [])]
    for device in (devices or {}).get("result", {}).get("devices", []):
        properties = device.get("connectionProperties", {})
        if properties.get("tunnelState") != "connected":
            continue
        try:
            peer = ipaddress.IPv6Address(properties.get("tunnelIPAddress", ""))
        except ValueError:
            continue
        for interface, addresses in networks.items():
            if not re.fullmatch(r"utun\d+", interface):
                continue
            for address in addresses:
                if peer in address.network and peer != address.ip:
                    candidates.append(dict(kind="apple-device", prefix=str(peer) + "/128",
                                           interface=interface, local_address=str(address.ip)))
    candidates += saved if isinstance(saved, list) else []
    # Accept exactly known shapes, not arbitrary fields from a stale cache.
    routes = {}
    for candidate in candidates:
        if valid_route(candidate, networks, physical):
            keys = ("kind", "prefix", "interface", "local_address")
            route = {key: candidate[key] for key in keys if key in candidate}
            routes[(route["prefix"], route["interface"])] = route
    return [routes[key] for key in sorted(routes)]


def load_json(path, default):
    try:
        return json.loads(path.read_text()) if path else default
    except (OSError, ValueError):
        return default


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--interfaces", nargs="*", default=[])
    parser.add_argument("--devices-json", type=Path)
    parser.add_argument("--snapshot", type=Path)
    parser.add_argument("--save", action="store_true")
    args = parser.parse_args()
    routes = plan_routes(sys.stdin.read(), args.interfaces,
                         load_json(args.devices_json, {}), load_json(args.snapshot, []))
    if args.save and args.snapshot:
        if args.snapshot.is_symlink():
            parser.error("Refusing to overwrite a symlink snapshot")
        args.snapshot.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd, name = tempfile.mkstemp(prefix="ipv6-routes.", dir=args.snapshot.parent)
        try:
            with os.fdopen(fd, "w") as output:
                json.dump(routes, output, indent=2)
            os.replace(name, args.snapshot)
        finally:
            if os.path.exists(name):
                os.unlink(name)
    for route in routes:
        print(route["prefix"] + " " + route["interface"])


if __name__ == "__main__":
    main()
