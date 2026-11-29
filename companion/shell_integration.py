"""Per-user Explorer verb and bounded single-instance messages."""
import json
import os
from pathlib import Path

VERB = r'Software\Classes\*\shell\NearTransfer'


def install(executable):
    if os.name != 'nt': return
    import winreg
    executable = str(Path(executable).resolve())
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, VERB) as key:
        winreg.SetValueEx(key, '', 0, winreg.REG_SZ, '用近传发送')
        winreg.SetValueEx(key, 'Icon', 0, winreg.REG_SZ, executable)
        winreg.SetValueEx(key, 'MultiSelectModel', 0, winreg.REG_SZ, 'Document')
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, VERB + r'\command') as key:
        winreg.SetValueEx(key, '', 0, winreg.REG_SZ, f'"{executable}" --send "%1"')


def remove():
    if os.name != 'nt': return
    import winreg
    for path in (VERB + r'\command', VERB):
        try: winreg.DeleteKey(winreg.HKEY_CURRENT_USER, path)
        except FileNotFoundError: pass


def is_installed():
    if os.name != 'nt': return False
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, VERB): return True
    except FileNotFoundError: return False


def encode_message(paths):
    return json.dumps({'files': [str(Path(p).resolve()) for p in paths]}, ensure_ascii=False).encode('utf-8') + b'\n'


def decode_message(data):
    if len(data) > 1024 * 1024: raise ValueError('Too many files')
    value = json.loads(data)
    if not isinstance(value, dict): raise ValueError('Invalid message')
    paths = value.get('files', [])
    if not isinstance(paths, list) or len(paths) > 500 or any(not isinstance(p, str) for p in paths): raise ValueError('Invalid files')
    return [str(Path(p).resolve(strict=True)) for p in paths if Path(p).is_file()]
