"""Timestamp native clipboard messages without reading their contents."""
import ctypes
import os
import time


def watch(stop, observe, refresh, ready=None):
    """Return False when a native listener is unavailable; callers can poll."""
    if os.name != 'nt': return False
    from ctypes import wintypes
    user, kernel = ctypes.windll.user32, ctypes.windll.kernel32
    user.CreateWindowExW.argtypes = [wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
        ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, ctypes.c_void_p]
    user.CreateWindowExW.restype = wintypes.HWND
    user.AddClipboardFormatListener.argtypes = [wintypes.HWND]
    user.RemoveClipboardFormatListener.argtypes = [wintypes.HWND]
    user.DestroyWindow.argtypes = [wintypes.HWND]
    user.PeekMessageW.argtypes = [ctypes.POINTER(wintypes.MSG), wintypes.HWND, wintypes.UINT, wintypes.UINT, wintypes.UINT]
    user.DispatchMessageW.argtypes = [ctypes.POINTER(wintypes.MSG)]
    user.DispatchMessageW.restype = wintypes.LPARAM
    user.MsgWaitForMultipleObjects.argtypes = [wintypes.DWORD, ctypes.c_void_p, wintypes.BOOL, wintypes.DWORD, wintypes.DWORD]
    kernel.GetTickCount64.restype = ctypes.c_ulonglong
    window = user.CreateWindowExW(0, 'STATIC', 'NearTransfer Clipboard Events', 0, 0, 0, 0, 0,
        ctypes.c_void_p(-3), None, None, None)
    if not window: return False
    registered = False
    try:
        registered = bool(user.AddClipboardFormatListener(window))
        if not registered: return False
        if ready: ready.set()
        message = wintypes.MSG()
        while not stop.is_set():
            # Message arrival wakes this wait immediately; 200 ms is only a
            # shutdown / busy-clipboard retry bound, not copy polling latency.
            user.MsgWaitForMultipleObjects(0, None, False, 200, 0x04FF)
            posted = None
            while user.PeekMessageW(ctypes.byref(message), window, 0, 0, 1):
                if message.message == 0x031D: posted = message.time  # WM_CLIPBOARDUPDATE
                user.DispatchMessageW(ctypes.byref(message))
            if posted is not None:
                age = ((int(kernel.GetTickCount64()) & 0xFFFFFFFF) - posted) & 0xFFFFFFFF
                if age < 24 * 60 * 60 * 1000:
                    observe(int(user.GetClipboardSequenceNumber()), int(time.time() * 1000) - age)
            refresh()
        return True
    finally:
        if registered: user.RemoveClipboardFormatListener(window)
        user.DestroyWindow(window)
