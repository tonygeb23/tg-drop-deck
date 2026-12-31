"""Windows audio without the waiting: small buffers, straight to the card.

Kevin Reeves, 31 December 2026: "are there steps I can take to lower the
latency on my machine so that I can try and hear what is going out on the air
a little bit snappier?"

PortAudio opens a card the ordinary shared way, which is two of Windows' ten
millisecond steps, about 22 ms, however little it is asked for. There are two
quicker ways in and it takes neither well:

* **Shared, with a small step** (``IAudioClient3``, Windows 10 and later). The
  card stays shared, so the screen reader and everything else carry on using
  it. How small the step may be is up to the card's DRIVER: Windows' own
  drivers for built in sound and class 2 USB interfaces usually allow under
  three milliseconds, and plenty of others allow ten and nothing else.
  `smallest_shared_step` asks.

* **All to itself** (exclusive mode). Three to five milliseconds on nearly any
  card, and nothing else on the computer can use that card while it is open.
  **The screen reader included**, so nothing here ever chooses it: see
  `speed.may_own`.

Both are the same shape: an event the card sets when it wants audio, a thread
that answers it in the Pro Audio class (priority.audio_thread), and one block
of the card's own size. The classes below answer to what this app uses of a
sounddevice stream (``start``, ``stop``, ``close``, ``active``, ``latency``,
and a callback with its signature), so a mixer does not care which it has.

COM is spoken by vtable slot through ctypes, for the reasons in
proccapture.py. Every COM object here is made, used and released on the
stream's own thread, in that thread's own apartment, so nothing depends on
what wx did to the window's.
"""
from __future__ import annotations

import ctypes
import ctypes.wintypes as wintypes
import threading
import time
from ctypes import POINTER, byref

import numpy as np

from . import priority
from .wincom import (GUID, HRESULT, LPVOID, WAVEFORMATEX, _call, _release,
                     kernel32, ole32)

CLSID_MMDeviceEnumerator = GUID("{BCDE0395-E52F-467C-8E3D-C4579291692E}")
IID_IMMDeviceEnumerator = GUID("{A95664D2-9614-4F35-A746-DE8DB63617E6}")
IID_IAudioClient = GUID("{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}")
IID_IAudioClient3 = GUID("{7ED4EE07-8E67-4CD4-8C1A-2B7A5987AD42}")
IID_IAudioRenderClient = GUID("{F294ACFC-3146-4483-A7BF-ADDCA7C260E2}")
IID_IAudioCaptureClient = GUID("{C8ADBD64-E71E-48A0-A4DE-185C395CD317}")

RENDER, CAPTURE = 0, 1
SHARED, EXCLUSIVE = "shared", "exclusive"

EVENTCALLBACK = 0x00040000
LOOPBACK = 0x00020000
BUFFER_SILENT = 0x2
BUFFER_GAP = 0x1
NOT_ALIGNED = 0x88890019
#: Another program already holds this card at a step of its own.
STEP_TAKEN = 0x88890028
DEVICE_ACTIVE = 1

#: What Windows' refusals mean, in words. Anything else is shown as its code.
REASONS = {
    0x8889000A: "another program is using that card on its own",
    0x8889000E: "Windows is set not to let programs have that card to "
                "themselves",
    0x88890008: "the card does not offer this rate or shape",
    0x88890004: "the card was unplugged or its settings changed",
    0x88890010: "Windows' audio service is not running",
    0x80070005: "Windows refused access to it",
    0x88890020: "the card does not offer a step that small",
}

kernel32.CreateEventW.restype = wintypes.HANDLE
kernel32.CreateEventW.argtypes = [LPVOID, wintypes.BOOL, wintypes.BOOL,
                                  wintypes.LPCWSTR]
kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
kernel32.WaitForSingleObject.restype = wintypes.DWORD
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]


class _PropertyKey(ctypes.Structure):
    _fields_ = [("fmtid", GUID), ("pid", wintypes.DWORD)]


