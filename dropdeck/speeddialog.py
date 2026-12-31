"""Quicker sound: try every way into the card, and choose one by its number.

One window and one list. It opens, tests, puts the cursor on the quickest way
that was clean, and Enter uses it. Nobody has to know what a buffer is.

**The way that can go wrong is silence**, and somebody using a screen reader
cannot read a message box asking whether they can hear it. So a way that
takes a card from Windows, or goes round it, is on trial: StillThereDialog
puts everything back by itself unless told not to.
"""
import threading

import wx

from . import asiohost, cabletest, speed

#: How long a new way has to be heard and kept before it is undone.
TRIAL_SECONDS = 15


class SpeedDialog(wx.Dialog):
    """``way`` is what was chosen and ``with_mic`` whether the microphone
    goes with it. The cards must be let go of before this opens."""

    def __init__(self, parent, card, index, samplerate, now, say):
        super().__init__(parent, title="Quicker sound",
                         style=wx.DEFAULT_DIALOG_STYLE | wx.RESIZE_BORDER)
        self.card = card
        self.index = index
        self.samplerate = samplerate
        self.say = say
        self.way = None
        self.ways = []
        self._stop = threading.Event()
        self._thread = None

        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "The time from a key to its sound, measured on this computer.\n"
            "Now: %s." % now)), 0, wx.ALL, 10)
        # The label first, then the list: see CLAUDE.md on creation order.
        outer.Add(wx.StaticText(self, label="&Ways to play"), 0,
                  wx.LEFT | wx.RIGHT, 10)
        self.list = wx.ListBox(self, choices=["Testing, please wait"],
                               size=(560, 170),
                               style=wx.LB_SINGLE | wx.LB_HSCROLL)
        self.list.SetName("Ways to play")
        self.list.SetSelection(0)
        outer.Add(self.list, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)

        self.mic = wx.CheckBox(self, label=(
            "Use its &microphone inputs too, so your own voice is as quick"))
        self.mic.SetValue(True)
        outer.Add(self.mic, 0, wx.ALL, 10)

        row = wx.BoxSizer(wx.HORIZONTAL)
        self.use = wx.Button(self, wx.ID_OK, "&Use this")
        self.again = wx.Button(self, label="&Test again")
        self.panel = wx.Button(self, label="&Driver settings...")
        self.panel.SetToolTip(
            "The window that came with the interface. Some drivers only "
            "change size there. Test again afterwards.")
        cancel = wx.Button(self, wx.ID_CANCEL, "Close")
        for button in (self.use, self.again, self.panel, cancel):
            row.Add(button, 0, wx.LEFT, 8)
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 10)
        self.use.SetDefault()
        self.SetSizerAndFit(outer)
        self.CentreOnParent()

        self.list.Bind(wx.EVT_LISTBOX, lambda _e: self._follow())
        self.list.Bind(wx.EVT_LISTBOX_DCLICK, self._on_use)
        self.use.Bind(wx.EVT_BUTTON, self._on_use)
        self.again.Bind(wx.EVT_BUTTON, lambda _e: self.test())
        self.panel.Bind(wx.EVT_BUTTON, self._on_panel)
        self._follow()
        self.list.SetFocus()

    @property
    def testing(self):
        return self._thread is not None

    @property
    def with_mic(self):
        return bool(self.way is not None and self.way.driver
                    and self.way.voice is not None and self.mic.GetValue())

    def _here(self):
        at = self.list.GetSelection()
        return self.ways[at] if 0 <= at < len(self.ways) else None

    def _follow(self):
        """The two ASIO controls exist only on an ASIO row, so nobody tabs
        past a box about a driver they have not got. Never while one of them
        has focus, which only the list's own selection can cause."""
        way = self._here()
        asio = bool(way is not None and way.driver)
        self.mic.Show(asio and way.voice is not None)
        self.panel.Show(asio)
        self.Layout()

    # ------------------------------------------------------------- testing --
    def test(self):
        """Time every way, on a thread. The window stays alive throughout."""
        if self.testing:
            self.say("Still testing")
            return
        self.ways = []
        # Before anything is hidden, and so that Enter afterwards uses the
        # row rather than pressing Test again.
        self.list.SetFocus()
        self.list.Set(["Testing, please wait"])
        self.list.SetSelection(0)
        self._follow()
        self.say("Testing. Nothing plays for about ten seconds")
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, daemon=True,
                                        name="dropdeck-speed-test")
        self._thread.start()

    def _run(self):
        ways, why = [], ""
        try:
            with cabletest._Apartment():
                ways = speed.try_windows(self.index, self.samplerate,
                                         stop=self._stop)
            if not self._stop.is_set():
                if asiohost.drivers():
                    wx.CallAfter(self._asking)
                more, why = speed.try_asio(stop=self._stop)
                ways += more
        except Exception as exc:
            why = str(exc)
        try:
            wx.CallAfter(self._done, ways, why)
        except Exception:
            pass                       # the app is going

    def _asking(self):
        if self and self.testing and not self._stop.is_set():
            self.say("Now your ASIO drivers")

    def _done(self, ways, why):
        if not self or self._stop.is_set():
            return
        self._thread = None
        self.ways = ways
        rows = [way.said() for way in ways]
        installed = asiohost.drivers()
        if installed and not any(way.driver for way in ways):
            # Said rather than left out, or somebody with a driver installed
            # is left wondering whether this app can use it at all.
            rows.append("ASIO: %s" % (why or (
                "no driver answered. Is the interface on? Installed: %s"
                % ", ".join(installed))))
        self.list.Set(rows or ["Nothing could be tested. %s" % why])
        best = speed.best(ways)
        self.list.SetSelection(ways.index(best) if best in ways else 0)
        self._follow()
        if best is None:
            self.say("No way was clean. %s" % (why or ""))
        else:
            self.say("Done. The quickest that was clean is %s. Enter uses it"
                     % best.said())

    def finish(self):
        """Stop testing and wait for the card to be let go of."""
        self._stop.set()
        thread, self._thread = self._thread, None
        if thread is not None:
            thread.join(timeout=7.0)

    # ------------------------------------------------------------- answers --
    def _on_use(self, _event):
        way = self._here()
        if self.testing:
            self.say("Still testing")
        elif way is None:
            self.say("There is nothing to use on that line")
        elif way.ms is None:
            self.say("Not available: %s" % way.why)
        else:
            self.way = way
            if self.IsModal():
                self.EndModal(wx.ID_OK)

    def _on_panel(self, _event):
        way = self._here()
        if way is None or not way.driver or self.testing:
            return
        try:
            opened = asiohost.show_panel(way.driver, self.GetHandle())
        except Exception as exc:
            self.say(str(exc))
            return
        if not opened:
            self.say("%s has no settings window" % way.driver)


