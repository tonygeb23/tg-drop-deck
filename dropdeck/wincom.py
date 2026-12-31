"""Speaking COM to Windows' audio through ctypes: the few pieces two modules
share, proccapture (one program's sound) and fastaudio (the quick ways into a
card). There is no type library for any of it, so methods are reached by
their place in the interface. See `_call`.
"""
from __future__ import annotations

import ctypes
import ctypes.wintypes as wintypes

ole32 = ctypes.WinDLL("ole32.dll")
kernel32 = ctypes.WinDLL("kernel32.dll")

LPVOID = ctypes.c_void_p
HRESULT = ctypes.c_long


class GUID(ctypes.Structure):
    _fields_ = [("Data1", ctypes.c_ulong), ("Data2", ctypes.c_ushort),
                ("Data3", ctypes.c_ushort), ("Data4", ctypes.c_ubyte * 8)]

    def __init__(self, text=None):
        super().__init__()
        if text:
            ole32.CLSIDFromString(ctypes.c_wchar_p(text), ctypes.byref(self))


class WAVEFORMATEX(ctypes.Structure):
    _fields_ = [("wFormatTag", wintypes.WORD), ("nChannels", wintypes.WORD),
                ("nSamplesPerSec", wintypes.DWORD),
                ("nAvgBytesPerSec", wintypes.DWORD),
                ("nBlockAlign", wintypes.WORD),
                ("wBitsPerSample", wintypes.WORD), ("cbSize", wintypes.WORD)]


def _call(pointer, slot, restype, argtypes, *args):
    """Call one slot of a COM object's vtable, by index.

    There is no type library for any of this, so the methods are reached by
    their position. The numbers are in the interface definitions in
    audioclient.h and they never change: an interface that reordered its
    vtable would break every program that had ever used it.
    """
    vtable = ctypes.cast(pointer, ctypes.POINTER(LPVOID))[0]
    entry = ctypes.cast(vtable, ctypes.POINTER(LPVOID))[slot]
    return ctypes.WINFUNCTYPE(restype, LPVOID, *argtypes)(entry)(pointer, *args)


def _release(pointer):
    if pointer:
        try:
            _call(pointer, 2, ctypes.c_ulong, [])
        except Exception:
            pass