class _PropText(ctypes.Structure):
    _fields_ = [("vt", wintypes.WORD), ("reserved", wintypes.WORD * 3),
                ("text", LPVOID), ("more", LPVOID)]


_NAME = _PropertyKey(GUID("{A45C254E-DF1C-4EFD-8020-67D146A850E0}"), 14)


class WAVEFORMATEXTENSIBLE(ctypes.Structure):
    _pack_ = 1
    _fields_ = [("wFormatTag", wintypes.WORD), ("nChannels", wintypes.WORD),
                ("nSamplesPerSec", wintypes.DWORD),
                ("nAvgBytesPerSec", wintypes.DWORD),
                ("nBlockAlign", wintypes.WORD),
                ("wBitsPerSample", wintypes.WORD), ("cbSize", wintypes.WORD),
                ("wValidBitsPerSample", wintypes.WORD),
                ("dwChannelMask", wintypes.DWORD), ("SubFormat", GUID)]


_PCM = GUID("{00000001-0000-0010-8000-00AA00389B71}")
_FLOAT = GUID("{00000003-0000-0010-8000-00AA00389B71}")

#: The shapes a card is offered in exclusive mode, best first: name, bits in
#: the container, bits that count, whether float.
SHAPES = (("float32", 32, 32, True), ("int32", 32, 32, False),
          ("int24in32", 32, 24, False), ("int24", 24, 24, False),
          ("int16", 16, 16, False))


#: The least kept in hand in shared mode, whatever the step. A thread woken by
#: Windows is late by a millisecond or two on a good day.
SPARE_SECONDS = 0.002


class FastAudioError(OSError):
    """A card would not open this way. ``str`` is fit to be read out."""


def _check(hr, doing):
    code = hr & 0xFFFFFFFF
    if code & 0x80000000:
        raise FastAudioError(REASONS.get(
            code, "Windows answered 0x%08X to %s" % (code, doing)))
    return code


def _wave(rate, channels, shape):
    name, bits, valid, is_float = shape
    align = channels * bits // 8
    return WAVEFORMATEXTENSIBLE(
        0xFFFE, channels, rate, rate * align, align, bits, 22, valid,
        {1: 0x4, 2: 0x3}.get(channels, (1 << channels) - 1),
        _FLOAT if is_float else _PCM)


class _Apartment:
    """COM for this thread, left as it was found. See cabletest._Apartment."""

    def __enter__(self):
        self.ours = (ole32.CoInitializeEx(None, 0) & 0xFFFFFFFF) in (0, 1)
        return self

    def __exit__(self, *_exc):
        if self.ours:
            ole32.CoUninitialize()


def _name_of(device):
    store = LPVOID()
    if _call(device, 4, HRESULT, [wintypes.DWORD, POINTER(LPVOID)],
             0, byref(store)):
        return ""
    try:
        value = _PropText()
        if _call(store, 5, HRESULT,
                 [POINTER(_PropertyKey), POINTER(_PropText)],
                 byref(_NAME), byref(value)):
            return ""
        text = (ctypes.wstring_at(value.text)
                if value.vt == 31 and value.text else "")
        ole32.PropVariantClear(byref(value))
        return text
    finally:
        _release(store)


def _open_endpoint(name, flow, nth=0):
    """The ``nth`` active endpoint of that name, as an IMMDevice. The caller
    releases it. Found by name because that is what PortAudio's list and the
    board file both hold."""
    enumerator = LPVOID()
    _check(ole32.CoCreateInstance(byref(CLSID_MMDeviceEnumerator), None, 23,
                                  byref(IID_IMMDeviceEnumerator),
                                  byref(enumerator)), "a list of the cards")
    collection = LPVOID()
    try:
        _check(_call(enumerator, 3, HRESULT,
                     [ctypes.c_int, wintypes.DWORD, POINTER(LPVOID)],
                     flow, DEVICE_ACTIVE, byref(collection)),
               "a list of the cards")
        count = ctypes.c_uint()
        _call(collection, 3, HRESULT, [POINTER(ctypes.c_uint)], byref(count))
        for index in range(count.value):
            device = LPVOID()
            if _call(collection, 4, HRESULT,
                     [ctypes.c_uint, POINTER(LPVOID)], index, byref(device)):
                continue
            if _name_of(device) == name:
                if nth == 0:
                    return device
                nth -= 1
            _release(device)
    finally:
        _release(collection)
        _release(enumerator)
    raise FastAudioError("the card is not there")


