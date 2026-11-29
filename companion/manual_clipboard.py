"""Explicit clipboard actions. Polling never inspects the system clipboard."""
from __future__ import annotations

import base64
from collections import OrderedDict
import hashlib
import json
import time
import uuid

MAX_IMAGE = 128 * 1024 * 1024
TTL = 180


def action_id(value):
    try:
        if not isinstance(value, str) or str(uuid.UUID(value)) != value.lower(): raise ValueError()
    except (ValueError, AttributeError):
        raise ValueError('剪贴板操作编号无效')
    return value.lower()


def payload(value, encoded=False):
    if isinstance(value, str):
        if len(value.encode('utf-8')) > 65536: raise ValueError('剪贴板文本最多 64 KB')
        return {'kind': 'text', 'text': value}
    if not isinstance(value, dict): raise ValueError('请先复制文字或图片，并允许剪贴板访问')
    if value.get('kind') == 'text':
        if not isinstance(value.get('text'), str): raise ValueError('剪贴板文本无效')
        return payload(value['text'])
    if value.get('kind') != 'image': raise ValueError('剪贴板仅支持文字和图片')
    data = value.get('imageData') if encoded else value.get('data')
    if encoded:
        if not isinstance(data, str) or len(data) > (MAX_IMAGE + 2) // 3 * 4: raise ValueError('剪贴板图片最多 128 MB')
        try: data = base64.b64decode(data, validate=True)
        except ValueError: raise ValueError('图片编码无效')
    from clipboard_images import validate_png
    validate_png(data)
    digest = hashlib.sha256(data).hexdigest()
    if encoded and value.get('imageSHA256') != digest: raise ValueError('图片校验失败')
    return {'kind': 'image', 'data': data, 'imageSHA256': digest, 'imageBytes': len(data)}


def metadata(value):
    return {key: item for key, item in value.items() if key != 'data'}


