"""NearTransfer v1 reference Windows peer. Python 3.11+, HTTPS only."""
from __future__ import annotations
import tempfile

import argparse
import base64
from collections import OrderedDict, deque
import ctypes
import hashlib
import hmac
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import ssl
import threading
import time
import uuid
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

MAX_JSON = 1024 * 1024
MAX_CLIPBOARD = 32 * 1024 * 1024
MAX_CLIPBOARD_IMAGE = 128 * 1024 * 1024
DEFAULT_CHUNK = 16 * 1024 * 1024


def atomic_json(path: Path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix('.' + uuid.uuid4().hex + '.tmp')
    with temp.open('w', encoding='utf-8') as handle:
        handle.write(json.dumps(value, ensure_ascii=False))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temp, path)


def sha_file(path: Path):
    with path.open('rb') as handle:
        return hashlib.file_digest(handle, 'sha256').hexdigest()


def valid_id(value):
    return isinstance(value, str) and re.fullmatch(r'[0-9a-fA-F-]{36}', value) and str(uuid.UUID(value)) == value.lower()


def safe_name(name):
    if not isinstance(name, str) or not name or len(name) > 180:
        raise ValueError('Invalid file name')
    if name in ('.', '..') or any(ord(c) < 32 or c in '/\\:*?"<>|' for c in name) or name.endswith(('.', ' ')):
        raise ValueError('File name is not portable to Windows')
    if name.split('.')[0].upper() in {'CON', 'PRN', 'AUX', 'NUL', *('COM' + str(i) for i in range(1, 10)), *('LPT' + str(i) for i in range(1, 10))}:
        raise ValueError('Reserved file name')
    return name


def publish_received_file(temp: Path, root: Path, name: str, received_at=None):
    """Keep original names, date generic 'play' files, and never replace a file."""
    original = Path(safe_name(name))
    dated = original.stem.casefold() == 'play'
    if dated:
        stamp = datetime.fromtimestamp(time.time() if received_at is None else received_at)
        stem = original.stem + '_' + stamp.strftime('%Y-%m-%d_%H-%M-%S')
        name = stem + original.suffix
    destination = root / name
    index = 0
    while True:
        try:
            if os.name == 'nt':
                # Windows rename refuses an existing file, including case aliases.
                os.rename(temp, destination)
            else:
                os.link(temp, destination)
                temp.unlink()
            return destination
        except OSError:
            if not os.path.lexists(destination):
                raise
        if dated:
            index += 1
            destination = root / (stem + '_' + str(index) + original.suffix)
            continue
        # Reserving a directory also isolates concurrent transfers of the same name.
        while True:
            index += 1
            duplicate = root / f'同名文件 ({index})'
            try:
                duplicate.mkdir()
                break
            except FileExistsError:
                continue
        destination = duplicate / name


def client_role(value):
    role = value.get('clientRole')
    if role in ('app', 'share'):
        return role
    # Compatibility with independent share extensions paired before 0.7.
    return 'share' if str(value.get('name', '')).endswith(' · 分享') else 'app'


def validate_manifest(value):
    if not isinstance(value, dict) or not valid_id(value.get('id')):
        raise ValueError('Invalid transfer ID')
    safe_name(value.get('name'))
    size, chunk = value.get('size'), value.get('chunkSize')
    if type(size) is not int or not 0 <= size <= 2 * 1024**4:
        raise ValueError('Invalid file size')
    if type(chunk) is not int or not 1024**2 <= chunk <= 64 * 1024**2:
        raise ValueError('Invalid chunk size')
    hashes = value.get('chunks')
    if not isinstance(hashes, list) or len(hashes) != math.ceil(size / chunk) or len(hashes) > 50000:
        raise ValueError('Invalid chunk list')
    if any(not isinstance(h, str) or not re.fullmatch('[0-9a-f]{64}', h) for h in [value.get('sha256'), *hashes]):
        raise ValueError('Invalid SHA-256')
    return {k: value[k] for k in ('id', 'name', 'size', 'chunkSize', 'sha256', 'chunks')}


def certificate(root: Path):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID
    cert_path, key_path = root / 'certificate.pem', root / 'private-key.pem'
    if not cert_path.exists() or not key_path.exists():
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'NearTransfer Local Peer')])
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(datetime.now(timezone.utc) - timedelta(days=1))
                .not_valid_after(datetime.now(timezone.utc) + timedelta(days=3650))
                .add_extension(x509.SubjectAlternativeName([x509.DNSName('localhost'), x509.IPAddress(ipaddress.ip_address('127.0.0.1'))]), critical=False)
                .sign(key, hashes.SHA256()))
        key_path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    cert = x509.load_pem_x509_certificate(cert_path.read_bytes())
    return cert_path, key_path, cert.fingerprint(hashes.SHA256()).hex()