def _activate(device, iid):
    client = LPVOID()
    hr = _call(device, 3, HRESULT,
               [POINTER(GUID), wintypes.DWORD, LPVOID, POINTER(LPVOID)],
               byref(iid), 23, None, byref(client))
    _check(hr, "open the card")
    return client


def _mix_format(client):
    pointer = LPVOID()
    _check(_call(client, 8, HRESULT, [POINTER(LPVOID)], byref(pointer)),
           "say what it plays")
    return pointer


def _shared_steps(client, wave):
    """(usual, granularity, smallest, largest) in frames."""
    found = [ctypes.c_uint32() for _ in range(4)]
    _check(_call(client, 18, HRESULT,
                 [LPVOID] + [POINTER(ctypes.c_uint32)] * 4,
                 wave, *[byref(value) for value in found]),
           "say how small a step it takes")
    return tuple(value.value for value in found)


def smallest_shared_step(name, flow=RENDER, nth=0):
    """(smallest, usual, rate) for a shared card, or None. Never raises.

    ``smallest`` below ``usual`` is the good news: this driver can go quicker
    without taking the card from anybody.
    """
    device = client = wave = None
    with _Apartment():
        try:
            device = _open_endpoint(name, flow, nth)
            client = _activate(device, IID_IAudioClient3)
            wave = _mix_format(client)
            usual, _grain, least, _most = _shared_steps(client, wave)
            rate = ctypes.cast(wave, POINTER(WAVEFORMATEX))[0].nSamplesPerSec
            return least, usual, int(rate)
        except Exception:
            return None
        finally:
            if wave:
                ole32.CoTaskMemFree(wave)
            _release(client)
            _release(device)


ole32.CoTaskMemFree.argtypes = [LPVOID]
ole32.CoTaskMemFree.restype = None