class StillThereDialog(wx.Dialog):
    """Keep it, or have it put back. Silence puts it back.

    Going back is the default button: somebody who has lost their screen
    reader and presses Enter wants the sound that worked.
    """

    def __init__(self, parent, what):
        super().__init__(parent, title="Keep this sound?")
        self.left = TRIAL_SECONDS
        outer = wx.BoxSizer(wx.VERTICAL)
        outer.Add(wx.StaticText(self, label=(
            "%s.\nIf you can hear everything you need, press K to keep it.\n"
            "Otherwise it goes back by itself in %d seconds."
            % (what, TRIAL_SECONDS))), 0, wx.ALL, 12)
        row = wx.BoxSizer(wx.HORIZONTAL)
        back = wx.Button(self, wx.ID_CANCEL, "&Go back")
        keep = wx.Button(self, wx.ID_OK, "&Keep it")
        row.Add(back, 0, wx.RIGHT, 8)
        row.Add(keep, 0)
        outer.Add(row, 0, wx.ALL | wx.ALIGN_RIGHT, 12)
        back.SetDefault()
        self.SetSizerAndFit(outer)
        self.CentreOnParent()
        back.SetFocus()
        self._timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, self._tick, self._timer)
        self.Bind(wx.EVT_WINDOW_DESTROY, self._gone)
        self._timer.Start(1000)

    def _tick(self, _event):
        self.left -= 1
        if self.left <= 0:
            self._timer.Stop()
            if self.IsModal():
                self.EndModal(wx.ID_CANCEL)

    def _gone(self, event):
        if event.GetEventObject() is self:
            self._timer.Stop()
        event.Skip()
