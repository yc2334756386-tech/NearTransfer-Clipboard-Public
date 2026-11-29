"""Desktop lifecycle and view data, without a dependency on the UI toolkit."""
from __future__ import annotations
import json
import os
from pathlib import Path
import socket
import threading
import time
from discovery import LANDiscovery
from neartransfer import Peer, atomic_json, client_role, make_server


def default_data_root():
    return Path(os.environ.get('LOCALAPPDATA', str(Path.home()))) / 'NearTransfer'


class DesktopRuntime:
    def __init__(self, root=None, host='0.0.0.0', port=53319, discovery=True, clipboard_default=False):
        self.root = Path(root) if root else default_data_root()
        self.root.mkdir(parents=True, exist_ok=True)
        try:
            self.settings = json.loads((self.root / 'settings.json').read_text('utf-8'))
        except (OSError, ValueError):
            self.settings = {}
        self.settings.update(clipboard=False, clipboardModeVersion=4)
        atomic_json(self.root / 'settings.json', self.settings)
        self.peer = Peer(self.root, self.settings.get('name', socket.gethostname()), False)
        self.peer.manual_clipboard_only = True
        self.peer.received_root = Path(self.settings.get('savePath', str(self.root / 'Received')))
        self.peer.received_root.mkdir(parents=True, exist_ok=True)
        self.stop_event = threading.Event()
        try:
            self.server = make_server(self.peer, host, port)
        except OSError:
            if port == 0:
                raise
            self.server = make_server(self.peer, host, 0)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True, name='neartransfer-https')
        self.thread.start()
        self.discovery = LANDiscovery(self.peer, self.server.server_port) if discovery else None
        if self.discovery:
            self.discovery.start()

    def save_settings(self, **values):
        if 'savePath' in values:
            selected = Path(values['savePath']).resolve()
            selected.mkdir(parents=True, exist_ok=True)
            probe = selected / ('.neartransfer-' + str(time.time_ns()))
            try: probe.write_bytes(b'')
            finally: probe.unlink(missing_ok=True)
            values['savePath'] = str(selected)
        self.settings.update(values)
        self.settings['clipboard'] = False
        atomic_json(self.root / 'settings.json', self.settings)
        self.peer.name = self.settings.get('name', self.peer.name)
        self.settings['clipboard'] = False
        self.peer.clipboard_enabled = False
        self.peer.received_root = Path(self.settings.get('savePath', str(self.root / 'Received')))

    def clipboard_action(self, owner, send):
        return self.peer.manual_clipboard.begin(owner, send)

    def snapshot(self):
        discovery = self.discovery.snapshot() if self.discovery else {'addresses': ['127.0.0.1'], 'error': '', 'nearby': []}
        nearby_ids = {item['id'] for item in discovery['nearby']}
        with self.peer.lock:
            clients = {key: dict(value) for key, value in self.peer.identity['clients'].items()}
            devices = [{'id': key, 'name': value['name'], 'nearby': key in nearby_ids,
                        'online': time.time() - self.peer.last_seen.get(key, 0) < 20}
                       for key, value in clients.items() if client_role(value) != 'share']
            pending = [{'id': value['id'], 'name': value['name'], 'code': value['code'],
                        'seconds': max(0, int(value['expires'] - time.monotonic()))}
                       for value in self.peer.pending_pairs.values()
                       if value['status'] == 'pending' and value['expires'] > time.monotonic()]
            served = {key: set(value) for key, value in self.peer.served_chunks.items()}
            wire = dict(self.peer.wire_progress)
        discovery = {**discovery, 'nearby': [item for item in discovery['nearby']
            if client_role(clients.get(item['id'], item)) != 'share']}
        records = []
        for direction in ('incoming', 'outgoing'):
            for file in (self.root / direction).glob('*/meta.json'):
                try:
                    meta = json.loads(file.read_text('utf-8'))
                    if meta.get('deletedAt'): continue
                    manifest = meta['manifest']
                    complete = meta.get('complete', False)
                    path = ''
                    if direction == 'incoming':
                        present = {int(part.stem) for part in file.parent.glob('*.part') if part.stem.isdigit()}
                        count = len(present)
                        if complete:
                            path = meta.get('destination') or str(self.root / 'Received' / (manifest['id'] + '-' + manifest['name']))
                        targets = [meta['owner']]
                    else:
                        path = str(file.parent / 'payload')
                        targets = meta.get('recipients') or list(clients)
                        complete = bool(targets) and set(targets).issubset(meta.get('acknowledged', []))
                        count = min((len(served.get((manifest['id'], target), set())) for target in targets), default=0)
                    total = len(manifest['chunks'])
                    def bytes_for(indices):
                        return sum(min(manifest['chunkSize'], manifest['size'] - i * manifest['chunkSize'])
                                   for i in indices if 0 <= i < total)
                    def bytes_for_target(target, confirmed):
                        return bytes_for(confirmed) + sum(min(value, manifest['chunkSize'], manifest['size'] - key[3] * manifest['chunkSize'])
                            for key, value in wire.items() if key[:3] == (direction, manifest['id'], target) and key[3] not in confirmed)
                    transferred = (bytes_for_target(meta['owner'], present) if direction == 'incoming' else
                        min((bytes_for_target(target, served.get((manifest['id'], target), set())) for target in targets), default=0))
                    progress = 100 if complete else min(99, int(transferred / max(1, manifest['size']) * 100))
                    if direction == 'outgoing':
                        state = '已送达' if complete else ('等待手机确认' if count >= total and total else ('正在发送' if transferred else '等待手机接收'))
                    else:
                        state = '已接收' if complete else ('正在校验' if count >= total else '正在接收')
                    names = [value['name'].removesuffix(' · 分享') if client_role(value) == 'share' else value['name']
                             for key, value in clients.items() if key in targets]
                    records.append({'id': manifest['id'], 'name': manifest['name'], 'size': manifest['size'],
                        'direction': direction, 'progress': progress, 'transferredBytes': manifest['size'] if complete else transferred, 'state': state, 'complete': complete,
                        'path': path, 'folder': str(file.parent), 'devices': '、'.join(names) or '已配对设备', 'time': meta.get('createdAt', file.stat().st_mtime)})
                except (OSError, ValueError, KeyError):
                    continue
        return {'devices': devices, 'pending': pending, 'discovery': discovery,
                'records': sorted(records, key=lambda item: item['time'], reverse=True), 'name': self.peer.name,
                'port': self.server.server_port, 'clipboard': self.peer.clipboard_enabled,
            'savePath': str(self.peer.received_root), 'clipboardPending': self.peer.manual_clipboard.pending(),
            'clipboardNotices': self.peer.drain_clipboard_notices()}

    def close(self):
        self.stop_event.set()
        if self.discovery:
            self.discovery.close()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=3)
