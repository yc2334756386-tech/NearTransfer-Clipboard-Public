"""Bonjour announcements and foreground phone presence, across active LAN adapters."""
from __future__ import annotations
import ipaddress
import re
import socket
import threading
import time
import psutil
from zeroconf import IPVersion, ServiceBrowser, ServiceInfo, ServiceListener, Zeroconf

SERVICE = '_neartransfer._tcp.local.'
PHONE_SERVICE = '_neartrans-ios._tcp.local.'


def local_addresses():
    stats = psutil.net_if_stats()
    result = set()
    for name, addresses in psutil.net_if_addrs().items():
        # Do not announce VPN-only addresses to physical LAN peers. Keep real
        # private 172.x networks; classify interfaces, not whole private ranges.
        if re.search(r'(?i)(nekotun|wintun|wireguard|tailscale|zerotier|\btun\d*\b|\btap\b|vpn|vEthernet|vmware|virtualbox)', name):
            continue
        if name in stats and not stats[name].isup:
            continue
        for address in addresses:
            if address.family != socket.AF_INET:
                continue
            ip = ipaddress.ip_address(address.address)
            if not ip.is_loopback and not ip.is_link_local and not ip.is_unspecified and not ip.is_multicast:
                # Fake-IP VPN adapters are not LAN peers.
                if ip not in ipaddress.ip_network('198.18.0.0/15'):
                    result.add(str(ip))
    return sorted(result, key=lambda value: (not ipaddress.ip_address(value).is_private, value))


class LANDiscovery(ServiceListener):
    def __init__(self, peer, port):
        self.peer, self.port = peer, port
        self.lock = threading.Lock()
        self.nearby = {}
        self.addresses = []
        self.error = ''
        self.zc = self.browser = self.info = None
        self.stopped = threading.Event()
        self.thread = None

    def start(self):
        self.thread = threading.Thread(target=self._run, daemon=True, name='neartransfer-discovery')
        self.thread.start()

    def _run(self):
        previous = None
        while not self.stopped.is_set():
            try:
                addresses = local_addresses()
                state = (tuple(addresses), self.peer.name)
                if state != previous or self.zc is None:
                    self._disconnect()
                    if not addresses:
                        raise OSError('未找到可用局域网，请连接 Wi-Fi 或网线')
                    self.zc = Zeroconf(interfaces=addresses, ip_version=IPVersion.V4Only)
                    self.info = ServiceInfo(SERVICE, self.peer.identity['id'] + '.' + SERVICE,
                        addresses=[socket.inet_aton(value) for value in addresses], port=self.port,
                        server='neartransfer-' + self.peer.identity['id'] + '.local.',
                        properties={'name': self.peer.name, 'id': self.peer.identity['id'], 'v': '2',
                                    'fp': self.peer.fingerprint, 'platform': 'windows'})
                    self.zc.register_service(self.info)
                    self.browser = ServiceBrowser(self.zc, PHONE_SERVICE, self)
                    previous = state
                with self.lock:
                    self.addresses, self.error = addresses, ''
            except Exception as error:
                self._disconnect()
                with self.lock:
                    self.error = str(error)
            self.stopped.wait(8)
        self._disconnect()

    def _disconnect(self):
        if self.browser:
            self.browser.cancel()
            self.browser = None
        if self.zc:
            self.zc.close()
            self.zc = None
        with self.lock:
            self.nearby.clear()

    def add_service(self, zeroconf, service_type, name):
        self.update_service(zeroconf, service_type, name)

    def update_service(self, zeroconf, service_type, name):
        info = zeroconf.get_service_info(service_type, name, timeout=2000)
        if not info:
            return
        def value(key, fallback=''):
            return (info.properties.get(key.encode()) or fallback.encode()).decode('utf-8', 'replace')
        device_id = value('id')
        if not device_id:
            return
        with self.lock:
            self.nearby[name] = {'id': device_id, 'name': value('name', 'iPhone'), 'clientRole': value('clientRole'), 'seen': time.time()}

    def remove_service(self, zeroconf, service_type, name):
        with self.lock:
            self.nearby.pop(name, None)

    def snapshot(self):
        with self.lock:
            return {'addresses': list(self.addresses), 'error': self.error,
                    'nearby': [dict(item) for item in self.nearby.values()]}

    def close(self):
        self.stopped.set()
        if self.thread:
            self.thread.join(timeout=5)
