"""Bounded PNG clipboard interchange, with DIB fallback for Windows apps."""
import struct

MAX_IMAGE = 128 * 1024 * 1024
MAX_PIXELS = 100_000_000


def validate_png(data):
    if not isinstance(data, bytes) or not 24 <= len(data) <= MAX_IMAGE or data[:8] != b'\x89PNG\r\n\x1a\n':
        raise ValueError('Clipboard image must be a PNG of at most 128 MiB')
    width, height = struct.unpack('>II', data[16:24])
    if not width or not height or width * height > MAX_PIXELS:
        raise ValueError('Clipboard image exceeds 100 megapixels')
    from PySide6.QtGui import QImage
    image = QImage.fromData(data, 'PNG')
    if image.isNull() or image.width() != width or image.height() != height:
        raise ValueError('Invalid clipboard PNG')
    return data


def encoded(image, format):
    from PySide6.QtCore import QBuffer, QIODevice
    buffer = QBuffer(); buffer.open(QIODevice.OpenModeFlag.WriteOnly)
    if not image.save(buffer, format): raise ValueError('Cannot encode clipboard image')
    return bytes(buffer.data())


def dib_to_png(data):
    if len(data) < 40: raise ValueError('Invalid clipboard bitmap')
    header, width, height = struct.unpack_from('<Iii', data)
    bits, compression, colors = struct.unpack_from('<H', data, 14)[0], struct.unpack_from('<I', data, 16)[0], struct.unpack_from('<I', data, 32)[0]
    if header not in (40, 108, 124) or width <= 0 or height == 0 or width * abs(height) > MAX_PIXELS:
        raise ValueError('Clipboard bitmap dimensions are unsupported')
    palette = colors if colors else (1 << bits if bits <= 8 else 0)
    offset = header + palette * 4 + (12 if header == 40 and compression == 3 else 16 if header == 40 and compression == 6 else 0)
    if offset > len(data): raise ValueError('Invalid clipboard bitmap palette')
    from PySide6.QtGui import QImage
    bitmap = b'BM' + struct.pack('<IHHI', len(data) + 14, 0, 0, offset + 14) + data
    image = QImage.fromData(bitmap, 'BMP')
    if image.isNull(): raise ValueError('Cannot decode clipboard bitmap')
    return validate_png(encoded(image, 'PNG'))


def png_to_dib(data):
    from PySide6.QtGui import QImage
    image = QImage.fromData(data, 'PNG').convertToFormat(QImage.Format.Format_RGB32)
    return encoded(image, 'BMP')[14:]