class _FastStream:
    """What the two directions share: the thread, the event, the opening."""

    flow = RENDER

    def __init__(self, name, samplerate, callback, channels=2, mode=SHARED,
                 step=None, nth=0, loopback=False):
        self.name = name
        self.nth = int(nth)
        self.samplerate = int(samplerate)
        self.channels = int(channels)
        self.mode = mode
        #: Frames a step, as asked for. None is as small as the card goes in
        #: shared mode, and about three milliseconds in exclusive.
        self.wanted_step = step
        self.step = 0
        self.buffer = 0
        self.shape = "float32"
        self.error = None
        #: Times the card ran dry, or a recording side lost something.
        self.missed = 0
        #: Frames the card has asked for since the clock below was started,
        #: which is what `pace` divides. See prove().
        self._asked = 0
        self._since = None
        self._callback = callback
        self._loopback = bool(loopback)
        self._stop = threading.Event()
        self._thread = None
        self._running = False

    # ------------------------------------------------ the sounddevice shape --
    @property
    def active(self):
        return self._running

    @property
    def latency(self):
        """Seconds from the callback to the socket, less the card's own
        converters, which nobody but the card knows."""
        return self._waiting() / float(self.samplerate)

    def _waiting(self):
        return self.step

    def start(self):
        if self._running:
            return
        self._stop.clear()
        ready = threading.Event()
        self._thread = threading.Thread(target=self._run, args=(ready,),
                                        daemon=True, name="dropdeck-fast")
        self._thread.start()
        if not ready.wait(5.0):
            self._stop.set()
            raise FastAudioError("the card did not answer")
        if not self._running:
            raise FastAudioError(self.error or "the card would not start")

    def stop(self):
        self._stop.set()
        thread, self._thread = self._thread, None
        if thread is not None and thread is not threading.current_thread():
            thread.join(timeout=2.0)
        self._running = False

    abort = stop

    def close(self):
        self.stop()

    # -------------------------------------------------------------- opening --
    def _open_shared(self, device, client):
        wave = _mix_format(client)
        try:
            mix = ctypes.cast(wave, POINTER(WAVEFORMATEX))[0]
            if int(mix.nSamplesPerSec) != self.samplerate:
                raise FastAudioError("the card is running at %d"
                                     % mix.nSamplesPerSec)
            if mix.wBitsPerSample != 32:
                raise FastAudioError(REASONS[0x88890008])
            # Windows' own mix, every channel of it. Two of ours go in the
            # first two and the rest stay silent, because this way in will
            # not convert a stereo stream for a surround card.
            self._card_channels = int(mix.nChannels)
            usual, grain, least, most = _shared_steps(client, wave)
            step = least
            if self.wanted_step:
                step = max(least, min(most, int(self.wanted_step)))
                step = min(most, -(-step // grain) * grain)
            for _attempt in range(2):
                hr = _call(client, 20, HRESULT,
                           [wintypes.DWORD, ctypes.c_uint32, LPVOID, LPVOID],
                           EVENTCALLBACK, step, wave, None)
                if (hr & 0xFFFFFFFF) != STEP_TAKEN:
                    break
                # Everybody on a shared card goes at one step, and somebody
                # was here first. Theirs, then, whatever it is. The client is
                # spent by the refusal.
                now, step_now = LPVOID(), ctypes.c_uint32()
                _check(_call(client, 19, HRESULT,
                             [POINTER(LPVOID), POINTER(ctypes.c_uint32)],
                             byref(now), byref(step_now)),
                       "say what step it is on")
                ole32.CoTaskMemFree(now)
                step = step_now.value
                # Forgotten before it is let go of. If the next one will not
                # open, the tidying up must not let go of it twice.
                self._client = None
                _release(client)
                client = self._client = _activate(device, IID_IAudioClient3)
            _check(hr, "open with a small step")
            self.step = step
        finally:
            ole32.CoTaskMemFree(wave)
        return client

    def _open_loopback(self, client):
        wave = _mix_format(client)
        try:
            mix = ctypes.cast(wave, POINTER(WAVEFORMATEX))[0]
            self.samplerate = int(mix.nSamplesPerSec)
            self._card_channels = int(mix.nChannels)
            _check(_call(client, 3, HRESULT,
                         [ctypes.c_int, wintypes.DWORD, ctypes.c_longlong,
                          ctypes.c_longlong, LPVOID, LPVOID],
                         0, LOOPBACK | EVENTCALLBACK, 2_000_000, 0, wave,
                         None), "listen to the card")
        finally:
            ole32.CoTaskMemFree(wave)
        return client

    def _open_exclusive(self, device, client):
        """The first shape the card takes, at the smallest step near what was
        asked. A card may refuse a size and name the one it wants; the
        client is spent by the refusal, so it is made again."""
        ends = [ctypes.c_longlong(), ctypes.c_longlong()]
        _call(client, 9, HRESULT, [POINTER(ctypes.c_longlong)] * 2,
              byref(ends[0]), byref(ends[1]))
        frames = int(self.wanted_step or round(self.samplerate * 0.003))
        period = max(ends[1].value,
                     int(round(frames * 1e7 / self.samplerate)))
        refusal = REASONS[0x88890008]
        for shape in SHAPES:
            wave = _wave(self.samplerate, self.channels, shape)
            hr = _call(client, 7, HRESULT,
                       [ctypes.c_int, LPVOID, LPVOID], 1, byref(wave), None)
            if hr & 0xFFFFFFFF:
                if (hr & 0xFFFFFFFF) != 0x88890008:
                    refusal = REASONS.get(hr & 0xFFFFFFFF, refusal)
                continue
            for _attempt in range(2):
                hr = _call(client, 3, HRESULT,
                           [ctypes.c_int, wintypes.DWORD, ctypes.c_longlong,
                            ctypes.c_longlong, LPVOID, LPVOID],
                           1, EVENTCALLBACK, period, period, byref(wave),
                           None)
                if (hr & 0xFFFFFFFF) != NOT_ALIGNED:
                    break
                size = ctypes.c_uint32()
                _call(client, 4, HRESULT, [POINTER(ctypes.c_uint32)],
                      byref(size))
                period = int(1e7 * size.value / self.samplerate + 0.5)
                self._client = None
                _release(client)
                client = self._client = _activate(device, IID_IAudioClient)
            _check(hr, "have the card to itself")
            self.shape = shape[0]
            self._card_channels = self.channels
            return client
        raise FastAudioError(refusal)

    def _run(self, ready):
        device = service = event = None
        self._client = None
        boost = priority.audio_thread()
        started = False
        with _Apartment():
            try:
                flow = RENDER if self._loopback else self.flow
                device = _open_endpoint(self.name, flow, self.nth)
                if self._loopback:
                    self._client = _activate(device, IID_IAudioClient)
                    self._open_loopback(self._client)
                elif self.mode == EXCLUSIVE:
                    self._client = _activate(device, IID_IAudioClient)
                    self._client = self._open_exclusive(device, self._client)
                else:
                    self._client = _activate(device, IID_IAudioClient3)
                    self._open_shared(device, self._client)
                client = self._client
                size = ctypes.c_uint32()
                _check(_call(client, 4, HRESULT, [POINTER(ctypes.c_uint32)],
                             byref(size)), "say how big its buffer is")
                self.buffer = size.value
                if self.mode == EXCLUSIVE:
                    self.step = size.value
                elif self._loopback:
                    self.step = max(1, self.samplerate // 100)
                event = kernel32.CreateEventW(None, False, False, None)
                _check(_call(client, 13, HRESULT, [wintypes.HANDLE], event),
                       "say when it wants audio")
                service = LPVOID()
                iid = (IID_IAudioRenderClient if self.flow == RENDER
                       else IID_IAudioCaptureClient)
                _check(_call(client, 14, HRESULT,
                             [POINTER(GUID), POINTER(LPVOID)],
                             byref(iid), byref(service)), "take audio")
                self._ready(client, service)
                _check(_call(client, 10, HRESULT, []), "start")
                started = True
                self.error = None
                self._running = True
                ready.set()
                self._pump(client, service, event)
            except Exception as exc:
                self.error = str(exc)
            finally:
                self._running = False
                if started:
                    try:
                        _call(self._client, 11, HRESULT, [])
                    except Exception:
                        pass
                _release(service)
                _release(self._client)
                _release(device)
                self._client = None
                if event:
                    kernel32.CloseHandle(event)
                priority.release_audio_thread(boost)
                ready.set()

    def _ready(self, client, service):
        pass

    def _wait(self, event):
        """True when the card wants attention, False to go round again. A
        card that says nothing for two seconds has gone."""
        for _ in range(20):
            if self._stop.is_set():
                return False
            if kernel32.WaitForSingleObject(event, 100) == 0:
                return not self._stop.is_set()
        raise FastAudioError("the card stopped asking for audio")


class FastOutput(_FastStream):
    """Audio out. ``callback(outdata, frames, time_info, status)``."""

    flow = RENDER

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        #: Shared mode only: frames kept in hand beyond the one step the card
        #: is about to take. One step and nothing more is the quickest there
        #: is, and measured through a real cable it was clean on one run and
        #: broke up 74 times in ten seconds on the next: which it is depends
        #: on where in Windows' own cycle the stream happened to start. So it
        #: starts with a little in hand, and every time the card finds
        #: nothing waiting it keeps a quarter of a step more, up to one whole
        #: step, which is what PortAudio always keeps.
        self.spare = 0

    def _waiting(self):
        # Exclusive: the block being filled waits behind the one playing.
        # Shared: what is in hand, one step in our buffer and one in
        # Windows' own mixer.
        return self.step * 2 + self.spare

    def _ready(self, client, service):
        self._get = _method(service, 3, [ctypes.c_uint32, POINTER(LPVOID)])
        self._put = _method(service, 4, [ctypes.c_uint32, wintypes.DWORD])
        self._padding = _method(client, 6, [POINTER(ctypes.c_uint32)])
        self._bytes = (self._card_channels
                       * (2 if self.shape == "int16"
                          else 3 if self.shape == "int24" else 4))
        # Silence first, so the card has something while the first real
        # block is being made.
        if self.mode == EXCLUSIVE:
            first = self.buffer
        else:
            self._most_spare = max(0, min(self.step,
                                          self.buffer - self.step))
            self.spare = min(self._most_spare,
                             max(self.spare, self.step // 4,
                                 int(self.samplerate * SPARE_SECONDS)))
            first = self.step + self.spare
        where = LPVOID()
        if self._get(service, first, byref(where)) >= 0:
            self._put(service, first, BUFFER_SILENT)

    def _pump(self, client, service, event):
        where = LPVOID()
        padding = ctypes.c_uint32()
        exclusive = self.mode == EXCLUSIVE
        outdata = np.zeros((self.buffer, self.channels), dtype=np.float32)
        while not self._stop.is_set():
            if not self._wait(event):
                continue
            if exclusive:
                room = self.buffer
            else:
                _check(self._padding(client, byref(padding)), "play")
                # One step and what is in hand, and no further. The buffer
                # holds more, and filling it is where the other way's 22 ms
                # goes.
                if padding.value == 0 and self._since is not None:
                    self.missed += 1
                    self.spare = min(self._most_spare,
                                     self.spare + max(1, self.step // 4))
                room = self.step + self.spare - padding.value
                if room <= 0:
                    continue
                room = min(room, self.buffer - padding.value)
            now = time.perf_counter()
            if self._since is None:
                self._since, self._asked = now, 0
            else:
                self._asked += room
                self._last = now
            block = outdata[:room]
            block.fill(0.0)
            try:
                self._callback(block, room, None, None)
            except Exception as exc:
                self.error = str(exc)
                block.fill(0.0)
            _check(self._get(service, room, byref(where)), "play")
            data = self._shaped(block)
            ctypes.memmove(where, data.ctypes.data, room * self._bytes)
            _check(self._put(service, room, 0), "play")

    def pace(self):
        """How fast the card is really taking audio, against how fast it
        should be. 1.0 is right, and None is not known yet."""
        if self._since is None or self._asked < self.step * 4:
            return None
        spent = self._last - self._since
        return (self._asked / spent / self.samplerate) if spent > 0 else None

    def prove(self, seconds=0.35):
        """Is the card really playing at the size it agreed to. Raises.

        Measured 31 December 2026 on Tony's Realtek, to itself: it said yes
        to 256 frames, then asked for them every 512, so everything would
        have played at half speed with half of it missing, and Windows
        reported nothing wrong. A driver that agrees is not a driver that
        works, so nothing quick is trusted until it has been timed.
        """
        until = time.perf_counter() + seconds
        while time.perf_counter() < until and self._running:
            time.sleep(0.02)
        pace = self.pace()
        if not self._running:
            raise FastAudioError(self.error or "the card stopped")
        if pace is None or not 0.95 < pace < 1.05:
            raise FastAudioError("the card agreed to that and then did not "
                                 "keep up")
        return pace

    def _shaped(self, block):
        """The block as the card wants it. Contiguous, and never wrapping."""
        if self._card_channels != self.channels:
            wide = np.zeros((len(block), self._card_channels),
                            dtype=np.float32)
            wide[:, :min(self.channels, self._card_channels)] = \
                block[:, :self._card_channels]
            block = wide
        return to_card(block, self.shape)


class FastInput(_FastStream):
    """Audio in. ``callback(indata, frames, time_info, status)``.

    ``time_info`` is the card's own clock for the first frame, in seconds on
    the scale of ``time.perf_counter``, which the latency check needs and
    nothing else reads. With ``loopback`` it is what a playback card is
    playing, for the same check.
    """

    flow = CAPTURE

    def _ready(self, client, service):
        self._get = _method(service, 3, [
            POINTER(LPVOID), POINTER(ctypes.c_uint32),
            POINTER(wintypes.DWORD), POINTER(ctypes.c_uint64),
            POINTER(ctypes.c_uint64)])
        self._put = _method(service, 4, [ctypes.c_uint32])

    def _pump(self, client, service, event):
        where = LPVOID()
        frames = ctypes.c_uint32()
        flags = wintypes.DWORD()
        place = ctypes.c_uint64()
        clock = ctypes.c_uint64()
        while not self._stop.is_set():
            if not self._wait_input(event):
                continue
            while True:
                code = _check(self._get(service, byref(where), byref(frames),
                                        byref(flags), byref(place),
                                        byref(clock)), "listen")
                count = frames.value
                if code == 0x08890001 or not count:
                    if not code:
                        self._put(service, 0)
                    break
                if flags.value & BUFFER_SILENT:
                    block = np.zeros((count, self._card_channels),
                                     dtype=np.float32)
                else:
                    block = from_card(where.value, count,
                                      self._card_channels, self.shape)
                _check(self._put(service, count), "listen")
                if flags.value & BUFFER_GAP:
                    self.missed += 1
                try:
                    self._callback(block[:, :self.channels], count,
                                   clock.value / 1e7, None)
                except Exception as exc:
                    self.error = str(exc)

    def _wait_input(self, event):
        if self._loopback:
            # A playback card with nothing playing says nothing at all.
            kernel32.WaitForSingleObject(event, 100)
            return not self._stop.is_set()
        return self._wait(event)


def _method(pointer, slot, argtypes):
    """One vtable slot, looked up once rather than on every block."""
    vtable = ctypes.cast(pointer, POINTER(LPVOID))[0]
    entry = ctypes.cast(vtable, POINTER(LPVOID))[slot]
    return ctypes.WINFUNCTYPE(HRESULT, LPVOID, *argtypes)(entry)


def to_card(block, shape):
    """Float samples in the card's own numbers. Clipped, so a loud sum is a
    flat top and never a wrap to the other rail."""
    if shape == "float32":
        return np.ascontiguousarray(block, dtype=np.float32)
    safe = np.clip(np.nan_to_num(block), -1.0, 1.0)
    if shape == "int16":
        return np.ascontiguousarray(np.rint(safe * 32767.0), dtype=np.int16)
    if shape in ("int32", "int24in32"):
        return np.ascontiguousarray(
            (np.rint(safe.astype(np.float64) * 8388607.0) * 256.0),
            dtype=np.int32)
    whole = np.ascontiguousarray(np.rint(safe.astype(np.float64) * 8388607.0),
                                 dtype="<i4")
    # Packed 24: the low three bytes of each little endian four.
    return np.ascontiguousarray(
        whole.view(np.uint8).reshape(len(block), -1, 4)[:, :, :3])


def from_card(address, frames, channels, shape):
    """And back. Always a copy: the card wants its memory again at once."""
    count = frames * channels
    if shape == "float32":
        raw = np.ctypeslib.as_array((ctypes.c_float * count)
                                    .from_address(address))
        return raw.reshape(frames, channels).copy()
    if shape == "int16":
        raw = np.ctypeslib.as_array((ctypes.c_int16 * count)
                                    .from_address(address))
        scaled = raw.astype(np.float32) / 32768.0
    elif shape in ("int32", "int24in32"):
        raw = np.ctypeslib.as_array((ctypes.c_int32 * count)
                                    .from_address(address))
        scaled = raw.astype(np.float32) / 2147483648.0
    else:
        raw = np.ctypeslib.as_array((ctypes.c_uint8 * (count * 3))
                                    .from_address(address)).reshape(-1, 3)
        wide = np.zeros((count, 4), dtype=np.uint8)
        wide[:, 1:] = raw
        scaled = (wide.view("<i4")[:, 0].astype(np.float32) / 2147483648.0)
    return scaled.reshape(frames, channels)
