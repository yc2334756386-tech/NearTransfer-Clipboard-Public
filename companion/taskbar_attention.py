"""Flash the Windows taskbar button for exactly five seconds after arrival."""
import ctypes
import os
from PySide6.QtCore import QObject, QTimer, Qt


def flash_window(handle, active):
    if os.name != 'nt': return
    from ctypes import wintypes
    class FLASHWINFO(ctypes.Structure):
        _fields_ = [('cbSize', wintypes.UINT), ('hwnd', wintypes.HWND),
                    ('dwFlags', wintypes.DWORD), ('uCount', wintypes.UINT), ('dwTimeout', wintypes.DWORD)]
    info = FLASHWINFO(ctypes.sizeof(FLASHWINFO), handle, 0x00000006 if active else 0, 0, 500)
    ctypes.windll.user32.FlashWindowEx.argtypes = [ctypes.POINTER(FLASHWINFO)]
    ctypes.windll.user32.FlashWindowEx(ctypes.byref(info))


class TaskbarAttention(QObject):
    def __init__(self, window):
        super().__init__(window); self.window = window
        self.timer = QTimer(self); self.timer.setSingleShot(True)
        self.timer.timeout.connect(self.stop)

    def start(self):
        # A tray-only window has no taskbar button. Add a minimized button
        # without bringing the application in front of the user's work.
        if not self.window.isVisible():
            self.window.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, True)
            self.window.showMinimized()
            self.window.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, False)
        flash_window(int(self.window.winId()), True)
        self.timer.start(5000)

    def stop(self):
        self.timer.stop(); flash_window(int(self.window.winId()), False)