class ManualClipboard:
    def __init__(self, peer, read=None, write=None, sequence=None, clock=time.time):
        from neartransfer import windows_clipboard, clipboard_sequence
        self.peer, self.lock, self.clock = peer, peer.lock, clock
        self.read = read or (lambda seq: windows_clipboard(expected_sequence=seq))
        self.write = write or (lambda value, seq: windows_clipboard(value, expected_sequence=seq, with_sequence=True))
        self.sequence = sequence or clipboard_sequence
        self.entries = OrderedDict()
        self.receipt_path = peer.root / 'manual-clipboard-receipts.json'
        try:
            self.receipts = OrderedDict(json.loads(self.receipt_path.read_text('utf-8')))
        except (OSError, ValueError): self.receipts = OrderedDict()

    def _key(self, owner, ident):
        if owner not in self.peer.identity['clients']: raise ValueError('设备已解除配对')
        return owner + ':' + action_id(ident)

    def _notice(self, owner, status, message, ident):
        self.peer.clipboard_notices.append({'eventId': ident, 'status': status, 'message': message,
            'device': self.peer.identity['clients'].get(owner, {}).get('name', '手机')})

    def _finish(self, key, entry, ok, error=''):
        from neartransfer import atomic_json
        result = {'id': entry['id'], 'ok': ok, 'error': error}
        self.receipts[key] = {'result': result, 'type': entry['type'], 'at': self.clock()}
        self.entries.pop(key, None)  # Release frozen pictures immediately after acknowledgement.
        cutoff = self.clock() - 86400
        self.receipts = OrderedDict((k, v) for k, v in self.receipts.items() if v['at'] > cutoff)
        while len(self.receipts) > 4096: self.receipts.popitem(last=False)
        atomic_json(self.receipt_path, list(self.receipts.items()))
        status = ('received' if entry['type'] in ('send', 'request') else 'sent') if ok else 'failed'
        message = ('接收成功，可以直接粘贴。' if status == 'received' else '发送成功，对方已接收。') if ok else error
        self._notice(entry['owner'], status, message, entry['id'])
        return result

    def _prune(self):
        for key, entry in list(self.entries.items()):
            if self.clock() - entry['at'] > TTL:
                self._finish(key, entry, False, '剪贴板操作超时，请打开手机近传后重试')
            elif entry['owner'] not in self.peer.identity['clients']:
                self.entries.pop(key, None)

    def _existing(self, key, kind):
        value = self.receipts.get(key) or self.entries.get(key)
        if value and value['type'] != kind: raise ValueError('操作编号已被使用')
        return value

    def _add(self, owner, ident, kind, value=None, expected=None):
        key = self._key(owner, ident)
        if len(self.entries) >= 128 or sum(len(e.get('payload', {}).get('data', b'')) for e in self.entries.values()) + len((value or {}).get('data', b'')) > 256 * 1024 * 1024:
            raise ValueError('剪贴板传输繁忙，请稍后重试')
        entry = {'id': action_id(ident), 'owner': owner, 'type': kind, 'at': self.clock(), 'expected': expected}
        if value is not None: entry['payload'] = value
        self.entries[key] = entry
        return key, entry

    def _capture(self):
        seq = self.sequence()
        value = payload(self.read(seq))
        if seq != self.sequence(): raise ValueError('本机剪贴板刚刚变化，请重试')
        return value

    def _apply(self, value, expected):
        native = {'kind': 'image', 'data': value['data']} if value['kind'] == 'image' else value['text']
        if self.write(native, expected) is None:
            raise ValueError('本机剪贴板已变化或暂不可访问，请重新点击获取')

    def begin(self, owner, send):
        with self.lock:
            self._prune()
            self._key(owner, str(uuid.uuid4()))
            if any(e['owner'] == owner and e['type'] in ('deliver', 'request') for e in self.entries.values()):
                raise ValueError('正在等待手机处理上一项操作，请在手机打开近传')
            ident = str(uuid.uuid4())
            self._add(owner, ident, 'deliver' if send else 'request', self._capture() if send else None,
                      None if send else self.sequence())
            return ident

    def commands(self, owner):
        with self.lock:
            self._prune()
            return {'commands': [dict(id=e['id'], type=e['type'],
                **({'payload': metadata(e['payload'])} if 'payload' in e else {}))
                for e in self.entries.values() if e['owner'] == owner and e['type'] in ('deliver', 'request')]}

    def send(self, owner, body, expected=None, encoded=True):
        with self.lock:
            self._prune(); key = self._key(owner, body.get('id'))
            old = self._existing(key, 'send')
            if old and 'result' in old: return old['result']
            if expected is None: expected = self.sequence()
            value = payload(body.get('payload'), encoded=encoded)
            key, entry = self._add(owner, body['id'], 'send')
            try: self._apply(value, expected)
            except ValueError as error: return self._finish(key, entry, False, str(error))
            return self._finish(key, entry, True)

    def snapshot(self, owner, body):
        with self.lock:
            self._prune(); key = self._key(owner, body.get('id'))
            old = self._existing(key, 'read')
            if old and 'result' in old: raise ValueError('此操作已结束，请重新获取')
            if old is None: _, old = self._add(owner, body['id'], 'read', self._capture())
            return {'id': old['id'], 'type': 'read', 'payload': metadata(old['payload'])}

    def image(self, owner, ident):
        with self.lock:
            self._prune(); entry = self.entries.get(self._key(owner, ident))
            if not entry or entry.get('payload', {}).get('kind') != 'image': raise ValueError('图片已过期，请重新发送')
            return entry['payload']['data']

    def respond(self, owner, body):
        with self.lock:
            self._prune(); key = self._key(owner, body.get('id'))
            old = self._existing(key, 'request')
            if old and 'result' in old: return old['result']
            if old is None: raise ValueError('请求已过期，请重新获取')
            if body.get('ok') is False: return self._finish(key, old, False, '手机无法读取剪贴板，请复制文字或图片并允许粘贴')
            value = payload(body.get('payload'), encoded=True)
            try: self._apply(value, old['expected'])
            except ValueError as error: return self._finish(key, old, False, str(error))
            return self._finish(key, old, True)

    def acknowledge(self, owner, body):
        with self.lock:
            self._prune(); key = self._key(owner, body.get('id'))
            if key in self.receipts: return self.receipts[key]['result']
            entry = self.entries.get(key)
            if entry is None or entry['type'] not in ('read', 'deliver'): raise ValueError('请求已过期，请重新发送')
            if type(body.get('ok')) is not bool: raise ValueError('接收状态无效')
            return self._finish(key, entry, body['ok'], '' if body['ok'] else '手机未接收：剪贴板已变化或内容不可用，请重试')

    def pending(self):
        with self.lock:
            self._prune()
            return list({e['owner'] for e in self.entries.values() if e['type'] in ('deliver', 'request')})
