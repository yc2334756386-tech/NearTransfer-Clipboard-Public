"""Small local previews. Windows Shell supplies image/video codecs when available."""
from pathlib import Path
import ctypes
import os
import uuid
from PySide6.QtCore import QSize, Qt
from PySide6.QtGui import QImage, QImageReader


class _GUID(ctypes.Structure):
    # ctypes caches function signatures across threads. Every call must use the
    # same GUID class when several Shell previews are requested concurrently.
    _fields_ = [('raw', ctypes.c_ubyte * 16)]


def shell_thumbnail(path, edge=320):
    if os.name != 'nt': return QImage()
    from ctypes import wintypes
    class SIZE(ctypes.Structure): _fields_ = [('cx', ctypes.c_long), ('cy', ctypes.c_long)]
    class BITMAP(ctypes.Structure):
        _fields_ = [('type', ctypes.c_long), ('width', ctypes.c_long), ('height', ctypes.c_long),
                    ('widthBytes', ctypes.c_long), ('planes', ctypes.c_ushort), ('bitsPixel', ctypes.c_ushort), ('bits', ctypes.c_void_p)]
    class HEADER(ctypes.Structure):
        _fields_ = [('size', ctypes.c_uint32), ('width', ctypes.c_long), ('height', ctypes.c_long),
                    ('planes', ctypes.c_ushort), ('bitCount', ctypes.c_ushort), ('compression', ctypes.c_uint32),
                    ('sizeImage', ctypes.c_uint32), ('x', ctypes.c_long), ('y', ctypes.c_long), ('used', ctypes.c_uint32), ('important', ctypes.c_uint32)]
    ole, shell, gdi = ctypes.windll.ole32, ctypes.windll.shell32, ctypes.windll.gdi32
    ole.CoInitializeEx.argtypes = [ctypes.c_void_p, ctypes.c_uint]
    initialized = ole.CoInitializeEx(None, 2) in (0, 1)
    factory, bitmap = ctypes.c_void_p(), wintypes.HBITMAP()
    try:
        iid = _GUID((ctypes.c_ubyte * 16).from_buffer_copy(uuid.UUID('bcc18b79-ba16-442f-80c4-8a59c30c463b').bytes_le))
        shell.SHCreateItemFromParsingName.argtypes = [wintypes.LPCWSTR, ctypes.c_void_p, ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)]
        if shell.SHCreateItemFromParsingName(str(Path(path).resolve()), None, ctypes.byref(iid), ctypes.byref(factory)) != 0: return QImage()
        table = ctypes.cast(factory, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
        get_image = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p, SIZE, ctypes.c_uint, ctypes.POINTER(wintypes.HBITMAP))(table[3])
        if get_image(factory, SIZE(edge, edge), 0x8 | 0x1, ctypes.byref(bitmap)) != 0: return QImage()
        details = BITMAP()
        gdi.GetObjectW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
        gdi.GetObjectW(bitmap, ctypes.sizeof(details), ctypes.byref(details))
        if not 0 < details.width <= 2048 or not 0 < details.height <= 2048: return QImage()
        header = HEADER(ctypes.sizeof(HEADER), details.width, -details.height, 1, 32, 0, 0, 0, 0, 0, 0)
        data = ctypes.create_string_buffer(details.width * details.height * 4)
        gdi.CreateCompatibleDC.restype = ctypes.c_void_p
        dc = gdi.CreateCompatibleDC(None)
        gdi.GetDIBits.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint, ctypes.c_uint, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint]
        gdi.DeleteDC.argtypes = [ctypes.c_void_p]
        try:
            if not gdi.GetDIBits(dc, bitmap, 0, details.height, data, ctypes.byref(header), 0): return QImage()
            return QImage(data.raw, details.width, details.height, QImage.Format.Format_RGB32).copy()
        finally: gdi.DeleteDC(dc)
    except (OSError, ValueError): return QImage()
    finally:
        if bitmap:
            gdi.DeleteObject.argtypes = [ctypes.c_void_p]; gdi.DeleteObject(bitmap)
        if factory:
            table = ctypes.cast(factory, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
            ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)(table[2])(factory)
        if initialized: ole.CoUninitialize()


def create_thumbnail(source, destination):
    destination = Path(destination)
    if destination.exists(): return destination
    reader = QImageReader(str(source)); reader.setAutoTransform(True)
    if reader.canRead():
        size = reader.size(); size.scale(QSize(400, 400), Qt.AspectRatioMode.KeepAspectRatio)
        reader.setScaledSize(size); image = reader.read()
    else: image = shell_thumbnail(source)
    if image.isNull(): return None
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_suffix('.tmp.jpg')
    if image.save(str(temporary), 'JPG', 80): temporary.replace(destination); return destination
    return None
