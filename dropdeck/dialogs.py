"""The dialogs.

Every one of them is keyboard-complete and every control has a name, because a
dialog you cannot get out of without a mouse is worse than no dialog.
"""

from __future__ import annotations

import copy
import ctypes
import os
import threading
import time
import urllib.parse
import webbrowser

import wx
import wx.lib.newevent

from . import audiofile
from . import asiohost
from . import cabletest
from . import speed
from . import constants as C
from . import endpoints
from . import feedback
from . import dsp
from . import camera
from . import framing
from . import globalhotkeys
from . import colours
from . import cuesheet
from . import overlay
from . import preflight
from . import rtmpcheck
from . import proccapture
from . import screen
from . import secrets
from . import vision
from . import sources
from . import streamhelp
from . import streamout
from . import streamstats
from . import vst
from .board import STATION_FIELDS, usable_record_folder
from .micinput import input_devices
from .mixer import describe_device, output_devices
from .slot import format_duration

#: wx accelerator flags, which is also how custom hotkeys are stored on disk.
MOD_ALT = wx.ACCEL_ALT
MOD_CTRL = wx.ACCEL_CTRL
MOD_SHIFT = wx.ACCEL_SHIFT


def _speech_level_of(window):
    """The board's speech level, found by walking up to the frame.

    A dialog speaks through a speaker it borrows from its parent, and its
    parent may be another dialog (the hotkey window opened from Properties),
    so the board is looked for up the chain rather than one level up.
    """
    while window is not None:
        board = getattr(window, "board", None)
        if board is not None and hasattr(board, "speech_level"):
            return board.speech_level
        try:
            window = window.GetParent()
        except Exception:
            break
    return C.DEFAULT_SPEECH_LEVEL


def _level_allows(window, essential=True):
    """Whether a dialog's own line is spoken at this board's speech level.

    The frame's rule, for the lines a dialog says itself: an ``essential``
    one (the frame's `announce`) is silent only at "none", and a
    confirmation (its `announce_help`) is said only at "all". These lines
    went straight to the speaker, so "none" silenced the app and not its
    windows.
    """
    level = _speech_level_of(window)
    if level == C.SPEECH_NONE:
        return False
    return essential or level == C.SPEECH_ALL


class AppKey(str):
    """What one of the window's own keys does, as `_hotkey_map` hands it over.

    A pad sharing a key with another pad is a warning, because both are the
    user's and they may mean it. A pad on Ctrl+S, Ctrl+M or F5 is refused,
    because one of the two then stops working and nothing says which. This type
    is how the hotkey dialog tells the two apart. The text completes a
    sentence after the key's name: "is Save board, on the File menu".
    """


#: Get the list's answer, delivered to the BUTTON's own queue rather than the
#: application's, so it lands behind any press of that button already waiting.
_ModelsListed, EVT_MODELS_LISTED = wx.lib.newevent.NewEvent()

_MODIFIER_KEYS = {wx.WXK_SHIFT, wx.WXK_CONTROL, wx.WXK_ALT,
                  wx.WXK_RAW_CONTROL, wx.WXK_WINDOWS_LEFT, wx.WXK_WINDOWS_RIGHT}

_NAMED_KEYS = {
    wx.WXK_SPACE: "Space", wx.WXK_RETURN: "Enter", wx.WXK_TAB: "Tab",
    wx.WXK_BACK: "Backspace", wx.WXK_DELETE: "Delete", wx.WXK_INSERT: "Insert",
    wx.WXK_HOME: "Home", wx.WXK_END: "End", wx.WXK_PAGEUP: "Page Up",
    wx.WXK_PAGEDOWN: "Page Down", wx.WXK_UP: "Up", wx.WXK_DOWN: "Down",
    wx.WXK_LEFT: "Left", wx.WXK_RIGHT: "Right",
}
for _n in range(1, 25):
    _NAMED_KEYS[getattr(wx, f"WXK_F{_n}")] = f"F{_n}"


class _Named(wx.Accessible):
    """An accessible object that exists to answer one question: what is this.

    Needed because SetName is NOT the accessible name on Windows. Measured,
    with deliberately different strings: a control with a static text in
    front of it reports the static text, and a control with only SetName
    reports nothing at all. See tools/check_labels.py.
    """

    def __init__(self, name):
        super().__init__()
        self._name = name

    def GetName(self, childId):
        # childId 0 is the control itself. Answering for every child would
        # make each part of a composite claim to be the whole thing, which is
        # how a list ends up reading every row as the name of the list.
        if childId == 0:
            return (wx.ACC_OK, self._name)
        return (wx.ACC_NOT_IMPLEMENTED, "")


def name_field(control, name):
    """Make a control say what it is, to a screen reader and not just to wx.

    A wx.SpinCtrlDouble is a native edit box and a pair of arrows inside a
    wrapper. Tab lands on the EDIT, and the edit has no static text in front
    of it inside that wrapper, so MSAA has nothing to offer and NVDA reads it
    as "edit" with no name at all. Tony, of the crossfade box beside the
    running order: "edit selected 3.0".

    So the edit gets an accessible object of its own.

    The object is stored on the control on purpose. wx does not take
    ownership, so an Accessible left as a local is collected the moment the
    function returns, and the control then reports an empty name: identical,
    from the outside, to never having been named. That cost an hour.
    """
    control.SetName(name)          # wx internal, for this codebase to read
    target = control
    for child in control.GetChildren():
        if isinstance(child, wx.TextCtrl):
            target = child
            break
    accessible = _Named(name)
    # Kept on the CONTROL, never on the child. GetChildren() hands back a
    # fresh Python wrapper every call, so an attribute set on the child is
    # set on a temporary that is discarded the moment this returns, and the
    # accessible goes with it. Same failure as leaving it in a local, one
    # level further down and twice as easy to miss.
    control._dropdeck_accessible = accessible
    target.SetAccessible(accessible)
    return control


def key_label(key_code, modifiers):
    """A readable name for a key combination, in the app's usual order."""
    if not key_code:
        return ""
    parts = []
    if modifiers & MOD_ALT:
        parts.append("Alt")
    if modifiers & MOD_CTRL:
        parts.append("Ctrl")
    if modifiers & MOD_SHIFT:
        parts.append("Shift")
    if key_code in _NAMED_KEYS:
        parts.append(_NAMED_KEYS[key_code])
    elif 32 < key_code < 127:
        parts.append(chr(key_code).upper())
    else:
        parts.append(f"key {key_code}")
    return "+".join(parts)


class AssignHotkeyDialog(wx.Dialog):
    """Press a combination; it becomes this slot's hotkey."""

    #: Keys this dialog will not capture, because binding one costs the user
    #: something they cannot get back from inside the app. Tab is the only way
    #: to move between buttons; Space and Enter are how you fire the focused
    #: one; Escape stops everything and closes dialogs.
    RESERVED = {wx.WXK_TAB, wx.WXK_SPACE, wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER,
                wx.WXK_ESCAPE}

    def __init__(self, parent, slot, taken=None, global_mode=False, initial=None):
        title = ("Assign global hotkey for %s" if global_mode
                 else "Assign hotkey for %s") % slot.display_name
        super().__init__(parent, title=title)
        self.global_mode = global_mode
        self._taken = taken or {}
        # `initial` overrides what the slot says, so the properties dialog can
        # open this twice and have the second visit remember the first. In
        # global mode it is the hotkey text; otherwise (key_code, modifiers).
        #
        # In global mode this is a *second*, separate key from the in-app one,
        # so it starts from the slot's global hotkey rather than its bank key.
        if global_mode:
            self._key_code, self._modifiers = None, 0
            current = (slot.global_hotkey if initial is None else initial) or "None"
        else:
            if initial is None:
                self._key_code = slot.key_code
                self._modifiers = slot.modifiers or 0
            else:
                self._key_code, self._modifiers = initial
            current = key_label(self._key_code, self._modifiers or 0) or "None"

        outer = wx.BoxSizer(wx.VERTICAL)
        if global_mode:
            explain = (
                "Press the key combination you want, then choose OK.\n"
                f"Current global hotkey: {current}\n\n"
                "A global hotkey fires this sound even when another program "
                "has focus, so it needs at least one modifier such as Ctrl or "
                "Alt. A key on its own would be taken away from everything "
                "else you are running.\n"
                "Alt counts as a modifier, so Alt plus a letter is fine. "
                "Shift plus a letter, Ctrl plus C, V and the other keys "
                "every program uses, the arrows and Tab with one modifier, "
                "and Ctrl+Alt plus a letter, which Windows reads as AltGr, "
                "are refused for the same reason.\n"
                "Press Delete to clear it. Tab reaches the buttons.")
        else:
            explain = ("Press the key combination you want, then choose OK.\n"
                       f"Current hotkey: {current}\n"
                       "Alt combinations are captured here, so use Tab to "
                       "reach the buttons. Press Delete to clear it.")
        outer.Add(wx.StaticText(self, label=explain), 0, wx.ALL, 10)

        # A real label in front of the readout. wx.SetName is not what MSAA
        # reads - the preceding static is - so without this the field the whole
        # dialog is about was announced with no name at all.
        outer.Add(wx.StaticText(self, label="Hotke&y"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.readout = wx.TextCtrl(
            self, value=current, style=wx.TE_READONLY | wx.TE_CENTRE)
        outer.Add(self.readout, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self.warning = wx.StaticText(self, label="")
        outer.Add(self.warning, 0, wx.ALL, 10)

        clear = wx.Button(self, label="&Clear hotkey")
        clear.SetToolTip("Remove the hotkey from this sound (Delete)")
        clear.Bind(wx.EVT_BUTTON, self._on_clear)
        outer.Add(clear, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        buttons = self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL)
        outer.Add(buttons, 0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)

        # CHAR_HOOK sees the keys before any control eats them, which is the
        # whole point here.
        self.Bind(wx.EVT_CHAR_HOOK, self._on_key)
        self.readout.SetFocus()

    def _say(self, text):
        """Speak, because none of this dialog's feedback is in a control a
        screen reader announces on its own.

        The captured key goes into a read-only edit and the clash warning into
        a static text; neither fires an accessible event, so without this the
        dialog is silent about the only two things it has to tell you.

        Essential, then, by the frame's rule: the key captured, a clear and
        the reason one is refused cannot be known any other way. Only "none"
        silences them, as it silences everything.
        """
        speaker = getattr(self.GetParent(), "speaker", None)
        if speaker is not None and _level_allows(self):
            speaker.say(text)

    def _on_key(self, event):
        code = event.GetKeyCode()
        if code in _MODIFIER_KEYS:
            return
        if code == wx.WXK_ESCAPE:
            self.EndModal(wx.ID_CANCEL)
            return

        # Whose keystroke this is. CHAR_HOOK sees everything before any
        # control does, which is what makes capturing hotkeys possible and
        # what made the buttons useless: Enter meant OK wherever you were
        # standing, so Enter on Cancel saved the hotkey you were cancelling,
        # and Space was refused as a reserved key so no button could be
        # pressed with it at all. On a button, Enter and Space belong to the
        # button.
        on_button = isinstance(wx.Window.FindFocus(), wx.Button)
        if on_button and code in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER,
                                  wx.WXK_SPACE, wx.WXK_NUMPAD_SPACE):
            event.Skip()
            return

        modifiers = 0
        if event.AltDown():
            modifiers |= MOD_ALT
        if event.ControlDown():
            modifiers |= MOD_CTRL
        if event.ShiftDown():
            modifiers |= MOD_SHIFT

        # Let the dialog be worked with the keyboard. Nothing here swallowed
        # Tab or Alt before, which made Clear reachable only with a mouse - so
        # a hotkey, once set, could not be removed without one.
        if code in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER) and not modifiers:
            self.EndModal(wx.ID_OK)
            return
        # Tab still reaches every button and Delete still clears, which is why
        # Alt no longer has to be handed to the buttons' mnemonics. It used to
        # be, and that made Alt+A - a perfectly good global hotkey - the one
        # combination this dialog could not capture. Alt is a modifier here.
        if code == wx.WXK_TAB:
            event.Skip()
            return
        if code in (wx.WXK_DELETE, wx.WXK_BACK) and not modifiers:
            self._on_clear(None)
            return
        # Alt+F4 closes a window in every Windows program. Taking it system-wide
        # would remove that from all of them, this app included.
        if (code == wx.WXK_F4 and event.AltDown()
                and not (event.ControlDown() or event.ShiftDown())):
            self.warning.SetLabel(
                "Alt+F4 closes a window in every program. Pick another "
                "combination, or press Escape to leave this one alone.")
            self._say(self.warning.GetLabel())
            return
        if code in self.RESERVED and not modifiers:
            self.warning.SetLabel(
                "%s on its own is needed to work the app. Add Ctrl, Alt or "
                "Shift." % key_label(code, 0))
            self._say(self.warning.GetLabel())
            return
        # Shift plus a letter, Ctrl+C and the like: refused here, the way
        # Alt+F4 is, because as a global hotkey every other program on the
        # machine would lose it. See globalhotkeys.refusal.
        if self.global_mode:
            why = globalhotkeys.refusal(key_label(code, modifiers))
            if why:
                self.warning.SetLabel(why)
                self._say(why)
                return
        # One of the app's own keys. Refused, the way Alt+F4 is: a bank four
        # pad on Ctrl+S took Save board away with nothing to say so.
        used = self._taken.get((code, modifiers))
        if not self.global_mode and isinstance(used, AppKey):
            self.warning.SetLabel(
                "%s %s. Pick another combination, or press Escape to leave "
                "this one alone." % (key_label(code, modifiers), used))
            self._say(self.warning.GetLabel())
            return

        self._key_code = code
        self._modifiers = modifiers
        label = key_label(code, modifiers)
        self.readout.SetValue(label)

        if self.global_mode and modifiers == 0:
            self.warning.SetLabel(
                "A global hotkey needs a modifier. %s on its own would be "
                "taken from every other program." % label)
        else:
            clash = self._taken.get((code, modifiers))
            self.warning.SetLabel(
                f"Careful: {clash} already uses this." if clash else "")
        self._say((label + ". " + self.warning.GetLabel()).strip())

    def _on_clear(self, _event):
        self._key_code = None
        self._modifiers = 0
        self.readout.SetValue("None")
        self.warning.SetLabel("")
        self._say("Hotkey cleared.")

    @property
    def result(self):
        """(key_code, modifiers, label). label is None when cleared."""
        return self._key_code, self._modifiers, key_label(self._key_code, self._modifiers) or None

    def hotkey_text(self):
        """The combination as text, for a global hotkey.

        Global hotkeys are stored as a string rather than a wx key code and
        modifier mask, because Windows RegisterHotKey wants its own virtual key
        codes and the string is what survives a board file and reads out loud.
        """
        return key_label(self._key_code, self._modifiers) or ""


class SearchDialog(wx.Dialog):
    """Type a few letters, find the sound, jump to it or play it."""

    def __init__(self, parent, board, playing=(), on_play=None):
        super().__init__(parent, title="Search sounds",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.board = board
        self.playing = set(playing)
        self.chosen = None
        #: Kept as an attribute because callers used to read it. Nothing sets
        #: it True any more: playing happens through on_play, in place.
        self.play_now = False
        #: Called with a slot to play it without closing this dialog.
        self._on_play_slot = on_play

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "Type to narrow the list. Down arrow moves into the results. "
            "Alt+P plays the one you are on and leaves this open, so you can "
            "try each match. Enter jumps to it and closes.")), 0, wx.ALL, 10)

        label = wx.StaticText(self, label="&Search")
        outer.Add(label, 0, wx.LEFT | wx.RIGHT, 10)
        self.query = wx.TextCtrl(self, style=wx.TE_PROCESS_ENTER)
        self.query.SetName("Search")
        outer.Add(self.query, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        outer.Add(wx.StaticText(self, label="&Results"), 0, wx.LEFT | wx.RIGHT, 10)
        self.results = wx.ListBox(self, style=wx.LB_SINGLE)
        self.results.SetName("Results")
        outer.Add(self.results, 1, wx.EXPAND | wx.ALL, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        self.play_button = wx.Button(self, label="&Play")
        self.play_button.Bind(wx.EVT_BUTTON, self._on_play)
        row.Add(self.play_button, 0, wx.RIGHT, 6)
        jump = wx.Button(self, wx.ID_OK, "&Jump to it")
        # Bound explicitly. Without this, wxDialog's own ID_OK handler ends the
        # modal without recording a choice, so pressing Enter in the results
        # list - the way the instructions above tell you to use this dialog -
        # closed it and did nothing at all.
        jump.Bind(wx.EVT_BUTTON, lambda _e: self._accept(False))
        jump.SetDefault()
        row.Add(jump, 0, wx.RIGHT, 6)
        row.Add(wx.Button(self, wx.ID_CANCEL, "Cancel"), 0)
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetSize((560, 460))

        self.query.Bind(wx.EVT_TEXT, self._on_filter)
        self.query.Bind(wx.EVT_TEXT_ENTER, lambda _e: self._accept(False))
        self.query.Bind(wx.EVT_KEY_DOWN, self._on_query_key)
        self.results.Bind(wx.EVT_LISTBOX_DCLICK, lambda _e: self._accept(False))
        self.Bind(wx.EVT_CHAR_HOOK, self._on_char_hook)

        #: The count is said once typing stops, not on every key. One timer,
        #: restarted by each change, so five letters typed quickly are one
        #: count rather than five queued behind each other. A CallLater and
        #: not a wx.Timer owned by this window: a timer whose owner has been
        #: destroyed is an access violation when it fires (measured, with a
        #: letter typed and the window closed inside the wait).
        self._count_later = None
        self.Bind(wx.EVT_WINDOW_DESTROY, self._on_destroy)
        self._closed = False

        self._matches = []
        self._refresh("")
        self.query.SetFocus()

    def _refresh(self, text, speak=False):
        self._matches = self.board.search(text)
        self.results.Set([s.search_label(s.index in self.playing) for s in self._matches])
        if self._matches:
            self.results.SetSelection(0)
        self.play_button.Enable(bool(self._matches))
        if speak and not self._closed:
            later = self._count_later
            if later is not None and later.IsRunning():
                later.Restart(C.SEARCH_COUNT_DELAY_MS)
            else:
                self._count_later = wx.CallLater(C.SEARCH_COUNT_DELAY_MS,
                                                 self._say_count)

    def _say_count(self):
        """The number of matches, once typing has stopped.

        The count only ever appeared as a silently changing list, so typing
        into this box gave a screen reader user nothing back, and no matches
        at all was indistinguishable from a match.

        **Essential, by the frame's three channel rule**: it is what you
        cannot otherwise know without leaving the box you are typing in, the
        same as a number you asked for, so it is said at "essential" and
        silenced only at "none". At "none" the list still shows it.
        """
        # A window that has gone is False. IsShown as well as the flag:
        # Escape and Cancel close it from wx's own side, and a hidden search
        # is a closed one.
        if not self or self._closed or not self.IsShown() \
                or not _level_allows(self):
            return
        speaker = getattr(self.GetParent(), "speaker", None)
        if speaker is None:
            return
        n = len(self._matches)
        speaker.say("No matches" if not n else
                    "%d match%s" % (n, "" if n == 1 else "es"),
                    interrupt=False)

    def _stop_counting(self):
        """Nothing is said about a search that has closed."""
        self._closed = True
        later, self._count_later = self._count_later, None
        if later is not None:
            try:
                later.Stop()
            except Exception:
                pass

    def _on_destroy(self, event):
        self._stop_counting()
        event.Skip()

    def EndModal(self, code):
        self._stop_counting()
        super().EndModal(code)

    def _on_filter(self, _event):
        self._refresh(self.query.GetValue(), speak=True)

    def _on_query_key(self, event):
        if event.GetKeyCode() == wx.WXK_DOWN and self._matches:
            self.results.SetFocus()
            return
        event.Skip()

    def _on_char_hook(self, event):
        if event.AltDown() and event.GetKeyCode() in (ord("P"), ord("p")):
            self._on_play(None)
            return
        event.Skip()

    def _selected(self):
        index = self.results.GetSelection()
        if index == wx.NOT_FOUND or not self._matches:
            return None
        return self._matches[index]

    def _on_play(self, _event):
        """Play the highlighted match and stay put.

        The list is deliberately NOT relabelled afterwards. Its items carry the
        word "playing", and rewriting an item under a screen reader restarts
        the announcement on the row the user is standing on - the same trap as
        a pad's label. You can hear the sound; that is the feedback.
        """
        slot = self._selected()
        if slot is None or self._on_play_slot is None:
            return
        self._on_play_slot(slot)
        # Focus never left, but say so anyway: nothing visible changed, and a
        # button that appears to do nothing is the report this came from.
        self.results.SetFocus()

    def _accept(self, play_now=False):
        slot = self._selected()
        if slot is None:
            return
        self.chosen = slot
        self.play_now = bool(play_now)
        self.EndModal(wx.ID_OK)


class TrimDialog(wx.Dialog):
    """Level for one slot, so a single loud sound can be tamed on its own."""

    def __init__(self, parent, slot):
        super().__init__(parent, title=f"Level for {slot.display_name}")
        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "Adjust this one sound without touching the master volume.\n"
            "Zero leaves it as recorded.")), 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Level in decibels"), 0, wx.LEFT, 10)
        self.slider = wx.Slider(self, value=int(round(slot.trim_db)), minValue=-24,
                                maxValue=12, style=wx.SL_HORIZONTAL)
        self.slider.SetName("Level in decibels")
        outer.Add(self.slider, 0, wx.EXPAND | wx.ALL, 10)

        outer.Add(self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL),
                  0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)
        self.slider.SetFocus()


    @property
    def trim_db(self):
        return float(self.slider.GetValue())