class Peer:
    def __init__(self, root, name='Windows 电脑', clipboard=False):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.lock = threading.RLock()
        self.transfer_locks = {}
        self.name = name
        self.clipboard_enabled = clipboard and os.name == 'nt'
        self.clipboard = {'text': '', 'revision': 0, 'origin': ''}
        self.clipboard.update(updatedAt=0, eventId='', serverTime=0)
        self.clipboard_sequence = None
        self.clipboard_image = None
        self.clipboard_observation = None
        self.clipboard_session = str(uuid.uuid4())
        self.clipboard_seen = OrderedDict()
        self.clipboard_notices = deque(maxlen=32)
        self.wire_progress = {}
        self.received_root = self.root / 'Received'
        self.attempts = {}
        self.pending_pairs = {}
        self.last_seen = {}
        self.served_chunks = {}
        identity = self.root / 'identity.json'
        self.identity = json.loads(identity.read_text('utf-8')) if identity.exists() else {'id': str(uuid.uuid4()), 'clients': {}}
        atomic_json(identity, self.identity)
        self.cert_path, self.key_path, self.fingerprint = certificate(self.root)
        self.rotate_code()
        for folder in ('incoming', 'outgoing', 'Received'):
            (self.root / folder).mkdir(exist_ok=True)
        from manual_clipboard import ManualClipboard
        self.manual_clipboard = ManualClipboard(self)
        self.manual_clipboard_only = False

    def rotate_code(self):
        self.code = f'{secrets.randbelow(1000000):06d}'
        self.code_expires = time.monotonic() + 300

    def transfer_lock(self, transfer_id):
        with self.lock:
            return self.transfer_locks.setdefault(transfer_id, threading.RLock())

    def info(self):
        return {'id': self.identity['id'], 'name': self.name, 'platform': 'windows', 'version': 2,
                'fingerprint': self.fingerprint, 'fileTransport': 'http-ticket-v1'}

    def file_ticket(self, owner, kind, transfer_id, lifetime=7 * 24 * 60 * 60):
        # Only a short-lived, single-file credential crosses the plain data
        # connection. The permanent pairing token stays on pinned HTTPS.
        expires = int(time.time()) + lifetime
        material = '.'.join(('nt1', owner, kind, transfer_id, str(expires)))
        with self.lock:
            token = self.identity['clients'][owner]['token']
        signature = hmac.new(token.encode(), material.encode(), hashlib.sha256).hexdigest()
        return {'version': 1, 'transferId': transfer_id, 'kind': kind,
                'expiresAt': expires, 'ticket': material + '.' + signature}

    def file_owner(self, auth, path, method):
        if not auth.startswith('Transfer '): return None
        fields = auth[9:].split('.')
        if len(fields) != 6: return None
        version, owner, kind, transfer_id, expiry, signature = fields
        if version != 'nt1' or not valid_id(owner) or not valid_id(transfer_id) or not expiry.isdigit(): return None
        if int(expiry) <= time.time(): return None
        expected_method = {'transfers': 'PUT', 'outgoing': 'GET'}.get(kind)
        if method != expected_method or not re.fullmatch(r'/v1/' + kind + '/' + re.escape(transfer_id) + r'/chunks/\d+', path): return None
        with self.lock:
            client = self.identity['clients'].get(owner)
            if not client: return None
            expected = hmac.new(client['token'].encode(), '.'.join(fields[:-1]).encode(), hashlib.sha256).hexdigest()
            if not hmac.compare_digest(signature, expected): return None
            self.last_seen[owner] = time.time()
        return owner

    def request_pair(self, body, ip):
        """mDNS only locates peers. Matching certificate-bound digits authorize trust."""
        with self.lock:
            now = time.monotonic()
            self.pending_pairs = {k: v for k, v in self.pending_pairs.items() if v['expires'] > now}
            recent = [t for t in self.attempts.get('request:' + ip, []) if now - t < 60]
            if len(recent) >= 5 or len(self.pending_pairs) >= 20:
                return 429, {'error': 'Too many pairing requests'}
            recent.append(now)
            self.attempts['request:' + ip] = recent
            device_id, request_id, nonce = body.get('deviceId'), body.get('requestId'), body.get('nonce')
            if not valid_id(device_id) or not valid_id(request_id) or not isinstance(nonce, str) or not re.fullmatch('[0-9a-f]{64}', nonce):
                return 400, {'error': 'Invalid pairing request'}
            if request_id in self.pending_pairs:
                return 409, {'error': 'Pairing request already exists'}
            material = '\n'.join(['neartransfer-pair-v1', self.fingerprint, device_id, request_id, nonce])
            digits = int.from_bytes(hashlib.sha256(material.encode()).digest()[:4], 'big') % 1000000
            secret = secrets.token_urlsafe(32)
            self.pending_pairs[request_id] = {
                'id': request_id, 'deviceId': device_id, 'name': str(body.get('name', 'iPhone'))[:100], 'clientRole': client_role(body),
                'secret': secret, 'code': f'{digits:06d}', 'expires': now + 120,
                'status': 'pending', 'token': None}
            return 200, {'requestId': request_id, 'secret': secret, 'expiresIn': 120}

    def decide_pair(self, request_id, approve):
        with self.lock:
            item = self.pending_pairs.get(request_id)
            if not item or item['expires'] <= time.monotonic() or item['status'] != 'pending':
                return False
            item['status'] = 'approved' if approve else 'rejected'
            if approve:
                token = secrets.token_urlsafe(32)
                self.identity['clients'][item['deviceId']] = {'token': token, 'name': item['name'], 'clientRole': item['clientRole']}
                atomic_json(self.root / 'identity.json', self.identity)
                item['token'] = token
            return True

    def pair_result(self, request_id, secret):
        with self.lock:
            item = self.pending_pairs.get(request_id)
            if not item or not hmac.compare_digest(item['secret'], secret):
                return 404, {'error': 'Pairing request unavailable'}
            if item['expires'] <= time.monotonic():
                return 410, {'error': 'Pairing request expired'}
            result = {'status': item['status']}
            if item['status'] == 'approved':
                result.update(self.info())
                result['token'] = item['token']
            return 200, result

    def forget(self, device_id):
        with self.lock:
            self.identity['clients'].pop(device_id, None)
            self.last_seen.pop(device_id, None)
            self.pending_pairs = {k: v for k, v in self.pending_pairs.items() if v['deviceId'] != device_id}
            atomic_json(self.root / 'identity.json', self.identity)

    def delete_record(self, direction, transfer_id):
        if direction not in ('incoming', 'outgoing') or not valid_id(transfer_id):
            raise ValueError('Invalid record')
        folder = self.root / direction / transfer_id
        with self.transfer_lock(transfer_id):
            meta = json.loads((folder / 'meta.json').read_text('utf-8'))
            # Keep a small durable tombstone. Late uploads and old clients must
            # never recreate a deleted task; received originals stay untouched.
            meta['deletedAt'] = time.time()
            atomic_json(folder / 'meta.json', meta)
            self.cleanup_deleted(folder)

    def cleanup_deleted(self, folder):
        for item in folder.iterdir():
            if item.name == 'meta.json': continue
            try:
                if item.is_dir(): shutil.rmtree(item)
                else: item.unlink(missing_ok=True)
            except OSError:
                pass  # An open Windows download handle is cleaned on completion.

    def pair(self, body, ip):
        with self.lock:
            now = time.monotonic()
            recent = [t for t in self.attempts.get(ip, []) if now - t < 60]
            if len(recent) >= 5:
                return 429, {'error': 'Too many attempts; wait one minute'}
            recent.append(now)
            self.attempts[ip] = recent
            if now > self.code_expires or not hmac.compare_digest(str(body.get('code', '')), self.code):
                return 403, {'error': 'Incorrect or expired pairing code'}
            client_id = body.get('deviceId')
            if not valid_id(client_id):
                return 400, {'error': 'Invalid device ID'}
            token = secrets.token_urlsafe(32)
            self.identity['clients'][client_id] = {'token': token, 'name': str(body.get('name', 'iPhone'))[:100], 'clientRole': client_role(body)}
            atomic_json(self.root / 'identity.json', self.identity)
            self.rotate_code()
            print(f'新配对码（5 分钟）：{self.code}', flush=True)
            return 200, {**self.info(), 'token': token}

    def owner(self, auth):
        if not auth.startswith('Bearer '):
            return None
        token = auth[7:]
        with self.lock:
            for client_id, entry in self.identity['clients'].items():
                if hmac.compare_digest(entry['token'], token):
                    self.last_seen[client_id] = time.time()
                    return client_id
        return None

    def status(self, folder, meta):
        manifest = meta['manifest']
        if meta.get('complete'):
            return {'missing': [], 'complete': True}
        # One directory enumeration instead of one disk lookup per chunk, every
        # time another block finishes. The disk remains the resume authority.
        present = {entry.name for entry in folder.iterdir()}
        missing = [i for i in range(len(manifest['chunks'])) if f'{i}.part' not in present]
        return {'missing': missing, 'complete': False}

    def commit_if_ready(self, folder, meta):
        manifest = meta['manifest']
        if meta.get('complete') or self.status(folder, meta)['missing']:
            return
        destination_root = Path(meta.get('receiveRoot', str(self.received_root)))
        destination_root.mkdir(parents=True, exist_ok=True)
        temp = destination_root / ('.neartransfer-' + manifest['id'] + '-' + uuid.uuid4().hex + '.tmp')
        digest = hashlib.sha256()
        with temp.open('wb') as output:
            for i in range(len(manifest['chunks'])):
                with (folder / f'{i}.part').open('rb') as part:
                    while data := part.read(1024 * 1024):
                        output.write(data)
                        digest.update(data)
            output.flush()
            os.fsync(output.fileno())
        if digest.hexdigest() != manifest['sha256']:
            temp.unlink(missing_ok=True)
            raise ValueError('Whole file hash mismatch')
        # Assemble on the destination volume, then publish atomically. This also
        # avoids copying every large video a second time for custom save folders.
        try:
            destination = publish_received_file(temp, destination_root, manifest['name'], meta.get('createdAt'))
        finally:
            temp.unlink(missing_ok=True)
        meta['destination'] = str(destination)
        meta['complete'] = True
        meta['finishedAt'] = time.time()
        atomic_json(folder / 'meta.json', meta)
        # Parts are retained until explicit local cleanup; the acknowledged checkpoint is durable.

    def offer(self, source, recipients=None, thumbnailer=None):
        if recipients is not None:
            with self.lock:
                if not recipients or any(device not in self.identity['clients'] for device in recipients):
                    raise ValueError('Choose a paired device')
        source = Path(source).resolve(strict=True)
        name = safe_name(source.name)
        transfer_id = str(uuid.uuid4())
        folder = self.root / 'outgoing' / transfer_id
        folder.mkdir()
        try:
            chunks, whole, size = [], hashlib.sha256(), 0
            with source.open('rb') as handle, (folder / 'payload').open('wb') as snapshot:
                while data := handle.read(DEFAULT_CHUNK):
                    snapshot.write(data)
                    size += len(data)
                    chunks.append(hashlib.sha256(data).hexdigest())
                    whole.update(data)
                snapshot.flush()
                os.fsync(snapshot.fileno())
            manifest = validate_manifest({'id': transfer_id, 'name': name, 'size': size, 'chunkSize': DEFAULT_CHUNK, 'sha256': whole.hexdigest(), 'chunks': chunks})
            if thumbnailer:
                try: thumbnailer(source, folder / 'thumbnail.jpg')
                except Exception: pass  # Missing platform codecs must not block original files.
            atomic_json(folder / 'meta.json', {'manifest': manifest, 'acknowledged': [], 'recipients': recipients, 'createdAt': time.time()})
        except Exception:
            shutil.rmtree(folder)
            raise
        return manifest

    def read_clipboard(self):
        with self.lock:
            if self.clipboard_enabled:
                sequence = clipboard_sequence()
                if sequence != self.clipboard_sequence:
                    text = windows_clipboard(expected_sequence=sequence)
                    image = text.get('data') if isinstance(text, dict) else None
                    if sequence == clipboard_sequence() and text is not None and (image is not None or len(text.encode('utf-8')) <= MAX_CLIPBOARD):
                        self.clipboard_sequence = sequence
                        self.clipboard_image = image
                        observation = self.clipboard_observation
                        stamp = observation[1] if observation and observation[0] == sequence else int(time.time() * 1000)
                        self.clipboard = {'text': '' if image is not None else text, 'revision': self.clipboard['revision'] + 1,
                            'origin': self.identity['id'], 'updatedAt': max(stamp, self.clipboard.get('updatedAt', 0) + 1), 'eventId': str(uuid.uuid4())}
                        if image is not None:
                            self.clipboard.update(kind='image', imageSHA256=hashlib.sha256(image).hexdigest(), imageBytes=len(image))
            return {**self.clipboard, 'serverTime': int(time.time() * 1000),
                    'sessionId': self.clipboard_session, 'syncVersion': 2, 'supportsImages': True}

    def keyboard_snapshot(self):
        """Metadata polling never serializes a large text body into JSON."""
        remote = self.read_clipboard()
        event = remote['eventId']
        if getattr(self, '_keyboard_event', None) != event:
            self._keyboard_event = event
            self._keyboard_payload = self.clipboard_image if remote.get('kind') == 'image' else remote.get('text', '').encode('utf-8')
            self._keyboard_digest = hashlib.sha256(self._keyboard_payload).hexdigest()
        metadata = {key: value for key, value in remote.items() if key != 'text'}
        metadata.update(kind=remote.get('kind', 'text'), contentBytes=len(self._keyboard_payload),
                        contentSHA256=self._keyboard_digest, syncVersion=3)
        return metadata, self._keyboard_payload

    def drain_clipboard_notices(self):
        with self.lock:
            notices = list(self.clipboard_notices); self.clipboard_notices.clear()
            return notices

    def sync_clipboard(self, body, owner, image_payload=None):
        """Idempotent events plus an atomic OS sequence check protect newer copies."""
        image = None
        if body.get('kind') == 'image':
            from clipboard_images import validate_png
            if image_payload is not None:
                image = image_payload
            else:
                encoded_image = body.get('imageData')
                if not isinstance(encoded_image, str) or len(encoded_image) > (MAX_CLIPBOARD_IMAGE + 2) // 3 * 4:
                    raise ValueError('Invalid clipboard image size')
                try: image = base64.b64decode(encoded_image, validate=True)
                except ValueError: raise ValueError('Invalid image encoding')
            validate_png(image)
            if body.get('imageSHA256') != hashlib.sha256(image).hexdigest(): raise ValueError('Clipboard image checksum mismatch')
        elif body.get('kind') not in (None, 'text'):
            raise ValueError('Unsupported clipboard type')
        with self.lock:
            self.read_clipboard()
            text, stamp, event = body.get('text'), body.get('updatedAt'), body.get('eventId')
            if not isinstance(text, str) or len(text.encode('utf-8')) > MAX_CLIPBOARD:
                raise ValueError('Clipboard text exceeds 32 MiB UTF-8')
            if type(stamp) is not int or stamp < 0 or stamp > int(time.time() * 1000) + 15000 or not valid_id(event):
                raise ValueError('Invalid clipboard event')
            result = self.read_clipboard()
            if event in self.clipboard_seen or event == self.clipboard['eventId']:
                return result
            # A copy observed while iOS was suspended has no trustworthy copy
            # time. Only publish it if the server is still at its known base.
            if 'baseEventId' in body and (body.get('sessionId') != self.clipboard_session or
                                         body['baseEventId'] != self.clipboard['eventId']):
                return {**result, 'conflict': True}
            if (stamp, event) > (self.clipboard.get('updatedAt', 0), self.clipboard.get('eventId', '')):
                if self.clipboard_enabled:
                    if self.clipboard_sequence is None:
                        return {**self.read_clipboard(), 'conflict': True}
                    written = windows_clipboard({'kind': 'image', 'data': image} if image is not None else text,
                        expected_sequence=self.clipboard_sequence, with_sequence=True)
                    if written is None:
                        # The OS clipboard is checked while OpenClipboard owns
                        # it, so a last-millisecond local copy is never erased.
                        return {**self.read_clipboard(), 'conflict': True}
                    _, self.clipboard_sequence = written
                changed = self.clipboard.get('imageSHA256') != hashlib.sha256(image).hexdigest() if image is not None else self.clipboard['text'] != text or self.clipboard.get('kind') == 'image'
                self.clipboard_image = image
                self.clipboard = {'text': text, 'revision': self.clipboard['revision'] + 1,
                    'origin': owner, 'updatedAt': stamp, 'eventId': event}
                if image is not None:
                    self.clipboard.update(kind='image', imageSHA256=hashlib.sha256(image).hexdigest(), imageBytes=len(image))
                if changed and self.clipboard_enabled:
                    self.clipboard_notices.append({'eventId': event,
                        'device': self.identity['clients'].get(owner, {}).get('name', '已配对设备')})
            self.clipboard_seen[event] = True
            while len(self.clipboard_seen) > 4096: self.clipboard_seen.popitem(last=False)
            return {**self.clipboard, 'serverTime': int(time.time() * 1000),
                    'sessionId': self.clipboard_session, 'syncVersion': 2, 'supportsImages': True}


