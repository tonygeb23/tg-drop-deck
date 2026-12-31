"""Keeping the show ahead of a game for the processor.

Tony, 30 November 2026: "I did a stream on youtube. it was great with Drop
Deck until I added Hearthstone as an audio source and showed it on screen,
audio got super crackly there on out."

A game and this app ask Windows for the same processors, at the same
priority, and Windows shares them out evenly. A game in the middle of a
match wants a great deal, so every thread here got less: the encoder fell
behind the sound, the stream's audio ring filled, and from then on it threw
audio away every ten milliseconds. `tools/check_game_load.py` measured it on
Tony's laptop with six busy processes standing in for a match: 775 blocks of
the show dropped in 25 seconds.

Two things here, and both are the ordinary thing for a program that makes
sound to do:

* **The process goes up one step while something is going out**, to above
  normal, and back down when nothing is. Only from normal: a priority the
  user set themselves, higher or lower, is theirs and is never touched. It
  is one step, not high and never real time, so a game still gets everything
  this app is not using, and this app uses little.

* **Windows' timer runs at one millisecond while live**, and back to its
  own pace afterwards. Python hands its lock between threads on a timed
  wait, and at Windows' usual 15.6 ms tick a 5 ms wait is a 15.6 ms one.
  Jackson measured seven 10 ms threads beside one busy one: woken 31 ms
  late on average, 216 ms at worst, at the usual tick; 10.3 and 26.7 at one
  millisecond. Since Windows 10 2004 this reaches only this process. The
  cost is a little battery, for as long as the show is going out.

* **A thread that moves audio asks Windows for the Pro Audio class**
  (MMCSS), which is what PortAudio already does for every sound card
  callback here. The program captures run on threads of our own, so they
  ask for themselves.

* **With Quick or Quickest sound chosen** (speed.py) the same timer is held
  for as long as the cards are open, and Python is told to hand its lock over
  after half a millisecond rather than five. A card that wants audio every
  three milliseconds cannot wait five for the lock.

None of it can raise. A Windows that refuses either is a show that runs exactly
as it did before.
"""
from __future__ import annotations

import ctypes
import sys
import threading

NORMAL_PRIORITY_CLASS = 0x00000020
ABOVE_NORMAL_PRIORITY_CLASS = 0x00008000

_lock = threading.Lock()
_raised = False
_disabled = False
_live = False
_timer = False
_quick = False
_usual_switch = None

#: How long Python lets one thread hold the lock while another waits, with
#: quick sound chosen. The usual is 5 ms.
QUICK_SWITCH_SECONDS = 0.0005


def _kernel32():
    try:
        return ctypes.WinDLL("kernel32", use_last_error=True)
    except Exception:
        return None


def current_class():
    """The process's priority class, or 0 when it cannot be read."""
    k32 = _kernel32()
    if k32 is None:
        return 0
    try:
        k32.GetCurrentProcess.restype = ctypes.c_void_p
        k32.GetPriorityClass.argtypes = [ctypes.c_void_p]
        return int(k32.GetPriorityClass(k32.GetCurrentProcess()))
    except Exception:
        return 0


def _set_class(value):
    k32 = _kernel32()
    if k32 is None:
        return False
    try:
        k32.GetCurrentProcess.restype = ctypes.c_void_p
        k32.SetPriorityClass.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        return bool(k32.SetPriorityClass(k32.GetCurrentProcess(), value))
    except Exception:
        return False


def for_live_show(live):
    """Up one step while something is going out, back when nothing is.

    Called on every refresh tick, so it acts only on a change. True when
    this module is holding the process above normal afterwards.
    """
    global _raised, _live
    with _lock:
        if _disabled:
            return False
        live = bool(live)
        if live != _live:
            _live = live
            _fine_timer(_live or _quick)
        if live and not _raised:
            # Only from normal. Somebody who started this at high, or at
            # below normal to keep it out of a game's way, chose that.
            if current_class() == NORMAL_PRIORITY_CLASS:
                _raised = _set_class(ABOVE_NORMAL_PRIORITY_CLASS)
        elif not live and _raised:
            # Only if it is still where this put it. Somebody who changed
            # it in Task Manager since keeps their choice.
            if current_class() == ABOVE_NORMAL_PRIORITY_CLASS:
                _set_class(NORMAL_PRIORITY_CLASS)
            _raised = False
        return _raised


def for_quick_sound(on):
    """Short waits while a card is open the quick way. Paired, like the
    rest: off puts both back where they were."""
    global _quick, _usual_switch
    with _lock:
        on = bool(on) and not _disabled
        if on == _quick:
            return
        _quick = on
        _fine_timer(_live or _quick)
        if on:
            _usual_switch = sys.getswitchinterval()
            sys.setswitchinterval(min(_usual_switch, QUICK_SWITCH_SECONDS))
        elif _usual_switch is not None:
            sys.setswitchinterval(_usual_switch)
            _usual_switch = None


def _fine_timer(on):
    """One millisecond while live, Windows' own pace otherwise. Paired."""
    global _timer
    if bool(on) == _timer:
        return
    try:
        winmm = ctypes.WinDLL("winmm")
        if on:
            _timer = winmm.timeBeginPeriod(1) == 0
        else:
            winmm.timeEndPeriod(1)
            _timer = False
    except Exception:
        _timer = False


def fine_timer():
    """Whether this module is holding Windows' timer at one millisecond."""
    return _timer


def raised():
    """Whether this module is holding the process above normal."""
    return _raised


def audio_thread():
    """Ask for the Pro Audio class for the calling thread. A handle or None.

    Give the handle to `release_audio_thread` before the thread ends.
    """
    if _disabled:
        return None
    try:
        avrt = ctypes.WinDLL("avrt", use_last_error=True)
        avrt.AvSetMmThreadCharacteristicsW.restype = ctypes.c_void_p
        avrt.AvSetMmThreadCharacteristicsW.argtypes = [
            ctypes.c_wchar_p, ctypes.POINTER(ctypes.c_ulong)]
        task = ctypes.c_ulong(0)
        handle = avrt.AvSetMmThreadCharacteristicsW("Pro Audio",
                                                    ctypes.byref(task))
        return handle or None
    except Exception:
        return None


def release_audio_thread(handle):
    if not handle:
        return
    try:
        avrt = ctypes.WinDLL("avrt", use_last_error=True)
        avrt.AvRevertMmThreadCharacteristics.argtypes = [ctypes.c_void_p]
        avrt.AvRevertMmThreadCharacteristics(handle)
    except Exception:
        pass


def disable_for_tests():
    """Turn both off, so a check can measure the show without them."""
    global _disabled
    for_live_show(False)
    for_quick_sound(False)
    with _lock:
        _disabled = True