class SlotPropertiesDialog(wx.Dialog):
    """Everything about one sound in one place, on Alt+Enter.

    Name, level, looping and both hotkeys. Before this they were four menu
    items and four separate dialogs, so "what is this pad actually set to"
    took four trips and never showed you two answers at once.

    Nothing is written to the slot here. The frame applies `result`, which is
    what makes Cancel genuinely leave the board alone.
    """

    def __init__(self, parent, slot, taken=None):
        super().__init__(parent, title="Properties for %s" % slot.display_name)
        self.slot = slot
        self._taken = taken or {}
        # The nested hotkey dialog speaks through its parent, and its parent
        # is this dialog rather than the frame. Without this it is silent
        # about the only thing it has to tell you - the key you just pressed.
        self.speaker = getattr(parent, "speaker", None)

        self._key_code = slot.key_code
        self._modifiers = slot.modifiers or 0
        self._global_hotkey = slot.global_hotkey or ""

        outer = wx.BoxSizer(wx.VERTICAL)

        def caption(text):
            # A real static in front of every control. wx.SetName is not what
            # MSAA reads - the preceding static is.
            outer.Add(wx.StaticText(self, label=text), 0,
                      wx.LEFT | wx.RIGHT | wx.TOP, 10)

        where = "%s, button %d." % (slot.bank_title, slot.number)
        if slot.hotkey_label:
            where += " Plays on %s." % slot.hotkey_label
        outer.Add(wx.StaticText(self, label=where), 0, wx.ALL, 10)

        caption("&Name")
        self.name_field = wx.TextCtrl(self, value=slot.display_name)
        self.name_field.SetName("Name")
        outer.Add(self.name_field, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        caption("&Level in decibels")
        self.level = wx.Slider(self, value=int(round(slot.trim_db)),
                               minValue=-24, maxValue=12, style=wx.SL_HORIZONTAL)
        self.level.SetName("Level in decibels")
        outer.Add(self.level, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        # Beds already toggle and always will, so this is offered to
        # everything else: the long file somebody only plays a bit of.
        self.toggle_box = None
        if not slot.is_bed:
            self.toggle_box = wx.CheckBox(
                self, label="Pressing its key &again stops it")
            self.toggle_box.SetValue(bool(slot.toggle_stop))
            self.toggle_box.SetToolTip(
                "Off, sounds pile up: press the key twice and you hear it "
                "twice, which is what a soundboard is for. On, the second "
                "press stops it, which is what you want for a long file you "
                "only play a bit of. Music beds always work this way.")
            outer.Add(self.toggle_box, 0, wx.ALL, 10)

        self.loop_box = None
        if slot.is_bed:
            self.loop_box = wx.CheckBox(self, label="Loop this &bed")
            self.loop_box.SetValue(bool(slot.loop))
            outer.Add(self.loop_box, 0, wx.ALL, 10)

        self.hotkey_readout = None
        if slot.bank == C.BANK_MISC:
            caption("Hotke&y, inside this app")
            self.hotkey_readout = self._readout(
                outer, key_label(self._key_code, self._modifiers) or "None",
                "Hotkey, inside this app")
            self._button(outer, "C&hoose a hotkey...", self._on_change_hotkey)

        caption("&Global hotkey, which works from any program")
        self.global_readout = self._readout(
            outer, self._global_hotkey or "None",
            "Global hotkey, which works from any program")
        self._button(outer, "Cho&ose a global hotkey...", self._on_change_global)

        caption("&File")
        self.file_readout = self._readout(outer, self._file_text(), "File")

        # Taking the slot off the board. Here as well as in the two menus,
        # because properties is where somebody looks for what a pad is and
        # whether it should be there at all. It is a request rather than the
        # deed: the frame does it, the same as everything else on this dialog,
        # which is what keeps Cancel meaning what it says.
        self.remove_wanted = False
        remove = wx.Button(self, label="Re&move this slot from the board")
        remove.SetToolTip(
            "Take this pad off the board. It keeps its sound and its keys, "
            "nothing else moves, and Sounds, Put a removed slot back brings "
            "it again.")
        remove.Bind(wx.EVT_BUTTON, self._on_remove)
        outer.Add(remove, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        outer.Add(self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL),
                  0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)
        self.name_field.SetFocus()
        self.name_field.SelectAll()

    def _on_remove(self, _event):
        self.remove_wanted = True
        self.EndModal(wx.ID_OK)

    # ------------------------------------------------------------ building --
    def _readout(self, sizer, value, name=""):
        """A read-only field, so a screen reader can read a value it cannot
        otherwise reach and a mouse user can see one that would not fit.

        Named as well as captioned. The caption in front is what MSAA reads
        and it does work; the name is the belt to its braces, so tabbing onto
        this can never land on a box that says nothing at all.
        """
        ctrl = wx.TextCtrl(self, value=value, style=wx.TE_READONLY)
        if name:
            ctrl.SetName(name)
        sizer.Add(ctrl, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)
        return ctrl

    def _button(self, sizer, label, handler):
        button = wx.Button(self, label=label)
        button.Bind(wx.EVT_BUTTON, handler)
        sizer.Add(button, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)
        return button

    def _file_text(self):
        if not self.slot.filepath:
            return "No sound assigned yet."
        text = self.slot.filepath
        if self.slot.is_missing:
            return text + "   (missing)"
        if self.slot.is_folder:
            n = self.slot.folder_count or 0
            return text + "   (folder, %s, one at random each press)" % (
                "1 sound" if n == 1 else "%d sounds" % n)
        duration = format_duration(self.slot.duration)
        return text + ("   (%s)" % duration if duration else "")

    def _say(self, text):
        # A confirmation of the key the hotkey window has just said, so at
        # "all" only, the frame's announce_help rule.
        if self.speaker is not None and _level_allows(self, essential=False):
            self.speaker.say(text)

    # ------------------------------------------------------------- hotkeys --
    def _on_change_hotkey(self, _event):
        with AssignHotkeyDialog(self, self.slot, self._taken,
                                initial=(self._key_code, self._modifiers)) as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return
            self._key_code, self._modifiers, label = dialog.result
        self.hotkey_readout.SetValue(label or "None")
        self._say("Hotkey %s" % (label or "cleared"))

    def _on_change_global(self, _event):
        with AssignHotkeyDialog(self, self.slot, global_mode=True,
                                initial=self._global_hotkey) as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return
            self._global_hotkey = dialog.hotkey_text()
        self.global_readout.SetValue(self._global_hotkey or "None")
        self._say("Global hotkey %s" % (self._global_hotkey or "cleared"))

    # -------------------------------------------------------------- result --
    @property
    def result(self):
        """What the user chose, for the frame to apply."""
        return {
            "name": self.name_field.GetValue().strip(),
            "trim_db": float(self.level.GetValue()),
            "loop": None if self.loop_box is None else bool(self.loop_box.GetValue()),
            "toggle_stop": (None if self.toggle_box is None
                            else bool(self.toggle_box.GetValue())),
            "key_code": self._key_code,
            "modifiers": self._modifiers,
            "custom_hotkey": key_label(self._key_code, self._modifiers) or None,
            "global_hotkey": self._global_hotkey or None,
        }


def speed_now(mixer):
    """"Now Quick, about 17 milliseconds", for the card bank 1 plays on."""
    primary = getattr(mixer, "primary", mixer)
    ms = round(getattr(primary, "delay", 0.0) * 1000)
    if asiohost.is_asio(getattr(primary, "device", None)):
        word = "ASIO"
    else:
        word = (speed.choice() if getattr(primary, "quick", False)
                else speed.ORDINARY).capitalize()
    return ("Now %s, about %d milliseconds" % (word, ms) if ms
            else "Now %s" % word)


class SettingsDialog(wx.Dialog):
    """Everything you can set, on seven tabs.

    It was one long column: output, routing, speech, ducking, bed fades,
    crossfade, and then the end of track beep on the end of that. Every
    setting the app has, in the order they happened to be added, with no way
    to find the one you came for except to read past all the others. The
    microphone had a dialog of its own on a different key, which meant two
    places to look and two things to remember.

    Tabs, and one dialog. `Ctrl+P` opens it on Output and `Ctrl+Shift+M` opens
    it on Microphone; they are the same window. Ctrl+Tab moves between the
    tabs, and a screen reader reads a tab name when you land on it, which is
    the whole reason this is a notebook rather than seven group boxes.
    """

    #: The tabs, in order. Named rather than numbered at the call sites, so
    #: adding one in the middle does not open the wrong page somewhere else.
    (PAGE_OUTPUT, PAGE_SOUND, PAGE_PLAYLIST, PAGE_MIC, PAGE_VOICE,
     PAGE_ONAIR, PAGE_STREAM, PAGE_VIDEO, PAGE_RECORD, PAGE_SPEECH,
     PAGE_SHOT) = range(11)

    def __init__(self, parent, board, mixer, mic=None, page=None, focus=None):
        super().__init__(parent, title="Preferences")
        self.board = board
        self.mixer = mixer
        self.mic = mic
        self.devices = output_devices()
        self.mic_devices = input_devices()

        outer = wx.BoxSizer(wx.VERTICAL)
        self.tabs = wx.Notebook(self)
        self.tabs.SetName("Settings")
        self._build_output_tab()
        self._build_sound_tab()
        self._build_playlist_tab()
        self._build_mic_tab()
        self._build_voice_tab()
        self._build_onair_tab()
        self._build_stream_tab()
        self._build_picture_tab()
        self._build_record_tab()
        self._build_speech_tab()
        self._build_shot_tab()
        outer.Add(self.tabs, 1, wx.EXPAND | wx.ALL, 8)

        self.status = wx.StaticText(self, label=self._status_text())
        outer.Add(self.status, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        outer.Add(self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL),
                  0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)

        if page is not None:
            self.tabs.SetSelection(page)
        # Focus the first control on whichever tab opened, not the tab strip.
        # Landing on the tabs means one more keystroke before you can do the
        # thing you opened the window for. `focus` names a control instead,
        # for a Put it right that is about one box on the page.
        first = getattr(self, focus, None) if focus else None
        first = first or self._first_control()
        if first is not None:
            first.SetFocus()

    # ------------------------------------------------------------- helpers --
    def _page(self, title):
        """One tab: a panel, its sizer, and the tab added to the notebook."""
        panel = wx.Panel(self.tabs)
        sizer = wx.BoxSizer(wx.VERTICAL)
        panel.SetSizer(sizer)
        self.tabs.AddPage(panel, title)
        return panel, sizer

    @staticmethod
    def _label(panel, sizer, text):
        label = wx.StaticText(panel, label=text)
        sizer.Add(label, 0, wx.LEFT | wx.TOP, 10)
        return label

    @staticmethod
    def _note(panel, sizer, text):
        sizer.Add(wx.StaticText(panel, label=text), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)

    def _first_control(self):
        return {self.PAGE_OUTPUT: self.device,
                self.PAGE_SOUND: self.duck_on,
                self.PAGE_PLAYLIST: self.crossfade_ctrl,
                self.PAGE_MIC: self.mic_device,
                self.PAGE_VOICE: self.voice_list,
                self.PAGE_ONAIR: self.onair_on,
                self.PAGE_STREAM: self.stream_server,
                self.PAGE_VIDEO: self.video_server,
                self.PAGE_RECORD: self.record_format,
                self.PAGE_SPEECH: self.speech_choice,
                self.PAGE_SHOT: self.vision_provider}.get(
                    self.tabs.GetSelection())

    # ---------------------------------------------------------- the tabs ----
    def _build_output_tab(self):
        panel, sizer = self._page("Output")

        self._label(panel, sizer, "&Output device")
        self.choices = ["System default"] + [
            f"{d['name']}, {d['hostapi']}" for d in self.devices]
        self.device = wx.Choice(panel, choices=self.choices)
        self.device.SetName("Output device")
        self.device.SetSelection(self._current_selection())
        sizer.Add(self.device, 0, wx.EXPAND | wx.ALL, 10)

        # The button says how quick it is now, so one Tab answers that and
        # says where to change it. It saves this window first, because the
        # test is of the card that is really playing.
        self.then_speed = False
        self.speed = wx.Button(panel, label="&Quicker sound... %s"
                               % speed_now(self.mixer))
        self.speed.SetToolTip(
            "Saves these settings, then times every way this computer can "
            "play, ASIO drivers included, and lets you choose one.")
        self.speed.Bind(wx.EVT_BUTTON, self._on_speed)
        sizer.Add(self.speed, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self._note(panel, sizer,
                   "Everything plays here, and only here, unless a bank below\n"
                   "is sent to an output of its own. To hear the show on a\n"
                   "second card as well, choose it on the Microphone tab,\n"
                   "under What I listen on.")

        # Per-bank outputs.
        #
        # Sending beds to one card and drops to another lets a broadcaster
        # ride the balance on a physical desk instead of relying on the
        # automatic ducking. Both stay available; this is for people who would
        # rather decide the levels themselves.
        self._label(panel, sizer, "Send a bank to its own output")
        self._note(panel, sizer,
                   "Leave a bank on the main output unless you want it on a\n"
                   "separate channel of your mixer. Ducking still works\n"
                   "across outputs.")

        self.bank_choices = {}
        grid = wx.FlexGridSizer(C.BANK_COUNT, 2, 6, 10)
        grid.AddGrowableCol(1, 1)
        for bank in range(1, C.BANK_COUNT + 1):
            title = self.board.bank_name(bank)
            # The label is built BEFORE the choice, and the order matters.
            # MSAA gives a screen reader the static text that precedes a
            # control in creation order, so building the choice first labelled
            # every bank with the name of the bank above it: Dialog Drops
            # announced itself as "Sound Effects".
            grid.Add(wx.StaticText(panel, label=title), 0,
                     wx.ALIGN_CENTER_VERTICAL)
            choice = wx.Choice(panel, choices=["Main output"] + self.choices[1:])
            # Named for the screen reader, because four identical unlabelled
            # dropdowns in a column are indistinguishable by ear.
            choice.SetName(f"{title} output")
            choice.SetSelection(self._bank_selection(bank))
            self.bank_choices[bank] = choice
            grid.Add(choice, 1, wx.EXPAND)
        sizer.Add(grid, 0, wx.EXPAND | wx.ALL, 10)

    def _on_speed(self, _event):
        self.then_speed = True
        self.EndModal(wx.ID_OK)

    def _build_sound_tab(self):
        panel, sizer = self._page("Sounds and beds")

        # The playlist and the microphone too, not only the beds: Ctrl+D and
        # this box are one switch for every way the music ducks, so the
        # label says all three. D, as it always was.
        self.duck_on = wx.CheckBox(
            panel, label="&Duck the music under sounds, drops and the "
                         "microphone")
        self.duck_on.SetValue(bool(self.board.ducking))
        sizer.Add(self.duck_on, 0, wx.ALL, 10)

        self._label(panel, sizer, "&Presses of Escape to stop everything")
        self.stop_presses = wx.SpinCtrl(
            panel, min=C.MIN_STOP_PRESSES, max=C.MAX_STOP_PRESSES,
            initial=int(getattr(self.board, "stop_presses",
                                C.DEFAULT_STOP_PRESSES)))
        name_field(self.stop_presses, "Presses of Escape to stop everything")
        self.stop_presses.SetToolTip(
            "More than one, because a single key that silences a live show is "
            "a single key away from silencing it by accident. One is allowed "
            "if you would rather. Ctrl+Space stops only the last sound, and "
            "always takes one press.")
        sizer.Add(self.stop_presses, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.stop_fade = wx.CheckBox(
            panel, label="Fade out &when stopping, instead of cutting")
        self.stop_fade.SetValue(bool(getattr(self.board, "stop_fade", True)))
        self.stop_fade.SetToolTip(
            "A quarter of a second, so a stop does not click. Turn it off for "
            "an instant cut, which is what you want if you are riding a mixer "
            "or a fader in a DAW.")
        sizer.Add(self.stop_fade, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        duck_label = self._label(panel, sizer, "Duck depth in de&cibels")
        self.duck_db = wx.Slider(panel, value=int(round(self.board.duck_db)),
                                 minValue=-24, maxValue=0,
                                 style=wx.SL_HORIZONTAL)
        self.duck_db.SetName("Duck depth in decibels")
        sizer.Add(self.duck_db, 0, wx.EXPAND | wx.ALL, 10)

        # Duck while talking, feedback 44. A second dip under the open
        # microphone's, never instead of it, so it sits right under the depth
        # it adds to. A spin box rather than a slider, because a wx slider
        # reads its value out as a percentage.
        self.talk_duck = wx.CheckBox(
            panel, label="Duck &further while I am talking")
        self.talk_duck.SetValue(bool(getattr(self.board, "talk_duck", False)))
        self.talk_duck.SetToolTip(
            "While your microphone is on the music is already ducked. With "
            "this on it goes further down while your voice is coming through, "
            "and back up to the ducked level a moment after you stop.")
        sizer.Add(self.talk_duck, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)
        talk_row = wx.BoxSizer(wx.HORIZONTAL)
        # One set of words for the label and the name. The edit box that
        # takes focus is named by the label in front of it, not by
        # name_field, which names only the arrows (Jessica, 24 November
        # 2026), so two different phrasings were two different controls.
        talk_label = wx.StaticText(panel,
                                   label="By &how much further, in decibels")
        talk_row.Add(talk_label, 0, wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        self.talk_duck_db = wx.SpinCtrl(
            panel, min=int(C.MIN_TALK_DUCK_DB), max=int(C.MAX_TALK_DUCK_DB),
            initial=int(round(getattr(self.board, "talk_duck_db",
                                      C.DEFAULT_TALK_DUCK_DB))))
        name_field(self.talk_duck_db, "By how much further, in decibels")
        talk_row.Add(self.talk_duck_db, 0)
        sizer.Add(talk_row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # The slider was fully draggable while ducking was switched off: a
        # control that looks alive and does nothing. The same goes for the
        # second dip, which does nothing at all without the first. And each
        # LABEL goes with its control: an enabled label's access key lands
        # on the next control that is enabled, so with Duck further off,
        # Alt+H went to Fade beds in.
        def ducking_follows(_event=None):
            on = self.duck_on.GetValue()
            further = on and self.talk_duck.GetValue()
            for control in (duck_label, self.duck_db):
                control.Enable(on)
            self.talk_duck.Enable(on)
            for control in (talk_label, self.talk_duck_db):
                control.Enable(further)

        ducking_follows()
        self.duck_on.Bind(
            wx.EVT_CHECKBOX, lambda e: (ducking_follows(), e.Skip()))
        self.talk_duck.Bind(
            wx.EVT_CHECKBOX, lambda e: (ducking_follows(), e.Skip()))

        # How a bed enters and leaves.
        #
        # Brian Hartgen, on 2.2.1: a bed that eases in cannot be used on air.
        # He cues a bed on its first beat, and 350 ms of ramp eats exactly the
        # thing he cued. It was a constant; it is a setting now, zero
        # included, because "play it as it was recorded" is a legitimate
        # answer and there was no way to ask for it.
        self._label(panel, sizer, "Music bed fades, in seconds")
        self._note(panel, sizer,
                   "Zero starts and stops a bed exactly where the file does.\n"
                   "Sounds and drops are unaffected; they have never faded.")

        grid = wx.FlexGridSizer(2, 2, 6, 10)
        self.fade_in_ctrl = self._fade_spin(
            panel, grid, "Fade beds &in, seconds", "Bed fade in, seconds",
            getattr(self.board, "bed_fade_in", C.FADE_IN_BED),
            "How long a bed takes to reach full level. Zero means it starts "
            "at full level on its first sample.")
        self.fade_out_ctrl = self._fade_spin(
            panel, grid, "Fade beds ou&t, seconds", "Bed fade out, seconds",
            getattr(self.board, "bed_fade_out", C.FADE_OUT_BED),
            "How long a bed takes to fall away when you stop it. Escape "
            "still stops everything quickly, whatever this says.")
        sizer.Add(grid, 0, wx.EXPAND | wx.ALL, 10)

    def _build_playlist_tab(self):
        panel, sizer = self._page("Playlist")

        # The crossfade also has a box under the running order, where it is
        # used most, but somebody looking for "how long do songs overlap"
        # looks in settings. Two views of one number.
        self._label(panel, sizer, "Crossfade")
        self._note(panel, sizer,
                   "How long one song overlaps the next. The next song starts\n"
                   "this many seconds before the one playing ends, so every\n"
                   "start time in the running order moves when you change it.\n"
                   "Zero means each song plays right out before the next.")

        row = wx.BoxSizer(wx.HORIZONTAL)
        row.Add(wx.StaticText(panel, label="Cross&fade, seconds"), 0,
                wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        self.crossfade_ctrl = wx.SpinCtrlDouble(
            panel, min=0.0, max=C.MAX_CROSSFADE, inc=0.5,
            initial=float(getattr(self.board.playlist, "crossfade",
                                  C.DEFAULT_CROSSFADE)))
        self.crossfade_ctrl.SetDigits(1)
        name_field(self.crossfade_ctrl, "Playlist crossfade, seconds")
        self.crossfade_ctrl.SetToolTip(
            "The same box that sits under the running order. A single track "
            "can be given a crossfade of its own from its right-click menu.")
        row.Add(self.crossfade_ctrl, 0)
        sizer.Add(row, 0, wx.ALL, 10)

        # The end of track cue. A sighted presenter watches a clock count
        # down; this is that clock, for anybody who cannot.
        self._label(panel, sizer, "Before a track ends")
        self._note(panel, sizer,
                   "A short beep to tell you a playlist track is nearly over,\n"
                   "so you know when to be ready. You hear it on What I\n"
                   "listen on, on the Microphone tab, so with headphones\n"
                   "chosen there it stays out of the show.")

        self.warn_on = wx.CheckBox(
            panel, label="&Beep before a playlist track ends")
        self.warn_on.SetName("Beep before a playlist track ends")
        self.warn_on.SetValue(bool(getattr(self.board, "warn_before_end",
                                           C.DEFAULT_WARN_BEFORE_END)))
        sizer.Add(self.warn_on, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        warn_row = wx.BoxSizer(wx.HORIZONTAL)
        warn_row.Add(wx.StaticText(panel, label="How &many seconds before"), 0,
                     wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        self.warn_seconds_ctrl = wx.SpinCtrl(
            panel, min=int(C.MIN_WARN_SECONDS), max=int(C.MAX_WARN_SECONDS),
            initial=int(round(getattr(self.board, "warn_seconds",
                                      C.DEFAULT_WARN_SECONDS))))
        name_field(self.warn_seconds_ctrl, "Seconds before the end to beep")
        self.warn_seconds_ctrl.SetToolTip(
            "How long before a track's music stops the beep sounds. Ten is a "
            "usual answer. Nothing shorter than this plus a second gets one, "
            "so a short ident does not beep the moment it starts.")
        warn_row.Add(self.warn_seconds_ctrl, 0)
        sizer.Add(warn_row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # Which sound, and how loud. Both play as you change them, because
        # the only useful answer to "is this loud enough over a song" is
        # hearing it, and a picker you have to close the window to audition
        # is a picker nobody adjusts twice.
        sound_row = wx.BoxSizer(wx.HORIZONTAL)
        sound_row.Add(wx.StaticText(panel, label="Which s&ound"), 0,
                      wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        self.cue_sound = wx.Choice(
            panel, choices=[label for _key, label in C.CUE_SOUNDS])
        name_field(self.cue_sound, "Which sound")
        current = getattr(self.board, "cue_sound", C.DEFAULT_CUE_SOUND)
        self.cue_sound.SetSelection(
            C.CUE_SOUND_KEYS.index(current)
            if current in C.CUE_SOUND_KEYS else 0)
        self.cue_sound.SetToolTip(
            "Each one is a different shape rather than a different note, so "
            "you can tell them apart over music. You hear each as you "
            "choose it.")
        self.cue_sound.Bind(wx.EVT_CHOICE, self._on_cue_changed)
        sound_row.Add(self.cue_sound, 1, wx.EXPAND | wx.RIGHT, 8)
        try_it = wx.Button(panel, label="&Hear it")
        try_it.Bind(wx.EVT_BUTTON, self._on_cue_changed)
        sound_row.Add(try_it, 0)
        sizer.Add(sound_row, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self._label(panel, sizer, "How &loud the warning is, in decibels")
        # No SL_LABELS. That style builds the slider's own min, max and value
        # statics as children, and MSAA hands a screen reader the last static
        # created before the control: with it on, this announced itself as
        # "-6". The value is read out as you move it anyway, which is the
        # part that matters.
        self.cue_level = wx.Slider(
            panel, value=int(round(getattr(self.board, "cue_level_db",
                                           C.CUE_LEVEL_DB))),
            minValue=int(C.MIN_CUE_LEVEL_DB), maxValue=int(C.MAX_CUE_LEVEL_DB),
            style=wx.SL_HORIZONTAL)
        self.cue_level.SetName("How loud the warning is, in decibels")
        self.cue_level.SetToolTip(
            "Zero is as loud as it goes. The warning is a cue for you, not "
            "part of the show, so it never reaches the stream.")
        self.cue_level.Bind(wx.EVT_SCROLL_CHANGED, self._on_cue_changed)
        self.cue_level.Bind(wx.EVT_SLIDER, self._on_cue_changed)
        sizer.Add(self.cue_level, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM,
                  10)

        for control in (self.warn_seconds_ctrl, self.cue_sound, try_it,
                        self.cue_level):
            control.Enable(self.warn_on.GetValue())
        self._warn_controls = (self.warn_seconds_ctrl, self.cue_sound, try_it,
                               self.cue_level)
        self.warn_on.Bind(wx.EVT_CHECKBOX, self._on_warn_toggled)

    def _on_warn_toggled(self, event):
        for control in getattr(self, "_warn_controls", ()):
            control.Enable(event.IsChecked())
        event.Skip()

    @property
    def cue_sound_key(self):
        return C.CUE_SOUND_KEYS[max(0, self.cue_sound.GetSelection())]

    @property
    def cue_level_db(self):
        return float(self.cue_level.GetValue())

    def _on_cue_changed(self, event=None):
        """Play the cue as it is chosen, out of the monitor, as it will be."""
        mixer = getattr(self.GetParent(), "mixer", None)
        if mixer is not None:
            try:
                mixer.play_cue(self.cue_sound_key, self.cue_level_db)
            except Exception:
                pass
        if event is not None:
            event.Skip()

    def _build_mic_tab(self):
        panel, sizer = self._page("Microphone")

        self._label(panel, sizer, "&Microphone")
        self.mic_choices = ["System default"] + [
            "%s - %s" % (d["name"], d["hostapi"]) for d in self.mic_devices]
        self.mic_device = wx.Choice(panel, choices=self.mic_choices)
        self.mic_device.SetName("Microphone")
        self.mic_device.SetSelection(self._mic_selection())
        sizer.Add(self.mic_device, 0, wx.EXPAND | wx.ALL, 10)

        self._note(panel, sizer,
                   "Ctrl+M turns the microphone on and off. While it is on,\n"
                   "and ducking is on, the beds and the playlist duck out of\n"
                   "the way, and they come back up the moment you turn it off.")

        # Which side of a stereo input the voice is on. A headset is mono
        # and this never matters; a hardware mixer feeding a line input puts
        # the voice on one channel, and taking the other one is silence.
        # JamminJerry, 4 September 2026: "I can't get my microphone from my
        # mixer on the air though."
        self._label(panel, sizer, "Which &channel the voice is on")
        self.mic_channel = wx.Choice(
            panel, choices=[label for _key, label in C.MIC_CHANNELS])
        name_field(self.mic_channel, "Which channel the voice is on")
        current = getattr(self.board, "mic_channel", C.DEFAULT_MIC_CHANNEL)
        self.mic_channel.SetSelection(
            C.MIC_CHANNEL_KEYS.index(current)
            if current in C.MIC_CHANNEL_KEYS else 0)
        self.mic_channel.SetToolTip(
            "Only matters for a stereo input, such as a hardware mixer on a "
            "line in. If you can see the level moving but hear nothing, this "
            "is usually why. Two people on one interface, one on each input, "
            "want Both, always mixed, so neither jumps in level when they "
            "start to talk.")
        sizer.Add(self.mic_channel, 0, wx.EXPAND | wx.ALL, 10)

        self._label(panel, sizer, "&Gain in decibels")
        self.mic_gain = wx.Slider(
            panel, value=int(round(self.board.mic_gain_db)),
            minValue=int(C.MIN_MIC_GAIN_DB), maxValue=int(C.MAX_MIC_GAIN_DB),
            style=wx.SL_HORIZONTAL)
        self.mic_gain.SetName("Microphone gain in decibels")
        self.mic_gain.SetToolTip(
            "Zero is the microphone as Windows gives it to us. Raise it for a "
            "quiet headset, lower it for a hot one.")
        sizer.Add(self.mic_gain, 0, wx.EXPAND | wx.ALL, 10)

        # "What I listen on", and the O it has always had. It was "Hear
        # yourself through", and it chooses far more than that: the beep
        # before a track ends, the sounds you audition and, on a card of its
        # own, the whole show. The box below keeps its words and its H.
        self._label(panel, sizer, "What I listen &on")
        self.monitor_choices = ["Same as the soundboard"] + [
            "%s - %s" % (d["name"], d["hostapi"]) for d in self.devices]
        self.mic_output = wx.Choice(panel, choices=self.monitor_choices)
        # The same words as the label in front of it, which is what a
        # screen reader actually reads. Two names for one control is
        # how a codebase loses track of what a listener hears.
        self.mic_output.SetName("What I listen on")
        self.mic_output.SetSelection(self._monitor_selection())
        self.mic_output.SetToolTip(
            "Usually your headphones. Choose a card and the whole show plays "
            "on it as well as on the main output, with what is only for you: "
            "the beep before a track ends, the sounds you audition and, when "
            "you hear yourself, your own voice. Same as the soundboard keeps "
            "all of it on the main output.")
        sizer.Add(self.mic_output, 0, wx.EXPAND | wx.ALL, 10)

        # "There" is What I listen on, right above it. "Through the output"
        # did not say which, and the main output is on another page.
        self.mic_monitor = wx.CheckBox(
            panel, label="&Hear my own voice there (headphones only)")
        self.mic_monitor.SetValue(bool(self.board.mic_monitor))
        self.mic_monitor.SetToolTip(
            "On headphones this is how you know you are live. On speakers it "
            "is a feedback loop, which is why it is off to begin with.")
        sizer.Add(self.mic_monitor, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # Whether you are in the show at all. It sat on Audio streaming as
        # "Put the microphone on air", saved per station, and it also decides
        # both recordings and the send, so somebody who only records or only
        # sends never found it. Here, beside hearing yourself, which is the
        # other half of the same question. Still the board's stream_mic,
        # still saved with a station, still the I it had: _stream_controls
        # fills it when a station loads and Cancel puts the board back.
        # "Other programs", not "the send": that is this app's own word for
        # it, and a label is read by people who have not learned it yet.
        self.stream_mic = wx.CheckBox(
            panel,
            label="Send my m&icrophone to streams, recordings and other "
                  "programs")
        self.stream_mic.SetValue(bool(self.board.stream_mic))
        self.stream_mic.SetToolTip(
            "Separate from hearing yourself. With this on your voice goes "
            "into the stream, both recordings and what is sent to other "
            "programs whenever the microphone is open, whether or not you "
            "are monitoring. Off, you still hear yourself and nobody else "
            "does. A saved station remembers it.")
        sizer.Add(self.stream_mic, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        sizer.Add(wx.StaticText(panel, label=self._mic_status_text()), 0,
                  wx.ALL, 10)

    def _build_voice_tab(self):
        """The microphone chain, as a list rather than a wall of knobs.

        Every processor here has four or five numbers, and laid out as
        controls that is thirty boxes to tab past to reach the one you want.
        As a list it is one thing to arrow down and one thing to arrow across,
        which is both faster to use and far less to hear.

        The same list shows a VST3 plugin's parameters, because a plugin
        describes its knobs in exactly the same terms. A plugin whose window
        no screen reader can read becomes a list that any screen reader can.
        """
        panel, sizer = self._page("Voice")
        self.chain = getattr(self.mic, "chain", None) if self.mic else None
        # Everything on this tab changes the chain that is RUNNING, because a
        # compressor you cannot hear while you set it is a compressor set by
        # guesswork. That makes Cancel a promise this has to keep, so the
        # whole state is written down here and put back if Cancel is what
        # gets pressed.
        self._voice_before = None
        if self.chain is not None:
            self._voice_before = {
                "settings": dict(self.chain.settings),
                "enabled": bool(self.chain.enabled),
                "plugin": self.chain.plugin,
                "plugin_path": self.chain.plugin_path,
                "plugin_values": self.chain.plugin_values(),
            }

        if not dsp.available():
            self._note(panel, sizer,
                       "Voice processing is not installed in this copy.")
            self.voice_list = wx.ListCtrl(panel, style=wx.LC_REPORT)
            self.voice_list.SetName("Voice processing")
            sizer.Add(self.voice_list, 1, wx.EXPAND | wx.ALL, 10)
            return

        self.voice_on = wx.CheckBox(
            panel, label="Process the &microphone")
        self.voice_on.SetValue(bool(self.chain.enabled) if self.chain else True)
        self.voice_on.SetToolTip(
            "Off passes your voice through untouched. The quickest way to "
            "hear what the chain is doing is to turn it off and on while you "
            "talk.")
        # Live, like everything else on this tab. It used to wait for OK,
        # which made the one control whose whole purpose is an A against a B
        # the one control you could not hear.
        self.voice_on.Bind(wx.EVT_CHECKBOX, self._on_voice_enabled)
        sizer.Add(self.voice_on, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        self._label(panel, sizer, "&Settings")
        self.voice_list = wx.ListCtrl(
            panel, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
            size=(-1, 260))
        self.voice_list.SetName("Voice processing settings")
        self.voice_list.InsertColumn(0, "Setting", width=260)
        self.voice_list.InsertColumn(1, "Value", width=140)
        self.voice_list.SetToolTip(
            "Up and down to choose a setting, left and right to change it. "
            "Hold shift with left or right for a bigger step.")
        self.voice_list.Bind(wx.EVT_KEY_DOWN, self._on_voice_key)
        sizer.Add(self.voice_list, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self._note(panel, sizer,
                   "Left and right change the setting you are on. Hold shift "
                   "for a bigger step.")

        row = wx.BoxSizer(wx.HORIZONTAL)
        self._label(panel, sizer, "&Plugin")
        self._plugin_paths = [None] + [path for _name, path in vst.installed()]
        names = ["None"] + [name for name, _path in vst.installed()]
        self.voice_plugin = wx.Choice(panel, choices=names)
        name_field(self.voice_plugin, "Plugin")
        # By PATH, not by name. Two plugins can share a name, and the one that
        # is loaded is the one on disk at that path.
        loaded = getattr(self.chain, "plugin_path", None) if self.chain else None
        self.voice_plugin.SetSelection(
            self._plugin_paths.index(loaded)
            if loaded in self._plugin_paths else 0)
        self.voice_plugin.SetToolTip(
            "A VST3 effect, added after the compressor and before the "
            "limiter. Its own window is never opened; its settings appear in "
            "the list above.")
        self.voice_plugin.Bind(wx.EVT_CHOICE, self._on_voice_plugin)
        row.Add(self.voice_plugin, 1, wx.EXPAND | wx.RIGHT, 8)
        save = wx.Button(panel, label="Save prese&t...")
        save.Bind(wx.EVT_BUTTON, self._on_voice_save_preset)
        row.Add(save, 0, wx.RIGHT, 8)
        load = wx.Button(panel, label="Open p&reset...")
        load.Bind(wx.EVT_BUTTON, self._on_voice_load_preset)
        row.Add(load, 0)
        sizer.Add(row, 0, wx.EXPAND | wx.ALL, 10)

        self._refresh_voice()

    # ------------------------------------------------------------- voice --
    def _voice_parameters(self):
        """The chain's own settings, then the plugin's, in one list."""
        if self.chain is None:
            return []
        params = list(self.chain.parameters())
        # Through the chain, so every read and write of a plugin parameter is
        # taken under the same lock the audio thread uses.
        params.extend(self.chain.plugin_parameters())
        return params

    def _refresh_voice(self, keep=0):
        if self.chain is None:
            return
        self._voice_params = self._voice_parameters()
        self.voice_list.DeleteAllItems()
        for row, param in enumerate(self._voice_params):
            self.voice_list.InsertItem(row, param.label)
            self.voice_list.SetItem(row, 1, param.spoken())
        if self._voice_params:
            keep = max(0, min(keep, len(self._voice_params) - 1))
            self.voice_list.Select(keep)
            self.voice_list.Focus(keep)

    def _on_voice_key(self, event):
        """Left and right adjust; everything else is the list's own."""
        key = event.GetKeyCode()
        # Page up and page down are left alone, because in a list of sixty
        # settings they are how you get around, and taking them to mean
        # "bigger step" costs more than it gives. Shift with an arrow is the
        # bigger step instead, on the same axis as the ordinary one.
        steps = {wx.WXK_LEFT: -1, wx.WXK_RIGHT: 1}.get(key)
        if steps is None:
            event.Skip()
            return
        if event.ShiftDown():
            steps *= 10
        row = self.voice_list.GetFirstSelected()
        if row < 0 or row >= len(getattr(self, "_voice_params", [])):
            event.Skip()
            return
        param = self._voice_params[row]
        param.nudge(steps)
        self.voice_list.SetItem(row, 1, param.spoken())
        # Spoken as an answer, because the list will not say a value that
        # changed under it and this is the whole point of the screen.
        self._say_voice(param.describe())

    def _on_voice_enabled(self, _event):
        if self.chain is None:
            return
        self.chain.enabled = self.voice_on.GetValue()
        self._say_voice("Processing on" if self.chain.enabled
                        else "Processing off. The settings below are kept.")

    def _say_voice(self, text):
        frame = self.GetParent()
        speak = getattr(frame, "announce_answer", None)
        if speak is not None:
            speak(text)

    def _on_voice_plugin(self, _event):
        """Load, or unload, the VST3 in the chain."""
        if self.chain is None:
            return
        picked = self.voice_plugin.GetSelection()
        choice = self.voice_plugin.GetStringSelection()
        path = (self._plugin_paths[picked]
                if 0 <= picked < len(self._plugin_paths) else None)
        if path is None:
            self.chain.set_plugin(None)
            self._refresh_voice()
            self._say_voice("No plugin")
            return
        wx.BeginBusyCursor()
        try:
            plugin = vst.load(path)
        except vst.LoadFailed as exc:
            self._say_voice(str(exc))
            self.voice_plugin.SetSelection(0)
            return
        finally:
            wx.EndBusyCursor()
        self.chain.set_plugin(plugin, path)
        self._refresh_voice()
        self._say_voice("%s loaded, %d settings"
                        % (choice, len(self.chain.plugin_parameters())))

    def _on_voice_save_preset(self, _event):
        plugin = getattr(self.chain, "plugin", None) if self.chain else None
        if plugin is None:
            self._say_voice("Load a plugin first")
            return
        with wx.FileDialog(self, "Save this plugin's settings",
                           wildcard="Drop Deck preset (*.json)|*.json",
                           style=wx.FD_SAVE | wx.FD_OVERWRITE_PROMPT) as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return
            path = dialog.GetPath()
        try:
            vst.save_preset(plugin, path, lock=self.chain._lock)
        except OSError as exc:
            self._say_voice("Could not save it: %s" % exc)
            return
        self._say_voice("Saved")

    def _on_voice_load_preset(self, _event):
        plugin = getattr(self.chain, "plugin", None) if self.chain else None
        if plugin is None:
            self._say_voice("Load a plugin first")
            return
        with wx.FileDialog(self, "Open a preset",
                           wildcard="Drop Deck preset (*.json)|*.json",
                           style=wx.FD_OPEN | wx.FD_FILE_MUST_EXIST) as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return
            path = dialog.GetPath()
        try:
            restored = vst.load_preset(plugin, path,
                                       lock=self.chain._lock)
        except (OSError, ValueError) as exc:
            self._say_voice("Could not open it: %s" % exc)
            return
        self._refresh_voice(self.voice_list.GetFirstSelected())
        self._say_voice("%d settings restored" % restored)

    def restore_stream(self):
        """Put the board's live stream settings back, as Cancel promises."""
        before = getattr(self, "_stream_before", None)
        if not before:
            return False
        changed = any(getattr(self.board, field) != value
                      for field, value in before.items())
        for field, value in before.items():
            setattr(self.board, field, value)
        return changed

    def restore_voice(self):
        """Put the voice chain back the way this window found it.

        Called when the window is cancelled. Every other tab collects its
        answers and hands them over on OK, so cancelling them costs nothing;
        this one has been changing the live chain all along so that the
        presenter can hear what they are doing, and without this Cancel meant
        "keep the changes but do not save them", which is the worst of both.
        """
        before = getattr(self, "_voice_before", None)
        if before is None or self.chain is None:
            return False
        changed = (dict(self.chain.settings) != before["settings"]
                   or bool(self.chain.enabled) != before["enabled"]
                   or self.chain.plugin is not before["plugin"])
        self.chain.enabled = before["enabled"]
        self.chain.update(before["settings"])
        if self.chain.plugin is not before["plugin"]:
            self.chain.set_plugin(before["plugin"], before["plugin_path"])
        if before["plugin"] is not None and before["plugin_values"]:
            try:
                vst.apply(before["plugin"], before["plugin_values"],
                          self.chain._lock)
            except Exception:
                pass
        return changed

    def _build_onair_tab(self):
        """What the listener gets, and how loud songs and sounds are.

        Next to Voice, because it is the same idea for the whole show: the
        voice tab shapes the microphone, this one shapes what goes out. It
        reaches the stream, both recordings and the send, and never your own
        output, so a key sounds exactly as soon as it always did.
        """
        panel, sizer = self._page("On air sound")
        board = self.board
        # Worded as the Voice page's "Process the &microphone" is, for the
        # show. A check box says on or off itself, so "On air sound on" put
        # a state in the label that the tick then contradicted when off.
        self.onair_on = wx.CheckBox(panel, label="Process the &on air sound")
        self.onair_on.SetValue(bool(getattr(board, "onair_on", False)))
        self.onair_on.SetToolTip(
            "Evens out the music and holds its peaks to a ceiling, on the "
            "stream, in recordings and in the send. Alt+Shift+P turns it off "
            "and on for a moment, to compare.")
        sizer.Add(self.onair_on, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        even_label = wx.StaticText(panel, label="&Even out the music")
        row.Add(even_label, 0, wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        self.onair_even = wx.Choice(
            panel, choices=[label for _key, label in C.ONAIR_EVEN_CHOICES])
        name_field(self.onair_even, "Even out the music")
        keys = [key for key, _label in C.ONAIR_EVEN_CHOICES]
        current = getattr(board, "onair_even", C.DEFAULT_ONAIR_EVEN)
        self.onair_even.SetSelection(keys.index(current)
                                     if current in keys else 1)
        self.onair_even.SetToolTip(
            "Gentle brings a quiet song up and a loud one down over a few "
            "seconds. Firm does it about twice as fast and from further "
            "away. Off leaves the music as it is and keeps only the ceiling.")
        row.Add(self.onair_even, 1, wx.EXPAND)
        sizer.Add(row, 0, wx.EXPAND | wx.ALL, 10)

        # A spin box in decibels, never a slider: a wx slider is read out
        # as a percentage, and a ceiling of "83 per cent" means nothing.
        row = wx.BoxSizer(wx.HORIZONTAL)
        ceiling_label = wx.StaticText(panel,
                                      label="&Never louder than, in dBFS")
        row.Add(ceiling_label, 0, wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        self.onair_ceiling = wx.SpinCtrlDouble(
            panel, min=C.MIN_ONAIR_CEILING_DB, max=C.MAX_ONAIR_CEILING_DB,
            inc=0.5, initial=float(getattr(board, "onair_ceiling_db",
                                           C.DEFAULT_ONAIR_CEILING_DB)))
        self.onair_ceiling.SetDigits(1)
        name_field(self.onair_ceiling, "Never louder than, in dBFS")
        # Only what was measured. Jackson, 24 November 2026: with Even out the
        # music off, peaks up to 0.32 dB over the ceiling, and bright noise
        # at a ceiling of minus 2 came out at -1.14 dBTP on Gentle and -1.41
        # on Firm. "The loudest any moment of the show can be" was untrue.
        self.onair_ceiling.SetToolTip(
            "The ceiling for the show's peaks, between the samples as well. "
            "Ordinary music stays under it with Even out the music on Gentle "
            "or Firm; with it Off, or with hard material such as noise, the "
            "loudest moments can still come out up to about a decibel over. "
            "Minus two leaves room for MP3 and AAC, which come back out "
            "louder than they went in; Firm starts at minus three, because "
            "music limited hard all the time can still go a little over.")
        row.Add(self.onair_ceiling, 0)
        sizer.Add(row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # Labels with their controls, or Alt+E and Alt+N, with the on air
        # sound off, landed on Match the loudness. See ducking_follows.
        def follows(_event=None):
            on = self.onair_on.GetValue()
            for control in (even_label, self.onair_even, ceiling_label,
                            self.onair_ceiling):
                control.Enable(on)

        # Firm starts at minus three and the others at minus two. A ceiling
        # still at the default of the mode being left moves with the mode;
        # one the user chose stays where they put it.
        self._onair_mode = self._onair_key()

        def moved(event):
            was, now = self._onair_mode, self._onair_key()
            self._onair_mode = now
            ceiling = C.default_onair_ceiling(now)
            if (was != now and abs(float(self.onair_ceiling.GetValue())
                                   - C.default_onair_ceiling(was)) < 0.01
                    and abs(ceiling - C.default_onair_ceiling(was)) >= 0.01):
                self.onair_ceiling.SetValue(ceiling)
                # Said, queued behind the screen reader's reading of the
                # choice: a box you are not on changed under you. It moved
                # from minus 2 to minus 3 without a word (Jessica, 24
                # November 2026).
                say = getattr(self.GetParent(), "announce", None)
                if callable(say):
                    say("Never louder than is now minus %g" % abs(ceiling),
                        interrupt=False)
            event.Skip()

        self.onair_even.Bind(wx.EVT_CHOICE, moved)

        follows()
        self.onair_on.Bind(wx.EVT_CHECKBOX, lambda e: (follows(), e.Skip()))

        self._label(panel, sizer, "Songs and sounds")
        # "for you and on air" in the label: unlike everything else on this
        # page it changes what you hear, and that was in the tooltip only.
        self.match_loudness = wx.CheckBox(
            panel, label="&Match the loudness of songs and sounds, for you "
                         "and on air")
        self.match_loudness.SetValue(bool(getattr(board, "match_loudness",
                                                  False)))
        self.match_loudness.SetToolTip(
            "Each song and sound is measured once, in the background, and "
            "played at a level that matches the rest. A level you set on a "
            "pad yourself always wins, 0 dB included. This changes what "
            "you hear as well as what goes out.")
        sizer.Add(self.match_loudness, 0, wx.ALL, 10)

    def _onair_key(self):
        keys = [key for key, _label in C.ONAIR_EVEN_CHOICES]
        chosen = self.onair_even.GetSelection()
        return keys[chosen] if 0 <= chosen < len(keys) else C.DEFAULT_ONAIR_EVEN

    @property
    def onair_settings(self):
        """What the On air sound tab says, as board fields."""
        return {"onair_on": bool(self.onair_on.GetValue()),
                "onair_even": self._onair_key(),
                "onair_ceiling_db": float(self.onair_ceiling.GetValue()),
                "match_loudness": bool(self.match_loudness.GetValue())}

    def _build_stream_tab(self):
        """Where the show goes, and a button that proves it before air.

        Every field here is one somebody has to be told by whoever runs the
        server, so the labels use the words a station uses rather than the
        words the protocol uses. The Test button exists because the only
        moment a broadcaster finds out a password is wrong should not be the
        moment the show starts.
        """
        panel, sizer = self._page("Audio streaming")

        # More than one station, because Tony runs two and retyping an
        # address, a mount and a password to move between them is the kind of
        # friction that means you stop bothering.
        self._label(panel, sizer, "&Saved stations")
        row = wx.BoxSizer(wx.HORIZONTAL)
        self.stream_picker = wx.Choice(panel, choices=self._station_choices())
        self.stream_picker.SetName("Saved stations")
        self.stream_picker.SetToolTip(
            "Pick one to load its settings. Save this station remembers "
            "whatever is in the boxes below under the station name.")
        self.stream_picker.Bind(wx.EVT_CHOICE, self._on_pick_station)
        row.Add(self.stream_picker, 1, wx.EXPAND | wx.RIGHT, 8)
        save = wx.Button(panel, label="Sa&ve this station")
        save.Bind(wx.EVT_BUTTON, self._on_save_station)
        row.Add(save, 0, wx.RIGHT, 8)
        forget = wx.Button(panel, label="For&get it")
        forget.Bind(wx.EVT_BUTTON, self._on_forget_station)
        row.Add(forget, 0)
        sizer.Add(row, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        grid = wx.FlexGridSizer(2, 8, 12)
        grid.AddGrowableCol(1, 1)

        def field(label, build, name, tip=""):
            """A labelled box. The LABEL IS BUILT FIRST, and that matters.

            MSAA gives a screen reader the static text that precedes a control
            in creation order, which is the order things were constructed and
            not the order they were added to the sizer. Building the control
            first and the label after labels every field with the one above
            it: NVDA read this tab's password box as "User name" and its
            format box as "Password".

            It takes a function rather than a finished control so that it
            cannot be called the wrong way round again.
            """
            grid.Add(wx.StaticText(panel, label=label), 0,
                     wx.ALIGN_CENTER_VERTICAL)
            control = build()
            # name_field rather than SetName: a spin control's edit box needs
            # an accessible object of its own, and SetName is not the
            # accessible name on Windows.
            name_field(control, name)
            if tip:
                control.SetToolTip(tip)
            grid.Add(control, 0, wx.EXPAND)
            return control

        self.stream_server = field(
            "Se&rver",
            lambda: wx.Choice(panel, choices=[
                streamout.server_label(key) for key in C.STREAM_SERVER_ORDER]),
            "Server type",
            "Icecast covers almost everything, including the Liquidsoap "
            "harbor a station puts in front of it so a presenter can take "
            "over from the automation.")
        self.stream_server.SetSelection(
            C.STREAM_SERVER_ORDER.index(self.board.stream_server)
            if self.board.stream_server in C.STREAM_SERVER_ORDER else 0)

        self.stream_host = field(
            "A&ddress",
            lambda: wx.TextCtrl(panel, value=self.board.stream_host),
            "Address",
            "The name of the server, with no http in front of it.")

        self.stream_port = field(
            "&Port",
            lambda: wx.SpinCtrl(panel, min=1, max=65535,
                                initial=int(self.board.stream_port)),
            "Port",
            "The port listeners use. For SHOUTcast this is still the "
            "listening port; the app adds the one it needs for a source.")

        self.stream_mount = field(
            "&Mount point",
            lambda: wx.TextCtrl(panel, value=self.board.stream_mount),
            "Mount point",
            "The part after the address, such as /live. SHOUTcast does not "
            "use one.")

        self.stream_user = field(
            "&User name",
            lambda: wx.TextCtrl(panel, value=self.board.stream_user),
            "User name",
            "Almost always source. SHOUTcast ignores it.")

        self.stream_password = field(
            "Pass&word",
            lambda: wx.TextCtrl(panel, value=self.board.stream_password,
                                style=wx.TE_PASSWORD),
            "Password",
            "The source password for the server, not your listener password.")

        self.stream_format = field(
            "&Format",
            lambda: wx.Choice(panel, choices=[
                streamout.FORMATS[key]["label"]
                for key in C.STREAM_FORMAT_ORDER]),
            "Format",
            "MP3 plays everywhere. AAC sounds better for the same bandwidth "
            "and is what a lot of stations use. Ogg Opus is better again, if "
            "your server and your listeners take it.")
        self.stream_format.SetSelection(
            C.STREAM_FORMAT_ORDER.index(self.board.stream_format)
            if self.board.stream_format in C.STREAM_FORMAT_ORDER else 0)

        self.stream_bitrate = field(
            "&Bitrate",
            lambda: wx.Choice(panel, choices=[
                "%d kbps" % rate for rate in C.STREAM_BITRATES]),
            "Bitrate",
            "128 is plenty for speech and music together. Higher costs your "
            "listeners more data and your server more bandwidth.")
        self.stream_bitrate.SetSelection(
            C.STREAM_BITRATES.index(self.board.stream_bitrate)
            if self.board.stream_bitrate in C.STREAM_BITRATES else 2)

        self.stream_name = field(
            "Statio&n name",
            lambda: wx.TextCtrl(panel, value=self.board.stream_name),
            "Station name",
            "What listeners see as the name of the stream.")

        self.stream_stats = field(
            "Where listeners &connect",
            lambda: wx.TextCtrl(panel,
                                value=self.board.stream_stats_url),
            "Where listeners connect",
            "Only if your listeners are somewhere other than the address "
            "above, which they are whenever you stream into automation. "
            "Leave it empty and Drop Deck looks in the usual places.")

        sizer.Add(grid, 0, wx.EXPAND | wx.ALL, 10)

        # Check boxes carry their own label, so nothing above can steal it.
        # Their access keys still have to be unique. Whether the microphone
        # goes out is on the Microphone page now: it decides the recordings
        # and the send as well as the stream. See _build_mic_tab. Said where
        # the box used to be, for whoever comes looking for it here.
        self._note(panel, sizer, "Whether your microphone goes out is on the "
                                 "Microphone page")

        # The dialog itself carries a "do not ask again", so without this
        # that would be a one way door: no way back to the summary short of
        # editing the board file. Both keys ask: Alt+Shift+B goes through
        # the same toggle_stream as Ctrl+B, so the words say both.
        # "before going live", not "before Ctrl+B goes live": Alt+Shift+B
        # asks it too, and that was said only in the tooltip, which a
        # keyboard user never hears.
        self.ask_before_live = wx.CheckBox(
            panel, label="S&ay what is going out before going live")
        self.ask_before_live.SetValue(bool(self.board.ask_before_live))
        self.ask_before_live.SetToolTip(
            "Ctrl+B and Alt+Shift+B say where the show is going, what it is "
            "sending and whether your microphone is on the air, and wait for "
            "Enter. Turn it off and both go straight on the air; "
            "Ctrl+Shift+B still answers at any time.")
        sizer.Add(self.ask_before_live, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        self.stream_titles = wx.CheckBox(
            panel, label="Send the track &title to the server")
        self.stream_titles.SetValue(bool(self.board.stream_titles))
        self.stream_titles.SetToolTip(
            "Listeners see the artist and title of whatever the playlist is "
            "playing, taken from the file.")
        sizer.Add(self.stream_titles, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        # Feedback 39: which way round the station shows a song. A choice,
        # three of them, each with a song worked through, because "Artist -
        # Title" read aloud does not say which word is which. The keys are
        # the Mac's own (C.TITLE_FORMATS). Built after its label, for MSAA.
        self._label(panel, sizer, "Send s&ong titles as")
        self.title_format = wx.Choice(panel, choices=[
            C.TITLE_FORMAT_LABELS[key] for key in C.TITLE_FORMATS])
        name_field(self.title_format, "Send song titles as")
        chosen = getattr(self.board, "stream_title_format",
                         C.DEFAULT_TITLE_FORMAT)
        self.title_format.SetSelection(
            C.TITLE_FORMATS.index(chosen) if chosen in C.TITLE_FORMATS
            else 0)
        self.title_format.SetToolTip(
            "How your radio station shows the song that is playing, while "
            "Send the track title is ticked. Anything a song's file does not "
            "say, such as its album, is left out.")
        sizer.Add(self.title_format, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self.playlist_monitor_only = wx.CheckBox(
            panel, label="F7 and F8 change what I &hear, not what goes out")
        self.playlist_monitor_only.SetValue(
            bool(self.board.playlist_monitor_only))
        self.playlist_monitor_only.SetToolTip(
            "On, the playlist fader is a monitor control: turn the music down "
            "to hear your screen reader and listeners still get it at full "
            "level. Off, it is an ordinary fader and what you hear is what "
            "goes out.")
        sizer.Add(self.playlist_monitor_only, 0, wx.LEFT | wx.RIGHT | wx.TOP,
                  10)

        self.stream_public = wx.CheckBox(
            panel, label="&List this stream in public directories")
        self.stream_public.SetValue(bool(self.board.stream_public))
        sizer.Add(self.stream_public, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        test = wx.Button(panel, label="T&est the connection")
        test.SetToolTip(
            "Connects, says what happened, and disconnects again. Nothing is "
            "broadcast.")
        test.Bind(wx.EVT_BUTTON, self._on_test_stream)
        sizer.Add(test, 0, wx.ALL, 10)

        self._label(panel, sizer, "Test result")
        self.stream_result = wx.TextCtrl(
            panel, style=wx.TE_READONLY | wx.TE_MULTILINE, size=(-1, 60),
            value="Not tested yet.")
        self.stream_result.SetName("Test result")
        # Choosing a saved station fills these boxes by loading it INTO the
        # board, so without this Cancel left the board on whichever station
        # was last clicked. Saving or forgetting a station is a deliberate
        # act and stays; which one is current does not.
        # What Cancel restores. The picture fields are in here as well as the
        # stream ones, because picking a station assigns ALL of
        # STATION_FIELDS: without them, clicking a station and then Cancel
        # said "Nothing changed" and left the board pointing at another
        # station's camera, which the next Ctrl+B would then open.
        # EVERY field a station carries, copied rather than shared. A list
        # written out here missed the screen, the camera corner, the words on
        # the picture and the colours, so Cancel put back half a station.
        self._stream_before = {
            field: copy.deepcopy(getattr(self.board, field))
            for field in (set(STATION_FIELDS) | set(self._stream_controls()))}
        sizer.Add(self.stream_result, 0, wx.EXPAND | wx.LEFT | wx.RIGHT
                  | wx.BOTTOM, 10)
        self._refresh_stations()

    # ------------------------------------------------- RTMP and Icecast --
    def _current_server(self):
        return C.STREAM_SERVER_ORDER[max(0, self.stream_server.GetSelection())]

    def _loaded_key(self):
        """The saved stream key for the current station, if there is one.

        **`board.video_key` is part of the answer and leaving it out deleted
        keys.** It is the documented fallback for a machine whose credential
        store refused the write, and this read only the credential store,
        while `ui._stream_settings` reads `secrets.fetch(...) or
        board.video_key`. So on such a machine the box came up empty over a
        key that was really there, and the OK handler, seeing an empty box,
        did as it was told and forgot it. Opening Preferences to change
        anything at all, and pressing OK, destroyed the stream key.

        Both places read the same two things in the same order now, so the
        box always shows the key that is actually in force, and an empty box
        means what it says.

        **Both ask `preflight.video_key`**, which hands a kept key only to
        the server it was kept for. So a board pointing at another server
        shows an empty box, and its own Check my stream key cannot send the
        kept key there; an untouched empty box changes nothing on OK.
        """
        try:
            return preflight.video_key(self.board)[0]
        except Exception:
            return getattr(self.board, "video_key", "") or ""

    # ------------------------------------------------------ the video side --
    def _current_platform(self):
        return C.VIDEO_SERVER_ORDER[max(0, self.video_server.GetSelection())]

    def _on_platform_changed(self, event):
        if event is not None:
            event.Skip()
        self._apply_platform()

    def _apply_platform(self):
        """Follow the platform choice.

        YouTube and Facebook have exactly one ingest address each and there is
        nothing to be gained by making somebody type it, so it is filled in
        and locked. A custom RTMP server is the one where the address really
        is the user's.

        A platform's address is ALWAYS set, never merely defaulted. The box is
        disabled for YouTube and Facebook, so anything left in it from before
        is an address the user cannot correct and the platform will not
        accept. Going the other way, a platform address is cleared rather than
        left sitting there as if it were the user's own server.
        """
        kind = self._current_platform()
        self.video_key_page.Enable(kind in C.RTMP_KEY_PAGE)
        self._say_bitrate_advice(kind)
        warning = getattr(self, "live_warning", None)
        if warning is not None:
            if C.RTMP_GOES_LIVE_AT_ONCE.get(kind):
                # Careful, and honest about the part the app cannot see.
                # Auto start is a YouTube setting nothing here can read, and
                # a flat promise either way is wrong for half the users:
                # with it on there is no preview at all, and with it off the
                # stream sits waiting and the channel shows nothing, which
                # is the report that started all this.
                warning.SetLabel(
                    "Careful: with auto start on, pressing Ctrl+B puts you "
                    "live on YouTube straight away, with no preview, your "
                    "subscribers notified and the stream saved to your "
                    "channel. With auto start off, YouTube waits for you to "
                    "press Go live in your live control room.")
            elif kind == "facebook":
                warning.SetLabel(
                    "Facebook shows you a preview first. Nothing is posted "
                    "until you press Go Live Now in Live Producer.")
            elif kind == "restream":
                warning.SetLabel(
                    "Create the RTMP stream on the Restream website first, "
                    "then copy BOTH the address and the key it gives you: "
                    "the address here is only the usual one and yours may "
                    "differ. Restream passes the stream on to whichever "
                    "channels you have switched on there, so with them all "
                    "off nothing leaves Restream.")
            else:
                warning.SetLabel(
                    "What happens when you connect is up to whoever runs "
                    "the server.")
            warning.Wrap(560)
            warning.GetParent().Layout()
        # Each platform's address is remembered separately for as long as the
        # window is open. Without this, pasting the URL Restream gave you and
        # then looking at the YouTube entry threw your URL away, because
        # coming back found YouTube's address in the box and replaced it with
        # Restream's default. Typed work is not something a dropdown gets to
        # discard.
        previous = getattr(self, "_last_platform", None)
        if previous is not None and previous != kind:
            self._hosts[previous] = self.video_host.GetValue().strip()
        self._last_platform = kind

        remembered = self._hosts.get(kind, "")
        ingest = C.RTMP_INGEST.get(kind)
        if kind in C.RTMP_FIXED_ADDRESS:
            # Exactly one ingest, and it is not the user's to get wrong.
            self.video_host.SetValue(ingest)
        elif remembered:
            self.video_host.SetValue(remembered)
        elif ingest:
            self.video_host.SetValue(ingest)
        else:
            self.video_host.SetValue("")
        self.video_host.Enable(kind not in C.RTMP_FIXED_ADDRESS)

    def _say_bitrate_advice(self, kind=None):
        """Warn about a bitrate the platform will not like, before air.

        Facebook publishes real bounds and says missing them can end a
        broadcast. Finding that out mid show, unable to see the dashboard, is
        the situation this exists to prevent.
        """
        advice = getattr(self, "bitrate_advice", None)
        if advice is None:
            return
        try:
            settings = self.picture_settings
        except Exception:
            return
        text = streamout.bitrate_advice(
            kind or self._current_platform(),
            settings["video_width"], settings["video_height"],
            settings["video_fps"], settings["video_bitrate"])
        advice.SetLabel(text)
        advice.Wrap(560)
        advice.GetParent().Layout()

    def _on_how_to(self, _event):
        with StreamHelpDialog(self, self._current_platform()) as box:
            box.ShowModal()

    def _on_open_key_page(self, _event):
        kind = self._current_platform()
        url = C.RTMP_KEY_PAGE.get(kind)
        if not url:
            self._say_video("A custom server has no page to open. Your key "
                            "comes from whoever runs it.")
            return
        try:
            webbrowser.open(url)
        except Exception:
            self._say_video("The page could not be opened. It is %s" % url)
            return
        self._say_video(
            "Opened the %s page in your browser. Copy the stream key from "
            "there and paste it into Stream key."
            % streamout.server_label(kind))

    #: The boxes a saved station fills in, and what reads and writes each.
    def _stream_controls(self):
        return {
            "stream_server": (self.stream_server, "choice",
                              C.STREAM_SERVER_ORDER),
            "stream_host": (self.stream_host, "text", None),
            "stream_port": (self.stream_port, "spin", None),
            "stream_mount": (self.stream_mount, "text", None),
            "stream_user": (self.stream_user, "text", None),
            "stream_password": (self.stream_password, "text", None),
            "stream_format": (self.stream_format, "choice",
                              C.STREAM_FORMAT_ORDER),
            "stream_bitrate": (self.stream_bitrate, "index",
                               C.STREAM_BITRATES),
            "stream_name": (self.stream_name, "text", None),
            "stream_stats_url": (self.stream_stats, "text", None),
            "stream_public": (self.stream_public, "check", None),
            "stream_mic": (self.stream_mic, "check", None),
            "stream_titles": (self.stream_titles, "check", None),
        }

    def _station_choices(self):
        names = self.board.station_names()
        return names or ["No stations saved yet"]

    def _fill_stream_fields(self):
        """Put the board's live settings into the boxes."""
        for field, (control, kind, order) in self._stream_controls().items():
            value = getattr(self.board, field)
            if kind == "text":
                control.SetValue(value or "")
            elif kind == "spin":
                control.SetValue(int(value))
            elif kind == "check":
                control.SetValue(bool(value))
            elif kind == "choice":
                control.SetSelection(order.index(value) if value in order else 0)
            elif kind == "index":
                control.SetSelection(order.index(value) if value in order
                                     else len(order) // 2)

    def _on_air(self):
        """Is the show going out to a stream right now. Asked of the frame."""
        streaming = getattr(self.GetParent(), "streaming", None)
        try:
            return bool(streaming()) if callable(streaming) else False
        except Exception:
            return False

    def _off_air_first(self, change):
        """The sentence the On air menu says, for the same change made here."""
        key = getattr(self.GetParent(), "_destination_key", None)
        try:
            key = key(self.board.live_to) if callable(key) else "Ctrl+B"
        except Exception:
            key = "Ctrl+B"
        return "Come off air first, %s, then %s." % (key, change)

    def _on_pick_station(self, _event):
        name = self.stream_picker.GetStringSelection()
        if self._on_air():
            # The rule `_on_pick_station` on the frame keeps. A station loads
            # into the board at once, so picking one here swapped the server
            # and the destination under a live stream. The one in use is
            # left as it is, not reloaded over what is in the boxes.
            if name != self.board.stream_name:
                # What the list showed before, whatever it was. Looking the
                # live setup up by name picked the first station whenever the
                # setup on air had never been saved, and showed that one.
                self.stream_picker.SetSelection(
                    getattr(self, "_station_shown", 0))
                self._say_test(self._off_air_first("change station"))
            return
        mic_was = bool(self.stream_mic.GetValue())
        if not self.board.load_station(name):
            return
        self._station_shown = self.stream_picker.GetSelection()
        self._fill_stream_fields()
        # The key does not live in the station, so it is fetched by name.
        # `_loaded_key` rather than `secrets.fetch` alone, for the reason
        # written there: a key the credential store refused lives on the
        # board, and a box that does not show it is a box that deletes it.
        self._key_at_open = "".join(self._loaded_key().split())
        self.video_key.SetValue(self._key_at_open)
        self.video_server.SetSelection(
            C.VIDEO_SERVER_ORDER.index(self.board.video_server)
            if self.board.video_server in C.VIDEO_SERVER_ORDER else 0)
        self.video_name.SetValue(self.board.video_name or "")
        self.video_host.SetValue(self.board.video_host or "")
        self.live_to_video.SetValue(self.board.live_to == C.LIVE_TO_VIDEO)
        self._fill_picture_fields()
        self._apply_platform()
        # The box is on the Microphone page, out of sight from here.
        mic_now = bool(self.stream_mic.GetValue())
        self._say_test("Loaded %s.%s" % (
            name, "" if mic_now == mic_was
            else " %s." % station_mic_words(mic_now)))

    def _on_save_station(self, _event):
        """Remember what is in the boxes, under the station name."""
        settings = self.stream_settings
        if not settings["name"]:
            self._say_test("Give the station a name first, in Station name.")
            self.stream_name.SetFocus()
            return
        video = self.video_settings
        for field, value in (("video_server", video["server"]),
                             ("video_name", video["name"]),
                             ("video_host", video["host"]),
                             ("live_to", C.LIVE_TO_VIDEO if video["live"]
                              else C.LIVE_TO_AUDIO),
                             ("stream_server", settings["server"]),
                             ("stream_host", settings["host"]),
                             ("stream_port", settings["port"]),
                             ("stream_mount", settings["mount"]),
                             ("stream_user", settings["user"]),
                             ("stream_password", settings["password"]),
                             ("stream_format", settings["format"]),
                             ("stream_bitrate", settings["bitrate"]),
                             ("stream_name", settings["name"]),
                             ("stream_public", settings["public"]),
                             ("stream_mic", self.stream_mic.GetValue()),
                             ("stream_titles", self.stream_titles.GetValue())):
            setattr(self.board, field, value)
        for field, value in self.picture_settings.items():
            if field != "framing_level":     # app wide, not per station
                setattr(self.board, field, value)
        self.board.save_station()
        self._refresh_stations(settings["name"])
        server = video["server"]
        note = self._keep_key(settings["name"], video["key"],
                              host=(C.RTMP_INGEST[server]
                                    if server in C.RTMP_FIXED_ADDRESS
                                    else video["host"]),
                              changed=video["key_changed"])
        self._say_test("Saved %s.%s" % (settings["name"], note))

    def _keep_key(self, station, key, host="", changed=True):
        """Put the stream key somewhere better than the board file.

        Returns what to add to the spoken confirmation, because a key that
        could NOT be kept safely is something the user has to be told: it
        stays in the board file then, the way it always did, and a board file
        travels.

        Kept for `host`, the server beside it, and handed to no other. A box
        left EMPTY and untouched is not "forget it": it is left empty over a
        key kept for another server, which Save station must not delete.
        """
        if not key:
            if changed:
                secrets.forget(station)
            return ""
        if secrets.store(station, key, host=host):
            return " The stream key is in Windows Credential Manager."
        return (" The stream key could NOT be stored safely, so it is in "
                "your board file. Do not send that file to anybody.")

    def _on_forget_station(self, _event):
        name = self.stream_picker.GetStringSelection()
        if not self.board.forget_station(name):
            self._say_test("There is nothing saved by that name.")
            return
        # A forgotten station must not leave its key behind in the credential
        # store, where nothing would ever clean it up, UNLESS the setup in
        # use is that station: then the key is the one it is broadcasting
        # with, or will be, and forgetting the saved copy deleted it from
        # under a live show, so the next reconnect had no key (Mark).
        if name != (self.board.stream_name or ""):
            secrets.forget(name)
        self._refresh_stations()
        self._say_test("Forgot %s." % name)

    def _refresh_stations(self, select=None):
        names = self._station_choices()
        self.stream_picker.Set(names)
        wanted = select or self.stream_name.GetValue().strip()
        if wanted in names:
            self.stream_picker.SetSelection(names.index(wanted))
        elif self.board.station_names():
            # The setup in use was never saved as a station. Showing the
            # first saved one named a station that is not in use, and on air
            # that read as if the show were going there.
            self.stream_picker.SetSelection(wx.NOT_FOUND)
        else:
            self.stream_picker.SetSelection(0)     # "No stations saved yet"
        #: What the list shows, for a refused pick to put back.
        self._station_shown = self.stream_picker.GetSelection()

    def _on_test_stream(self, _event):
        """Connect, say what happened, disconnect. Never broadcasts anything.

        Written into a read only box as well as spoken, because a result you
        can only hear once is a result you cannot check, and this is the
        answer to the question "will it work tonight".
        """
        settings = self.stream_settings
        if not settings["host"]:
            self._say_test("Fill in the address first.")
            return
        self._say_test("Connecting...")
        wx.BeginBusyCursor()
        try:
            _label, factory = streamout.SERVERS.get(
                settings["server"], streamout.SERVERS["icecast"])
            spec = streamout.FORMATS.get(settings["format"],
                                          streamout.FORMATS["mp3"])
            sink = factory(host=settings["host"], port=settings["port"],
                           mount=settings["mount"], user=settings["user"],
                           password=settings["password"],
                           content_type=spec["content_type"],
                           name=settings["name"],
                           bitrate=settings["bitrate"])
            sink.connect()
            sink.close()
        except streamout.SinkError as exc:
            self._say_test("It did not connect: %s" % exc)
            return
        except Exception as exc:
            self._say_test("It did not connect: %s" % exc)
            return
        finally:
            wx.EndBusyCursor()
        self._say_test("Connected, and disconnected again. It will work.")

    def _on_test_video(self, _event):
        self._test_rtmp(self.video_settings)

    def _test_rtmp(self, settings):
        """Check a YouTube or Facebook stream key, WITHOUT broadcasting.

        This used to check the address and say plainly that it "cannot tell
        you whether the key itself is right", which left the one fact a
        presenter needs before a show as the one fact the button could not
        give. Joshua, 20 September 2026: Ctrl+B said it was going live to
        YouTube and nothing appeared on his channel, and there was nothing he
        could press to find out why.

        It asks the platform now. `rtmpcheck.verify` completes the RTMP
        publish handshake and stops at the answer, sending no sound, no
        picture and not one byte of FLV, which is what makes it safe: a
        platform starts a broadcast when it begins RECEIVING a stream, and
        nothing is ever sent. See the long note at the top of rtmpcheck.py.

        **The address checks stay and run first.** They are instant and they
        catch the mistakes that need no network at all, and going out to a
        platform to be told an address is misspelt is a slow way to hear it.
        """
        host = settings["host"].strip()
        key = settings.get("key", "").strip()
        parsed = urllib.parse.urlparse(host)
        if not parsed.scheme or not parsed.hostname:
            self._say_video(
                "That does not look like a server address. It should start "
                "with rtmp or rtmps.")
            return
        if not key:
            self._say_video(
                "There is no stream key. Get my stream key opens the page "
                "where yours is.")
            self.video_key.SetFocus()
            return

        if getattr(self, "_checking", False):
            self._say_video("Still checking your stream key. The answer will "
                            "be read out.")
            return

        held = self._kept_key_held(settings, key)
        if held:
            self._say_video(held + ". Nothing was checked and nothing was "
                                   "sent.")
            return

        platform = settings.get("server", "")
        label = streamout.server_label(platform) or parsed.hostname
        if not self._agree_to_check(platform, label):
            self._say_video("Nothing was checked and nothing was sent.")
            return

        # On a thread. The measured answer is under a second, and the
        # timeout is ten, and ten seconds of a frozen window with only a
        # busy cursor for company is the same fault the update download
        # already had.
        #
        # **The button is NOT disabled while it runs**, and that is the
        # whole of this guard. Disabling a focused button does not strand
        # focus, it hands it to the next control, silently: measured with a
        # real Space press, focus moved to "Look through the camera now",
        # stayed there for the flight, and became the dialog's default
        # button, so Space then Enter opened the camera. A flag and a
        # spoken line refuse a second press without touching focus at all.
        self._say_video("Checking your stream key with %s. Nothing is being "
                        "broadcast." % label)
        self._checking = True

        def work():
            answer = rtmpcheck.verify(host, key)
            wx.CallAfter(self._video_checked, answer, platform, label,
                         parsed.hostname, key)

        threading.Thread(target=work, daemon=True,
                         name="dropdeck-keycheck").start()

    def _kept_key_held(self, settings, key):
        """Why the kept key in the box may not go to the address in the box.

        "" when it may, or when the key is one the user typed. The box shows
        a kept key only beside the server it was kept for; changing the
        address and pressing Check would otherwise send it to the new one.
        """
        name = self.board.stream_name or ""
        # Untouched, and the kept one rather than the board's own fallback.
        if (not key or key != getattr(self, "_key_at_open", "")
                or key != secrets.fetch(name)):
            return ""
        server = settings.get("server", "")
        address = (C.RTMP_INGEST[server] if server in C.RTMP_FIXED_ADDRESS
                   else settings.get("host", ""))
        kept, held, tied = secrets.key_for(name, address,
                                           trusted=C.RTMP_PLATFORM_INGESTS)
        if kept:
            return ""
        return preflight.held_key_sentence({"host": address, "key_held": held,
                                            "key_tied_to": tied})

    def _agree_to_check(self, platform, label):
        """Ask first, where connecting at all is the thing people fear.

        Only for a platform that puts you live the moment it receives a
        stream, which is `C.RTMP_GOES_LIVE_AT_ONCE` and, until now, a fact
        the app held and never read. Somebody who has been told in capital
        letters that Ctrl+B puts them straight on the air is right to want
        to know what a button next to their stream key is about to do.
        """
        # **Asked unless it is KNOWN to be safe, not only when it is known
        # to be dangerous.** `False` means somebody established that this
        # platform posts nothing, which is true of Facebook. `None` means
        # nobody knows, which is the honest answer for a custom server, and
        # the app's own help already tells such a user to "ask them whether
        # connecting puts you on the air". Proceeding silently there would
        # have been the app making a promise it has no way to keep.
        known_safe = C.RTMP_GOES_LIVE_AT_ONCE.get(platform)
        if known_safe is False:
            return True
        # Short. A message box cannot be read back at your own pace, which
        # is why every long explanation in this app is in a read only box
        # instead; the whole version is in Help, Setting up streaming.
        if known_safe:
            question = ("Checking connects to %s for about a second and "
                        "sends no sound and no picture, so it cannot put you "
                        "on the air, tell your subscribers, or leave "
                        "anything on your channel.\n\nCheck the key now?"
                        % label)
        else:
            question = ("%s is not a service Drop Deck knows, so it cannot "
                        "promise what connecting does. Nothing is sent but "
                        "the key itself: no sound and no picture."
                        "\n\nCheck the key now?" % label)
        answer = wx.MessageBox(question, "Check my stream key",
                               wx.YES_NO | wx.ICON_QUESTION, self)
        return answer == wx.YES

    def _video_checked(self, answer, platform, label, hostname, key):
        """Say what the platform said. Back on the UI thread.

        **The window may be gone.** A check takes up to ten seconds and the
        dialog is closeable throughout, so this lands on a dead C++ object
        about as often as anybody is impatient. `if not self` is the wx idiom
        for it and costs nothing.
        """
        if not self:
            self._checking = False
            return
        self._checking = False
        try:
            self._say_video(self._key_verdict(answer, platform, label,
                                              hostname, key))
        except RuntimeError:
            pass

    def _key_verdict(self, answer, platform, label, hostname, key):
        """One outcome, as a sentence. Separated so a test can read them all.

        Every one of these is spoken. No URLs, no error numbers, no jargon,
        and the platform's OWN words repeated verbatim when it gave any:
        "Publish Rejected: Invalid URL" is YouTube's way of saying a key is
        wrong, and paraphrasing it would take away the one phrase somebody
        could search for.
        """
        goes_live = C.RTMP_GOES_LIVE_AT_ONCE.get(platform)
        if answer.outcome == rtmpcheck.ACCEPTED:
            # "Broadcast" and "posted" are different promises and the two
            # platforms make different ones. Facebook's whole reassurance is
            # that nothing is POSTED, which is the word its own help uses.
            said = "%s accepted your stream key, and nothing was %s." % (
                label, "posted" if platform == "facebook" else "broadcast")
            if goes_live:
                # "its own page" was "press Go live", which is also the name
                # of the button in Drop Deck's own Ctrl+B window, so the one
                # instruction that matters was ambiguous at the one moment
                # it matters. Name the place.
                return said + (" If you go live and nothing appears on your "
                               "channel, the usual reason is that auto start "
                               "is switched off for that stream, so %s is "
                               "waiting for you to press Go live in your live "
                               "control room." % label)
            if goes_live is False and platform == "facebook":
                return said + (" Remember that Facebook only posts the video "
                               "when you press Go Live Now on its own page.")
            return said
        if answer.outcome == rtmpcheck.REFUSED:
            # **A refusal has to say nothing was broadcast too.** It is the
            # answer most likely to worry somebody: they pressed a button
            # next to their stream key and were told the platform said no,
            # and the one thing they cannot check for themselves is whether
            # anything went out while that happened.
            if answer.server_said:
                return ("%s would not take that stream key, and nothing was "
                        "broadcast. It said: %s. Check the key is pasted in "
                        "full, that you took it from the page Get my stream "
                        "key opens, and that it has not expired."
                        % (label, answer.server_said))
            return ("%s would not take that stream key, and nothing was "
                    "broadcast. It closed the connection without saying why, "
                    "which is what it does when a key is wrong or has "
                    "expired. Check the key is pasted in full and comes from "
                    "the page Get my stream key opens. Yours is %s."
                    % (label, secrets.redact(key)))
        # **The platform's NAME, never its address, and never the Windows
        # error.** A screen reader reads "a.rtmps.youtube.com" as a run of
        # letter clusters, and `answer.detail` is `str(exc)`, which carries
        # a WinError number. Neither is something the person hearing it can
        # act on. The address is on the page above, in a box they can read
        # at their own pace, if they want it.
        if answer.outcome == rtmpcheck.NO_SERVER:
            return ("Could not find %s. Check that you are online, and that "
                    "the address on this page is the one they gave you."
                    % label)
        if answer.outcome == rtmpcheck.NO_ROUTE:
            return ("Could not reach %s. Something on your network may be "
                    "blocking it. On a work or school network, that is the "
                    "usual reason." % label)
        if answer.outcome == rtmpcheck.BAD_CERT:
            # The same words going live uses (rtmpsrelay.CERT_REFUSED), so
            # the button and Ctrl+B say one thing about one server. And it
            # says the KEY is not the problem, because a refusal next to a
            # stream key reads as a wrong key unless told otherwise.
            return ("The server's certificate could not be checked, so your "
                    "stream key was not sent and nothing was broadcast. The "
                    "key may be fine: something on this network may be "
                    "answering in place of %s." % label)
        if answer.outcome == rtmpcheck.NO_TLS:
            return ("Reached %s but the secure connection failed. Something "
                    "on your network may be blocking it." % label)
        if answer.outcome == rtmpcheck.NO_KEY:
            return ("There is no stream key. Get my stream key opens the "
                    "page where yours is.")
        if answer.outcome == rtmpcheck.BAD_ADDRESS:
            return ("That does not look like a server address. It should "
                    "start with rtmp or rtmps.")
        return ("%s took the connection but did not answer. Nothing was "
                "broadcast. Try again, and if it keeps happening something "
                "on your network may be blocking it." % label)

    def _say_test(self, text):
        self.stream_result.SetValue(text)
        frame = self.GetParent()
        speak = getattr(frame, "announce_answer", None)
        if speak is not None:
            speak(text)

    @property
    def stream_settings(self):
        """Everything the streamer needs, as it stands in the boxes."""
        return {
            "server": C.STREAM_SERVER_ORDER[
                max(0, self.stream_server.GetSelection())],
            "host": self.stream_host.GetValue().strip(),
            "port": int(self.stream_port.GetValue()),
            "mount": self.stream_mount.GetValue().strip() or "/",
            "user": self.stream_user.GetValue().strip() or "source",
            "password": self.stream_password.GetValue(),
            "format": C.STREAM_FORMAT_ORDER[
                max(0, self.stream_format.GetSelection())],
            "bitrate": C.STREAM_BITRATES[
                max(0, self.stream_bitrate.GetSelection())],
            "name": self.stream_name.GetValue().strip(),
            "stats_url": self.stream_stats.GetValue().strip(),
            "public": self.stream_public.GetValue(),
        }

    @property
    def title_format_key(self):
        """Send song titles as, as the board's `stream_title_format`."""
        chosen = self.title_format.GetSelection()
        return (C.TITLE_FORMATS[chosen] if 0 <= chosen < len(C.TITLE_FORMATS)
                else C.DEFAULT_TITLE_FORMAT)

    def _build_picture_tab(self):
        """Going out on YouTube, Facebook or any RTMP server.

        A page of its own, beside Audio streaming rather than folded into it.
        They looked like one job and are not: no mount point, no port, no
        format, a stream key instead of a password, and a picture, which the
        audio side has no concept of at all. One page that changed half its
        fields depending on a dropdown meant most of it was disabled most of
        the time, and Windows leaves disabled controls OUT OF THE TAB ORDER,
        so the stream key box could not be reached at all until you had
        already found and changed the server. Tony hit exactly that.

        A card is the default picture and a camera is not. Most people using
        this are running a radio show and have no reason to be on camera.
        """
        panel, sizer = self._page("Video streaming")

        note = wx.StaticText(panel, label=(
            "YouTube and Facebook will not take sound on its own, so a "
            "picture goes out with it. A card costs almost nothing."))
        note.Wrap(560)
        sizer.Add(note, 0, wx.ALL, 10)

        # The single most important thing on this page, and the one a
        # presenter cannot find out any other way. The two platforms behave
        # OPPOSITELY: YouTube's own documentation says that ingesting to a
        # stream key creates the watch page, puts you live, notifies your
        # subscribers and archives the result, with no preview and nothing to
        # confirm. Facebook posts nothing until somebody clicks Go Live Now.
        # Somebody who cannot see either page would learn this afterwards.
        self.live_warning = wx.StaticText(panel, label="")
        self.live_warning.Wrap(560)
        sizer.Add(self.live_warning, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.bitrate_advice = wx.StaticText(panel, label="")
        self.bitrate_advice.Wrap(560)
        sizer.Add(self.bitrate_advice, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        grid = wx.FlexGridSizer(2, 8, 12)
        grid.AddGrowableCol(1, 1)

        def field(label, build, name, tip=""):
            # The label first, always. See the note in _build_stream_tab.
            grid.Add(wx.StaticText(panel, label=label), 0,
                     wx.ALIGN_CENTER_VERTICAL)
            control = build()
            name_field(control, name)
            if tip:
                control.SetToolTip(tip)
            grid.Add(control, 0, wx.EXPAND)
            return control

        self.video_server = field(
            "&Platform",
            lambda: wx.Choice(panel, choices=[
                streamout.server_label(k) for k in C.VIDEO_SERVER_ORDER]),
            "Platform",
            "Where the video goes. YouTube and Facebook fill their own "
            "address in; a custom server is any other RTMP receiver.")
        self.video_server.SetSelection(
            C.VIDEO_SERVER_ORDER.index(self.board.video_server)
            if self.board.video_server in C.VIDEO_SERVER_ORDER else 0)
        self.video_server.Bind(wx.EVT_CHOICE, self._on_platform_changed)

        self.video_host = field(
            "A&ddress",
            lambda: wx.TextCtrl(panel, value=self.board.video_host),
            "Address",
            "The RTMP address to send to. YouTube and Facebook set their "
            "own and it cannot be edited, because there is only one each and "
            "it is not yours to get wrong. For Restream or your own server, "
            "paste the address they give you, and prefer an rtmps one if "
            "they offer it: a plain rtmp address sends your key unencrypted.")

        # Alt+n. The radio station's name is on the OTHER page and this is
        # not it: the go live summary used to print "Blindside Radio, on
        # YouTube Live", which names an Icecast station as though it were a
        # YouTube channel. Optional, because a platform with one address
        # speaks for itself, and an invented name would be a new lie in place
        # of the old one.
        self.video_name = field(
            "Channel &name",
            lambda: wx.TextCtrl(panel, value=self.board.video_name),
            "Channel name",
            "What this channel is called, if you want it said on the way to "
            "air. Nothing to do with your radio station's name, which is on "
            "the Audio streaming page. Leave it empty and Drop Deck just "
            "says the platform.")

        #: What was in the box when this window opened, so the OK handler
        #: can tell an untouched box from an edited one. See the
        #: `key_changed` note in `video_settings`.
        self._key_at_open = "".join(self._loaded_key().split())
        self.video_key = field(
            "Stream &key",
            lambda: wx.TextCtrl(panel, value=self._key_at_open,
                                style=wx.TE_PASSWORD),
            "Stream key",
            "The key from YouTube or Facebook. It is kept in Windows "
            "Credential Manager rather than in your board file, because "
            "anybody who has it can broadcast to your channel.")
        #: Whether a stream key check is in flight. Read by `_test_rtmp` as
        #: the re-entry guard, because the button stays enabled and focused.
        self._checking = False

        #: One remembered address per platform, for this window's lifetime.
        self._hosts = {}
        if self.board.video_server in C.VIDEO_SERVER_ORDER:
            self._hosts[self.board.video_server] = self.board.video_host or ""
        self._last_platform = None

        self._picture_kinds = list(C.PICTURE_SOURCES)
        self.picture_kind = field(
            "&Show",
            lambda: wx.Choice(panel, choices=[
                C.PICTURE_LABELS[k] for k in self._picture_kinds]),
            "What to show",
            "A card is drawn by the app and shows your station name and what "
            "is playing. A picture is your own artwork. A camera is a camera.")
        self.picture_kind.SetSelection(
            self._picture_kinds.index(self.board.picture)
            if self.board.picture in self._picture_kinds else 0)
        self.picture_kind.Bind(wx.EVT_CHOICE, self._on_picture_kind)

        self.picture_file = field(
            "Picture &file",
            lambda: wx.TextCtrl(panel, value=self.board.picture_file),
            "Picture file",
            "A PNG or a JPEG. It is fitted inside the frame without being "
            "stretched out of shape.")
        # A Browse button beside it, the same shape as the recordings folder.
        # Typing a path from memory is not a reasonable thing to ask of
        # somebody who cannot see the folder they are typing it out of, and
        # the file window is the one part of Windows everybody already knows.
        self.picture_browse = wx.Button(panel, label="&Browse for a picture...")
        self.picture_browse.Bind(wx.EVT_BUTTON, self._on_picture_browse)
        sizer.Add(self.picture_browse, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self._cameras = []
        self.camera_choice = field(
            "&Camera",
            lambda: wx.Choice(panel, choices=["Looking for cameras..."]),
            "Camera",
            "Which camera to use. The list is whatever Windows can see.")

        self._screens = screen.screens()
        self.screen_choice = field(
            "&Which screen",
            lambda: wx.Choice(panel, choices=(
                [label for _v, label, _w, _h in self._screens]
                or ["No screen can be captured"])),
            "Which screen",
            "What goes out when the picture is your screen. Everything on "
            "your screens sends all of them side by side; the main screen "
            "sends only the one Windows calls the main one.")

        self._sizes = [(1280, 720), (1920, 1080), (854, 480), (640, 360)]
        self.video_size = field(
            "Si&ze",
            lambda: wx.Choice(panel, choices=[
                camera.describe_size(w, h) for w, h in self._sizes]),
            "Picture size",
            "720p is the sensible answer and what most cameras do. 1080p "
            "costs more upload for very little at this kind of bitrate.")

        self.video_bitrate = field(
            "Picture &quality",
            lambda: wx.Choice(panel, choices=[
                "%d kbps" % rate for rate in C.RTMP_VIDEO_BITRATES]),
            "Picture quality",
            "How much of your upload the picture gets. A card needs almost "
            "none of this; a camera wants 2500 or more at 720p.")

        self._framing_levels = list(framing.FRAMING_LEVELS)
        self.framing_level = field(
            "&Tell me about the shot",
            lambda: wx.Choice(panel, choices=[
                framing.FRAMING_LEVEL_LABELS[k]
                for k in self._framing_levels]),
            "Tell me about the shot",
            "Whether the app says when you are out of shot, off to one side "
            "or in the dark. Ctrl+Shift+F answers whatever this is set to.")
        self.framing_level.SetSelection(
            self._framing_levels.index(self.board.framing_level)
            if self.board.framing_level in self._framing_levels else 1)

        sizer.Add(grid, 0, wx.EXPAND | wx.ALL, 10)

        self.live_to_video = wx.CheckBox(
            panel, label="Go live &here when I press Ctrl+B")
        self.live_to_video.SetValue(self.board.live_to == C.LIVE_TO_VIDEO)
        self.live_to_video.SetToolTip(
            "Ctrl+B sends the show to one place at a time. Turn this on to "
            "send it here instead of to your radio station. The same choice "
            "is on the On air menu under Streaming location, where you can "
            "see which one is ticked without opening this window.")
        self.live_to_video.Bind(wx.EVT_CHECKBOX, self._on_live_to_video)
        sizer.Add(self.live_to_video, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        self.picture_clock = wx.CheckBox(
            panel, label="Put a clock &on the card")
        self.picture_clock.SetValue(bool(self.board.picture_clock))
        sizer.Add(self.picture_clock, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        # Finding a stream key means going into a video web app and hunting
        # for it, which is the worst part of setting this up with a screen
        # reader and the one part the app can make easy. It is also the ONLY
        # part: everything else is one paste and then never again.
        howto = wx.Button(panel, label="How do I set this &up?")
        howto.SetToolTip(
            "Step by step for whichever platform is picked above, without "
            "leaving the app.")
        howto.Bind(wx.EVT_BUTTON, self._on_how_to)
        row.Add(howto, 0, wx.RIGHT, 8)

        self.video_key_page = wx.Button(panel, label="Get my stream ke&y")
        self.video_key_page.SetToolTip(
            "Opens the page on YouTube or Facebook where your stream key is, "
            "so you do not have to go looking for it.")
        self.video_key_page.Bind(wx.EVT_BUTTON, self._on_open_key_page)
        row.Add(self.video_key_page, 0, wx.RIGHT, 8)

        # Kept as an attribute so it can be switched off while a check is
        # running, and kept on the same mnemonic so nobody has to relearn
        # the button. The LABEL changed because what it does changed: it
        # used to be unable to check the key and now that is its whole job.
        self.video_test = wx.Button(panel, label="Check my stream k&ey")
        self.video_test.SetToolTip(
            "Asks the platform whether your stream key is right. It sends no "
            "sound and no picture, so nothing is broadcast and nothing is "
            "posted.")
        self.video_test.Bind(wx.EVT_BUTTON, self._on_test_video)
        row.Add(self.video_test, 0, wx.RIGHT, 8)

        look = wx.Button(panel, label="&Look through the camera now")
        look.SetToolTip(
            "Opens the camera, says what it can see, and closes it again. "
            "Nothing is broadcast.")
        look.Bind(wx.EVT_BUTTON, self._on_look)
        row.Add(look, 0, wx.RIGHT, 8)
        refresh = wx.Button(panel, label="Look for cameras a&gain")
        refresh.Bind(wx.EVT_BUTTON, lambda _e: self._refresh_cameras(True))
        row.Add(refresh, 0)
        sizer.Add(row, 0, wx.ALL, 10)

        self._label(panel, sizer, "What happened")
        # The reassurance goes HERE, not only in the button's tooltip. wx
        # does not put a tooltip into the accessible description and a
        # screen reader reads tooltips on hover, so a keyboard user never
        # meets it: measured on the real button, description None, help
        # None. This box is read out with its label the moment somebody
        # tabs to it.
        self.picture_result = wx.TextCtrl(
            panel, style=wx.TE_READONLY | wx.TE_MULTILINE, size=(-1, 60),
            value="Nothing tried yet. Check my stream key asks the platform "
                  "whether your key is right. It sends no sound and no "
                  "picture.")
        self.picture_result.SetName("What happened")
        sizer.Add(self.picture_result, 0,
                  wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self._fill_video_size()
        self._refresh_cameras()
        self._on_picture_kind(None)
        self.video_size.Bind(wx.EVT_CHOICE,
                             lambda _e: self._say_bitrate_advice())
        self.video_bitrate.Bind(wx.EVT_CHOICE,
                                lambda _e: self._say_bitrate_advice())
        self._apply_platform()

    def _on_live_to_video(self, event):
        """Refused at once while on air, the way Streaming location is.

        The board's `live_to` is how the keys know which destination is on
        air, so changing it under a live stream made Ctrl+B take the radio
        station off and Alt+Shift+B claim the video platform was live.
        """
        event.Skip()
        wanted = bool(self.live_to_video.GetValue())
        if wanted != (self.board.live_to == C.LIVE_TO_VIDEO) and self._on_air():
            self.live_to_video.SetValue(not wanted)
            self._say_video(self._off_air_first("change where it goes"))

    def _fill_picture_fields(self):
        """Put the board's picture settings into the boxes.

        Needed because loading a station assigns every one of STATION_FIELDS,
        picture included, and without this the page went on showing the
        previous station's answers and OK wrote them back over the loaded one.
        """
        self.picture_kind.SetSelection(
            self._picture_kinds.index(self.board.picture)
            if self.board.picture in self._picture_kinds else 0)
        self.picture_file.SetValue(self.board.picture_file or "")
        self.picture_clock.SetValue(bool(self.board.picture_clock))
        if self.board.camera in self._cameras:
            self.camera_choice.SetSelection(
                self._cameras.index(self.board.camera))
        self._fill_video_size()
        self._fill_screens()
        self._on_picture_kind(None)

    def _fill_screens(self):
        values = [value for value, _l, _w, _h in self._screens]
        if self.board.screen in values:
            self.screen_choice.SetSelection(values.index(self.board.screen))
        elif values:
            self.screen_choice.SetSelection(0)

    def _fill_video_size(self):
        want = (int(self.board.video_width), int(self.board.video_height))
        if want not in self._sizes:
            self._sizes.append(want)
            self.video_size.Append(camera.describe_size(*want))
        self.video_size.SetSelection(self._sizes.index(want))
        rates = list(C.RTMP_VIDEO_BITRATES)
        closest = min(rates, key=lambda r: abs(r - int(self.board.video_bitrate)))
        self.video_bitrate.SetSelection(rates.index(closest))

    def _refresh_cameras(self, say=False):
        """Ask Windows what cameras there are, off the UI thread.

        Enumeration opens DirectShow, which takes long enough to be felt, and
        a Preferences box that freezes while it opens is a Preferences box
        that looks broken.
        """
        def work():
            try:
                found = camera.cameras()
            except Exception:
                found = []
            wx.CallAfter(self._cameras_found, found, say)

        threading.Thread(target=work, daemon=True,
                         name="dropdeck-camera-list").start()

    def _cameras_found(self, found, say=False):
        if not self:                       # the box was closed while looking
            return
        self._cameras = found
        choices = found or ["No cameras found"]
        self.camera_choice.Set(choices)
        wanted = self.board.camera
        self.camera_choice.SetSelection(
            found.index(wanted) if wanted in found else 0)
        if say:
            self._say_picture(
                "Found %d camera%s." % (len(found), "" if len(found) == 1 else "s")
                if found else "No cameras found.")

    def _on_picture_kind(self, event):
        """Enable what this kind of picture needs. Nothing is hidden."""
        if event is not None:
            event.Skip()
        kind = self._picture_kinds[max(0, self.picture_kind.GetSelection())]
        self.picture_file.Enable(kind == C.PICTURE_IMAGE)
        self.picture_browse.Enable(kind == C.PICTURE_IMAGE)
        # The split wants both a camera and a screen, so it is not the
        # same test as "is this the camera source" any more.
        self.camera_choice.Enable(kind in C.PICTURE_NEEDS_CAMERA)
        self.framing_level.Enable(kind in C.PICTURE_NEEDS_CAMERA)
        self.screen_choice.Enable(kind in C.PICTURE_NEEDS_SCREEN
                                  and bool(self._screens))
        self.picture_clock.Enable(kind == C.PICTURE_CARD)

    #: The video page has one result box and two things that report into it,
    #: the connection check and the camera, so they share a name.
    def _say_video(self, text):
        return self._say_picture(text)

    def _say_picture(self, text):
        self.picture_result.SetValue(text)
        frame = self.GetParent()
        speak = getattr(frame, "announce_answer", None)
        if speak is not None:
            speak(text)

    def _on_look(self, _event):
        """Open the camera, say what it sees, close it. Broadcasts nothing.

        This is the button somebody presses before a show, and it answers the
        question they actually have, which is not "does the camera work" but
        "am I in it".
        """
        settings = self.picture_settings
        if settings["picture"] != C.PICTURE_CAMERA:
            self._say_picture("Set Show to a camera first.")
            return
        if not settings["camera"]:
            self._say_picture("There is no camera to look through.")
            return
        # NOT WHILE SOMETHING ELSE HAS THE CAMERA. This button builds its
        # own CameraSource, and a second owner kills the first one's reader
        # thread for good: pressing it mid show would take the camera off the
        # air permanently and the app would blame another program for it.
        # Preferences is exactly where somebody goes mid show, so this is
        # the one that had to be guarded rather than rewritten.
        # GetParent: this window has no `frame`, so the guard raised and the
        # button did nothing at all.
        feed = getattr(self.GetParent(), "picture_feed", None)
        if feed is not None and feed.running:
            who = (feed.describe_holders() or "something").capitalize()
            self._say_picture("%s already has the camera, so it cannot be "
                              "opened twice. Press Ctrl+Shift+F to look "
                              "through the one that is running." % who)
            return
        self._say_picture("Opening the camera...")
        wx.BeginBusyCursor()
        try:
            source = camera.CameraSource(settings["camera"],
                                         settings["video_width"],
                                         settings["video_height"],
                                         settings["video_fps"])
            try:
                source.start()
                if not source.wait_ready(C.CAMERA_OPEN_TIMEOUT):
                    self._say_picture(source.error or
                                      "The camera gave no picture.")
                    return
                watcher = framing.Framer(level=framing.FRAMING_OFF)
                reading = watcher.measure(source.latest())
                if watcher.error:
                    self._say_picture(
                        "The camera works: %s. %s"
                        % (source.describe(), watcher.error))
                    return
                self._say_picture("%s. %s." % (source.describe(),
                                               reading.sentence()))
            finally:
                source.close()
        except camera.CameraError as exc:
            self._say_picture(str(exc))
        except Exception as exc:
            self._say_picture(camera.explain(exc, settings["camera"]))
        finally:
            wx.EndBusyCursor()

    @property
    def video_settings(self):
        """The video side, as it stands in the boxes."""
        return {
            "server": self._current_platform(),
            "name": self.video_name.GetValue().strip(),
            "host": self.video_host.GetValue().strip(),
            # Stripped hard: a key pasted off a web page routinely carries a
            # trailing newline or a space, and that is one of the commonest
            # reasons a key that LOOKS right is refused.
            "key": "".join(self.video_key.GetValue().split()),
            # **Whether the user TOUCHED it.** The box is filled from
            # `_loaded_key`, which now also answers with a key sitting in
            # the board file, and a board file is a thing people send each
            # other. Without this, merely opening Preferences and pressing
            # OK promoted somebody else's stream key into this user's
            # Windows Credential Manager, where the next Ctrl+B would
            # broadcast to the board author's channel. An untouched box
            # means leave everything exactly as it is.
            "key_changed": ("".join(self.video_key.GetValue().split())
                            != self._key_at_open),
            "live": bool(self.live_to_video.GetValue()),
        }

    @property
    def picture_settings(self):
        """Everything the picture needs, as it stands in the boxes."""
        kind = self._picture_kinds[max(0, self.picture_kind.GetSelection())]
        width, height = self._sizes[max(0, self.video_size.GetSelection())]
        chosen = self.camera_choice.GetStringSelection()
        return {
            "picture": kind,
            "picture_file": self.picture_file.GetValue().strip(),
            "picture_clock": bool(self.picture_clock.GetValue()),
            # **An unknown camera is only "no camera" once we KNOW.**
            # Cameras are enumerated on a background thread, so for the
            # first moment of this dialog's life `_cameras` is empty, and
            # Ctrl+Shift+P then Enter is comfortably faster than Windows
            # answering. This line then read "the chosen camera is not in
            # the list" and cleared the user's camera for good. The same
            # went for a camera merely unplugged, or held by Teams, while
            # Preferences happened to be open. A list we have not got is
            # not evidence about anything.
            "camera": (chosen if chosen in self._cameras
                       else ("" if self._cameras else self.board.camera)),
            "screen": (self._screens[self.screen_choice.GetSelection()][0]
                       if 0 <= self.screen_choice.GetSelection()
                       < len(self._screens) else C.SCREEN_ALL),
            "video_width": width,
            "video_height": height,
            "video_fps": int(self.board.video_fps or C.RTMP_FPS),
            "video_bitrate": C.RTMP_VIDEO_BITRATES[
                max(0, self.video_bitrate.GetSelection())],
            "framing_level": self._framing_levels[
                max(0, self.framing_level.GetSelection())],
        }

    def _build_record_tab(self):
        """Where a recording goes and what it is written as.

        Its own tab rather than a corner of Streaming, because recording is
        not a kind of streaming: you record a show whether or not anybody is
        listening to it live, and switching station does not change it.
        """
        from . import recorder as recording

        panel, sizer = self._page("Recording")
        self._note(panel, sizer,
                   "Ctrl+R starts and stops recording. It records the same "
                   "mix that goes on air, including your microphone if that "
                   "is set to go out, and it does not need you to be on air. "
                   "The cue before a track ends and previews are never in it. "
                   "Ctrl+Shift+R records the picture as well, to one MP4. "
                   "Which picture that is, and its size, are on the Video "
                   "streaming page, and Alt+Shift+V changes it from anywhere.")

        self._label(panel, sizer, "&Record as")
        self.record_format = wx.Choice(
            panel, choices=[label for _key, label in recording.FORMATS])
        name_field(self.record_format, "Record as")
        current = getattr(self.board, "record_format", "mp3")
        self.record_format.SetSelection(
            recording.FORMAT_KEYS.index(current)
            if current in recording.FORMAT_KEYS else 0)
        self.record_format.SetToolTip(
            "WAV is uncompressed, which is what you want if the recording is "
            "going into an editor. MP3 plays everywhere and takes about a "
            "tenth of the space.")
        self.record_format.Bind(wx.EVT_CHOICE, self._on_record_format)
        sizer.Add(self.record_format, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self._label(panel, sizer, "&Bitrate")
        self.record_bitrate = wx.Choice(
            panel, choices=["%d kbps" % rate for rate in C.STREAM_BITRATES])
        name_field(self.record_bitrate, "Bitrate")
        rate = int(getattr(self.board, "record_bitrate", 192))
        self.record_bitrate.SetSelection(
            C.STREAM_BITRATES.index(rate) if rate in C.STREAM_BITRATES
            else len(C.STREAM_BITRATES) // 2)
        self.record_bitrate.SetToolTip(
            "How much space a minute takes, and how good it sounds. 192 is "
            "plenty for a show. WAV ignores this, because it compresses "
            "nothing.")
        sizer.Add(self.record_bitrate, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)
        self.record_bitrate.Enable(current != "wav")

        self._label(panel, sizer, "Save recordings &in")
        row = wx.BoxSizer(wx.HORIZONTAL)
        self.record_folder = wx.TextCtrl(
            panel, value=(getattr(self.board, "record_folder", "")
                          or recording.default_folder()))
        name_field(self.record_folder, "Save recordings in")
        #: What the box opened with, so OK can tell a folder chosen here from
        #: the board's own, which may be another computer's NAS.
        self._record_folder_at_open = self.record_folder.GetValue().strip()
        self._record_folder_chosen = False
        self.record_folder.SetToolTip(
            "Files are named Drop Deck Stream 001 and count up, so nothing "
            "you have already recorded is ever written over.")
        row.Add(self.record_folder, 1, wx.EXPAND | wx.RIGHT, 8)
        browse = wx.Button(panel, label="C&hoose...")
        browse.Bind(wx.EVT_BUTTON, self._on_record_folder)
        row.Add(browse, 0)
        sizer.Add(row, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.record_next = wx.StaticText(panel, label="")
        sizer.Add(self.record_next, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)
        self._show_next_recording()

    def _on_record_format(self, event):
        self.record_bitrate.Enable(self.record_format_key != "wav")
        self._show_next_recording()
        event.Skip()

    def _on_picture_browse(self, _event=None):
        """The Windows file window, which everybody's screen reader knows."""
        current = self.picture_file.GetValue().strip()
        folder = os.path.dirname(current) if current else ""
        with wx.FileDialog(
                self, "Which picture should go out?", defaultDir=folder,
                wildcard=("Pictures|*.png;*.jpg;*.jpeg;*.bmp;*.gif|"
                          "All files|*.*"),
                style=wx.FD_OPEN | wx.FD_FILE_MUST_EXIST) as dialog:
            if dialog.ShowModal() == wx.ID_OK:
                self.picture_file.SetValue(dialog.GetPath())

    def _on_record_folder(self, _event):
        with wx.DirDialog(self, "Where should recordings go?",
                          defaultPath=self._record_folder_to_ask(),
                          style=wx.DD_DEFAULT_STYLE) as dialog:
            if dialog.ShowModal() == wx.ID_OK:
                self.record_folder.SetValue(dialog.GetPath())
                self._record_folder_chosen = True
                self._show_next_recording()

    @property
    def record_folder_changed(self):
        """Was the folder typed or chosen here, rather than left as it was."""
        return (getattr(self, "_record_folder_chosen", False)
                or self.record_folder.GetValue().strip()
                != getattr(self, "_record_folder_at_open", ""))

    def _record_folder_to_ask(self):
        """The folder in the box, unless it is the board's own and this
        computer does not use it. A share named by somebody else's board is
        never looked into: listing it reaches their server, and Windows
        offers it the user's sign in on the way."""
        typed = self.record_folder.GetValue().strip()
        if (typed and not self.record_folder_changed
                and not usable_record_folder(typed)):
            return ""
        return typed

    def _show_next_recording(self):
        """Say what the next file will be called, so it is not a surprise."""
        from . import recorder as recording
        try:
            path = recording.next_path(self._record_folder_to_ask()
                                       or recording.default_folder(),
                                       self.record_format_key)
            self.record_next.SetLabel("The next one will be %s"
                                      % os.path.basename(path))
        except Exception:
            self.record_next.SetLabel("")

    @property
    def record_format_key(self):
        from . import recorder as recording
        return recording.FORMAT_KEYS[max(0, self.record_format.GetSelection())]

    @property
    def record_bitrate_value(self):
        return C.STREAM_BITRATES[max(0, self.record_bitrate.GetSelection())]

    @property
    def record_folder_path(self):
        return self.record_folder.GetValue().strip()

    def _build_shot_tab(self):
        """Who looks at the picture, and the key that lets them.

        **The key is never put back into the box once it is saved.** The box
        shows whether one is set and how it ends, the same as the stream key
        page, because reading a secret back onto a screen is how it ends up
        in a screenshot or a support log. Blanking the box leaves the stored
        key alone; clearing it is its own button, so it cannot happen by
        accident while somebody is tabbing through.
        """
        panel, sizer = self._page("AI Provider")

        self._note(panel, sizer,
                   "Before you go live, Alt+Shift+D asks a model that can\n"
                   "see to describe the picture going out: your framing, the\n"
                   "lighting, what is behind you, and anything private on a\n"
                   "screen you are sharing.\n\n"
                   "This is never needed to go live and going live never\n"
                   "waits for it. It uses your own account with one of these\n"
                   "three, so you pay them directly and nothing goes through\n"
                   "TG Studios.")

        self._label(panel, sizer, "&Who to ask")
        self.vision_provider = wx.Choice(
            panel, choices=[vision.PROVIDER_NAMES[p]
                            for p in vision.PROVIDERS])
        self.vision_provider.SetName("Who to ask")
        current = self.board.vision_provider
        self.vision_provider.SetSelection(
            vision.PROVIDERS.index(current)
            if current in vision.PROVIDERS else 0)
        self.vision_provider.Bind(wx.EVT_CHOICE, self._on_vision_provider)
        sizer.Add(self.vision_provider, 0, wx.EXPAND | wx.ALL, 10)

        self._label(panel, sizer, "Their &key")
        self.vision_key = wx.TextCtrl(panel, style=wx.TE_PASSWORD)
        self.vision_key.SetName("Their key")
        sizer.Add(self.vision_key, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)
        self.vision_key_state = wx.StaticText(panel, label="")
        sizer.Add(self.vision_key_state, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        self.vision_forget = wx.Button(panel, label="&Remove this key")
        self.vision_forget.Bind(wx.EVT_BUTTON, self._on_vision_forget)
        row.Add(self.vision_forget, 0, wx.RIGHT, 8)
        sizer.Add(row, 0, wx.ALL, 10)

        self._label(panel, sizer, "&Model, if you want a particular one")
        # A combo box rather than a plain edit: a list of real names can be
        # arrowed through and read out, which a blank box cannot, and it is
        # still typeable because the right answer may not be in the list yet.
        model_row = wx.BoxSizer(wx.HORIZONTAL)
        self.vision_model = wx.ComboBox(
            panel, style=wx.CB_DROPDOWN,
            choices=list(vision.KNOWN_MODELS.get(self._vision_chosen(), ())))
        self.vision_model.SetName("Model")
        self.vision_model.SetValue(self.board.vision_model or "")
        model_row.Add(self.vision_model, 1, wx.EXPAND | wx.RIGHT, 8)
        self.vision_models_get = wx.Button(panel, label="&Get the list")
        self.vision_models_get.Bind(wx.EVT_BUTTON, self._on_vision_models)
        self.vision_models_get.Bind(EVT_MODELS_LISTED, self._on_models_listed)
        model_row.Add(self.vision_models_get, 0)
        sizer.Add(model_row, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)
        self.vision_model_note = wx.StaticText(panel, label="")
        sizer.Add(self.vision_model_note, 0, wx.ALL, 10)

        self._note(panel, sizer,
                   "The key is kept in Windows Credential Manager, not in\n"
                   "your board file, so a board you send to somebody else\n"
                   "does not carry it. You can see it and remove it there\n"
                   "yourself, listed as "
                   + secrets.VISION_PREFIX.strip().rstrip(":") + ".")
        self._refresh_vision()

    def _on_vision_provider(self, _event=None):
        self._refresh_vision()

    def _vision_chosen(self):
        at = self.vision_provider.GetSelection()
        return vision.PROVIDERS[at] if 0 <= at < len(vision.PROVIDERS) else \
            vision.PROVIDERS[0]

    def _refresh_vision(self):
        """Say whether a key is set, without ever showing it."""
        who = self._vision_chosen()
        held = secrets.fetch(who, secrets.VISION_PREFIX)
        self.vision_key.SetValue("")
        self.vision_key_state.SetLabel(
            "A key for %s is %s. Leave the box empty to keep it."
            % (vision.PROVIDER_NAMES[who], secrets.redact(held)))
        self.vision_forget.Enable(bool(held))
        self.vision_model_note.SetLabel(
            "Leave empty for %s, which is the quick one. Get the list asks "
            "%s what it really has."
            % (vision.DEFAULT_MODELS.get(who, "the usual model"),
               vision.PROVIDER_NAMES[who]))
        box = getattr(self, "vision_model", None)
        if box is not None:
            keeping = box.GetValue()
            box.Set(list(vision.KNOWN_MODELS.get(who, ())))
            box.SetValue(keeping)

    def _on_vision_models(self, _event=None):
        """Ask the service what it really has, rather than trusting a list.

        On a thread of its own, with a flag that stays up until the answer
        is back. It ran on the UI thread, which held the window for the
        length of the request, so a second press queued behind the first
        arrived after the flag was down and asked all over again. A flag
        rather than Disable, because disabling the focused button moves
        focus to the next control. See CLAUDE.md.
        """
        who = self._vision_chosen()
        if getattr(self, "_asking_models", False):
            self._say_line("Still asking %s for its list."
                           % vision.PROVIDER_NAMES[who])
            return
        key = secrets.fetch(who, secrets.VISION_PREFIX)
        self._asking_models = True
        self.vision_model_note.SetLabel("Asking %s what it has..."
                                        % vision.PROVIDER_NAMES[who])
        self._say_line(self.vision_model_note.GetLabel())

        def work():
            try:
                ok, got = vision.list_models(who, key)
            except Exception as exc:
                # It is written never to raise, but a thread that dies here
                # would leave the flag up and the button refusing for ever.
                ok, got = False, "The list could not be fetched. %s" % exc
            wx.CallAfter(self._models_listed, who, ok, got)

        threading.Thread(target=work, name="dropdeck-models",
                         daemon=True).start()

    def _models_listed(self, who, ok, got):
        """The answer, back on the window's thread, put behind the button.

        Queued on the button itself, after any press of it that is already
        waiting, so the flag is still up when that press is handled and it
        is refused. Cleared straight from here, a press waiting in the
        button's queue arrived after the flag was down and asked again.
        """
        if not self:                       # the window closed while it asked
            return
        wx.PostEvent(self.vision_models_get,
                     _ModelsListed(who=who, ok=ok, got=got))

    def _on_models_listed(self, event):
        if not self:
            return
        who, ok, got = event.who, event.ok, event.got
        self._asking_models = False
        if not ok:
            self.vision_model_note.SetLabel(got)
            self._say_line(got)
            return
        keeping = self.vision_model.GetValue().strip()
        self.vision_model.Set(got)
        self.vision_model.SetValue(keeping)
        self.vision_model_note.SetLabel(
            "%d models. Arrow through the list, or leave it empty for %s."
            % (len(got), vision.DEFAULT_MODELS.get(who, "the usual one")))
        self._say_line(self.vision_model_note.GetLabel())

    def _say_line(self, text):
        """Speak a line through the frame, at every speech level."""
        speak = getattr(self.GetParent(), "announce_answer", None)
        if speak is not None:
            speak(text)

    def _on_vision_forget(self, _event=None):
        who = self._vision_chosen()
        secrets.forget(who, secrets.VISION_PREFIX)
        self._refresh_vision()

    @property
    def vision_settings(self):
        """What the frame should write back, key included but not stored yet."""
        return {"provider": self._vision_chosen(),
                "model": self.vision_model.GetValue().strip()[:80],
                "key": self.vision_key.GetValue().strip()}

    def _build_speech_tab(self):
        panel, sizer = self._page("Speech")

        # How much the app says out loud. A screen reader is already reading
        # every control; this is only about what the app adds on top, which
        # for somebody who knows the board is mostly repetition.
        self._label(panel, sizer, "Spo&ken feedback from the app")
        self.speech_choice = wx.Choice(panel, choices=list(C.SPEECH_LABELS))
        self.speech_choice.SetName("Spoken feedback from the app")
        level = getattr(self.board, "speech_level", C.DEFAULT_SPEECH_LEVEL)
        self.speech_choice.SetSelection(
            C.SPEECH_LEVELS.index(level) if level in C.SPEECH_LEVELS else 0)
        self.speech_choice.SetToolTip(
            "Everything is the default. The middle setting drops confirmations "
            "and the bank hints and keeps anything you could not otherwise "
            "know. Nothing leaves the running commentary to your screen reader "
            "and the status bar, and still answers a key you press to ask a "
            "question, such as Ctrl+L for what is playing.")
        self.speech_choice.Bind(wx.EVT_CHOICE, self._on_speech_level)
        sizer.Add(self.speech_choice, 0, wx.EXPAND | wx.ALL, 10)

        self.announce_playback = wx.CheckBox(
            panel, label="&Say the name when a sound starts or stops")
        self.announce_playback.SetValue(
            bool(getattr(self.board, "announce_playback", True)))
        self.announce_playback.SetToolTip(
            "Turn this off if you can hear the sound and do not need to be "
            "told about it. Problems, such as a missing file, are always "
            "announced unless you have chosen Nothing above.")
        sizer.Add(self.announce_playback, 0, wx.ALL, 10)
        self._on_speech_level(None)

    def _fade_spin(self, panel, grid, label, name, value, tip):
        grid.Add(wx.StaticText(panel, label=label), 0,
                 wx.ALIGN_CENTER_VERTICAL)
        spin = wx.SpinCtrlDouble(panel, min=0.0, max=C.MAX_BED_FADE, inc=0.05,
                                 initial=float(value))
        spin.SetDigits(2)
        name_field(spin, name)
        spin.SetToolTip(tip)
        grid.Add(spin, 0)
        return spin

    # -------------------------------------------------------- what it says --
    @property
    def bed_fade_in(self):
        return round(float(self.fade_in_ctrl.GetValue()), 2)

    @property
    def bed_fade_out(self):
        return round(float(self.fade_out_ctrl.GetValue()), 2)

    @property
    def crossfade(self):
        return round(float(self.crossfade_ctrl.GetValue()), 2)

    @property
    def warn_before_end(self):
        return bool(self.warn_on.GetValue())

    @property
    def warn_seconds(self):
        return float(self.warn_seconds_ctrl.GetValue())

    @property
    def mic_gain_db(self):
        return float(self.mic_gain.GetValue())

    @property
    def mic_monitoring(self):
        return bool(self.mic_monitor.GetValue())

    def _on_speech_level(self, _event):
        """The checkbox only means anything at the chattiest level.

        Below it the app is not naming sounds whatever the box says, and a
        live control that does nothing is worse than one plainly greyed out.
        """
        self.announce_playback.Enable(self.speech_level == C.SPEECH_ALL)

    @property
    def speech_level(self):
        index = self.speech_choice.GetSelection()
        if index < 0:
            return C.DEFAULT_SPEECH_LEVEL
        return C.SPEECH_LEVELS[index]

    def _status_text(self):
        # A MixerGroup has no single stream, so ask it how many outputs are
        # actually running rather than reaching for `.stream`.
        count = getattr(self.mixer, "distinct_device_count", None)
        if count is not None and count() > 1:
            return (f"Playing through {count()} outputs, "
                    f"main is {describe_device(self.mixer.device)}.")
        if getattr(self.mixer, "last_error", None) and not self._audio_running():
            return f"Audio is not running. {self.mixer.last_error}".strip()
        return (f"Playing through {describe_device(self.mixer.device)} "
                f"at {self.mixer.samplerate} hertz.")

    def _mic_status_text(self):
        if self.mic is None:
            return "The microphone is off."
        if self.mic.is_open:
            return "The microphone is ON, through %s." % self.mic.describe()
        if self.mic.last_error:
            return "It would not open last time. %s" % self.mic.last_error
        return "The microphone is off. Ctrl+M turns it on."

    def _audio_running(self):
        return bool(getattr(self.mixer, "is_running", False))

    def _current_selection(self):
        if not self.board.device_name:
            return 0
        for position, dev in enumerate(self.devices, start=1):
            if (dev["name"] == self.board.device_name
                    and dev["hostapi"] == self.board.device_hostapi):
                return position
        return 0

    def _bank_selection(self, bank):
        """0 means "whatever the main output is", not "system default"."""
        spec = (self.board.bank_devices or {}).get(bank)
        if not spec or not spec.get("name"):
            return 0
        for position, dev in enumerate(self.devices, start=1):
            if (dev["name"] == spec.get("name")
                    and dev["hostapi"] == spec.get("hostapi")):
                return position
        # The remembered device is not here today. Show it on the main output
        # rather than pointing at some other card that happens to sit at the
        # same position in the list.
        return 0

    def _mic_selection(self):
        return self._match(self.mic_devices, self.board.mic_device_name,
                           self.board.mic_device_hostapi)

    def _monitor_selection(self):
        return self._match(self.devices, self.board.mic_output_name,
                           self.board.mic_output_hostapi)

    @staticmethod
    def _match(devices, name, hostapi):
        """Where a remembered device sits in the list, or 0 for the default.

        Name and host API first, then name alone: a card that has moved from
        WASAPI to MME between launches is still the card somebody chose, and
        falling all the way back to the default would silently pick another.
        """
        if not name:
            return 0
        for position, device in enumerate(devices, start=1):
            if device["name"] == name and device["hostapi"] == hostapi:
                return position
        for position, device in enumerate(devices, start=1):
            if device["name"] == name:
                return position
        return 0

    @property
    def chosen_device(self):
        """(index, name, hostapi). index is None for the system default."""
        return self._chosen(self.devices, self.device)

    @property
    def chosen_mic_device(self):
        """(index, name, hostapi) for the microphone that was picked."""
        return self._chosen(self.mic_devices, self.mic_device)

    @property
    def chosen_monitor_output(self):
        """(index, name, hostapi) for the output monitoring should use."""
        return self._chosen(self.devices, self.mic_output)

    @staticmethod
    def _chosen(devices, control):
        selection = control.GetSelection()
        if selection <= 0:
            return None, None, None
        device = devices[selection - 1]
        return device["index"], device["name"], device["hostapi"]

    @property
    def chosen_bank_devices(self):
        """bank -> {"name", "hostapi"} for every bank not on the main output."""
        chosen = {}
        for bank, choice in self.bank_choices.items():
            selection = choice.GetSelection()
            if selection <= 0:
                continue
            dev = self.devices[selection - 1]
            chosen[bank] = {"name": dev["name"], "hostapi": dev["hostapi"]}
        return chosen


class DropsLibraryDialog(wx.Dialog):
    """The drops you use over and over, in one place.

    Nothing here plays anything: it is a list you build once so that Alt+D has
    something to reach for. The list is the whole control, the same way the
    running order is - a plain list box, read without argument by everything.
    """

    def __init__(self, parent, library):
        super().__init__(parent, title="Drops library",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.library = library

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "The idents and stingers you reach for over and over. Once they "
            "are in here,\n"
            "Alt+D puts one in the running order at random, wherever you are, "
            "and never\n"
            "the same one twice running.")), 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Drops"), 0, wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListBox(self, style=wx.LB_SINGLE)
        self.list.SetName("Drops")
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        self.summary = wx.StaticText(self, label="")
        outer.Add(self.summary, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        add = wx.Button(self, label="&Add drops...")
        add.SetToolTip("Choose files, or a whole folder of them")
        add.Bind(wx.EVT_BUTTON, self._on_add)
        row.Add(add, 0, wx.RIGHT, 6)
        self.remove = wx.Button(self, label="&Remove")
        self.remove.SetToolTip("Take this one out of the library")
        self.remove.Bind(wx.EVT_BUTTON, self._on_remove)
        row.Add(self.remove, 0, wx.RIGHT, 6)
        outer.Add(row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        outer.Add(self.CreateStdDialogButtonSizer(wx.OK), 0,
                  wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)
        self.SetSize((560, 420))

        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        self._refresh()
        self.list.SetFocus()

    def _say(self, text, essential=False):
        """Mostly confirmations of what was just done, so "all" only. Adding
        files that were all there already is essential: nothing changed on
        screen, and only this says so."""
        speaker = getattr(self.GetParent(), "speaker", None)
        if speaker is not None and _level_allows(self, essential):
            speaker.say(text)

    def _refresh(self, keep=None):
        previous = self.list.GetSelection() if keep is None else keep
        self.list.Set([self.library.label(i) for i in range(len(self.library))])
        count = len(self.library)
        if count:
            if previous == wx.NOT_FOUND or previous is None or previous >= count:
                previous = count - 1
            self.list.SetSelection(max(0, previous))
        missing = len(self.library.missing)
        if not count:
            self.summary.SetLabel(
                "Nothing in the library yet. Add some, and Alt+D will start "
                "reaching for them.")
        else:
            text = "%d drop%s" % (count, "" if count == 1 else "s")
            if missing:
                text += ".  %d file%s missing" % (missing,
                                                  "" if missing == 1 else "s")
            self.summary.SetLabel(text)
        self.remove.Enable(bool(count))

    def _on_add(self, _event):
        with wx.FileDialog(self, "Add drops to the library",
                           wildcard=C.AUDIO_WILDCARD,
                           style=wx.FD_OPEN | wx.FD_MULTIPLE
                           | wx.FD_FILE_MUST_EXIST) as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return
            paths = dialog.GetPaths()
        added = self.library.add(paths)
        self._refresh(keep=len(self.library) - len(added) if added else None)
        if not added:
            self._say("Those are already in the library", essential=True)
        else:
            self._say("%d added" % len(added))

    def _on_remove(self, _event):
        index = self.list.GetSelection()
        if index == wx.NOT_FOUND:
            return
        gone = self.library.remove(index)
        self._refresh(keep=min(index, len(self.library) - 1))
        if gone:
            self._say("Removed %s"
                      % os.path.splitext(os.path.basename(gone))[0])

    def _on_key(self, event):
        if event.GetKeyCode() == wx.WXK_DELETE:
            self._on_remove(None)
            return
        event.Skip()


class TrackCrossfadeDialog(wx.Dialog):
    """How long THIS track overlaps the next one.

    Most tracks want the playlist's own crossfade, which is why the default is
    a tick box rather than a number: "same as the rest" is a different answer
    from "three seconds", and a board that cannot tell them apart would freeze
    every track at whatever the playlist happened to be set to on the day.
    """

    def __init__(self, parent, track, default_seconds):
        super().__init__(parent, title="Crossfade for one track")
        self.track = track
        self.default_seconds = default_seconds

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "How long should %s overlap the track after it?"
            % track.display_name)), 0, wx.ALL, 10)

        self.use_default = wx.CheckBox(
            self, label="Use the &playlist's crossfade (%g seconds)"
            % default_seconds)
        self.use_default.SetValue(track.crossfade is None)
        outer.Add(self.use_default, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        row.Add(wx.StaticText(self, label="&Seconds for this one"), 0,
                wx.ALIGN_CENTER_VERTICAL | wx.RIGHT, 8)
        start = (track.crossfade if track.crossfade is not None
                 else track.crossfade_seconds(default_seconds))
        self.seconds = wx.SpinCtrlDouble(
            self, min=0.0, max=C.MAX_CROSSFADE, inc=0.5, initial=float(start))
        self.seconds.SetDigits(1)
        name_field(self.seconds, "Crossfade for this track, seconds")
        self.seconds.SetToolTip(
            "Zero means it plays right out and the next one starts after it, "
            "which is what a drop does unless you say otherwise.")
        row.Add(self.seconds, 0)
        outer.Add(row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.use_default.Bind(
            wx.EVT_CHECKBOX,
            lambda e: (self.seconds.Enable(not e.IsChecked()), e.Skip()))
        self.seconds.Enable(track.crossfade is not None)

        outer.Add(self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL),
                  0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)
        self.use_default.SetFocus()

    @property
    def result(self):
        """Seconds for this track, or None meaning the playlist's own."""
        if self.use_default.GetValue():
            return None
        return round(float(self.seconds.GetValue()), 2)


def station_mic_words(goes_out):
    """What loading a station says when it changes Send my microphone.

    A station still carries the box, and since the box moved to the
    Microphone page it decides the recordings and the send as well, so a
    load that changes it says so rather than changing them unsaid. The On
    air menu and Preferences both load stations, so the words are here once.
    """
    return ("Your microphone goes out with this station" if goes_out
            else "Your microphone is not sent with this station")


def _say_through(frame, text):
    """A line said through the frame at every speech level, if there is one."""
    speak = getattr(frame, "announce_answer", None)
    if callable(speak):
        speak(text)


def _board_changed(frame):
    """Tell the frame the board changed, so it is saved like any other edit.

    Preview sounds was written to the board and never marked, so it was
    saved only if something else happened to change in the same session.
    """
    touch = getattr(frame, "_touch", None)
    if callable(touch):
        touch()


def ask_text(parent, prompt, title, value=""):
    """A text prompt whose existing text is selected, ready to be typed over.

    Brian Hartgen, on 2.4.0: renaming a bank put the current name in the box
    and left the caret at the end of it, so you had to clear it yourself.
    Every other Windows rename hands you the old name selected - F2 in
    Explorer, in the registry editor, anywhere - and typing replaces it.

    wx.TextEntryDialog does not expose its text control, so the control is
    found among the dialog's children. If it ever cannot be, the dialog still
    works exactly as it did; only the convenience is lost.
    """
    dialog = wx.TextEntryDialog(parent, prompt, title, value)
    for child in dialog.GetChildren():
        if isinstance(child, wx.TextCtrl):
            child.SetSelection(-1, -1)
            child.SetFocus()
            break
    return dialog


class NativePreview:
    """Preview inside the Windows file window, which cannot be asked to help.

    Tony, 4 September 2026: "searching with windows with that open file dialog
    is very native and people understand that layout much more. just need that
    preview function to work better." He is right, and the first answer to
    this was wrong: the reason given for not doing it, that Windows will not
    say what is highlighted, came from a test where nothing was ever
    highlighted, so an empty answer looked like a broken one.

    Three measured facts hold this up, and if any of them stops being true the
    feature stops rather than misbehaves:

    - **A wx.Timer keeps firing while the native dialog is up.** That is the
      only way to run any code at all during somebody else's modal window.
    - **GetCurrentlySelectedFilename really does report the highlighted file**,
      as a full path, on Windows.
    - **GetAsyncKeyState remembers a press.** Its low bit means "this key went
      down since you last asked", so asking eight times a second catches a
      press however brief, which plain "is it down now" polling did not.

    The switch was a registered hotkey first, and that was wrong. A hotkey is
    system wide: it takes Alt+P off every other program for as long as the
    window is open, and it swallows the key rather than passing it on, so
    ignoring it when we are not in front would not have given it back. Tony
    found that within minutes of getting it: "i just tried it to do another
    function with a different program, and it triggered the drop deck preview
    while it wasn't in focus." This app already refuses to register a bare
    global hotkey for that reason, and a preview switch has even less business
    owning a key across the whole machine.

    So nothing is registered anywhere. The keyboard is read, and a press only
    counts while a window of this process is the one in front. Alt+P in
    somebody else's program stays theirs.
    """

    #: Windows virtual key for either Alt.
    VK_MENU = 0x12
    #: GetAsyncKeyState: high bit is down now, low bit is went down since the
    #: last time this thread asked.
    DOWN_NOW = 0x8000
    PRESSED_SINCE = 0x0001

    def __init__(self, dialog, frame, on=False):
        self.dialog = dialog
        self.frame = frame
        self.mixer = getattr(frame, "mixer", None)
        self.board = getattr(frame, "board", None)
        self.on = bool(on)
        self._selected = None
        self._changed_at = 0.0
        self._played = None
        self._started_at = 0.0
        self._timer = None
        #: Files that would not play. Kept so a broken one is mentioned once
        #: rather than retried every tenth of a second in silence.
        self._refused = set()
        #: What switches it. Read from the keyboard rather than registered, so
        #: it is only ours while a window of ours is in front.
        self.key_label = "Alt+P"

    # ------------------------------------------------------------ lifetime --
    def start(self):
        """Begin watching. Call before ShowModal."""
        if self.frame is None or self.mixer is None:
            return self
        self._timer = wx.Timer(self.frame)
        self.frame.Bind(wx.EVT_TIMER, self._tick, self._timer)
        self._timer.Start(C.NATIVE_POLL_MS)
        # Throw away anything pressed before now, so a P typed a moment ago
        # does not arrive as the first thing this sees.
        self._pressed_since_last_look()
        self._say_hello()
        return self

    def _say_hello(self):
        """Say what does it, because nothing in the window can.

        A native dialog has no room for a label of ours, so a switch nobody is
        told about is a switch nobody finds.
        """
        self.frame.announce_help(
            "The Windows file window. %s plays each sound as you reach it%s"
            % (self.key_label, ", and it is on" if self.on else ""))

    @staticmethod
    def ours_is_in_front():
        """Is the window in front one of ours.

        A key pressed in somebody else's program is somebody else's business.
        Asked by process rather than by window, because the window in front
        while this runs is the Windows file dialog, which is ours but is not
        any wx window there would be something to compare against.
        """
        try:
            user32 = ctypes.windll.user32
            handle = user32.GetForegroundWindow()
            if not handle:
                return False
            pid = ctypes.c_ulong(0)
            user32.GetWindowThreadProcessId(handle, ctypes.byref(pid))
            return pid.value == os.getpid()
        except Exception:
            return False

    def _pressed_since_last_look(self):
        """Has Alt+P gone down since the last time this asked.

        Alt counts as held if it is down now or if it went down in the same
        breath, because a quick press can be over before the next look.

        Always asked, in front or not, because the latch has to be cleared
        either way. Left set, it would fire a preview the moment the app came
        back in front, off a keypress meant for another program.
        """
        try:
            user32 = ctypes.windll.user32
            alt = user32.GetAsyncKeyState(self.VK_MENU)
            letter = user32.GetAsyncKeyState(ord("P"))
        except Exception:
            return False
        if not letter & self.PRESSED_SINCE:
            return False
        return bool(alt & (self.DOWN_NOW | self.PRESSED_SINCE))

    def _check_key(self):
        pressed = self._pressed_since_last_look()
        if pressed and self.ours_is_in_front():
            self.toggle()

    def stop(self):
        """Stop watching and silence anything auditioning. Safe twice."""
        if self._timer is not None:
            self._timer.Stop()
            try:
                self.frame.Unbind(wx.EVT_TIMER, source=self._timer)
            except Exception:
                pass
            self._timer = None
        self._silence()

    def __enter__(self):
        return self.start()

    def __exit__(self, *_exc):
        self.stop()
        return False

    # ---------------------------------------------------------------- work --
    def _say(self, text):
        # Only ever a file that will not play: essential, the frame's rule
        # for a failure you could not otherwise hear.
        speaker = getattr(self.frame, "speaker", None)
        if speaker is not None and _level_allows(self.frame):
            speaker.say(text)

    def _silence(self):
        self._played = None
        if self.mixer is not None:
            try:
                self.mixer.stop_preview()
            except Exception:
                pass

    def _tick(self, _event):
        self._check_key()
        selected = self._selection()
        if selected != self._selected:
            self._selected = selected
            self._changed_at = time.monotonic()
            # Whatever is playing belongs to the file you have just left.
            self._silence()
        if not self.on or not selected or self._played == selected:
            self._stop_when_long_enough()
            return
        # The wait is the whole reason this is not instant: the screen reader
        # is saying the file name at the moment you arrow onto it, and a sound
        # on top of that takes the name away.
        if (time.monotonic() - self._changed_at) * 1000.0 < C.PREVIEW_DELAY_MS:
            return
        if selected in self._refused:
            return
        if not audiofile.is_supported(selected):
            self._refused.add(selected)
            self._say("%s will not play here"
                      % os.path.basename(selected))
            return
        try:
            self.mixer.play_preview(selected)
        except Exception as exc:
            # Said, and remembered. This used to return in silence and then
            # try the same broken file again on the next tick, so arrowing
            # onto a damaged sound was a preview that simply stopped working
            # with no reason given.
            self._refused.add(selected)
            self._say("%s would not play: %s"
                      % (os.path.basename(selected), exc))
            return
        self._played = selected
        self._started_at = time.monotonic()

    def _stop_when_long_enough(self):
        """Nobody wants four minutes of a song while they look for the next."""
        if (self._played
                and time.monotonic() - self._started_at > C.PREVIEW_MAX_SECONDS):
            self._silence()

    def _selection(self):
        try:
            selected = self.dialog.GetCurrentlySelectedFilename()
        except Exception:
            return None
        return selected or None

    def toggle(self):
        self.on = not self.on
        if self.board is not None:
            self.board.preview_sounds = self.on
            _board_changed(self.frame)
        if not self.on:
            self._silence()
        else:
            # Play what is already highlighted rather than waiting for a move.
            self._changed_at = 0.0
            self._played = None
        if self.frame is not None:
            # Spoken, not written: the status bar is behind a modal window
            # nobody can see past, and this is the answer to a key just
            # pressed. Same reasoning as Ctrl+L.
            self.frame.announce_answer(
                "Preview on" if self.on else "Preview off")
        return self.on


class SoundBrowserDialog(wx.Dialog):
    """Find a sound by listening to it rather than by reading its name.

    Tony, 4 September 2026: "could I press alt P P to turn on preview mode,
    so, when I arrow to a sound, it plays it once... just making it easier to
    be exact with finding sounds". Anybody who has a folder called Stings with
    forty files in it knows why: the names do not tell you which is which, and
    assigning, pressing, hearing, clearing and assigning again is four steps
    per guess.

    It is this app's own browser rather than the Windows one, and not for
    want of trying. The native dialog cannot report what is highlighted:
    wxPython does not expose SetExtraControlCreator, and without it
    GetCurrentlySelectedFilename returns an empty string on Windows every time
    it is asked. Measured, not assumed. **Browse with Windows** is still on
    this dialog for typing a path or reaching a network share.

    The preview waits a moment before it plays. The screen reader is saying
    the file name at the instant you arrow onto it, and a sound landing on top
    of that takes the name away, which is the opposite of the point.
    """

    #: Column numbers, so nothing here counts on its fingers.
    COL_NAME, COL_KIND = 0, 1

    def __init__(self, parent, start_dir="", title="Choose a sound",
                 frame=None):
        super().__init__(parent, title=title,
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = frame
        self.board = getattr(frame, "board", None)
        self.mixer = getattr(frame, "mixer", None)
        self.chosen = None
        self._rows = []
        self.folder = start_dir if os.path.isdir(start_dir) else _home_folder()

        outer = wx.BoxSizer(wx.VERTICAL)

        outer.Add(wx.StaticText(self, label=(
            "Arrow through the list. Enter opens a folder or chooses a sound.\n"
            "Backspace goes up one folder. Turn on preview and each sound "
            "plays as you reach it.")), 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Folder"), 0, wx.LEFT | wx.TOP, 10)
        self.folder_box = wx.TextCtrl(self, style=wx.TE_PROCESS_ENTER)
        self.folder_box.SetName("Folder")
        self.folder_box.SetToolTip(
            "Type a folder and press Enter to go there.")
        outer.Add(self.folder_box, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        outer.Add(wx.StaticText(self, label="&Sounds and folders"), 0,
                  wx.LEFT | wx.TOP, 10)
        self.list = wx.ListCtrl(
            self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
            size=self.FromDIP(wx.Size(520, 300)))
        self.list.SetName("Sounds and folders")
        self.list.InsertColumn(self.COL_NAME, "Name", width=self.FromDIP(340))
        self.list.InsertColumn(self.COL_KIND, "Type", width=self.FromDIP(140))
        outer.Add(self.list, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        # The preview switch. A real check box, so it has a mnemonic, a state
        # a screen reader reads back, and somewhere obvious to find it.
        self.preview = wx.CheckBox(
            self, label="&Play each sound as I reach it")
        self.preview.SetName("Play each sound as I reach it")
        self.preview.SetValue(bool(getattr(self.board, "preview_sounds", False)))
        self.preview.SetToolTip(
            "Alt+P. Each sound plays once when you land on it, and stops when "
            "you move on. It comes out of your ordinary output at the sound "
            "volume, so it sounds the way the pad will sound.")
        outer.Add(self.preview, 0, wx.ALL, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        for label, handler, tip in (
                ("&Up one folder", self._on_up, "Go to the folder above this one"),
                ("&Browse with Windows...", self._on_native,
                 "Open the ordinary Windows file window, for typing a path or "
                 "reaching a network drive")):
            button = wx.Button(self, label=label)
            button.SetToolTip(tip)
            button.Bind(wx.EVT_BUTTON, handler)
            row.Add(button, 0, wx.RIGHT, 6)
        outer.Add(row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        outer.Add(self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL),
                  0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.SetSizerAndFit(outer)

        # Landing on a row starts the clock; the clock is what plays it.
        self._preview_timer = wx.Timer(self)
        self._stop_timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, self._on_preview_due, self._preview_timer)
        self.Bind(wx.EVT_TIMER, self._on_preview_over, self._stop_timer)

        self.list.Bind(wx.EVT_LIST_ITEM_FOCUSED, self._on_moved)
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, self._on_moved)
        self.list.Bind(wx.EVT_LIST_ITEM_ACTIVATED, lambda e: self._activate())
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        self.folder_box.Bind(wx.EVT_TEXT_ENTER, self._on_typed_folder)
        self.preview.Bind(wx.EVT_CHECKBOX, self._on_preview_toggled)
        self.Bind(wx.EVT_BUTTON, self._on_ok, id=wx.ID_OK)
        self.Bind(wx.EVT_CLOSE, self._on_close)

        self._fill()
        self.list.SetFocus()

    # -------------------------------------------------------------- filling --
    def _fill(self, land_on=None):
        """Read the folder into the list. Folders first, then sounds."""
        self._stop_preview()
        folders, files = [], []
        try:
            for name in sorted(os.listdir(self.folder), key=str.lower):
                full = os.path.join(self.folder, name)
                if os.path.isdir(full):
                    folders.append((name, full, True))
                elif audiofile.is_supported(name):
                    files.append((name, full, False))
        except OSError as exc:
            wx.MessageBox("That folder cannot be read.\n\n%s" % exc,
                          "Cannot open the folder", wx.OK | wx.ICON_ERROR, self)

        rows = []
        parent = os.path.dirname(self.folder.rstrip("\\/"))
        if parent and parent != self.folder and os.path.isdir(parent):
            # A row rather than only a button: going up is the commonest move
            # in here and it should be reachable without leaving the list.
            rows.append(("Up one folder", parent, True))
        rows.extend(folders)
        rows.extend(files)
        self._rows = rows

        self.list.Freeze()
        try:
            self.list.DeleteAllItems()
            for index, (name, full, is_dir) in enumerate(rows):
                self.list.InsertItem(index, name)
                self.list.SetItem(index, self.COL_KIND,
                                  "Folder" if is_dir else
                                  os.path.splitext(full)[1].lstrip(".").upper()
                                  + " sound")
        finally:
            self.list.Thaw()

        self.folder_box.ChangeValue(self.folder)
        if rows:
            where = 0
            if land_on:
                for index, (_n, full, _d) in enumerate(rows):
                    if os.path.normcase(full) == os.path.normcase(land_on):
                        where = index
                        break
            self.list.Select(where)
            self.list.Focus(where)
        self._say_count(len(folders), len(files))

    def _say_count(self, folders, files):
        if self.frame is None:
            return
        self.frame.announce_help(
            "%s. %d sound%s, %d folder%s"
            % (os.path.basename(self.folder.rstrip("\\/")) or self.folder,
               files, "" if files == 1 else "s",
               folders, "" if folders == 1 else "s"))

    # ---------------------------------------------------------- the cursor --
    def _current(self):
        """(name, path, is_folder) for the row the cursor is on, or None."""
        index = self.list.GetFocusedItem()
        if index == wx.NOT_FOUND or not (0 <= index < len(self._rows)):
            return None
        return self._rows[index]

    def _on_moved(self, event):
        event.Skip()
        # Whatever was playing belongs to the row you have just left.
        self._stop_preview()
        if not self.preview.GetValue():
            return
        current = self._current()
        if current is None or current[2]:
            return
        self._preview_timer.Start(C.PREVIEW_DELAY_MS, oneShot=True)

    def _on_preview_due(self, _event):
        current = self._current()
        if current is None or current[2] or self.mixer is None:
            return
        try:
            self.mixer.play_preview(current[1])
        except Exception:
            return                  # a file that will not open is not a crash
        self._stop_timer.Start(int(C.PREVIEW_MAX_SECONDS * 1000), oneShot=True)

    def _on_preview_over(self, _event):
        self._stop_preview()

    def _stop_preview(self):
        self._preview_timer.Stop()
        self._stop_timer.Stop()
        if self.mixer is not None:
            try:
                self.mixer.stop_preview()
            except Exception:
                pass

    def _on_preview_toggled(self, event):
        event.Skip()
        if self.board is not None:
            self.board.preview_sounds = bool(self.preview.GetValue())
            _board_changed(self.frame)
        if self.preview.GetValue():
            self._on_moved(_Dummy())
        else:
            self._stop_preview()

    # --------------------------------------------------------------- input --
    def _on_key(self, event):
        code = event.GetKeyCode()
        if code == wx.WXK_BACK or (event.AltDown() and code == wx.WXK_UP):
            self._on_up(None)
            return
        event.Skip()

    def _activate(self):
        """Enter, or a double click. Open a folder, or take a sound."""
        current = self._current()
        if current is None:
            return
        if current[2]:
            self._go(current[1], land_on=self.folder)
            return
        self._choose(current[1])

    def _go(self, folder, land_on=None):
        if not os.path.isdir(folder):
            return
        self.folder = os.path.abspath(folder)
        self._fill(land_on=land_on)
        self.list.SetFocus()

    def _on_up(self, _event):
        parent = os.path.dirname(self.folder.rstrip("\\/"))
        if parent and parent != self.folder and os.path.isdir(parent):
            self._go(parent, land_on=self.folder)
        elif self.frame is not None:
            self.frame.announce("That is the top of this drive")

    def _on_typed_folder(self, event):
        event.Skip()
        typed = self.folder_box.GetValue().strip().strip('"')
        if os.path.isdir(typed):
            self._go(typed)
        elif os.path.isfile(typed) and audiofile.is_supported(typed):
            self._choose(typed)
        elif self.frame is not None:
            self.frame.announce("There is no folder called that")

    def _on_ok(self, event):
        current = self._current()
        if current is not None and current[2]:
            # OK on a folder means open it, which is what pressing Enter on it
            # does. Closing the dialog with a folder as the answer would hand
            # the caller something it cannot play.
            self._activate()
            return
        if current is None:
            event.Skip()
            return
        self._choose(current[1])

    def _choose(self, path):
        self._stop_preview()
        self.chosen = path
        self.EndModal(wx.ID_OK)

    def _on_native(self, _event):
        """The ordinary Windows window, which previews too.

        Tony prefers this layout and so do most people: it is the window they
        already know. Alt+P switches previewing on and off in there, because a
        native dialog has nowhere to put a check box of ours.
        """
        self._stop_preview()
        current = self._current()
        with wx.FileDialog(self, "Choose a sound", wildcard=C.AUDIO_WILDCARD,
                           defaultDir=self.folder,
                           defaultFile=(os.path.basename(current[1])
                                        if current and not current[2] else ""),
                           style=wx.FD_OPEN | wx.FD_FILE_MUST_EXIST) as dialog:
            with NativePreview(dialog, self.frame,
                               on=self.preview.GetValue()) as preview:
                chosen = dialog.ShowModal() == wx.ID_OK
                still_on = preview.on
            # Alt+P in there is the same switch as the box out here.
            if still_on != self.preview.GetValue():
                self.preview.SetValue(still_on)
            if chosen:
                self._choose(dialog.GetPath())

    def _on_close(self, event):
        self._stop_preview()
        event.Skip()

    def EndModal(self, code):
        self._stop_preview()
        return super().EndModal(code)


class _Dummy:
    """A stand-in for an event, for the one place that calls a handler."""

    def Skip(self):
        pass


def _home_folder():
    for candidate in (os.path.expanduser("~\\Music"), os.path.expanduser("~")):
        if os.path.isdir(candidate):
            return candidate
    return os.getcwd()


def audio_file_dialog(parent, start_dir="", title="Choose a sound", frame=None):
    """Shared open dialog, remembering where the user was last time.

    This app's own browser, so a sound can be auditioned while you look for
    it. Falls back to the Windows one if anything at all goes wrong building
    it: choosing a file is not something to lose over a preview.
    """
    try:
        with SoundBrowserDialog(parent, start_dir, title,
                                frame=frame or parent) as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return None
            return dialog.chosen
    except Exception:
        holder = frame or parent
        with wx.FileDialog(parent, title, wildcard=C.AUDIO_WILDCARD,
                           defaultDir=start_dir if os.path.isdir(start_dir) else "",
                           style=wx.FD_OPEN | wx.FD_FILE_MUST_EXIST) as dialog:
            with NativePreview(dialog, holder,
                               on=bool(getattr(getattr(holder, "board", None),
                                               "preview_sounds", False))):
                if dialog.ShowModal() != wx.ID_OK:
                    return None
            return dialog.GetPath()


class FeedbackDialog(wx.Dialog):
    """Say what happened, pick what kind of thing it is, send it.

    Two controls and a read-back. The read-back is the part that matters: it
    shows exactly what will leave the machine, because a window that says
    "diagnostics are attached" and does not say which is asking to be trusted
    rather than earning it.
    """

    def __init__(self, parent, frame=None):
        super().__init__(parent, title="Submit feedback",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = frame

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "Tell us what happened, or what would make this better.\n"
            "It goes straight to the person who wrote the app.")),
            0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="What &kind of feedback"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.kind = wx.Choice(self, choices=[label for _key, label
                                             in feedback.TYPES])
        self.kind.SetName("What kind of feedback")
        self.kind.SetSelection(0)
        self.kind.Bind(wx.EVT_CHOICE, lambda _e: self._refresh())
        outer.Add(self.kind, 0, wx.EXPAND | wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Your message"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.message = wx.TextCtrl(self, style=wx.TE_MULTILINE)
        self.message.SetName("Your message")
        self.message.Bind(wx.EVT_TEXT, lambda _e: self._refresh())
        outer.Add(self.message, 1, wx.EXPAND | wx.ALL, 10)

        # W, not S: Submit has S, and two of one letter is a letter that
        # only moves between them. The preview is the one read, not used.
        outer.Add(wx.StaticText(self, label="What &will be sent"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.preview = wx.TextCtrl(
            self, style=wx.TE_MULTILINE | wx.TE_READONLY | wx.TE_DONTWRAP)
        self.preview.SetName("What will be sent")
        outer.Add(self.preview, 1, wx.EXPAND | wx.ALL, 10)

        buttons = self.CreateStdDialogButtonSizer(wx.OK | wx.CANCEL)
        self.submit = self.FindWindowById(wx.ID_OK)
        if self.submit is not None:
            self.submit.SetLabel("&Submit")
            self.submit.Enable(False)
        cancel = self.FindWindowById(wx.ID_CANCEL)
        if cancel is not None:
            cancel.SetLabel("Cancel")
        outer.Add(buttons, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetSize((640, 560))
        self._refresh()
        self.kind.SetFocus()

    @property
    def feedback_type(self):
        index = self.kind.GetSelection()
        if index < 0:
            return feedback.TYPES[0][0]
        return feedback.TYPES[index][0]

    @property
    def text(self):
        return self.message.GetValue().strip()

    def _refresh(self):
        """Keep the read-back honest as the message is typed."""
        report = feedback.build(self.feedback_type, self.text, self.frame)
        self.preview.SetValue(feedback.readable(report))
        if self.submit is not None:
            # Nothing to send is not a thing to send. An empty report is
            # refused by the server anyway, and would sit in the queue for
            # ever being retried.
            self.submit.Enable(bool(self.text))


class SourceControlDialog(wx.Dialog):
    """Mute, solo, rename or remove a source, while the show is going out.

    Tony asked for this twice, and the second shape is the one that is here.

    5 September 2026: "a running source list that has a mute or solo option
    next to each one... arrow up and down to read the individual sources that
    are enabled and left and right arrow to cycle between mute, solo, rename,
    or delete." That shipped, and left and right cycling an action is a MODE:
    something to remember, and something the window has to keep announcing
    because nothing on screen says which of the four you are on.

    8 September 2026: "can you turn mute and solo actions into checkboxes,
    checked for soloed or muted... and the rename and delete functions are
    buttons." Which is right, and it is right for a reason worth keeping.
    **Mute and solo are STATES and rename and remove are ACTIONS.** A check
    box is what a state looks like in Windows: it reads out "checked" or "not
    checked" when you arrive on it without being asked, and Space toggles it
    the way Space toggles every check box anywhere. A button is what an
    action looks like. The mode is gone.

    **Two check boxes below the list, rather than ticks inside it.** A
    wx.ListCtrl has one check box per ROW, not per column, so it could carry
    mute or solo but never both. The list goes on saying both as columns,
    which is what a screen reader reads while arrowing, and the check boxes
    act on whichever row the cursor is on.

    Every source keeps a number, and it is the position in the list rather
    than anything to do with the name. Renaming one does not renumber it, and
    the number is what you say out loud when you are telling somebody which
    fader you mean.
    """


    def __init__(self, parent):
        super().__init__(parent, title="Source control",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = parent
        self.changed = False
        #: True while the check boxes are being set to match the selected
        #: row. Without it, SetValue raises EVT_CHECKBOX, the handler applies
        #: that value straight back to the source, and arrowing down a list
        #: silently mutes everything it touches.
        self._syncing = False

        outer = wx.BoxSizer(wx.VERTICAL)
        note = wx.StaticText(
            self, label="Up and down choose a source. Tab to the boxes and "
                        "buttons for what to do with it.")
        note.Wrap(self.FromDIP(520))
        outer.Add(note, 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Sources"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(540, 190))
        self.list.SetName("Sources")
        self.list.InsertColumn(0, "Number", width=70)
        self.list.InsertColumn(1, "Source", width=210)
        self.list.InsertColumn(2, "Muted", width=70)
        self.list.InsertColumn(3, "Solo", width=60)
        self.list.InsertColumn(4, "On air", width=70)
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, self._on_row)
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        # The two states. Their labels never change, because a control's
        # accessible name must not be rewritten on a VALUE change: it is the
        # tick that carries the value, and rewriting the name restarts the
        # announcement mid sentence.
        states = wx.BoxSizer(wx.HORIZONTAL)
        self.muted = wx.CheckBox(self, label="&Muted")
        self.muted.SetToolTip("This source stops going out, and stops being "
                              "recorded. You go on hearing everything else.")
        self.muted.Bind(wx.EVT_CHECKBOX, self._on_muted)
        states.Add(self.muted, 0, wx.RIGHT, 18)
        self.soloed = wx.CheckBox(self, label="S&olo")
        self.soloed.SetToolTip("Only the soloed sources go out. Everything "
                               "else is silent until nothing is soloed.")
        self.soloed.Bind(wx.EVT_CHECKBOX, self._on_soloed)
        states.Add(self.soloed, 0)
        outer.Add(states, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.doing = wx.StaticText(self, label="")
        outer.Add(self.doing, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # The two actions, beside the Close button rather than inside the
        # standard sizer: neither is an OK or a Cancel, and Windows moves
        # anything put in there to where it thinks it belongs.
        row = wx.BoxSizer(wx.HORIZONTAL)
        self.rename = wx.Button(self, label="&Rename...")
        self.rename.Bind(wx.EVT_BUTTON, lambda _e: self._do_rename())
        row.Add(self.rename, 0, wx.RIGHT, 8)
        self.remove = wx.Button(self, label="Remo&ve...")
        self.remove.Bind(wx.EVT_BUTTON, lambda _e: self._do_remove())
        row.Add(self.remove, 0)
        row.AddStretchSpacer()
        close = wx.Button(self, wx.ID_CANCEL, "&Close")
        row.Add(close, 0)
        outer.Add(row, 0, wx.EXPAND | wx.ALL, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.refresh(0)
        self.list.SetFocus()

    # --------------------------------------------------------------- rows --
    def rows(self):
        return self.frame.source_rows()

    def refresh(self, keep=None):
        if keep is None:
            keep = max(0, self.list.GetFirstSelected())
        self.list.DeleteAllItems()
        soloed = self.frame.anything_soloed()
        for at, (kind, label, holder) in enumerate(self.rows()):
            number = "Mic" if kind == "mic" else str(at)
            self.list.InsertItem(at, number)
            self.list.SetItem(at, 1, label)
            self.list.SetItem(at, 2, "yes" if holder.muted else "no")
            self.list.SetItem(at, 3, "yes" if holder.soloed else "no")
            if kind == "mic":
                live = bool(getattr(holder, "on_air", False))
            else:
                live = holder.wants_air(soloed)
            self.list.SetItem(at, 4, "yes" if live else "no")
        if self.list.GetItemCount():
            keep = max(0, min(keep, self.list.GetItemCount() - 1))
            self.list.Select(keep)
            self.list.Focus(keep)
        self._show_action()

    def _selected(self):
        at = self.list.GetFirstSelected()
        rows = self.rows()
        return rows[at] if 0 <= at < len(rows) else None

    def _show_action(self, speak=False):
        """Point the check boxes and buttons at the row the cursor is on.

        `_syncing` is not optional. SetValue raises EVT_CHECKBOX in wx, so
        without it every arrow keypress would run the handler and write the
        newly displayed value straight back onto the source, which on a list
        of eight would look like arrowing down muted everything it touched.
        """
        chosen = self._selected()
        self._syncing = True
        try:
            if chosen is None:
                self.doing.SetLabel("")
                for control in (self.muted, self.soloed, self.rename,
                                self.remove):
                    control.Enable(False)
                return
            kind, label, holder = chosen
            self.muted.Enable(True)
            self.soloed.Enable(True)
            self.muted.SetValue(bool(holder.muted))
            self.soloed.SetValue(bool(holder.soloed))
            # The microphone is not one of the user's sources: it has its own
            # settings and Ctrl+M. Disabled, not hidden, so the reason can be
            # read rather than guessed at from an absence.
            self.rename.Enable(kind != "mic")
            self.remove.Enable(kind != "mic")
            self.doing.SetLabel(
                "%s. The boxes and buttons below act on this one." % label
                if kind != "mic" else
                "%s. It cannot be renamed or removed; Ctrl+M turns it off."
                % label)
        finally:
            self._syncing = False
        if speak and chosen is not None:
            self._speak(chosen[1])

    # ---------------------------------------------------- the two states --
    def _on_muted(self, _event=None):
        if self._syncing:
            return
        chosen = self._selected()
        if chosen is None:
            return
        _kind, label, holder = chosen
        holder.muted = bool(self.muted.GetValue())
        self.frame.apply_source_mixing()
        self.changed = True
        self._speak("%s %s" % (label, "muted" if holder.muted else "unmuted"))
        self.refresh(self.list.GetFirstSelected())

    def _on_soloed(self, _event=None):
        if self._syncing:
            return
        chosen = self._selected()
        if chosen is None:
            return
        _kind, label, holder = chosen
        holder.soloed = bool(self.soloed.GetValue())
        self.frame.apply_source_mixing()
        self.changed = True
        if holder.soloed:
            self._speak("%s soloed. Everything else is silent." % label)
        else:
            self._speak("%s no longer soloed%s"
                        % (label, "" if self.frame.anything_soloed()
                           else ". Everything is back"))
        self.refresh(self.list.GetFirstSelected())

    # --------------------------------------------------- the two actions --
    def _do_rename(self):
        chosen = self._selected()
        if chosen is None:
            return
        kind, _label, holder = chosen
        if kind == "mic":
            self._speak("The microphone is always called the microphone")
            return
        at = self.list.GetFirstSelected()
        self._rename(holder)
        self.refresh(at)
        self.list.SetFocus()

    def _do_remove(self):
        chosen = self._selected()
        if chosen is None:
            return
        kind, label, holder = chosen
        if kind == "mic":
            self._speak("The microphone cannot be removed. "
                        "Ctrl+M turns it off.")
            return
        at = self.list.GetFirstSelected()
        self._remove(holder, label)
        # The row that was removed is gone, so the cursor lands on the one
        # that took its place rather than off the end of the list.
        self.refresh(min(at, max(0, self.list.GetItemCount() - 2)))
        self.list.SetFocus()

    # --------------------------------------------------------------- keys --
    def _on_row(self, event):
        self._show_action()
        event.Skip()

    def _on_key(self, event):
        code = event.GetKeyCode()
        # F2 renames and Delete removes, the same two keys as everywhere else
        # in this app and in Windows. They are shortcuts to the buttons rather
        # than a second way of doing it.
        if code == wx.WXK_F2:
            self._do_rename()
            return
        if code in (wx.WXK_DELETE, wx.WXK_NUMPAD_DELETE):
            self._do_remove()
            return
        # A digit jumps to that source, which is what the numbers are for.
        if ord("1") <= code <= ord("8"):
            at = code - ord("1") + 1
            if at < self.list.GetItemCount():
                self.list.Select(at)
                self.list.Focus(at)
            return
        if code == ord("0") and self.list.GetItemCount():
            self.list.Select(0)
            self.list.Focus(0)
            return
        event.Skip()

    def _rename(self, source):
        # `ask_text` hands back the DIALOG, not the words. Treated as a
        # string it raised, so F2 and the Rename button did nothing at all.
        with ask_text(self, "What should this source be called?",
                      "Rename a source", source.name) as asked:
            if asked.ShowModal() != wx.ID_OK:
                self._speak("Left as %s" % source.name)
                return
            name = asked.GetValue().strip()
        if not name or name == source.name:
            return
        source.name = name
        self._save()
        self.changed = True
        self._speak("Renamed to %s" % name)

    def _remove(self, source, label):
        if wx.MessageBox("Remove %s?\n\nIt stops going out and its settings "
                         "are forgotten." % label, "Remove a source",
                         wx.YES_NO | wx.NO_DEFAULT | wx.ICON_QUESTION,
                         self) != wx.YES:
            self._speak("Kept")
            return
        try:
            source.close()
        except Exception:
            pass
        self.frame.sources = [s for s in self.frame.sources if s is not source]
        self.frame.source_group.sources = self.frame.sources
        self._save()
        self.frame.apply_source_mixing()
        self.changed = True
        self._speak("Removed %s" % label)

    def _save(self):
        self.frame.board.sources = [s.to_dict() for s in self.frame.sources]
        self.frame._touch()

    def _speak(self, text):
        speaker = getattr(self.frame, "announce_answer", None)
        if speaker is not None:
            speaker(text)


class SourcesDialog(wx.Dialog):
    """Other things to put on the air besides your own voice.

    Tony, 5 September 2026: "Add sources to a running stream, so in addition
    to the microphone, it also can catch the audio from teamtalk.exe or,
    Google Chrome chrome.exe."

    A list, and the settings for whichever row you are on underneath it. Not a
    row of little windows: with a screen reader, one list you arrow down and
    one set of controls that follow it is far less to hear than a separate
    dialog per source, and it is the same shape as the Voice tab.
    """

    CHANNELS = list(C.SOURCE_CHANNELS)

    def __init__(self, parent, entries=None):
        super().__init__(parent, title="Audio sources",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.entries = [dict(entry) for entry in (entries or [])]
        self.devices = sources.available_inputs()
        self._loading = False

        outer = wx.BoxSizer(wx.VERTICAL)
        self._say(outer,
                  "Other things to put on the air besides your own voice. A "
                  "source can be a sound card or a cable, or it can be one "
                  "program: Windows hands over exactly what that program is "
                  "playing and nothing else, with no setting up in the "
                  "program itself. Your screen reader is in the list too, so "
                  "you can put it on air.")

        outer.Add(wx.StaticText(self, label="&Sources"), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(560, 150))
        self.list.SetName("Sources")
        self.list.InsertColumn(0, "Name", width=140)
        self.list.InsertColumn(1, "Kind", width=80)
        self.list.InsertColumn(2, "Taking from", width=210)
        self.list.InsertColumn(3, "On air", width=70)
        self.list.InsertColumn(4, "You hear it", width=90)
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, self._on_pick)
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        buttons = wx.BoxSizer(wx.HORIZONTAL)
        add = wx.Button(self, label="&Add a source")
        add.Bind(wx.EVT_BUTTON, self._on_add)
        buttons.Add(add, 0, wx.RIGHT, 8)
        self.remove = wx.Button(self, label="&Remove this one")
        self.remove.Bind(wx.EVT_BUTTON, self._on_remove)
        buttons.Add(self.remove, 0)
        outer.Add(buttons, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        grid = wx.FlexGridSizer(0, 2, 8, 8)
        grid.AddGrowableCol(1, 1)

        def field(label, make, name):
            text = wx.StaticText(self, label=label)
            grid.Add(text, 0, wx.ALIGN_CENTER_VERTICAL)
            control = make()
            name_field(control, name)
            grid.Add(control, 1, wx.EXPAND)
            return control

        self.name = field("Call&ed", lambda: wx.TextCtrl(self), "Called")
        self.name.Bind(wx.EVT_TEXT, self._on_edit)

        self.kind = field(
            "&Take audio from",
            lambda: wx.Choice(self, choices=["A sound card or cable",
                                             "One program"]),
            "Take audio from")
        self.kind.Bind(wx.EVT_CHOICE, self._on_kind)

        self.device = field(
            "&Device",
            lambda: wx.Choice(self, choices=["Nothing chosen"] + [
                "%s - %s" % (d["name"], d["hostapi"]) for d in self.devices]),
            "Device")
        self.device.Bind(wx.EVT_CHOICE, self._on_edit)

        self.program = field(
            "&Program",
            lambda: wx.Choice(self, choices=["Nothing chosen"]),
            "Program")
        self.program.Bind(wx.EVT_CHOICE, self._on_edit)
        self._program_names = [""]
        self._refresh_programs()

        self.channel = field(
            "Which &channel",
            lambda: wx.Choice(self, choices=[t for _k, t in self.CHANNELS]),
            "Which channel")
        self.channel.Bind(wx.EVT_CHOICE, self._on_edit)

        self.gain = field(
            "&Gain in decibels",
            lambda: wx.Slider(self, value=0, minValue=int(C.MIN_MIC_GAIN_DB),
                              maxValue=int(C.MAX_MIC_GAIN_DB),
                              style=wx.SL_HORIZONTAL),
            "Gain in decibels")
        self.gain.Bind(wx.EVT_SLIDER, self._on_edit)
        outer.Add(grid, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self.on_air = wx.CheckBox(self, label="Put this on the a&ir")
        self.on_air.Bind(wx.EVT_CHECKBOX, self._on_edit)
        outer.Add(self.on_air, 0, wx.LEFT | wx.RIGHT | wx.TOP, 10)
        self.monitor = wx.CheckBox(self, label="&Hear it yourself")
        self.monitor.SetToolTip(
            "Off, it goes out and you do not hear it, which is right when the "
            "sound is already coming out of your speakers from the program "
            "itself. On, it comes back on What I listen on.")
        self.monitor.Bind(wx.EVT_CHECKBOX, self._on_edit)
        outer.Add(self.monitor, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # Darrell, 10 September 2026: "when using external audio sources,
        # there is some lag there ... in obs, we can adjust the offset for the
        # source, so it does not lag as much."
        delay_row = wx.BoxSizer(wx.HORIZONTAL)
        delay_row.Add(wx.StaticText(self, label="Hold this source bac&k, "
                                               "milliseconds"), 0,
                      wx.ALIGN_CENTRE_VERTICAL | wx.RIGHT, 8)
        self.delay = wx.SpinCtrl(self, min=0, max=int(C.MAX_SOURCE_DELAY_MS),
                                 initial=0)
        name_field(self.delay, "Hold this source back, milliseconds")
        self.delay.Bind(wx.EVT_SPINCTRL, self._on_edit)
        delay_row.Add(self.delay, 0)
        outer.Add(delay_row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # Said out loud, because it surprises everybody once and it is the
        # difference between the control working and the control seeming
        # broken.
        why = wx.StaticText(
            self, label=("This can only make a source LATER. If a capture "
                         "card is running BEHIND everything else, hold the "
                         "other sources back instead. OBS works the same "
                         "way."))
        why.Wrap(self.FromDIP(520))
        outer.Add(why, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.StdDialogButtonSizer()
        ok = wx.Button(self, wx.ID_OK)
        ok.SetDefault()
        row.AddButton(ok)
        row.AddButton(wx.Button(self, wx.ID_CANCEL))
        row.Realize()
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self._refresh(0)
        self.list.SetFocus()

    def _programs(self):
        """What can be captured, refreshed every time the picker is opened.

        Programs with a window, anything that has audio open, and every screen
        reader that is running whether it is speaking or not. Asked for again
        each time, because the whole point is to catch a program that was
        opened a minute ago.
        """
        return proccapture.running_programs()

    def _say(self, sizer, text):
        note = wx.StaticText(self, label=text)
        note.Wrap(self.FromDIP(540))
        sizer.Add(note, 0, wx.ALL, 10)

    # -------------------------------------------------------------- rows --
    @property
    def result(self):
        return [dict(entry) for entry in self.entries]

    def _selected(self):
        index = self.list.GetFirstSelected()
        return index if 0 <= index < len(self.entries) else None

    def _refresh(self, keep=None):
        self.list.DeleteAllItems()
        for row, entry in enumerate(self.entries):
            self.list.InsertItem(row, entry.get("name") or "Source")
            self._write_row(row)
        if self.entries:
            keep = max(0, min(keep if keep is not None else 0,
                              len(self.entries) - 1))
            self.list.Select(keep)
            self.list.Focus(keep)
        self._load()

    def _load(self):
        """Put the selected source into the controls underneath."""
        index = self._selected()
        on = index is not None
        for control in (self.name, self.device, self.channel, self.gain,
                        self.on_air, self.monitor, self.remove):
            control.Enable(on)
        self._loading = True
        try:
            entry = self.entries[index] if on else {}
            self.name.SetValue(entry.get("name", "") if on else "")
            self.kind.SetSelection(
                1 if entry.get("kind") == sources.Source.PROGRAM else 0)
            wanted = entry.get("device_name", "")
            found = 0
            for at, device in enumerate(self.devices):
                if device["name"] == wanted:
                    found = at + 1
                    break
            self.device.SetSelection(found if on else 0)
            keys = [key for key, _text in self.CHANNELS]
            channel = entry.get("channel", "mix")
            # Anything unknown reads as "mix", which is what Source makes of
            # it, never as whatever happens to be first in the list.
            self.channel.SetSelection(keys.index(channel if channel in keys
                                                 else "mix"))
            self.gain.SetValue(int(round(float(entry.get("gain_db", 0.0) or 0))))
            try:
                self.delay.SetValue(int(float(entry.get("delay_ms", 0) or 0)))
            except (TypeError, ValueError):
                self.delay.SetValue(0)
            self.on_air.SetValue(bool(entry.get("on_air", True)))
            self.monitor.SetValue(bool(entry.get("monitor", False)))
            self._show_for_kind(entry.get("program", "") if on else "")
        finally:
            self._loading = False

    def _on_pick(self, event):
        self._load()
        event.Skip()

    def _refresh_programs(self, wanted=""):
        """Rebuild the program list, keeping whatever was chosen."""
        found = self._programs()
        self._program_names = [""] + [entry["name"] for entry in found]
        labels = ["Nothing chosen"] + [self._program_label(entry)
                                       for entry in found]
        # A program that was chosen and has since been closed stays in the
        # list, or choosing it again would mean starting it first.
        if wanted and wanted not in self._program_names:
            self._program_names.append(wanted)
            labels.append("%s, not running" % wanted)
        self.program.Set(labels)
        self.program.SetSelection(self._program_names.index(wanted)
                                  if wanted in self._program_names else 0)

    @staticmethod
    def _program_label(entry):
        """One line in the picker, saying what it is and why it is there.

        A program with no window needs the second half of that. "obs64.exe"
        on its own reads like something has gone wrong; "obs64.exe, has audio
        open" reads like an answer.
        """
        name = entry.get("name") or ""
        title = entry.get("title") or ""
        kind = entry.get("kind") or "window"
        if kind == "reader":
            return "%s, %s screen reader" % (name, title or name)
        if title:
            return "%s, %s" % (name, title)
        if kind == "audio":
            return "%s, has audio open" % name
        return name

    def _on_kind(self, event):
        """A source is either a device or a program, never both."""
        index = self._selected()
        if index is not None and not self._loading:
            entry = self.entries[index]
            entry["kind"] = (sources.Source.PROGRAM
                             if self.kind.GetSelection() == 1
                             else sources.Source.DEVICE)
            self._load()
            self._write_row(index)
        event.Skip()

    def _show_for_kind(self, program):
        on = self.kind.GetSelection() == 1
        self.program.Enable(on)
        self.device.Enable(not on)
        self.channel.Enable(not on)
        if on:
            self._refresh_programs(program)

    def _on_edit(self, event):
        """Write the controls back into the row as they are changed."""
        if not self._loading:
            index = self._selected()
            if index is not None:
                entry = self.entries[index]
                entry["name"] = self.name.GetValue().strip() or "Source"
                at = self.device.GetSelection() - 1
                if 0 <= at < len(self.devices):
                    entry["device_name"] = self.devices[at]["name"]
                    entry["device_hostapi"] = self.devices[at]["hostapi"]
                else:
                    entry["device_name"] = ""
                    entry["device_hostapi"] = ""
                picked = self.program.GetSelection()
                entry["program"] = (self._program_names[picked]
                                    if 0 <= picked < len(self._program_names)
                                    else "")
                entry["channel"] = self.CHANNELS[
                    max(0, self.channel.GetSelection())][0]
                entry["gain_db"] = float(self.gain.GetValue())
                entry["delay_ms"] = float(self.delay.GetValue())
                entry["on_air"] = self.on_air.GetValue()
                entry["monitor"] = self.monitor.GetValue()
                self._write_row(index)
        event.Skip()

    def _write_row(self, index):
        """Update the list, and only the columns.

        Rewriting the whole row moves the cursor, and moving the cursor under
        somebody who is still typing a name is how a list makes a screen
        reader start the row again mid word.
        """
        entry = self.entries[index]
        program = entry.get("kind") == sources.Source.PROGRAM
        self.list.SetItem(index, 0, entry.get("name") or "Source")
        self.list.SetItem(index, 1, "Program" if program else "Device")
        self.list.SetItem(index, 2,
                          (entry.get("program") if program
                           else entry.get("device_name")) or "nothing chosen")
        self.list.SetItem(index, 3, "yes" if entry.get("on_air") else "no")
        self.list.SetItem(index, 4, "yes" if entry.get("monitor") else "no")

    def _on_add(self, _event):
        if len(self.entries) >= sources.MAX_SOURCES:
            self._speak("That is as many sources as this will take")
            return
        self.entries.append({"name": "Source %d" % (len(self.entries) + 1),
                             "kind": sources.Source.DEVICE,
                             "device_name": "", "device_hostapi": "",
                             "program": "", "gain_db": 0.0,
                             "channel": C.DEFAULT_SOURCE_CHANNEL,
                             "delay_ms": 0.0,
                             "on_air": True, "monitor": False})
        self._refresh(len(self.entries) - 1)
        self.name.SetFocus()
        self.name.SelectAll()
        self._speak("Added. Choose what it takes audio from.")

    def _on_remove(self, _event):
        index = self._selected()
        if index is None:
            return
        gone = self.entries.pop(index)
        self._refresh(min(index, len(self.entries) - 1) if self.entries else None)
        self._speak("Removed %s" % (gone.get("name") or "it"))

    def _speak(self, text):
        speaker = getattr(self.GetParent(), "announce_answer", None)
        if speaker is not None:
            speaker(text)


class StreamStatsDialog(wx.Dialog):
    """Who is listening, and to what.

    Two things a presenter wants mid show and cannot get from the app
    otherwise: how many people are out there, and whether what the server
    thinks is playing matches what actually is.

    Everything here is asked of the server on a thread, because a station
    that has gone away takes seconds to say so and this window must not be
    one of the things that freezes when it does.

    The list is the whole window on purpose. A summary line that has to be
    hunted for is a summary line nobody reads, so it is also spoken, and it is
    spoken again only when the number CHANGES: a window that says "nobody is
    listening" every fifteen seconds is a window you close.
    """

    #: How often it asks again. Icecast counts a listener the moment they
    #: connect, so this is about how fresh the number feels rather than about
    #: catching anything.
    REFRESH_MS = 15000

    def __init__(self, parent, settings, on_air=False):
        super().__init__(parent, title="Who is listening",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.settings = dict(settings or {})
        self.on_air = bool(on_air)
        self._said = None
        self._busy = False

        outer = wx.BoxSizer(wx.VERTICAL)

        # A real label in front of it. SetName is not what a screen reader
        # reads on Windows; the static text before the control is.
        outer.Add(wx.StaticText(self, label="&What the server says"), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)
        self.summary = wx.TextCtrl(
            self, style=wx.TE_READONLY | wx.TE_MULTILINE, size=(-1, 66),
            value="Asking the server...")
        self.summary.SetName("What the server says")
        outer.Add(self.summary, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        outer.Add(wx.StaticText(self, label="&Streams"), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)
        self.list = wx.ListCtrl(
            self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL, size=(560, 200))
        self.list.SetName("Streams")
        self.list.InsertColumn(0, "Stream", width=190)
        self.list.InsertColumn(1, "Listening", width=90)
        self.list.InsertColumn(2, "Most at once", width=100)
        self.list.InsertColumn(3, "Playing", width=250)
        self.list.SetToolTip(
            "Every stream on the server, not only yours. A station running "
            "automation has its listeners on the output rather than on the "
            "feed you are sending.")
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        self.note = wx.StaticText(self, label="")
        outer.Add(self.note, 0, wx.LEFT | wx.RIGHT, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        again = wx.Button(self, label="&Ask again")
        again.Bind(wx.EVT_BUTTON, lambda _e: self.ask())
        row.Add(again, 0, wx.RIGHT, 8)
        row.AddStretchSpacer()
        close = wx.Button(self, wx.ID_CANCEL, "&Close")
        row.Add(close, 0)
        outer.Add(row, 0, wx.EXPAND | wx.ALL, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.list.SetFocus()

        self._timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, lambda _e: self.ask(quiet=True), self._timer)
        self._timer.Start(self.REFRESH_MS)
        self.Bind(wx.EVT_CLOSE, self._on_close)
        self.ask()

    # ------------------------------------------------------------- asking --
    def ask(self, quiet=False):
        """Off the interface thread, always. A dead server takes seconds."""
        if self._busy:
            return
        self._busy = True
        settings = dict(self.settings)

        def work():
            stats = streamstats.fetch(settings)
            wx.CallAfter(self._arrived, stats, quiet)

        threading.Thread(target=work, daemon=True).start()

    def _arrived(self, stats, quiet):
        self._busy = False
        if not self:
            return                      # the window closed while it was asking
        self.summary.SetValue(stats.summary())
        self.note.SetLabel("Answered by %s" % stats.source if stats.source
                           else "")
        keep = self.list.GetFirstSelected()
        self.list.DeleteAllItems()
        for row, mount in enumerate(stats.mounts):
            name = mount.name or mount.mount or "A stream"
            if mount.ours:
                name += " (yours)"
            self.list.InsertItem(row, name)
            self.list.SetItem(row, 1, str(mount.listeners))
            self.list.SetItem(row, 2, str(mount.peak) if mount.peak else "")
            self.list.SetItem(row, 3, mount.title or "")
        if self.list.GetItemCount():
            keep = max(0, min(keep, self.list.GetItemCount() - 1))
            self.list.Select(keep)
            self.list.Focus(keep)

        # Spoken only when it has changed. Every fifteen seconds otherwise,
        # which would make the window unusable with a screen reader running.
        said = stats.summary()
        if said != self._said:
            self._said = said
            if not quiet or self.IsShown():
                speak = getattr(self.GetParent(), "announce_answer", None)
                if speak is not None:
                    speak(said)

    def _on_close(self, event):
        self._timer.Stop()
        event.Skip()


class DonateDialog(wx.Dialog):
    """The occasional word about donating. Never more than a word.

    A read-only box rather than a message box, so the whole thing can be
    arrowed back through at whatever pace suits - and so a screen reader user
    gets the same text as everybody else rather than a sentence spoken once.
    """

    MESSAGE = (
        "TG Drop Deck is free, and it will carry on being free.\n"
        "\n"
        "Donations go into development, server costs, and new products for "
        "TG Studios users. If you enjoy using Drop Deck and you would like to "
        "be part of the team, please consider a small contribution of "
        "whatever size suits you.\n"
        "\n"
        "If you would like it to be, your name goes on a public contributors "
        "list. And if you would rather not, you are a rockstar either way.\n"
        "\n"
        "This asks about once a week at most, and never in your first week. "
        "Help, Donate, is here whenever you want it.")

    def __init__(self, parent, message=None):
        super().__init__(parent, title="Drop Deck is free",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label="&About donating"), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)
        self.text = wx.TextCtrl(
            self, value=message or self.MESSAGE,
            style=wx.TE_MULTILINE | wx.TE_READONLY)
        self.text.SetName("About donating")
        outer.Add(self.text, 1, wx.EXPAND | wx.ALL, 10)

        self.never = wx.CheckBox(self, label="Do not ask me about this a&gain")
        self.never.SetToolTip(
            "Help, Donate, still opens the page whenever you want it.")
        outer.Add(self.never, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        donate = wx.Button(self, wx.ID_OK, "&Donate")
        donate.SetToolTip("Opens the TG Studios donate page in your browser")
        donate.SetDefault()
        row.Add(donate, 0, wx.RIGHT, 6)
        row.Add(wx.Button(self, wx.ID_CANCEL, "&No thank you"), 0)
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetSize((560, 420))
        self.text.SetFocus()
        self.text.SetInsertionPoint(0)

    @property
    def never_again(self):
        return bool(self.never.GetValue())


class StreamHelpDialog(wx.Dialog):
    """How to set up each platform, in the app rather than only on the web.

    The manual is on the website so a confusing sentence can be fixed the same
    day. That is right for the manual and wrong for this: setting up streaming
    is the one job somebody does with the app open, one field at a time, and
    telling them to go and find a web page mid task is telling them to lose
    their place.

    So the steps live here too, and both come from `streamhelp.py` so they
    cannot drift apart.

    **A read only multiline box, not a web view and not a list.** A screen
    reader user can arrow through it line by line, read a word at a time, and
    copy a piece out, which is exactly what somebody following instructions
    needs. It also means the text can be as long as it needs to be.
    """

    def __init__(self, parent, platform=None):
        super().__init__(parent, title="Setting up streaming",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self._platforms = list(streamhelp.ORDER)
        outer = wx.BoxSizer(wx.VERTICAL)

        # The label is built before the control, the same rule as everywhere
        # else: MSAA hands a screen reader the static text that PRECEDES a
        # control in creation order.
        outer.Add(wx.StaticText(self, label="&Which platform"), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)
        self.picker = wx.Choice(self, choices=[
            streamout.server_label(key) for key in self._platforms]
            + ["All of them, and what to do when it goes wrong"])
        name_field(self.picker, "Which platform")
        self.picker.Bind(wx.EVT_CHOICE, self._on_pick)
        outer.Add(self.picker, 0, wx.EXPAND | wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Instructions"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.text = wx.TextCtrl(
            self, style=wx.TE_READONLY | wx.TE_MULTILINE | wx.TE_RICH2,
            size=(640, 420))
        name_field(self.text, "Instructions")
        outer.Add(self.text, 1, wx.EXPAND | wx.ALL, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        guide = wx.Button(self, label="Open the full &manual")
        guide.SetToolTip("Opens the whole manual on the website, which covers "
                         "everything else the app does.")
        guide.Bind(wx.EVT_BUTTON,
                   lambda _e: webbrowser.open(C.USER_GUIDE_URL))
        row.Add(guide, 0, wx.RIGHT, 8)
        row.Add(wx.Button(self, wx.ID_CLOSE, "&Close"), 0)
        outer.Add(row, 0, wx.ALL, 10)
        self.Bind(wx.EVT_BUTTON, lambda _e: self.EndModal(wx.ID_CLOSE),
                  id=wx.ID_CLOSE)
        self.SetEscapeId(wx.ID_CLOSE)

        self.SetSizerAndFit(outer)
        wanted = platform if platform in self._platforms else self._platforms[0]
        self.picker.SetSelection(self._platforms.index(wanted))
        self._on_pick(None)
        # Focus lands on the instructions rather than the picker, because
        # reading them is what this window is for.
        self.text.SetFocus()

    def _on_pick(self, event):
        if event is not None:
            event.Skip()
        index = max(0, self.picker.GetSelection())
        if index >= len(self._platforms):
            self.text.SetValue(streamhelp.everything())
        else:
            self.text.SetValue(streamhelp.as_text(self._platforms[index]))
        self.text.SetInsertionPoint(0)


# ---------------------------------------------------------------------------
# Going live, and knowing what that means
# ---------------------------------------------------------------------------

class GoLiveDialog(wx.Dialog):
    """What Ctrl+B is about to send, shown before it sends it.

    Tony, 8 September 2026: "I think it's a little confusing when pressing
    ctrl B to start streaming, how do we know what is currently live."

    The honest answer was that you could not. The app connected and told you
    afterwards, so the one moment a presenter could still change their mind
    was the one moment it said nothing. A sighted broadcaster glances at a
    rack of settings; there is no glance here, so the app has to say it.

    **Ctrl+B then Enter is still the whole gesture.** Go live is the default
    button, so the muscle memory costs one extra keypress and the presenter
    hears the destination, the format, the picture and whether their own
    microphone is on the air on the way past. Somebody who does not want it
    ticks the box and gets the old behaviour back for ever.

    A problem that would stop the broadcast disables Go live rather than
    hiding it, and Put it right opens the page that fixes it, because the
    alternative is a disabled button and no route onward.
    """

    def __init__(self, parent, report):
        super().__init__(parent, title="Go live",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.report = report
        self.fix = ""
        self.remember = False

        outer = wx.BoxSizer(wx.VERTICAL)

        # The label is built before the control, always: MSAA gives a screen
        # reader the static text preceding a control in CREATION order.
        outer.Add(wx.StaticText(self, label="&What will go out"), 0,
                  wx.LEFT | wx.RIGHT | wx.TOP, 10)
        lines = ["%s: %s" % (label, value) for label, value in report.lines]
        if report.blocked:
            lines.insert(0, "Not going out: %s"
                         % (report.stops[0].text[0].lower()
                            + report.stops[0].text[1:]))
        summary = "\r\n".join(lines)
        self.what = wx.TextCtrl(self, style=wx.TE_READONLY | wx.TE_MULTILINE,
                                size=(560, 96), value=summary)
        self.what.SetName("What will go out")
        outer.Add(self.what, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        if report.notes:
            outer.Add(wx.StaticText(self, label="Worth &knowing first"), 0,
                      wx.LEFT | wx.RIGHT | wx.TOP, 10)
            # Whatever is STOPPING the broadcast goes at the top, whatever
            # order the checks happened to run in. Reading two warnings
            # before the one sentence that says why Go live is greyed out is
            # the wrong way round, and it is the first line somebody hears.
            trouble = "\r\n".join(
                ("%s %s" % ("Stop:" if note.level == preflight.STOP
                            else "Warning:", note.text))
                for note in report.stops + report.warnings)
            self.trouble = wx.TextCtrl(
                self, style=wx.TE_READONLY | wx.TE_MULTILINE,
                size=(560, 84), value=trouble)
            self.trouble.SetName("Worth knowing first")
            outer.Add(self.trouble, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)
        else:
            self.trouble = None

        # Both keys, because both ask: Alt+Shift+B reaches this window
        # through the same toggle_stream as Ctrl+B.
        self.again = wx.CheckBox(
            self, label="&Do not ask again, just go live")
        self.again.SetToolTip("Ctrl+B and Alt+Shift+B go straight on the air. "
                              "Ctrl+Shift+B still says what is going out, and "
                              "you can turn this back on in Preferences.")
        outer.Add(self.again, 0, wx.ALL, 10)

        row = wx.StdDialogButtonSizer()
        self.go = wx.Button(self, wx.ID_OK, "&Go live")
        row.AddButton(self.go)
        cancel = wx.Button(self, wx.ID_CANCEL, "&Stay off air")
        row.AddButton(cancel)
        row.Realize()
        # Outside the standard sizer: it is not an OK or a Cancel, and adding
        # it to a StdDialogButtonSizer moves it somewhere Windows chooses.
        fixes = [note for note in report.notes if note.fix]
        if fixes:
            self.putright = wx.Button(self, label="&Put it right...")
            self.putright.Bind(wx.EVT_BUTTON,
                               lambda _e: self._on_fix(fixes[0].fix))
            outer.Add(self.putright, 0, wx.LEFT | wx.BOTTOM, 10)
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.Bind(wx.EVT_CHAR_HOOK, self._on_char_hook)
        if report.blocked:
            self.go.Enable(False)
            self.go.SetToolTip("Something below has to be put right first.")
            cancel.SetDefault()
        else:
            self.go.SetDefault()
        # Focus lands on the summary, not the button. It is the thing this
        # window exists to say, and a screen reader reads a read only edit box
        # when focus arrives on it. Landing on Go live would announce the
        # button and leave the answer unread.
        #
        # **The stop goes into THIS box, at the top, rather than focus
        # moving to the other one.** Getting this wrong is how a user can be
        # told the show is going to YouTube and then find nothing there:
        # focus landed here whatever had gone wrong, so the window read
        # "Going to: YouTube Live; Sound: 128 kbps AAC; Picture: a card;
        # Microphone: on the air", Go live was greyed out for a reason in a
        # box nothing ever read, and Ctrl+B then Enter, which is the gesture
        # the manual teaches, answered "Staying off air" with no explanation
        # anywhere. Joshua, 20 September 2026, reported exactly that shape.
        #
        # Landing on the other box was tried and is worse: a screen reader
        # reads the line at the caret of an edit control, not the whole
        # value, so it would have read one warning and left the summary
        # unread. One window, one place it always reads from, and the
        # reason first.
        self.what.SetFocus()
        self.what.SetInsertionPoint(0)

    #: Enter presses the default button, which a multiline read only box
    #: otherwise eats: wxMSW gives it ES_WANTRETURN, so Ctrl+B then Enter
    #: did nothing at all, on a gesture the docstring above and the
    #: published manual both teach. The same four lines are already in
    #: `updatedialog.py`, for the same reason, on the same kind of box.
    def _on_char_hook(self, event):
        # `self.go`, never FindWindowById: that one resolves to the GLOBAL
        # lookup and will happily hand back a different dialog's OK button.
        # CLAUDE.md has the story; it already cost a false test failure once.
        if event.GetKeyCode() in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER):
            if self.go.IsEnabled():
                self.EndModal(wx.ID_OK)
                return
        event.Skip()

    def _on_fix(self, page):
        self.fix = page
        self.EndModal(wx.ID_APPLY)

    def EndModal(self, code):
        # Read before the window goes, because the checkbox is gone by the
        # time the caller looks.
        try:
            self.remember = bool(self.again.GetValue())
        except Exception:
            pass
        super().EndModal(code)


class VideoSourceDialog(wx.Dialog):
    """What the stream is showing, and what to show instead. Alt+Shift+V.

    Tony, 8 September 2026: "what if we want to switch to a different source
    while live on air... a way to go from camera feed, to, picture, or ...
    show full screen of what's on the computer screen, or even better ... a
    split screen."

    So this is a switcher rather than a settings page, and the difference is
    that it applies at once. Up and down read the choices, Enter or Space puts
    one on the air. There is no OK: a list you have to arrow through and then
    Tab out of to confirm is not something anybody uses mid link.

    On air, the change reaches the encoder without touching the connection.
    Off air, it is remembered for the next time. Both cases save it to the
    board, so the picture is the same one next week.

    The list says which one is live, and what each one costs, because the one
    thing a presenter cannot do here is look at a preview to find out.
    """

    def __init__(self, parent, board, live=False):
        # "Picture", not "Video source". This window sets the picture for a
        # stream, a recording, the shot check and the framing watcher, and
        # "video" read as "streaming" to the one user who most needed it: a
        # radio presenter recording video went looking for it under YouTube.
        super().__init__(parent, title="Picture",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = parent
        self.board = board
        #: Whether a change takes effect THIS INSTANT, which is true when the
        #: stream OR a recording is holding the picture. It used to be passed
        #: `_showing()`, which is the air alone, so during a video recording
        #: this window said a change was for next time.
        self.live = bool(live)
        self.chosen = ""

        outer = wx.BoxSizer(wx.VERTICAL)
        note = wx.StaticText(
            self, label=("Up and down read the choices. Enter changes the "
                         "picture now." if live else
                         "Up and down read the choices. Enter picks one. It "
                         "applies to a stream and to a recording."))
        note.Wrap(self.FromDIP(560))
        outer.Add(note, 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Video sources"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(580, 190))
        self.list.SetName("Video sources")
        # The name is column 0 because that is what first letter navigation
        # searches, and no "on air" marker goes in front of it for the same
        # reason. Same rule as the running order.
        self.list.InsertColumn(0, "Source", width=250)
        # "Using", not "On air". A recording is not on air, and this column
        # said "yes" against the chosen row whether or not anything at all
        # was happening.
        self.list.InsertColumn(1, "Using", width=130)
        self.list.InsertColumn(2, "What it sends", width=250)
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        self.list.Bind(wx.EVT_LIST_ITEM_ACTIVATED, lambda _e: self._apply())
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, lambda _e: self._describe())
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        # Which corner the camera sits in, when the screen is what is going
        # out. Only alive for the split, because it means nothing otherwise.
        corner_row = wx.BoxSizer(wx.HORIZONTAL)
        self.corner_label = wx.StaticText(self, label="Camera c&orner")
        corner_row.Add(self.corner_label, 0, wx.ALIGN_CENTRE_VERTICAL
                       | wx.RIGHT, 8)
        self.corner = wx.Choice(self, choices=[c.capitalize()
                                               for c in C.SPLIT_CORNERS])
        self.corner.SetName("Camera corner")
        self.corner.SetSelection(
            C.SPLIT_CORNERS.index(self.board.split_corner)
            if self.board.split_corner in C.SPLIT_CORNERS else 0)
        self.corner.Bind(wx.EVT_CHOICE, self._on_corner)
        corner_row.Add(self.corner, 0)
        outer.Add(corner_row, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.doing = wx.StaticText(self, label="")
        # Room for two lines reserved BEFORE the window is fitted. The sizer
        # measures an empty label as nothing, and _describe then wraps a
        # sentence into two lines that the window has no height for, so the
        # second one is simply not there. Wrap inserts real newlines; it does
        # not make the control grow.
        self.doing.SetMinSize((-1, self.doing.GetTextExtent("Ay")[1] * 2 + 4))
        outer.Add(self.doing, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.StdDialogButtonSizer()
        close = wx.Button(self, wx.ID_CANCEL, "&Close")
        row.AddButton(close)
        row.Realize()
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.refresh()
        self.list.SetFocus()

    # --------------------------------------------------------------- rows --
    def kinds(self):
        """Every source, with the ones that cannot work here left out.

        A machine with no camera is not offered a camera, and one that cannot
        be captured is not offered its screen. An entry that would always
        fail is worse than a shorter list.
        """
        out = []
        cameras = self.frame.known_cameras()
        can_screen = screen.available()
        for kind in C.PICTURE_SOURCES:
            # The one the board is already set to is ALWAYS offered, even
            # when it cannot work here. Leaving it out dropped the row
            # silently, landed the cursor on something else, and left nobody
            # anywhere told that the setting they had was not in the list.
            if kind == self.board.picture:
                out.append(kind)
                continue
            if kind in C.PICTURE_NEEDS_CAMERA and not cameras:
                continue
            if kind in C.PICTURE_NEEDS_SCREEN and not can_screen:
                continue
            out.append(kind)
        return out

    def _use_label(self, kind):
        """What is using this picture right now, in words.

        Empty for every row but the chosen one, so the column reads as a
        state and not as a tick. "chosen" is the honest word when nothing is
        consuming it: it is set up and nothing is looking at it.
        """
        if kind != self.board.picture:
            return ""
        uses = []
        try:
            if self.frame._showing():
                uses.append("on air")
            if self.frame.recording_video():
                uses.append("recording")
        except Exception:
            pass
        return " and ".join(uses) if uses else "chosen"

    def _missing_note(self, rows):
        """Why a source is not in the list, said rather than left out.

        A machine with no camera is not offered a camera, which is right, and
        was invisible: the list was simply shorter. Somebody wondering where
        the camera went had nothing to read.
        """
        said = []
        if not self.frame.known_cameras():
            said.append("A camera is not offered: Windows can see none")
        if not screen.available():
            said.append(screen.why_unavailable()
                        or "Your screen cannot be captured on this machine")
        return ". ".join(said)

    def _on_corner(self, _event=None):
        """Move the camera, live if we are live.

        Saved and applied at once rather than on closing, because the whole
        point of this window is trying it: somebody moving the camera to see
        where it looks best should not have to close and reopen to find out.
        """
        at = self.corner.GetSelection()
        if not 0 <= at < len(C.SPLIT_CORNERS):
            return
        self.board.split_corner = C.SPLIT_CORNERS[at]
        self.frame._touch()
        self.frame.announce("Camera in the %s" % self.board.split_corner)
        if self.board.picture != C.PICTURE_SPLIT:
            return
        # MOVED ON THE LIVE SOURCE. It used to rebuild the whole picture
        # pipeline through set_video_source, which closes and reopens the
        # camera: measured by Mark, walking the four corners with the arrow
        # keys opened the camera five times and blocked the UI thread for
        # 0.28, 0.32, 0.13 and 0.07 seconds, putting about half a second of
        # card on the air per arrow press. `SplitSource._inset` reads
        # `self.corner` on every frame, so there was never anything to
        # rebuild. Freezing the UI on an arrow key is a screen reader
        # problem as much as a picture one.
        feed = getattr(self.frame, "picture_feed", None)
        if feed is None or not feed.running:
            return
        if not feed.set_corner(self.board.split_corner):
            # The live source is not a split after all, so a rebuild is the
            # only way. Rare: the board says split and the feed does not.
            try:
                self.frame.set_video_source(C.PICTURE_SPLIT)
            except Exception:
                pass

    def refresh(self, keep=None):
        if keep is None:
            keep = max(0, self.list.GetFirstSelected())
        self.list.DeleteAllItems()
        rows = self.kinds()
        for at, kind in enumerate(rows):
            self.list.InsertItem(at, C.PICTURE_LABELS.get(kind, kind))
            self.list.SetItem(at, 1, self._use_label(kind))
            self.list.SetItem(at, 2, C.PICTURE_DESCRIPTIONS.get(kind, ""))
        if rows:
            if self.board.picture in rows and not self.list.GetFirstSelected() > 0:
                keep = rows.index(self.board.picture)
            keep = max(0, min(keep, len(rows) - 1))
            self.list.Select(keep)
            self.list.Focus(keep)
        self._describe()

    def _selected(self):
        at = self.list.GetFirstSelected()
        rows = self.kinds()
        return rows[at] if 0 <= at < len(rows) else ""

    def _describe(self):
        kind = self._selected()
        if not kind:
            self.doing.SetLabel("")
            return
        label = C.PICTURE_LABELS.get(kind, kind).lower()
        if kind == self.board.picture:
            said = ("This is the one going out now." if self.live
                    else "This is the one chosen.")
        elif self.live:
            said = "Enter puts %s on the air." % label
        else:
            said = "Enter picks %s." % label
        # The full sentence, under the list. The column shows it truncated
        # with an ellipsis because the text is longer than any sensible
        # column, and a sighted reader has nowhere else to find the rest.
        # A screen reader always gets the whole cell, so this is the half of
        # the window that was only wrong to look at.
        detail = C.PICTURE_DESCRIPTIONS.get(kind, "")
        if kind == C.PICTURE_SPLIT:
            # Say WHICH corner, rather than the fixed wording the constant
            # carries. It stopped being a fixed corner in 3.5.2.
            detail = ("Your screen filling the frame with the camera small "
                      "in the %s corner. The screen stays readable this way."
                      % self.board.split_corner)
        whole = ("%s  %s" % (said, detail)) if detail else said
        self.doing.SetLabel(whole)
        self.doing.Wrap(self.FromDIP(600))
        # AND into the status bar, because this label is a wx.StaticText: it
        # is not in the tab order and changing its text announces nothing, so
        # the whole of "this is the one going out now", "Enter changes the
        # picture now" and the split's live corner was unreachable to a
        # screen reader in the one window whose job is telling a blind
        # presenter what each picture costs. note() rather than announce(),
        # so it does not talk over NVDA reading the row.
        missing = self._missing_note(self.kinds())
        try:
            self.frame.note(("%s %s" % (whole, missing)) if missing else whole)
        except Exception:
            pass
        # The corner only means anything for the split, so it is alive only
        # there. Disabled rather than hidden: a control that appears and
        # disappears as you arrow moves everything under it.
        alive = kind == C.PICTURE_SPLIT
        self.corner.Enable(alive)
        self.corner_label.Enable(alive)

    # ---------------------------------------------------------------- keys --
    def _on_key(self, event):
        code = event.GetKeyCode()
        if code in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER, wx.WXK_SPACE):
            self._apply()
            return
        event.Skip()

    def _apply(self):
        kind = self._selected()
        if not kind:
            return
        said = self.frame.set_video_source(kind)
        self.chosen = kind
        self.refresh()
        if said:
            self.doing.SetLabel(said)


class ScreenTextDialog(wx.Dialog):
    """What sits on top of the picture, and where. Alt+Shift+T.

    Four named places, and for each one a choice of what it shows. There are
    no coordinates on this window and there is no canvas, and that is the
    design rather than a shortcut: the research behind docs/VISUALS-PLAN.md
    could not find a single account of a blind person laying out a stream
    independently, because every tool offers a canvas and a canvas is exactly
    what cannot be checked without looking. Four places that cannot overlap
    can be checked, because the answer to "what is on screen" is four lines
    long and the app can read it out.

    Same shape as the video source list next door: up and down read the
    places, Enter chooses what goes in one.
    """

    def __init__(self, parent, board, live=False):
        super().__init__(parent, title="Screen text",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = parent
        self.board = board
        self.live = bool(live)
        self.changed = False

        outer = wx.BoxSizer(wx.VERTICAL)
        note = wx.StaticText(
            self, label=("Up and down read the places. Enter chooses what "
                         "goes in one. It changes while you are on air."
                         if live else
                         "Up and down read the places. Enter chooses what "
                         "goes in one."))
        note.Wrap(self.FromDIP(580))
        outer.Add(note, 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Places on the picture"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(600, 170))
        self.list.SetName("Places on the picture")
        # The place name is column 0, because that is what first letter
        # navigation searches. Same rule as the running order.
        self.list.InsertColumn(0, "Place", width=130)
        self.list.InsertColumn(1, "Where", width=110)
        self.list.InsertColumn(2, "Showing", width=160)
        self.list.InsertColumn(3, "Which is", width=190)
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        self.list.Bind(wx.EVT_LIST_ITEM_ACTIVATED, lambda _e: self._choose())
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, lambda _e: self._describe())
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        self.doing = wx.StaticText(self, label="")
        self.doing.SetMinSize((-1, self.doing.GetTextExtent("Ay")[1] * 2 + 4))
        outer.Add(self.doing, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        self.change = wx.Button(self, label="C&hange...")
        self.change.Bind(wx.EVT_BUTTON, lambda _e: self._choose())
        row.Add(self.change, 0, wx.RIGHT, 8)
        self.clear = wx.Button(self, label="Emp&ty it")
        self.clear.Bind(wx.EVT_BUTTON, lambda _e: self._empty())
        row.Add(self.clear, 0)
        row.AddStretchSpacer()
        close = wx.Button(self, wx.ID_CANCEL, "&Close")
        row.Add(close, 0)
        outer.Add(row, 0, wx.EXPAND | wx.ALL, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.refresh(0)
        self.list.SetFocus()

    # --------------------------------------------------------------- rows --
    def refresh(self, keep=None):
        if keep is None:
            keep = max(0, self.list.GetFirstSelected())
        self.list.DeleteAllItems()
        for at, spot in enumerate(overlay.PLACES):
            held = self.board.text_places.get(spot.key, {})
            kind = held.get("kind", C.TEXT_NONE)
            self.list.InsertItem(at, spot.label)
            self.list.SetItem(at, 1, spot.describe_where().rstrip(","))
            self.list.SetItem(at, 2, C.TEXT_LABELS.get(kind, kind))
            self.list.SetItem(at, 3, self._detail(spot.key, kind))
        if self.list.GetItemCount():
            keep = max(0, min(keep, self.list.GetItemCount() - 1))
            self.list.Select(keep)
            self.list.Focus(keep)
        self._describe()

    def _detail(self, key, kind):
        """The third column: what this place would actually be saying."""
        held = self.board.text_places.get(key, {})
        if kind == C.TEXT_WORDS:
            return held.get("words", "") or "nothing typed yet"
        if kind == C.TEXT_FILE:
            path = held.get("file", "")
            return os.path.basename(path) if path else "no file chosen yet"
        if kind == C.TEXT_STATION:
            return self.board.stream_name or "no station name set"
        if kind == C.TEXT_PLAYING:
            return self.frame._now_playing_title() or "nothing playing"
        if kind == C.TEXT_TIME:
            return time.strftime(C.OVERLAY_CLOCK_FORMAT)
        return ""

    def _selected(self):
        at = self.list.GetFirstSelected()
        return overlay.PLACES[at] if 0 <= at < len(overlay.PLACES) else None

    def _describe(self):
        spot = self._selected()
        if spot is None:
            self.doing.SetLabel("")
            return
        kind = self.board.text_places.get(spot.key, {}).get("kind", C.TEXT_NONE)
        said = "%s %s. %s" % (spot.describe_where().capitalize(),
                              spot.label.lower(),
                              C.TEXT_DESCRIPTIONS.get(kind, ""))
        self.change.Enable(True)
        self.clear.Enable(kind != C.TEXT_NONE)
        self.doing.SetLabel(said)
        self.doing.Wrap(self.FromDIP(600))

    # ---------------------------------------------------------------- keys --
    def _on_key(self, event):
        code = event.GetKeyCode()
        if code in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER, wx.WXK_SPACE):
            self._choose()
            return
        if code in (wx.WXK_DELETE, wx.WXK_NUMPAD_DELETE):
            self._empty()
            return
        event.Skip()

    # ------------------------------------------------------------- editing --
    def _choose(self):
        spot = self._selected()
        if spot is None:
            return
        kinds = list(C.TEXT_KINDS)
        labels = [C.TEXT_LABELS[k] for k in kinds]
        held = self.board.text_places.get(spot.key, {})
        now = held.get("kind", C.TEXT_NONE)
        with wx.SingleChoiceDialog(
                self, "What should the %s show?" % spot.label.lower(),
                "%s" % spot.label, labels) as box:
            box.SetSelection(kinds.index(now) if now in kinds else 0)
            if box.ShowModal() != wx.ID_OK:
                self._speak("Left as %s" % C.TEXT_LABELS.get(now, now).lower())
                return
            want = kinds[box.GetSelection()]
        if want == C.TEXT_WORDS:
            with ask_text(self, "What should it say?", spot.label,
                          held.get("words", "")) as box:
                if box.ShowModal() != wx.ID_OK:
                    return
                held["words"] = box.GetValue().strip()
        elif want == C.TEXT_FILE:
            with wx.FileDialog(
                    self, "Which text file?", wildcard="Text files (*.txt)|*.txt|"
                    "Every file|*.*",
                    style=wx.FD_OPEN | wx.FD_FILE_MUST_EXIST) as box:
                if held.get("file"):
                    box.SetPath(held["file"])
                if box.ShowModal() != wx.ID_OK:
                    return
                held["file"] = box.GetPath()
        held["kind"] = want
        self.board.text_places[spot.key] = held
        self.changed = True
        self._apply()
        at = self.list.GetFirstSelected()
        self.refresh(at)
        self.list.SetFocus()
        self._speak("%s now shows %s"
                    % (spot.label, C.TEXT_LABELS.get(want, want).lower()))

    def _empty(self):
        spot = self._selected()
        if spot is None:
            return
        held = self.board.text_places.get(spot.key, {})
        if held.get("kind", C.TEXT_NONE) == C.TEXT_NONE:
            return
        held["kind"] = C.TEXT_NONE
        self.board.text_places[spot.key] = held
        self.changed = True
        self._apply()
        at = self.list.GetFirstSelected()
        self.refresh(at)
        self.list.SetFocus()
        self._speak("%s is empty now" % spot.label)

    def _apply(self):
        """Push it at the show, live if there is one."""
        self.frame._touch()
        try:
            self.frame.refresh_overlay()
        except Exception:
            pass

    def _speak(self, text):
        speaker = getattr(self.frame, "announce", None)
        if speaker is not None:
            speaker(text)


#: What the Ask box says about a screen nobody has agreed to send yet.
CHECK_THE_SHOT_FIRST = ("Check the shot first. Your screen is only sent once "
                        "you have said yes to it, and Ask then asks about "
                        "that same picture.")


class ShotNotAgreed(Exception):
    """A picture of the screen that nobody has agreed to send in this check."""


class AskPanel(wx.Panel):
    """Type a question about a picture, hear the answer, ask another.

    Tony, 8 September 2026: "can you add an edit box to chat and ask
    questions?"

    This is the same shape in two places, so it is one class. The dialog
    hands it a way to GET a picture rather than a picture, because in both
    places the picture is built fresh each time: the shot check opens the
    camera, and the colours window renders whatever the brand is set to at
    that moment.

    Three rules it inherits from the rest of the AI work. **Its own thread**,
    always. **It never raises**, because the answer is the only thing on
    screen and a traceback there is not one. And it is **never on the way to
    anything**: closing the window while an answer is in the air is fine.
    """

    def __init__(self, parent, frame, get_picture, kind="camera",
                 label="&Ask a question about this", not_ready=None):
        super().__init__(parent)
        self.frame = frame
        self.get_picture = get_picture
        self.kind = kind
        #: Asked before anything is sent: a sentence saying why not yet, or
        #: "". The shot check uses it so a screen is never sent unasked.
        self.not_ready = not_ready
        self.history = []
        self._busy = False

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=label), 0, wx.TOP, 6)

        row = wx.BoxSizer(wx.HORIZONTAL)
        # Enter sends it. A question box you have to tab out of to send is a
        # question box nobody uses twice.
        self.question = wx.TextCtrl(self, style=wx.TE_PROCESS_ENTER)
        # Named for the heading directly above it, because that is what MSAA
        # hands a screen reader anyway: the static text preceding a control
        # in creation order wins. Setting a different Name here does not
        # override it, it just makes the app disagree with Windows about
        # what this box is called. Same trap as the streaming tab's fields.
        self.question.SetName(label.replace("&", ""))
        self.question.Bind(wx.EVT_TEXT_ENTER, self._on_ask)
        row.Add(self.question, 1, wx.EXPAND | wx.RIGHT, 8)
        self.send = wx.Button(self, label="As&k")
        self.send.Bind(wx.EVT_BUTTON, self._on_ask)
        row.Add(self.send, 0)
        outer.Add(row, 0, wx.EXPAND | wx.TOP, 4)

        outer.Add(wx.StaticText(self, label="The an&swer"), 0, wx.TOP, 8)
        self.answer = wx.TextCtrl(
            self, style=wx.TE_MULTILINE | wx.TE_READONLY, size=(-1, 130))
        self.answer.SetName("The answer")
        self.answer.SetValue("Nothing asked yet.")
        outer.Add(self.answer, 1, wx.EXPAND | wx.TOP, 4)
        self.SetSizer(outer)

    def _key(self):
        return secrets.fetch(self.frame.board.vision_provider,
                             secrets.VISION_PREFIX)

    def _on_ask(self, _event=None):
        if self._busy:
            # Said, and the button left alone: disabling it moved focus to
            # the next control. See CLAUDE.md.
            _say_through(self.frame, "Still waiting for the answer.")
            return
        asked = self.question.GetValue().strip()
        if not asked:
            self._show("Type a question first.")
            self.question.SetFocus()
            return
        waiting = self.not_ready() if self.not_ready is not None else ""
        if waiting:
            self._show(waiting)
            return
        key = self._key()
        if not key:
            self._show("No key has been set up yet. Open Preferences, AI "
                       "Provider, and put one in.")
            return
        board = self.frame.board
        provider, model = board.vision_provider, board.vision_model
        history = list(self.history)
        getter = self.get_picture
        kind = self.kind
        self._busy = True
        self._show("Asking...")

        def work():
            try:
                shot = getter()
            except ShotNotAgreed as exc:
                wx.CallAfter(self._done, asked, False, str(exc))
                return
            except Exception as exc:
                wx.CallAfter(self._done, asked, False,
                             "There is no picture to ask about. %s" % exc)
                return
            if shot is None:
                wx.CallAfter(self._done, asked, False,
                             "There is no picture to ask about yet.")
                return
            ok, text = vision.converse(shot, asked, history, provider, key,
                                       model)
            wx.CallAfter(self._done, asked, ok, text)

        threading.Thread(target=work, name="dropdeck-ask",
                         daemon=True).start()

    def _done(self, asked, ok, text):
        self._busy = False
        try:
            self._show(text)
            if ok:
                self.history.append((asked, text))
                # Cleared so the next question can just be typed. The answer
                # is beneath, and the conversation is remembered anyway.
                self.question.SetValue("")
            self.question.SetFocus()
        except RuntimeError:
            # Closed while the answer was in the air. Not a fault.
            pass

    def _show(self, text):
        self.answer.SetValue(text or "")
        self.answer.SetInsertionPoint(0)


class ShotCheckDialog(wx.Dialog):
    """What a sighted person would see, said out loud.

    Everything else in this app measures. This asks. The two are different
    tools and this one is deliberately the second opinion: it is opened by
    its own key, it never blocks going live, and if it fails the show is
    unaffected and it says so.

    **The picture described is the one that is GOING OUT**, overlay and all,
    rather than a camera queried separately. That is simpler and it is also
    more honest: it is what a viewer would see, including the card if the
    camera is not really running, which is a fault worth being told about
    and one this app could not otherwise report.

    **The screen asks every time.** Not once, not a remembered preference.
    See vision.needs_consent for why, and note that the person answering
    cannot look at the frame to check what is in it.
    """

    def __init__(self, parent, frame):
        super().__init__(parent, title="Check my shot",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = frame
        self._busy = False
        #: The frame the last check looked at, so a follow-up asks about the
        #: same picture rather than one taken a minute later.
        self._looked_at = None
        outer = wx.BoxSizer(wx.VERTICAL)

        self.what = wx.StaticText(self, label=self._what_line())
        outer.Add(self.what, 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&What it looks like"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        # Read only and multiline, so a screen reader can be arrowed through
        # it line by line. The answer is written as short lines for exactly
        # that reason, and the prompt asks for them.
        self.answer = wx.TextCtrl(
            self, style=wx.TE_MULTILINE | wx.TE_READONLY | wx.TE_DONTWRAP,
            size=(560, 240))
        self.answer.SetName("What it looks like")
        self.answer.SetValue("Nothing has been checked yet. Choose Check the "
                             "shot.")
        outer.Add(self.answer, 1, wx.EXPAND | wx.ALL, 10)

        # The same picture the Check button looks at, so a follow-up is
        # about the shot that was described rather than a fresh one taken
        # while the presenter was moving.
        self.ask = AskPanel(self, frame, self._last_or_fresh,
                            kind=self._kind(), not_ready=self._not_agreed)
        outer.Add(self.ask, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        row = wx.StdDialogButtonSizer()
        self.go = wx.Button(self, wx.ID_OK, "&Check the shot")
        self.go.SetDefault()
        row.AddButton(self.go)
        # L, not C, which is Check the shot. Escape closes it anyway.
        shut = wx.Button(self, wx.ID_CANCEL, "C&lose")
        row.AddButton(shut)
        row.Realize()
        outer.Add(row, 0, wx.ALIGN_RIGHT | wx.ALL, 10)

        self.go.Bind(wx.EVT_BUTTON, self._on_go)
        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.answer.SetFocus()

    # -- what is going out -------------------------------------------------

    def _kind(self):
        """Camera or screen, decided by what the picture IS SET TO.

        Asked of the board, not of the live source. It used to read
        `frame.video_source`, which is None until Ctrl+B has been pressed, so
        off air `type(None).__name__` matched neither name and it answered
        "camera" for every board. On a screen or split board that meant the
        whole desktop went to a vision model with **no confirmation asked**,
        and the window's own first line said it was sending a camera.

        The rule it broke is in CLAUDE.md and it is Tony's: a camera still is
        the face they are about to broadcast anyway, a screen may hold
        anything at all and the person sending it cannot see what is in it,
        so the screen is confirmed every single time.
        """
        if self.frame.board.picture in C.PICTURE_NEEDS_SCREEN:
            return "screen"
        return "camera"

    def _what_line(self):
        who = vision.PROVIDER_NAMES.get(self.frame.board.vision_provider,
                                        self.frame.board.vision_provider)
        # "going out" is wrong off air and wrong during a recording, and
        # this line is the one somebody reads before deciding to send their
        # desktop to a company.
        where = "going out"
        if not self.frame._showing():
            where = ("going into your recording" if self.frame.recording_video()
                     else "that would go out")
        if self._kind() == "screen":
            return ("This describes the picture %s, which includes your "
                    "screen. %s is asked." % (where, who))
        return ("This describes the picture %s, camera and anything on top "
                "of it. %s is asked." % (where, who))

    def _last_or_fresh(self):
        """The picture the check looked at, or a new one if it never ran.

        **Never a new one of the SCREEN.** With no check run, this took a
        fresh grab of the desktop and Ask sent it without asking, which
        breaks the one rule the shot check has (CLAUDE.md: a screen is never
        sent without asking, every time). A screen is sent only as the
        picture somebody said yes to in this check. A camera still is the
        face about to be broadcast anyway and is taken fresh, as before.
        """
        if self._looked_at is not None:
            return self._looked_at
        if vision.needs_consent(self._kind()):
            raise ShotNotAgreed(CHECK_THE_SHOT_FIRST)
        shot, _note = self.frame.preview_picture()
        return shot

    def _not_agreed(self):
        """Why Ask must not send anything yet, or "". See _last_or_fresh."""
        if self._looked_at is None and vision.needs_consent(self._kind()):
            return CHECK_THE_SHOT_FIRST
        return ""

    def _picture(self):
        """Delegated, so being on air or not is the frame's business.

        This used to read `video_source` directly and answer None when it
        was not there, which meant the shot could only be checked once the
        show was already out. Checking after you are live is not checking.
        """
        return self.frame.preview_picture()

    # -- doing it ----------------------------------------------------------

    def _on_go(self, _event=None):
        if self._busy:
            # Check the shot is the DEFAULT button, so disabling it handed
            # focus and Enter to Close. A flag and a line instead.
            _say_through(self.frame, "Still looking at the picture.")
            return
        board = self.frame.board
        key = secrets.fetch(board.vision_provider, secrets.VISION_PREFIX)
        if not key:
            self._show("No key has been set up yet. Open Preferences, AI "
                       "Provider, and put in a key for the service you want "
                       "to use.")
            return
        kind = self._kind()
        if vision.needs_consent(kind):
            # Every time. A remembered yes would be a yes given about a
            # different screen.
            asking = wx.MessageBox(vision.consent_question(kind,
                                                           board.vision_provider),
                                   "Send a picture of your screen?",
                                   wx.YES_NO | wx.NO_DEFAULT | wx.ICON_WARNING,
                                   self)
            if asking != wx.YES:
                self._show("Nothing was sent.")
                return
        self._busy = True
        self._show("Looking at the picture. This usually takes a second or "
                   "two.")
        provider, model = board.vision_provider, board.vision_model
        frame = self.frame

        def work():
            # The GRAB is on this thread too, not just the asking. Opening a
            # camera to look at it takes about six tenths of a second and a
            # screen capture blocks on the compositor, and neither belongs
            # on the thread carrying the keyboard. And in a try: a raise here
            # never reached _done, so the busy flag stayed up for good.
            try:
                picture_, note = frame.preview_picture()
            except Exception as exc:
                picture_, note = None, str(exc)
            wx.CallAfter(self._remember, picture_)
            if picture_ is None:
                wx.CallAfter(
                    self._done, False,
                    "There is no picture to look at. %s\n\nChoose a picture "
                    "with Alt+Shift+V, or check the camera is plugged in."
                    % (note or ""))
                return
            ok, text = vision.describe(picture_, kind, provider, key, model)
            if ok:
                text = "Checked %s.\n\n%s" % (note, text)
            wx.CallAfter(self._done, ok, text)

        # Its own thread, always. This is the same rule as the screen grab
        # and the camera: nothing that can block for seconds may sit on a
        # thread that carries audio, and the UI thread carries the keyboard.
        threading.Thread(target=work, name="dropdeck-shotcheck",
                         daemon=True).start()

    def _remember(self, shot):
        self._looked_at = shot

    def _done(self, ok, text):
        self._busy = False
        try:
            self._show(text)
            self.frame.announce("Shot check: " + text.splitlines()[0]
                                if text else "Shot check finished")
        except RuntimeError:
            # The dialog was closed while the answer was in the air. Not a
            # fault: the show does not depend on this.
            pass

    def _show(self, text):
        self.answer.SetValue(text)
        self.answer.SetInsertionPoint(0)


class ColourChoiceDialog(wx.Dialog):
    """Pick one named colour, and hear how it will read against another.

    This is the accessible colour picker, and the thing that makes it one is
    the last column. Every colour is scored against whatever it will sit on
    or under, and the score is said as you arrow onto it: "gold, readable,
    8.6 to 1". Nobody is asked to imagine a swatch.

    The scoring is not decoration. Measured through the real encoder on
    8 September 2026, the pairs that H.264 destroys are exactly the pairs
    with poor contrast, because video stores colour at half resolution and
    keeps brightness: contrast carried by hue evaporates.

    **There are two scores, not one, and that was a correction.** Contrast
    says what can be READ and is blind to what frays at the EDGES: a strongly
    coloured letter keeps its shape and loses its border however good its
    ratio, and no bitrate mends it. Gold on navy is the case that proves they
    are separate questions, reading easily at 8.6 to 1 and fraying at 83 per
    cent. Two columns, because the two faults have two different repairs.
    See colours.py.
    """

    def __init__(self, parent, title, current, against, against_name,
                 role="text"):
        super().__init__(parent, title=title,
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = getattr(parent, "frame", parent)
        self.against = against
        self.against_name = against_name
        self.role = role
        self.chosen = current

        outer = wx.BoxSizer(wx.VERTICAL)
        note = wx.StaticText(
            self, label="Every colour says how it will read against %s."
                        % against_name)
        note.Wrap(self.FromDIP(520))
        outer.Add(note, 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Colours"), 0, wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(620, 260))
        self.list.SetName("Colours")
        self.list.InsertColumn(0, "Colour", width=150)
        self.list.InsertColumn(1, "How it reads", width=230)
        self.list.InsertColumn(2, "Contrast", width=100)
        self.list.InsertColumn(3, "On video", width=110)
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, lambda _e: self._say())
        self.list.Bind(wx.EVT_LIST_ITEM_ACTIVATED, lambda _e: self._take())
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        self.doing = wx.StaticText(self, label="")
        self.doing.SetMinSize((-1, self.doing.GetTextExtent("Ay")[1] * 2 + 4))
        outer.Add(self.doing, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.StdDialogButtonSizer()
        row.AddButton(wx.Button(self, wx.ID_OK, "&Use this one"))
        # A, not C, which is the Colours list. Escape cancels anyway.
        row.AddButton(wx.Button(self, wx.ID_CANCEL, "C&ancel"))
        row.Realize()
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self._fill(current)
        self.list.SetFocus()

    def _fill(self, current):
        at_current = 0
        for at, name in enumerate(colours.NAMES):
            ratio, said = colours.verdict(colours.rgb(name), self.against)
            _level, frays = colours.fringing(colours.rgb(name))
            self.list.InsertItem(at, name)
            # Two faults, two columns, because they have two different
            # repairs: contrast wants a different pair, and fraying wants a
            # weaker colour. A column that mixed them would be a column
            # nobody could act on.
            self.list.SetItem(at, 1, said)
            self.list.SetItem(at, 2, "%.1f to 1" % ratio)
            self.list.SetItem(at, 3, "frays a little" if frays else "clean")
            if name == current:
                at_current = at
        if self.list.GetItemCount():
            self.list.Select(at_current)
            self.list.Focus(at_current)
        self._say()

    def _selected(self):
        at = self.list.GetFirstSelected()
        return colours.NAMES[at] if 0 <= at < len(colours.NAMES) else ""

    def _say(self):
        name = self._selected()
        if not name:
            self.doing.SetLabel("")
            return
        self.chosen = name
        ratio, said = colours.verdict(colours.rgb(name), self.against)
        _level, frays = colours.fringing(colours.rgb(name))
        line = ("%s on %s: %s, %.1f to 1."
                % (name.capitalize(), self.against_name, said, ratio))
        if frays:
            line += (" Strong enough that its edges will fray a little once "
                     "the video is encoded, which suits a rule or a heading "
                     "better than small print.")
        self.doing.SetLabel(line)
        self.doing.Wrap(self.FromDIP(520))

    def _take(self):
        self.chosen = self._selected() or self.chosen
        self.EndModal(wx.ID_OK)

    def _on_key(self, event):
        if event.GetKeyCode() in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER):
            self._take()
            return
        event.Skip()


class ColoursDialog(wx.Dialog):
    """The brand: what sits underneath, what the words are, and the accent.

    Three colours, because more than three is a look nobody can hold in their
    head, and that matters more here than anywhere: there is no glancing at
    it to remember.

    Ready-made schemes are first, and every one of them was checked against
    the contrast numbers rather than chosen by eye. `tests/test_colours.py`
    asserts that, so a preset can never ship unreadable.
    """

    ROWS = [
        ("scheme", "Ready-made look"),
        ("background", "Background, under everything"),
        ("text", "Words"),
        ("accent", "Accent, the rule and the edges"),
    ]

    def __init__(self, parent, board, live=False):
        super().__init__(parent, title="Colours",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = parent
        self.board = board
        self.live = bool(live)
        self.changed = False

        outer = wx.BoxSizer(wx.VERTICAL)
        note = wx.StaticText(
            self, label="Up and down read them. Enter changes one. Every "
                        "choice says how it will read.")
        note.Wrap(self.FromDIP(560))
        outer.Add(note, 0, wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="&Brand"), 0, wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(580, 150))
        self.list.SetName("Brand")
        self.list.InsertColumn(0, "What", width=250)
        self.list.InsertColumn(1, "Now", width=140)
        self.list.InsertColumn(2, "How it reads", width=180)
        self.list.Bind(wx.EVT_LIST_ITEM_SELECTED, lambda _e: self._describe())
        self.list.Bind(wx.EVT_LIST_ITEM_ACTIVATED, lambda _e: self._change())
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        self.doing = wx.StaticText(self, label="")
        self.doing.SetMinSize((-1, self.doing.GetTextExtent("Ay")[1] * 2 + 4))
        outer.Add(self.doing, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # The whole look, in a box you can TAB TO and arrow through. The
        # status line above says it too, but a StaticText cannot be read
        # line by line and cannot be re-read without moving the selection,
        # which is exactly what somebody wants after choosing a preset.
        outer.Add(wx.StaticText(self, label="This &look"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.summary = wx.TextCtrl(
            self, style=wx.TE_MULTILINE | wx.TE_READONLY, size=(-1, 76))
        self.summary.SetName("This look")
        outer.Add(self.summary, 0,
                  wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # And what a sighted person would actually make of it, which no
        # amount of contrast arithmetic can answer. Tony, 8 September 2026.
        self.describe_button = wx.Button(
            self, label="What does this look like to a sighted &viewer?")
        self.describe_button.Bind(wx.EVT_BUTTON, self._on_describe_brand)
        outer.Add(self.describe_button, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.ask = AskPanel(self, self.frame, self._sample, kind="branding",
                            label="&Ask about these colours")
        outer.Add(self.ask, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        self.change = wx.Button(self, label="C&hange...")
        self.change.Bind(wx.EVT_BUTTON, lambda _e: self._change())
        row.Add(self.change, 0, wx.RIGHT, 8)
        self.reset = wx.Button(self, label="Back to de&fault")
        self.reset.Bind(wx.EVT_BUTTON, lambda _e: self._reset())
        row.Add(self.reset, 0)
        row.AddStretchSpacer()
        row.Add(wx.Button(self, wx.ID_CANCEL, "&Close"), 0)
        outer.Add(row, 0, wx.EXPAND | wx.ALL, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self.refresh(0)
        self.list.SetFocus()

    # --------------------------------------------------------------- rows --
    def _sample(self):
        """A frame showing the brand as it is set RIGHT NOW.

        Rendered rather than described in words, because the question being
        asked is what it LOOKS like, and a model cannot answer that from a
        list of colour names any better than the person asking can.
        """
        from . import picture as pic
        back = colours.rgb(self._current("background"))
        ink = colours.rgb(self._current("text"))
        accent = colours.rgb(self._current("accent"))
        card = pic.CardSource(name=self.board.stream_name or "Your station",
                              title="Now playing: a song and an artist",
                              background=back, foreground=ink, accent=accent)
        shot = card.frame(1280, 720)
        # With the overlay on it, because the panels behind the words are
        # part of the look and they are drawn at the destination, not here.
        try:
            marks = self.frame.build_overlay(self.frame._picture_settings())
            if marks is not None:
                shot = marks.draw_on(shot)
        except Exception:
            pass
        return shot

    def _on_describe_brand(self, _event=None):
        """Ask for a full opinion of the look, on a thread of its own."""
        if getattr(self, "_describing", False):
            # A flag and a line, never Disable: see CLAUDE.md on focus.
            _say_through(self.frame, "Still looking at these colours.")
            return
        key = secrets.fetch(self.board.vision_provider,
                            secrets.VISION_PREFIX)
        if not key:
            self.ask._show("No key has been set up yet. Open Preferences, "
                           "AI Provider, and put one in.")
            return
        provider, model = self.board.vision_provider, self.board.vision_model
        self._describing = True
        self.ask._show("Looking at these colours...")

        def work():
            try:
                shot = self._sample()
            except Exception as exc:
                wx.CallAfter(self._brand_done, False,
                             "The sample could not be drawn. %s" % exc)
                return
            ok, text = vision.describe(shot, "branding", provider, key, model)
            wx.CallAfter(self._brand_done, ok, text)

        threading.Thread(target=work, name="dropdeck-brand",
                         daemon=True).start()

    def _brand_done(self, ok, text):
        self._describing = False
        try:
            self.ask._show(text)
            if ok:
                # Remembered, so a follow-up question knows what was said.
                self.ask.history.append(
                    ("What does this look like to a sighted viewer?", text))
        except RuntimeError:
            pass

    def _current(self, key):
        return {"background": self.board.colour_background,
                "text": self.board.colour_text,
                "accent": self.board.colour_accent}.get(key, "")

    def refresh(self, keep=None):
        if keep is None:
            keep = max(0, self.list.GetFirstSelected())
        self.list.DeleteAllItems()
        back = colours.rgb(self.board.colour_background)
        for at, (key, label) in enumerate(self.ROWS):
            self.list.InsertItem(at, label)
            if key == "scheme":
                self.list.SetItem(at, 1, self._matching_scheme())
                self.list.SetItem(at, 2, "")
                continue
            name = self._current(key)
            self.list.SetItem(at, 1, name)
            if key == "background":
                ratio, said = colours.verdict(
                    colours.rgb(self.board.colour_text), back)
                self.list.SetItem(at, 2, "words %s" % said)
            else:
                ratio, said = colours.verdict(colours.rgb(name), back)
                self.list.SetItem(at, 2, "%s, %.1f to 1" % (said, ratio))
        if self.list.GetItemCount():
            keep = max(0, min(keep, self.list.GetItemCount() - 1))
            self.list.Select(keep)
            self.list.Focus(keep)
        self._describe()

    def _matching_scheme(self):
        """The ready-made look this is, if it is one of them."""
        now = (self.board.colour_background, self.board.colour_text,
               self.board.colour_accent)
        for name in colours.SCHEME_NAMES:
            if colours.scheme(name) == now:
                return name
        return "your own"

    def _selected(self):
        at = self.list.GetFirstSelected()
        return self.ROWS[at][0] if 0 <= at < len(self.ROWS) else ""

    def _describe(self):
        key = self._selected()
        if not key:
            self.doing.SetLabel("")
            return
        if key == "scheme":
            got = self._matching_scheme()
            said = (colours.describe_scheme(got)
                    if got in colours.SCHEME_NAMES
                    else "Your own mix. %s" % colours.describe_pair(
                        self.board.colour_text, self.board.colour_background))
        elif key == "background":
            said = ("Everything sits on this: the card, the bars either side "
                    "of a camera that does not fill the frame, and the panels "
                    "behind the words. " + colours.describe_pair(
                        self.board.colour_text, self.board.colour_background))
        elif key == "text":
            said = colours.describe_pair(self.board.colour_text,
                                         self.board.colour_background)
        else:
            said = ("The rule under the station name, and the line round the "
                    "camera in the corner. " + colours.describe_pair(
                        self.board.colour_accent,
                        self.board.colour_background))
        self.doing.SetLabel(said)
        self.doing.Wrap(self.FromDIP(580))
        self._summarise()

    def _summarise(self):
        """The whole look in one place, however the list is being arrowed.

        The status line changes with the selected ROW, which is right for
        "what is this row", and wrong for "what have I ended up with". This
        box always says the whole thing, and it is a text control so it can
        be tabbed to and read a line at a time.
        """
        box = getattr(self, "summary", None)
        if box is None:
            return
        back = self._current("background")
        ink = self._current("text")
        accent = self._current("accent")
        got = self._matching_scheme()
        lines = []
        if got in colours.SCHEME_NAMES:
            lines.append(colours.describe_scheme(got))
        else:
            lines.append("Your own mix, not one of the ready-made looks.")
        lines.append("Background %s, words %s, accent %s."
                     % (back, ink, accent))
        lines.append("Words on the background: %s"
                     % colours.describe_pair(ink, back))
        lines.append("Accent on the background: %s"
                     % colours.describe_pair(accent, back))
        box.SetValue(os.linesep.join(lines))
        box.SetInsertionPoint(0)

    # ---------------------------------------------------------------- keys --
    def _on_key(self, event):
        if event.GetKeyCode() in (wx.WXK_RETURN, wx.WXK_NUMPAD_ENTER,
                                  wx.WXK_SPACE):
            self._change()
            return
        event.Skip()

    # ------------------------------------------------------------- editing --
    def _change(self):
        key = self._selected()
        if not key:
            return
        if key == "scheme":
            self._pick_scheme()
            return
        back = colours.rgb(self.board.colour_background)
        if key == "background":
            # A background is judged by what the WORDS will look like on it,
            # which is the only question anybody actually has about it.
            against = colours.rgb(self.board.colour_text)
            against_name = "your words, %s" % self.board.colour_text
        else:
            against = back
            against_name = "the background, %s" % self.board.colour_background
        titles = {"background": "Background", "text": "Words",
                  "accent": "Accent"}
        with ColourChoiceDialog(self, titles[key], self._current(key),
                                against, against_name, role=key) as box:
            if box.ShowModal() != wx.ID_OK:
                return
            picked = box.chosen
        setattr(self.board, "colour_%s" % key, picked)
        self._apply("%s is %s now. %s" % (titles[key], picked,
                                          self._how_it_reads()))

    def _pick_scheme(self):
        names = list(colours.SCHEME_NAMES)
        with wx.SingleChoiceDialog(self, "Which look?", "Ready-made look",
                                   names) as box:
            got = self._matching_scheme()
            if got in names:
                box.SetSelection(names.index(got))
            if box.ShowModal() != wx.ID_OK:
                return
            chosen = names[box.GetSelection()]
        back, text, accent = colours.scheme(chosen)
        self.board.colour_background = back
        self.board.colour_text = text
        self.board.colour_accent = accent
        self._apply(colours.describe_scheme(chosen))

    def _reset(self):
        self.board.colour_background = C.COLOUR_BACKGROUND
        self.board.colour_text = C.COLOUR_TEXT
        self.board.colour_accent = C.COLOUR_ACCENT
        self._apply("Back to the default look. "
                    + colours.describe_pair(C.COLOUR_TEXT, C.COLOUR_BACKGROUND))

    def _how_it_reads(self):
        return colours.describe_pair(self.board.colour_text,
                                     self.board.colour_background)

    def _apply(self, said):
        self.changed = True
        self.frame._touch()
        try:
            self.frame.refresh_brand()
        except Exception:
            pass
        at = self.list.GetFirstSelected()
        self.refresh(at)
        self.list.SetFocus()
        speaker = getattr(self.frame, "announce", None)
        if speaker is not None:
            speaker(said)


class SendDialog(wx.Dialog):
    """Sending this show to another program on the same machine. Alt+Shift+O.

    Tony, 9 September 2026, on getting Drop Deck into TeamTalk: "I sent the
    main output to vb cable, and team talk's input to vb cable ... I want a
    way to monitor what [is going out]."

    Pointing the main output at a cable was the only way to do it before, and
    it sends the pads, the beds and the playlist and nothing else: the
    microphone and every captured program live on the air mix, which only
    exists while something is live or recording. A send is that air mix, out
    of a sound card, on its own.

    Four things on this page, and every one of them is here because of
    something that goes wrong without it.

    - **Which output.** A virtual audio cable, nearly always. The other
      program then takes the other end of that cable as its microphone.
    - **What to leave out.** Mix minus. Tony's board captures TeamTalk and
      puts it on the air, so a send that carried everything would hand
      TeamTalk its own audio back and everybody in the call would hear
      themselves. This is the control that stops it, and it defaults to
      nothing only because a board with no captured programs needs nothing.
    - **The level.** The other program has its own gain and its own limiter,
      and a send arriving too hot is distortion nobody upstream can hear.
    - **Whether you hear it.** A confidence feed, the way a desk has one. It
      goes to the monitor output and never to the send, so it cannot come
      back round.

    And a line at the bottom saying whether the send is arriving clean, which
    is the question that had no answer at all: a fixed output buffer was
    losing a measured seven per cent of the audio into a cable and PortAudio
    reported a perfectly healthy stream throughout.
    """

    #: What the "leave out" box calls the microphone. Stored on the board as
    #: this exact string, so it cannot collide with a source somebody has
    #: named: a source called "The microphone" would be found first by name
    #: and excluded, which is the same answer anyway.
    MIC_LABEL = "My microphone"
    NOTHING_LABEL = "Nothing, send everything"

    def __init__(self, parent, board):
        super().__init__(parent, title="Send audio to another program")
        self.frame = parent
        self.board = board
        self.devices = output_devices()

        outer = wx.BoxSizer(wx.VERTICAL)
        note = wx.StaticText(
            self, label=("This sends your whole show, the pads, the beds, the "
                         "playlist, your microphone and every source you are "
                         "catching, out of a sound card. Choose a virtual "
                         "audio cable here and set the other program's "
                         "microphone to the other end of the same cable."))
        note.Wrap(self.FromDIP(520))
        outer.Add(note, 0, wx.ALL, 10)

        self.on = wx.CheckBox(self, label="&Send this show to another program")
        self.on.SetValue(bool(board.send_on))
        self.on.Bind(wx.EVT_CHECKBOX, lambda _e: self._sync())
        outer.Add(self.on, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        grid = wx.FlexGridSizer(0, 2, 8, 10)
        grid.AddGrowableCol(1, 1)

        grid.Add(wx.StaticText(self, label="Send it out o&f"), 0,
                 wx.ALIGN_CENTRE_VERTICAL)
        # A wx.Choice sizes itself to its LONGEST entry, and a WASAPI device
        # name with its host API after it is enormous: unpinned, this one
        # dragged the whole dialog out to 771 px where every other window in
        # the app is 560 to 640. Pinned, the popup still shows the full name
        # and a screen reader still reads it.
        wide = (self.FromDIP(330), -1)
        self.device = wx.Choice(self, choices=self._device_labels(), size=wide)
        self.device.SetName("Send it out of")
        self.device.SetSelection(self._device_index())
        # Choosing a different output changes both sentences below: which
        # device to pick in the other program, and whether Windows has the
        # two ends of this one set the same.
        self.device.Bind(wx.EVT_CHOICE, lambda _e: self._describe())
        grid.Add(self.device, 1, wx.EXPAND)

        grid.Add(wx.StaticText(self, label="&Leave out of the send"), 0,
                 wx.ALIGN_CENTRE_VERTICAL)
        self.minus = wx.Choice(self, choices=self._minus_labels(), size=wide)
        self.minus.SetName("Leave out of the send")
        self.minus.SetSelection(self._minus_index())
        grid.Add(self.minus, 1, wx.EXPAND)

        grid.Add(wx.StaticText(self, label="Send le&vel, decibels"), 0,
                 wx.ALIGN_CENTRE_VERTICAL)
        self.gain = wx.SpinCtrlDouble(self, min=C.MIN_MIC_GAIN_DB,
                                      max=C.MAX_MIC_GAIN_DB, inc=1.0,
                                      initial=float(board.send_gain_db))
        self.gain.SetDigits(0)
        name_field(self.gain, "Send level, decibels")
        grid.Add(self.gain, 0)

        outer.Add(grid, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        explain = ("Leave out whichever program you are sending TO. "
                   "Sending a program its own audio back is how everybody in "
                   "a call ends up hearing themselves.")
        if not getattr(self.frame, "sources", []):
            # The list is Nothing and My microphone, and neither is the answer.
            # Say where the answer comes from, because it is made in another
            # window entirely and nothing here said so.
            explain += (" There is nothing to leave out yet. To leave a "
                        "program out you have to be catching it first: On "
                        "air, Audio sources, Alt+Shift+S, and take audio "
                        "from one program. Use the program option rather "
                        "than a cable, because your cable is carrying this "
                        "send.")
        why = wx.StaticText(self, label=explain)
        why.Wrap(self.FromDIP(520))
        outer.Add(why, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.hear = wx.CheckBox(self, label="Let me &hear the send")
        self.hear.SetValue(bool(board.send_monitor))
        outer.Add(self.hear, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        # **The one control here that proves anything.** Everything above it
        # is a setting, and a setting that looks right is exactly what the
        # 3.6.0 fault looked like: PortAudio reported a perfectly healthy
        # stream while seven per cent of the audio never reached the far end.
        # This plays a tone down the cable and listens to the other end.
        self.test = wx.Button(self, label="&Test the cable")
        self.test.Bind(wx.EVT_BUTTON, self._on_test)
        outer.Add(self.test, 0, wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        self.doing = wx.StaticText(self, label="")
        # Four lines rather than two: the cable verdict is a real paragraph
        # and a label that clips it loses the half that says what to do.
        self.doing.SetMinSize((-1, self.doing.GetTextExtent("Ay")[1] * 4 + 4))
        outer.Add(self.doing, 0, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 10)

        row = wx.StdDialogButtonSizer()
        ok = wx.Button(self, wx.ID_OK, "&OK")
        ok.SetDefault()
        row.AddButton(ok)
        row.AddButton(wx.Button(self, wx.ID_CANCEL, "&Cancel"))
        row.Realize()
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        self._sync()
        self.on.SetFocus()

    # ------------------------------------------------------------- choices --
    def _device_labels(self):
        return ["%s (%s)" % (d["name"], d["hostapi"]) for d in self.devices]

    def _device_index(self):
        """The saved device, by name, or the first cable-looking thing.

        Remembered by NAME like every other device in this app, because an
        index moves the moment somebody plugs a headset in. With nothing
        saved it lands on a virtual cable if the machine has one, which is
        what somebody opening this page for the first time is looking for.
        """
        for index, dev in enumerate(self.devices):
            if (dev["name"] == self.board.send_device_name
                    and (not self.board.send_device_hostapi
                         or dev["hostapi"] == self.board.send_device_hostapi)):
                return index
        if not self.board.send_device_name:
            for index, dev in enumerate(self.devices):
                if "cable" in dev["name"].lower():
                    return index
            # No cable on this machine. Choose NOTHING rather than the first
            # entry, which on a WASAPI first list is a real loudspeaker: the
            # old code picked it and the app then said "Sending to Speakers"
            # as though that were the point. _describe says what is missing.
            return wx.NOT_FOUND
        return 0 if self.devices else wx.NOT_FOUND

    def _has_cable(self):
        return any("cable" in dev["name"].lower() for dev in self.devices)

    def _minus_labels(self):
        names = [self.NOTHING_LABEL, self.MIC_LABEL]
        names += [s.name for s in getattr(self.frame, "sources", [])]
        return names

    def _minus_index(self):
        wanted = (self.board.send_minus or "").strip()
        if not wanted:
            return 0
        labels = self._minus_labels()
        for index, label in enumerate(labels):
            if label.strip().lower() == wanted.lower():
                return index
        # A source that has since been renamed or removed. Say nothing here,
        # because the mix minus is reported on the status line below and a
        # dialog is not the place to be told about it twice.
        return 0

    # -------------------------------------------------------------- living --
    def _sync(self, _event=None):
        on = self.on.GetValue()
        for control in (self.device, self.minus, self.gain, self.hear):
            control.Enable(on)
        self._describe()

    def _describe(self):
        send = getattr(self.frame, "send", None)
        if not self._has_cable():
            self.doing.SetLabel(
                "I cannot see a virtual audio cable on this machine. VB-CABLE "
                "is free and takes two minutes to install. See the user guide, "
                "Sending your show to another program.")
            return
        if not self.on.GetValue():
            self.doing.SetLabel("Nothing is being sent.")
            return
        lines = []
        if send is None:
            lines.append("The send starts when you press OK.")
        else:
            lines.append(send.report())
        # The two ends of a cable are set separately in Windows and nothing
        # keeps them in step. This is the page where somebody is choosing
        # that cable, so it is the right place to say so.
        index = self.device.GetSelection()
        if 0 <= index < len(self.devices):
            try:
                found = endpoints.endpoints()
                chosen = self.devices[index]["name"]
                partner = endpoints.partner_of(chosen, found)
                if partner:
                    lines.append("In the other program, choose %s as its "
                                 "input device." % partner)
                said = endpoints.muted_for(chosen, found)
                if said:
                    lines.append(said)
                said = endpoints.mismatch_for(chosen, found)
                if said:
                    lines.append(said)
            except Exception:
                pass
        self.doing.SetLabel(" ".join(lines))
        self.doing.Wrap(self.FromDIP(520))

    # ------------------------------------------------------------ the test --
    def _on_test(self, _event=None):
        """Send a tone down the cable and say what came back.

        On a thread, because it takes two seconds of real time and a dialog
        that stops answering for two seconds is a dialog a screen reader
        user believes has crashed.

        It refuses while the show is on air or recording, and that is not
        caution: this puts a loud tone into the cable, and the cable is
        very probably carrying a live call.
        """
        frame = self.frame
        if getattr(self, "_testing", False):
            # A flag and a line, never Disable: see CLAUDE.md on focus.
            self._say("Still testing. It takes two seconds.")
            return
        if getattr(frame, "streaming", lambda: False)() or \
                getattr(frame, "recording", lambda: False)():
            self._say("Not while you are on air or recording. This puts a "
                      "tone down the cable, which everybody listening would "
                      "hear.")
            return
        if getattr(frame, "sending", lambda: False)():
            # The send is very often carrying a call down this very cable,
            # and it needs nothing live to be running.
            self._say("Not while the send is running. This puts a tone down "
                      "the cable, and the program at the other end would "
                      "hear it. Turn the send off first: untick Send this "
                      "show to another program and press OK.")
            return
        index = self.device.GetSelection()
        dev = (self.devices[index]
               if 0 <= index < len(self.devices) else None)
        if dev is None:
            self._say("Choose an output first, and then I can test it.")
            return

        self._testing = True
        self._say("Testing %s. Two seconds." % dev["name"])
        name = dev["name"]

        def work():
            try:
                result = cabletest.run(name)
                said = result.said
            except Exception as why:                   # never raise at a user
                said = ("The cable could not be tested. %s" % why)
            wx.CallAfter(self._tested, said)

        threading.Thread(target=work, name="dropdeck-cable",
                         daemon=True).start()

    def _tested(self, said):
        """Back on the UI thread with a verdict."""
        if not self:                                   # dialog already closed
            return
        self._testing = False
        self._say(said)

    def _say(self, words):
        """Put a sentence on the page AND speak it.

        Both, because a wx.StaticText changing is not an event any screen
        reader reports: a verdict written silently into a label is a verdict
        Tony would never know had arrived.
        """
        self.doing.SetLabel(words)
        self.doing.Wrap(self.FromDIP(520))
        self.Layout()
        announce = getattr(self.frame, "announce", None)
        if callable(announce):
            announce(words)

    # --------------------------------------------------------------- result --
    def result(self):
        """What the user chose, as the board would store it."""
        index = self.device.GetSelection()
        dev = (self.devices[index]
               if 0 <= index < len(self.devices) else None)
        pick = self.minus.GetStringSelection()
        return {
            "send_on": bool(self.on.GetValue()),
            "send_device_name": dev["name"] if dev else None,
            "send_device_hostapi": dev["hostapi"] if dev else None,
            "send_gain_db": float(self.gain.GetValue()),
            "send_minus": "" if pick == self.NOTHING_LABEL else pick,
            "send_monitor": bool(self.hear.GetValue()),
        }


class CueSheetDialog(wx.Dialog):
    """What is coming up next. Ctrl+Shift+C.

    Tyler, a listener, 10 September 2026: "almost a dialog list that shows
    what song is coming up next, from top to bottom. songs will disappear
    after 10 seconds of instantly playing."

    Modeless, so a presenter can leave it open and work. The rules about WHAT
    is in it live in `cuesheet.py`, which imports no wx; this is the window
    that shows them.

    ## Three things here are load bearing, and each was measured

    **The row the user is standing on never changes and never disappears.**
    Jessica measured the WinEvents from a real list control, 10 September
    2026: deleting a row above or below the focused one raises a DESTROY and
    nothing else, so NVDA says nothing at all. Deleting the FOCUSED row
    raises DESTROY, SELECTIONREMOVE and then FOCUS on a different item, and
    the selection is lost entirely. NVDA acts on a focus event, so it stops
    mid sentence and reads out a track the presenter never chose, on air, at
    the moment a song changes. So a removal that would take the focused row
    is held until they arrow off it. `cuesheet.apply_changes` is that rule.

    **`DeleteAllItems` is never called while this has focus.** A full rebuild
    always ends in a focus event, measured, so the row is re-read even though
    the user never moved. Rows are added and removed one at a time.

    **This window carries the frame's accelerator table, and forwards it.**
    Measured: a second top level window inherits nothing, so with this open
    the pads would be dead, Ctrl+B would be dead and Ctrl+L would be dead.
    For an app whose first rule is that nothing goes between a keypress and a
    sound, that is not acceptable. The table is copied in and every command
    is handed back to the frame.

    The clock above the list is a `wx.StaticText` on purpose. A counting
    number inside a row would be a name change every second, and a name
    change on the focused row makes NVDA start again. A static text is never
    the focus object, so it is silent by construction and still readable with
    the review cursor.
    """

    def __init__(self, parent):
        super().__init__(parent, title="Coming up",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.frame = parent
        self._rows = []
        self._closing = False
        #: The keyboard map this window carries. See adopt_accelerators.
        self.keys = []

        outer = wx.BoxSizer(wx.VERTICAL)
        self.clock = wx.StaticText(self, label="")
        self.clock.SetMinSize((-1, self.clock.GetTextExtent("Ay")[1] * 2 + 4))
        outer.Add(self.clock, 0, wx.EXPAND | wx.ALL, 10)

        outer.Add(wx.StaticText(self, label="Co&ming up"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListCtrl(self, style=wx.LC_REPORT | wx.LC_SINGLE_SEL,
                                size=(640, 260))
        self.list.SetName("Coming up")
        # Title is column 0 because that is what first letter navigation
        # searches, and no position number goes in front of it. Same rule as
        # the running order, and for the same reason.
        self.list.InsertColumn(0, "Title", width=240)
        self.list.InsertColumn(1, "Artist", width=160)
        self.list.InsertColumn(2, "Kind", width=70)
        self.list.InsertColumn(3, "Length", width=100)
        # Empty on every ordinary row, and that is deliberate: NVDA skips an
        # empty cell when it builds the line it reads out, so this costs
        # nothing except where it has something to say.
        self.list.InsertColumn(4, "Status", width=110)
        self.list.Bind(wx.EVT_LIST_ITEM_ACTIVATED, self._on_activate)
        self.list.Bind(wx.EVT_LIST_ITEM_FOCUSED, self._on_focused)
        self.list.Bind(wx.EVT_KEY_DOWN, self._on_key)
        outer.Add(self.list, 1, wx.EXPAND | wx.ALL, 10)

        self.summary = wx.StaticText(self, label="")
        outer.Add(self.summary, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        note = wx.StaticText(
            self, label=("Enter crosses into the track you are on. N says the "
                         "next three. Escape closes this."))
        note.Wrap(self.FromDIP(600))
        outer.Add(note, 0, wx.ALL, 10)

        row = wx.StdDialogButtonSizer()
        row.AddButton(wx.Button(self, wx.ID_CANCEL, "&Close"))
        row.Realize()
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)

        self.SetSizerAndFit(outer)
        self.SetEscapeId(wx.ID_CANCEL)
        # Bound ONCE, here. The table is put on again whenever the frame
        # rebuilds its own (`adopt_accelerators`), and binding there each
        # time would stack a handler per rebuild.
        self.Bind(wx.EVT_MENU, self._forward)
        self.adopt_accelerators()

        # Both, and idempotent. EVT_CLOSE alone misses the Close button and
        # Escape on wx 4.2.5, and a timer firing into a destroyed window is
        # an access violation rather than an exception.
        self.Bind(wx.EVT_CLOSE, self._on_close)
        self.Bind(wx.EVT_BUTTON, self._on_close, id=wx.ID_CANCEL)

        self.timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, self._on_tick, self.timer)
        self.timer.Start(C.CUE_REFRESH_MS)

        self.refresh(force=True)
        self.list.SetFocus()

    # -------------------------------------------------------------- keys --
    def adopt_accelerators(self):
        """Carry the frame's whole keyboard map, and hand it back.

        Without this the pads do nothing while this window has focus, which
        would make the cue sheet the one place in the app where a key between
        you and a sound does not work.

        The table raises menu events on THIS window, and nothing here was
        bound to them, so every pad and every key was dead while the list had
        focus. They are handed to the frame now. Escape is left out: it
        closes this window, and forwarded it would also count towards
        stopping everything, so closing the cue sheet and pressing Escape
        once more would silence the show.

        Called again by the frame every time it rebuilds its map, because a
        copy taken once went stale: after File, Open board the cue sheet
        still played the OLD board's bank four keys.
        """
        try:
            entries = [entry for entry in
                       (getattr(self.frame, "_accelerators", []) or [])
                       if not (entry.GetKeyCode() == wx.WXK_ESCAPE
                               and entry.GetFlags() == wx.ACCEL_NORMAL)]
            self.keys = entries
            self.SetAcceleratorTable(wx.AcceleratorTable(entries))
        except Exception:
            pass

    def _forward(self, event):
        handler = getattr(self.frame, "ProcessEvent", None)
        if handler is not None:
            handler(event)

    def _on_key(self, event):
        code = event.GetKeyCode()
        if code in (ord("N"), ord("n")) and not event.HasAnyModifiers():
            # A question, so announce_answer: it speaks at every speech level
            # because a key whose only job is to answer is broken when quiet.
            self.frame.announce_answer(cuesheet.next_few(self._rows))
            return
        event.Skip()

    # ------------------------------------------------------------- rows --
    def _tracks(self):
        player = getattr(self.frame, "player", None)
        playlist = getattr(player, "playlist", None) or getattr(
            self.frame.board, "playlist", None)
        return list(getattr(playlist, "tracks", []) or [])

    def _focused_title(self):
        if wx.Window.FindFocus() is not self.list:
            return None
        at = self.list.GetFirstSelected()
        if at < 0 or at >= len(self._rows):
            return None
        return self._rows[at].title

    def refresh(self, force=False):
        tracks = [_CueTrack(t) for t in self._tracks()]
        player = getattr(self.frame, "player", None)
        wanted = cuesheet.build(
            tracks,
            playing_index=getattr(player, "index", None) if player else None,
            played_for=float(getattr(player, "played_for", 0.0) or 0.0))
        focused = None if force else self._focused_title()
        rows = cuesheet.apply_changes(self._rows, wanted, focused)
        self._write(rows)
        self._rows = rows
        self.summary.SetLabel(cuesheet.summary(tracks, rows))

    def _write(self, rows):
        """One row at a time. Never DeleteAllItems while this has focus."""
        while self.list.GetItemCount() > len(rows):
            self.list.DeleteItem(self.list.GetItemCount() - 1)
        for index, row in enumerate(rows):
            cells = row.cells()
            if index >= self.list.GetItemCount():
                self.list.InsertItem(index, cells[0])
            elif self.list.GetItemText(index, 0) != cells[0]:
                self.list.SetItem(index, 0, cells[0])
            for column in range(1, 5):
                if self.list.GetItemText(index, column) != cells[column]:
                    self.list.SetItem(index, column, cells[column])

    # ------------------------------------------------------------ events --
    def _on_focused(self, event):
        event.Skip()
        # They have moved, so anything that was being held can land now.
        wx.CallAfter(self._settle)

    def _settle(self):
        if self._closing or not self:
            return
        try:
            self.refresh()
        except Exception:
            pass

    def _on_tick(self, _event):
        # Wrapped, because a timer swallows whatever its callback raises and
        # that cost this app two releases of silence at startup.
        if self._closing or not self:
            return
        try:
            self.clock.SetLabel(self.frame.cue_clock_line())
            self.refresh()
        except Exception:
            pass

    def _on_activate(self, _event):
        at = self.list.GetFirstSelected()
        if at < 0 or at >= len(self._rows):
            return
        row = self._rows[at]
        if row.index is None or row.missing:
            return
        segue = getattr(self.frame, "segue_playlist", None)
        if segue is not None:
            segue(row.index)

    def _on_close(self, event=None):
        if self._closing:
            return
        self._closing = True
        try:
            self.timer.Stop()
        except Exception:
            pass
        self.Destroy()


class _CueTrack:
    """A playlist Track, in the shape cuesheet.build wants.

    A shim rather than reaching into Track from cuesheet.py, which keeps that
    module free of anything it would have to be kept in step with.
    """

    def __init__(self, track):
        self.title = getattr(track, "title_text", None) or getattr(
            track, "title", "") or ""
        self.artist = getattr(track, "artist_text", None) or getattr(
            track, "artist", "") or ""
        kind = getattr(track, "kind", "")
        self.kind = "Drop" if kind == C.TRACK_DROP else "Song"
        self.duration = float(getattr(track, "duration", 0.0) or 0.0)
        self.ticked = bool(getattr(track, "enabled", True))
        self.missing = bool(getattr(track, "is_missing", False))