def clipboard_sequence():
    return int(ctypes.windll.user32.GetClipboardSequenceNumber()) if os.name == 'nt' else 0


def windows_clipboard(text=None, expected_sequence=None, with_sequence=False):
    if os.name != 'nt':
        return None
    from ctypes import wintypes
    user32, kernel32 = ctypes.windll.user32, ctypes.windll.kernel32
    user32.OpenClipboard.argtypes = [wintypes.HWND]
    user32.RegisterClipboardFormatW.argtypes = [wintypes.LPCWSTR]
    user32.GetClipboardData.restype = wintypes.HANDLE
    user32.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
    user32.SetClipboardData.restype = wintypes.HANDLE
    kernel32.GlobalLock.argtypes = [wintypes.HGLOBAL]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalUnlock.argtypes = [wintypes.HGLOBAL]
    kernel32.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
    kernel32.GlobalAlloc.restype = wintypes.HGLOBAL
    kernel32.GlobalFree.argtypes = [wintypes.HGLOBAL]
    kernel32.GlobalSize.argtypes = [wintypes.HGLOBAL]
    kernel32.GlobalSize.restype = ctypes.c_size_t
    owner = None
    if text is not None:
        # EmptyClipboard requires a real owning window before SetClipboardData.
        # Create it on this worker thread and destroy it after publishing data.
        user32.CreateWindowExW.argtypes = [wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
            ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, ctypes.c_void_p]
        user32.CreateWindowExW.restype = wintypes.HWND
        user32.DestroyWindow.argtypes = [wintypes.HWND]
        owner = user32.CreateWindowExW(0, 'STATIC', 'NearTransfer Clipboard', 0, 0, 0, 0, 0, ctypes.c_void_p(-3), None, None, None)
        if not owner: raise OSError('Cannot create clipboard owner')
    if not user32.OpenClipboard(owner):
        if owner: user32.DestroyWindow(owner)
        return None
    allocated = []
    png_format = user32.RegisterClipboardFormatW('PNG')
    def read_bytes(format, maximum):
        handle = user32.GetClipboardData(format)
        if not handle: return None
        size = kernel32.GlobalSize(handle)
        if not 0 < size <= maximum: return None
        pointer = kernel32.GlobalLock(handle)
        if not pointer: return None
        try: return ctypes.string_at(pointer, size)
        finally: kernel32.GlobalUnlock(handle)
    try:
        if expected_sequence is not None and clipboard_sequence() != expected_sequence:
            return None
        if text is None:
            from clipboard_images import validate_png, dib_to_png
            # Prefer the lossless PNG format; screenshots often only offer DIB.
            for format in (png_format, 17, 8):
                if not user32.IsClipboardFormatAvailable(format): continue
                data = read_bytes(format, MAX_CLIPBOARD_IMAGE if format == png_format else 400 * 1024 * 1024)
                if data is not None:
                    try:
                        png = validate_png(data) if format == png_format else dib_to_png(data)
                        return {'kind': 'image', 'data': png}
                    except ValueError: pass
            # An unreadable image must never be cleared by a remote text copy.
            if any(user32.IsClipboardFormatAvailable(f) for f in (png_format, 17, 8, 2)): return None
            handle = user32.GetClipboardData(13)
            if not handle and user32.CountClipboardFormats() == 0: return ''
            pointer = kernel32.GlobalLock(handle) if handle else None
            if not pointer:
                return None
            try:
                size = kernel32.GlobalSize(handle)
                data = ctypes.string_at(pointer, min(size, (MAX_CLIPBOARD + 1) * 2))
                value = data.decode('utf-16-le', errors='replace')
                return value.split('\0', 1)[0] if '\0' in value else None
            finally:
                kernel32.GlobalUnlock(handle)
        if isinstance(text, dict):
            from clipboard_images import validate_png, png_to_dib
            png = validate_png(text['data'])
            formats = [(png_format, png), (8, png_to_dib(png))]
        else: formats = [(13, (text + '\0').encode('utf-16-le'))]
        # Allocate all representations before changing the clipboard.
        for format, raw in formats:
            handle = kernel32.GlobalAlloc(0x0042, len(raw)); allocated.append((format, handle))
            pointer = kernel32.GlobalLock(handle)
            if not pointer: raise OSError('Cannot allocate clipboard')
            try: ctypes.memmove(pointer, raw, len(raw))
            finally: kernel32.GlobalUnlock(handle)
        if not user32.EmptyClipboard(): raise OSError('Cannot clear clipboard')
        while allocated:
            format, handle = allocated[0]
            if not user32.SetClipboardData(format, handle): raise OSError('Cannot write clipboard')
            allocated.pop(0)  # Ownership moved to Windows.
    finally:
        for _, handle in allocated:
            if handle: kernel32.GlobalFree(handle)
        user32.CloseClipboard()
        if owner: user32.DestroyWindow(owner)
    if with_sequence:
        # Windows can advance its sequence when CloseClipboard / destroying
        # the transient owner renders formats. Verify the published value under
        # a second read lock rather than treating a pre-close sequence as final.
        sequence = clipboard_sequence()
        verified = windows_clipboard(expected_sequence=sequence)
        return (text, sequence) if verified == text else None
    return text


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'NearTransfer/1'

    @property
    def peer(self):
        return self.server.peer

    def log_message(self, fmt, *args):
        pass  # Never log tokens or clipboard contents.

    def setup(self):
        super().setup()
        self.connection.settimeout(45)
        self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    def reply(self, status, value):
        data = json.dumps(value, ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(data)

    def body(self, maximum=MAX_JSON):
        if self.headers.get('Transfer-Encoding'):
            raise ValueError('Chunked request bodies are unsupported')
        length = int(self.headers.get('Content-Length', '0'))
        if not 0 <= length <= maximum:
            raise ValueError('Body too large')
        raw = self.rfile.read(length)
        if len(raw) != length:
            raise ValueError('Incomplete body')
        return json.loads(raw or b'{}')

    def do_GET(self):
        self.dispatch('GET')

    def do_POST(self):
        self.dispatch('POST')

    def do_PUT(self):
        self.dispatch('PUT')

    def do_DELETE(self):
        self.dispatch('DELETE')

    def dispatch(self, method):
        try:
            self.route(method)
        except (ValueError, KeyError, TypeError, json.JSONDecodeError) as error:
            self.close_connection = True
            self.reply(400, {'error': str(error)})
        except (BrokenPipeError, ConnectionResetError, TimeoutError, ssl.SSLError):
            self.close_connection = True
        except OSError:
            self.close_connection = True
            self.reply(507, {'error': 'Storage or file access failure'})

    def keyboard_route(self, method, path, owner):
        with self.peer.lock:
            client = self.peer.identity['clients'][owner]
            if path == '/v1/keyboard-clipboard/enable' and method == 'POST':
                body = self.body(256)
                if type(body.get('enabled')) is not bool:
                    return self.reply(400, {'error': 'enabled must be boolean'})
                client['keyboardClipboard'] = body['enabled']
                atomic_json(self.peer.root / 'identity.json', self.peer.identity)
                return self.reply(200, {'ok': True, 'enabled': body['enabled']})
            if not client.get('keyboardClipboard', False):
                self.close_connection = True
                return self.reply(403, {'error': '请先在输入法中开启局域网同步'})
        body = image = None
        if path == '/v1/keyboard-clipboard/sync-file' and method == 'POST':
            encoded = self.headers.get('X-Clipboard-Metadata', '')
            if len(encoded) > 8192 or self.headers.get('Transfer-Encoding'):
                raise ValueError('Invalid clipboard metadata')
            try: body = json.loads(base64.b64decode(encoded, validate=True))
            except (ValueError, UnicodeError): raise ValueError('Invalid clipboard metadata')
            if not isinstance(body, dict) or body.get('kind') not in ('text', 'image'):
                raise ValueError('Unsupported clipboard type')
            length = int(self.headers.get('Content-Length', '-1'))
            limit = MAX_CLIPBOARD_IMAGE if body['kind'] == 'image' else MAX_CLIPBOARD
            if not 0 <= length <= limit or body.get('contentBytes') != length:
                raise ValueError('Clipboard size exceeds supported capacity')
            digest = hashlib.sha256()
            # Spool the request to disk. Interrupted uploads never publish a partial clipboard.
            with tempfile.TemporaryFile() as cache:
                remaining = length
                while remaining:
                    chunk = self.rfile.read(min(1024 * 1024, remaining))
                    if not chunk: raise ValueError('Incomplete clipboard body')
                    cache.write(chunk)
                    digest.update(chunk)
                    remaining -= len(chunk)
                if digest.hexdigest() != body.get('contentSHA256'):
                    raise ValueError('Clipboard checksum mismatch')
                cache.seek(0)
                data = cache.read()
            body['text'] = '' if body['kind'] == 'image' else data.decode('utf-8')
            if body['kind'] == 'image':
                image = data
                body['imageSHA256'] = body['contentSHA256']
        elif path == '/v1/keyboard-clipboard/sync' and method == 'POST':
            body = self.body((MAX_CLIPBOARD_IMAGE + 2) // 3 * 4 + MAX_CLIPBOARD * 6 + 4096)
        with self.peer.lock:
            # Recheck authorization after a potentially long upload.
            client = self.peer.identity['clients'].get(owner, {})
            if not client.get('keyboardClipboard', False):
                return self.reply(403, {'error': 'Clipboard sharing disabled'})
            previous = self.peer.clipboard_enabled
            self.peer.clipboard_enabled = os.name == 'nt'
            try:
                if body is not None:
                    reply = self.peer.sync_clipboard(body, owner, image_payload=image)
                    if path.endswith('/sync-file'):
                        snapshot, _ = self.peer.keyboard_snapshot()
                        reply = {**snapshot, **({'conflict': True} if reply.get('conflict') else {})}
                    return self.reply(200, reply)
                if path == '/v1/keyboard-clipboard' and method == 'GET':
                    if self.headers.get('X-Clipboard-Version') == '3':
                        metadata, _ = self.peer.keyboard_snapshot()
                        return self.reply(200, metadata)
                    return self.reply(200, self.peer.read_clipboard())
                if method == 'GET' and (path.startswith('/v1/keyboard-clipboard/content/') or path.startswith('/v1/keyboard-clipboard/image/')):
                    metadata, payload = self.peer.keyboard_snapshot()
                    if path.rsplit('/', 1)[-1] != metadata['eventId']:
                        return self.reply(409, {'error': 'Clipboard has changed'})
                    content_type = 'image/png' if metadata['kind'] == 'image' else 'text/plain; charset=utf-8'
                else:
                    return self.reply(404, {'error': 'Unknown keyboard clipboard route'})
            finally:
                self.peer.clipboard_enabled = previous
        self.send_response(200)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(payload)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        # Keep this immutable snapshot alive while allowing new OS clipboard events.
        view = memoryview(payload)
        for offset in range(0, len(view), 1024 * 1024):
            self.wfile.write(view[offset:offset + 1024 * 1024])

    def route(self, method):
        path = urlparse(self.path).path
        plain = not isinstance(self.connection, ssl.SSLSocket)
        if plain and not re.fullmatch(r'/v1/(transfers|outgoing)/[a-fA-F0-9-]{36}/chunks/\d+', path):
            self.close_connection = True
            return self.reply(403, {'error': 'This endpoint requires HTTPS'})
        if path == '/v1/info' and method == 'GET':
            return self.reply(200, self.peer.info())
        if path == '/v1/pair' and method == 'POST':
            status, value = self.peer.pair(self.body(), self.client_address[0])
            return self.reply(status, value)
        if path == '/v1/pair/request' and method == 'POST':
            status, value = self.peer.request_pair(self.body(4096), self.client_address[0])
            return self.reply(status, value)
        if path.startswith('/v1/pair/result/') and method == 'POST':
            body = self.body(4096)
            status, value = self.peer.pair_result(path.rsplit('/', 1)[-1], str(body.get('secret', '')))
            return self.reply(status, value)
        auth = self.headers.get('Authorization', '')
        owner = self.peer.file_owner(auth, path, method) if plain else self.peer.owner(auth)
        if owner is None:
            self.close_connection = True
            return self.reply(401, {'error': 'Pairing required'})
        if path == '/v1/pair/self' and method == 'DELETE':
            self.peer.forget(owner)
            return self.reply(200, {'ok': True})
        if path == '/v1/file-transport' and method == 'POST':
            body = self.body(4096)
            kind, transfer_id = body.get('kind'), body.get('transferId')
            if kind not in ('transfers', 'outgoing') or not valid_id(transfer_id):
                return self.reply(400, {'error': 'Invalid transfer'})
            folder = self.peer.root / ('incoming' if kind == 'transfers' else 'outgoing') / transfer_id
            if not (folder / 'meta.json').exists(): return self.reply(404, {'error': 'Unknown transfer'})
            with self.peer.transfer_lock(transfer_id):
                meta = json.loads((folder / 'meta.json').read_text('utf-8'))
                if meta.get('deletedAt'): return self.reply(410, {'error': 'Transfer deleted'})
                if (kind == 'transfers' and meta['owner'] != owner) or (kind == 'outgoing' and
                        meta.get('recipients') is not None and owner not in meta['recipients']):
                    return self.reply(403, {'error': 'Different recipient'})
                return self.reply(200, self.peer.file_ticket(owner, kind, transfer_id))
        if path.startswith('/v1/clipboard/manual/'):
            service = self.peer.manual_clipboard
            route = path.removeprefix('/v1/clipboard/manual/')
            if route == 'commands' and method == 'GET':
                return self.reply(200, service.commands(owner))
            if route.startswith('image/') and method == 'GET':
                data = service.image(owner, route[6:])
                self.send_response(200)
                self.send_header('Content-Type', 'image/png'); self.send_header('Content-Length', str(len(data)))
                self.send_header('Cache-Control', 'no-store'); self.end_headers(); self.wfile.write(data)
                return
            if route.startswith('upload-image/') and method == 'POST':
                ident = route.removeprefix('upload-image/')
                from manual_clipboard import action_id
                action_id(ident)
                if self.headers.get('Transfer-Encoding'):
                    raise ValueError('Chunked request bodies are unsupported')
                length = int(self.headers.get('Content-Length', '0'))
                if not 24 <= length <= MAX_CLIPBOARD_IMAGE:
                    raise ValueError('剪贴板图片最多 128 MB')
                expected = service.sequence()
                image = self.rfile.read(length)
                if len(image) != length:
                    raise ValueError('Incomplete clipboard image')
                if hashlib.sha256(image).hexdigest() != self.headers.get('X-Image-SHA256'):
                    raise ValueError('图片校验失败')
                return self.reply(200, service.send(owner, {'id': ident,
                    'payload': {'kind': 'image', 'data': image}}, expected, encoded=False))
            handlers = {'send': service.send, 'read': service.snapshot,
                        'respond': service.respond, 'ack': service.acknowledge}
            if route in handlers and method == 'POST':
                expected = service.sequence() if route == 'send' else None
                body = self.body((MAX_CLIPBOARD_IMAGE + 2) // 3 * 4 + MAX_CLIPBOARD * 6 + 4096)
                result = service.send(owner, body, expected) if route == 'send' else handlers[route](owner, body)
                return self.reply(200, result)
            return self.reply(404, {'error': 'Unknown clipboard action'})
        if path.startswith('/v1/keyboard-clipboard'):
            return self.keyboard_route(method, path, owner)
        if path.startswith('/v1/clipboard') and self.peer.manual_clipboard_only:
            self.close_connection = True
            return self.reply(409, {'error': '剪贴板已改为手动接力，请将手机近传更新至 0.7.3'})
        if path == '/v1/clipboard/sync' and method == 'POST':
            return self.reply(200, self.peer.sync_clipboard(self.body((MAX_CLIPBOARD_IMAGE + 2) // 3 * 4 + 4096), owner))
        if path.startswith('/v1/clipboard/image/') and method == 'GET':
            with self.peer.lock:
                self.peer.read_clipboard()
                if path.rsplit('/', 1)[-1] != self.peer.clipboard['eventId'] or self.peer.clipboard_image is None:
                    return self.reply(409, {'error': 'Clipboard has changed'})
                data = self.peer.clipboard_image
            self.send_response(200)
            self.send_header('Content-Type', 'image/png'); self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'no-store'); self.end_headers(); self.wfile.write(data)
            return
        if path == '/v1/clipboard':
            with self.peer.lock:
                if method == 'GET':
                    return self.reply(200, self.peer.read_clipboard())
                if method == 'POST':
                    body = self.body(MAX_CLIPBOARD * 6 + 200)
                    text = body.get('text')
                    if not isinstance(text, str) or len(text.encode('utf-8')) > MAX_CLIPBOARD:
                        return self.reply(413, {'error': 'Clipboard is limited to 64 KiB text'})
                    return self.reply(200, self.peer.sync_clipboard({'text': text,
                        'updatedAt': max(int(time.time() * 1000), self.peer.clipboard.get('updatedAt', 0) + 1), 'eventId': str(uuid.uuid4())}, owner))
        if path == '/v1/transfers' and method == 'POST':
            manifest = validate_manifest(self.body())
            folder = self.peer.root / 'incoming' / manifest['id']
            with self.peer.transfer_lock(manifest['id']):
                folder.mkdir(exist_ok=True)
                if (folder / 'meta.json').exists():
                    meta = json.loads((folder / 'meta.json').read_text('utf-8'))
                    if meta['owner'] != owner or meta['manifest'] != manifest:
                        return self.reply(409, {'error': 'Transfer ID conflict'})
                    if meta.get('deletedAt'):
                        return self.reply(410, {'error': 'Transfer deleted; select the file again'})
                else:
                    meta = {'manifest': manifest, 'owner': owner, 'complete': False, 'createdAt': time.time(),
                            'receiveRoot': str(self.peer.received_root)}
                    atomic_json(folder / 'meta.json', meta)
                self.peer.commit_if_ready(folder, meta)
                return self.reply(200, self.peer.status(folder, meta))
        if path == '/v1/inbox' and method == 'GET':
            offers = []
            for item in (self.peer.root / 'outgoing').glob('*/meta.json'):
                meta = json.loads(item.read_text('utf-8'))
                if not meta.get('deletedAt') and owner not in meta.get('dismissed', []) and owner not in meta.get('acknowledged', []) and (meta.get('recipients') is None or owner in meta['recipients']):
                    offers.append(meta['manifest'])
            return self.reply(200, {'files': offers})
        preview = re.fullmatch(r'/v1/outgoing/([a-fA-F0-9-]{36})/thumbnail', path)
        if preview and valid_id(preview[1]) and method == 'GET':
            folder = self.peer.root / 'outgoing' / preview[1]
            if not (folder / 'meta.json').exists(): return self.reply(404, {'error': 'Unknown transfer'})
            meta = json.loads((folder / 'meta.json').read_text('utf-8'))
            if meta.get('deletedAt'): return self.reply(410, {'error': 'Transfer deleted'})
            if meta.get('recipients') is not None and owner not in meta['recipients']:
                return self.reply(403, {'error': 'Different recipient'})
            if not (folder / 'thumbnail.jpg').exists(): return self.reply(404, {'error': 'No preview'})
            data = (folder / 'thumbnail.jpg').read_bytes()
            self.send_response(200); self.send_header('Content-Type', 'image/jpeg')
            self.send_header('Content-Length', str(len(data))); self.send_header('Cache-Control', 'private, max-age=3600')
            self.end_headers(); self.wfile.write(data); return
        match = re.fullmatch(r'/v1/(transfers|outgoing)/([a-fA-F0-9-]{36})(?:/(chunks)/(\d+)|/(ack))?', path)
        if not match or not valid_id(match[2]):
            self.close_connection = True
            return self.reply(404, {'error': 'Unknown route'})
        kind, transfer_id, _, index, ack = match.groups()
        folder = self.peer.root / ('incoming' if kind == 'transfers' else 'outgoing') / transfer_id
        if not (folder / 'meta.json').exists():
            return self.reply(404, {'error': 'Unknown transfer'})
        meta = json.loads((folder / 'meta.json').read_text('utf-8'))
        if kind == 'transfers' and meta['owner'] != owner:
            return self.reply(403, {'error': 'Different owner'})
        if kind == 'outgoing' and meta.get('recipients') is not None and owner not in meta['recipients']:
            return self.reply(403, {'error': 'Different recipient'})
        if meta.get('deletedAt'):
            self.close_connection = True
            return self.reply(410, {'error': 'Transfer deleted'})
        manifest = meta['manifest']
        if index is None:
            if not ack and method == 'DELETE':
                if kind == 'transfers':
                    self.peer.delete_record('incoming', transfer_id)
                else:
                    with self.peer.transfer_lock(transfer_id):
                        meta = json.loads((folder / 'meta.json').read_text('utf-8'))
                        meta['dismissed'] = list(set(meta.get('dismissed', []) + [owner]))
                        atomic_json(folder / 'meta.json', meta)
                return self.reply(200, {'ok': True})
            if kind == 'outgoing' and ack and method == 'POST':
                self.body()
                with self.peer.transfer_lock(transfer_id):
                    meta = json.loads((folder / 'meta.json').read_text('utf-8'))
                    if meta.get('deletedAt'): return self.reply(410, {'error': 'Transfer deleted'})
                    meta['acknowledged'] = list(set(meta.get('acknowledged', []) + [owner]))
                    meta['finishedAt'] = time.time()
                    atomic_json(folder / 'meta.json', meta)
                return self.reply(200, {'ok': True})
            if method == 'GET' and not ack:
                return self.reply(200, self.peer.status(folder, meta) if kind == 'transfers' else manifest)
            return self.reply(405, {'error': 'Method not allowed'})
        index = int(index)
        if index >= len(manifest['chunks']):
            return self.reply(416, {'error': 'Chunk out of range'})
        size = min(manifest['chunkSize'], manifest['size'] - index * manifest['chunkSize'])
        if kind == 'outgoing' and method == 'GET':
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Length', str(size))
            self.end_headers()
            progress_key = ('outgoing', transfer_id, owner, index)
            try:
                with (folder / 'payload').open('rb') as source:
                    source.seek(index * manifest['chunkSize'])
                    remaining = size
                    while remaining:
                        if plain and hasattr(os, 'sendfile'):
                            sent = self.connection.sendfile(source, offset=index * manifest['chunkSize'] + size - remaining,
                                                            count=min(1024 * 1024, remaining))
                            if not sent: break
                        else:
                            # Windows socket.sendfile() falls back to 8 KiB
                            # writes; use large streaming writes on this host.
                            data = source.read(min(1024 * 1024, remaining))
                            if not data: break
                            self.wfile.write(data); sent = len(data)
                        remaining -= sent
                        with self.peer.lock: self.peer.wire_progress[progress_key] = size - remaining
                if remaining == 0:
                    with self.peer.lock:
                        self.peer.served_chunks.setdefault((transfer_id, owner), set()).add(index)
            finally:
                with self.peer.lock: self.peer.wire_progress.pop(progress_key, None)
            with self.peer.transfer_lock(transfer_id):
                latest = json.loads((folder / 'meta.json').read_text('utf-8'))
                if latest.get('deletedAt'): self.peer.cleanup_deleted(folder)
            return
        if kind == 'transfers' and method == 'PUT':
            if self.headers.get('Transfer-Encoding') or int(self.headers.get('Content-Length', '-1')) != size:
                self.close_connection = True
                return self.reply(400, {'error': 'Wrong chunk length'})
            temp = folder / f'{index}.{uuid.uuid4().hex}.tmp'
            progress_key = ('incoming', transfer_id, owner, index)
            digest = hashlib.sha256()
            try:
                with temp.open('wb') as output:
                    remaining = size
                    while remaining:
                        data = self.rfile.read(min(1024 * 1024, remaining))
                        if not data:
                            raise ValueError('Interrupted chunk')
                        output.write(data)
                        digest.update(data)
                        remaining -= len(data)
                        with self.peer.lock: self.peer.wire_progress[progress_key] = size - remaining
                    output.flush()
                    os.fsync(output.fileno())
                if digest.hexdigest() != manifest['chunks'][index]:
                    return self.reply(422, {'error': 'Chunk checksum mismatch'})
                with self.peer.transfer_lock(transfer_id):
                    meta = json.loads((folder / 'meta.json').read_text('utf-8'))
                    if meta.get('deletedAt'): return self.reply(410, {'error': 'Transfer deleted'})
                    # A device removed while the request was in flight loses
                    # permission before its block can become a checkpoint.
                    current_owner = self.peer.file_owner(auth, path, method) if plain else self.peer.owner(auth)
                    if current_owner != owner:
                        return self.reply(401, {'error': 'Pairing required'})
                    os.replace(temp, folder / f'{index}.part')
                    self.peer.commit_if_ready(folder, meta)
                    complete = bool(meta.get('complete'))
                return self.reply(200, {'index': index, 'complete': complete})
            finally:
                with self.peer.lock: self.peer.wire_progress.pop(progress_key, None)
                temp.unlink(missing_ok=True)
        return self.reply(405, {'error': 'Method not allowed'})


class TransferHTTPServer(ThreadingHTTPServer):
    # Windows SO_REUSEADDR permits two active servers on the same address,
    # which could route a pinned HTTPS request to the wrong running instance.
    allow_reuse_address = os.name != 'nt'
    request_queue_size = 128

    def process_request_thread(self, request, client_address):
        # TLS negotiation belongs to each connection's worker. Performing it
        # in accept() stalls every new transfer behind one slow TLS client.
        try:
            request.settimeout(45)
            # Share one port/firewall rule. Only file-chunk requests accept
            # plaintext; pairing, clipboard and task control remain HTTPS.
            first = request.recv(1, socket.MSG_PEEK)
            if not first: request.close(); return
            connection = self.tls_context.wrap_socket(request, server_side=True) if first == b'\x16' else request
        except (OSError, ssl.SSLError):
            request.close()
            return
        super().process_request_thread(connection, client_address)

    def server_bind(self):
        if os.name == 'nt':
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        super().server_bind()


def make_server(peer, host='0.0.0.0', port=53319):
    server = TransferHTTPServer((host, port), Handler)
    server.daemon_threads = True
    server.peer = peer
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(peer.cert_path, peer.key_path)
    server.tls_context = context
    return server


def advertise(peer, port):
    try:
        from discovery import LANDiscovery
        discovery = LANDiscovery(peer, port)
        discovery.start()
        return discovery
    except (ImportError, OSError):
        print('自动发现不可用；请在 iPhone 中手动填写电脑地址。')
        return None


def main():
    parser = argparse.ArgumentParser(description='近传 Windows 联调服务；与 iPhone 使用同一局域网')
    parser.add_argument('--data', default='peer-data')
    parser.add_argument('--name', default=socket.gethostname())
    parser.add_argument('--port', type=int, default=53319)
    parser.add_argument('--offer', action='append', default=[], help='发送给手机的文件，可以重复指定')
    parser.add_argument('--clipboard', action='store_true', help='启用 Windows 文本剪贴板读写')
    args = parser.parse_args()
    peer = Peer(args.data, args.name, args.clipboard)
    for path in args.offer:
        print('已待发送：' + peer.offer(path)['name'])
    server = make_server(peer, port=args.port)
    advertisement = advertise(peer, server.server_port)
    print(f'近传已就绪 · HTTPS 端口 {server.server_port}')
    print(f'地址：https://{socket.gethostbyname(socket.gethostname())}:{server.server_port}')
    print(f'配对码（5 分钟）：{peer.code}')
    print(f'证书 SHA-256：{peer.fingerprint}')
    print(f'接收文件：{(peer.root / "Received").resolve()}')
    print('按回车刷新配对码；Ctrl+C 退出。')
    def codes():
        while True:
            try:
                input()
            except EOFError:
                return
            with peer.lock:
                peer.rotate_code()
                print(f'配对码（5 分钟）：{peer.code}', flush=True)
    threading.Thread(target=codes, daemon=True).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if advertisement:
            advertisement.close()


if __name__ == '__main__':
    main()
